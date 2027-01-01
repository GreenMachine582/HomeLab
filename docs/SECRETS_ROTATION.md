# 🔄 Rotating secrets

How to replace the SSH keys, Tailscale clients and other values in `secrets.sops.yaml` without losing access to the
nodes, and a register of every secret HomeLab holds. The cluster's own secrets are in homelab-cluster's
[SECRETS.md](https://github.com/GreenMachine582/homelab-cluster/blob/main/docs/SECRETS.md).

**Quick links:** [🗺️ How it works](#️-how-it-works) · [✅ Before you start](#-before-you-start) ·
[🌐 Tailscale clients](#-tailscale-clients) · [☁️ Cloudflare rules token](#️-cloudflare-rules-token) · [🔑 SSH keys](#-ssh-keys) · [🆘 Break-glass key](#-break-glass-key) · [🧾 Other values](#-other-values) ·
[🩺 If something goes wrong](#-if-something-goes-wrong) · [🚨 If it leaked](#-if-it-leaked) ·
[🗓️ Rotation register](#️-rotation-register)

---

## 🗺️ How it works

Every rotation is **new, prove, switch, remove old**. The old credential works until the new one is proven.

| Tag | Credential | Values in `secrets.sops.yaml` |
|---|---|---|
| `tailscale_nodes` | The nodes' OAuth client: mints their join keys | `vault_tailscale_oauth_client_id` / `_secret` |
| `tailscale_admin` | The admin OAuth client, for `tailscale_admin.yml` | `vault_tailscale_admin_oauth_client_id` / `_secret` |
| `ssh_admin` | Your key, `.ssh/k8s-admin` (passphrase) | `vault_admin_ssh_pubkey` |
| `ssh_ansible` | Ansible's key, `.ssh/k8s-ansible` | `vault_homelab_ssh_pubkey` |
| `admin_sudo` | `admin`'s sudo password | `vault_admin_become_password` |
| `discord` | The Discord webhooks (check only) | `vault_discord_*` |

```bash
ansible-playbook playbooks/rotate.yml                                   # check everything, changes nothing
ansible-playbook playbooks/rotate.yml --tags ssh_admin                  # check one
ansible-playbook playbooks/rotate.yml --tags ssh_admin -e step=stage    # trust the new key next to the old
ansible-playbook playbooks/rotate.yml --tags ssh_admin -e step=finish   # prove it, switch, remove the old
```

### 📬 From a new value to a PR

`scripts/rotate-secret.sh write NAME...` does the rest, in WSL:

1. Asks for the new value, hidden, and tests it. Nothing exists yet if a test fails.
2. Starts a `chore/rotate-...` branch in your Windows clone, writes the encrypted value and dates it in the
   [register](#️-rotation-register).
3. Checks that no other value changed, commits, pushes, and opens a draft PR.
4. Waits for CI, marks the PR ready and prints what to run after the merge. **You merge it.**

If it stops partway, fix the cause and run the same command again. It uses the Windows `git`, `gh` and `rk`, because commits are
signed there, and only gives them names and encrypted values. It looks for the clone in `%USERPROFILE%\dev\HomeLab\HomeLab`; set
`HOMELAB_WINDOWS_REPO` to its `/mnt/c/...` path if yours is elsewhere.

### 🪟 If WSL can't run Windows programs

The script then stops before it asks for anything. This can happen over SSH, or when WSL has lost its handler for `.exe` files.
Make the branch yourself and use `--to`, which asks, tests, encrypts and dates the register, but leaves git to you:

1. On Windows, in the HomeLab clone. It prints the worktree's path:
   ```powershell
   rk wt start chore/rotate-tailscale-clients
   ```
2. In WSL, with that path written as `/mnt/c/...`:
   ```bash
   scripts/rotate-secret.sh write tailscale_nodes tailscale_admin --to /mnt/c/Users/<you>/dev/wt/<repo>/<worktree>
   ```
3. On Windows, in the worktree, commit both changed files and push. Then open the PR, wait for CI and merge it.
4. Run the commands step 2 printed, then `rk wt done <branch>`.

**To see whether the handler is missing:** `ls /proc/sys/fs/binfmt_misc/` should list `WSLInterop`, and this should print your Windows
version. "Exec format error" means it's missing:
```bash
(cd /mnt/c && /mnt/c/Windows/System32/cmd.exe /c ver)
```
Restarting WSL often brings it back: close its terminals, run `wsl --terminate <distro>` on Windows, and open it again. Don't use
`wsl --shutdown`, which also stops Docker Desktop. If it's still missing, `--to` always works.

> [!NOTE]
> The two `*_ssh_pubkey` values are **public** keys, so exposing them is harmless. Rotate an SSH key when its private
> half may have been copied, or as routine.

<details>
<summary>🛡️ <b>What keeps you from being locked out</b></summary>

The `users` role installs SSH keys with `exclusive: true`, which removes every other key.

- **Guard in the role:** `bootstrap.yml` stops, with nothing changed, if `secrets.sops.yaml` holds a key the controller
  doesn't use. So a merged but unfinished rotation can't lock anyone out.
- **Every node first:** `finish` removes no key until the new one has logged in to all four nodes. One node down stops
  it.
- **One node at a time:** rpi-01, rpi-02, rpi-03, then laptop-01. The first failure stops the run.
- **Timed rollback:** each node puts its old keys back after 5 minutes, unless a new login works first.
- **Two other ways in:** the SSH key you aren't rotating, and the [break-glass certificate](./K8S_SITE.md#-break-glass-when-tailscale-is-down).

A node that dies partway, or a broken sshd, still needs someone at the site.

</details>

---

## ✅ Before you start

- [ ] In WSL: `cd ~/homelab && git switch main && git pull`
- [ ] `ansible-playbook playbooks/cluster_status.yml` reaches every node.
- [ ] `ansible-playbook playbooks/rotate.yml` passes.
- [ ] **SSH keys only:** a [break-glass login](./K8S_SITE.md#-one-time-setup) works, and `sudo -k; sudo -v` works as `admin`
  on each node. Don't start until both do.

> [!IMPORTANT]
> Finish one rotation before starting the next. Each one changes the same encrypted file, so two open PRs conflict.
> The two Tailscale clients can share a PR.

**Where the passwords are:**
- **`admin`'s sudo password** is in `secrets.sops.yaml`. This prints it on screen:
  ```bash
  sops decrypt --extract '["vault_admin_become_password"]' inventories/group_vars/all/secrets.sops.yaml; echo
  ```
- **Your admin key's passphrase** is only in your password manager. To test one: `ssh-keygen -y -f .ssh/k8s-admin >/dev/null && echo OK`.
  If it's lost, replace the key with the [steps below](#-ssh-keys): they never ask for the old passphrase.

---

## 🌐 Tailscale clients

Nodes already on the tailnet aren't affected: the clients only mint join keys and manage the policy.

1. Tailscale admin console → **Settings → Trust credentials** → new OAuth client. Put the date in the description, to
   tell it from the old one.

   | Client | Scopes | Tag |
   |---|---|---|
   | `tailscale_nodes` | **Auth Keys: Write**, **Devices → Core: Read** | `tag:homelab` |
   | `tailscale_admin` | **Policy File: Write**, **Devices → Core: Write** | `tag:homelab` |

2. Test it and open the PR. It asks for the ID and the secret, and writes nothing if a test fails:
   ```bash
   scripts/rotate-secret.sh write tailscale_nodes     # or tailscale_admin, or both
   ```
   WSL can't run Windows programs? Use [these steps](#-if-wsl-cant-run-windows-programs) for this one.
3. Merge the PR.
4. In WSL, once per client:
   ```bash
   git pull
   ansible-playbook playbooks/rotate.yml --tags tailscale_nodes -e step=finish
   ```
   For the admin client, also run `ansible-playbook playbooks/tailscale_admin.yml` (a dry run).
5. Revoke the **old** client in the console. `finish` prints the last four characters of the ID to keep.
6. Run `ansible-playbook playbooks/rotate.yml --tags tailscale_nodes,tailscale_admin` once more.

> [!NOTE]
> The tests can't prove the admin client's **write** access without changing something. Check its scopes in the console
> before revoking the old one.

---

## ☁️ Cloudflare rules token

Only `cloudflare_admin.yml` uses it, so replacing it affects nothing that runs. cert-manager's DNS token is a different one:
[homelab-cluster's SECRETS.md](https://github.com/GreenMachine582/homelab-cluster/blob/main/docs/SECRETS.md#️-cloudflare-api-token).

1. Make the new token next to the old one: [K8S_SITE.md › One-time setup](./K8S_SITE.md#-one-time-setup), steps 1 to 3 of
   "Cloudflare rules token".
2. Test it and open the PR. It asks for the token, hidden, and writes nothing if a test fails:
   ```bash
   scripts/rotate-secret.sh write cloudflare_rules
   ```
   WSL can't run Windows programs? Use [these steps](#-if-wsl-cant-run-windows-programs) for this one.
3. Merge the PR, then check it in WSL. It changes nothing:
   ```bash
   git pull
   ansible-playbook playbooks/cloudflare_admin.yml
   ```
4. Delete the **old** token in Cloudflare.

> [!NOTE]
> The tests can't prove **write** access without changing a rule. Check the new token's permissions in Cloudflare before
> deleting the old one.

---

## 🔑 SSH keys

The same steps for both. Do `ssh_admin` first: Ansible keeps its own key meanwhile.

1. Make the new key pair, `.ssh/<key>.new`:
   ```bash
   scripts/rotate-secret.sh new ssh_admin     # or ssh_ansible
   ```
2. **`ssh_admin` only:** load it, so the login tests don't need the passphrase:
   ```bash
   eval "$(ssh-agent)"; ssh-add -t 2h .ssh/k8s-admin.new
   ```
3. Trust it next to the old key, on every node:
   ```bash
   ansible-playbook playbooks/rotate.yml --tags ssh_admin -e step=stage
   ```
4. Open the PR with the public key, and merge it:
   ```bash
   scripts/rotate-secret.sh write ssh_admin
   ```
   WSL can't run Windows programs? Use [these steps](#-if-wsl-cant-run-windows-programs) for this one.
5. Switch, and remove the old key:
   ```bash
   git pull
   ansible-playbook playbooks/rotate.yml --tags ssh_admin -e step=finish
   ```
   In a new terminal, or after two hours, repeat step 2 first. To rehearse the rollback before that, add
   `-e rollback_test=true`: the first node removes the old key, waits, and puts it back. It takes about 5 minutes.
6. **`ssh_admin`:** `ssh rpi-03` works with the new passphrase.
   **`ssh_ansible`:** `#security` stays quiet. The login alerts recognise Ansible by its key: `stage` adds the new
   one to them, and `finish` drops the old one. If Ansible's logins do post, run `bootstrap.yml --tags notify`.
7. Run `rotate.yml` and `cluster_status.yml`. Then delete `.ssh/<key>.old` and `.ssh/<key>.old.pub`, and replace any
   backup copy you keep.

The file names stay the same, so the inventory and `ssh rpi-03` need no change.

---

## 🆘 Break-glass key

`.ssh/homelab-user-ca` signs the one-hour logins for when Tailscale is down. The nodes trust one at a time, copied
from `.ssh`, so there's no overlap and no PR to wait for. First check that `ssh rpi-03` works: it's your way in
meanwhile.

1. Save a new passphrase in your password manager, then make the new key in WSL:
   ```bash
   cd ~/homelab && git pull
   mv .ssh/homelab-user-ca .ssh/homelab-user-ca.old
   mv .ssh/homelab-user-ca.pub .ssh/homelab-user-ca.old.pub
   ssh-keygen -t ed25519 -C homelab-user-ca -f .ssh/homelab-user-ca
   ```
2. Put its public half on every node:
   ```bash
   ansible-playbook playbooks/bootstrap.yml --tags breakglass
   ```
3. Test it on every node, with a throwaway key signed for 5 minutes. It asks for the new passphrase once:
   ```bash
   t=$(mktemp -d); ssh-keygen -q -t ed25519 -N '' -f $t/bg
   ssh-keygen -s .ssh/homelab-user-ca -I rotation-test -n admin -V +5m $t/bg.pub
   for n in laptop-01 rpi-01 rpi-02 rpi-03; do
     h=$(ssh -G $n | awk '/^hostname /{print $2}'); p=$(ssh -G $n | awk '/^port /{print $2}')
     echo "== $n"; ssh -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none -i $t/bg -p $p admin@$h 'echo OK'
   done; rm -r $t
   ```
   Every node prints `OK`, and each login posts to `#security`, as break-glass logins always should.
4. Delete the two `.old` files, and replace your offline backup of the key and its passphrase. Then date it in the
   register, in a PR.

If a node refuses it, move the `.old` files back and run step 2 again.

---

## 🧾 Other values

`admin`'s sudo password and the Discord webhooks. For a webhook, create the new one in Discord first.

1. In WSL, name what changes. Several can go in one PR:
   ```bash
   cd ~/homelab && git pull
   scripts/rotate-secret.sh write admin_sudo discord_alerts
   ```
   It asks for each value, hidden, and tests it. Then it opens the PR ([what it does](#-from-a-new-value-to-a-pr)).
   WSL can't run Windows programs? Use [these steps](#-if-wsl-cant-run-windows-programs) for this one.
2. Merge the PR.
3. Run the commands it printed. They're in the PR too:

| Name | Value | After merging |
|---|---|---|
| `admin_sudo` | `vault_admin_become_password` | `rotate.yml --tags admin_sudo -e step=finish` sets it on every node, one at a time, and tests it |
| `discord_alerts` | `vault_discord_alerts_webhook` | Nothing while the seven below are set: it's their fallback. If one is missing, run that one's playbook |
| `discord_node_boot` | `vault_discord_webhook_node_boot` | `bootstrap.yml --tags notify` |
| `discord_ssh_logins` | `vault_discord_webhook_ssh_logins` | `bootstrap.yml --tags notify`, then `controller.yml -K --tags dev_wsl` |
| `discord_etcd_backup` | `vault_discord_webhook_etcd_backup` | `cluster.yml --tags etcd_backup` |
| `discord_site_power` | `vault_discord_webhook_site_power` | `bootstrap.yml --tags laptop` |
| `discord_wol` | `vault_discord_webhook_wol` | `bootstrap.yml --tags wol` |
| `discord_ansible` | `vault_discord_webhook_ansible` | `controller.yml -K --tags client` |
| `discord_bootstrap` | `vault_discord_webhook_bootstrap` | Nothing: `bootstrap.yml` reads it on each run |

4. Check: `ansible-playbook playbooks/rotate.yml --tags admin_sudo,discord`. It changes nothing and posts nothing.
5. Delete an old webhook in Discord only after its new one has posted.

---

## 🩺 If something goes wrong

| What happened | What to do |
|---|---|
| `rotate-secret.sh` says WSL can't run Windows programs | Nothing changed. Use [`--to`](#-if-wsl-cant-run-windows-programs) |
| You want to stop before the PR merges | Delete `.ssh/<key>.new` and `.new.pub`, then run `bootstrap.yml --tags users`: it removes the staged key |
| `bootstrap.yml` stops at "secrets.sops.yaml has the key Ansible uses" (or "your admin key") | A rotation is merged but not finished. Run `finish` |
| `finish` stopped partway | Fix the cause and run it again. It continues where it stopped |
| A login failed after the old key was removed | Wait 5 minutes for the node to restore its keys, then run `rotate.yml` to see its state |
| Ansible can't log in to a node | Log in as `admin`, or with the break-glass certificate, and fix `/home/homelab/.ssh/authorized_keys` with `sudo` |

---

## 🚨 If it leaked

Speed matters more than overlap.

- **Tailscale client:** revoke it in the console first, then make the new one. Revoking ends its API tokens, but not
  auth keys it already made: delete any you don't recognise under **Settings → Keys**, and look for unknown machines.
- **Cloudflare rules token:** delete it in Cloudflare first, then make a new one. Run `cloudflare_admin.yml` and look for changes
  you didn't make.
- **SSH key:** go through [SSH keys](#-ssh-keys) straight away and don't rehearse. For Ansible's key (passwordless
  `sudo` on every node), treat the nodes as exposed too, and check the login alerts and `journalctl -u ssh`.
- **The controller itself:** follow [REMOTE_ACCESS.md › Response checklist](./REMOTE_ACCESS.md#response-checklist).

Old ciphertext stays in git history, so after an age key leaks, replace every value it could open.

---

## 🗓️ Rotation register

`scripts/rotate-secret.sh` fills in **Last rotated** in the PR that changes the value. `TBD`: not rotated since this register began (30 Dec 2026).

**Every** is how often to replace it: `N months`, or `If exposed`. On Mondays, homelab-cluster's `rotation-reminder` posts to
`#deploys` what is overdue, `TBD` or due within 30 days, here and in the cluster's own register. A secret leaves that list once the PR
that dates its row is merged, so merge it even if you changed the value by hand. Keep to those forms and to dates like
`30 Dec 2026`: it fails, and alerts, on a row it can't read.

| Secret | Where it's used | Last rotated | How | Every |
|---|---|---|---|---|
| `vault_tailscale_oauth_client_id` / `_secret` | `roles/tailscale`, when a node joins | 30 Dec 2026 | [Tailscale clients](#-tailscale-clients) | 12 months |
| `vault_tailscale_admin_oauth_client_id` / `_secret` | `tailscale_admin.yml` | 30 Dec 2026 | [Tailscale clients](#-tailscale-clients) | 12 months |
| `vault_cloudflare_rules_token` | `cloudflare_admin.yml` | 1 Jan 2027 | [Cloudflare rules token](#️-cloudflare-rules-token) | 12 months |
| `vault_admin_ssh_pubkey` | `admin` on the nodes | 30 Dec 2026 | [SSH keys](#-ssh-keys) | 12 months |
| `vault_homelab_ssh_pubkey` | `homelab` on the nodes, login alerts | 30 Dec 2026 | [SSH keys](#-ssh-keys) | 12 months |
| `vault_admin_become_password` | `admin`'s sudo password on the nodes | 30 Dec 2026 | [Other values](#-other-values) | 12 months |
| `vault_discord_alerts_webhook` | Fallback for a missing `vault_discord_webhook_*` | 30 Dec 2026 | [Other values](#-other-values) | 12 months |
| `vault_discord_webhook_node_boot` | Alerts | 30 Dec 2026 | [Other values](#-other-values) | 12 months |
| `vault_discord_webhook_ssh_logins` | Alerts | 30 Dec 2026 | [Other values](#-other-values) | 12 months |
| `vault_discord_webhook_etcd_backup` | Alerts | 30 Dec 2026 | [Other values](#-other-values) | 12 months |
| `vault_discord_webhook_site_power` | Alerts | 30 Dec 2026 | [Other values](#-other-values) | 12 months |
| `vault_discord_webhook_wol` | Alerts | 30 Dec 2026 | [Other values](#-other-values) | 12 months |
| `vault_discord_webhook_ansible` | Alerts | 30 Dec 2026 | [Other values](#-other-values) | 12 months |
| `vault_discord_webhook_bootstrap` | Alerts | 30 Dec 2026 | [Other values](#-other-values) | 12 months |
| `vault_k8s_etcd_encryption_key` | Encrypts Kubernetes Secrets in etcd | 30 Dec 2026 (created) | [K8S_CLUSTER.md › Rotating the key](./K8S_CLUSTER.md#rotating-the-key). Never replace the value in place | If exposed |
| Age keys (yours, Flux's, recovery) | Everything encrypted with SOPS | 26 Dec 2026 | [K8S_CLUSTER.md › Age keys](./K8S_CLUSTER.md#️-age-keys) | If exposed |
| Break-glass CA, `.ssh/homelab-user-ca` | One-hour SSH certificates | 30 Dec 2026 | [Break-glass key](#-break-glass-key) | If exposed |
