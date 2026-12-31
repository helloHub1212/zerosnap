#!/bin/bash
# ZeroSnap installer.
#
# On the Pi:
#     sudo bash install/install.sh
#
# From a PC with the SD card mounted (cross-compiles with clang, no emulation):
#     sudo bash install/install.sh --root /mnt/card --boot /mnt/cardboot
#
# The installer is additive and idempotent.  It does not touch your photos.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
NATIVE_DIR="$REPO_DIR/native"
APP_SRC="$REPO_DIR/app"

ROOT=""
BOOT=""
PREFIX=/opt/zerosnap
PHOTO_DEV=""

while [ $# -gt 0 ]; do
    case "$1" in
        --root) ROOT="${2:-}"; shift 2 ;;
        --boot) BOOT="${2:-}"; shift 2 ;;
        --prefix) PREFIX="${2:-}"; shift 2 ;;
        --photo-dev) PHOTO_DEV="${2:-}"; shift 2 ;;
        -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ -z "$ROOT" ]; then
    ROOT="/"
    BOOT="/boot/firmware"
elif [ -z "$BOOT" ]; then
    BOOT="$ROOT/boot/firmware"
fi

if [ "$ROOT" = "/" ]; then
    INSTALL_DIR="$PREFIX"
else
    INSTALL_DIR="$ROOT$PREFIX"
fi
APP_DIR="$INSTALL_DIR/app"
BIN_DIR="$INSTALL_DIR/bin"
LIB_DIR="$INSTALL_DIR/lib"
UNIT_DIR="$ROOT/etc/systemd/system"
CONFIG_TXT="$BOOT/config.txt"
MEDIA_DIR="$BOOT/Camera"
# Path as seen by the Pi at boot (fstab must never contain a PC mount path).
MEDIA_TARGET="/boot/firmware/Camera"
# ARMv6 binaries committed under deploy/prebuilt.  The FAT first-boot installer
# sets ZEROSNAP_PREBUILT=1 so the Pi never needs gcc/make.
PREBUILT_DIR="${ZEROSNAP_PREBUILT_DIR:-$REPO_DIR/deploy/prebuilt}"

log() { printf '[zerosnap] %s\n' "$*"; }
die() { printf '[zerosnap] error: %s\n' "$*" >&2; exit 1; }

# Set KEY=VALUE in a Raspberry Pi config file, replacing a commented or active
# assignment, or appending it when absent.
cfg_set() {
    local key="$1" value="$2" file="$3"
    if grep -qE "^[[:space:]]*#?[[:space:]]*${key}=" "$file"; then
        sed -i -E "s|^[[:space:]]*#?[[:space:]]*${key}=.*|${key}=${value}|" "$file"
    else
        printf '%s=%s\n' "$key" "$value" >> "$file"
    fi
}

[ "$(id -u)" -eq 0 ] || die "run as root (sudo bash $0)"

log "prefix: $PREFIX"

# ---------------------------------------------------------------------------
# 1. Binaries
# ---------------------------------------------------------------------------
if [ "$ROOT" = "/" ]; then
    if [ "${ZEROSNAP_PREBUILT:-0}" = "1" ] && [ -x "$PREBUILT_DIR/zerosnap-ui" ]; then
        log "using prebuilt ARM binaries from $PREBUILT_DIR"
        install -d -m 0755 "$BIN_DIR"
        install -m 0755 "$PREBUILT_DIR/zerosnap-ui" "$BIN_DIR/zerosnap-ui"
        if [ -x "$PREBUILT_DIR/zerosnap-bench" ]; then
            install -m 0755 "$PREBUILT_DIR/zerosnap-bench" "$BIN_DIR/zerosnap-bench"
        fi
    else
        log "building on the device"
        make -C "$NATIVE_DIR" -j"$(nproc 2>/dev/null || echo 2)"
        install -d -m 0755 "$BIN_DIR"
        install -m 0755 "$NATIVE_DIR/zerosnap-ui" "$BIN_DIR/zerosnap-ui"
        install -m 0755 "$NATIVE_DIR/zerosnap-bench" "$BIN_DIR/zerosnap-bench"
    fi
else
    bash "$NATIVE_DIR/build-arm.sh" --root "$ROOT"
fi
[ -x "$BIN_DIR/zerosnap-ui" ] || die "zerosnap-ui was not built"

# ---------------------------------------------------------------------------
# 2. Python daemon
# ---------------------------------------------------------------------------
install -d -m 0755 "$APP_DIR"
if command -v rsync >/dev/null 2>&1; then
    rsync -a --delete --exclude '*.pyc' --exclude '__pycache__/' "$APP_SRC/" "$APP_DIR/"
else
    find "$APP_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
    cp -a "$APP_SRC/." "$APP_DIR/"
fi
chown -R root:root "$APP_DIR"
# Drop host-version bytecode and precompile for the card's own Python.  The
# card is armhf/Python 3.11; compiling with the PC's Python 3.14 produces .pyc
# files the Pi ignores, so every module would be recompiled on first boot.
find "$APP_DIR" -type d -name __pycache__ -prune -exec rm -rf -- {} + 2>/dev/null || true
if [ "$ROOT" = "/" ]; then
    python3 -m compileall -q "$APP_DIR" 2>/dev/null || true
