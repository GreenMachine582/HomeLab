# 🔄 Rotating secrets

How to replace the SSH keys and Tailscale clients in `secrets.sops.yaml` without losing access to the nodes, and a
register of every secret HomeLab holds. The cluster's own secrets are in homelab-cluster's
[SECRETS.md](https://github.com/GreenMachine582/homelab-cluster/blob/main/docs/SECRETS.md).

**Quick links:** [🗺️ How it works](#️-how-it-works) · [✅ Before you start](#-before-you-start) ·
[🌐 Tailscale clients](#-tailscale-clients) · [🔑 SSH keys](#-ssh-keys) ·
[🩺 If something goes wrong](#-if-something-goes-wrong) · [🚨 If it leaked](#-if-it-leaked) ·
[🗓️ Rotation register](#️-rotation-register)

---

## 🗺️ How it works

Every rotation is **new, prove, switch, remove old**. The old credential works until the new one is proven.

| Tag | Credential | Values in `secrets.sops.yaml` |
|---|---|---|
| `tailscale_nodes` | The nodes' OAuth client: mints their join keys | `vault_tailscale_oauth_client_id` / `_secret` |
| `tailscale_admin` | The admin OAuth client, for `tailscale_admin.yml` | `vault_tailscale_admin_oauth_client_id` / `_secret` |
| `ssh_admin` | Your key, `.ssh/homelab-edge` (passphrase) | `vault_admin_ssh_pubkey` |
| `ssh_ansible` | Ansible's key, `.ssh/homelab` | `vault_homelab_ssh_pubkey` |

```bash
ansible-playbook playbooks/rotate.yml                                   # check all four, changes nothing
ansible-playbook playbooks/rotate.yml --tags ssh_admin                  # check one
ansible-playbook playbooks/rotate.yml --tags ssh_admin -e step=stage    # trust the new key next to the old
ansible-playbook playbooks/rotate.yml --tags ssh_admin -e step=finish   # prove it, switch, remove the old
```

`scripts/rotate-secret.sh` does what needs you at the keyboard: it makes a new SSH key, and it tests a new credential
and writes it into the branch's encrypted file.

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
- [ ] **SSH keys only:** a [break-glass login](./K8S_SITE.md#-one-time-setup) works, and `sudo -v` works as `admin` on
  each node. Don't start until both do.
- [ ] A branch in a Windows worktree: `rk wt start chore/rotate-<tag>`. Below, `$WT` is its path in WSL
  (`/mnt/c/Users/<you>/dev/wt/...`).

> [!IMPORTANT]
> Finish one rotation before starting the next. Each one changes the same encrypted file, so two open PRs conflict.
> The two Tailscale clients can share a PR.

---

## 🌐 Tailscale clients

Nodes already on the tailnet aren't affected: the clients only mint join keys and manage the policy.

1. Tailscale admin console → **Settings → Trust credentials** → new OAuth client. Put the date in the description, to
   tell it from the old one.

   | Client | Scopes | Tag |
   |---|---|---|
   | `tailscale_nodes` | **Auth Keys: Write**, **Devices → Core: Read** | `tag:homelab` |
   | `tailscale_admin` | **Policy File: Write**, **Devices → Core: Write** | `tag:homelab` |

2. Test it and write it to the branch. It asks for the ID and the secret, and writes nothing if a test fails:
   ```bash
   scripts/rotate-secret.sh write tailscale_nodes $WT     # or tailscale_admin
   ```
3. Commit from Windows, open the PR and merge it. Fill in the [register](#️-rotation-register) in the same PR.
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

## 🔑 SSH keys

The same steps for both. Do `ssh_admin` first: Ansible keeps its own key meanwhile.

1. Make the new key pair, `.ssh/<key>.new`:
   ```bash
   scripts/rotate-secret.sh new ssh_admin     # or ssh_ansible
   ```
2. **`ssh_admin` only:** load it, so the login tests don't need the passphrase:
   ```bash
   eval "$(ssh-agent)"; ssh-add -t 2h .ssh/homelab-edge.new
   ```
3. Trust it next to the old key, on every node:
   ```bash
   ansible-playbook playbooks/rotate.yml --tags ssh_admin -e step=stage
   ```
4. Write the public key to the branch, then commit from Windows, open the PR and merge it. Fill in the
   [register](#️-rotation-register) in the same PR.
   ```bash
   scripts/rotate-secret.sh write ssh_admin $WT
   ```
5. Switch, and remove the old key:
   ```bash
   git pull
   ansible-playbook playbooks/rotate.yml --tags ssh_admin -e step=finish
   ```
   In a new terminal, or after two hours, repeat step 2 first. To rehearse the rollback before that, add
   `-e rollback_test=true`: the first node removes the old key, waits, and puts it back. It takes about 5 minutes.
6. **`ssh_admin`:** `ssh rpi-03` works with the new passphrase.
   **`ssh_ansible`:** the login alerts recognise Ansible by its key, so tell the nodes about the new one. Until then,
   each Ansible login posts to `#security`:
   ```bash
   ansible-playbook playbooks/bootstrap.yml --tags notify
   ```
7. Run `rotate.yml` and `cluster_status.yml`. Then delete `.ssh/<key>.old` and `.ssh/<key>.old.pub`, and replace any
   backup copy you keep.

The file names stay the same, so the inventory and `ssh rpi-03` need no change.

---

## 🩺 If something goes wrong

| What happened | What to do |
|---|---|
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
- **SSH key:** go through [SSH keys](#-ssh-keys) straight away and don't rehearse. For Ansible's key (passwordless
  `sudo` on every node), treat the nodes as exposed too, and check the login alerts and `journalctl -u ssh`.
- **The controller itself:** follow [REMOTE_ACCESS.md › Response checklist](./REMOTE_ACCESS.md#response-checklist).

Old ciphertext stays in git history, so after an age key leaks, replace every value it could open.

---

## 🗓️ Rotation register

Fill in **Last rotated** in the PR that changes the value. `TBD`: not rotated since this register began (30 Dec 2026).

| Secret | Where it's used | Last rotated | How |
|---|---|---|---|
| `vault_tailscale_oauth_client_id` / `_secret` | `roles/tailscale`, when a node joins | TBD | [Tailscale clients](#-tailscale-clients) |
| `vault_tailscale_admin_oauth_client_id` / `_secret` | `tailscale_admin.yml` | TBD | [Tailscale clients](#-tailscale-clients) |
| `vault_admin_ssh_pubkey` | `admin` on the nodes | TBD | [SSH keys](#-ssh-keys) |
| `vault_homelab_ssh_pubkey` | `homelab` on the nodes, login alerts | TBD | [SSH keys](#-ssh-keys) |
| `vault_admin_become_password` | `admin`'s sudo password on a new node | TBD | Run `passwd` as `admin` on each node, then change the value with `sops`. The role only sets it where `admin` has none, so the value alone changes nothing |
| `vault_discord_*` | Alerts | TBD | [K8S_BOOTSTRAP.md › Changing a Discord webhook](./K8S_BOOTSTRAP.md#-changing-a-discord-webhook) |
| Age keys (yours, Flux's, recovery) | Everything encrypted with SOPS | 26 Dec 2026 | [K8S_CLUSTER.md › Age keys](./K8S_CLUSTER.md#️-age-keys) |
| Break-glass CA, `.ssh/homelab-user-ca` | One-hour SSH certificates | TBD | Move the old key pair away, then the [Break-glass CA](./K8S_SITE.md#-one-time-setup) steps again |
