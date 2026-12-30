# Troubleshooting

Common issues and diagnostic commands for the Ansible side: SSH, playbooks and Tailscale. Cluster problems (kubelet,
Cilium, Flux, etcd, the backup drive) are in [K8S_CLUSTER.md](./K8S_CLUSTER.md#-troubleshooting), and bootstrap
problems in [K8S_BOOTSTRAP.md](./K8S_BOOTSTRAP.md#-troubleshooting).

**Quick links:** [🩺 General Diagnostics](#-general-diagnostics) · [🔑 SSH & Connectivity](#-ssh--connectivity) · [⚙️ Ansible](#-ansible) · [🔒 Tailscale](#-tailscale)

---

## 🩺 General Diagnostics

Run these from WSL on the main PC, in `~/homelab`:

```bash
ansible k8s -m ping                                # can Ansible reach every node?
ansible-playbook playbooks/cluster_status.yml      # read-only: nodes, kubelet, Cilium, Gateway
```

On a node (`ssh rpi-03`, set up by `controller.yml`):

```bash
systemctl status tailscaled kubelet containerd     # services
df -h && free -h                                   # disk and memory
journalctl -n 100 --no-pager                       # recent logs, all units
```

---

## 🔑 SSH & Connectivity

### Cannot SSH to a node

> **Run this from the WSL controller**, where `.ssh/` and the keys live. They are never copied onto any node.

**Check 1 — Is the node reachable?**
```bash
ping <node-ip-or-hostname>
```

If no ping response: check the node is powered on, Ethernet is connected, and the router shows a DHCP lease.

**Check 2 — Is SSH running?**
```bash
ssh -v admin@<node-ip-or-hostname>
```

Verbose output will indicate whether the connection is refused (service down) or timing out (network issue).

**Check 3 — Are you using the right key?**
```bash
ssh -p <ssh_port> -i .ssh/k8s-admin admin@<node-ip-or-hostname>    # your interactive admin key
ssh -p <ssh_port> -i .ssh/k8s-ansible homelab@<node-ip-or-hostname>   # the Ansible key
```

**The SSH keys' old names.** Until 31 Dec 2026 they were `homelab-edge` and `homelab`. A controller that still has those needs
this once, in `~/homelab`. The nodes don't change: they know the keys, not their file names.
```bash
for s in "" .pub; do mv -n .ssh/homelab-edge$s .ssh/k8s-admin$s; mv -n .ssh/homelab$s .ssh/k8s-ansible$s; done
ansible-playbook playbooks/controller.yml -K --tags ssh_config    # so `ssh rpi-03` uses the new name
```

**Tip — stop passing `-p`/`-i` every time:** `controller.yml` writes `~/.ssh/config.d/homelab` (included from
`~/.ssh/config`), so `ssh rpi-03` logs in as `admin` with the right key and port, by MagicDNS name. Re-run just
that part with `-K --tags ssh_config`. It needs the controller joined to the tailnet.

### SSH connects, then stalls

The probe stops with "the SSH login didn't finish within 30 seconds", or `ssh` hangs and ends with `Connection closed`
after two minutes. If every node does it, WSL is probably dropping large packets. Compare a small and a large ping:

```bash
ping -c 2 -W 2 -M do -s 1000 <node>.<tailnet>.ts.net    # answers
ping -c 2 -W 2 -M do -s 1252 <node>.<tailnet>.ts.net    # no answer: large packets are dropped
cat /sys/class/net/eth0/mtu                             # should be 1500
```

WSL can start with `eth0` at 1280, the MTU of the Windows Tailscale adapter. Tailscale in WSL needs up to 1360: its own
1280-byte packets plus the encryption around them. `homelab-wsl-mtu.service` sets 1500 at every boot:

```bash
sudo systemctl restart homelab-wsl-mtu                             # fix it now
ansible-playbook playbooks/controller.yml -K --tags dev_wsl        # install the service
```

If `eth0` is already at 1500, a network in between needs a smaller size: lower `dev_wsl_mtu` in `overrides.yml`, not
below 1360. If only one node stalls, check `journalctl -u ssh` on it.

### Ansible cannot reach a node

```bash
# Test connectivity
ansible-playbook playbooks/run.yml -e target=<node> -e cmd=true

# Run with verbose output
ansible-playbook playbooks/cluster_status.yml -vvv
```

Common causes: wrong `ip_*` in `overrides.yml`, SSH key not deployed to the node, the site route approved
(see [Playbook stops: "site LAN route is approved"](#playbook-stops-site-lan-route-is-approved)).

**Ad-hoc `ansible` says UNREACHABLE but playbooks work:** ad-hoc commands connect to `ansible_host`, which is the LAN
`node_ip` (`inventories/k8s.yml`). Only playbooks run the probe (`playbooks/tasks/probe_ssh.yml`), which switches to
the Tailscale name. Off the site LAN, use `playbooks/run.yml` instead:

```bash
ansible-playbook playbooks/run.yml -e target=rpi-02 -e cmd='uptime'
```

---

## ⚙️ Ansible

### Playbook fails mid-run

Ansible is idempotent — re-running a playbook is always safe. Fix the underlying issue and re-run:

```bash
ansible-playbook playbooks/<playbook>.yml
```

To resume from a specific task after a failure:

```bash
ansible-playbook playbooks/<playbook>.yml \
  --start-at-task "Task name here"
```

### Secrets aren't decrypted

**`secrets.sops.yaml wasn't decrypted`**: the `community.sops` collection is missing. Run
`ansible-galaxy collection install -r requirements.yml` from the repo root. On a new controller, run
`scripts/bootstrap-controller.sh` instead ([K8S_BOOTSTRAP.md](./K8S_BOOTSTRAP.md#-before-the-first-run)): it
installs `sops` and the collections, and says what else is missing.

**`Failed to get the data key`, or `sops` not found**: check that `sops` runs and that your age key is in place:

```bash
sops -d inventories/group_vars/all/secrets.sops.yaml >/dev/null && echo OK
```

If the key at `~/.config/sops/age/keys.txt` is lost, restore it from the offline backup
([Age keys](./K8S_CLUSTER.md#️-age-keys)). The encrypted file itself is in git.


### "sudo: a password is required" during bootstrap

`bootstrap.yml` logs in as `bootstrap_user` (default `admin`) with a password and asks for it once. `sudo` uses the
same password. If it still fails, the node's user has no sudo rights. See
[K8S_BOOTSTRAP.md](./K8S_BOOTSTRAP.md#-before-the-first-run) (item 4, install user). After bootstrap, playbooks use the
`homelab` user with passwordless sudo.

---

## 🔒 Tailscale

> See [NETWORK.md](./NETWORK.md#tailscale) for the ACL policy.

### Node not appearing in Tailscale admin console

```bash
systemctl status tailscaled
journalctl -u tailscaled --no-pager -n 50
```

Common cause: the node's registration was deleted or otherwise desynced server-side (e.g. by hand
in the admin console) while its local `tailscaled` never found out — it still reports itself
connected from cached local state. `roles/tailscale/tasks/main.yml` detects this by checking
`tailscale status --json`'s `BackendState`/`Self.Online` fields, not just the process exit code,
so an ordinary re-run should now self-heal it:

```bash
ansible-playbook playbooks/bootstrap.yml --limit <node> --tags tailscale
```

If that doesn't clear it (e.g. on code predating this check), force it manually:

```bash
sudo tailscale logout
```

then re-run the same playbook — the local exit code will now correctly show non-zero, and the
role will mint a fresh key and re-authenticate. Only fall back to
`sudo tailscale up --authkey=<new-key>` (a manually minted key from the admin console) if the
OAuth-driven path itself is unavailable.

### Play fails with "A Tailscale device named '<host>' already exists in the tailnet"

This is an intentional guard (`roles/tailscale/tasks/main.yml`), not a bug — a different failure
mode from the one above. It only fires when a node's local Tailscale state was lost (SD re-flash,
wiped `tailscaled.state`, manual `tailscale logout`) *and* its old device registration is still
sitting in the tailnet. Left unhandled, the next `tailscale up` would silently register a
*second* device and Tailscale would rename the new one to `<hostname>-1` — leaving the old entry
orphaned, permanently offline, and confusing. The *other* section above ("Node not appearing") is the opposite shape: the old
registration is already gone, but the node's local state never noticed and stayed silent instead
of failing loudly — that's what the `BackendState`/`Self.Online` check now catches.

Fix: delete the stale device shown in the error message at
`login.tailscale.com/admin/machines`, then re-run the playbook.

### Cannot reach a node over Tailscale

**Check 1 — Is the node connected?**
```bash
tailscale status
```

All nodes should appear with a direct connection. If a node is missing, SSH to it over LAN and check:

```bash
ssh -p <ssh_port> -i .ssh/k8s-admin admin@192.168.1.<x>
systemctl status tailscaled
journalctl -u tailscaled --no-pager -n 50
```

**Check 2 — Has the auth key expired?**

Same fix as [Node not appearing in Tailscale admin console](#node-not-appearing-in-tailscale-admin-console) above — re-authenticate with a new key and update `secrets.sops.yaml` if the OAuth client changed.

**Check 3 — ACL blocking the connection?**

Review ACLs in the Tailscale admin console. See [NETWORK.md](./NETWORK.md#acls) for the policy. Remember that each 
node has its own Tailscale IP — ensure ACL rules reference node IPs or tags directly, not just the subnet route.

### `*.home` (auth.home, Grafana) doesn't load from home

From home, `*.home` goes over laptop-01's Gateway /32 route ([REMOTE_ACCESS.md](./REMOTE_ACCESS.md#-admin-path-to-authhome)).
`ansible-playbook playbooks/cluster_status.yml` tells "no route" from "Gateway broken". Check, in order:

1. **The route is approved:** Tailscale console → Machines → laptop-01 → Edit route settings. `gateway_lan_ip/32`
   is ticked. A new or changed Gateway IP needs approving again.
2. **laptop-01 advertises it:** `tailscale status` on the PC lists laptop-01 as serving it. If not, check
   `gateway_lan_ip` in `overrides.yml` and run `bootstrap.yml --limit laptop-01 --tags tailscale`.
3. **The policy is pushed:** `tailscale_admin.yml -e confirm=true` after any change to `gateway_lan_ip`.
4. **Your device accepts routes:** on by default on Windows, macOS and phones; Linux needs
   `tailscale set --accept-routes`.
5. **Both nodes are up:** laptop-01 routes, and rpi-03 holds the Gateway IP.
6. **"Flow does not apply to current user"** on auth.home: all tailnet traffic arrives from laptop-01's LAN IP, so
   failed logins there lower one shared reputation score. Clear it in Admin → Customization → Reputation scores
   (from the site LAN), or with `ak shell` (homelab-cluster `docs/AUTHENTIK.md`).

Don't approve the site /24 to work around this: it opens every site device, and playbooks stop while it's on.

### Playbook stops: "site LAN route is approved"

`playbooks/tasks/probe_ssh.yml` refuses to run while laptop-01's site subnet route is approved, because SSH to the
nodes then fails like a refused key. Disable the route (Machines → laptop-01 → Edit route settings), then re-run.
For deliberate break-glass work, add `-e allow_site_route=true`.