elif [ -x "$ROOT/usr/bin/python3" ] && command -v qemu-arm-static >/dev/null 2>&1; then
    qemu-arm-static -L "$ROOT" "$ROOT/usr/bin/python3" \
        -m compileall -q "$APP_DIR" 2>/dev/null || true
else
    log "warning: cannot precompile the daemon for the card's Python; first boot will be slower"
fi
log "daemon installed: $APP_DIR/daemon.py"

# ---------------------------------------------------------------------------
# 3. Launcher + systemd unit
# ---------------------------------------------------------------------------
install -m 0755 "$SCRIPT_DIR/start-camera.sh" "$INSTALL_DIR/start-camera.sh"
install -m 0755 "$SCRIPT_DIR/exit-to-desktop.sh" "$INSTALL_DIR/exit-to-desktop.sh"
install -m 0755 "$SCRIPT_DIR/return-to-camera.sh" "$INSTALL_DIR/return-to-camera.sh"
# The desktop session wrapper + crash reporter are installed next to
# exit-to-desktop.sh so its `--prepare` pass can copy them onto the card.
install -m 0755 "$SCRIPT_DIR/zerosnap-desktop-session.sh" \
        "$INSTALL_DIR/zerosnap-desktop-session.sh"
install -m 0755 "$SCRIPT_DIR/zerosnap-desktop-report.sh" \
        "$INSTALL_DIR/zerosnap-desktop-report.sh"
install -m 0644 "$SCRIPT_DIR/zerosnap-desktop.desktop" \
        "$INSTALL_DIR/zerosnap-desktop.desktop"
install -m 0644 "$SCRIPT_DIR/99-zerosnap-core.conf" \
        "$INSTALL_DIR/99-zerosnap-core.conf"
install -m 0644 "$SCRIPT_DIR/zerosnap-ui.service" "$UNIT_DIR/zerosnap-ui.service"
install -m 0644 "$SCRIPT_DIR/zerosnap-desktop.service" \
        "$UNIT_DIR/zerosnap-desktop.service"
install -m 0644 "$SCRIPT_DIR/zerosnap-photo-setup.service" \
        "$UNIT_DIR/zerosnap-photo-setup.service"
install -m 0755 "$SCRIPT_DIR/photo-setup.sh" "$INSTALL_DIR/photo-setup.sh"
install -m 0755 "$SCRIPT_DIR/photo-repartition.sh" "$INSTALL_DIR/photo-repartition.sh"
install -d -m 0755 "$UNIT_DIR/multi-user.target.wants"
ln -sfn /etc/systemd/system/zerosnap-ui.service \
        "$UNIT_DIR/multi-user.target.wants/zerosnap-ui.service"
ln -sfn /etc/systemd/system/zerosnap-photo-setup.service \
        "$UNIT_DIR/multi-user.target.wants/zerosnap-photo-setup.service"
log "enabled zerosnap-ui.service (desktop helper is installed but not enabled)"

# The one-shot offline repartition hook lives in the initramfs.  Install it
# now (it is inert unless the kernel command line carries zerosnap.photo=1);
# install.sh later builds the image and adds the token only when needed.
if [ -d "$ROOT/etc/initramfs-tools" ]; then
    install -d -m 0755 "$ROOT/etc/initramfs-tools/hooks" \
            "$ROOT/etc/initramfs-tools/scripts/local-premount"
    install -m 0755 "$SCRIPT_DIR/initramfs-hook.sh" \
            "$ROOT/etc/initramfs-tools/hooks/zerosnap-photo"
    install -m 0755 "$SCRIPT_DIR/photo-repartition.sh" \
            "$ROOT/etc/initramfs-tools/scripts/local-premount/zerosnap-photo"
    log "initramfs photo hook installed"
fi

mkdir -p "$ROOT/dev/shm"
chmod 1777 "$ROOT/dev/shm" 2>/dev/null || true

# The old prototype installed itself as camera-ui.service under /opt/camera.
# Leaving it enabled would make two UIs fight over /dev/fb1.
for stale in \
    "$UNIT_DIR/display-manager.service" \
    "$UNIT_DIR/multi-user.target.wants/lightdm.service" \
    "$UNIT_DIR/multi-user.target.wants/fbcp.service" \
    "$UNIT_DIR/multi-user.target.wants/getty@tty1.service" \
    "$UNIT_DIR/multi-user.target.wants/camera-ui.service" \
    "$UNIT_DIR/camera-ui.service" \
    "$UNIT_DIR/timers.target.wants/camera-display-guard.timer" \
    "$UNIT_DIR/camera-display-guard.timer" \
    "$UNIT_DIR/camera-display-guard.service"
do
    if [ -e "$stale" ] || [ -L "$stale" ]; then
        rm -f "$stale"
        log "disabled $(basename "$stale")"
    fi
done

# A freshly flashed image still runs the Raspberry Pi first-boot wizard on
# boot: userconfig.service switches to its VT and getty@tty1 autologins as
# rpi-first-boot-wizard.  With fbcon=map:1 both draw onto /dev/fb1, so the
# camera and the "Welcome to Raspberry Pi" screen flicker on top of each
# other.  ZeroSnap owns the panel; disable both.
rm -rf "$ROOT/etc/systemd/system/getty@tty1.service.d"
ln -sfn /dev/null "$ROOT/etc/systemd/system/getty@tty1.service"
ln -sfn /dev/null "$ROOT/etc/systemd/system/userconfig.service"
rm -f "$ROOT/etc/systemd/system/multi-user.target.wants/userconfig.service"
log "disabled the first-boot wizard and tty1 autologin"

