# 🏠 Network

Reference for the nodes' addresses, Tailscale and its ACLs. The remote site's LAN, router and access paths are in
[K8S_SITE.md](./K8S_SITE.md); the cluster's own networking (Cilium, the Gateway) is in
[K8S_CLUSTER.md](./K8S_CLUSTER.md).

**Quick links:** [🌐 IP Assignments](#-ip-assignments) · [🔒 Tailscale](#tailscale)

---

## 🌐 IP Assignments

| Node        | IP var         | Role                                   |
|-------------|----------------|----------------------------------------|
| `laptop-01` | `ip_laptop_01` | Control plane, Tailscale subnet router |
| `rpi-01`    | `ip_rpi_01`    | Worker                                 |
| `rpi-02`    | `ip_rpi_02`    | Worker, backup drive                   |
| `rpi-03`    | `ip_rpi_03`    | Worker, database node (NVMe)           |

IP values and `lan_subnet` are defined in `inventories/group_vars/all/overrides.yml` (gitignored). `main.yml` holds
`EDIT_BEFORE_USE` placeholders; `overrides.yml` overrides them with real values. When IPs change, update
`overrides.yml` only. The nodes get static addresses from `roles/node_network` (`node_network_static`,
[K8S_SITE.md](./K8S_SITE.md#-site-lan)).

---

## Tailscale

### Mode

Tailscale is installed on **every node** individually, by the `tailscale` role. Each node has its own Tailscale IP and
keeps a direct encrypted connection to the Tailscale coordination server, independently of the other nodes, so a node
going dark doesn't affect SSH to the others. LAN access (direct IP on `ssh_port`) remains available regardless.

`laptop-01` additionally runs as a **subnet router**, advertising two routes: the cluster Gateway's IP as a /32, and
(break-glass only) the site LAN.

### ACLs

The tailnet policy is **code**: `tailscale/policy.hujson.j2`, validated and pushed by
`playbooks/tailscale_admin.yml` (dry run by default, `-e confirm=true` to apply). Don't edit the policy in the admin
console: the next push overwrites it. Summary:

| Source              | Destination                  | Ports                    | Reason                                   |
|---------------------|------------------------------|--------------------------|------------------------------------------|
| `autogroup:member`  | `autogroup:self`             | all                      | Your own devices reach each other        |
| `autogroup:admin`   | `tag:homelab`                | `ssh_port`, 22, 6443     | Ansible/admin SSH (22 = fresh nodes), kubectl |
| `autogroup:admin`, `tag:dev-pc` | `gateway_lan_ip` (/32 route) | 443        | `auth.home` admin path, other `*.home` names |
| `autogroup:admin`, `tag:dev-pc` | site `lan_subnet` (route)    | all        | Break-glass only (`tailscale_site_lan_access`): router UI, nodes not on the tailnet yet |
| (everything else)   |                              |                          | Denied: nodes can't reach your devices   |

`tag:homelab` is owned by `autogroup:admin`. laptop-01 advertises two routes, and the policy auto-approves neither
(no `autoApprovers`: one for `tag:homelab` would let any tagged node advertise the same prefix). Approve the Gateway's
/32 once by hand; see [REMOTE_ACCESS.md](./REMOTE_ACCESS.md#-admin-path-to-authhome). The site /24 is break-glass:
turn on its ACL rule (`-e tailscale_site_lan_access=true`) and approve the route in the console, then reverse both,
so that access is off by default. SSH port forwarding is off on
the nodes (`ssh_allow_tcp_forwarding`), which leaves the route as the only way in. The site
route must never overlap the home LAN; the `tailscale` role refuses to advertise `home_lan_subnet`. While the /24
is approved, SSH from the controller to the nodes breaks in ways that look like a refused key, so every playbook that
probes the nodes (`playbooks/tasks/probe_ssh.yml`: bootstrap, cluster, k8s_upgrade, patching, cluster_status and the
rest) stops at the start until you disable it;
`-e allow_site_route=true` overrides that for deliberate break-glass work. The Gateway /32 doesn't trip this. See
[K8S_SITE.md](./K8S_SITE.md) for the remote-site access paths, including break-glass SSH certificates.

### Key Rotation

Nodes join with **single-use, one-hour** auth keys that the `tailscale` role mints through the nodes' OAuth client
(`vault_tailscale_oauth_client_id` / `_secret`), so there's no stored auth key to rotate. Rotate the OAuth client
secrets (nodes' and admin) in the admin console, then update `secrets.sops.yaml` in a PR:

```bash
sops inventories/group_vars/all/secrets.sops.yaml
```

### MagicDNS

Tailscale MagicDNS resolves node hostnames (for example `rpi-03`) to Tailscale IPs automatically for devices on the
tailnet. Ansible and `ssh <node>` use these names (`<node>.<tailnet>.ts.net`).
