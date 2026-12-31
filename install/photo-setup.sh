#!/bin/sh
# ZeroSnap stage 2: finish the dedicated photo partition on first boot.
#
# Stage 1 (install.sh + the one-shot initramfs hook) has already created
# /dev/<disk>3.  This script runs as root from zerosnap-photo-setup.service
# before zerosnap-ui.service, but only when the kernel command line still has
# the one-shot token "zerosnap.photo=1":
#
#   1. make sure p3 is a valid FAT32 filesystem (format it only if empty),
#   2. move everything from bootfs /boot/firmware/Camera (including .preview)
#      onto p3, verify the copies, then clear bootfs,
#   3. mount p3 at /boot/firmware/Camera and add the PARTUUID entry to fstab,
#   4. remove the one-shot cmdline token and restore auto_initramfs=0.
#
# It is also the deferred-format path for the Linux host deployer when PC-side
# mkfs.fat is unavailable: the host only creates p3, and this script formats
# and migrates on the Pi.
#
# If anything fails the original photos stay on bootfs, the cmdline token is
# removed, auto_initramfs is restored to 0 and the system keeps booting with
# the old bootfs-only layout.  The result is written to
# /boot/firmware/zerosnap-photo.status and zerosnap-photo-setup.log.
#
# Idempotent: an existing FAT32 p3 is never reformatted, so photos already on
# p3 survive a reinstall or a retry after a partial failure.
set -u
LC_ALL=C
export LC_ALL

BOOT="${ZEROSNAP_PHOTO_BOOT_DIR:-/boot/firmware}"
MEDIA="$BOOT/Camera"
CMDLINE="$BOOT/cmdline.txt"
CONFIG="$BOOT/config.txt"
STATUS="$BOOT/zerosnap-photo.status"
LOG="$BOOT/zerosnap-photo-setup.log"
FSTAB="${ZEROSNAP_PHOTO_FSTAB:-/etc/fstab}"
PART_LABEL=zerosnap
TOKEN=zerosnap.photo=1

MNT_TMP=""
LOG_ENABLED=0
P3=""

log() {
    printf '[zerosnap-photo-setup] %s\n' "$*"
    if [ "$LOG_ENABLED" = "1" ]; then
        printf '[%s] %s\n' "$(date '+%F %T' 2>/dev/null || echo '-')" "$*" \
            >> "$LOG" 2>/dev/null || true
    fi
}

cleanup() {
    if [ -n "$MNT_TMP" ]; then
        if mountpoint -q "$MNT_TMP" 2>/dev/null; then
            sync 2>/dev/null || true
            umount "$MNT_TMP" 2>/dev/null || true
        fi
        rmdir "$MNT_TMP" 2>/dev/null || true
        MNT_TMP=""
    fi
}
trap cleanup EXIT

write_status() {
    printf '%s\n' "$1" > "$STATUS" 2>/dev/null \
        || log "warning: could not write $STATUS"
}

remove_cmdline_tokens() {
    [ -f "$CMDLINE" ] || return 0
    tmp="$CMDLINE.zstmp"
    if awk -v t1="$TOKEN" -v t2="firstboot" '
            BEGIN { ORS = "" }
            {
                for (i = 1; i <= NF; i++) {
                    if ($i == t1 || $i == t2) continue
                    if (n++) printf " "
                    printf "%s", $i
                }
            }
            END { printf "\n" }
        ' "$CMDLINE" > "$tmp"; then
        if cat "$tmp" > "$CMDLINE" 2>/dev/null; then
            log "cmdline: removed one-shot token"
        else
            log "warning: could not update $CMDLINE"
        fi
    else
        log "warning: could not parse $CMDLINE"
    fi
    rm -f "$tmp"
}

set_auto_initramfs_zero() {
    [ -f "$CONFIG" ] || return 0
    tmp="$CONFIG.zstmp"
    if grep -qE '^[[:space:]]*#?[[:space:]]*auto_initramfs=' "$CONFIG"; then
        if ! sed -E 's|^[[:space:]]*#?[[:space:]]*auto_initramfs=.*|auto_initramfs=0|' \
                "$CONFIG" > "$tmp"; then
            rm -f "$tmp"
            return 0
        fi
    else
        { cat "$CONFIG"; printf 'auto_initramfs=0\n'; } > "$tmp" || {
            rm -f "$tmp"
            return 0
        }
    fi
    cat "$tmp" > "$CONFIG" 2>/dev/null || log "warning: could not update $CONFIG"
    rm -f "$tmp"
}

