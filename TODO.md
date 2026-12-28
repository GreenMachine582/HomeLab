# Homelab TODO

Open tasks only. Completed tasks are tracked via git history — this file holds only pending work.

Node roles, ports, and playbook commands are in [CLAUDE.md](./CLAUDE.md), [NODES.md](./NODES.md), and [docs/NETWORK.md](./docs/NETWORK.md). The staged roadmap below follows [docs/consolidated_brief.md](./docs/consolidated_brief.md) §8 — design rationale for the polyrepo migration is in [docs/repo_split_brief.md](./docs/repo_split_brief.md), and for the device/topology model in [docs/topology_data_brief.md](./docs/topology_data_brief.md).

## Tasks

Generated from [`tasks.toml`](./tasks.toml) by `rk tasks render`: edit that file, not this block.

<!-- >>> repo-kit: tasks -->
## repo-kit adoption and update flow

HomeLab moves to repo-kit's `main-only` flow: every PR into `main`, releases as release-please PRs. Then the update path
for the cluster gets the pieces it lacks: Renovate's cloudflared checksum commit that CI accepts, a real
`kubeadm upgrade` for Kubernetes patch releases, and earlier notice of pending OS updates.

Done when Renovate PRs into main pass their checks without help, and a Kubernetes patch release rolls out with k8s_upgrade.yml

- [ ] **(you)** Install the Apps, run rk configure and rk github apply
- [ ] **(lead)** Commit cloudflared checksums with gth-pr-bot on workflow_run
- [ ] **(lead)** k8s_upgrade.yml: kubeadm upgrade, control plane first, node by node
- [ ] **(you)** Merge #57 (Kubernetes 1.36.7), then run k8s_upgrade.yml
- [ ] **(lead)** Earlier update notice: k8s patch PRs, Tailscale origin, security pending

## Cloudflare and Tailscale admin as code

The Tailscale policy is already code (`tailscale_admin.yml`). The Cloudflare security rules are still made by hand
in the dashboard (homelab-cluster `docs/CLOUDFLARE.md` › Rules). This phase brings them into git the same way.

Done when the Cloudflare custom and rate limiting rules are applied from git, and the dashboard holds no rule git doesn't

- [ ] **(lead)** cloudflare_admin.yml: Cloudflare security rules from git
<!-- <<< repo-kit: tasks -->

## Stage 0 — Done (baseline)

Mechanism built in-place (`deploy-service` + `services.yml` + Infisical injection + hooks executing); `homelab-edge-services` live (edge Phase 4 complete); observe/camunda/n8n repos extracted, registered, retired from monorepo; Authentik repo + compose + docs; bootstrap playbooks aligned; `topology.yml` v1 + resolver + inventory generation + `device:` migration; `ADDR_<REPO>` injection implemented additively.

## Stage 1 — Done (observe live)

