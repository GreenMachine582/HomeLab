# 💻 Remote access to WSL

From your laptop, anywhere, SSH into WSL on the main PC (the Ansible controller). Only your approved tailnet devices
can reach it, and every login needs **your SSH key and a TOTP code**. No ports are open to the internet and no
router changes are needed.

> [!NOTE]
> **The PC is off by default.** It's woken, WSL is started, and both are stopped again **on demand**: by you today,
> from the laptop with `pc.ps1` (waking only on the home LAN; starting and stopping WSL also over the tailnet once
> the PC is on), and later from anywhere through a Wake-on-LAN relay on the PC's LAN (a Pi Zero W, not bought yet).
> Nothing shuts down automatically. See [🖥️ Starting WSL on demand](#️-starting-wsl-on-demand),
> [🏠 From the home LAN](#-from-the-home-lan-until-the-relay),
> [🌐 Over the tailnet](#-over-the-tailnet-pc-already-on) and
> [🛰️ Relay design](#️-relay-design-pi-zero-w-not-bought-yet).

**Quick links:** [🗺️ How it works](#️-how-it-works) · [✅ Prerequisites](#-prerequisites) ·
[🔧 Setup](#-setup) · [🪟 Windows and WSL on the tailnet](#-windows-and-wsl-on-the-tailnet) ·
[🖥️ Starting WSL on demand](#️-starting-wsl-on-demand) ·
[🏠 From the home LAN](#-from-the-home-lan-until-the-relay) ·
[🌐 Over the tailnet](#-over-the-tailnet-pc-already-on) ·
[🚶 Day to day](#-day-to-day) · [🛡️ If the laptop is stolen or hacked](#️-if-the-laptop-is-stolen-or-hacked) ·
[🧪 Tests](#-tests) · [❓ Open questions](#-open-questions) · [🛰️ Relay design](#️-relay-design-pi-zero-w-not-bought-yet)

---

## 🗺️ How it works

```text
Laptop (on the tailnet as you: IdP login with MFA, device approved)
  │  ssh <user>@dev-wsl ── tailnet ACL: only admins' devices reach :22
  ▼
Main PC (woken on demand)
  ├─ Windows: Tailscale client as tag:dev-pc ── your devices reach only dev_pc_ports; answers MagicDNS for WSL
  └─ WSL (started on demand), systemd, tailscaled as dev-wsl (tag:dev-wsl)
       │  sshd: SSH key, then TOTP code, every login
       │
       │  Ansible / kubectl, leaving as tag:dev-wsl
       ▼
     Homelab nodes (tag:homelab)
```

| Layer | What | Why |
|---|---|---|
| Network | Tailnet ACL `autogroup:admin → tag:dev-wsl:22`, **device approval** on. Windows (`tag:dev-pc`): only `dev_pc_ports` from your devices | Nothing but your own approved, signed-in devices can open a connection, and Windows exposes only the dev ports you chose |
| Login | OpenSSH in WSL: `AuthenticationMethods publickey,keyboard-interactive`, PAM `pam_google_authenticator` | A fresh second factor on every login; a stolen key alone gets nowhere |
| Policy | `tailscale/policy.hujson.j2`, pushed by `tailscale_admin.yml` | Policy as code; console edits get overwritten |
| WSL setup | `controller.yml --tags dev_wsl`; you run `tailscale up` and the TOTP enrolment | WSL is the controller, so you join it by hand and the TOTP secret never touches Ansible |
| Power | PC off by default; woken, started and stopped on demand, never at boot and never automatically | The PC only runs while you want it to, and a dropped session never kills your work |
| Detection & response | Login alerts on every SSH login (dev-wsl now, the relay later), and a [removal checklist](#️-if-the-laptop-is-stolen-or-hacked) | A login you didn't make stands out, and a lost laptop is cut off from your phone in minutes |

> [!NOTE]
> **Why not Tailscale SSH check mode?** On this plan, check mode re-asks at most every 12h (`checkPeriod` other than
> the default is Premium/Enterprise only). Tailscale SSH also replaces sshd and skips its PAM stack, so it can't be
> stacked with TOTP. Tailscale stays the network layer only.

> [!IMPORTANT]
> Once WSL runs its own `tailscaled`, Ansible and kubectl traffic to the nodes leaves as `tag:dev-wsl`, not as you.
> The policy allows `tag:dev-wsl → tag:homelab` on SSH and 6443 for this reason. Don't remove that rule while
> `dev-wsl` is on the tailnet.

---

## ✅ Prerequisites

- [ ] **Device approval** is on: admin console → Settings → Device management.
- [ ] **Node key expiry** is on for the laptop (never "Disable key expiry"), and the tailnet's key expiry is set to
  **30 days** (Settings → Device management). A stolen laptop then drops off the tailnet by itself; the cost is a
  monthly IdP + MFA re-auth.
- [ ] The laptop is on the tailnet, signed in as you (an admin), and approved.
- [ ] The laptop has **full-disk encryption** and locks itself when idle.
- [ ] An authenticator app on your phone (any TOTP app).
- [ ] You can sign in to the **Tailscale admin console and your IdP from your phone**. That's how you cut off a lost
  laptop ([checklist](#️-if-the-laptop-is-stolen-or-hacked)).
- [ ] Keep your current access method (Chrome Remote Desktop) until every [test](#-tests) passes. Then remove it:
  it's a full desktop behind a Google sign-in and a PIN, which is a wider path than anything here.
  [🌐 Over the tailnet](#-over-the-tailnet-pc-already-on) covers the offsite case it was used for.

---

## 🔧 Setup

<details>
<summary><b>1. Push the policy</b></summary>

The policy adds `tag:dev-wsl`, lets admins reach it on 22, and adds `tests` that Tailscale runs on every validate.

```bash
ansible-playbook playbooks/tailscale_admin.yml                  # validate + diff
ansible-playbook playbooks/tailscale_admin.yml -e confirm=true  # apply
```

The live policy only changes when you push it. After pulling any change to `tailscale/policy.hujson.j2`, run this
step again.

</details>

<details>
<summary><b>2. Set up WSL</b></summary>

```bash
ansible-playbook playbooks/controller.yml --tags dev_wsl -K
```

- Checks WSL is in **NAT** networking mode (`wslinfo --networking-mode`) and stops if it's mirrored
  ([why](#-windows-and-wsl-on-the-tailnet)).
- Sets `[boot] systemd=true` in `/etc/wsl.conf`. This **doesn't start WSL**, at boot or ever. It only makes systemd
  WSL's init, so whenever WSL does start, `tailscaled` and `sshd` come up with it. If systemd wasn't already running,
  the play stops and asks you to run `wsl --shutdown` from Windows, reopen WSL, and run it again.
- Sets `eth0`'s MTU to 1500 (`dev_wsl_mtu`) at every boot, through `homelab-wsl-mtu.service`. WSL can start at 1280, too
  small for Tailscale's packets ([symptoms](./TROUBLESHOOTING.md#ssh-connects-then-stalls)).
- Installs and starts `tailscaled`. It never creates an auth key.
- Installs `openssh-server` and `libpam-google-authenticator`. Writes `/etc/ssh/sshd_config.d/00-dev-wsl.conf` (key
  then TOTP, only `dev_wsl_user`, no root, no passwords; sessions dropped about 3 minutes after the laptop goes
  silent; no agent forwarding or tunnels) and swaps the password prompt in `/etc/pam.d/sshd` for the TOTP prompt.
- Starts **login alerts**: every accepted SSH login posts to Discord as `dev-wsl` (the nodes' `on-ssh-success`
  watcher), once per login. A post that fails is logged instead (`journalctl -t on-ssh-success`).
  - No alert after a login? Check `systemctl status on-ssh-success`.
  - Before HomeLab #51 the watcher died on the TOTP module's own `Accepted` line and restarted every 10 s; re-run
    `controller.yml -K --tags dev_wsl` to get the fixed one.

> [!NOTE]
> **Ansible logins to the nodes aren't posted.** Each playbook run posts one `🤖 [Ansible]` summary instead
> (`callback_plugins/run_notify.py`, webhook in `~/.config/homelab/run-notify.webhook` from `controller.yml`).
> A node skips a login only when all three match: user `homelab`, the Ansible key (by SHA256 fingerprint), and a
> source that `tailscale whois` names `dev-wsl`. A Tailscale identity can't be faked with an IP address. Every other
> login still alerts, with the machine name and key: `admin`, break-glass certificates, other keys, other machines,
> LAN addresses, or a failed lookup. Skipped logins are logged on the node (`journalctl -t on-ssh-success`). The case
> left is someone already on dev-wsl, and dev-wsl's own login alert covers that.
- Ends with a list of whatever manual steps are still missing (steps 3–6), and warns if MagicDNS names stop
  resolving in WSL.

`dev_wsl_user` defaults to the user running the play; set it in `overrides.yml` if your WSL login differs.

</details>

<details>
<summary><b>3. Join WSL to the tailnet</b></summary>

```bash
sudo tailscale up --hostname=dev-wsl --advertise-tags=tag:dev-wsl --accept-dns=false
```

- Open the login link and sign in as yourself. Then approve `dev-wsl` in the admin console.
- `--accept-dns=false` leaves WSL's DNS alone (`k8s_client` manages `/etc/hosts`, and WSL generates
  `resolv.conf`). MagicDNS names keep resolving through the Windows client. Step 7 confirms it.
- No `--ssh`: sshd answers on 22, not Tailscale SSH.

</details>

<details>
<summary><b>4. Add the laptop's key</b></summary>

On the laptop, make a key **with a strong, unique passphrase**, used only for dev-wsl. One key per destination
means you can revoke one without the other:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/dev-wsl -C "laptop → dev-wsl"
```

Append `~/.ssh/dev-wsl.pub` to `~/.ssh/authorized_keys` in WSL (mode `600`, `~/.ssh` mode `700`). Then on the
laptop, in `~/.ssh/config`, with `User` set to `dev_wsl_user`:

```text
Host dev-wsl
  HostName dev-wsl
  User <user>
  IdentityFile ~/.ssh/dev-wsl
  IdentitiesOnly yes
  # the agent forgets the key after an hour
  AddKeysToAgent 1h
  ForwardAgent no
```

> [!NOTE]
> **Windows laptop:** the config lives in `C:\Users\<you>\.ssh\config`. The Windows `ssh-agent` service keeps added
> keys **across reboots** (in the registry), and it may refuse the `1h` lifetime (`agent refused operation`). Use
> `AddKeysToAgent no` instead and leave the `ssh-agent` service disabled (`Get-Service ssh-agent` shows
> `Stopped`/`Disabled`). You then type the key's passphrase on every connection, and nothing stays unlocked on the
> laptop.

Keep the TOTP secret and scratch codes off the laptop's disk (your password manager is fine).

</details>

<details>
<summary><b>5. Enrol TOTP</b></summary>

In WSL, as `dev_wsl_user` (not with sudo):

```bash
google-authenticator -t -d -f -r 3 -R 30 -w 3
```

Time-based, no code reuse, at most 3 logins per 30 seconds, and a window of 3 codes for clock drift. Scan the QR
code with your authenticator app and store the **emergency scratch codes** in your password manager. The secret
lives only in `~/.google_authenticator`.

</details>

<details>
<summary><b>6. Tag the Windows client</b></summary>

In **admin PowerShell** on the PC:

```powershell
tailscale up --advertise-tags=tag:dev-pc --hostname=dev-pc --unattended --reset
```

Sign in as yourself, then approve the device in the admin console if asked.

- `--hostname=dev-pc` gives Windows a stable tailnet name (otherwise it's the computer name).
- `--unattended` keeps the client running with **no one signed in to Windows**, which is the normal state after a
  remote wake. Without it, MagicDNS for WSL and your dev ports vanish until someone logs in.
- `--reset` is needed because Windows' `tailscale up` otherwise insists you restate every flag set before.
- Afterwards, re-tick **Use Tailscale DNS** in the tray menu if it's off (WSL depends on it).
- Set `dev_pc_ports` to the dev ports your devices should reach, and push the policy again (step 1). See
  [🪟 Windows and WSL on the tailnet](#-windows-and-wsl-on-the-tailnet).
- `requested tags [tag:dev-pc] are invalid or not permitted` means the live policy predates `tag:dev-pc`. Pull,
  push the policy again (step 1), then retry.

</details>

<details>
<summary><b>7. Check Ansible still reaches the nodes</b></summary>

```bash
ansible-playbook playbooks/cluster_status.yml
```

If this fails right after step 3, the `tag:dev-wsl → tag:homelab` rule isn't live. Re-run step 1. If node names
don't resolve, the Windows client or its DNS setting is off.

</details>

---

## 🪟 Windows and WSL on the tailnet

The PC runs **two** Tailscale nodes, and both stay on:

| Node | What | Carries |
|---|---|---|
| `dev-pc` (`tag:dev-pc`) | The Windows Tailscale client, in unattended mode | Windows apps' tailnet traffic (local dev work), and **MagicDNS for WSL** |
| `dev-wsl` (`tag:dev-wsl`) | `tailscaled` inside WSL | WSL's tailnet traffic: Ansible, kubectl, and your SSH into WSL |

- **NAT networking mode is required.** WSL's default NAT mode runs it as its own small VM with its own network
  stack, so the two clients never meet. **Mirrored** mode shares the PC's interfaces, where they clash and WSL's sshd
  would also listen on the LAN. `controller.yml --tags dev_wsl` checks this and stops on mirrored.
- **DNS goes through Windows.** WSL runs with `--accept-dns=false` and resolves through Windows, whose client answers
  MagicDNS. That's how Ansible finds `<node>.<tailnet>.ts.net`. If the Windows client is off, WSL loses those names.
- **Windows is tagged** so it leaves `autogroup:self`. Untagged, every one of your devices (a stolen laptop included)
  could reach **every** port on Windows: SMB, RDP, dev servers, and later the relay's sshd on 2222. Tagged:
  - your devices reach only `dev_pc_ports` (`group_vars/all/main.yml`, e.g. `[8096]`; empty means nothing);
  - Windows keeps reaching the nodes (`ssh_port`, 22, 6443), the Gateway's HTTPS
    ([admin path](#-admin-path-to-authhome)) and, in break-glass, the site route. WSL's site LAN traffic also goes
    out through Windows, since WSL doesn't accept routes.
- The policy's `tests` check that SMB (445), RDP (3389) and 2222 stay closed unless you list them. 2222 opens only
  with `dev_pc_control_tailnet` ([Over the tailnet](#-over-the-tailnet-pc-already-on)), and never for `tag:dev-wsl`.

---

## 🔑 Admin path to auth.home

The Authentik admin UI and API are only on `auth.home.green-tech-hub.com`, and Grafana and the other `*.home` names
are LAN-only too. Public DNS points `*.home` at the cluster Gateway's LAN IP (`gateway_lan_ip` in `overrides.yml`), and
the `*.home` certificate covers them. From anywhere, a single-address Tailscale route gets your devices there, without
opening the site LAN.

**How it works**
- **Route:** laptop-01 always advertises `gateway_lan_ip/32` (`host_vars/laptop-01.yml`). Approve it **once** in the
  Tailscale console (Machines → laptop-01 → Edit route settings). The approval stays while laptop-01 advertises it.
  The policy auto-approves nothing.
- **ACL:** `autogroup:admin` and `tag:dev-pc` reach `gateway_lan_ip:443` only. The policy `tests` check that :80 on
  the Gateway, the site router and `tag:homelab` are denied; Tailscale rejects a policy whose tests fail.
- **Devices:** admin devices need to accept routes. Windows, macOS, iOS and Android do by default. On Linux run
  `tailscale set --accept-routes`. **Never** accept routes on a device that sits on the site LAN. WSL doesn't accept
  routes; its traffic goes out through Windows (`tag:dev-pc`).
- **Two nodes, two jobs:** laptop-01 routes the /32 onto the LAN, and rpi-03 alone answers ARP for the Gateway IP
  (homelab-cluster `l2-announcement-policy.yaml`). A node shouldn't do both: traffic forwarded in from `tailscale0`
  would have to reach Cilium's load balancer on that same node.

**What it exposes, and what it doesn't**
- It changes nothing on the internet side: no new DNS record, tunnel, port or UFW rule. Cloudflare still publishes
  only `auth.`.
- The tailnet reaches **one address on one port**: the Envoy Gateway's HTTPS, which the site LAN already sees. Behind
  it, each service still wants its own login (Authentik, with MFA).
- Only your admin devices (signed in with MFA, device-approved) and Windows on the PC get it. Other tailnet members
  and the homelab nodes don't.
- A subnet route only lets tailnet devices start connections into the LAN. Nothing at the site can start a
  connection to your devices through it.
- Compare the site /24: approved, it gives the same devices every port on every site device (router UI, node SSH and
  kubelet, other people's devices). That's why it stays break-glass ([K8S_SITE.md](./K8S_SITE.md#️-router-ui)).

**Side effects to know**
- **One source address.** laptop-01 SNATs the routed traffic, so Authentik, Grafana and Envoy see every tailnet visit
  as coming from laptop-01's LAN IP. Authentik's reputation policy scores per IP (and per username): enough failed
  logins over the tailnet blocks the whole admin path at once ("Flow does not apply to current user"). Clear the score
  in Admin → Customization → Reputation scores, or with `ak shell`.
- **Depends on both nodes.** If laptop-01 is down there's no route (and no control plane). If rpi-03 is down there's
  no Gateway IP, and no Authentik either (its database is there). For laptop-01, use the RDP PC at the site.
- **The public host is a separate fix.** An admin session made on `auth.green-tech-hub.com` still reaches the admin
  API, because the public route serves `/api/v3/`. Denying admin logins there is the next step of this design.

---

## 🖥️ Starting WSL on demand

Nothing starts WSL at boot, and the PC isn't kept awake. Two things have to happen before `ssh dev-wsl` works:

1. **The PC is on.** Turn Fast Startup off (it gets in the way of Wake-on-LAN). No never-sleep power plan.
2. **WSL is running and stays running.** WSL stops shortly after its last Windows-side process (`wsl.exe`) exits,
   and an incoming SSH session doesn't count as one. So something has to hold WSL open while you're connected.

| | Wake the PC | Start WSL and hold it open |
|---|---|---|
| **By hand** | You: at the PC, or Chrome Remote Desktop | Open a WSL terminal and leave it open (or run `wsl.exe -d <Distro> --exec sleep infinity` in a minimised window) |
| **On the home LAN** | `pc.ps1 start` | `pc.ps1 wsl-open`, which starts the same "HomeLab WSL" task ([From the home LAN](#-from-the-home-lan-until-the-relay)) |
| **Offsite, PC already on** | Not possible: Wake-on-LAN needs the LAN (or the relay) | `pc.ps1 wsl-open`, over the tailnet with the `pc-ts` key ([Over the tailnet](#-over-the-tailnet-pc-already-on)) |
| **With the relay** | `ssh wol-relay pc-start` | `ssh wol-relay wsl-open`, which starts the on-demand task "HomeLab WSL" ([Relay design](#️-relay-design-pi-zero-w-not-bought-yet)) |

`<Distro>` is the WSL distro's name from `wsl -l -v` (the default here is `Ubuntu`).

**Stopping** is also explicit: `pc.ps1 wsl-close`, `shutdown`, `sleep` or `restart` on the home LAN, later the same
through the relay. A dropped, expired or closed SSH session never shuts down the PC or WSL.

> [!WARNING]
> The "HomeLab WSL" task has to run while **no one is logged in**, the normal state after a remote wake. The
> installer registers it as **S4U** ("run whether user is logged on or not" without a stored password), as the
> Windows user who owns the distro, since SYSTEM can't see per-user distros. If WSL won't start under S4U, re-run
> the installer with `-StoredPassword`, which needs an account password (a Windows Hello-only account may block it).
> See [Open questions](#-open-questions).

---

## 🏠 From the home LAN (until the relay)

Until the Pi exists, the laptop does the relay's job itself whenever it's on the **home LAN**: it wakes the PC with
Wake-on-LAN and runs the same Windows-side commands the relay will use. When the relay arrives, only the caller
changes.

```text
Laptop (home LAN)
  │  pc.ps1 start ─────────── Wake-on-LAN magic packet → PC's MAC
  │  pc.ps1 <other command> ─ find the PC's IP by MAC, then ssh -p 2222 (key pc-lan, LAN only)
  ▼
Windows OpenSSH :2222 → pc-control.ps1 (forced command, allow-list only)
```

| Command | What it does |
|---|---|
| `start` | Sends Wake-on-LAN, then waits up to 3 minutes for Windows to answer on 2222 |
| `status` | Prints whether the PC is up and WSL is running |
| `wsl-open` | Starts the "HomeLab WSL" task and waits until `tailscaled` and `sshd` are active |
| `wsl-close` | Stops the task, then `wsl --terminate <Distro>` (never `--shutdown`: that stops `docker-desktop` too) |
| `sleep` | Sleeps the PC after about 5 seconds (through the "HomeLab Sleep" task, so the reply gets back first). `start` wakes it |
| `restart` / `shutdown` | `shutdown /r` or `/s` with a 60-second delay. After a restart, run `wsl-open` again |

A full session:

```powershell
.\scripts\laptop\pc.ps1 start      # wake the PC
.\scripts\laptop\pc.ps1 wsl-open   # start WSL               (key passphrase)
ssh dev-wsl                        # work                    (key + TOTP)
.\scripts\laptop\pc.ps1 wsl-close  # stop WSL                (key passphrase)
.\scripts\laptop\pc.ps1 shutdown   # or sleep                (key passphrase)
```

Run these through `powershell -ExecutionPolicy Bypass -File …` if your execution policy blocks scripts.

`pc: <MAC> not found on this network` means one of three things: the PC is off, the laptop isn't on the home LAN,
or the MAC in `pc.json` belongs to an adapter that isn't connected right now (for example, Ethernet unplugged).

<details>
<summary><b>One-time setup</b></summary>

1. **The PC's Wake-on-LAN prep:** BIOS and NIC settings in [PC prep for Wake-on-LAN](#pc-prep-for-wake-on-lan).
   The Ethernet cable has to be **plugged in and connected**: in `getmac /v`, the Ethernet line shows a MAC, not
   `Media disconnected`. Note that MAC. `pc.ps1` finds the PC by its MAC, so `"mac"` in `pc.json` must belong to
   an adapter that's connected right now.

   > [!NOTE]
   > **Wi-Fi stopgap (no cable yet):** put the Wi-Fi adapter's MAC in `pc.json` instead. `status`, `wsl-open`,
   > `wsl-close`, `sleep`, `restart` and `shutdown` all work, but `start` can't wake the PC: Wake-on-LAN needs the
   > wired connection. After `sleep` or `shutdown`, wake the PC by hand. Once the cable is in, switch `"mac"` back
   > to the Ethernet MAC.
2. **On the laptop**, make a key just for this, with a strong passphrase:

   ```powershell
   ssh-keygen -t ed25519 -f $HOME\.ssh\pc-lan -C "laptop → pc (LAN)"
   ```

   and `~\.homelab\pc.json`:

   ```json
   { "mac": "AA-BB-CC-DD-EE-FF", "user": "<windows user>", "key": "~/.ssh/pc-lan" }
   ```

3. **On the PC**, in **admin PowerShell**, from the repo:

   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\windows\Install-PcControl.ps1 -PublicKey "<contents of pc-lan.pub>"
   ```

   It's safe to re-run, and re-running it is how you update `pc-control.ps1` or add a key. It sets up:
   - **OpenSSH Server on 2222**, started automatically, with `PasswordAuthentication no`, `AllowUsers <you>` and
     `AllowTcpForwarding no`. Its firewall rule allows the **home LAN's CIDR only**, not `LocalSubnet`, which would
     also cover the Tailscale adapter's range. The tailnet policy keeps 2222 closed as well, unless you turn on
     [Over the tailnet](#-over-the-tailnet-pc-already-on), which adds a separate rule and key for the laptop.
   - **`C:\HomeLab`**, writable only by Administrators and SYSTEM, holding `pc-control.ps1`, `pc-control.json`
     (the distro) and `pc-control.log`. It's locked down because the SSH key runs the script elevated, and anything
     unelevated (WSL included) must not be able to rewrite it.
   - **The key** in `administrators_authorized_keys` as
     `restrict,from="<home LAN CIDR>",command="powershell … C:\HomeLab\pc-control.ps1" ssh-ed25519 …`, so it
     can only run the allow-list, and only from the home LAN.
   - **The tasks:** "HomeLab WSL" (S4U, no trigger) and "HomeLab Sleep" (SYSTEM).
   - **Hibernation and Fast Startup off** (`powercfg /h off`), so `sleep` sleeps and Wake-on-LAN works from shutdown.

   The home LAN is detected from the PC's default route. Pass `-LanCidr` to override, and `-Distro` if yours isn't
   `Ubuntu`.

4. **First connection** from the laptop: `.\scripts\laptop\pc.ps1 status`. Accept the host key. It's pinned under
   the alias `dev-pc-lan`, so a new DHCP address doesn't trigger a warning, but a new host key does.

</details>

> [!NOTE]
> **No TOTP here, on purpose.** Windows OpenSSH can't do a second factor. Instead the key is passphrase-protected,
> accepted only from the home LAN, and can only run the six actions. The worst a stolen, unlocked laptop on your
> LAN could do is power the PC on or off. When the relay is live, remove this key from
> `administrators_authorized_keys`: the relay's `pc` user (key + TOTP) replaces it.

---

## 🌐 Over the tailnet (PC already on)

When you're away from home and the PC is on (`dev-pc` shows online in `tailscale status`), `pc.ps1` can still start
and stop WSL. If it doesn't find the PC on the local network, it connects to `dev-pc:2222` over the tailnet with a
**second key, `pc-ts`**. That key can only run three actions:

| Over the tailnet | Home LAN only |
|---|---|
| `status`, `wsl-open`, `wsl-close` | `start` (Wake-on-LAN), `sleep`, `restart`, `shutdown` |

```powershell
.\scripts\laptop\pc.ps1 wsl-open   # "pc: not on the home LAN, using the tailnet (dev-pc)"   (pc-ts passphrase)
ssh dev-wsl                        # key + TOTP, as always
.\scripts\laptop\pc.ps1 wsl-close  # (pc-ts passphrase)
```

`-Via lan` or `-Via tailnet` forces one path. It can't wake a PC that's off: that still needs the home LAN or the
relay.

**What enforces the limit.** The PC enforces it, not `pc.ps1`. The `pc-ts` line in `administrators_authorized_keys`
is

```text
restrict,from="<laptop tailnet IP>/32",command="powershell … pc-control.ps1 -Scope tailnet" ssh-ed25519 …
```

so whatever the client sends, `pc-control.ps1` runs with the `tailnet` allow-list. Anything else is refused, logged
and alerted. The layers, outside in:

1. **Tailnet:** device approval and node-key expiry. The ACL `autogroup:admin → tag:dev-pc:2222` exists only with
   `dev_pc_control_tailnet: true`, and the policy `tests` check that `tag:dev-wsl` can't reach 2222.
2. **Windows Firewall:** `HomeLab-sshd-2222-tailnet` allows 2222 on the Tailscale adapter from the laptop's tailnet
   IP only.
3. **sshd:** key only (`PasswordAuthentication no`, `AllowUsers <you>`), and `from=` pinned to the same IP.
4. **The key:** passphrase-protected, used for nothing else. `restrict` means no PTY and no forwarding.
5. **The forced command:** the scope is fixed per key, and actions match exactly (case-sensitive, no arguments).
6. **Detection:** every action and every refusal posts to Discord as `🖥 [dev-pc] tailnet …`, and goes to
   `C:\HomeLab\pc-control.log`.

> [!NOTE]
> **No TOTP here, on purpose** (same reason as the LAN key: Windows OpenSSH can't ask for a second factor). The worst
> a stolen, unlocked laptop with the `pc-ts` passphrase can do is start or stop WSL. Getting **into** WSL still takes
> the dev-wsl key and a TOTP code, and the Discord alert tells you it happened. Stronger options, if you want them
> later: a TOTP check inside `pc-control.ps1` (`ssh -t`, secret in `C:\HomeLab`), or the relay.

<details>
<summary><b>One-time setup</b></summary>

Needs the [home LAN setup](#-from-the-home-lan-until-the-relay) first (sshd on 2222 and the tasks).

1. **On the laptop**, a separate key, with its own strong passphrase:

   ```powershell
   ssh-keygen -t ed25519 -f $HOME\.ssh\pc-ts -C "laptop → pc (tailnet)"
   tailscale ip -4      # the laptop's tailnet IP, for step 2
   ```

   Add it to `~\.homelab\pc.json`: `"tailnetKey": "~/.ssh/pc-ts"` (and `"tailnetHost"` if Windows isn't `dev-pc`).
2. **On the PC**, in **admin PowerShell**, from the repo:

   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\windows\Install-PcControl.ps1 `
     -TailnetKey "<contents of pc-ts.pub>" -TailnetFrom <laptop tailnet IP> -SetWebhook
   ```

   - `-SetWebhook` asks for a Discord webhook URL (a dedicated one is best, like the per-sender webhooks in
     `group_vars/all/main.yml`). It's stored in `C:\HomeLab\pc-control.webhook`, readable only by Administrators and
     SYSTEM, not by Users like the rest of `C:\HomeLab`. Leave it out on later re-runs to keep the saved URL.
   - Re-running without `-TailnetKey` keeps the tailnet key and firewall rule. To remove them, delete the `pc-ts`
     line from `administrators_authorized_keys` and run
     `Remove-NetFirewallRule -Name HomeLab-sshd-2222-tailnet`.
   - If the laptop's tailnet IP ever changes (a re-added device gets a new one), re-run with the new `-TailnetFrom`.
3. **The policy:** in WSL, set `dev_pc_control_tailnet: true` in `overrides.yml`, then run `tailscale_admin.yml`
   (validate and diff), then again with `-e confirm=true`.
4. **Check** from off the home LAN (a phone hotspot will do): `pc.ps1 status`, then
   `Test-RemoteAccess.ps1 -PcControlTailnet`.

</details>

## 🚶 Day to day

```bash
ssh dev-wsl
```

1. Unlock the key: its passphrase, or your SSH agent within its hour. A Windows laptop with no agent asks for the
   passphrase every time ([step 4](#-setup)).
2. Enter the current code from your authenticator app when asked for `Verification code:`.

On the home LAN, `pc.ps1` wakes the PC and starts WSL first ([full session](#-from-the-home-lan-until-the-relay)).
With the relay, from anywhere, a full session is:

```bash
ssh wol-relay pc-start      # wake the PC          (key + TOTP)
ssh wol-relay wsl-open      # start WSL            (key + TOTP)
ssh dev-wsl                 # work                 (key + TOTP)
ssh wol-relay wsl-close     # stop WSL             (key + TOTP)
ssh wol-relay pc-shutdown   # or pc-sleep          (key + TOTP)
```

Every connection asks for a code. That's deliberate: there's no connection sharing (`ControlMaster`), because a
lingering shared connection would let malware on the laptop run commands without one.

---

## 🛡️ If the laptop is stolen or hacked

### What an attacker needs

| Scenario | They have | They still need |
|---|---|---|
| **Stolen** (off or locked) | Tailnet membership (until removed or its key expires), the encrypted key files | The laptop's disk-encryption/login password, each key's passphrase, **and** a TOTP code from your phone |
| **Hacked** (malware while you use it) | Anything you type (passphrases), a loaded agent, any open session | TOTP codes are single-use, so a captured code can't be replayed, but an **open session can be ridden**. Hence the short agent lifetime, no connection sharing, login alerts, and the limits on what each login can reach |

### Blast radius

What a successful login can reach, so you know what to rotate:

- **dev-wsl** is the homelab's Ansible controller: the nodes' SSH key, the kubeconfig,
  your SOPS age key (which opens HomeLab's `secrets.sops.yaml` and every cluster secret) and Flux's, and the break-glass CA (passphrase-protected). The age recovery key is
  offline only. `sudo` in WSL keeps its password; never make it
  NOPASSWD.
- **Windows:** WSL interop lets anything in WSL run Windows programs as your (admin) Windows account and read all of
  `C:`. **Known risk, kept on deliberately**: disabling it (`[interop] enabled=false`) would break Windows tools
  from WSL day to day. Over the tailnet, Windows itself exposes only `dev_pc_ports`.
- **The laptop's `pc-lan` key** (until the relay): from the home LAN only, the six `pc-control.ps1` actions. At
  worst, the PC gets powered on or off.
- **The laptop's `pc-ts` key** (with `dev_pc_control_tailnet`): from the laptop's tailnet IP only, `status`,
  `wsl-open` and `wsl-close`. At worst, WSL gets started (still behind key + TOTP) or stopped under you. Each use
  posts to Discord.
- **pc-control itself** runs elevated on Windows, so a bug in `pc-control.ps1` would be admin code execution for
  whoever holds a key. That's why it matches actions exactly and parses no arguments, why `C:\HomeLab` is writable
  only by Administrators, and why `tag:dev-wsl` can't reach 2222.
- **The relay:** only the six commands. The laptop's login there has no shell and no sudo
  ([Relay design](#the-pieces)).

### Response checklist

From your phone, as soon as you notice:

1. **Tailscale admin console → remove the laptop.** It loses tailnet access at once. Its open SSH sessions stall,
   and sshd drops them within about 3 minutes (`ClientAliveInterval 60`, `ClientAliveCountMax 3`).
2. **Your IdP:** sign out all sessions and change the password.
3. **Look for logins you didn't make:** the login alerts (and `🖥 [dev-pc]` pc-control alerts), and
   `journalctl -u ssh` / `last` on dev-wsl and the relay.

Back at the PC:

4. Remove the laptop's keys from `~/.ssh/authorized_keys` on dev-wsl and the relay, and its `pc-lan` and `pc-ts`
   keys from `C:\ProgramData\ssh\administrators_authorized_keys` on the PC. Re-enrol TOTP
   (`google-authenticator`) only if the phone was lost too.
5. **If anyone got in**, treat everything dev-wsl holds as exposed and rotate it: every value in
   `secrets.sops.yaml`, the nodes' SSH key, cluster credentials, the age keys (yours and Flux's), the Tailscale OAuth clients, and the Cloudflare
   token (steps: [SECRETS_ROTATION.md](./SECRETS_ROTATION.md#-if-it-leaked) for this repo, homelab-cluster `docs/SECRETS.md` for
   the cluster's). Check Windows too, given interop.
6. A replacement laptop gets **new** keys, then device approval as usual.

---

## 🧪 Tests

All of these must pass before you retire Chrome Remote Desktop. Start with the script: from the laptop, with the PC
awake and WSL running, it checks the items marked 🤖 and lists the rest.

```powershell
powershell -ExecutionPolicy Bypass -File scripts\laptop\Test-RemoteAccess.ps1   # -DevPcPorts 8096 by default
```

- [ ] A new device shows **Needs approval** and can't reach anything until you approve it.
- [ ] `ssh dev-wsl` asks for the TOTP code every time, and a wrong code is refused.
- [ ] 🤖 Without the key (`ssh -o PubkeyAuthentication=no dev-wsl`) you're refused before the TOTP prompt.
- [ ] `ssh root@dev-wsl` and any other user are refused.
- [ ] `cluster_status.yml` from WSL still reaches every node.
- [ ] WSL starts only on demand: after a reboot, `dev-wsl` stays offline until something starts WSL, then
  `tailscaled` and `sshd` come up without any manual step inside WSL.
- [ ] **Removal drill:** with a session open, remove the laptop in the admin console. It can't reach `dev-wsl:22`,
  and the open session drops within a few minutes. Then re-add the laptop.
- [ ] `ssh -A dev-wsl` gets no forwarded agent (`ssh-add -l` inside says it can't connect).
- [ ] Every login to dev-wsl posts a Discord alert naming `dev-wsl`.
- [ ] `wslinfo --networking-mode` in WSL prints `nat`.
- [ ] 🤖 `dev-wsl` and `dev-pc` are online with their tags, and `dev-wsl:22` is open.
- [ ] 🤖 From the laptop, Windows answers only on `dev_pc_ports`: `nc -zv dev-pc <port>` works for a listed port, and
  445 / 3389 time out.
- [ ] With both clients up, `ssh <node>.<tailnet>.ts.net` from WSL still resolves and connects.

From the home LAN (`pc.ps1`):

- [ ] `start` wakes the PC from a **full shutdown** and from **sleep** (needs the PC on Ethernet).
- [x] `wsl-open` reports WSL ready with **no one logged in to Windows** (the S4U task works), and `ssh dev-wsl`
  then connects.
- [x] `wsl-open` reports WSL ready while logged in to Windows, and `ssh dev-wsl` then connects.
- [x] `status` reports the PC up and WSL running or stopped.
- [x] `wsl-close` stops WSL.
- [x] `shutdown` shuts the PC down after 60 seconds.
- [x] `sleep` sleeps the PC.
- [x] `restart` restarts the PC, and `wsl-open` works afterwards.
- [x] A dropped or closed SSH session leaves the PC and WSL running.
- [x] The `pc-lan` key is refused for anything off the allow-list: `ssh -p 2222 -i ~/.ssh/pc-lan <user>@<pc ip>
  whoami` prints `refused`, and the attempt shows in `C:\HomeLab\pc-control.log`.
- [x] Windows sshd on 2222 refuses password logins (`ssh -o PubkeyAuthentication=no -p 2222 <user>@<pc ip>`).
- [x] From the laptop over the tailnet, `dev-pc:2222` is closed (until `dev_pc_control_tailnet` is turned on).

Over the tailnet (`dev_pc_control_tailnet: true`; 🤖 = `Test-RemoteAccess.ps1 -PcControlTailnet`):

- [ ] Off the home LAN with the PC on, `pc.ps1 status` and `wsl-open` work over the tailnet, then `ssh dev-wsl`
  connects.
- [ ] Off the home LAN, `pc.ps1 shutdown` stops at "home-LAN only" in the script.
- [ ] 🤖 The `pc-ts` key is refused for `shutdown` and `whoami` by the PC itself.
- [ ] 🤖 `dev-pc:2222` is open from the laptop, and 445 / 3389 still time out.
- [ ] From WSL, `nc -zv dev-pc 2222` times out (the policy test also checks this).
- [ ] On the home LAN, `ssh -p 2222 -i ~/.ssh/pc-ts <user>@<pc LAN ip> status` is refused (`from=` is the tailnet IP).
- [ ] Every action, and every refusal, posts a `🖥 [dev-pc]` Discord alert.
- [ ] `C:\HomeLab\pc-control.webhook` can't be read from an unelevated PowerShell (`Get-Content` is denied).

Once the relay exists (all from offsite, not just the LAN):

- [ ] `pc-start` wakes the PC from a **full shutdown** and from **sleep**.
- [ ] `wsl-open`, `wsl-close`, `pc-sleep`, `pc-restart` and `pc-shutdown` each do what they say.
- [ ] The Pi's trigger key is refused for anything outside `pc-control.ps1`'s allow-list (e.g. `ssh … whoami`).
- [ ] The laptop's `pc-lan` key is removed from `administrators_authorized_keys`.
- [ ] `ssh wol-relay` with no command, `ssh wol-relay bash` and `ssh wol-relay whoami` are all refused (the `pc`
  user only runs the six commands).
- [ ] The relay's admin user is refused over the tailnet, even with its key.
- [ ] The removal drill above also cuts off the relay.
- [ ] The PC is still found after its IP address changes.
- [ ] After a power cut, the relay rejoins the tailnet by itself and does **not** wake the PC.
- [ ] A hung Pi reboots itself (hardware watchdog).

---

## ❓ Open questions

1. ~~The on-demand task while logged off~~ **Settled:** S4U works. With no one logged in to Windows,
   `pc.ps1 wsl-open` reported WSL ready, so `-StoredPassword` isn't needed.
2. ~~Tailscale on both Windows and WSL~~ **Settled:** both stay on, Windows tagged `tag:dev-pc`, WSL in NAT mode.
   See [🪟 Windows and WSL on the tailnet](#-windows-and-wsl-on-the-tailnet).
3. **Break-glass desktop access:** built-in Windows RDP allowed only from the Tailscale interface, or none at all.

4. ~~`wsl.exe` from a Windows OpenSSH session~~ **Settled:** it works. The first `pc.ps1 wsl-open` printed
   `ready (tailscaled and ssh active)`, so `wsl-open`'s `wsl.exe --exec systemctl is-active` checks from inside the
   SSH session confirm readiness; it doesn't need to be start-only.

**Relay decisions (settled):**

- **Finding the PC:** by its **MAC address** only. There's no router access, so no DHCP reservations; the MAC is
  needed for Wake-on-LAN anyway. Each command looks up the PC's current IP with `arp-scan --localnet`.
- **Windows account:** admin, so the Pi's key goes in `C:\ProgramData\ssh\administrators_authorized_keys`.
- **Ansible to the relay:** a separate admin user, key-only and accepted **only from the home LAN**. The laptop's
  `pc` user (key + TOTP over the tailnet) can only run the six commands, so a stolen or hacked laptop never reaches
  a shell or sudo on the Pi.
- **No automatic shutdown:** the laptop stops WSL and the PC explicitly. A dropped session never shuts anything down.
- **Relay reboots never wake the PC** (`wol_wake_at_boot: false`), and the Pi is kept always on
  ([Keeping the relay on](#keeping-the-relay-on)).

---

## 🛰️ Relay design (Pi Zero W, not bought yet)

The design so far. The Windows side is built (used from the home LAN until then); the Pi is not bought yet.

```text
Laptop
  │  ssh wol-relay <command> ── tailnet ACL: admins → tag:wol-relay:22; user pc, key + TOTP
  ▼
wol-relay (Pi Zero W, tag:wol-relay, home LAN, Wi-Fi) → pc-dispatch (the six commands only)
  │  pc-start: Wake-on-LAN magic packets → PC's MAC; poll until Windows answers on 2222
  │  others:   find the PC's IP by MAC (arp-scan), then
  │            ssh -i ~/.ssh/pc-trigger -p 2222 <winuser>@<pc ip> <action>   (LAN only)
  ▼
Windows OpenSSH (port 2222) → pc-control.ps1 (forced command, allow-listed actions only)
  │  wsl-open / wsl-close / sleep / restart / shutdown
  ▼
Laptop: ssh dev-wsl ── key + TOTP
```

### The six commands

Run from the laptop as `ssh wol-relay <command>`:

| Command | What it does | How |
|---|---|---|
| `pc-start` | Wake the PC | Wake-on-LAN to the PC's MAC, then poll until Windows answers on 2222. Never touches Windows itself |
| `pc-shutdown` | Shut down | `shutdown /s /t 60` |
| `pc-restart` | Restart | `shutdown /r /t 60`. WSL isn't started afterwards: run `wsl-open` |
| `pc-sleep` | Sleep | `rundll32 powrprof.dll,SetSuspendState 0,1,0`. Needs hibernation off (`powercfg /h off`), or it hibernates instead. `pc-start` wakes it |
| `wsl-open` | Start WSL and keep it running | Starts the on-demand task "HomeLab WSL", waits until `tailscaled` and `sshd` are active, reports |
| `wsl-close` | Stop WSL cleanly | Stops the task, then `wsl.exe --terminate <Distro>`. **Never `wsl --shutdown`**: that stops every distro, including `docker-desktop` |

Typical session: [Day to day](#-day-to-day). Every command asks for a TOTP code, with no connection sharing on
purpose.

The laptop's `~/.ssh/config` gets its own key for the relay, the same way as dev-wsl:

```text
Host wol-relay
  HostName wol-relay
  User pc
  IdentityFile ~/.ssh/wol-relay
  IdentitiesOnly yes
  # the agent forgets the key after an hour
  AddKeysToAgent 1h
  ForwardAgent no
```

### The pieces

- **Is the relay up?** From the laptop: `tailscale ping wol-relay`, or `tailscale status`.
- **The relay:**
  - Raspberry Pi OS Lite 32-bit (ARMv6), on Wi-Fi. Tailscale tagged `tag:wol-relay`, joined by hand
    (`tailscale up`, then approve), the same way as WSL.
  - The same key + TOTP sshd as WSL, through a shared role extracted from `controller.yml`.
  - **Two users:**
    - **`pc`**, for the laptop: key + TOTP, and its `authorized_keys` entry is
      `restrict,command="/usr/local/bin/pc-dispatch" ssh-ed25519 …`. `pc-dispatch` reads `$SSH_ORIGINAL_COMMAND` and
      runs only the six commands; anything else is refused and logged. No shell, no sudo, no forwarding.
    - **An admin user**, for Ansible: key-only, accepted **only from the home LAN** (`AllowUsers pc
      <admin>@<home_lan_subnet>`). Raspberry Pi OS's passwordless-sudo file is removed, so sudo needs a password
      (`oob.yml -K`).
  - Its own `oob` inventory group, outside every Kubernetes group. It never joins the cluster.
  - The six commands in `/usr/local/bin`, sharing one helper: find the PC's IP by MAC (`arp-scan --localnet`), then
    call `pc-control` with the trigger key. `pc-start` reuses the Wake-on-LAN logic in `roles/wake_on_lan`.
  - **The trigger key** is generated on the Pi and never leaves it. Even if the Pi is compromised, Windows only lets
    that key run `pc-control.ps1`'s allow-list, and only from the home LAN.
- **Windows:** **built**: set up by `scripts/windows/Install-PcControl.ps1`, and used by the laptop on the home
  LAN ([🏠 From the home LAN](#-from-the-home-lan-until-the-relay) has the details). For the relay:
  - Re-run the installer with `-PublicKey "<the Pi's trigger key .pub>"`. That adds the key with the same
    `restrict,from="<home LAN CIDR>",command="…pc-control.ps1"` options. Then remove the laptop's `pc-lan` line.
  - `pc-control.ps1`'s allow-list (`status`, `wsl-open`, `wsl-close`, `sleep`, `restart`, `shutdown`) is what the
    Pi's commands call. Anything else is refused and logged to `C:\HomeLab\pc-control.log`.
  - Port 2222, not 22: WSL's localhost forwarding would clash with a Windows sshd on 22.

### Keeping the relay on

The Pi has no case and no power button: it runs whenever it has power, and boots by itself when power returns.

- **Power:** its own always-on USB supply. **Never a USB port on the PC**: it goes dead when the PC is off.
- **Hangs:** the hardware watchdog (`RuntimeWatchdogSec=15` in systemd) reboots a hung Pi.
- **Wi-Fi:** power-save off on `wlan0`, or a dozing Pi Zero W drops off the tailnet. Tailscale reconnects by itself
  after a reboot.
- **SD card:** journald capped, to limit wear and corruption from power cuts. Optional: raspi-config's read-only
  overlay for more protection, at the cost of harder updates.
- **Updates:** `unattended-upgrades` for security fixes, rebooting at 04:00 when needed. A reboot never wakes the PC.
- **Placement:** somewhere ventilated, off anything conductive. A case is cheap and recommended, but not required.

### PC prep for Wake-on-LAN

- **BIOS:** turn on Wake on LAN / "Power On by PCI-E", and turn ErP / deep sleep off.
- **NIC:** "Wake on Magic Packet" on, and allow it to wake the PC (Device Manager → the adapter → Power Management).
- **Windows:** Fast Startup and hibernation off (`powercfg /h off`, done by the installer), so `sleep` sleeps rather
  than hibernates.
- **Network:** wired Ethernet, **plugged in and connected**. Waking the PC from sleep or shutdown only works through
  the connected wired adapter; Wi-Fi isn't supported. Record the Ethernet adapter's MAC address (`getmac /v`): the
  relay finds and wakes the PC by it. Without a cable, see the Wi-Fi stopgap in
  [One-time setup](#-from-the-home-lan-until-the-relay).

### To build

Security items this doc relies on that aren't in the playbooks yet:

- [x] **dev-wsl sshd** (`controller.yml --tags dev_wsl`): `ClientAliveInterval 60`, `ClientAliveCountMax 3`,
  `AllowAgentForwarding no`, `PermitTunnel no`, `LoginGraceTime 30`. TCP forwarding stays on for dev port-forwards.
- [x] **Login alerts on dev-wsl**, reusing `roles/base_hardening`'s `on-ssh-success` watcher (Discord).
- [ ] **Relay:** the `pc` user with `pc-dispatch`, the LAN-only admin user, the same sshd extras and login alerts
  as dev-wsl, and removal of the passwordless-sudo file.
- [x] **Windows:** `pc-control.ps1`, sshd on 2222 and the tasks (`scripts/windows/Install-PcControl.ps1`).
