#!/bin/sh
# ZeroSnap initramfs-tools build hook.
#
# Installed by install.sh as /etc/initramfs-tools/hooks/zerosnap-photo (no
# .sh suffix, as initramfs-tools expects).  It makes sure the tools used by
# the one-shot pre-mount repartition script are inside the initramfs.  The
# stock Raspberry Pi initramfs already carries parted, resize2fs, e2fsck,
# partprobe, blkid, lsblk and busybox; dumpe2fs and mkfs.fat are the two
# additions we really depend on.
set -e

PREREQ=""

prereqs() {
    echo "${PREREQ}"
}

case "${1}" in
    prereqs)
        prereqs
        exit 0
        ;;
esac

. /usr/share/initramfs-tools/hook-functions

# Required: without these the initramfs script cannot repartition safely.
for tool in \
    /usr/sbin/dumpe2fs \
    /usr/sbin/e2fsck \
    /usr/sbin/resize2fs \
    /usr/sbin/parted \
    /usr/sbin/blkid \
    /usr/sbin/mkfs.fat
do
    copy_exec "${tool}"
done

# Optional helpers (the script has fallbacks, but stock images all have them).
for tool in /usr/sbin/partprobe /usr/bin/lsblk; do
    if [ -e "${tool}" ]; then
        copy_exec "${tool}" || true
    fi
done

# The pre-mount script itself is installed separately under
# /etc/initramfs-tools/scripts/local-premount/zerosnap-photo and is copied
# into the image by mkinitramfs automatically.
exit 0
