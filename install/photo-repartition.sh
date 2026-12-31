#!/bin/sh
# ZeroSnap: offline proportional repartitioning of the SD card.
#
# Layout on a Raspberry Pi OS card (MBR, p1 bootfs, p2 rootfs):
#
#   p1  bootfs  (FAT32, 512 MB)          untouched
#   p2  rootfs  (ext4)                   resized to ~50% of the remaining space
#   p3  photos  (FAT32, label zerosnap)  the other ~50%; mounted at
#                                        /boot/firmware/Camera
#
# The root filesystem is resized offline (unmounted) so it can shrink as well
# as grow.  The layout leaves at least 2 GiB of free space in rootfs plus the
# filesystem's own minimum size, and at least 1 GiB for photos.  On very small
# cards rootfs uses its minimum size; if the card still does not fit, nothing
# is modified.
#
# This one script is used in three places:
#   * on a Linux PC by deploy/deploy.sh, before mounting the card:
#       photo-repartition.sh --plan  ROOT_DEV DISK PART_NUM
#       photo-repartition.sh --apply ROOT_DEV DISK PART_NUM
#       photo-repartition.sh --apply-noformat ROOT_DEV DISK PART_NUM
#     (--apply-noformat only creates the partition; the Pi formats it and
#      migrates the photos on first boot, so the PC does not need dosfstools)
#   * as the initramfs-tools local-premount script installed by install.sh as
#     /etc/initramfs-tools/scripts/local-premount/zerosnap-photo.  On the
#     first reboot after installation the initramfs sees the one-shot kernel
#     token "zerosnap.photo=1" and repartitions before the root filesystem is
#     mounted.
#   * on the running Pi by install.sh (--plan only) to decide whether the
#     card can be split.
set -u

LC_ALL=C
export LC_ALL

# Ratio and safety margins.  Kept in MiB/sectors so BusyBox shell arithmetic
# stays far away from 32-bit overflow on real SD cards.
PHOTO_MIN_MB=1024
ROOT_HEADROOM_MB=2048
ROOT_SLACK_MB=256
PHOTO_LABEL=zerosnap

KMSG=""
if [ -w /dev/kmsg ]; then
    KMSG=/dev/kmsg
fi

log() {
    printf '[zerosnap-photo] %s\n' "$*"
    if [ -n "$KMSG" ]; then
        printf '<6>zerosnap-photo: %s\n' "$*" > "$KMSG" 2>/dev/null || true
    fi
}

fail() {
    log "ERROR: $*"
    return 1
}

is_number() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

# Parse the ext4 superblock.  Sets BLOCK_SIZE, BLOCK_COUNT, FREE_BLOCKS.
parse_fs() {
    _out=$("$DUMPE2FS" -h "$1" 2>/dev/null) || return 1
    BLOCK_SIZE=$(printf '%s\n' "$_out" | awk -F: '/^Block size:/ {gsub(/[ \t]/, "", $2); print $2; exit}')
    BLOCK_COUNT=$(printf '%s\n' "$_out" | awk -F: '/^Block count:/ {gsub(/[ \t]/, "", $2); print $2; exit}')
    FREE_BLOCKS=$(printf '%s\n' "$_out" | awk -F: '/^Free blocks:/ {gsub(/[ \t]/, "", $2); print $2; exit}')
    is_number "$BLOCK_SIZE" && is_number "$BLOCK_COUNT" && is_number "$FREE_BLOCKS" || return 1
    [ "$BLOCK_SIZE" -gt 0 ] && [ "$BLOCK_COUNT" -gt 0 ] || return 1
    return 0
}

# Check that the block device has a clean-ish ext4 filesystem.
run_e2fsck() {
    "$E2FSCK" -f -y "$1" >/dev/null 2>&1
    _rc=$?
    # 0 = clean, 1 = errors corrected, 2 = corrected / reboot recommended.
    [ "$_rc" -le 2 ]
}

