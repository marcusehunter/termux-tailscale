#!/data/data/com.termux/files/usr/bin/bash
# =============================================================================
#  Termux node setup: upgrade, sshd service, boot autostart, Tailscale
#  Native Termux only (no root, chroot or proot). apt-based Termux.
#
#  Run:  bash termux-setup.sh        (safe to run again if interrupted)
#
#  Before running: install the Termux:Boot app from the SAME source as Termux
#  (F-Droid or GitHub) and open it once.
# =============================================================================
set -Eeuo pipefail

# ----- settings --------------------------------------------------------------
RELAY_PORT=40000
# Tailscale comes from GitHub, not the apt repo, so "apt upgrade" never touches
# it. "yes" = the boot job also runs the project's own updater (tailscale-update).
UPDATE_TAILSCALE_ON_BOOT=yes
TS_INSTALLER_URL="https://raw.githubusercontent.com/bropines/tailscale-termux-cli/main/remote-install.sh"
# -----------------------------------------------------------------------------

export DEBIAN_FRONTEND=noninteractive
export APT_LISTCHANGES_FRONTEND=none

BOOT_SCRIPT="$HOME/.termux/boot/00-autostart"
WORKER="$HOME/.termux/autostart-worker.sh"
LOG_DIR="$HOME/autostart-logs"

# Never prompt; keep the existing config file when a package ships a new one.
APT_OPTS=(-y
    -o Dpkg::Options::=--force-confdef
    -o Dpkg::Options::=--force-confold
    -o DPkg::Lock::Timeout=300)

step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }

apt_do() { apt-get "${APT_OPTS[@]}" "$@" </dev/null; }

# Retry a command: retry <attempts> <delay-seconds> <command...>
retry() {
    local attempts=$1 delay=$2 i
    shift 2
    for ((i = 1; i <= attempts; i++)); do
        "$@" && return 0
        ((i < attempts)) || break
        warn "Attempt $i/$attempts failed; retrying in ${delay}s..."
        sleep "$delay"
    done
    return 1
}

# shellcheck disable=SC2329  # called through retry()
refresh_lists() {
    pkg update </dev/null || true          # lets pkg pick a working mirror
    apt-get update -o APT::Update::Error-Mode=any </dev/null
}

# Start the termux-services supervisor in THIS shell (no Termux restart needed).
start_service_daemon() {
    # shellcheck disable=SC1091
    . "$PREFIX/etc/profile.d/start-services.sh"
}

# runsvdir needs a few seconds to notice a newly installed service.
wait_for_service() {
    local i
    for ((i = 0; i < 30; i++)); do
        sv status "$1" >/dev/null 2>&1 && return 0
        sleep 1
    done
    return 1
}

ts() { tailscale-cli "$@"; }

ts_state() {
    { ts status --json 2>/dev/null || true; } |
        sed -n 's/.*"BackendState": *"\([^"]*\)".*/\1/p'
}