# The desktop's XDG autostart would pop the "upgrade to labwc" prompt, the
# first-run wizard and the default-password warning over the tiny panel.
# exit-to-desktop.sh also writes per-user Hidden=true overrides (upgrade-safe);
# renaming the system copies covers lxsession builds that ignore them.
for name in labwc-prompt piwiz pprompt autotouch squeekboard xwayauth; do
    f="$ROOT/etc/xdg/autostart/$name.desktop"
    if [ -f "$f" ]; then
        mv "$f" "$f.zerosnap-disabled"
        log "disabled autostart: $name"
    fi
done

# ---------------------------------------------------------------------------
# 4. Panel overlay
# ---------------------------------------------------------------------------
if [ -f "$SCRIPT_DIR/overlays/tft9341.dtbo" ] && [ -d "$BOOT/overlays" ]; then
    install -m 0644 "$SCRIPT_DIR/overlays/tft9341.dtbo" "$BOOT/overlays/tft9341.dtbo"
    log "panel overlay installed: $BOOT/overlays/tft9341.dtbo"
else
    log "warning: panel overlay or $BOOT/overlays missing; the SPI display will not work"
fi

if [ -f "$CONFIG_TXT" ]; then
    cp -n "$CONFIG_TXT" "$CONFIG_TXT.zerosnap.bak" 2>/dev/null || true
    LINE='dtoverlay=tft9341:rotate=270,speed=32000000,fps=60,txbuflen=65536'
    if grep -q '^dtoverlay=tft9341' "$CONFIG_TXT"; then
        sed -i -E "s|^dtoverlay=tft9341(:.*)?$|$LINE|" "$CONFIG_TXT"
    else
        printf '%s\n' "$LINE" >> "$CONFIG_TXT"
    fi
    grep -q '^dtparam=spi=on' "$CONFIG_TXT" || printf 'dtparam=spi=on\n' >> "$CONFIG_TXT"
    # Fresh desktop images enable the VC4 KMS driver for HDMI.  The SPI panel
    # goes through fbtft/fbdev instead, and with KMS active /dev/dri/card0 is
    # created and the display stack may pick HDMI rather than /dev/fb1.  Turn
    # it off so a freshly flashed card behaves like the tested setup.
    if grep -qE '^[[:space:]]*dtoverlay=vc4-(kms|fkms)-v3d' "$CONFIG_TXT"; then
        sed -i -E 's~^([[:space:]]*)dtoverlay=vc4-(kms|fkms)-v3d~\1#dtoverlay=vc4-\2-v3d~' \
            "$CONFIG_TXT"
        log "disabled vc4-kms-v3d (the SPI panel uses the legacy fbdev path)"
    fi
    # ext4/mmc/SD are built into this kernel, so the 16 MB initramfs only adds
    # firmware read time on a slow card.  display_auto_detect probes for a DSI
    # panel that this product does not have.
    cfg_set auto_initramfs 0 "$CONFIG_TXT"
    cfg_set display_auto_detect 0 "$CONFIG_TXT"
    # The firmware waits one second by default before handing over to Linux.
    cfg_set boot_delay 0 "$CONFIG_TXT"
    log "panel overlay: $LINE"
else
    log "warning: $CONFIG_TXT not found"
fi

# Plymouth draws its splash on the same framebuffer while the camera UI is
# starting.  The camera is the boot screen, so turn the splash off.
CMDLINE_TXT="$BOOT/cmdline.txt"
if [ -f "$CMDLINE_TXT" ] && ! grep -q 'plymouth.enable=0' "$CMDLINE_TXT"; then
    tmp="$CMDLINE_TXT.zerosnap"
    { tr -d '\n' < "$CMDLINE_TXT"; printf ' plymouth.enable=0\n'; } > "$tmp"
    cat "$tmp" > "$CMDLINE_TXT"
    rm -f "$tmp"
    log "cmdline: plymouth.enable=0"
fi

# ---------------------------------------------------------------------------
# 5. Colour conversion helper (prebuilt: boot must not run gcc)
# ---------------------------------------------------------------------------
mkdir -p "$LIB_DIR"
YUV_SRC="$APP_DIR/backend/native/yuv420.c"
if [ -f "$YUV_SRC" ]; then
    if [ "${ZEROSNAP_PREBUILT:-0}" = "1" ] && [ -f "$PREBUILT_DIR/libyuv420.so" ]; then
        install -m 0755 "$PREBUILT_DIR/libyuv420.so" "$LIB_DIR/libyuv420.so"
        log "installed prebuilt libyuv420.so"
    elif [ "$ROOT" = "/" ]; then
        gcc -O3 -march=armv6 -mfpu=vfp -mfloat-abi=hard -shared -fPIC \
            -o "$LIB_DIR/libyuv420.so" "$YUV_SRC" && log "built libyuv420.so"
    elif command -v clang >/dev/null 2>&1 && command -v ld.lld >/dev/null 2>&1; then
        clang --target=arm-linux-gnueabihf --sysroot="$ROOT" \
              -mcpu=arm1176jzf-s -mfpu=vfp -mfloat-abi=hard \
              -O3 -shared -fPIC -fuse-ld=lld \
              -o "$LIB_DIR/libyuv420.so" "$YUV_SRC" && log "built libyuv420.so"
    fi
