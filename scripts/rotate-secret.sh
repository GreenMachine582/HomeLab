#!/usr/bin/env bash
# scripts/rotate-secret.sh
#
# Changes values in secrets.sops.yaml, from a hidden prompt to an open PR. Run
# it in the controller's clone, on main. The whole flow: docs/SECRETS_ROTATION.md.
#
#   scripts/rotate-secret.sh new   ssh_admin|ssh_ansible      make a new SSH key pair
#   scripts/rotate-secret.sh write NAME...                    ask, test, encrypt, open a PR
#   scripts/rotate-secret.sh write NAME... --to WORKTREE      only write it to that worktree
#
# NAME: ssh_admin, ssh_ansible, tailscale_nodes, tailscale_admin, admin_sudo,
# cloudflare_rules, discord_alerts, or discord_ and one of node_boot, ssh_logins,
# etcd_backup, site_power, wol, ansible, bootstrap. The vault_... names work too.
#
# The branch, commit and PR are made by the Windows git, rk and gh: commits are
# signed there. They only ever get names and encrypted values. It never merges.
#
# Secrets only travel on stdin: never in an argument, shell history or output.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
ssh_dir="$repo_root/.ssh"
secrets=inventories/group_vars/all/secrets.sops.yaml
register=docs/SECRETS_ROTATION.md
api=https://api.tailscale.com/api/v2
cloudflare_api=https://api.cloudflare.com/client/v4
cloudflare_zone=green-tech-hub.com
webhook_url='^https://((ptb|canary)\.)?discord(app)?\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$'

die() { echo "$*" >&2; exit 1; }
usage() { sed -n '7,13s/^# \{0,1\}//p' "$0" >&2; exit 2; }

workdir="$(mktemp -d)"
branch="" worktree="" pr_url=""
cleanup() {
    local rc=$?
    rm -rf "$workdir"
    [[ $rc -ne 0 && -n $branch ]] || return 0
    if [[ -n $pr_url ]]; then
        echo "Stopped with the PR still a draft: $pr_url" >&2
    else
        echo "Stopped before there was a PR. The branch is $branch${worktree:+, in $worktree}." >&2
        echo "Fix the cause and run the same command again: it carries on with that branch." >&2
    fi
}
trap cleanup EXIT

# resolve NAME: sets name, kind, var, and key for an SSH key.
resolve() {
    name="$1" key="" var=""
    case "$name" in
        ssh_admin | vault_admin_ssh_pubkey)
            name=ssh_admin kind=ssh key="$ssh_dir/k8s-admin" var=vault_admin_ssh_pubkey ;;
        ssh_ansible | vault_homelab_ssh_pubkey)
            name=ssh_ansible kind=ssh key="$ssh_dir/k8s-ansible" var=vault_homelab_ssh_pubkey ;;
        tailscale_nodes | vault_tailscale_oauth_client*)
            name=tailscale_nodes kind=tailscale var=vault_tailscale_oauth_client ;;
        tailscale_admin | vault_tailscale_admin_oauth_client*)
            name=tailscale_admin kind=tailscale var=vault_tailscale_admin_oauth_client ;;
        admin_sudo | vault_admin_become_password)
            name=admin_sudo kind=password var=vault_admin_become_password ;;
        cloudflare_rules | vault_cloudflare_rules_token)
            name=cloudflare_rules kind=cloudflare var=vault_cloudflare_rules_token ;;
        discord_alerts | vault_discord_alerts_webhook)
            name=discord_alerts kind=webhook var=vault_discord_alerts_webhook ;;
        discord_* | vault_discord_webhook_*)
            local sender="${name#vault_discord_webhook_}"
            sender="${sender#discord_}"
            case "$sender" in
                node_boot | ssh_logins | etcd_backup | site_power | wol | ansible | bootstrap) ;;
                *) die "There's no Discord sender called '$sender'." ;;
            esac
            name="discord_$sender" kind=webhook var="vault_discord_webhook_$sender" ;;
        *) echo "Unknown name: $name" >&2; usage ;;
    esac
}

