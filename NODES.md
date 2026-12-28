# Nodes Reference

The four Kubernetes nodes. Their settings live in `inventories/k8s.yml` and `inventories/host_vars/<node>.yml`;
addresses are in [docs/NETWORK.md](./docs/NETWORK.md), and bootstrapping in [docs/K8S_BOOTSTRAP.md](./docs/K8S_BOOTSTRAP.md).

| Node        | Role                                   | Hardware                             | Storage and case                          | Envoy |
|-------------|----------------------------------------|--------------------------------------|-------------------------------------------|-------|
| `laptop-01` | Control plane, Tailscale subnet router | Old laptop (amd64), Debian 13, wired | Lid closed, battery charge limit and power monitor (`roles/laptop_power`) | yes |
| `rpi-03`    | Worker, database node                  | Raspberry Pi 5 8 GB                  | 2 TB NVMe at `/mnt/nvme`, Argon V3        | yes |
| `rpi-01`    | Worker                                 | Raspberry Pi 4 2 GB                  | SD card, no case                          | no  |
| `rpi-02`    | Worker, backup drive                   | Raspberry Pi 4 8 GB                  | SD card, USB HDD at `/mnt/backup`, Argon ONE V2 | no  |

**Groups** (`inventories/k8s.yml`): `k8s` contains `k8s_control_plane` (`laptop-01`), `k8s_workers` (`rpi-03`, `rpi-01`,
`rpi-02`), `k8s_data` (`rpi-03`) and `k8s_backup` (`rpi-02`).

**Envoy:** the Pi 4 kernel's 39-bit address space can't run Envoy, so `rpi-01` and `rpi-02` are labelled
`homelab/l7-proxy=unsupported`: no Gateway or L7-policed pods there (`cilium_l7_proxy: false` in their host vars).

**Control plane:** `laptop-01` keeps its `NoSchedule` taint. It has no Wake-on-LAN of its own (no AC power-on in its
BIOS), so the Pis wake it (`roles/wake_on_lan`, `playbooks/wake.yml`).

**Database node:** `rpi-03` is labelled `homelab/role=data` and `homelab/storage=nvme`, and holds the local PVs under
`/mnt/nvme/k8s`. It carries no taint; see [docs/K8S_CLUSTER.md](./docs/K8S_CLUSTER.md#-what-you-get).