fi

# ---------------------------------------------------------------------------
# 6. Media + per-user cache
# ---------------------------------------------------------------------------
install -d -m 0775 "$MEDIA_DIR/.preview"
chown 1000:1000 "$MEDIA_DIR" 2>/dev/null || true

CAMERA_HOME=""
if [ -f "$ROOT/etc/passwd" ]; then
    CAMERA_HOME="$(awk -F: '$3 >= 1000 && $6 ~ /^\/home\// {print $6; exit}' "$ROOT/etc/passwd")"
fi
install -d -m 0755 "$ROOT/etc/default"
printf '# Written by the ZeroSnap installer\nCAMERA_HOME=%s\n' "$CAMERA_HOME" \
    > "$ROOT/etc/default/zerosnap"
chmod 0644 "$ROOT/etc/default/zerosnap"
install -d -m 0755 "$ROOT/var/log/zerosnap"
log "user home: ${CAMERA_HOME:-<not found>}; log: /var/log/zerosnap/app.log"

# ---------------------------------------------------------------------------
# 6b. Boot tuning
#
# The Pi Zero spends ~28 s in firmware and ~21 s in userspace.  These changes
# are all idempotent and reversible; they do not remove any user feature.
# ---------------------------------------------------------------------------

# The FAT media partition is written to constantly (photos, thumbnails).  A
# dirty FAT makes the *firmware* repair it at boot, which is what makes boot
# alternate between ~15 s and ~28 s.  `flush` pushes file data on close, and
# skipping the boot fsck removes ~2 s (ext4 handles its own journal).
FSTAB="$ROOT/etc/fstab"
if [ -f "$FSTAB" ]; then
    awk 'BEGIN { OFS = "\t" }
        $1 !~ /^#/ && $2 == "/boot/firmware" {
            opts = $4
            if (opts !~ /(^|,)flush(,|$)/) opts = opts ",flush"
            if (opts !~ /(^|,)noatime(,|$)/) opts = opts ",noatime"
            $4 = opts; $5 = "0"; $6 = "0"
        }
        { print }' "$FSTAB" > "$FSTAB.zerosnap" \
        && cat "$FSTAB.zerosnap" > "$FSTAB" && rm -f "$FSTAB.zerosnap"
    log "fstab: /boot/firmware -> no fsck, flush, noatime"
fi

# Load the SPI panel/touch drivers as soon as modules-load runs.  Left to udev
# they are loaded one device event at a time and /dev/fb1 only appears ~11 s
# later, which delays the first visible UI.
install -d -m 0755 "$ROOT/etc/modules-load.d"
cat > "$ROOT/etc/modules-load.d/zerosnap-panel.conf" <<'EOF'
# ZeroSnap: bring the SPI panel and touchscreen up before udev coldplug.
spi-bcm2835
fbtft
fb_ili9340
ads7846
EOF
log "modules-load: SPI panel/touch preloaded"

# The camera UI is a plain framebuffer app and starts long before any target,
# so graphical.target's extra services no longer compete with the camera
# import.  Keep it as the default because LXDE's pcmanfm/lxpanel need udisks2
# (graphical.target.wants) at session start: without it gvfs-udisks2-volume-
# monitor segfaults and the desktop comes up black with only a mouse cursor.
# LightDM itself is NOT enabled at boot (display-manager.service is removed
# below), so this does not bring back the old 90 s startup delay.
ln -sfn /lib/systemd/system/graphical.target "$ROOT/etc/systemd/system/default.target"
log "default target: graphical.target (LightDM stays off at boot)"

# timesyncd was enabled from sysinit.target, so sysinit waited ~2 s for it even
# though no network is up that early.  Start it with multi-user instead.
SYNC_UNIT=systemd-timesyncd.service
rm -f "$ROOT/etc/systemd/system/sysinit.target.wants/$SYNC_UNIT"
install -d -m 0755 "$ROOT/etc/systemd/system/multi-user.target.wants"
ln -sfn "/lib/systemd/system/$SYNC_UNIT" \
    "$ROOT/etc/systemd/system/multi-user.target.wants/$SYNC_UNIT"
log "timesyncd: started with multi-user.target"

# Mask work that only costs boot time.  Masking (a /dev/null symlink) is the
# only reliable way to disable a unit on a card that is not running.
mask_unit() {
    local unit="$1"
    if [ -e "$ROOT/lib/systemd/system/$unit" ] || [ -e "$ROOT/usr/lib/systemd/system/$unit" ]; then
        ln -sfn /dev/null "$ROOT/etc/systemd/system/$unit"
        log "masked $unit"
    fi
}
mask_unit glamor-test.service   # 20-noglamor.conf is already installed
mask_unit sshswitch.service     # ssh is enabled; no /boot/ssh dance needed
mask_unit e2scrub_all.timer     # LVM-only, and Persistent=true runs it at boot
mask_unit fstrim.timer          # weekly Persistent timer fires at boot
mask_unit dpkg-db-backup.timer  # irrelevant on an appliance

