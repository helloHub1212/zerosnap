#!/bin/sh
# ZeroSnap first-boot installer, stored on the FAT boot partition.
#
# The PC deployer (deploy.ps1 on Windows, deploy-fat.sh on Linux) copies the
# repository to /boot/firmware/zerosnap-deploy and appends systemd.run= to
# cmdline.txt.  On the next boot systemd runs this script as root, before the
# normal system comes up; it installs ZeroSnap, removes the hook and reboots.
#
# Nothing here needs network or a compiler: the ARMv6 binaries are shipped in
# deploy/prebuilt and installed with ZEROSNAP_PREBUILT=1.
set -u

SELF_DIR=$(cd "$(dirname "$0")" && pwd)
PAYLOAD=$(cd "$SELF_DIR/.." && pwd)
BOOT=$(cd "$PAYLOAD/.." && pwd)

LOG="$BOOT/zerosnap-firstboot.log"
STATUS="$BOOT/zerosnap-firstboot.status"
MARKER="$BOOT/zerosnap-firstboot.done"
CMDLINE="$BOOT/cmdline.txt"

log() { echo "[$(date '+%F %T')] $*"; }

# Remove the one-shot tokens so the next boot is a normal boot.  Write through
# the existing inode; cmdline.txt must remain a single line.
remove_hook() {
    [ -f "$CMDLINE" ] || return 0
    tmp="$CMDLINE.zerosnap-tmp"
    sed -E \
        -e 's/[[:space:]]*systemd\.run=[^[:space:]]+//g' \
        -e 's/[[:space:]]*systemd\.run_(success|failure)_action=[^[:space:]]+//g' \
        -e 's/[[:space:]]*systemd\.unit=kernel-command-line\.target//g' \
        -e 's/(^|[[:space:]])firstboot([[:space:]]|$)/\1 /g' \
        "$CMDLINE" \
        | tr -s ' ' | sed -E -e 's/^ //' -e 's/ $//' > "$tmp" || return 1
    awk 'NF { print; exit }' "$tmp" > "$tmp.one" || return 1
    cat "$tmp.one" > "$CMDLINE"
    rm -f "$tmp" "$tmp.one"
}

exec >>"$LOG" 2>&1
log "=== ZeroSnap first-boot installer ==="
log "payload: $PAYLOAD"
log "kernel: $(uname -a 2>/dev/null)"

if [ -f "$MARKER" ]; then
    log "already attempted; removing boot hook"
    remove_hook
    sync
    exit 0
fi
: > "$MARKER" 2>/dev/null || true

if [ ! -f "$PAYLOAD/install/install.sh" ]; then
    log "ERROR: $PAYLOAD/install/install.sh is missing"
    echo "failed: payload missing" > "$STATUS"
    remove_hook
    sync
    exit 1
fi

# A Windows git checkout (core.autocrlf) can turn every .sh/.service into
# CRLF, which dash/bash and systemd reject.  Normalise the payload before
# running it, whatever produced the copy.
CR=$(printf '\r')
find "$PAYLOAD/install" "$PAYLOAD/deploy" -type f \
    \( -name '*.sh' -o -name '*.service' -o -name '*.timer' \
       -o -name '*.target' -o -name '*.desktop' -o -name '*.conf' \) \
    2>/dev/null \
    | while IFS= read -r f; do
        if LC_ALL=C grep -q "$CR" "$f" 2>/dev/null; then
            tmp="$f.lf"
            if sed 's/\r$//' "$f" > "$tmp" 2>/dev/null && cat "$tmp" > "$f"; then
                log "normalised CRLF: $f"
            fi
            rm -f "$tmp"
        fi
    done

log "running install.sh with prebuilt ARM binaries"
env ZEROSNAP_PREBUILT=1 bash "$PAYLOAD/install/install.sh"
rc=$?
log "install.sh exited with $rc"

if [ "$rc" -eq 0 ]; then
    echo "ok" > "$STATUS"
    log "OK - ZeroSnap installed; rebooting"
else
    echo "failed: install.sh rc=$rc" > "$STATUS"
    log "FAILED - see $LOG on the boot partition"
fi

remove_hook
sync
exit "$rc"