# Reread the partition table and wait for sysfs + devtmpfs/udev to publish the
# new partition sizes and nodes.
wait_new_partitions() {
    _disk="$1"
    _root_name="$2"
    _photo_name="$3"
    _root_dev="$4"
    _photo_dev="$5"
    _new_root_sectors="$6"
    _photo_size="$7"

    _reread=0
    if [ -n "$PARTPROBE" ]; then
        if "$PARTPROBE" "$_disk" >/dev/null 2>&1; then
            _reread=1
        fi
    fi
    if [ "$_reread" -eq 0 ] && command -v blockdev >/dev/null 2>&1; then
        if blockdev --rereadpt "$_disk" >/dev/null 2>&1; then
            _reread=1
        fi
    fi
    if [ "$_reread" -eq 0 ] && [ -n "$PYTHON3" ] && command -v "$PYTHON3" >/dev/null 2>&1; then
        "$PYTHON3" - "$_disk" >/dev/null 2>&1 <<'PY' || true
import fcntl
import os
import sys

fd = os.open(sys.argv[1], os.O_RDONLY)
try:
    fcntl.ioctl(fd, 0x125F)  # BLKRRPART
finally:
    os.close(fd)
PY
    fi

    if command -v wait_for_udev >/dev/null 2>&1; then
        wait_for_udev 10 >/dev/null 2>&1 || true
    fi
    if command -v udevadm >/dev/null 2>&1; then
        udevadm settle --timeout=10 >/dev/null 2>&1 || true
    fi

    _i=0
    while [ "$_i" -lt 20 ]; do
        _rnow=$(cat "/sys/class/block/$_root_name/size" 2>/dev/null || echo "")
        _pnow=$(cat "/sys/class/block/$_photo_name/size" 2>/dev/null || echo "")
        if [ "$_rnow" = "$_new_root_sectors" ] \
                && [ "$_pnow" = "$_photo_size" ] \
                && [ -b "$_root_dev" ] && [ -b "$_photo_dev" ]; then
            return 0
        fi
        _i=$((_i + 1))
        sleep 1
    done
    fail "kernel did not publish the new partition layout (root=$_rnow/$_new_root_sectors photo=$_pnow/$_photo_size)"
    return 1
}

# Update the MBR with the new rootfs size and a new partition 3.
# Arguments: disk part_num old_root_start old_root_size new_root_size
#            photo_start photo_size
mbr_is_dos() {
    "$PYTHON3" - "$1" <<'PY'
import os
import sys

fd = os.open(sys.argv[1], os.O_RDONLY)
try:
    mbr = os.pread(fd, 512, 0)
finally:
    os.close(fd)
print("msdos" if len(mbr) == 512 and mbr[510:512] == b"\x55\xaa" else "")
PY
}

patch_mbr_python() {
    "$PYTHON3" - "$1" "$2" "$3" "$4" "$5" "$6" "$7" <<'PY'
import os
import struct
import sys

disk = sys.argv[1]
partnum = int(sys.argv[2])
oldstart = int(sys.argv[3])
oldsize = int(sys.argv[4])
newsize = int(sys.argv[5])
photostart = int(sys.argv[6])
photosize = int(sys.argv[7])

if not (1 <= partnum <= 3):
    raise SystemExit("unsupported partition number")
if newsize <= 0 or photosize <= 0 or photostart <= 0 or oldstart <= 0:
    raise SystemExit("invalid partition geometry")

fd = os.open(disk, os.O_RDWR)
try:
    mbr = bytearray(os.pread(fd, 512, 0))
    if len(mbr) != 512 or mbr[510:512] != b"\x55\xaa":
        raise SystemExit("not an MBR disk")
    idx = partnum - 1
    off = 446 + idx * 16
    start, size = struct.unpack_from("<II", mbr, off + 8)
    ptype = mbr[off + 4]
    if start != oldstart or size != oldsize or ptype == 0:
        raise SystemExit("partition %d does not match expected layout" % partnum)
    p3off = 446 + (idx + 1) * 16
    if idx + 1 > 3:
        raise SystemExit("no free MBR slot for partition 3")
    s3, z3 = struct.unpack_from("<II", mbr, p3off + 8)
    if mbr[p3off + 4] != 0 or s3 != 0 or z3 != 0:
        raise SystemExit("partition 3 slot is not free")
    struct.pack_into("<I", mbr, off + 12, newsize)
    # LBA-only CHS end marker for the resized partition.
    mbr[off + 5:off + 8] = b"\xfe\xff\xff"
    # New FAT32 LBA partition in the next slot.
    mbr[p3off] = 0
    mbr[p3off + 1:p3off + 4] = b"\xfe\xff\xff"
    mbr[p3off + 4] = 0x0C
    mbr[p3off + 5:p3off + 8] = b"\xfe\xff\xff"
    struct.pack_into("<II", mbr, p3off + 8, photostart, photosize)
    os.pwrite(fd, bytes(mbr), 0)
    os.fsync(fd)
finally:
    os.close(fd)
PY
}