# logrotate's stock timer is Persistent=true, so a missed run is caught up at
# boot.  Clearing that keeps the first boot of the day free of log work.
install -d -m 0755 "$ROOT/etc/systemd/system/logrotate.timer.d"
cat > "$ROOT/etc/systemd/system/logrotate.timer.d/zerosnap-no-catchup.conf" <<'EOF'
# ZeroSnap: do not run a missed rotation at boot.
[Timer]
Persistent=false
EOF

# Swapping in a 512 MB file on a single-core Pi Zero competes with the camera
# import for the SD card.  It is only needed under memory pressure, so let it
# run at idle priority instead of disabling it.
install -d -m 0755 "$ROOT/etc/systemd/system/dphys-swapfile.service.d"
cat > "$ROOT/etc/systemd/system/dphys-swapfile.service.d/zerosnap-idle.conf" <<'EOF'
# ZeroSnap: never compete with the camera start-up.
[Service]
Nice=19
IOSchedulingClass=idle
EOF
log "timers: no boot catch-up; swap at idle priority"

# `import picamera2` loads PyAV (and the libav libraries) even though only the
# video encoder uses it.  Defer that import to the first actual video use.
if command -v python3 >/dev/null 2>&1; then
    python3 "$SCRIPT_DIR/patch-picamera2.py" "$ROOT" \
        || log "warning: could not patch picamera2; camera start-up stays slower"
fi
# Precompile the patched modules with the card's own Python so the first boot
# does not spend time compiling them (the patch script drops stale bytecode).
if [ "$ROOT" != "/" ] && [ -x "$ROOT/usr/bin/python3" ] \
    && command -v qemu-arm-static >/dev/null 2>&1; then
    PYC_PKGS="$ROOT/usr/lib/python3/dist-packages/picamera2"
    if [ -d "$PYC_PKGS" ]; then
        qemu-arm-static -L "$ROOT" "$ROOT/usr/bin/python3" - "$PYC_PKGS" <<'PY' 2>/dev/null || true
import py_compile, sys
base = sys.argv[1]
for rel in ("encoders/encoder.py", "encoders/libav_h264_encoder.py",
            "encoders/libav_mjpeg_encoder.py", "outputs/pyavoutput.py"):
    try:
        py_compile.compile(base + "/" + rel, doraise=True)
    except Exception:
        pass
PY
    fi
fi

# FSCK*.REC files are left behind by the firmware's FAT repair.  Nothing uses
# them.  The unused initramfs images for other board revisions go too.
rm -f "$BOOT"/FSCK*.REC 2>/dev/null || true
rm -f "$BOOT/initramfs7" "$BOOT/initramfs7l" "$BOOT/initramfs8" 2>/dev/null || true
log "boot partition cleaned"

# ---------------------------------------------------------------------------
# 6c. Dedicated photo partition (p3, FAT32, mounted at $MEDIA_DIR)
#
# Fresh cards keep p1 bootfs (512 MB) untouched and split the rest of the card
# ~50/50 between rootfs (p2, ext4) and photos (p3, FAT32, label zerosnap).
# Photos then live on a filesystem Windows/macOS/Linux can all read, and can
# never fill the tiny bootfs.
#
#   * PC-side deploy (deploy.sh): p3 is already created before mounting; with
#     mkfs.fat on the PC we migrate/mount it here, without it the Pi formats
#     and migrates on first boot (stage 2 service + cmdline token).
#   * Live Pi (fresh image): install the one-shot initramfs hook, rebuild the
#     initramfs, add zerosnap.photo=1 and auto_initramfs=1, and reboot.  The
#     pre-mount hook shrinks/grows rootfs offline and creates p3 before root
#     is mounted; zerosnap-photo-setup.service then formats/migrates on boot.
#   * Reinstall / upgrade: an existing p3 or fstab entry is never repartitioned
#     and existing photos are kept.  A pending p3 is finished via stage 2.
#
# The bootfs-only layout remains the fallback if the card is too small or the
# initramfs cannot be built/verified.
# ---------------------------------------------------------------------------
cmdline_has_token() {
    [ -f "$CMDLINE_TXT" ] || return 1
    awk -v t="$1" '{ for (i = 1; i <= NF; i++) if ($i == t) f = 1 } END { exit !f }' \
        "$CMDLINE_TXT"
}

# Drop the exact tokens listed as arguments; keep everything else on one line.
cmdline_rewrite_tokens() {
    [ -f "$CMDLINE_TXT" ] || return 0
    local tmp="$CMDLINE_TXT.zstmp" drop="$*"
    awk -v drop="$drop" '
        BEGIN {
            n = split(drop, a, " ")
            for (i = 1; i <= n; i++) d[a[i]] = 1
            ORS = ""
        }
        {
            for (i = 1; i <= NF; i++) {
                if ($i in d) continue
                if (c++) printf " "
                printf "%s", $i
            }
        }
        END { printf "\n" }
    ' "$CMDLINE_TXT" > "$tmp" || { rm -f "$tmp"; return 1; }
    cat "$tmp" > "$CMDLINE_TXT" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
}

cmdline_add_token() {
    [ -f "$CMDLINE_TXT" ] || return 1
    if cmdline_has_token "$1"; then
        return 0
    fi
    local tmp="$CMDLINE_TXT.zstmp"
    { tr -d '\n' < "$CMDLINE_TXT"; printf ' %s\n' "$1"; } > "$tmp" || {
        rm -f "$tmp"; return 1;
    }
    cat "$tmp" > "$CMDLINE_TXT" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
}