# ── new ───────────────────────────────────────────────────────────────────────
new_key() {
    [[ $# -eq 1 ]] || usage
    resolve "$1"
    [[ $kind == ssh ]] || die "Only SSH keys are made here. For $name use: write $name"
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

# ── write: ask and test ───────────────────────────────────────────────────────
declare -A new=()    # variable -> new value
names=() vars=()

# The value now in the file, or nothing if it isn't there yet.
current() {
    grep -q "^$1:" "$base" || return 0
    sops decrypt --extract "[\"$1\"]" "$base"
}
differs() { [[ $2 != "$(current "$1")" ]] || die "$name: that's the value already in the file. Nothing was written."; }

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

ask_ssh() {
    [[ -f $key.new.pub ]] || die "No $key.new.pub. Make it first: scripts/rotate-secret.sh new $name"
    new[$var]="$(<"$key.new.pub")"
}

ask_tailscale() {
    IFS= read -rp "$name, new client ID: " client_id
    IFS= read -rsp "$name, new client secret (hidden): " client_secret
    echo
    # Also keeps quotes and newlines out of curl's config.
    [[ $client_id =~ ^[A-Za-z0-9]+$ ]] || die "That doesn't look like a client ID."
    [[ $client_secret =~ ^tskey-client-[A-Za-z0-9-]+$ ]] || die "That doesn't look like a client secret (tskey-client-...)."
    differs "${var}_id" "$client_id"
    test_client
    new[${var}_id]="$client_id"
    new[${var}_secret]="$client_secret"
    echo "$name: the new client works. Its ID ends in ${client_id: -4}."
}

# The token for playbooks/cloudflare_admin.yml. Reads only: nothing proves WAF
# Edit without changing a rule.
ask_cloudflare() {
    local api=$cloudflare_api token status expires zone_id phase
    IFS= read -rsp "$name, new Cloudflare API token (hidden): " token
    echo
    # Also keeps quotes and newlines out of curl's config.
    [[ $token =~ ^[A-Za-z0-9_-]{30,}$ ]] || die "That doesn't look like an API token. Nothing was written."
    differs "$var" "$token"
    status="$(call GET user/tokens/verify)"
    [[ $status == 200 ]] || die "Cloudflare doesn't accept it (HTTP $status). Nothing was written."
    expires="$(python3 -c 'import json, sys
r = json.load(open(sys.argv[1]))["result"]
print((r.get("expires_on") or "never")[:10] if r["status"] == "active" else r["status"])' "$workdir/body")"
    [[ $expires != never ]] || die "It has no expiry date. Set a TTL on the token. Nothing was written."
    [[ $expires =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "The token is $expires, not active. Nothing was written."
    status="$(call GET zones)"
    [[ $status == 200 ]] || die "It can't read zones (HTTP $status). It needs Zone Read. Nothing was written."
    zone_id="$(python3 -c 'import json, sys
zones = json.load(open(sys.argv[1]))["result"]
print(zones[0]["id"] if [z["name"] for z in zones] == [sys.argv[2]] else "")' "$workdir/body" "$cloudflare_zone")"
    [[ -n $zone_id ]] || die "It must see $cloudflare_zone and no other zone. Nothing was written."
    for phase in http_request_firewall_custom http_ratelimit; do
        status="$(call GET "zones/$zone_id/rulesets/phases/$phase/entrypoint")"
        # 404: no rule of that kind yet.
        [[ $status == 200 || $status == 404 ]] ||
            die "It can't read the $phase rules (HTTP $status). It needs Zone WAF Edit. Nothing was written."
    done
    new[$var]="$token"
    echo "$name: the token reads the rules on $cloudflare_zone and expires on $expires."
}

ask_password() {
    local first second
    IFS= read -rsp "$name, new password (hidden): " first
    echo
    IFS= read -rsp "$name, the same again: " second
    echo
    [[ -n $first && $first == "$second" ]] || die "$name: empty, or the two differ. Nothing was written."
    differs "$var" "$first"
    new[$var]="$first"
}

ask_webhook() {
    local url status
    IFS= read -rsp "$name, new webhook URL (hidden): " url
    echo
    [[ $url =~ $webhook_url ]] || die "$name: that isn't a Discord webhook URL. Nothing was written."
    differs "$var" "$url"
    # Reading a webhook posts nothing.
    status="$(printf 'url = "%s"\n' "$url" | curl -sS -K - -o /dev/null -w '%{http_code}')" || status="no answer"
    [[ $status == 200 ]] || die "$name: Discord didn't accept that webhook ($status). Nothing was written."
    new[$var]="$url"
    echo "$name: the webhook answers."
}

# ── write: into a worktree ────────────────────────────────────────────────────
put() {
    printf '%s' "$2" | python3 -c 'import json, sys; print(json.dumps(sys.stdin.read()))' |
        sops set --value-stdin "$copy" "[\"$1\"]"
    [[ "$(sops decrypt --extract "[\"$1\"]" "$copy")" == "$2" ]] || die "$1 didn't survive encryption. Nothing was written."
}

# write_to WORKTREE: works on a copy, checks it, and only then replaces the
# file. Also dates the values in the register.
write_to() {
    local target="$1/$secrets" v
    copy="$workdir/copy.sops.yaml"
    cp "$target" "$copy"
    for v in "${!new[@]}"; do put "$v" "${new[$v]}"; done
    # Compares ciphertext only, so nothing is decrypted or shown.
    python3 - "$target" "$copy" "${!new[@]}" <<'EOF' || die "Nothing was written."
import re
import sys


def values(path):
    text = open(path, encoding="utf-8").read()
    return dict(re.findall(r"^([A-Za-z0-9_]+): *(ENC\[[^\]]*\])", text, re.M))


before, after = values(sys.argv[1]), values(sys.argv[2])
changed = {k for k in before.keys() | after.keys() if before.get(k) != after.get(k)}
# Fewer is fine: a run that carries on finds its values already there.
others = changed - set(sys.argv[3:])
if others:
    sys.exit("Other values changed too: " + ", ".join(sorted(others)))
EOF
    python3 "$repo_root/scripts/secrets-guard.py" "$copy" >"$workdir/guard" ||
        { cat "$workdir/guard" >&2; die "secrets-guard refused the new file. Nothing was written."; }
    cat "$copy" >"$target"

    python3 - "$1/$register" "$(LC_ALL=C date '+%-d %b %Y')" "${vars[@]}" <<'EOF'
import re
import sys

path, today, names = sys.argv[1], sys.argv[2], sys.argv[3:]
text = open(path, encoding="utf-8", newline="").read()
head, mark, table = text.rpartition("Rotation register")
for name in names:
    row = re.compile(r"(?m)^(\| `" + re.escape(name) + r"(?:_id)?`[^|]*\|[^|]*\| )[^|]*( \|)")
    table, found = row.subn(lambda m: m[1] + today + m[2], table)
    if found != 1:
        print(f"Add {name} to the rotation register by hand: {found} rows match.", file=sys.stderr)
open(path, "w", encoding="utf-8", newline="").write(head + mark + table)
EOF
}

# ── write: the Windows side ───────────────────────────────────────────────────
# Every Windows program gets its stdin from here: it would swallow ours.
find_exe() {
    local candidate
    for candidate in "$(command -v "$1" || true)" "${@:2}"; do
        [[ -n $candidate && -x $candidate ]] && { printf '%s' "$candidate"; return; }
    done
    no_windows "Can't find $1 from WSL."
}
# no_windows REASON: stops, and says how to do the same without Windows programs.
no_windows() {
    cat >&2 <<EOF_HELP
$1
Nothing was asked or changed. Carry on without them:

  1. On Windows, in the HomeLab clone:
       rk wt start $(branch_name)
  2. Here, with the path it printed, as WSL sees it (/mnt/c/...):
       scripts/rotate-secret.sh write ${names[*]} --to WORKTREE
  3. Commit it from Windows and open the PR.

docs/SECRETS_ROTATION.md, "If WSL can't run Windows programs", has the full steps.
EOF_HELP
    exit 1
}
# The branch for these names, today.
branch_name() {
    [[ ${#names[@]} -le 2 ]] || { echo "chore/rotate-secrets-$(date +%Y%m%d)"; return; }
    echo "chore/rotate-$(IFS=-; echo "${names[*]}" | tr '_' '-')-$(date +%Y%m%d)"
}
wgit() { (cd "$1" && "$git_exe" "${@:2}" </dev/null); }
wgh() { (cd "$worktree" && "$gh_exe" "$@"); }

check_windows() {
    local cmd_exe tool profile
    cmd_exe="$(find_exe cmd.exe /mnt/c/Windows/System32/cmd.exe)" || exit 1
    # From /mnt/c: cmd.exe can't start in a WSL folder.
    profile="$(cd /mnt/c && "$cmd_exe" /c 'echo %USERPROFILE%' </dev/null 2>"$workdir/cmd" | tr -d '\r')" ||
        no_windows "WSL can't run Windows programs: $(tail -n 1 "$workdir/cmd")"
    profile="$(wslpath -u "$profile")"
    git_exe="$(find_exe git.exe "/mnt/c/Program Files/Git/cmd/git.exe")" || exit 1
    gh_exe="$(find_exe gh.exe "/mnt/c/Program Files/GitHub CLI/gh.exe")" || exit 1
    rk_exe="$(find_exe rk.exe "$profile/.local/bin/rk.exe")" || exit 1
    for tool in "$git_exe" "$gh_exe" "$rk_exe"; do
        "$tool" --version </dev/null >/dev/null 2>&1 || no_windows "$tool doesn't run from WSL."
    done
    windows_repo="${HOMELAB_WINDOWS_REPO:-$profile/dev/HomeLab/HomeLab}"
    [[ -f $windows_repo/$secrets ]] ||
        die "No HomeLab clone at $windows_repo. Set HOMELAB_WINDOWS_REPO to its path in WSL (/mnt/c/...)."
    (cd "$windows_repo" && "$gh_exe" auth status </dev/null >/dev/null 2>&1) || die "gh isn't logged in on Windows. Run: gh auth login"
}

# The branch's path as WSL sees it, or nothing.
worktree_of() {
    local path
    path="$(wgit "$windows_repo" worktree list --porcelain | tr -d '\r' |
        awk -v b="branch refs/heads/$1" '/^worktree / {p = substr($0, 10)} $0 == b {print p}')"
    [[ -z $path ]] || wslpath -u "${path//\//\\}"
}

start_branch() {
    local base_name candidate n=1 finished dirty
    base_name="$(branch_name)"
    wgit "$windows_repo" fetch --quiet origin
    # A branch whose PR is merged or closed is finished: take the next name.
    candidate="$base_name"
    while :; do
        finished="$(cd "$windows_repo" && "$gh_exe" pr list --head "$candidate" --state closed --json number --jq length </dev/null | tr -d '\r')"
        [[ $finished =~ ^[0-9]+$ ]] || die "gh couldn't list the PRs."
        [[ $finished != 0 ]] || break
        n=$((n + 1)) candidate="$base_name-$n"
    done
    branch="$candidate"
    (cd "$windows_repo" && "$rk_exe" wt start "$branch" --if-missing </dev/null) >"$workdir/rk" 2>&1 ||
        { cat "$workdir/rk" >&2; die "rk couldn't start $branch."; }
    worktree="$(worktree_of "$branch")"
    [[ -n $worktree && -f $worktree/$secrets ]] || die "Can't find the worktree of $branch."
    dirty="$(wgit "$worktree" status --porcelain | tr -d '\r' | cut -c4- | grep -vxF -e "$secrets" -e "$register" || true)"
    [[ -z $dirty ]] || die "$worktree has other changes: $dirty"
}

# What to run once the PR is merged.
after_merge() {
    local n
    echo "cd ~/homelab && git pull"
    for n in "${names[@]}"; do
        case "$n" in
            ssh_* | tailscale_* | admin_sudo) echo "ansible-playbook playbooks/rotate.yml --tags $n -e step=finish" ;;
            cloudflare_rules) echo "ansible-playbook playbooks/cloudflare_admin.yml" ;;
            discord_node_boot) echo "ansible-playbook playbooks/bootstrap.yml --tags notify" ;;
            discord_ssh_logins)
                echo "ansible-playbook playbooks/bootstrap.yml --tags notify"
                echo "ansible-playbook playbooks/controller.yml -K --tags dev_wsl" ;;
            discord_etcd_backup) echo "ansible-playbook playbooks/cluster.yml --tags etcd_backup" ;;
            discord_site_power) echo "ansible-playbook playbooks/bootstrap.yml --tags laptop" ;;
            discord_wol) echo "ansible-playbook playbooks/bootstrap.yml --tags wol" ;;
            discord_ansible) echo "ansible-playbook playbooks/controller.yml -K --tags client" ;;
        esac
    done
    [[ " ${names[*]} " != *" discord_"* ]] || echo "ansible-playbook playbooks/rotate.yml --tags discord"
}

# CI can take a moment to register, and gh stops watching once the checks it
# knows about are done. CLEAN means every required one has passed.
wait_for_ci() {
    local state
    for _ in 1 2 3 4 5 6 7 8; do
        sleep "${ROTATE_CI_PAUSE:-10}"
        if ! wgh pr checks "$branch" --watch --fail-fast --interval 10 </dev/null >"$workdir/ci" 2>&1; then
            grep -qi 'no checks reported' "$workdir/ci" && continue
            cat "$workdir/ci" >&2
            die "CI failed."
        fi
        state="$(wgh pr view "$branch" --json mergeStateStatus --jq .mergeStateStatus </dev/null | tr -d '\r')"
        [[ $state != CLEAN ]] || return 0
    done
    die "CI hasn't finished, or GitHub won't allow the merge yet (${state:-no checks})."
}

open_pr() {
    local list subject title
    list="$(printf '%s, ' "${names[@]}")" list="${list%, }"
    subject="chore(secrets): rotate $list" title="Rotate $list"
    [[ ${#subject} -le 100 ]] || { subject="chore(secrets): rotate ${#names[@]} values" title="Rotate ${#names[@]} secrets"; }

    # Nothing to commit when an earlier run got this far and only the push failed.
    if [[ -n "$(wgit "$worktree" status --porcelain)" ]]; then
        printf '%s\n' "$subject" | (cd "$worktree" && "$rk_exe" commit --message - --path "$secrets" --path "$register") >"$workdir/rk" 2>&1 ||
            { cat "$workdir/rk" >&2; die "The commit failed."; }
    fi
    wgit "$worktree" push --quiet --set-upstream origin "$branch" || die "The push failed."
    pr_url="$(wgh pr list --head "$branch" --state open --json url --jq '.[].url' </dev/null | tr -d '\r')"
    if [[ -z $pr_url ]]; then
        {
            echo "New values in \`secrets.sops.yaml\`, encrypted, with their dates in the rotation register:"
            echo
            # shellcheck disable=SC2016
            printf -- '- `%s`\n' "${names[@]}"
            echo
            echo "**After merging,** in WSL:"
            echo '```bash'
            after_merge | awk '!seen[$0]++'
            echo '```'
            echo
            echo "Opened by \`scripts/rotate-secret.sh\`, which checked that no other value changed."
        } | wgh pr create --draft --base main --head "$branch" --title "$title" --body-file - >"$workdir/pr" ||
            die "The PR couldn't be created."
        pr_url="$(tr -d '\r' <"$workdir/pr" | grep -o 'https://.*' | tail -n 1)"
    fi
    echo "Draft PR: $pr_url. Waiting for CI..."
    wait_for_ci
    wgh pr ready "$branch" </dev/null >/dev/null 2>&1 || die "CI passed, but the PR couldn't be marked ready."
}

write_secrets() {
    local to="" name kind key var
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --to) [[ -n ${2:-} ]] || usage; to="$2"; shift 2 ;;
            -*) usage ;;
            *)
                resolve "$1"
                [[ " ${names[*]} " != *" $name "* ]] || die "$name is there twice."
                names+=("$name") vars+=("$var")
                shift ;;
        esac
    done
    [[ ${#names[@]} -gt 0 ]] || usage
    [[ ${#names[@]} -eq 1 || " ${names[*]}" != *" ssh_"* ]] || die "Change an SSH key on its own: finish it before starting another."

    base="$repo_root/$secrets"
    if [[ -n $to ]]; then
        base="$to/$secrets"
        [[ -f $base ]] || die "No $secrets in $to"
        [[ ! $base -ef $repo_root/$secrets ]] || die "That's this clone. Give the branch's Windows worktree: commits are made there."
    else
        check_windows
    fi
    sops decrypt "$base" >/dev/null || die "sops can't open $base."

    # Everything is asked and tested before anything is created.
    local n
    for n in "${names[@]}"; do
        resolve "$n"
        "ask_$kind"
    done

    if [[ -n $to ]]; then
        write_to "$to"
        echo "Wrote ${names[*]} to $to, encrypted. Commit it from Windows, open the PR and merge it, then:"
    else
        start_branch
        write_to "$worktree"
        open_pr
        echo "Ready to merge: $pr_url"
        echo
        echo "Once it's merged:"
    fi
    after_merge | awk '!seen[$0]++' | sed 's/^/  /'
    printf '\nThen, on Windows, in the HomeLab clone:\n  rk wt done %s\n' "${branch:-BRANCH}"
}

action="${1:-}"
[[ $# -gt 0 ]] && shift
case "$action" in
    new) new_key "$@" ;;
    write) write_secrets "$@" ;;
    *) usage ;;
esac