# Update the MBR and wait for the new partition nodes.
update_partitions() {
    _disk="$1"
    _part_num="$2"
    _old_root_size="$3"
    _new_root_sectors="$4"
    _new_root_end="$5"
    _photo_start="$6"
    _photo_end="$7"
    _root_name="$8"
    _photo_name="$9"
    _photo_size="${10}"
    _root_dev="${11}"
    _photo_dev="${12}"
    _old_start="${13}"

    if [ "$MBR_WRITER" = "parted" ]; then
        if [ "$_new_root_sectors" != "$_old_root_size" ]; then
            # parted's script mode refuses to shrink a partition without an
            # explicit "Yes" on a fake tty.  Growing needs no confirmation.
            if [ "$_new_root_sectors" -lt "$_old_root_size" ]; then
                if ! printf 'Yes\n' | "$PARTED" ---pretend-input-tty "$_disk" \
                        unit s resizepart "$_part_num" "$_new_root_end" \
                        >/dev/null 2>&1; then
                    fail "parted could not shrink p$_part_num"
                    return 1
                fi
            else
                if ! "$PARTED" -s "$_disk" unit s resizepart "$_part_num" \
                        "$_new_root_end" >/dev/null 2>&1; then
                    fail "parted could not grow p$_part_num"
                    return 1
                fi
            fi
        fi
        if ! "$PARTED" -s "$_disk" unit s mkpart primary fat32 \
                "$_photo_start" "$_photo_end" >/dev/null 2>&1; then
            fail "parted could not create p3"
            return 1
        fi
    else
        if ! patch_mbr_python "$_disk" "$_part_num" "$_old_start" \
                "$_old_root_size" "$_new_root_sectors" \
                "$_photo_start" "$_photo_size"; then
            fail "could not update the MBR on $_disk"
            return 1
        fi
    fi

    wait_new_partitions "$_disk" "$_root_name" "$_photo_name" \
        "$_root_dev" "$_photo_dev" "$_new_root_sectors" "$_photo_size"
}