fstab_has_media_entry() {
    [ -f "$FSTAB" ] || return 1
    awk -v m="$MEDIA_TARGET" '$1 !~ /^#/ && $2 == m { f = 1 } END { exit !f }' "$FSTAB"
}

fstab_set_photo_entry() {
    local partuuid="$1" tmp="$FSTAB.zstmp"
    if [ -f "$FSTAB" ]; then
        awk -v m="$MEDIA_TARGET" -v d="$MEDIA_DIR" \
            '$1 !~ /^#/ && ($2 == m || $2 == d) { next } { print }' \
            "$FSTAB" > "$tmp" || { rm -f "$tmp"; return 1; }
    else
        : > "$tmp" || return 1
    fi
    printf 'PARTUUID=%s\t%s\tvfat\tdefaults,flush,noatime,nofail\t0\t0\n' \
        "$partuuid" "$MEDIA_TARGET" >> "$tmp"
    if [ -f "$FSTAB" ]; then
        cat "$tmp" > "$FSTAB" || { rm -f "$tmp"; return 1; }
        rm -f "$tmp"
    else
        mv "$tmp" "$FSTAB"
    fi
    log "fstab: $MEDIA_TARGET -> PARTUUID=$partuuid"
}

# Check that /boot/firmware/initramfs was really rebuilt with our hook and the
# tools it needs; update-initramfs exiting 0 is not enough if the raspi-firmware
# post-update hook did not copy the image.
verify_photo_initramfs() {
    local initrd="$1" listing=""
    [ -f "$initrd" ] || return 1
    if command -v zstd >/dev/null 2>&1; then
        listing=$(zstd -dc "$initrd" 2>/dev/null | cpio -t 2>/dev/null || true)
    fi
    if [ -z "$listing" ] && command -v gzip >/dev/null 2>&1; then
        listing=$(gzip -dc "$initrd" 2>/dev/null | cpio -t 2>/dev/null || true)
    fi
    [ -n "$listing" ] || return 1
    printf '%s\n' "$listing" | grep -qx 'scripts/local-premount/zerosnap-photo' || return 1
    printf '%s\n' "$listing" | grep -qx 'usr/sbin/mkfs.fat' || return 1
    printf '%s\n' "$listing" | grep -qx 'usr/sbin/dumpe2fs' || return 1
    return 0
}

PHOTO_HOST_MOUNTED=0
PHOTO_TMP_MNT=""
photo_mount_cleanup() {
    if [ -n "$PHOTO_TMP_MNT" ]; then
        if mountpoint -q "$PHOTO_TMP_MNT" 2>/dev/null; then
            sync
            umount "$PHOTO_TMP_MNT" 2>/dev/null || true
        fi
        rmdir "$PHOTO_TMP_MNT" 2>/dev/null || true
        PHOTO_TMP_MNT=""
    fi
    if [ "$PHOTO_HOST_MOUNTED" = "1" ] && mountpoint -q "$MEDIA_DIR" 2>/dev/null; then
        sync
        umount "$MEDIA_DIR" 2>/dev/null || true
    fi
    PHOTO_HOST_MOUNTED=0
}
trap photo_mount_cleanup EXIT