# Abort before migrating anything, keep the old bootfs layout and stop the
# one-shot from running again.
fail_and_fallback() {
    cleanup
    log "ERROR: $*"
    log "keeping the existing bootfs layout; photos are not moved"
    remove_cmdline_tokens
    set_auto_initramfs_zero
    write_status "failed: $*"
    sync 2>/dev/null || true
    exit 0
}

# Keep the one-shot so the next boot tries again (used when the partition
# already holds the photos but fstab could not be updated).
fail_and_retry() {
    cleanup
    log "ERROR: $*"
    write_status "failed (will retry): $*"
    sync 2>/dev/null || true
    exit 0
}

fstab_has_media_with() {
    _partuuid="$1"
    [ -f "$FSTAB" ] || return 1
    awk -v m="$MEDIA" -v p="PARTUUID=$_partuuid" '
        $1 !~ /^#/ && $2 == m && $1 == p { found = 1 }
        END { exit !found }' "$FSTAB"
}

fstab_set_photo() {
    _partuuid="$1"
    if fstab_has_media_with "$_partuuid"; then
        return 0
    fi
    tmp="$FSTAB.zstmp"
    if [ -f "$FSTAB" ]; then
        awk -v m="$MEDIA" '$1 !~ /^#/ && $2 == m { next } { print }' \
            "$FSTAB" > "$tmp" || { rm -f "$tmp"; return 1; }
    else
        : > "$tmp" || return 1
    fi
    printf 'PARTUUID=%s\t%s\tvfat\tdefaults,flush,noatime,nofail\t0\t0\n' \
        "$_partuuid" "$MEDIA" >> "$tmp" || { rm -f "$tmp"; return 1; }
    if [ -f "$FSTAB" ]; then
        cat "$tmp" > "$FSTAB" || { rm -f "$tmp"; return 1; }
    else
        mv "$tmp" "$FSTAB" || return 1
        return 0
    fi
    rm -f "$tmp"
    log "fstab: $MEDIA -> PARTUUID=$_partuuid"
    return 0
}

# ---------------------------------------------------------------------------
# 0. Wait for /boot/firmware.  This service has DefaultDependencies=no so it
# can start in parallel with zerosnap-ui.service on normal boots (where the
# cmdline condition skips it) without delaying them.
# ---------------------------------------------------------------------------
if [ -z "${ZEROSNAP_PHOTO_BOOT_DIR:-}" ]; then
    _i=0
    while ! awk -v m="$BOOT" '$2 == m { found = 1; exit } END { exit !found }' \
            /proc/mounts 2>/dev/null; do
        _i=$((_i + 1))
        if [ "$_i" -ge 900 ]; then
            echo "[zerosnap-photo-setup] ERROR: $BOOT was not mounted within 90 s" >&2
            exit 0
        fi
        sleep 0.1
    done
fi

if [ ! -d "$BOOT" ] || [ ! -f "$CMDLINE" ]; then
    echo "[zerosnap-photo-setup] ERROR: $BOOT does not look like a boot partition" >&2
    exit 0
fi

: > "$LOG" 2>/dev/null || true
LOG_ENABLED=1
log "=== ZeroSnap photo partition setup ==="
write_status "running"

# ---------------------------------------------------------------------------
# 1. Locate rootfs and the new p3.
# ---------------------------------------------------------------------------
ROOT_DEV="${ZEROSNAP_PHOTO_ROOT_DEV:-}"
if [ -z "$ROOT_DEV" ]; then
    ROOT_DEV=$(findmnt -no SOURCE / 2>/dev/null | sed 's/\[.*\]//' | head -n1 || true)
fi
if [ -n "$ROOT_DEV" ] && [ -L "$ROOT_DEV" ]; then
    ROOT_DEV=$(readlink -f "$ROOT_DEV" 2>/dev/null || printf '%s' "$ROOT_DEV")
fi
if [ -z "$ROOT_DEV" ] || [ ! -b "$ROOT_DEV" ]; then
    fail_and_fallback "cannot resolve the root block device (got '$ROOT_DEV')"
