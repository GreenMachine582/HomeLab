# ☸️ Building the Kubernetes cluster

Runbook for `playbooks/cluster.yml`: turns nodes prepared by [`bootstrap.yml`](./K8S_BOOTSTRAP.md) into a kubeadm cluster
with Cilium. This is milestone M2 of the Kubernetes migration. Flux and everything inside the cluster then live in
[homelab-cluster](https://github.com/GreenMachine582/homelab-cluster).

Runs from **WSL on the main PC**, in `~/homelab`, like the bootstrap.

**Quick links:** [📦 What you get](#-what-you-get) · [📋 Before the first run](#-before-the-first-run) · [▶️ Run](#️-run) ·
[✅ Verify](#-verify) · [🐝 Cilium and Flux](#-cilium-and-flux) · [🔌 Envoy and the Pi 4s](#-envoy-and-the-pi-4s) ·
[🔄 Flux](#-flux-m3) · [🔐 Secret encryption](#-secret-encryption) · [💾 etcd backups](#-etcd-backups) · [🗄️ Backup drive](#️-backup-drive-m4) ·
[🧱 Firewall between nodes](#-firewall-between-nodes) · [🩺 Troubleshooting](#-troubleshooting)

---

## 📦 What you get

| Setting           | Value                                                                  | Where                     |
|-------------------|------------------------------------------------------------------------|---------------------------|
| Kubernetes        | v1.36.5, packages held                                                 | `group_vars/k8s.yml`      |
| Container runtime | containerd 2.4 (`containerd.io`, Docker's apt repo), systemd cgroups   | `roles/containerd`        |
| CNI               | Cilium 1.20.1 (held: 1.20.2 needs kernel BTF, absent on Pi kernels), kube-proxy replacement, IPAM `kubernetes` | `group_vars/k8s.yml`, `roles/cilium_install/vars` |
| Pod / Service     | 10.244.0.0/16 / 10.96.0.0/12                                           | `group_vars/k8s.yml`      |
| API endpoint      | `k8s-api:6443` (every node's `/etc/hosts` → control plane `node_ip`)   | `roles/k8s_prereqs`       |
| Control plane     | `laptop-01`, keeps its `NoSchedule` taint                              | `inventories/k8s.yml`     |
| Workers           | `rpi-03`, labelled `homelab/role=data`, `homelab/storage=nvme`; `rpi-01`, `rpi-02` (Pi 4, no Envoy: `homelab/l7-proxy=unsupported`) | `roles/k8s_node_config`   |
| Local volumes     | `/mnt/nvme/k8s/<name>` on rpi-03 for the `local-nvme` PVs: `postgres`, `postgres-dumps`, `prometheus`, `grafana`, `backup-tools`, owned by the uid each image runs as | `roles/k8s_local_volumes` |

Why these versions: 1.37 is out, but Cilium 1.20 is only tested on Kubernetes 1.33–1.36. Debian 13 ships containerd
1.7, and Kubernetes 1.36 needs 2.x. Bumping any of them is a PR that edits `group_vars/k8s.yml`.

> [!NOTE]
> rpi-03 has **no database taint**, by design (`k8s_data_taint_enabled: false`). The `local-nvme` PVs' node
> affinity already pins stateful pods there. A taint would push general pods off the strongest worker, which is
> also one of the two Envoy nodes, onto rpi-01 (2 GB) and rpi-02. Postgres is protected by Guaranteed QoS and a
> PriorityClass instead. Revisit when pc-01 or another big worker joins.

---

## 📋 Before the first run

1. Every node is bootstrapped (`bootstrap.yml`). `cluster.yml` refuses nodes where the `homelab` key doesn't work yet.
2. **Controller tooling**: run once, and again after bumping `k8s_version` or `cilium_cli_version`:
   ```bash
   ansible-playbook playbooks/controller.yml -K      # -K: your WSL sudo password
   ```
   It installs `sshpass`, the Ansible collections, kubectl and cilium-cli at the cluster's versions, and flux, sops,
   age and cloudflared. It adds
   `k8s-api` to `/etc/hosts`: the fetched kubeconfig points at `https://k8s-api:6443`, and on WSL it also sets
   `generateHosts = false` in `/etc/wsl.conf` so the entry survives restarts. It also exports
   `KUBECONFIG=~/.kube/homelab.conf` in `~/.bashrc`. kubectl and cilium are on laptop-01 as well (`homelab` user).
   Last, it writes `~/.ssh/config.d/homelab` (included from `~/.ssh/config`), so `ssh rpi-03` logs in as `admin` with
   the `k8s-admin` key on `ssh_port`, by MagicDNS name. Only that file is managed; the rest of `~/.ssh/config` is
   yours. Re-run just this part with `-K --tags ssh_config`.

---

## ▶️ Run

```bash
ansible-playbook playbooks/cluster.yml --syntax-check
ansible-playbook playbooks/cluster.yml
```

The plays, in order:
1. **Probe**: finds each node's SSH endpoint (`tasks/probe_ssh.yml`, as in the bootstrap).
2. **All nodes**:
   - kernel modules and sysctls, `k8s-api` in `/etc/hosts`;
   - on the Pi, `cgroup_enable=memory` plus a reboot if the memory cgroup is off;
   - containerd; kubelet/kubeadm/kubectl pinned and held, kubelet pinned to `node_ip`; both start only after
     `time-sync.target`, so a Pi never starts pods on a stale clock; crictl (`cri-tools`) configured for containerd;
   - UFW: allows SSH and 6443 from the LAN and the tailnet, but no SSH between nodes; the nodes and pods reach only
     the ports they need ([Firewall between nodes](#-firewall-between-nodes)); routed policy `allow`.
3. **laptop-01**: `kubeadm init` without kube-proxy, then the admin kubeconfig copied to
   `/home/homelab/.kube/config` and fetched to WSL as `~/.kube/homelab.conf`. Then Cilium, waiting until it's healthy.
4. **Workers**: `kubeadm join` via `k8s-api` with a 30-minute token.
5. **Labels and taints**, once every node is Ready.
6. **Local volumes** on `k8s_data` nodes: the PV directories under `/mnt/nvme/k8s`. The play refuses to run if the NVMe
   isn't mounted. To add a directory, add an entry to `k8s_local_volumes`, then run
   `ansible-playbook playbooks/cluster.yml --tags volumes --limit rpi-03`. Removing an entry never deletes data.

Swap stays on (Debian swap partition, Pi OS zram): kubelet runs with `failSwapOn: false` and
`swapBehavior: NoSwap`, so pods never swap. kubeadm's Swap preflight warning is expected and ignored.

---

## ✅ Verify

```bash
ansible-playbook playbooks/cluster_status.yml -e connectivity_test=true
kubectl get nodes -o wide                  # all four Ready, v1.36.5, INTERNAL-IP = LAN IPs
ansible-playbook playbooks/cluster.yml     # re-run: no changes
```

`cluster_status.yml` is read-only and safe any time. It hides known harmless log lines. To see more, or less:

| Add | Effect |
|---|---|
| `-e status_ufw=true` | Lists each node's firewall rules, and the node and pod traffic that no port rule covers |
| `-e status_verbose=true` | Lists the firewall rules and prints the full kubelet, Cilium and Gateway logs. It's long, so use it only when chasing a fault |
| `ANSIBLE_DISPLAY_SKIPPED_HOSTS=false` before the command | Leaves out skipped tasks. Not set in `ansible.cfg`, because Ansible then names a task only once it has a result, which hides what a long wait is doing |

> [!WARNING]
> The output holds no secrets, but it names your nodes, addresses, SSH port and software versions, and the verbose logs
> include tailnet addresses. Remove those before posting any of it in a PR or issue: both repos are public.

<details>
<summary>What it reports</summary>

It reports:
- per node: LAN addresses (and warns if a node has more than one), routes to the other nodes, UFW, the kernel
  features Cilium uses, and `src_valid_mark` (warns if it's 1);
- per node, under `kubelet`:
  - boot time
  - kubelet and containerd state
  - swap, NTP sync, free disk
  - the kubelet client cert expiry
  - whether the API answers, how its name resolves, and its `/etc/hosts` line
  - cloud-init's `manage_etc_hosts`
  - the last kubelet errors;
- from the control plane: nodes, Cilium nodes, all pods, `cilium status`, and the deployed Cilium Helm values
  (what homelab-cluster's HelmRelease must match), plus the Gateway API state;
- from the controller (WSL): that `whoami.home.green-tech-hub.com` resolves to the Gateway (`gateway_lan_ip`)
  through the Cloudflare `*.home` record, that HTTPS returns 200 with a verified certificate, and that HTTP returns
  the 301 redirect. It warns if any of these fail. Only the site LAN sees the 301: from home the tailnet policy
  allows just `:443`, so no HTTP answer (`000`) is expected and doesn't warn. The record is set by hand;
  see homelab-cluster `docs/CLOUDFLARE.md` "Cloudflare setup". It probes `gateway_lan_ip:443` first. From home that goes over
  laptop-01's Gateway /32 route; if it's unreachable, the warning points at the route (laptop-01 down, the /32 not
  approved, or Windows not accepting routes) instead of blaming the Gateway.

With `connectivity_test=true` it also runs `cilium connectivity test` and removes the test namespaces afterwards.
Its pods only go to nodes labelled `homelab/l7-proxy=supported` (see "Envoy and the Pi 4s" below), and with the
control plane tainted that leaves rpi-03, so it runs with `--single-node`. `-e connectivity_test_all_nodes=true`
spreads it over every node to exercise cross-node traffic; L7/FQDN/TLS tests then fail on the Pi 4s. Add
`-e connectivity_test_only=<name>` (a substring of a test name, e.g. `echo-ingress-l7`) to run only matching tests,
which takes a minute or two instead of ~30. When tests fail it prints the Cilium agent and Envoy state, Hubble flows
for the test namespace, and the host's proxy path (TPROXY rule hits, proxy listeners and their socket options,
rp_filter, ip rules, UFW).

</details>

---

## 🐝 Cilium and Flux

> [!IMPORTANT]
> **Since M3, Flux owns the Cilium release.** Upgrades and setting changes go through a homelab-cluster PR
> (`infrastructure/controllers/cilium/helmrelease.yaml`).

- `cluster.yml` still installs Cilium on a fresh cluster, because Flux can't start without a CNI.
- When the HelmRelease exists, `cluster.yml` skips the upgrade and says so. It also flags `cilium_version` if it
  doesn't match what's running.
- `-e cilium_ansible_upgrade=true` overrides that. It's an escape hatch, for use only with the HelmRelease
  suspended (`flux suspend helmrelease cilium -n kube-system`).
- Never delete the HelmRelease to hand Cilium back: helm-controller uninstalls a release when its HelmRelease is
  deleted.
- `_cilium_settings` holds only the core networking values. Gateway API and L2 announcements (M4) are set only in
  the HelmRelease, because they need CRDs that Flux installs. So:
  - a rebuild comes up with a plain CNI, and Flux adds them;
  - the escape hatch (`--reset-values`) drops them until the HelmRelease is resumed.

<details>
<summary>How <code>cluster.yml</code> applies Cilium settings (fresh installs and the override)</summary>

Before Flux (and with the override), Cilium settings come from `roles/cilium_install/vars/main.yml`. `cluster.yml`
records the applied set in the `homelab-cilium-settings` ConfigMap and runs `cilium upgrade` when the version or any
setting changes. The chart's
`rollOutCiliumPods`/`rollOutPods` options are on, so the agent, operator and Envoy pods restart to pick up the
change. If the agent logs `Mismatch found … config-drift-checker`, the running agent doesn't match `cilium-config`;
`kubectl -n kube-system rollout restart ds/cilium` fixes it.

</details>

### 🔌 Envoy and the Pi 4s

Cilium's Envoy (L7, FQDN and TLS policy, and the Gateway) can't run on rpi-01/02. Envoy's tcmalloc needs a 48-bit
virtual address space, and the Raspberry Pi kernel for the Pi 4 (`bcm2711_defconfig`) is built 39-bit, so it aborts
at start (`TCMalloc assumes a 48-bit virtual address space`). The Pi 5 kernel is 47-bit, and laptop-01 is 48-bit.

- `host_vars` sets `cilium_l7_proxy: false` on the Pi 4s; `k8s_node_config` labels every node
  `homelab/l7-proxy=supported|unsupported`.
- The `cilium-envoy` DaemonSet only runs on `supported` nodes (`envoy.nodeSelector` in
  `roles/cilium_install/vars/main.yml` and homelab-cluster's HelmRelease).
- **Anything that needs L7/FQDN/TLS policy, or serves through the Gateway, must have
  `nodeSelector: {homelab/l7-proxy: supported}`.** On a Pi 4 such a pod's policy can't be enforced by a proxy:
  endpoint updates stall and FQDN rules can let traffic through.
- **The Pi 4 agents run with the L7 proxy off** (homelab-cluster's `no-l7-proxy` CiliumNodeConfig, which selects
  `homelab/l7-proxy=unsupported`). With it on, each endpoint update waits for an Envoy that isn't there, and new pods
  on those nodes stay in `ContainerCreating`. An agent reads the config only when it starts, so restart a Pi 4's
  cilium pod after changing it. `cluster_status.yml` reports each agent's proxy state, endpoints not ready, and pods
  stuck Pending, and warns about each.
- With the proxy on, the Pi 4 agents logged `Envoy: Version check failed`. The connectivity test still ignores
  those lines.
- `cluster_status.yml` prints each node's `virtual address bits` among its kernel features.

---

## 🔄 Flux (M3)

Everything inside the cluster comes from [homelab-cluster](https://github.com/GreenMachine582/homelab-cluster) `main`,
path `clusters/prod`. Flux is installed from manifests committed there (`clusters/prod/flux-system`), not with
`flux bootstrap github`. The repo is public, so Flux needs no deploy key or token. `main` only takes signed commits
through PRs, so Flux's own manifests arrive by PR like everything else.

```bash
ansible-playbook playbooks/controller.yml -K --tags client   # flux, sops, age, cloudflared on the controller
ansible-playbook playbooks/flux_bootstrap.yml                 # install / repair Flux
flux get kustomizations
```

`flux_bootstrap.yml`:
1. Checks that `~/.config/sops/age/flux.agekey` (`flux_age_key_file`, mode 0600) holds exactly the keys in
   `flux_age_recipients`, and no others. The whole file is uploaded, so your own key must never be in it.
2. Creates the `sops-age` secret in `flux-system` from that file.
3. Applies `gotk-components.yaml` and then `gotk-sync.yaml` from `main`.
4. Waits until the `flux-system` and `apps` Kustomizations are Ready.

Re-running it is also the recovery step when Flux is broken or was deleted.

**Status:** M3 done (20 Oct 2026).
- Flux v2.9.6 runs everything from homelab-cluster `main`, Cilium included.
- SOPS was proven by a smoke test: homelab-cluster PR #1 applied a namespace, ConfigMap and SOPS Secret, which
  decrypted, and PR #2 removed them, which pruned.
- Flux posts every pulled commit and applied change to Discord `#deploys` (homelab-cluster #20).
- Every playbook run from the controller posts one `🤖 [Ansible]` summary (hosts, totals, duration), and the nodes
  don't post login alerts for it ([REMOTE_ACCESS.md](./REMOTE_ACCESS.md)).

**Upgrading Flux:** bump `flux_version` in `group_vars/k8s.yml` (HomeLab PR). In a homelab-cluster PR, replace
`gotk-components.yaml` with that release's `install.yaml`. Flux applies its own upgrade once that PR is merged. Then
re-run `controller.yml -K --tags flux` for the CLI.

**Upgrading Kubernetes:** not with `cluster.yml`. Bump `k8s_version` in `group_vars/k8s.yml` (a Renovate PR; a new
minor also lifts Renovate's cap), then run `k8s_upgrade.yml`: `kubeadm upgrade apply` on laptop-01, then
`kubeadm upgrade node` on each worker, with a drain around each kubelet ([K8S_PATCHING.md](./K8S_PATCHING.md#️-kubernetes-upgrades)).
On a running cluster `cluster.yml` refuses a `k8s_version` that differs from what the nodes have installed.

**cloudflared CLI:** used only for the locally managed tunnel (homelab-cluster `docs/CLOUDFLARE.md`, "Cloudflare
setup"). Its version and the per-architecture SHA-256 from the release notes are pinned in `group_vars/k8s.yml`.
Keep the version the same as the cloudflared image in homelab-cluster. Install or upgrade with
`controller.yml -K --tags cloudflared`.

### 🗝️ Age keys

homelab-cluster's secrets are encrypted to three post-quantum age keys (`age1pq1…`, made by age 1.4's `age-keygen`).
None of them goes in git. HomeLab's own `secrets.sops.yaml` uses the same keys, except Flux's.

| Key | Where it lives | Used for |
|---|---|---|
| **Flux** | `~/.config/sops/age/flux.agekey` in WSL (`flux_age_key_file`), and the `sops-age` secret | Flux decrypting in the cluster |
| **Yours** | `~/.config/sops/age/keys.txt` in WSL | `sops` decrypting and editing, and every HomeLab playbook |
| **Recovery** | Offline only, passphrase-encrypted; the passphrase is in the password manager | Rebuilding if WSL is lost |

- `flux.agekey` holds only Flux's keys, because `flux_bootstrap.yml` uploads the whole file. The play stops if it holds
  anything other than `flux_age_recipients`.
- **Backups:** the recovery key, plus a copy of `keys.txt`, `flux.agekey` and `backup.agekey`
  ([backup encryption](#-backup-encryption)) encrypted to the recovery key, sit in two places, one off-site (a cloud
  folder and a USB stick). Make a new encrypted copy whenever one of those files changes.
- The original classical key (X25519, `age19k96…`) was retired on 26 Dec 2026, when everything moved to these keys.
  Its old ciphertext is still in git history, which is why the secret values themselves get replaced as well.

**Changing Flux's key** (also how the post-quantum move runs):
1. HomeLab PR: add the new public key to `flux_age_recipients`, next to the old one.
2. In WSL: `cat flux-new.agekey >> ~/.config/sops/age/flux.agekey`, then `ansible-playbook playbooks/flux_bootstrap.yml`.
   Flux now holds both keys.
3. homelab-cluster PR: put the new recipients in `.sops.yaml`, then re-encrypt every file to them, with a new data key:
   ```bash
   for f in $(git ls-files '*.sops.yaml' | grep -vx .sops.yaml); do sops updatekeys -y "$f" && sops rotate -i "$f"; done
   ```
   Flux can decrypt with either key, so merging is safe. Check `flux get kustomizations` shows Ready.
4. HomeLab PR: remove the old key from `flux_age_recipients`. In WSL, rewrite `flux.agekey` to hold only the new key,
   then run `flux_bootstrap.yml` again.

When your own or the recovery key changes, do step 3 in HomeLab as well, with its `.sops.yaml`.

Re-encrypting protects new commits only: old ciphertext stays in git history, so replace the secret values afterwards.

---

## 🔐 Secret encryption

The API server encrypts Kubernetes Secrets before it writes them to etcd (`secretbox`, the key in
`secrets.sops.yaml`). A cluster built by `cluster.yml` has it from the first Secret. `etcd_encryption.yml` turns it on
for a running cluster, applies a changed key list, and finishes a run that stopped halfway.

| It protects                                                          | It doesn't protect                                              |
|----------------------------------------------------------------------|------------------------------------------------------------------|
| Secrets in the etcd data folder and in snapshots taken from then on  | Anyone who is root on laptop-01: the key is on that disk         |
|                                                                      | Anything read through the API with enough rights                 |
|                                                                      | ConfigMaps and other resources                                   |
|                                                                      | Snapshots taken before it was on                                 |
|                                                                      | The PKI archives, which still hold the CA keys                   |

The key is in two places: `secrets.sops.yaml` in git, and `/etc/kubernetes/enc/encryption-config.yaml` on laptop-01
(root, mode 0600). It isn't in the PKI archives.

> [!IMPORTANT]
> Without the key, the Secrets in etcd and in every later snapshot can't be read. `secrets.sops.yaml` is encrypted to
> the recovery age key as well as to yours, so the recovery key gets it back
> (homelab-cluster `docs/SECRETS.md` › If a private key is lost).

### Turning it on

1. Add a key to `secrets.sops.yaml`, in a PR. In WSL, from the Windows worktree of your branch
   (`cd /mnt/c/...`), then commit from Windows:
   ```bash
   f=inventories/group_vars/all/secrets.sops.yaml
   name=vault_k8s_etcd_encryption_key
   if grep -q "^$name:" "$f"; then echo "$name is already there: not changed"; else
     printf '"%s"' "$(head -c 32 /dev/urandom | base64 | tr -d '\r\n')" | sops set --value-stdin "$f" "[\"$name\"]" &&
     [ "$(sops -d --extract "[\"$name\"]" "$f" | base64 -d | wc -c)" -eq 32 ] && echo OK
   fi
   ```
   The last line prints `OK`. The key itself is never shown.
2. After the merge, `git pull` in `~/homelab`, then:
   ```bash
   ansible-playbook playbooks/etcd_encryption.yml                    # dry run: the manifest diff and what it would do
   ansible-playbook playbooks/etcd_encryption.yml -e confirm=true    # apply
   ansible-playbook playbooks/etcd_restore_test.yml                  # the restored Secrets are encrypted
   ```
3. Run `etcd_fetch.yml`, so the newest copy at home is an encrypted one.

The apply restarts the API server, so expect `kubectl` to fail for a minute or two. It takes a snapshot first, changes
the manifest through `kubeadm`, saves the setting in the `kubeadm-config` ConfigMap (so `k8s_upgrade.yml` keeps it),
rewrites every Secret, checks etcd, then compacts, defragments and takes another snapshot. The snapshot job keeps 7,
so those two push out older ones.

If the new API server never becomes healthy, the old manifest is put back. Once it has been healthy nothing goes
back: fix the cause and run the same command again. `kube-controller-manager` and `kube-scheduler` can take a few
minutes to settle after a failed run; `-e encryption_allow_unhealthy=true` skips that check.

If a run is cut off while it is going back (the controller loses its connection), `kube-apiserver.yaml` can be missing
from `/etc/kubernetes/manifests`. The next run says so before anything else and prints the commands to recover.

`cluster_status.yml` shows whether encryption is on and counts unencrypted Secrets.

### Rotating the key

One change per PR and apply. Give each new key a new name, and never change the secret of an existing one.

1. Add the new secret to `secrets.sops.yaml` (the command above, with a new name such as
   `vault_k8s_etcd_encryption_key2`), and list it **second** in `group_vars/k8s.yml`:
   ```yaml
   k8s_etcd_encryption_keys:
     - { name: key1, secret: "{{ vault_k8s_etcd_encryption_key }}" }
     - { name: key2, secret: "{{ vault_k8s_etcd_encryption_key2 }}" }
   ```
   Apply with `etcd_encryption.yml -e confirm=true`. The API server can now read both.
2. Move it **first** and apply again. Every Secret is rewritten with it.
3. Remove the old entry and apply again. The playbook refuses while etcd still holds a Secret stored with it.

> [!CAUTION]
> A snapshot needs the key it was taken with. Before restoring one from before a rotation, put the old entry back in
> the list (second). The old value is in the git history
> of `secrets.sops.yaml`.

---

## 💾 etcd backups

`cluster.yml` (tag `etcd_backup`, role `roles/etcd_backup`) sets up daily snapshots on laptop-01:

- `etcdctl`/`etcdutl` come from the etcd release that matches kubeadm's etcd image (read from
  `/etc/kubernetes/manifests/etcd.yaml`), so they upgrade with the cluster.
- `homelab-etcd-snapshot.timer` runs `/usr/local/sbin/etcd-snapshot.sh` daily at 03:30 (plus up to 15 minutes, and it
  catches up after downtime). The script takes a snapshot, checks it with `etcdutl snapshot status`, and saves it
  [encrypted](#-backup-encryption) as `etcd-<stamp>.db.age`, with `/etc/kubernetes/pki` as `pki-<stamp>.tar.gz.age`
  next to it. It keeps 7 of each in `/var/backups/etcd` (root-only). It posts to Discord only when it fails.
- The first run of the role takes a snapshot right away.

```bash
ansible-playbook playbooks/cluster.yml --tags etcd_backup   # install or update
ansible-playbook playbooks/etcd_fetch.yml                    # newest snapshot + PKI → ~/homelab-backups/etcd (keeps 7)
ansible-playbook playbooks/etcd_restore_test.yml             # restore rehearsal
```

**Restore rehearsal** (`etcd_restore_test.yml`, the M2 exit): it takes a fresh snapshot through the service, decrypts
it in WSL's memory, checks that the PKI archive opens and has the CA keys, and restores the snapshot into `/var/tmp/etcd-restore-test`, and starts a throwaway etcd on `127.0.0.1:12379`. It then checks that
`kube-system` and the same nodes as the live cluster are in the restored data, that every restored Secret is
encrypted when [encryption](#-secret-encryption) is on, and cleans up. The live etcd isn't
touched. Run it after Kubernetes or etcd upgrades too.

Each snapshot and PKI archive is also copied to the [backup drive](#️-backup-drive-m4) on rpi-02, which keeps 30.
That copy is at the site too, so it isn't off-site: still run `etcd_fetch.yml` from home (weekly, and before risky
changes).

Postgres works the same way. homelab-cluster's `pg-dump` CronJob writes a daily dump to
`/mnt/nvme/k8s/postgres-dumps` on rpi-03, next to the database, and keeps 7.
`ansible-playbook playbooks/pg_dump_fetch.yml` copies the newest to `~/homelab-backups/postgres` (mode 0600, keeps 7).
Run it with `etcd_fetch.yml`.

```bash
ansible-playbook playbooks/pg_dump_fetch.yml      # newest dump → ~/homelab-backups/postgres
ansible-playbook playbooks/pg_restore_test.yml    # restore rehearsal (M5 exit)
ansible-playbook playbooks/alert_test.yml         # alerting rehearsal (M5 exit), about 20 minutes
```

**Restore rehearsal** (`pg_restore_test.yml`): it loads the newest fetched dump, the off-node copy, into a throwaway
pod in a `restore-test` namespace, using the live StatefulSet's image. It decrypts the dump straight into the pod. It checks that the restored database list
matches the live one and that Authentik has users, then deletes the namespace. The live database isn't touched. Run
it after Postgres upgrades too.

**Alerting rehearsal** (`alert_test.yml`): it starts a crash-looping pod in an `alert-test` namespace and a `pg_dump`
Job from the real CronJob pointed at a host that doesn't exist. It waits up to 25 minutes for `KubePodCrashLooping`
and `KubeJobFailed` to fire in Alertmanager (both rules wait 15), then asks you to confirm they posted to
`#alerts` before cleaning up. The *resolved* posts follow about 5 minutes later. Run it after
kube-prometheus-stack or Alertmanager changes. `-e alert_test_keep=true` skips the cleanup.

> [!NOTE]
> A failed `pg_dump` Job keeps `KubeJobFailed` firing, reposted every 12 h, until the Job is deleted:
> `kubectl -n postgres delete job <name>`.

The real restore steps are in homelab-cluster `docs/M5_WORKLOADS.md` › Postgres runbook.

### 🔏 Backup encryption

Every etcd snapshot, PKI archive and Postgres dump is encrypted with age on the node that makes it. The nodes have only
the public keys (`backup_age_recipients` in `group_vars/k8s.yml`), so they can't read a backup, not even their own.

| Private key | Where it lives |
|---|---|
| **Backup** | `~/.config/sops/age/backup.agekey` in WSL (`backup_age_key_file`), and an encrypted copy with the other [age keys](#️-age-keys) |
| **Recovery** | Offline only. It opens every backup too, if WSL is lost |

`roles/backup_age` installs age and the public keys on laptop-01, rpi-02 and rpi-03. The `pg-dump` CronJob mounts them
from `/mnt/nvme/k8s/backup-tools`, so **run this before homelab-cluster needs a change there**:

```bash
ansible-playbook playbooks/cluster.yml --tags volumes,backup_age,etcd_backup
```

**Decrypt one by hand** in WSL, and delete the result when you're done:

```bash
age -d -i ~/.config/sops/age/backup.agekey -o etcd-<stamp>.db etcd-<stamp>.db.age
```

> [!IMPORTANT]
> A node can't tell whether a backup really decrypts. Only the two restore rehearsals prove it, so run both after
> changing a key or upgrading age.

**Changing the backup key:** put the new public key first in `backup_age_recipients` and run the command above. Keep the
old private key until every backup made with it has been pruned (30 days on the drive).

### 🚨 Real restore (disaster only)

<details>
<summary>Steps</summary>

Single control plane, so a restore puts the whole cluster back to the snapshot's moment; anything created since is
lost. In WSL, [decrypt](#-backup-encryption) `etcd-<stamp>.db.age`, and `pki-<stamp>.tar.gz.age` if the PKI is gone, then
`scp` the results to laptop-01. Delete the decrypted copies in both places afterwards. On laptop-01, as root:

1. If the PKI is gone too (rebuilt laptop): `tar -xzf pki-<stamp>.tar.gz -C /etc/kubernetes`, from the same stamp.
2. Stop the control plane: `mkdir /root/manifests && mv /etc/kubernetes/manifests/*.yaml /root/manifests/`, then wait
   until `crictl ps` shows no `etcd` or `kube-apiserver`.
3. `mv /var/lib/etcd /var/lib/etcd.broken`, then:
   ```bash
   etcdutl snapshot restore etcd-<stamp>.db --data-dir /var/lib/etcd \
     --name laptop-01 --initial-cluster laptop-01=https://<node_ip>:2380 \
     --initial-advertise-peer-urls https://<node_ip>:2380
   ```
   (Name and URLs as in `/root/manifests/etcd.yaml`.)
4. If `/etc/kubernetes/enc/encryption-config.yaml` is missing (rebuilt laptop), put the key back **before** the API
   server starts, from the PC: `ansible-playbook playbooks/etcd_encryption.yml -e key_file_only=true -e confirm=true`.
   Without it the API server doesn't start, or can't read the Secrets.
5. `mv /root/manifests/*.yaml /etc/kubernetes/manifests/`, then wait for `kubectl get nodes` from the PC.
6. `kubectl -n kube-system rollout restart ds/cilium deploy/coredns`, then `cluster_status.yml -e connectivity_test=true`.

This covers a broken etcd on a working laptop-01. A rebuilt laptop-01 also needs the kubelet config, kubeconfigs and
static pod manifests regenerated from the restored PKI (`kubeadm init phase …`). That path isn't tested yet; it's
part of the M8 DR test.

</details>

---

## 🗄️ Backup drive (M4)

`playbooks/backup_drive.yml` (role `roles/backup_drive`) turns the USB drive on the `k8s_backup` node (rpi-02, a
TOSHIBA 1 TB HDD) into the backup target from decision 18:

| What | How |
|------|-----|
| Drive | ext4 labelled `homelab-backup`, mounted by UUID at `/mnt/backup` with `nofail`: rpi-02 boots and stays a worker without it |
| NFS | NFSv4 only (2049/tcp). One directory per writer, each exported to that node's IP only, `all_squash` to the `homelab-backup` user |
| Name | `homelab-backup` in every node's `/etc/hosts` (like `k8s-api`), so moving the drive is an Ansible re-run |
| etcd | laptop-01 automounts `homelab-backup:/mnt/backup/etcd` at `/mnt/backup`. The snapshot script copies each encrypted snapshot and PKI archive there, compares the copy and keeps 30 |
| Postgres | homelab-cluster's `pg-dump-offnode` CronJob copies the newest dump to `/mnt/backup/postgres` through an NFS PV, and keeps 30 |

> [!IMPORTANT]
> The drive holds every Secret, the cluster CA keys and every password hash, all [encrypted](#-backup-encryption).
> The exports still name single IPs, and UFW lets in only the nodes that write backups (`firewall_node_rules` in
> `group_vars/k8s.yml`), so a new writer needs adding to both.

**First run:**

```bash
ansible-playbook playbooks/backup_drive.yml --tags identify        # which Pi, and the drive's /dev/disk/by-id link
# Put the link in overrides.yml as disk_rpi_02_backup, then format it (erases the drive):
ansible-playbook playbooks/backup_drive.yml -e backup_drive_format=true
```

The role formats only a drive that is empty or NTFS, isn't mounted, and only when `-e backup_drive_format=true` is
given. When the drive already carries the `homelab-backup` label it is never formatted again, so a plain
`ansible-playbook playbooks/backup_drive.yml` is safe to re-run. `cluster.yml --tags etcd_backup` keeps the etcd side
up to date too.

**Verify** (this is the M4 exit: an etcd snapshot lands on the backup target):

```bash
ansible-playbook playbooks/backup_drive.yml --tags verify
```

It checks that rpi-02 has the drive mounted (ext4, `homelab-backup`), `nfs-server` active and exactly one export per
writer, with `all_squash`. It then runs `homelab-etcd-snapshot` on laptop-01, checks the log says `Copied to`, and
checks that a new `etcd-<stamp>.db.age` and `pki-<stamp>.tar.gz.age` are on the drive. Apart from that one snapshot it
changes nothing.

> [!TIP]
> `ssh rpi-02` logs in as admin, whose sudo asks for a password, so by hand use `ssh -t rpi-02 'sudo exportfs -v'`.
> Without `-t`, sudo has no terminal to ask on.

<details>
<summary>When the drive or rpi-02 is down</summary>

- **etcd:** the local snapshot is still taken and kept. The copy fails, and a `⚠️ [etcd] … copy to the backup drive
  failed` message goes to Discord. The mount is `soft`, so laptop-01 doesn't hang. Copies resume on the next run once
  the drive is back. Missed days aren't backfilled, but the 7 local snapshots are there to copy by hand.
- **Postgres:** the `pg-dump` CronJob doesn't depend on the drive. Only `pg-dump-offnode` fails, and `KubeJobFailed`
  alerts on it.
- **rpi-02 booted without the drive:** `nfs-server` has `RequiresMountsFor=/mnt/backup`, so it stays down and never
  exports the empty directories on the SD card. Plug the drive in, then `sudo mount /mnt/backup && sudo systemctl start nfs-server`.
- **Restoring from the drive:** copy a file off with `ssh -t rpi-02 'sudo install -o admin -m 0600 /mnt/backup/etcd/etcd-<stamp>.db.age /tmp/'`
  and `scp rpi-02:/tmp/etcd-<stamp>.db.age .` (then delete `/tmp`'s copy),
  then follow [Real restore](#-real-restore-disaster-only) (etcd) or the Postgres runbook.

</details>

---

## 🧱 Firewall between nodes

`firewall_node_rules` in `group_vars/k8s.yml` lists the ports the nodes and pods may reach on a node. Everything else
from them is blocked, including SSH. Traffic between pods isn't affected: network policies in homelab-cluster cover that.

```bash
ansible-playbook playbooks/cluster_status.yml -e status_ufw=true     # see "Firewall traffic report"
```

- **`blocked: rpi-03 to TCP 1234`** is a port that isn't on the list. If something needs it, add it to
  `firewall_node_rules`. The name is the node the traffic came from, which may be a pod running there.
- **`blocked: … to TCP <ssh_port>`** means something on that node, or a pod there, tried SSH. Nothing should.
- **A few `blocked: … to UDP 8472`** at the time the firewall playbook ran are normal: UFW drops a few packets while it
  reloads its rules. At any other time, look into it.
- The log keeps at most 3 lines a minute per rule, so the counts are low.

If blocking something breaks the cluster, this lets everything but SSH through again until the next normal run:

```bash
ansible-playbook playbooks/cluster.yml --tags firewall -e firewall_trust_sources=true
```

The report then also counts the packets those every-port rules let in, and names the ports as `every-port rule: …`.
Packets with no log line are replies that connection tracking skips, such as to the Gateway's proxy.

`cilium connectivity test` reaches other ports on the nodes, so some of its tests may fail, and its
traffic shows up here.

---

## 🩺 Troubleshooting

<details>
<summary>Symptoms and fixes</summary>

- **`cluster.yml` says a node isn't bootstrapped**: run `bootstrap.yml --limit <node>` first.
- **`kubectl` can't resolve `k8s-api`**: re-run `controller.yml -K --tags client` (it writes the hosts entry in WSL).
- **`cilium-health-ep … no route to host` / pods can't reach the other node**: cross-node (VXLAN) traffic is being
  dropped. Run `cluster_status.yml`. If it warns about a second LAN address (e.g. laptop Wi-Fi), that's the likely
  source: UFW trusts only each node's `node_ip`. Turn the second address off (`node_disable_wifi` in `host_vars`, then
  `bootstrap.yml --tags network --limit <node>`).
- **The Pis go NotReady after a reboot or power cut** (kubelet logs "node not registered", `kubectl logs` fails with
  `Authorization error (user=kube-apiserver-kubelet-client … nodes/proxy)`): in `cluster_status.yml`, look at
  `resolve k8s-api` and the `/etc/hosts` line under `kubelet`. Raspberry Pi OS runs cloud-init with
  `manage_etc_hosts: true`, which rebuilds `/etc/hosts` on every boot. `k8s_prereqs` writes the `k8s-api` line into
  `/etc/cloud/templates/hosts.debian.tmpl` as well, so it survives. If it's missing, run
  `cluster.yml --tags prereqs --limit 'rpi-*'`. This happened after the 18 Oct 2026 site power cut. Flux's
  controllers were on a Pi, so Flux stopped too.
- **A node stays NotReady**: check `cilium status`. Check that UFW allows 8472/udp, 4240 and 10250 from the
  other nodes (`sudo ufw status numbered`), and that `ufw status verbose` shows `allow (routed)`.
- **A node's IP changed** (DHCP reservations are still deferred): update `overrides.yml` and re-run `cluster.yml` for
  `/etc/hosts` and kubelet. If it was laptop-01, that re-run also upgrades Cilium with the new `k8sServiceHost`. The
  API certificate includes the old IP but also `k8s-api`, so clients keep working by name.
- **L7, FQDN or TLS-SNI connectivity tests time out (curl exit 28), everything else passes**: traffic redirected to
  Envoy or the DNS proxy isn't reaching it. The cause here was `net.ipv4.conf.all.src_valid_mark=1`, which
  `tailscaled` sets on every start (its connmark workaround for strict `rp_filter`, which we don't use). The source
  check then follows the proxy mark to table 2004's `local default`, and the
  kernel drops the packet as `IP_LOCAL_SOURCE`, both redirected pod traffic arriving on `lxc*` and the replies to
  Envoy's upstream connections arriving on `eth0`. `k8s_prereqs` sets `src_valid_mark=0` (and, as a fallback,
  `accept_local=1` on the pod `lxc*` interfaces) in `/etc/sysctl.d/99-zzz-homelab-cilium-proxy.conf`. Because
  tailscaled overrides that file, `homelab-src-valid-mark.service` sets it back right after tailscaled starts and
  its timer re-checks every minute (`journalctl -u homelab-src-valid-mark` logs each reset). `cluster_status.yml`
  warns if a node shows `src_valid_mark: 1` or the timer isn't active. If it recurs, run
  `cluster_status.yml -e connectivity_test=true -e connectivity_test_only=echo-ingress-l7`. The proxy path report
  shows `src_valid_mark`/`accept_local` and the kernel's drop reasons during the test.
- **`check-log-errors` fails on the Pi** with `CONFIG_INET_UDP_DIAG` and GENEVE BIG TCP warnings: the Raspberry Pi
  OS kernel lacks those options. Both are harmless. `cluster_status.yml` counts a run as passed when those two lines
  are its only failure; any other failed test or log line still fails it.

</details>