if [ "$ROOT" != "/" ]; then
    # ---------------------------------------------------------------
    # PC-side install against a mounted card.
    # ---------------------------------------------------------------
    if [ -n "$PHOTO_DEV" ]; then
        [ -b "$PHOTO_DEV" ] || die "--photo-dev $PHOTO_DEV is not a block device"
        PHOTO_PARTUUID=$(blkid -p -s PARTUUID -o value "$PHOTO_DEV" 2>/dev/null || true)
        if [ -z "$PHOTO_PARTUUID" ]; then
            PHOTO_PARTUUID=$(lsblk -no PARTUUID "$PHOTO_DEV" 2>/dev/null | head -n1 || true)
        fi
        [ -n "$PHOTO_PARTUUID" ] || die "cannot determine PARTUUID of $PHOTO_DEV"
        PHOTO_FSTYPE=$(blkid -p -s TYPE -o value "$PHOTO_DEV" 2>/dev/null || true)

        if [ "$PHOTO_FSTYPE" = "vfat" ]; then
            if mountpoint -q "$MEDIA_DIR" 2>/dev/null; then
                log "photo partition $PHOTO_DEV already mounted at $MEDIA_DIR"
            else
                PHOTO_TMP_MNT=$(mktemp -d "${TMPDIR:-/tmp}/zerosnap-photo.XXXXXX")
                if ! mount -t vfat -o flush,noatime "$PHOTO_DEV" "$PHOTO_TMP_MNT"; then
                    rmdir "$PHOTO_TMP_MNT" 2>/dev/null || true
                    die "cannot mount photo partition $PHOTO_DEV"
                fi
                install -d -m 0775 "$MEDIA_DIR"
                BOOT_FILES=$(find "$MEDIA_DIR" -type f 2>/dev/null | wc -l | tr -d ' ')
                if [ "${BOOT_FILES:-0}" -gt 0 ]; then
                    log "migrating ${BOOT_FILES} file(s) from bootfs $MEDIA_DIR to $PHOTO_DEV"
                    if ! cp -r "$MEDIA_DIR/." "$PHOTO_TMP_MNT/"; then
                        umount "$PHOTO_TMP_MNT" 2>/dev/null || true
                        rmdir "$PHOTO_TMP_MNT" 2>/dev/null || true
                        die "copying photos to $PHOTO_DEV failed; originals kept on bootfs"
                    fi
                    sync
                    PHOTO_VERIFY_OK=1
                    while IFS= read -r -d '' PHOTO_REL; do
                        PHOTO_REL="${PHOTO_REL#./}"
                        if [ ! -f "$PHOTO_TMP_MNT/$PHOTO_REL" ] \
                                || ! cmp -s "$MEDIA_DIR/$PHOTO_REL" "$PHOTO_TMP_MNT/$PHOTO_REL"; then
                            log "warning: verification failed for $PHOTO_REL"
                            PHOTO_VERIFY_OK=0
                            break
                        fi
                    done < <(cd "$MEDIA_DIR" && find . -type f -print0)
                    if [ "$PHOTO_VERIFY_OK" != "1" ]; then
                        umount "$PHOTO_TMP_MNT" 2>/dev/null || true
                        rmdir "$PHOTO_TMP_MNT" 2>/dev/null || true
                        die "verification of copied photos failed; originals kept on bootfs"
                    fi
                    find "$MEDIA_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
                    sync
                    log "migrated photos from bootfs to $PHOTO_DEV"
                else
                    # Remove stale empty directories (e.g. .preview created by
                    # step 6 on an earlier install) from bootfs; they are
                    # hidden under the p3 mount and would just be clutter.
                    find "$MEDIA_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + \
                        2>/dev/null || true
                    sync
                fi
                if ! umount "$PHOTO_TMP_MNT"; then
                    die "cannot unmount temporary photo mount $PHOTO_TMP_MNT"
                fi
                rmdir "$PHOTO_TMP_MNT" 2>/dev/null || true
                PHOTO_TMP_MNT=""
                if ! mount -t vfat -o flush,noatime "$PHOTO_DEV" "$MEDIA_DIR"; then
                    die "cannot mount photo partition $PHOTO_DEV at $MEDIA_DIR"
                fi
                PHOTO_HOST_MOUNTED=1
            fi
            install -d -m 0775 "$MEDIA_DIR/.preview"
            chown 1000:1000 "$MEDIA_DIR/.preview" 2>/dev/null || true
            fstab_set_photo_entry "$PHOTO_PARTUUID" \
                || die "cannot add the photo partition to $FSTAB"
            cmdline_rewrite_tokens zerosnap.photo=1 firstboot || true
            if [ -f "$CONFIG_TXT" ]; then
                cfg_set auto_initramfs 0 "$CONFIG_TXT"
            fi
            log "photo partition ready: $PHOTO_DEV -> $MEDIA_DIR (unmounted before eject)"
        else
            if [ -n "$PHOTO_FSTYPE" ]; then
                die "unexpected filesystem '$PHOTO_FSTYPE' on $PHOTO_DEV"
            fi
            # No mkfs.fat on the PC: p3 was created empty, so let the Pi format
            # and migrate it on first boot (one-shot service, no initramfs).
            cmdline_rewrite_tokens firstboot || true
            cmdline_add_token zerosnap.photo=1 \
                || die "cannot update $CMDLINE_TXT"
            if [ -f "$CONFIG_TXT" ]; then
                cfg_set auto_initramfs 0 "$CONFIG_TXT"
            fi
            log "photo partition $PHOTO_DEV will be formatted and photos migrated on first boot"
        fi
    else
        log "photo layout: no --photo-dev; keeping photos on bootfs $MEDIA_DIR"
    fi