# ----- 0. sanity checks ------------------------------------------------------
preflight() {
    [[ "${PREFIX:-}" == /data/data/com.termux/* ]] || die "Run this inside native Termux."
    [[ "$(id -u)" != 0 ]] || die "Do not run this as root."
    command -v apt-get >/dev/null || die "This script supports apt-based Termux only."
    { : </dev/tty; } 2>/dev/null || die "Run from an interactive terminal (needed for the password)."
    # Keep Android from suspending Termux while you are off signing in.
    termux-wake-lock || warn "Could not acquire a wake lock."
}

# Creates ~/storage (links to Downloads, DCIM, etc.). Asked early so that the
# Android permission prompt appears while you are still watching.
setup_storage() {
    step "Setting up shared storage access"
    # If ~/storage exists, running it again would stop to ask about rebuilding it.
    if [[ -d "$HOME/storage" ]]; then
        info "$HOME/storage already exists, leaving it as it is."
        return
    fi
    info "Tap Allow on the Android prompt."
    termux-setup-storage </dev/null || warn "termux-setup-storage reported an error."
    local i
    for ((i = 0; i < 60; i++)); do
        if [[ -d "$HOME/storage/shared" ]]; then
            info "Storage is ready."
            return
        fi
        sleep 1
    done
    warn "Storage access not granted; continuing. Run termux-setup-storage later if needed."
}

# ----- 1. update and upgrade -------------------------------------------------
upgrade_all() {
    step "1/6  Updating and upgrading all packages"
    # Finish anything a previously interrupted run left half-configured.
    dpkg --force-confdef --force-confold --configure -a </dev/null || true
    retry 5 10 refresh_lists || die "Could not refresh package lists. Check the network or run termux-change-repo."
    apt_do full-upgrade
}

# ----- 2. services, SSH, tmux ------------------------------------------------
install_base() {
    step "2/6  Installing termux-services, OpenSSH and tmux"
    apt_do install termux-services openssh tmux

    start_service_daemon
    wait_for_service sshd || die "The service supervisor did not start. Close Termux completely, reopen it and rerun."

    # A manually started sshd would hold port 8022 and make the service crash-loop.
    if ! sv status sshd | grep -q '^run:'; then
        pkill -x sshd 2>/dev/null || true
    fi
    sv-enable sshd
    sleep 2
    sv status sshd | grep -q '^run:' || warn "sshd is not up yet; check: sv status sshd"
}

# ----- 3. boot autostart -----------------------------------------------------
write_boot_scripts() {
    step "3/6  Writing the Termux:Boot autostart script"
    mkdir -p "$HOME/.termux/boot" "$LOG_DIR"

    # The worker lives OUTSIDE boot/, because Termux:Boot runs every file there.
    {
        printf '#!%s/bin/bash\n' "$PREFIX"
        printf 'UPDATE_TAILSCALE=%q\n' "$UPDATE_TAILSCALE_ON_BOOT"
        cat <<'WORKER_EOF'
# Runs inside the tmux session "Autostart"; everything shown here is logged.
export DEBIAN_FRONTEND=noninteractive
export APT_LISTCHANGES_FRONTEND=none
opts=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold
      -o DPkg::Lock::Timeout=300)

say() { echo "[$(date '+%F %T')] $*"; }

say "Acquiring wake lock"
termux-wake-lock

say "Starting the service handler (sshd, tailscaled)"
. "$PREFIX/etc/profile.d/start-services.sh"

say "Waiting for the network and refreshing package lists"
online=no
for i in $(seq 1 60); do
    pkg update </dev/null
    if apt-get update -o APT::Update::Error-Mode=any </dev/null; then
        online=yes
        break
    fi
    say "Not reachable yet (attempt $i/60); retrying in 10s"
    sleep 10
done

if [ "$online" = yes ]; then
    say "Upgrading all packages"
    dpkg --force-confdef --force-confold --configure -a </dev/null
    if apt-get "${opts[@]}" full-upgrade </dev/null; then
        apt-get clean
        say "Upgrade finished"
    else
        say "ERROR: upgrade failed (see output above)"
    fi

    if [ "$UPDATE_TAILSCALE" = yes ] && command -v tailscale-update >/dev/null; then
        say "Checking for a Tailscale update"
        tailscale-update </dev/null || say "ERROR: Tailscale update failed"
    fi
else
    say "No network after 10 minutes; skipping the upgrade"
fi

say "Service status:"
sv status sshd tailscaled
say "Autostart complete"
WORKER_EOF
    } >"$WORKER"

    {
        printf '#!%s/bin/bash\n' "$PREFIX"
        # shellcheck disable=SC2016  # $PATH must stay literal in the generated file
        printf 'export PATH=%q:"$PATH"\n' "$PREFIX/bin"
        printf 'WORKER=%q\n' "$WORKER"
        printf 'LOG_DIR=%q\n' "$LOG_DIR"
        cat <<'BOOT_EOF'
termux-wake-lock

# Already running? Do not start a second copy.
tmux has-session -t '=Autostart' 2>/dev/null && exit 0

mkdir -p "$LOG_DIR"
# Keep only the 10 most recent logs (including the one about to be created).
ls -1t "$LOG_DIR"/autostart-*.log 2>/dev/null | tail -n +10 | xargs -r rm -f
LOG="$LOG_DIR/autostart-$(date +%Y%m%d-%H%M%S).log"

# new-session and pipe-pane go in ONE tmux call so no output is missed.
# sed strips colour codes and carriage returns from the file copy.
# The session stays open afterwards so you can attach and read it.
tmux new-session -d -s Autostart -x 200 -y 50 "bash '$WORKER'; exec bash -il" \; \
    pipe-pane -o -t Autostart: "sed -u -e 's/\x1b\[[0-9;?]*[a-zA-Z]//g' -e 's/\r//g' >> '$LOG'"
BOOT_EOF
    } >"$BOOT_SCRIPT"

    chmod 700 "$WORKER" "$BOOT_SCRIPT"
    info "Boot script : $BOOT_SCRIPT"
    info "Logs        : $LOG_DIR/"
}

# ----- 4. Tailscale ----------------------------------------------------------
install_tailscale() {
    step "4/6  Installing Tailscale (bropines/tailscale-termux-cli)"
    if command -v tailscale-cli >/dev/null; then
        info "Already installed, skipping the installer."
    else
        # Dependencies of the .deb, installed up front so it configures cleanly.
        apt_do install curl wget procps coreutils zstd resolv-conf
        local installer
        installer="$(mktemp "${TMPDIR:-$PREFIX/tmp}/ts-install.XXXXXX")"
        retry 3 15 curl -fsSL "$TS_INSTALLER_URL" -o "$installer" ||
            die "Could not download the Tailscale installer."
        retry 3 30 bash "$installer" </dev/null ||
            die "Tailscale installation failed (GitHub may be rate-limiting; try again later)."
        rm -f "$installer"
    fi

    wait_for_service tailscaled || die "tailscaled service not found."
    sv-enable tailscaled

    local i
    for ((i = 0; i < 30; i++)); do
        [[ -S "$HOME/.tailscale/tailscaled.sock" ]] && break
        sleep 1
    done
    [[ -S "$HOME/.tailscale/tailscaled.sock" ]] || die "tailscaled did not start. Check: tailscaled-log"
    sleep 2

    if [[ "$(ts_state)" == Running ]]; then
        info "Already signed in."
        return
    fi

    info "Open the link below and sign in. The script continues by itself."
    ts up 2>&1 | while IFS= read -r line; do
        printf '%s\n' "$line"
        if [[ "$line" =~ https://[^[:space:]]+ ]]; then
            termux-open-url "${BASH_REMATCH[0]}" </dev/null >/dev/null 2>&1 || true
        fi
    done || die "'tailscale up' failed. Run the script again."

    for ((i = 0; i < 60; i++)); do
        [[ "$(ts_state)" == Running ]] && return
        sleep 2
    done
    die "Tailscale is not connected (state: $(ts_state)). Finish signing in, then rerun."
}

# ----- 5. node settings ------------------------------------------------------
RELAY_OK=yes
configure_node() {
    step "5/6  Enabling exit node, accept-routes and peer relay"
    ts set --advertise-exit-node=true --accept-routes=true ||
        die "Could not set exit node / accept routes."
    if ! ts set --relay-server-port="$RELAY_PORT"; then
        RELAY_OK=no
        warn "The daemon refused the peer relay setting; continuing without it."
    fi
}

# ----- 6. cleanup and password -----------------------------------------------
cleanup_and_password() {
    step "6/6  Cleaning up"
    apt_do autoremove
    apt-get clean
    rm -rf "$HOME/.cache/tailscale-termux"
    rm -f "${TMPDIR:-$PREFIX/tmp}"/ts-install.*

    step "Set your SSH password"
    until passwd </dev/tty; do
        warn "Password was not set, try again (Ctrl+C to give up)."
    done
}

summary() {
    local ip
    ip="$(ts ip -4 2>/dev/null | head -n1 || true)"

    step "Done"
    info "SSH over Tailscale : ssh -p 8022 $(whoami)@${ip:-<tailscale-ip>}"
    info "Autostart log      : tmux attach -t Autostart   (detach: Ctrl+B, D)"
    info "Test autostart now : bash $BOOT_SCRIPT"
    echo
    info "Finish in the admin console (https://login.tailscale.com/admin):"
    info " a) Machines > this phone > Edit route settings > allow 'Use as exit node'"
    if [[ "$RELAY_OK" == yes ]]; then
        info " b) Access controls: grant peer relay use, for example:"
        info "      {\"src\": [\"autogroup:member\"], \"dst\": [\"${ip:-<tailscale-ip>}\"],"
        info "       \"app\": {\"tailscale.com/cap/relay\": []}}"
        warn "Tailscale does not officially support peer relays on Android. Verify it"
        warn "from another device with: tailscale status | grep peer-relay"
    fi
    echo
    info "In Android settings: set battery use to Unrestricted for Termux and Termux:Boot."
}

main() {
    trap 'warn "Stopped at line $LINENO. Fix the problem and run the script again."' ERR
    preflight
    setup_storage
    upgrade_all
    install_base
    write_boot_scripts
    install_tailscale
    configure_node
    cleanup_and_password
    summary
}

main "$@"
exit 0