#!/usr/bin/env bash
# scripts/rotate-secret.sh
#
# The parts of a rotation that need you at the keyboard: makes a new SSH key
# pair, and tests a new credential and writes it into secrets.sops.yaml. Run it
# in the controller's clone, on main. It writes to the branch's Windows
# worktree, which you commit from. The whole flow: docs/SECRETS_ROTATION.md.
#
#   scripts/rotate-secret.sh new   ssh_admin|ssh_ansible
#   scripts/rotate-secret.sh write ssh_admin|ssh_ansible|tailscale_nodes|tailscale_admin WORKTREE
#
# Secrets only travel on stdin: never in an argument, shell history or output.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
ssh_dir="$repo_root/.ssh"
secrets=inventories/group_vars/all/secrets.sops.yaml
api=https://api.tailscale.com/api/v2

die() { echo "$*" >&2; exit 1; }
usage() { sed -n '9,10s/^# *//p' "$0" >&2; exit 2; }

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

action="${1:-}" name="${2:-}"
case "$name" in
    ssh_admin) key="$ssh_dir/homelab-edge" var=vault_admin_ssh_pubkey ;;
    ssh_ansible) key="$ssh_dir/homelab" var=vault_homelab_ssh_pubkey ;;
    tailscale_nodes) var=vault_tailscale_oauth_client ;;
    tailscale_admin) var=vault_tailscale_admin_oauth_client ;;
    *) usage ;;
esac

# ── new ───────────────────────────────────────────────────────────────────────
new_key() {
    [[ $name == ssh_* ]] || die "Create Tailscale clients in the admin console (docs/SECRETS_ROTATION.md), then use: write $name WORKTREE"
    [[ -f $key ]] || die "No current key at $key. Run this in the controller's clone."
    if [[ -e $key.new || -e $key.new.pub ]]; then
        die "$key.new already exists: a rotation is under way. Finish it, or delete $key.new and $key.new.pub to start again."
    fi
    local comment
    comment="$(basename "$key")-$(date +%Y%m%d)"
    if [[ $name == ssh_admin ]]; then
        echo "Choose a new passphrase, and save it in your password manager."
        ssh-keygen -q -t ed25519 -C "$comment" -f "$key.new"
        if ssh-keygen -y -P "" -f "$key.new" >/dev/null 2>&1; then
            rm -f "$key.new" "$key.new.pub"
            die "The admin key needs a passphrase. Nothing was kept; run it again."
        fi
        echo "Next: load it for the login tests, then stage it:"
        echo "  eval \"\$(ssh-agent)\"; ssh-add -t 2h $key.new"
    else
        # No passphrase, like the key it replaces: playbooks run unattended.
        ssh-keygen -q -t ed25519 -C "$comment" -N "" -f "$key.new"
        echo "Next: stage it:"
    fi
    echo "  ansible-playbook playbooks/rotate.yml --tags $name -e step=stage"
}

# ── write ─────────────────────────────────────────────────────────────────────
# The change is made on a copy, so a failure leaves the worktree's file alone.
current() { sops decrypt --extract "[\"$1\"]" "$copy"; }
put() {
    printf '%s' "$2" | python3 -c 'import json, sys; print(json.dumps(sys.stdin.read()))' |
        sops set --value-stdin "$copy" "[\"$1\"]"
}

# call METHOD PATH [CURL OPTION...]: the body goes to $workdir/body, the HTTP
# status to stdout. The token reaches curl as config on stdin.
call() {
    local method=$1 path=$2
    shift 2
    printf 'header = "Authorization: Bearer %s"\n' "$token" |
        curl -sS -K - -X "$method" -o "$workdir/body" -w '%{http_code}' "$@" "$api/$path"
}
field() { python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$workdir/body" "$1"; }
must_read() {
    local status
    status="$(call GET "tailnet/-/$1" -H "Accept: application/json")"
    [[ $status == 200 ]] || die "The new client can't read $1 (HTTP $status). Check its scopes. Nothing was written."
}

test_client() {
    local status id
    status="$(printf 'data-urlencode = "%s"\n' "grant_type=client_credentials" "client_id=$client_id" "client_secret=$client_secret" |
        curl -sS -K - -o "$workdir/body" -w '%{http_code}' "$api/oauth/token")"
    [[ $status == 200 ]] || die "Tailscale refused the new client (HTTP $status). Nothing was written."
    token="$(field access_token)"
    must_read devices
    if [[ $name == tailscale_admin ]]; then
        must_read acl
        return
    fi
    # The only proof it can mint tag:homelab join keys is to mint one. Unused,
    # single-use, five minutes, and deleted straight away.
    status="$(call POST tailnet/-/keys -H "Content-Type: application/json" --data \
        '{"capabilities":{"devices":{"create":{"reusable":false,"ephemeral":true,"preauthorized":false,"tags":["tag:homelab"]}}},"expirySeconds":300,"description":"rotate-secret test"}')"
    [[ $status == 200 ]] || die "The new client can't create tag:homelab auth keys (HTTP $status). It needs Auth Keys: Write with that tag. Nothing was written."
    id="$(field id)"
    status="$(call DELETE "tailnet/-/keys/$id")"
    [[ $status == 200 ]] || echo "Couldn't delete the test auth key $id (HTTP $status). It expires in five minutes." >&2
}

write_secret() {
    local worktree="${1:-}" target
    [[ -n $worktree ]] || usage
    target="$worktree/$secrets"
    [[ -f $target ]] || die "No $secrets in $worktree"
    [[ ! $target -ef $repo_root/$secrets ]] || die "That's this clone. Give the branch's Windows worktree: commits are made there."
    copy="$workdir/copy.sops.yaml"
    cp "$target" "$copy"

    if [[ $name == ssh_* ]]; then
        [[ -f $key.new.pub ]] || die "No $key.new.pub. Make it first: scripts/rotate-secret.sh new $name"
        put "$var" "$(<"$key.new.pub")"
    else
        read -rp "New client ID: " client_id
        read -rsp "New client secret (hidden): " client_secret
        echo
        # Also keeps quotes and newlines out of curl's config.
        [[ $client_id =~ ^[A-Za-z0-9]+$ ]] || die "That doesn't look like a client ID."
        [[ $client_secret =~ ^tskey-client-[A-Za-z0-9-]+$ ]] || die "That doesn't look like a client secret (tskey-client-...)."
        [[ $client_id != "$(current "${var}_id")" ]] || die "That's the client already in the file. Create a new one."
        test_client
        put "${var}_id" "$client_id"
        put "${var}_secret" "$client_secret"
        echo "The new client works. Its ID ends in ${client_id: -4}."
    fi
    cat "$copy" > "$target"
    echo "Wrote $name to $target, encrypted. Next: commit it from Windows, open the PR and merge it, then here:"
    echo "  git pull && ansible-playbook playbooks/rotate.yml --tags $name -e step=finish"
}

case "$action" in
    new) new_key ;;
    write) write_secret "${3:-}" ;;
    *) usage ;;
esac
