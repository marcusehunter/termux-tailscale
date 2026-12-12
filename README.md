# Termux Tailscale node setup

`termux-setup.sh` turns an Android phone into an SSH-accessible Tailscale node using native Termux. No root, chroot or proot.

> **Status:** checked with ShellCheck and dry runs against stand-in Termux commands. It has not yet been run on a real phone.

## What it does

1. Asks for storage access (`termux-setup-storage`), if `~/storage` does not exist
2. Updates and upgrades all packages without prompting, keeping your existing config files
3. Installs `termux-services`, OpenSSH and tmux, and enables `sshd` as a service
4. Writes a Termux:Boot autostart script
5. Installs Tailscale from [bropines/tailscale-termux-cli](https://github.com/bropines/tailscale-termux-cli) and asks you to sign in
6. Enables exit node advertising, accept-routes and a peer relay on port 40000
7. Cleans up and asks you to set the SSH password

## Requirements

- Termux (the default apt-based build) and Termux:Boot, **both from the same source**: F-Droid or GitHub
- Android 11 or newer (what the Tailscale package targets)
- A Tailscale account
- An internet connection

## Install

1. Install Termux and Termux:Boot.
2. Open Termux:Boot once, so Android lets it run at boot.
3. In Android settings, set battery use to **Unrestricted** for both apps.
4. Put `install.sh` in your Downloads folder, then run in Termux:

   ```bash
   termux-setup-storage
   bash ~/storage/downloads/termux-setup.sh
   ```

5. Sign in to Tailscale when the link opens.
6. Set your SSH password when asked.

If the script stops partway, fix the problem and run it again.

## After setup

### Approve in the Tailscale admin console

In the [admin console](https://login.tailscale.com/admin):

- **Exit node:** Machines → your phone → Edit route settings → allow **Use as exit node**.
- **Peer relay:** add this under `grants` in Access controls, using your phone's Tailscale IP:

  ```json
  {
    "src": ["autogroup:member"],
    "dst": ["100.x.y.z"],
    "app": { "tailscale.com/cap/relay": [] }
  }
  ```

### Connect over SSH

SSH listens on port **8022**, not 22. Run `whoami` in Termux to get the username.

```bash
ssh -p 8022 <user>@<phone-tailscale-ip>
```

`sshd` also listens on your local network, so use a strong password or switch to SSH keys.

## Autostart

At each boot, Termux:Boot:

1. Takes a wake lock
2. Opens a tmux session called `Autostart`
3. Starts the service handler (`sshd`, `tailscaled`)
4. Waits for the network (up to 60 attempts, 10 seconds apart)
5. Upgrades all packages
6. Checks for a Tailscale update

| Task | Command |
|---|---|
| Watch or read the session | `tmux attach -t Autostart` (detach: Ctrl+B, then D) |
| List saved logs | `ls ~/autostart-logs/` |
| Run autostart again without rebooting | `tmux kill-session -t Autostart; bash ~/.termux/boot/00-autostart` |

The 10 most recent logs are kept.

## Settings

Edit these at the top of `termux-setup.sh`:

| Setting | Default | Meaning |
|---|---|---|
| `RELAY_PORT` | `40000` | UDP port for the peer relay |
| `UPDATE_TAILSCALE_ON_BOOT` | `yes` | Run `tailscale-update` at every boot |
| `TS_INSTALLER_URL` | the project's `remote-install.sh` | Where the Tailscale installer comes from |

To apply a change after setup, run the script again. It rewrites the boot files, so any manual edits to them are lost. It also asks for the SSH password again.

**Security note:** Tailscale is not in the Termux repository, so `pkg upgrade` does not update it. With `UPDATE_TAILSCALE_ON_BOOT=yes`, each boot can download and run new code from GitHub unattended. Set it to `no` to update by hand with `tailscale-update`.

## Files created

| Path | Purpose |
|---|---|
| `~/.termux/boot/00-autostart` | Run by Termux:Boot |
| `~/.termux/autostart-worker.sh` | What runs inside the tmux session |
| `~/autostart-logs/` | Autostart logs |
| `~/.tailscale/` | Tailscale state and SOCKS5 credentials (keep private) |

## Limitations

- **Peer relay may not work.** Tailscale [does not support Android as a relay](https://tailscale.com/docs/features/peer-relay). Other devices must also be able to reach the UDP port, which is unlikely on mobile data. From another device, check with `tailscale status | grep peer-relay`; a relayed connection only appears while there is traffic that needs it.
- **No system network interface.** Without root, apps on the phone reach your tailnet and accepted routes only through the SOCKS5 proxy. Run `tailscale-socks5` for the address and password.
- **SSH from Termux to other devices** can go through Tailscale like this:

  ```bash
  ssh -o ProxyCommand='tailscale-cli nc %h %p' user@other-device
  ```

- **Android may kill background processes.** On Android 12 and newer, "signal 9" errors come from the system's process limit.
- **The Tailscale project is winding down.** Official Tailscale 1.104.0 and newer runs on Termux; this package mainly adds better network interface detection and service integration.

## Troubleshooting

| Problem | What to try |
|---|---|
| Services not running | `sv status sshd tailscaled`, then `sv up sshd` or `sv up tailscaled` |
| Tailscale not connecting | `tailscale-test`, then `tailscaled-log` |
| Package lists fail to refresh | `termux-change-repo` and pick another mirror |
| Nothing happens at boot | Open Termux:Boot once, check battery settings and any "autostart" permission your phone has, and confirm both apps came from the same source |

## Uninstall

```bash
rm ~/.termux/boot/00-autostart ~/.termux/autostart-worker.sh
tmux kill-session -t Autostart
tailscale-cli logout
sv-disable tailscaled
sv-disable sshd
apt remove tailscale-termux
termux-wake-unlock
```

This keeps your logs and `~/.tailscale/`. Delete them by hand if you no longer want them.