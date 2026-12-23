# 🩹 Patching the cluster nodes

Runbook for `playbooks/patch_nodes.yml`: OS updates on laptop-01 and the Pis, one node at a time, with a drain and
reboot only where needed. Run it **monthly** (first Saturday) and **straight away** when a security advisory lands for
Debian, Raspberry Pi OS, OpenSSH, the kernel or another package on the nodes.

Kubernetes itself moves with `playbooks/k8s_upgrade.yml` instead ([⬆️ Kubernetes upgrades](#️-kubernetes-upgrades)).

Everything runs from **WSL on the main PC**, in the `~/homelab` clone, like [K8S_BOOTSTRAP.md](./K8S_BOOTSTRAP.md).

**Quick links:** [🔄 What patches what](#-what-patches-what) · [▶️ Run](#️-run) · [⚙️ What it does](#️-what-it-does) ·
[⏱️ What to expect](#️-what-to-expect) · [✅ Verify](#-verify) · [⬆️ Kubernetes upgrades](#️-kubernetes-upgrades) ·
[🩺 Troubleshooting](#-troubleshooting)

---

## 🔄 What patches what

| What | How | Reboots |
| --- | --- | --- |
| Debian security updates | `unattended-upgrades`, daily, set by `base_hardening`. `patch_nodes.yml --tags report` shows `security pending: N` per node: anything but 0 means it's lagging | Never |
| Tailscale (`tailscale`) | `unattended-upgrades`, daily: `origin=Tailscale` from `unattended_upgrades_extra_origins` (`base_hardening`, `/etc/apt/apt.conf.d/52homelab-unattended`) | Never (tailscaled restarts) |
| Raspberry Pi archive packages: kernel, the `+rpt` libc, firmware, bootloader | Only `patch_nodes.yml`, monthly or on an advisory: unattended-upgrades doesn't take that archive, so a Pi kernel or libc fix waits for a run | When needed |
| Everything else from Debian (point releases, non-security updates) | `patch_nodes.yml`, monthly or on an advisory | When needed |
| containerd.io | Held (decision 27). `patch_nodes.yml -e patch_held=true` moves it to the newest patch release of `containerd_version` (`group_vars/k8s.yml`), never to a new minor | Yes |
| kubelet, kubeadm, kubectl | Held (decision 27). Never moved by patching. A patch release arrives as a Renovate PR straight away (no dashboard approval, no automerge); after merging, `k8s_upgrade.yml` moves the nodes to `k8s_version`, control plane first | No (drained, kubelet restarts) |
| Cluster images and charts, controller tools (sops, cilium-cli, flux, cloudflared) | Renovate PRs in homelab-cluster and HomeLab. Minor and patch automerge after 3 days, weekdays 09:00–17:00; majors, 0.x and flux wait for review | Never (pods roll) |
| Held versions: Kubernetes minor, containerd minor, Cilium | Tracked by Renovate, but a PR opens only when you tick it on the Dependency Dashboard issue, and only inside the cap | Kubernetes via `k8s_upgrade.yml -e k8s_minor_upgrade=true`; containerd and Cilium via `cluster.yml` |

Kubernetes upgrades are a separate, deliberate PR (a new `k8s_version`), not part of patching: kubeadm has to upgrade
the control plane before any kubelet moves, which apt can't order. `k8s_upgrade.yml` does that
([below](#️-kubernetes-upgrades)), and `cluster.yml` refuses to move a running node's packages. A new containerd minor
(bump `containerd_version`) is a `cluster.yml` run.

No cron runs this. A reboot of the only control plane or of the data node should have someone watching, so it's a
monthly manual run with a reminder: a CronJob posts the commands to Discord `#homelab-deploys` at 09:00 Sydney
time on the first Saturday of the month, then every day until the month's round is recorded as done (homelab-cluster
`infrastructure/configs/flux-notifications/patch-reminder.yaml`).

"Done" is the `patch-status` ConfigMap in `flux-system`, key `done` = `YYYY-MM`. `scripts/monthly_patch.sh` writes it
when a full run finishes ([stage 5](#one-command)). For a round finished another way, say with `k8s_upgrade.yml`
or by hand, record it with `scripts/monthly_patch.sh --mark-done`. Check it with
`kubectl -n flux-system get configmap patch-status -o yaml`. It's runtime state, not in git, and Flux leaves it alone.

## ▶️ Run

### One command

```bash
cd ~/homelab && git switch main
scripts/monthly_patch.sh              # asks once, before any node is patched
scripts/monthly_patch.sh --report     # what's pending; changes nothing
scripts/monthly_patch.sh --mark-done  # only record this month as done (stops the reminder)
```

`scripts/monthly_patch.sh` runs the manual steps below in order and reads each one's output, so you only look when
something needs you:

| Stage | Does | Stops (❌) when |
| --- | --- | --- |
| 0. Pre-checks | Checkout on main and clean, `git pull --ff-only`, tools present, API answers | Any of those fails |
| 1. Report | `patch_nodes.yml --tags report`, one line per node. Adds `-e patch_held=true` itself for a containerd.io update; a kube* update is a warning (that's `k8s_upgrade.yml`) | The report fails |
| 2. Patch | `patch_nodes.yml`, after one `y` (`--yes` skips it). Skipped when nothing is pending | A node fails: prints only the failing task's output, the fix from 🩺 Troubleshooting for it, and which nodes were patched, failed and not touched |
| 3. Health | `cluster_status.yml`; collects its `WARNING:` lines (`--no-status` skips it) | It fails (e.g. the connectivity test) |
| 4. Flux and pods | Every Kustomization and HelmRelease Ready; pods Running or Completed | A Flux object isn't Ready |
| 5. Done | Records this month in the `patch-status` ConfigMap, so the reminder stops. Not when a kube* update is pending, with `--no-status`, or with args after `--` (a limited run): then it says why, and `--mark-done` records it later | |
| 6. Summary | Stage results, warnings, log folder | |

Exit status: 0 clean, 1 finished with warnings, 2 stopped. Each stage's full output is in
`~/homelab-patch-logs/<date-time>/`. Arguments after `--` go to `patch_nodes.yml`, so the extra vars below work:
`scripts/monthly_patch.sh -- -e patch_nodes=rpi-01`.

### By hand

```bash
cd ~/homelab && git switch main && git pull   # main: the released code

# 1. What's pending on each node. Changes nothing.
ansible-playbook -i inventories/k8s.yml playbooks/patch_nodes.yml --tags report

# 2. Patch everything.
ansible-playbook -i inventories/k8s.yml playbooks/patch_nodes.yml

# 3. Full health report.
ansible-playbook -i inventories/k8s.yml playbooks/cluster_status.yml
```

`--tags report` lists upgradable and held packages, `security pending: N` (upgrades from a `*-security` suite, which
unattended-upgrades should already have installed), kernel and uptime per node, then stops. A `held with updates:` line
means a held package has a newer version: for containerd.io, add `-e patch_held=true` to step 2.

| Extra var | Effect |
| --- | --- |
| `patch_nodes=rpi-01,rpi-02` | Patch only these nodes. Use this, not `--limit`: kubectl runs on laptop-01, so it must stay in the run |
| `patch_force_reboot=true` | Reboot every patched node even if nothing asks for it (e.g. a fix that only applies after a restart of a long-running service) |
| `patch_held=true` | Also upgrade the held containerd.io within `containerd_version` (re-held afterwards). A containerd change always reboots the node |
| `patch_allow_unhealthy=true` | Skip the pre-flight health gate |
| `patch_drain_timeout=600s` | Longer drain timeout (default `300s`) |

From home, the nodes are reached over Tailscale (the probe picks the endpoint), so nothing needs the site LAN.

## ⚙️ What it does

1. **Probe**: finds each node's SSH endpoint, as `cluster_status.yml` does.
2. **Pending upgrades**: `apt update`, then a per-node report. `--tags report` stops here.
3. **Pre-flight**: every node Ready and every pod Running or Completed. Otherwise it stops before touching anything.
4. **Patch, one node at a time**: rpi-01 and rpi-02, then rpi-03 (data node), then laptop-01 (control plane). Each
   node gets `apt dist-upgrade` with autoremove, and with `patch_held=true` the newest containerd.io in
   `containerd_version`. It reboots when any of these apply:
   - a new kernel was installed (`/lib/modules` changed),
   - a package that only applies at boot changed (kernel, firmware, bootloader, libc, systemd, udev, OpenSSL, D-Bus,
     containerd.io),
   - `/var/run/reboot-required` exists (Debian 13 and Raspberry Pi OS don't usually write it),
   - `patch_force_reboot=true`.

   A reboot is: `kubectl drain`, reboot (the `systemd-run` way `argon_case` uses, checked by boot ID), wait for the
   node to be Ready, `kubectl uncordon`, wait for its Cilium agent. If any step fails the node is uncordoned and the
   run stops. The nodes after it aren't touched.
5. **Summary**: per node kernel, uptime, packages changed, rebooted or not; then nodes and any unhealthy pods.

The boot and shutdown Discord alerts from `base_hardening` fire for each reboot. That's expected.

## ⏱️ What to expect

| Node | While it reboots |
| --- | --- |
| rpi-01, rpi-02 | Pods move to the other nodes. Little visible. |
| rpi-03 | Postgres, Authentik, Grafana and cloudflared are down (local PVs pin them there, decision 37). A few minutes. |
| laptop-01 | The API is down: no kubectl, no Flux reconciles, no new pods. Running pods keep serving. A few minutes. |

A full run with every node rebooting takes about 20–30 minutes.

## ✅ Verify

- The summary shows `0 still upgradable` (held packages aside) and a new boot time on rebooted nodes.
- `cluster_status.yml`: all nodes Ready, Cilium healthy, the Gateway check passes.
- `flux get kustomizations -A` all Ready; the playground, Postgres and Authentik pods Running.

## ⬆️ Kubernetes upgrades

`playbooks/k8s_upgrade.yml` moves the cluster to `k8s_version` (`group_vars/k8s.yml`) the kubeadm way. Run it after the
PR that bumps `k8s_version` (a Renovate PR) is merged and released to `main`:

```bash
cd ~/homelab && git switch main && git pull   # main: the released code

# 1. Dry run: versions per node, what would change. kubeadm upgrade apply/node and the drains don't run.
ansible-playbook -i inventories/k8s.yml playbooks/k8s_upgrade.yml --check

# 2. Upgrade.
ansible-playbook -i inventories/k8s.yml playbooks/k8s_upgrade.yml

# 3. kubectl on WSL, then the health report.
ansible-playbook playbooks/controller.yml -K --tags client
ansible-playbook -i inventories/k8s.yml playbooks/cluster_status.yml
```

1. **Probe** and **versions**: each node's installed kubeadm/kubelet/kubectl, what its kubelet reports, and the API
   server's version. A node with all of them at `k8s_version` is skipped, so a re-run carries on where a failed one
   stopped.
2. **Pre-flight**: refuses a downgrade, a jump of more than one minor, and a new minor unless
   `-e k8s_minor_upgrade=true`. Then the same health gate as patching.
3. **Control plane** (laptop-01): unhold and install `kubeadm`, `kubeadm upgrade plan`, `kubeadm upgrade apply
   v<k8s_version> -y` (its static pods restart: the API is gone for a minute or two), drain, install `kubelet` and
   `kubectl`, daemon-reload and restart kubelet, wait Ready, uncordon, wait for Cilium. The packages are held again.
4. **Workers**, one at a time (rpi-01, rpi-02, then rpi-03): `kubeadm`, `kubeadm upgrade node`, drain, `kubelet`
   and `kubectl`, restart kubelet, wait Ready, uncordon, wait for Cilium. A worker refuses to move until the control
   plane is at `k8s_version`.

No node reboots. A failure uncordons the node, keeps the packages held, and stops the run.

| Extra var | Effect |
| --- | --- |
| `k8s_minor_upgrade=true` | Allow a new minor (one at a time). Lifting Renovate's cap is its own PR first |
| `upgrade_nodes=laptop-01` | Upgrade only these nodes. Use this, not `--limit`. Workers still wait for the control plane |
| `upgrade_allow_unhealthy=true` | Skip the pre-flight health gate |
| `patch_drain_timeout=600s` | Longer drain timeout (default `300s`) |

## 🩺 Troubleshooting

- **Pre-flight fails**: fix what it names first (`cluster_status.yml`). In a security rush where the unhealthy pod is
  unrelated, re-run with `-e patch_allow_unhealthy=true`.
- **Pods stuck in `CreateContainerError: failed to reserve container name … is reserved for <id>` after a Pi
  boots**: kubelet lost track of a container containerd had already started. The cause was the clock: the Pis have
  no RTC and booted weeks in the past, then chrony stepped the clock forward under the new pods (Nov 2026, after a
  power cut). `fake-hwclock` and the time-sync ordering for containerd and kubelet (`bootstrap.yml`, `cluster.yml`)
  prevent it. A reboot brings it back while the clock is still wrong, so don't reboot. Kill the orphan on the node
  instead: `sudo ctr -n k8s.io tasks kill -s SIGKILL <id>`, then `sudo ctr -n k8s.io containers rm <id>` if it's
  still listed, then `sudo systemctl restart containerd`. To see whether the clock is wrong:
  `kubectl get node <node> -o jsonpath='{.status.conditions[-1].lastHeartbeatTime}'` is far from now.
- **Drain times out**: usually a PodDisruptionBudget or a pod with no controller. `kubectl get pods -A -o wide
  --field-selector spec.nodeName=<node>` shows what's left. The node was uncordoned again. Fix it, then re-run with
  `-e patch_nodes=<node>`.
- **Node doesn't come back** (900 s): check it over Tailscale or break-glass (`K8S_SITE.md`). A Pi that fails to boot a
  new kernel needs hands at the site. The node stays drained, so its pods have moved (except rpi-03's).
- **`cluster.yml` says a node runs an older Kubernetes than `k8s_version`**: that's the guard in
  `roles/kubeadm/tasks/packages.yml`. Run `k8s_upgrade.yml` first, then `cluster.yml` again.
- **`k8s_upgrade.yml` failed on a node**: the node was uncordoned. `kubeadm upgrade apply` and `upgrade node` are
  safe to repeat; fix what the error names and re-run. Nodes already done are skipped.
- **Something broke after an upgrade**: `grep " upgrade " /var/log/dpkg.log` on the node lists what changed;
  `apt install <pkg>=<old version>` rolls one package back if the old version is still in the archive or
  `/var/cache/apt/archives`.
