# Homelab TODO

Open tasks for this repo only. Finished work is in the git history. What runs in the cluster is tracked in
[homelab-cluster](https://github.com/GreenMachine582/homelab-cluster).

The nodes are in [NODES.md](./NODES.md), the playbooks in [README.md](./README.md).

## Tasks

Generated from [`tasks.toml`](./tasks.toml) by `rk tasks render`: edit that file, not this block.

<!-- >>> repo-kit: tasks -->
## Cloudflare and Tailscale admin as code

The Tailscale policy is already code (`tailscale_admin.yml`). The Cloudflare security rules are still made by hand
in the dashboard (homelab-cluster `docs/CLOUDFLARE.md` › Rules). This phase brings them into git the same way.

Done when the Cloudflare custom and rate limiting rules are applied from git, and the dashboard holds no rule git doesn't

- [ ] **(lead)** cloudflare_admin.yml: Cloudflare security rules from git
<!-- <<< repo-kit: tasks -->