fi

ROOT_NAME="${ROOT_DEV##*/}"
PART_NUM=$(cat "/sys/class/block/$ROOT_NAME/partition" 2>/dev/null || true)
if [ "$PART_NUM" != "2" ]; then
    fail_and_fallback "rootfs must be partition 2 (got '${PART_NUM:-?}')"
fi

DISK_NAME=$(lsblk -no PKNAME "$ROOT_DEV" 2>/dev/null | head -n1 || true)
if [ -z "$DISK_NAME" ]; then
    # sysfs fallback: .../block/mmcblk0/mmcblk0p2 -> parent is the disk.
    _link=$(readlink -f "/sys/class/block/$ROOT_NAME" 2>/dev/null || true)
    DISK_NAME=$(basename "$(dirname "$_link")" 2>/dev/null || true)
fi
if [ -z "$DISK_NAME" ]; then
    fail_and_fallback "cannot find the disk containing $ROOT_DEV"
fi

case "$DISK_NAME" in
    *[0-9]) _sep=p ;;
    *)      _sep="" ;;
esac
P3="${ZEROSNAP_PHOTO_DEV:-/dev/${DISK_NAME}${_sep}3}"

_i=0
while [ ! -b "$P3" ]; do
    _i=$((_i + 1))
    if [ "$_i" -ge 150 ]; then
        fail_and_fallback "photo partition $P3 does not exist (initramfs repartition did not run?)"
    fi
    sleep 0.1
done
log "rootfs: $ROOT_DEV, photo partition: $P3"

# fstab must be writable before we move anything off bootfs.
if [ -e "$FSTAB" ]; then
    [ -w "$FSTAB" ] || fail_and_fallback "$FSTAB is not writable"
else
    _dir=$(dirname "$FSTAB")
    [ -d "$_dir" ] && [ -w "$_dir" ] || fail_and_fallback "cannot create $FSTAB"
fi

# ---------------------------------------------------------------------------
# 2. Make sure p3 holds a FAT32 filesystem.  Never reformat valid FAT32.
# ---------------------------------------------------------------------------
FSTYPE=$(blkid -p -s TYPE -o value "$P3" 2>/dev/null || true)
if [ "$FSTYPE" != "vfat" ]; then
    if [ -n "$FSTYPE" ]; then
        fail_and_fallback "unexpected filesystem '$FSTYPE' on $P3; refusing to format it"
    fi
    MKFS_FAT=$(command -v mkfs.fat 2>/dev/null || command -v mkfs.vfat 2>/dev/null || true)
    if [ -z "$MKFS_FAT" ]; then
        fail_and_fallback "mkfs.fat is not installed (dosfstools)"
    fi
    log "formatting $P3 as FAT32 (label $PART_LABEL)"
    if ! "$MKFS_FAT" -F 32 -n "$PART_LABEL" "$P3" >/dev/null 2>&1; then
        fail_and_fallback "mkfs.fat failed on $P3"
    fi
    sync 2>/dev/null || true
    command -v udevadm >/dev/null 2>&1 && udevadm settle --timeout=10 >/dev/null 2>&1 || true
fi

PARTUUID=$(blkid -p -s PARTUUID -o value "$P3" 2>/dev/null || true)
if [ -z "$PARTUUID" ]; then
    PARTUUID=$(lsblk -no PARTUUID "$P3" 2>/dev/null | head -n1 || true)
fi
if [ -z "$PARTUUID" ]; then
    fail_and_fallback "cannot determine the PARTUUID of $P3"
fi
log "PARTUUID: $PARTUUID"

# ---------------------------------------------------------------------------
# 3. Migrate /boot/firmware/Camera -> p3 and mount p3 at that path.
# ---------------------------------------------------------------------------
MEDIA_MOUNTED=0
if mountpoint -q "$MEDIA" 2>/dev/null; then
    _src=$(findmnt -no SOURCE --target "$MEDIA" 2>/dev/null || true)
    if [ "$_src" = "$P3" ]; then
        MEDIA_MOUNTED=1
        log "$MEDIA is already mounted from $P3"
    else
        fail_and_fallback "$MEDIA is unexpectedly mounted from '$_src'"
    fi
fi

