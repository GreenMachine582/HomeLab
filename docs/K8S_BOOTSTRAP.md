# 🛡️ Bootstrapping Kubernetes nodes

Runbook for `playbooks/bootstrap.yml`: takes a freshly installed node to a hardened, key-only host on the tailnet. Part
of milestone M1 in the Kubernetes migration. Next, [K8S_CLUSTER.md](./K8S_CLUSTER.md) (`playbooks/cluster.yml`)
builds the cluster on these nodes (M2), and [K8S_SITE.md](./K8S_SITE.md) covers running them at the
remote site.

Everything runs from **WSL on the main PC**, in the `~/homelab` clone. It's the only Ansible controller.

**Quick links:** [🖥️ Nodes](#️-nodes) · [📋 Before the first run](#-before-the-first-run) · [▶️ Run](#️-run) ·
[⚙️ What it does](#️-what-it-does) · [✅ Verify](#-verify) · [➕ Adding a fresh node](#-adding-a-fresh-node-at-the-site) ·
[🩺 Troubleshooting](#-troubleshooting)

---

## 🖥️ Nodes

| Inventory name | Role                    | OS                              | Install user | Status               |
|----------------|-------------------------|---------------------------------|--------------|----------------------|
| `laptop-01`    | Control plane (amd64)   | Debian 13                       | `root`       | Joined 15 Oct        |
| `rpi-03`       | Data node, Pi 5 + NVMe  | Raspberry Pi OS Lite (trixie)   | `admin`      | Joined 15 Oct        |
| `rpi-01`       | Worker, Pi 4 2 GB, no case | Raspberry Pi OS Lite (trixie) | `admin`      | Joined 15 Oct        |
| `rpi-02`       | Worker, Pi 4 8 GB, Argon ONE V2 | Raspberry Pi OS Lite (trixie) | `admin` | Joined 15 Oct        |

Groups in [`inventories/k8s.yml`](../inventories/k8s.yml): `k8s` → `k8s_control_plane`, `k8s_workers`, plus
`k8s_data` for the database node. They're deliberately not called `data`/`svc`.

---

## 📋 Before the first run

1. **Controller tooling**: `sshpass` (for the first, password-based login), the Ansible collections, kubectl,
   cilium-cli, flux, sops, age and cloudflared:
   ```bash
   cd ~/homelab && git switch main && git pull   # main: the released code
   ansible-playbook playbooks/controller.yml -K
   ```
   On a **new controller**, run the bootstrap script before that. Every playbook needs Ansible, `sops`, the
   collections and your age key to read its secrets, and `controller.yml` is a playbook too:
   ```bash
   scripts/bootstrap-controller.sh   # as your own user, not with sudo
   ```
   It installs curl and Ansible (from apt, if missing), sops and age at the pinned versions with their SHA-256
   checked, and the collections. Then it checks for `overrides.yml` (next step) and your age key, and that `sops` can
   decrypt the secrets. If something is missing, it says what to do and stops. It's safe to run again.

   > [!NOTE]
   > The script never creates or copies a key. Restore `~/.config/sops/age/keys.txt` from the offline backup
   > ([Age keys](./K8S_CLUSTER.md#️-age-keys)); the script prints the command.
2. **Node IPs**: add these to `inventories/group_vars/all/overrides.yml` (gitignored), and pin them with router DHCP
   reservations:
   ```yaml
   lan_subnet: "<LAN CIDR>"
   ip_laptop_01: "<laptop-01 IP>"
   ip_rpi_03: "<rpi-03 IP>"
   ```
3. **Secrets used**, in `inventories/group_vars/all/secrets.sops.yaml`:
   To replace the SSH keys or Tailscale clients later, follow [SECRETS_ROTATION.md](./SECRETS_ROTATION.md).
   - `vault_admin_ssh_pubkey`: contents of `.ssh/k8s-admin.pub` (your interactive admin key)
   - `vault_homelab_ssh_pubkey`: contents of `.ssh/k8s-ansible.pub` (the Ansible key)
   - `vault_admin_become_password`: `admin`'s sudo password. Set only where `admin` has no password yet, such as a
     node bootstrapped as root; a password set at install or by hand is kept.
   - `vault_tailscale_oauth_client_id` / `_secret`: OAuth client with Auth Keys (write) and Devices (read), tag
     `tag:homelab`
   - `vault_discord_alerts_webhook`: boot/shutdown/SSH-login notifications. Optional per-sender
     entries, added with `sops`; each falls back to the shared webhook when absent:
     `vault_discord_webhook_node_boot` (boot and shutdown), `vault_discord_webhook_ssh_logins`,
     `vault_discord_webhook_etcd_backup`, `vault_discord_webhook_site_power`, `vault_discord_webhook_wol`,
     `vault_discord_webhook_ansible` (run summaries) and `vault_discord_webhook_bootstrap`. They feed the
     `notify_discord_webhook_*` variables in `group_vars/all/main.yml`. Each is its own webhook on the ops
     server. `secrets.sops.yaml.example` lists their channels: `#node-activity` for boot, Ansible and bootstrap;
     `#security` for SSH logins; `#backups-power` for etcd backup, site power and Wake-on-LAN.
4. **Install user**: the playbook first logs in as `bootstrap_user` (default `admin`) with a password and needs `sudo`.
   - If you created a different user, set `bootstrap_user` in `host_vars/<node>.yml`.
   - **Root** (`bootstrap_user: root`, used by laptop-01): Debian refuses root password logins over SSH by default.
     Allow it once on the console; the playbook deletes this file again after hardening:
     ```bash
     echo 'PermitRootLogin yes' > /etc/ssh/sshd_config.d/99-bootstrap-root.conf && systemctl restart ssh
     ```
     The playbook installs `sudo` itself (Debian leaves it out when a root password is set).
   - A non-root user needs sudo. Debian only grants that if the **root password was left blank** during install.
     Otherwise fix it on the console: `su -`, then `apt install sudo && usermod -aG sudo <user>`.
5. **Pi storage**: on the Pi, run `lsblk`. If `/` is on `nvme0n1`, the Pi boots from the NVMe, so leave
   `nvme_enabled: false` in `host_vars/rpi-03.yml`. `roles/nvme_storage` also refuses any partitioned or mounted device.
6. **Tailscale**: no existing tailnet device may already be named `laptop-01` or `rpi-03`. The role stops if one is.
7. **IP changes**: router DHCP reservations are deferred for now. If a node's lease changes, update its `ip_*` in
   `overrides.yml` and re-run.

---

## ▶️ Run

```bash
ansible-inventory --graph                               # k8s groups and hosts
ansible-playbook playbooks/bootstrap.yml --syntax-check
ansible-playbook playbooks/bootstrap.yml --limit laptop-01
```

It prompts once, hidden, for the install user's password, if any targeted node is still fresh. Then do the same with
`--limit rpi-03`, which also renames the Pi from `homelab-data-01`.

`--check` doesn't work on a fresh node: the `users` role can't add keys for users that don't exist yet. Use
`--check --diff` on re-runs.

---

## ⚙️ What it does

<details>
<summary>The roles, in order</summary>

1. **Probe** (runs locally), per node:
   - **Where:** TCP-probes these endpoints in order and uses the first that answers. This is the same order
     `bootstrap_edge.yml` uses. The tailnet entries only appear once `tailscale_tailnet` is set in `overrides.yml`, and
     the `fallback_ssh_port` entries only when it differs from `ssh_port`.
     1. `<node>.<tailnet>.ts.net:<ssh_port>`
     2. `<LAN IP>:<ssh_port>`
     3. `<node>.<tailnet>.ts.net:<fallback_ssh_port>`
     4. `<LAN IP>:<fallback_ssh_port>`

     A fresh node answers on `fallback_ssh_port` (22); a hardened one on `ssh_port`.
   - **Who:** tries `ssh -i ~/homelab/.ssh/k8s-ansible homelab@<endpoint>`. If that works, the node is hardened and Ansible
     connects as `homelab`. Otherwise it records the host key and connects as `bootstrap_user` with the password.
2. **Hostname**: set to the inventory name, and `/etc/hosts` updated to match.
3. **`users`**: first checks that `secrets.sops.yaml` holds the keys the controller uses, and stops if not: installing
   others would lock you out. Then creates `admin` (your key, sudo with password) and `homelab` (Ansible key, passwordless sudo).
4. **`base_hardening`**: package upgrades, chrony (with `chrony-wait`, so `time-sync.target` means synced) and, on
   the Pis, `fake-hwclock`, since they have no battery-backed clock. Also unattended upgrades (Debian security and Tailscale only, no
   reboots: monthly patching is [K8S_PATCHING.md](./K8S_PATCHING.md)), sysctls, auditd, Discord notifications. It also
   moves sshd to `ssh_port` and switches it to **key-only with no root login** and asserts the effective `sshd -T` matches. The play then
   reconnects as `homelab` with the key.
5. **`nvme_storage`**: `k8s_data` nodes, only when `nvme_enabled: true`.
   **`argon_case`**: Pis with `argon_case: v2|v3`. Runs Argon's pinned installer once (power button and fan daemon,
   i2c, Pi 5 NVMe/PCIe settings), sets the fan curve, and reboots if `config.txt` changed.
6. **`laptop_power`** (tag `laptop`): laptop-01 only. The lid switch is ignored, the sleep targets are masked so it
   can never suspend, and the battery charge is capped at 80% if the firmware allows it. A power monitor posts site power loss and restore to Discord, and shuts down
   cleanly at 15% battery.
   **`wake_on_lan`** (tag `wol`): arms Wake-on-LAN on nodes with `wol_mac` (laptop-01, which has no AC power-on), and
   has the Pis wake them after every boot. `playbooks/wake.yml` wakes them on demand and waits for a ping. See
   [K8S_SITE.md](./K8S_SITE.md).
7. **`tailscale`**: installs it from the Debian repo, then joins the tailnet with a freshly minted, single-use,
   tagged auth key. It also applies `tailscale_advertise_routes`: laptop-01's Gateway /32 always, and the site
   subnet route with `tailscale_subnet_router`.
   > **Route approval.** Advertising a route doesn't enable it: it shows as *Awaiting Approval* under the
   > machine's **Subnets** in the Tailscale admin console until someone approves it. The policy auto-approves
   > nothing. Approve laptop-01's **Gateway /32** once: it's the admin path to `*.home`, HTTPS only
   > ([REMOTE_ACCESS.md](./REMOTE_ACCESS.md#-admin-path-to-authhome)). Leave the **site subnet** unapproved while
   > nothing needs it (see "Router UI" in K8S_SITE.md): everything here reaches the nodes by MagicDNS name, and
   > playbooks stop while it's approved. Approve it only when a tailnet device at home has to reach other site LAN
   > IPs directly, and check that no Tailscale client *on the site LAN* accepts routes (Windows and
   > macOS do by default), or it would send local LAN traffic via laptop-01. The k8s nodes don't accept routes
   > (`tailscale_accept_routes: false`), so approving it doesn't change cluster traffic.
   **`node_network`**: Wi-Fi off where `node_disable_wifi`, and a static `node_ip` when `node_network_static`
   (remote site, [K8S_SITE.md](./K8S_SITE.md)). Reboots the node once if its address changes.
8. **`firewall`**: UFW default-deny inbound; SSH allowed from the LAN and the tailnet. A 5-minute auto-rollback guards
   against lockout.

</details>

---

## ✅ Verify

```bash
ssh -p <ssh_port> -i .ssh/k8s-ansible homelab@<laptop-01 IP> hostname    # → laptop-01, no password
ssh -p <ssh_port> -o PubkeyAuthentication=no admin@<laptop-01 IP>    # → Permission denied (publickey)
ssh -p <ssh_port> -i .ssh/k8s-ansible homelab@<laptop-01 IP> ping -c2 <rpi-03 IP>   # nodes reach each other (M1 exit)
ansible-playbook playbooks/bootstrap.yml --limit laptop-01        # re-run: probe says "hardened", no prompt
```

---

## ➕ Adding a fresh node at the site

A newly imaged node at the site is on a DHCP address and not on Tailscale yet, so the controller at home can only
reach it through laptop-01's subnet route.

1. **Open the route** (break-glass, [K8S_SITE.md](./K8S_SITE.md#️-router-ui)): push the policy with
   `-e tailscale_site_lan_access=true`, then approve `lan_subnet` under laptop-01's **Subnets** in the Tailscale admin
   console. From WSL, `ping` a site LAN address to check. Reverse both when the node is on the tailnet.
2. **Find and identify it**:
   ```bash
   ansible-playbook playbooks/identify_nodes.yml                                 # SSH hosts on the site LAN, Pi MACs marked
   ansible-playbook playbooks/identify_nodes.yml -e identify_ips=<ip1>,<ip2>     # model, hostname, disks, Argon case
   ansible-playbook playbooks/identify_nodes.yml -e identify_ips=<ip1> -e blink=<ip1>   # flash its LED to find the box
   ```
   The imaged hostname doesn't matter: the bootstrap renames the node to its inventory name. Which address you give
   which name is the mapping.
3. **Inventory**: uncomment or add the node in `inventories/k8s.yml` and create `host_vars/<node>.yml` (`argon_case`
   only where the identify run found the case, `bootstrap_address: "{{ dhcp_<node> | default('') }}"`).
4. **`overrides.yml`**: a static `ip_<node>` outside the site DHCP pool, and `dhcp_<node>` set to its current address.
   If the router already reserves the node's address, set `ip_<node>` to that and skip `dhcp_<node>` and
   `bootstrap_address`: the probe reaches it on `node_ip` directly.
5. **Bootstrap, then join**:
   ```bash
   ansible-playbook playbooks/bootstrap.yml --limit <node>   # reached on dhcp_<node>, moved to ip_<node>, then via Tailscale
   ansible-playbook playbooks/cluster.yml                    # no --limit: the other nodes' UFW must trust the new IP
   ansible-playbook playbooks/cluster_status.yml -e connectivity_test=true
   ```
6. **Close up**: un-approve the site subnet route (the Gateway /32 stays), push the normal policy
   (`tailscale_admin.yml -e confirm=true`), and delete the `dhcp_<node>` lines.

---

## 💬 Changing a Discord webhook

The webhook URLs are written into scripts on the nodes and the controller, so a new value does nothing until you
merge it and redeploy. A sender with no entry of its own posts to `vault_discord_alerts_webhook`, and most senders
ignore a failed post, so check the entries first. Neither command prints a URL:

```bash
F=inventories/group_vars/all/secrets.sops.yaml
# Seven names, each with 200. It only reads the webhooks, so nothing is posted.
sops -d $F | grep '^vault_discord_webhook_' | tr -d "\"'" | while read -r k u _; do
  printf '%s ' "$k"; printf 'url = "%s"\n' "$u" | curl -s -o /dev/null -w '%{http_code}\n' -K -; done
# URLs used more than once: 0, or 1 if the fallback shares one of the seven.
sops -d $F | grep '^vault_discord_' | tr -d "\"'" | awk '{print $2}' | sort | uniq -d | wc -l
```

Then redeploy the senders that changed:

```bash
ansible-playbook playbooks/bootstrap.yml --tags notify          # boot, shutdown and SSH logins on the nodes
ansible-playbook playbooks/bootstrap.yml --tags laptop,wol      # site power, Wake-on-LAN
ansible-playbook playbooks/cluster.yml --tags etcd_backup       # etcd snapshot failures
ansible-playbook playbooks/controller.yml -K --tags client      # playbook run summaries
ansible-playbook playbooks/controller.yml -K --tags dev_wsl     # SSH logins to WSL
```

`bootstrap.yml` reads its own webhook straight from the file, so that one needs no redeploy.

---

## 🩺 Troubleshooting

<details>
<summary>Symptoms and fixes</summary>

- **`Connection reset by peer` / `kex_exchange_identification` after a few failed logins**: OpenSSH 10's
  `PerSourcePenalties` briefly blocks your IP. Wait about a minute and re-run.
- **`root@…: Permission denied (publickey)`** after hardening is expected: root login is off. Log in as `admin` with
  `.ssh/k8s-admin`, or as `homelab` with `.ssh/k8s-ansible`, on `ssh_port`.
- **`Connection refused` on `ssh_port` for a fresh node**: the probe handles this by falling back to
  `fallback_ssh_port`. If it still fails, check `ssh_port`/`fallback_ssh_port` in `overrides.yml`.
- **`nvme_storage` stops with "partitioned or mounted elsewhere"**: by design, so it can't format a disk that may hold
  data or the OS. Check `lsblk -f`; wipe the disk deliberately (`wipefs -a`) only if its contents aren't needed, or set
  `nvme_enabled: false`. rpi-03 hit this on its first run: its NVMe still held an old Raspberry Pi OS image
  (`bootfs` + `rootfs` partitions), which was checked, wiped and then formatted by the role.

</details>