# Do the actual work.  Returns 0 on success (including "already done").
# Args: ROOT_DEV DISK PART_NUM PLAN_ONLY FORMAT_PHOTO
apply_layout() {
    _root_dev="$1"
    _disk="$2"
    _part_num="$3"
    _plan_only="${4:-0}"
    _format="${5:-1}"

    if ! is_number "$_part_num" || [ "$_part_num" -ne 2 ]; then
        fail "unsupported partition layout (rootfs must be partition 2, got '$_part_num')"
        return 1
    fi
    [ -b "$_root_dev" ] || { fail "root device $_root_dev is not a block device"; return 1; }
    [ -b "$_disk" ] || { fail "disk $_disk is not a block device"; return 1; }

    _disk_base="${_disk##*/}"
    case "$_disk_base" in
        *[0-9]) _sep=p ;;
        *)      _sep="" ;;
    esac
    _root_name="${_root_dev##*/}"
    _photo_name="${_disk_base}${_sep}3"
    _photo_dev="/dev/${_photo_name}"

    # Already partitioned (re-run / previous attempt): do not touch anything.
    if [ -e "/sys/class/block/$_photo_name" ] || [ -b "$_photo_dev" ]; then
        log "photo partition $_photo_dev already exists; nothing to do"
        return 0
    fi

    # Resolve tools up front so a missing binary fails before any change.
    DUMPE2FS=$(command -v dumpe2fs 2>/dev/null || true)
    E2FSCK=$(command -v e2fsck 2>/dev/null || true)
    RESIZE2FS=$(command -v resize2fs 2>/dev/null || true)
    PARTED=$(command -v parted 2>/dev/null || true)
    PARTPROBE=$(command -v partprobe 2>/dev/null || true)
    PYTHON3=$(command -v python3 2>/dev/null || true)
    MKFS_FAT=$(command -v mkfs.fat 2>/dev/null || command -v mkfs.vfat 2>/dev/null || true)

    if [ -n "$PARTED" ]; then
        MBR_WRITER=parted
    elif [ -n "$PYTHON3" ]; then
        MBR_WRITER=python
    else
        fail "missing required tool: parted (or python3 as a fallback)"
        return 1
    fi
    for _tool in DUMPE2FS E2FSCK RESIZE2FS; do
        eval "_val=\${$_tool:-}"
        if [ -z "$_val" ]; then
            fail "missing required tool: $_tool"
            return 1
        fi
    done
    if [ "$_plan_only" = "0" ] && [ "$_format" = "1" ] && [ -z "$MKFS_FAT" ]; then
        fail "missing required tool: mkfs.fat (or mkfs.vfat)"
        return 1
    fi

    # Only a plain MBR layout is supported (what Raspberry Pi OS images use).
    if [ "$MBR_WRITER" = "parted" ]; then
        _ptable=$("$PARTED" -s "$_disk" print 2>/dev/null \
            | awk -F: '/Partition Table:/ {gsub(/^[ \t]+|[ \t]+$/, "", $2); print tolower($2); exit}')
        case "$_ptable" in
            msdos|dos) ;;
            *) fail "unsupported partition table '$_ptable' on $_disk (expected msdos/MBR)"; return 1 ;;
        esac
    else
        _sig=$(mbr_is_dos "$_disk" || true)
        if [ "$_sig" != "msdos" ]; then
            fail "unsupported partition table on $_disk (expected msdos/MBR)"
            return 1
        fi
    fi

    parse_fs "$_root_dev" || { fail "cannot read ext4 superblock on $_root_dev"; return 1; }
    _oldsize=$(cat "/sys/class/block/$_root_name/size" 2>/dev/null || echo "")
    _oldstart=$(cat "/sys/class/block/$_root_name/start" 2>/dev/null || echo "")
    _disk_sectors=$(cat "/sys/class/block/$_disk_base/size" 2>/dev/null || echo "")
    for _v in _oldsize _oldstart _disk_sectors; do
        eval "_val=\${$_v:-}"
        if ! is_number "$_val" || [ "$_val" -le 0 ]; then
            fail "cannot read sysfs geometry (missing $_v)"
            return 1
        fi
    done
    if [ $((_oldstart + _oldsize)) -gt "$_disk_sectors" ]; then
        fail "root partition runs past the end of $_disk"
        return 1
    fi
    if [ "$_disk_sectors" -gt 4294967295 ]; then
        fail "disk is larger than 2 TiB; MBR layout is not supported"
        return 1
    fi

    _bpm=$((1048576 / BLOCK_SIZE))
    [ "$_bpm" -gt 0 ] || { fail "unexpected ext4 block size $BLOCK_SIZE"; return 1; }

    _used_blocks=$((BLOCK_COUNT - FREE_BLOCKS))
    [ "$_used_blocks" -ge 0 ] || _used_blocks=0
    _used_mb=$(( (_used_blocks + _bpm - 1) / _bpm ))

    # Minimum size resize2fs reports, plus a little working room.
    _minfs=$("$RESIZE2FS" -P "$_root_dev" 2>/dev/null \
        | awk '/Estimated minimum size of the filesystem:/ {print $NF; exit}')
    is_number "$_minfs" || _minfs=0
    _minfs_mb=$(( (_minfs + _bpm - 1) / _bpm ))
    _required_mb=$((_minfs_mb + ROOT_SLACK_MB))
    [ "$_required_mb" -ge $((_used_mb + ROOT_SLACK_MB)) ] \
        || _required_mb=$((_used_mb + ROOT_SLACK_MB))

    _avail_mb=$(( (_disk_sectors - _oldstart) / 2048 ))
    _min_root_mb=$((_used_mb + ROOT_HEADROOM_MB))
    [ "$_min_root_mb" -ge "$_required_mb" ] || _min_root_mb=$_required_mb
    _cap_mb=$((_avail_mb - PHOTO_MIN_MB))
    if [ "$_cap_mb" -lt "$_required_mb" ] || [ "$_avail_mb" -lt 2048 ]; then
        fail "card is too small to split (available ${_avail_mb} MiB, rootfs needs ${_required_mb} MiB, photos need ${PHOTO_MIN_MB} MiB)"
        return 1
    fi

    _root_mb=$((_avail_mb / 2))
    [ "$_root_mb" -ge "$_min_root_mb" ] || _root_mb="$_min_root_mb"
    [ "$_root_mb" -le "$_cap_mb" ] || _root_mb="$_cap_mb"
    if [ "$_root_mb" -lt "$_required_mb" ]; then
        fail "computed rootfs size ${_root_mb} MiB is below the minimum ${_required_mb} MiB"
        return 1
    fi

    _root_sectors=$((_root_mb * 2048))
    _new_root_end=$((_oldstart + _root_sectors - 1))
    _target_blocks=$((_root_mb * _bpm))

    # Align the photo partition start to 1 MiB (2048 sectors).
    _tmp=$((_oldstart + _root_sectors))
    _photo_start=$(( (_tmp + 2047) / 2048 * 2048 ))
    _photo_end=$((_disk_sectors - 1))
    _photo_size=$((_disk_sectors - _photo_start))
    _photo_mb=$((_photo_size / 2048))
    if [ "$_photo_start" -gt "$_tmp" ] || [ "$_photo_size" -le 0 ] \
            || [ "$_photo_mb" -lt $((PHOTO_MIN_MB - 1)) ]; then
        fail "photo partition would be too small (${_photo_mb} MiB)"
        return 1
    fi

    log "plan: rootfs ${_root_mb} MiB (used ${_used_mb} MiB, minimum fs ${_minfs_mb} MiB), photos ${_photo_mb} MiB"
    log "layout: p2 start=$_oldstart size=$_root_sectors (was $_oldsize); p3 start=$_photo_start size=$_photo_size"

    if [ "$_plan_only" = "1" ]; then
        return 0
    fi

    _current_blocks="$BLOCK_COUNT"
    if [ "$_target_blocks" -lt "$_current_blocks" ]; then
        # Shrink filesystem first while the partition is still large enough.
        log "shrinking ext4 $_root_dev from $_current_blocks to $_target_blocks blocks"
        run_e2fsck "$_root_dev" || { fail "e2fsck failed on $_root_dev"; return 1; }
        if ! "$RESIZE2FS" -f "$_root_dev" "$_target_blocks" >/dev/null 2>&1; then
            fail "resize2fs could not shrink $_root_dev to $_target_blocks blocks"
            return 1
        fi
        parse_fs "$_root_dev" || { fail "cannot re-read ext4 superblock after shrink"; return 1; }
        if [ "$BLOCK_COUNT" -gt "$_target_blocks" ]; then
            fail "filesystem is still larger than requested after shrink ($BLOCK_COUNT > $_target_blocks)"
            return 1
        fi
        update_partitions "$_disk" "$_part_num" "$_oldsize" "$_root_sectors" \
            "$_new_root_end" "$_photo_start" "$_photo_end" "$_root_name" \
            "$_photo_name" "$_photo_size" "$_root_dev" "$_photo_dev" "$_oldstart" || return 1
    else
        # Grow (or unchanged): resize the partition first, then ext4.
        update_partitions "$_disk" "$_part_num" "$_oldsize" "$_root_sectors" \
            "$_new_root_end" "$_photo_start" "$_photo_end" "$_root_name" \
            "$_photo_name" "$_photo_size" "$_root_dev" "$_photo_dev" "$_oldstart" || return 1
        if [ "$_target_blocks" -gt "$_current_blocks" ]; then
            log "growing ext4 $_root_dev from $_current_blocks to $_target_blocks blocks"
            if ! "$RESIZE2FS" -f "$_root_dev" "$_target_blocks" >/dev/null 2>&1; then
                fail "resize2fs could not grow $_root_dev to $_target_blocks blocks"
                return 1
            fi
        fi
    fi

    if [ "$_format" = "1" ]; then
        # Format the photo partition FAT32: readable on Windows, macOS and
        # Linux, and photos are small files well under the 4 GiB limit.
        log "formatting $_photo_dev (${_photo_mb} MiB FAT32, label $PHOTO_LABEL)"
        if [ "$_photo_mb" -ge 64 ]; then
            if ! "$MKFS_FAT" -F 32 -n "$PHOTO_LABEL" "$_photo_dev" >/dev/null 2>&1; then
                fail "mkfs.fat failed on $_photo_dev"
                return 1
            fi
        else
            if ! "$MKFS_FAT" -n "$PHOTO_LABEL" "$_photo_dev" >/dev/null 2>&1; then
                fail "mkfs.fat failed on $_photo_dev"
                return 1
            fi
        fi
    else
        log "partition created; FAT32 format deferred to first boot"
    fi

    sync
    log "done: rootfs p2 ${_root_mb} MiB, photos p3 ${_photo_mb} MiB at $_photo_dev"
    return 0
}

