# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What This Repo Is

Ansible for the homelab's machines. It builds the four nodes and the bare Kubernetes cluster on them: hardening,
Tailscale, containerd, `kubeadm`, the first Cilium install, etcd backups and the Flux bootstrap. It also sets up the
controller toolchain. Everything inside the cluster lives in the
[`homelab-cluster`](https://github.com/GreenMachine582/homelab-cluster) repo and is applied by Flux, not by Ansible.

Start with [`README.md`](./README.md), then `docs/K8S_BOOTSTRAP.md` (nodes), `docs/K8S_CLUSTER.md` (cluster, Flux,
etcd backups), `docs/K8S_SITE.md` (the remote site) and `docs/K8S_PATCHING.md` (monthly patching).

## Architecture

- **Controller:** WSL on the main PC, in the `~/homelab` clone. It's the only Ansible controller and reaches the
  nodes over Tailscale (MagicDNS names). Edit and commit from the Windows clone; WSL only runs playbooks
  (see `CONTRIBUTING.md` "Where to work").
- **Inventory:** `inventories/k8s.yml` (the default in `ansible.cfg`). Group `k8s` holds `k8s_control_plane`
  (`laptop-01`), `k8s_workers` (`rpi-03`, `rpi-01`, `rpi-02`), `k8s_data` (`rpi-03`, the NVMe database node) and
  `k8s_backup` (`rpi-02`, the backup drive). Hosts connect as `homelab` with `.ssh/k8s-ansible`.
- **Node IPs** are `ip_*` variables in `inventories/group_vars/all/overrides.yml` (gitignored). `inventories/group_vars/all/main.yml`
  holds `EDIT_BEFORE_USE` placeholders; copy `overrides.yml.example`.
- **Playbooks:** `bootstrap.yml` takes a fresh node to hardened, key-only and on the tailnet (M1). `cluster.yml`
  builds the kubeadm cluster with Cilium (M2). `flux_bootstrap.yml` installs or repairs Flux and the `sops-age`
  secret (M3). `controller.yml` sets up the controller toolchain. The rest are listed in `README.md`
  ("All Kubernetes-era playbooks").
- **In the cluster:** Flux runs everything from `homelab-cluster` `main`, Cilium included. Cluster changes go through
  a PR there. This repo only creates the cluster and repairs Flux.

### Ansible Structure

- `inventories/group_vars/k8s.yml` — versions (Kubernetes, Cilium, Flux, sops, cloudflared) and cluster settings;
  it overrides `group_vars/all/main.yml` where the k8s design differs (users, notifications, Tailscale DNS).
- `inventories/group_vars/all/main.yml` — non-secret defaults for every node (SSH, packages, timezone, Tailscale).
- `inventories/group_vars/all/overrides.yml` — gitignored: real IPs, subnet, tailnet name. See `overrides.yml.example`.
- `inventories/group_vars/all/secrets.sops.yaml` — SOPS + age, committed encrypted: the secrets Ansible reads (see "Secrets").
- `inventories/host_vars/<node>.yml` — per-node settings (Argon case, NVMe, Wake-on-LAN, `bootstrap_user`, ...).
- `playbooks/tasks/probe_ssh.yml` — shared probe that finds each node's SSH endpoint (Tailscale or LAN) and identity.
- `tailscale/policy.hujson.j2` — tailnet policy, applied by `tailscale_admin.yml` (dry run unless `-e confirm=true`).
- `cloudflare/rules.yml` — Cloudflare security rules, applied by `cloudflare_admin.yml` the same way. Never edit them in the dashboard.
- `callback_plugins/run_notify.py` — posts one Discord summary per playbook run.

### Roles

| Role | Scope |
|---|---|
| `users`, `base_hardening`, `firewall`, `tailscale` | every node (SSH hardening, sysctl, notify scripts, UFW, Tailscale) |
| `node_network`, `nvme_storage`, `argon_case` | static LAN IPs, the NVMe disk, Pi cases |
| `laptop_power`, `wake_on_lan` | laptop-01 power handling, wake-ups from the Pis |
| `k8s_prereqs`, `containerd`, `kubeadm` | cluster prerequisites, runtime, kubeadm init/join |
| `cilium_install`, `k8s_node_config`, `k8s_local_volumes` | first CNI install, labels/taints, local PV directories |
| `etcd_backup`, `backup_drive` | etcd snapshots and restore rehearsal, the NFS backup drive on rpi-02 |
| `k8s_client` | the controller toolchain (kubectl, cilium-cli, flux, sops, age, cloudflared) |

### Secrets

- `inventories/group_vars/all/secrets.sops.yaml` (SOPS + age, committed) holds the secrets Ansible reads: the admin and
  homelab SSH public keys, the admin sudo password, the Tailscale OAuth clients, the Cloudflare rules token and the Discord webhooks. See
  `secrets.sops.yaml.example`. The variables keep their `vault_` prefix.
- The `community.sops.sops` vars plugin (`ansible.cfg`) decrypts it with your age key,
  `~/.config/sops/age/keys.txt` in WSL. `.sops.yaml` encrypts to your key and the recovery key, not Flux's.
- Without the `community.sops` collection Ansible would use the `ENC[...]` text as the secrets, so
  `playbooks/tasks/check_secrets.yml` stops the run. A new playbook that reads secrets without the SSH probe imports it.
- Rotation: `playbooks/rotate.yml` (read-only without `-e step=stage|finish`) and `scripts/rotate-secret.sh` (hidden
  prompt to open PR; the owner runs it in WSL, it asks for secrets), see
  `docs/SECRETS_ROTATION.md`. The `users` role removes every SSH key but the one in `secrets.sops.yaml`, so it first
  checks that's the key the controller uses. Keep that check.
- `overrides.yml` lives **only on the WSL controller** and is never committed.
- Cluster secrets are SOPS + age in `homelab-cluster`. Flux's key lives in `~/.config/sops/age/flux.agekey`,
  separate from your own age key, and `flux_bootstrap.yml` uploads it as the `sops-age` secret.
- Secrets in etcd are encrypted with `vault_k8s_etcd_encryption_key`. Never change the value of a key in use: rotation
  adds a new one (`docs/K8S_CLUSTER.md` "Secret encryption").

## Key Commands

Run from WSL in `~/homelab`, on `main`.

```bash
scripts/bootstrap-controller.sh                       # new controller only: what every playbook needs
ansible-playbook playbooks/controller.yml -K          # controller toolchain, k8s-api hosts entry, KUBECONFIG, SSH config
ansible-playbook playbooks/bootstrap.yml --limit laptop-01   # harden a node, join the tailnet, firewall
ansible-playbook playbooks/cluster.yml                # kubeadm + Cilium + etcd backups
ansible-playbook playbooks/flux_bootstrap.yml         # install or repair Flux
ansible-playbook playbooks/etcd_encryption.yml        # Secrets encrypted in etcd; dry run without -e confirm=true
ansible-playbook playbooks/cluster_status.yml         # read-only health report, safe any time
ansible-playbook playbooks/run.yml -e cmd='uptime'   # a command on the nodes; not ad-hoc ansible, which skips the probe
ansible-playbook playbooks/rotate.yml                 # do the rotatable credentials work? Read-only by default
scripts/monthly_patch.sh                              # monthly node patching (docs/K8S_PATCHING.md)

ansible-inventory --graph                             # k8s groups and hosts
ansible-playbook playbooks/<name>.yml --syntax-check

sops inventories/group_vars/all/secrets.sops.yaml   # edit secrets, in the branch's Windows worktree
```

## Configuration Patterns

- Config files are rendered from Jinja2 templates inside the role that uses them (`roles/<role>/templates/`). Don't
  edit rendered files on a node; the next run overwrites them.
- Versions are pinned in `inventories/group_vars/k8s.yml`, with a `# renovate:` comment where Renovate tracks them.
  Bumping one is a PR (`CONTRIBUTING.md` "Ansible changes").
- Task names follow `"Area | What it does"`. Diagnostics belong in playbooks (`cluster_status.yml`), not in docs.

## Important Constraints

- Never commit `overrides.yml`, SSH keys, tokens or an unencrypted `secrets.sops.yaml`. `secrets-guard` checks each PR.
- Don't run playbooks against the nodes from a PR branch next to the keys. Merge first, then `git pull` on `main` in WSL.
- In a playbook, tags on a play are inherited by all its tasks. When tags pick between tasks (`rotate.yml`), put them on
  the tasks only.
- A free-form `shell:`/`command:` block can't contain an apostrophe, even in a comment: Ansible's argument splitter
  reads it as an unclosed quote.
- `cluster.yml` installs Cilium only on a fresh cluster. Flux owns the Cilium release afterwards, so Cilium changes go
  through `homelab-cluster`.
- Tailscale: no existing tailnet device may share a node's name; the `tailscale` role stops if one does.
- Commits are Conventional Commits (first line at most 100 characters) and signed; PR titles are plain English,
  never conventional (the merge commit carries them into the changelog). Commit and push from Windows. See `CONTRIBUTING.md`.