`homelab-observe` bootstrapped and `homelab-observe-services` deployed; all endpoints
(Grafana, Prometheus, Loki, Alertmanager, ntfy, Uptime Kuma, Portainer) verified live.
Along the way: root-caused and fixed a stuck-transport bug blocking Alertmanager→Discord
delivery (`/-/reload` can't clear it, only a full restart), removed the permanently-false
`ContainerDown` alert (no cAdvisor deployed anywhere to supply the metric it depended on),
and added Alertmanager self-monitoring (`AlertmanagerNotificationsFailing` → ntfy fallback,
since a Discord-outage alert can't rely on Discord).

## Stage 2 — Hardware intake & topology v2 *(pc-01/laptop-01 prep blocked on hardware; data-tier topology slice done)*

- [ ] pc-01 prep: enable IGD/primary-display in BIOS, pull the RX 580, Debian 13 netinstall, verify `/dev/dri` + `alx` NIC
- [ ] laptop-01 prep: Debian 13 netinstall (no DE), `HandleLidSwitch=ignore`, mask sleep/suspend/hibernate targets, cap battery charge, USB-C GbE adapter
- [x] `topology.yml`: re-role rpi-03 → `homelab-data-01`, add `data` host_role; regenerate + swap inventory
- [ ] `topology.yml`: add pc-01/laptop-01, add `media` host_role *(blocked on hardware)*
- [ ] Clear the stale `homelab-svc-01` Tailscale machine entry before pc-01 joins the tailnet
- [x] Wire `data` host_role into `bootstrap_node.yml` (valid-nodes check; firewall rules via `inventories/group_vars/data.yml`)
- [ ] Wire `media` host_role into `bootstrap_node.yml` *(blocked on pc-01)*
- [x] Update `services.yml` `device:` values for `camunda-platform`/`n8n-automation` → `pc-01` (pending Stage 3 — fails loudly rather than misdeploying, since pc-01 isn't in `topology.yml` yet)
- [ ] Add an `authentik-sso` entry to `services.yml` targeting pc-01 (repo isn't registered there yet)

## Stage 3 — svc-heavy live on pc-01 *(was Milestone B + D1/D2 verify + E2–E5)*

- [ ] Merge `wip/svc` into main (keep main's TODO.md — this file — then re-baseline against it)
- [ ] Bootstrap pc-01
- [ ] Deploy-verify `camunda-platform`, `n8n-automation`
- [x] discord-gateway keep/remove decision — **removed** (Oct 2026); code deleted, no tag or repo
- [ ] Bootstrap-lock signaling — Ansible + Camunda BPMN sides land together; endpoint targets pc-01 (`{{ ip_svc_01 }}` reconciled to resolve from `topology.yml`)
- [ ] Authentik: proxy outpost on `homelab-edge-services`, `group_vars/edge.yml` update, `services.yml` entry, deploy-verify

## Stage 4 — Data tier on rpi-03 *(was G7; needs Stage 2, not Stage 3)*

- [ ] Re-bootstrap rpi-03 as `homelab-data-01` (`data` host_role, NVMe layout) — `roles/nvme_storage` + `host_vars/homelab-data-01.yml` are ready; blocked on the node being physically reachable
- [x] Decide Redis isolation: **ACL users** — `deploy_service/provision.py::provision_redis()` already implements per-service ACL users with key-prefix restriction; `homelab-data-services`'s README documents it as the working default. Not actually undecided; the old "decision gate" framing was stale.
- [x] Create `homelab-data-services` repo (Postgres 16 + Redis 7, Tailscale-bound) — scaffolded and registered in `services.yml` (`device: rpi-03`); not deployable yet — `secrets.yml` still needs to be added by hand, and `homelab-data-01` isn't bootstrapped
- [x] Implement `requires:` provisioning — `deploy_service/provision.py` (Postgres role/DB + Redis ACL user, idempotent) is implemented and unit-tested (`tests/test_provision.py`), wired into `cli.py`
- [ ] Prove `requires:` provisioning against a live throwaway service (needs `homelab-data-01` bootstrapped first)
- [x] Backup job (local half): `homelab-data-services/scripts/backup.sh` — nightly `pg_dump` + Redis RDB snapshot → NVMe staging + ntfy alert on failure
- [ ] Backup job (remote half): push to pc-01 `/srv/backups` — wired via `BACKUP_REMOTE_HOST` (no-ops until set), activates once pc-01 exists (Stage 3)

## Stage 5 — Co-residency & host agents *(was G5, G6)*

- [ ] Drop `container_name:` across service repos; add port-collision pre-flight; role-prefix group_vars
- [ ] Extract `homelab-host-agents`; deploy once per device (5 devices); drop bootstrap-compose duplicate
- [ ] Confirm which node-exporter is actually running on edge today (superseded by the host-agents extraction)

## Stage 6 — Consumers onto data tier *(was G8)*

- [ ] n8n: add `requires:` block, redeploy
- [ ] Authentik: blank `COMPOSE_PROFILES`, point at data tier via `requires:` (zero repo changes)
- [ ] Optional: n8n queue mode (Redis broker on data tier, workers on pc-01)

## Stage 7 — Addressing & cleanup *(was G9, G10)*

- [ ] Verification gates: tailnet ping mesh + in-container MagicDNS resolution (Pi-hole/edge is the suspect device; fallback is pre-decided)
- [ ] Migrate remaining `IP_*` consumers (edge Caddyfile) to `ADDR_<REPO>`; delete `/prod/network/IP_*`
- [ ] Drop `target_node:` fallback; add no-embedded-DB lint; collapse NODES.md tables; retire moved host_vars

## Stage 8 — Applications & media *(was B2/svc-02/svc-03 + #35)*

- [ ] `greentechhub` repo (Django/Celery), `requires:` from day one, deploy → laptop-01
- [ ] `jellyfin-media` repo: QSV (`/dev/dri`), library on 1 TB HDD, deploy → pc-01
- [ ] Optional: *arr stack alongside Jellyfin
- [ ] Deploy start/end notifications in the n8n Phase-4 workflow (ntfy + Discord) — prereqs: Stage 1 (ntfy) + webhook wiring

## Open decisions

See [docs/consolidated_brief.md](./docs/consolidated_brief.md) §10 for full context.

- BottleBot: still get built? If so, device = laptop-01 headroom
- PSU trust on pc-01 (Litepower Gen 2) — replace preemptively or on first symptom
- Media library growth — 1 TB HDD is a starting point, H110M has 4× SATA + spare bays
- Port pre-flight scope, DNS-level service names — deferred, unchanged
- NODES.md / CLAUDE.md refresh — at Stage 2, alongside `topology.yml` v2