# ---------------------------------------------------------------------------
# Entry points
# ---------------------------------------------------------------------------
case "${1:-}" in
    --apply|--plan|--apply-noformat)
        _mode="$1"
        shift
        if [ "$#" -ne 3 ]; then
            printf 'usage: %s --apply|--apply-noformat|--plan ROOT_DEV DISK PART_NUM\n' "$0" >&2
            exit 2
        fi
        case "$_mode" in
            --plan)           apply_layout "$1" "$2" "$3" 1 0 ;;
            --apply)          apply_layout "$1" "$2" "$3" 0 1 ;;
            --apply-noformat) apply_layout "$1" "$2" "$3" 0 0 ;;
        esac
        exit $?
        ;;
    prereqs)
        exit 0
        ;;
esac

# Only act as an initramfs pre-mount hook when /scripts exists.  A bare
# invocation during development/test does nothing.
if [ ! -d /scripts ] || [ ! -r /proc/cmdline ]; then
    printf 'usage: %s --apply|--apply-noformat|--plan ROOT_DEV DISK PART_NUM\n' "$0" >&2
    exit 2
fi

if ! grep -q 'zerosnap.photo=1' /proc/cmdline; then
    exit 0
fi

log "initramfs hook: one-shot photo partition setup requested"

# shellcheck disable=SC1091
. /scripts/functions
# shellcheck disable=SC1091
. /scripts/local

if ! local_device_setup "$ROOT" "root file system" false; then
    log "ERROR: cannot resolve root filesystem from /proc/cmdline"
    exit 0
fi
_root_dev="$DEV"
_root_name="${_root_dev##*/}"
_disk_name=$(lsblk -no pkname "$_root_dev" 2>/dev/null | head -n1 || true)
if [ -z "$_disk_name" ]; then
    log "ERROR: cannot find parent disk for $_root_dev"
    exit 0
fi
_disk="/dev/$_disk_name"
_part_num=$(cat "/sys/class/block/$_root_name/partition" 2>/dev/null || echo "")
apply_layout "$_root_dev" "$_disk" "$_part_num" 0 1 \
    || log "repartition failed; the system will still boot (photo partition not created)"
exit 0