if [ "$MEDIA_MOUNTED" = "0" ]; then
    [ -d "$MEDIA" ] || mkdir -p "$MEDIA" 2>/dev/null || fail_and_fallback "cannot create $MEDIA"

    MNT_TMP=$(mktemp -d "${TMPDIR:-/run}/zerosnap-photo.XXXXXX" 2>/dev/null \
        || { mkdir -p "/run/zerosnap-photo.$$" && echo "/run/zerosnap-photo.$$"; })
    [ -n "$MNT_TMP" ] || fail_and_fallback "cannot create a temporary mount point"
    if ! mount -t vfat -o flush,noatime "$P3" "$MNT_TMP" 2>/dev/null; then
        fail_and_fallback "cannot mount $P3 for migration"
    fi

    # Count real files on bootfs; empty directories alone need no migration.
    _boot_files=$(find "$MEDIA" -type f 2>/dev/null | wc -l | tr -d ' ')
    if [ "${_boot_files:-0}" -gt 0 ]; then
        log "migrating ${_boot_files} file(s) from bootfs $MEDIA to $P3"
        if ! cp -r "$MEDIA/." "$MNT_TMP/" 2>/dev/null; then
            fail_and_fallback "copying $MEDIA to $P3 failed; originals kept on bootfs"
        fi
        sync 2>/dev/null || true

        # Verify every bootfs file exists on p3 with identical content before
        # deleting anything from bootfs.  (Only files are verified; regenerable
        # directories such as .preview are handled by the copy as well.)
        _mismatch="$MNT_TMP.zerosnap-mismatch.$$"
        if ! (
            cd "$MEDIA" 2>/dev/null || exit 1
            find . -type f 2>/dev/null | while IFS= read -r _f; do
                if [ ! -f "$MNT_TMP/$_f" ] || ! cmp -s "$_f" "$MNT_TMP/$_f"; then
                    printf '%s\n' "$_f"
                fi
            done
        ) > "$_mismatch" 2>/dev/null; then
            rm -f "$_mismatch"
            fail_and_fallback "cannot inspect $MEDIA for verification; originals kept on bootfs"
        fi
        _bad=$(wc -l < "$_mismatch" 2>/dev/null | tr -d ' ')
        if [ "${_bad:-1}" != "0" ]; then
            _first=$(head -n1 "$_mismatch" 2>/dev/null || true)
            rm -f "$_mismatch"
            fail_and_fallback "verification failed for copied photos (${_bad:-?} mismatch, first: ${_first:-?}); originals kept on bootfs"
        fi
        rm -f "$_mismatch"

        # Copies verified on p3; now free the small bootfs.
        if find "$MEDIA" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null; then
            sync 2>/dev/null || true
        else
            log "warning: could not remove old photos from bootfs; they stay hidden under the mount"
        fi
    else
        log "no files on bootfs $MEDIA to migrate"
        # Remove stale empty directories (e.g. an old empty .preview).
        find "$MEDIA" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + \
            >/dev/null 2>&1 || true
    fi

    sync 2>/dev/null || true
    if ! umount "$MNT_TMP" 2>/dev/null; then
        fail_and_retry "could not unmount temporary mount $MNT_TMP; photos are safe on $P3"
    fi
    rmdir "$MNT_TMP" 2>/dev/null || true
    MNT_TMP=""

    if ! mount -t vfat -o flush,noatime "$P3" "$MEDIA" 2>/dev/null; then
        fail_and_retry "cannot mount $P3 at $MEDIA; photos are safe on $P3"
    fi
    MEDIA_MOUNTED=1
fi

mkdir -p "$MEDIA/.preview" 2>/dev/null || true
chmod 0775 "$MEDIA/.preview" 2>/dev/null || true
chown 1000:1000 "$MEDIA" "$MEDIA/.preview" 2>/dev/null || true

# ---------------------------------------------------------------------------
# 4. Persist the mount and retire the one-shot.
# ---------------------------------------------------------------------------
if ! fstab_set_photo "$PARTUUID"; then
    fail_and_retry "could not update $FSTAB (photos are mounted for this boot, token kept for retry)"
fi

remove_cmdline_tokens
set_auto_initramfs_zero
write_status "ok"
log "done: photos on $P3 mounted at $MEDIA (PARTUUID=$PARTUUID)"
sync 2>/dev/null || true
cleanup
exit 0