else
    # ---------------------------------------------------------------
    # Live Pi install.
    # ---------------------------------------------------------------
    LIVE_ROOT_DEV=$(findmnt -no SOURCE / 2>/dev/null | sed 's/\[.*\]//' | head -n1 || true)
    if [ -n "$LIVE_ROOT_DEV" ] && [ -L "$LIVE_ROOT_DEV" ]; then
        LIVE_ROOT_DEV=$(readlink -f "$LIVE_ROOT_DEV" 2>/dev/null || printf '%s' "$LIVE_ROOT_DEV")
    fi
    LIVE_ROOT_NAME=""
    LIVE_PART_NUM=""
    LIVE_DISK_NAME=""
    LIVE_DISK=""
    LIVE_P3=""
    if [ -n "$LIVE_ROOT_DEV" ] && [ -b "$LIVE_ROOT_DEV" ]; then
        LIVE_ROOT_NAME="${LIVE_ROOT_DEV##*/}"
        LIVE_PART_NUM=$(cat "/sys/class/block/$LIVE_ROOT_NAME/partition" 2>/dev/null || true)
        LIVE_DISK_NAME=$(lsblk -no PKNAME "$LIVE_ROOT_DEV" 2>/dev/null | head -n1 || true)
        if [ -n "$LIVE_DISK_NAME" ]; then
            LIVE_DISK="/dev/$LIVE_DISK_NAME"
            case "$LIVE_DISK_NAME" in
                *[0-9]) LIVE_SEP=p ;;
                *)      LIVE_SEP="" ;;
            esac
            LIVE_P3="/dev/${LIVE_DISK_NAME}${LIVE_SEP}3"
        fi
    fi

    if fstab_has_media_entry; then
        log "photo partition already configured in fstab; keeping existing photos"
        cmdline_rewrite_tokens zerosnap.photo=1 firstboot || true
        if [ -f "$CONFIG_TXT" ]; then cfg_set auto_initramfs 0 "$CONFIG_TXT"; fi
    elif [ -n "$LIVE_P3" ] && { [ -b "$LIVE_P3" ] || [ -e "/sys/class/block/${LIVE_P3##*/}" ]; }; then
        log "photo partition $LIVE_P3 exists; finishing setup on next boot without repartitioning"
        cmdline_rewrite_tokens firstboot || true
        cmdline_add_token zerosnap.photo=1 || log "warning: cannot update $CMDLINE_TXT"
        if [ -f "$CONFIG_TXT" ]; then cfg_set auto_initramfs 0 "$CONFIG_TXT"; fi
    elif [ "$LIVE_PART_NUM" = "2" ] && [ -n "$LIVE_DISK" ] \
            && [ -f "$INSTALL_DIR/photo-repartition.sh" ]; then
        if sh "$INSTALL_DIR/photo-repartition.sh" --plan \
                "$LIVE_ROOT_DEV" "$LIVE_DISK" "$LIVE_PART_NUM"; then
            PHOTO_INITRAMFS_OK=0
            if command -v update-initramfs >/dev/null 2>&1 \
                    && [ -f "$ROOT/etc/initramfs-tools/hooks/zerosnap-photo" ] \
                    && [ -f "$ROOT/etc/initramfs-tools/scripts/local-premount/zerosnap-photo" ]; then
                log "building initramfs with the one-shot photo hook"
                if update-initramfs -u -k "$(uname -r)"; then
                    if verify_photo_initramfs "$BOOT/initramfs"; then
                        PHOTO_INITRAMFS_OK=1
                    else
                        log "warning: $BOOT/initramfs does not contain the photo hook/tools"
                    fi
                else
                    log "warning: update-initramfs failed"
                fi
            else
                log "warning: update-initramfs or the initramfs hook is missing"
            fi

            if [ "$PHOTO_INITRAMFS_OK" = "1" ]; then
                cmdline_rewrite_tokens firstboot || true
                cmdline_add_token zerosnap.photo=1 \
                    || log "warning: cannot update $CMDLINE_TXT"
                if [ -f "$CONFIG_TXT" ]; then cfg_set auto_initramfs 1 "$CONFIG_TXT"; fi
                log "one-shot photo repartition scheduled: reboot now to resize rootfs and create p3"
            else
                log "warning: keeping photos on bootfs; initramfs could not be prepared (re-run installer after fixing it)"
                cmdline_rewrite_tokens zerosnap.photo=1 firstboot || true
                if [ -f "$CONFIG_TXT" ]; then cfg_set auto_initramfs 0 "$CONFIG_TXT"; fi
            fi
        else
            log "warning: card cannot be split for a photo partition; keeping photos on bootfs $MEDIA_DIR"
            cmdline_rewrite_tokens zerosnap.photo=1 firstboot || true
            if [ -f "$CONFIG_TXT" ]; then cfg_set auto_initramfs 0 "$CONFIG_TXT"; fi
        fi
    else
        log "warning: cannot determine the SD card layout; keeping photos on bootfs $MEDIA_DIR"
        cmdline_rewrite_tokens zerosnap.photo=1 firstboot || true
        if [ -f "$CONFIG_TXT" ]; then cfg_set auto_initramfs 0 "$CONFIG_TXT"; fi
    fi
fi

# ---------------------------------------------------------------------------
# 7. Desktop return configuration
#
# The settings page's "退出到桌面" row starts zerosnap-desktop.service, which
# calls exit-to-desktop.sh.  Prepare the card now (Xorg on fb1, LightDM
# autologin session = LXDE) so the first tap works without a reboot.
# ---------------------------------------------------------------------------
bash "$INSTALL_DIR/exit-to-desktop.sh" --root "$ROOT" --prepare \
    || log "warning: could not prepare the desktop session"

install -d -m 0755 "$ROOT/usr/share/applications"
install -m 0644 "$SCRIPT_DIR/zerosnap-camera.desktop" \
        "$ROOT/usr/share/applications/zerosnap-camera.desktop"

if [ -n "$CAMERA_HOME" ] && [ -d "$ROOT$CAMERA_HOME" ]; then
    install -d -m 0755 "$ROOT$CAMERA_HOME/Desktop"
    install -m 0755 "$SCRIPT_DIR/zerosnap-camera.desktop" \
            "$ROOT$CAMERA_HOME/Desktop/zerosnap-camera.desktop"
    chown 1000:1000 "$ROOT$CAMERA_HOME/Desktop/zerosnap-camera.desktop" \
        2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# 8. Report
# ---------------------------------------------------------------------------
log "=== done ==="
log "ui:      $BIN_DIR/zerosnap-ui"
log "daemon:  python3 -m app.daemon (from $INSTALL_DIR)"
log "service: zerosnap-ui.service"
log "media:   $MEDIA_DIR"
log "reboot to start"
log "desktop: 设置 -> 退出到桌面 (or: sudo systemctl start zerosnap-desktop)"
