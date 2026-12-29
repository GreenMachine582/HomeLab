#!/usr/bin/env bash
# scripts/bootstrap-controller.sh
#
# Installs what a new controller needs before it can run any playbook. Every
# one, controller.yml included, reads secrets.sops.yaml, which takes Ansible,
# sops, the collections and your age key. age is for restoring that key from
# the offline backup.
#
# In the controller's clone, as your own user (sudo asks when it needs to):
#   scripts/bootstrap-controller.sh
#
# Safe to run again: it skips what's already in place. It never creates, prints
# or copies a key.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
vars=inventories/group_vars/k8s.yml
secrets=inventories/group_vars/all/secrets.sops.yaml
overrides=inventories/group_vars/all/overrides.yml
key_dir="$HOME/.config/sops/age"

die() { echo "$*" >&2; exit 1; }

((EUID != 0)) || die "Run this as your own user, not root or with sudo: the collections and your age key belong to you."
cd "$repo_root"

case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64) arch=arm64 ;;
    *) die "Unsupported architecture: $(uname -m)" ;;
esac

# The versions and sums controller.yml installs from (k8s.yml).
pinned_version() {
    local v
    v="$(sed -n "s/^${1}_version: \"\(.*\)\"$/\1/p" "$vars")"
    [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Unexpected ${1}_version in $vars: '$v'"
    echo "$v"
}
pinned_sha256() {
    local s
    s="$(sed -n "/^${1}_sha256:/,/^  arm64:/s/^  ${arch}: //p" "$vars")"
    [[ $s =~ ^[0-9a-f]{64}$ ]] || die "No ${1}_sha256 for $arch in $vars"
    echo "$s"
}

sops_version="$(pinned_version sops)"
sops_sum="$(pinned_sha256 sops)"
age_version="$(pinned_version age)"
age_sum="$(pinned_sha256 age)"

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

has_sum() { [[ -f $2 ]] && echo "$1  $2" | sha256sum --check --status; }

# fetch URL SHA256 DEST MODE: installs the download only if its sum matches.
fetch() {
    local url=$1 sum=$2 dest=$3 mode=$4 tmp="$workdir/${3##*/}"
    if has_sum "$sum" "$dest"; then return; fi
    echo "Downloading $url"
    curl -fsSL --retry 3 -o "$tmp" "$url"
    has_sum "$sum" "$tmp" || die "SHA-256 mismatch, not installed: $url"
    sudo install -D -o root -g root -m "$mode" "$tmp" "$dest"
}

# link NAME TARGET: /usr/local/bin/NAME -> TARGET, replacing a file there.
link() {
    [[ "$(readlink "/usr/local/bin/$1")" == "$2" ]] || sudo ln -sfn "$2" "/usr/local/bin/$1"
}

missing=()
command -v curl >/dev/null || missing+=(curl ca-certificates)
command -v ansible-galaxy >/dev/null || missing+=(ansible)
if ((${#missing[@]})); then
    sudo apt-get update
    sudo apt-get install -y "${missing[@]}"
fi

# The same /opt layout and links as roles/k8s_client/tasks/gitops.yml, so
# controller.yml finds them already there.
sops_dir="/opt/sops/v$sops_version"
fetch "https://github.com/getsops/sops/releases/download/v$sops_version/sops-v$sops_version.linux.$arch" \
    "$sops_sum" "$sops_dir/sops" 0755
link sops "$sops_dir/sops"

age_dir="/opt/age/v$age_version"
age_tar="age-v$age_version-linux-$arch.tar.gz"
fetch "https://github.com/FiloSottile/age/releases/download/v$age_version/$age_tar" \
    "$age_sum" "$age_dir/$age_tar" 0644
if [[ ! (-x $age_dir/age/age && -x $age_dir/age/age-keygen && -x $age_dir/age/age-inspect) ]]; then
    sudo tar -xzf "$age_dir/$age_tar" -C "$age_dir" --no-same-owner
fi
for tool in age age-keygen age-inspect; do
    link "$tool" "$age_dir/age/$tool"
done

ansible-galaxy collection install -r requirements.yml

# What only you can supply. Report all of it at once.
todo=0
if [[ ! -f $overrides ]]; then
    todo=1
    cat >&2 <<EOF

Missing: $repo_root/$overrides
  Copy overrides.yml.example to it and fill in the values, or restore your copy.
EOF
fi
if [[ ! -f $key_dir/keys.txt ]]; then
    todo=1
    (umask 077 && mkdir -p "$key_dir")
    cat >&2 <<EOF

Missing: your age key, $key_dir/keys.txt
  Restore it from the offline backup (asks for the recovery passphrase):
    age -d -i recovery.agekey.age working-keys-<date>.tar.age | tar -xf - -C $key_dir
    chmod 600 $key_dir/*.agekey $key_dir/keys.txt
EOF
fi
((todo == 0)) || die $'\n'"Then run this script again."

sops -d "$secrets" >/dev/null ||
    die "sops can't decrypt $secrets with your key: see docs/TROUBLESHOOTING.md \"Secrets aren't decrypted\"."

echo
echo "Ready. Next: ansible-playbook playbooks/controller.yml -K"
