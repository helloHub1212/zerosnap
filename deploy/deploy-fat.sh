#!/bin/bash
# ZeroSnap: prepare an SD card for first-boot installation, using only its FAT
# boot partition.  This is the no-ext4, no-WSL path — the same mechanism the
# Windows PowerShell deployer uses.
#
# Linux:
#     sudo bash deploy/deploy-fat.sh
#     sudo bash deploy/deploy-fat.sh --boot /mnt/cardboot
#     sudo bash deploy/deploy-fat.sh --disk /dev/sdX
#
# On the Pi's next boot, systemd runs /boot/firmware/zerosnap-deploy/deploy/
# firstboot.sh, installs ZeroSnap with prebuilt ARM binaries, removes the hook
# and reboots.  No network or compiler is needed on the Pi.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

BOOT_ARG=""
DISK=""
ASSUME_YES=0
TMP=""
BOOT_MNT=""

log()  { printf '[deploy-fat] %s\n' "$*"; }
warn() { printf '[deploy-fat] 警告：%s\n' "$*" >&2; }
die()  { printf '[deploy-fat] 错误：%s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,16p' "$0"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --boot)    BOOT_ARG="${2:-}"; BOOT_ARG="${BOOT_ARG%/}"; shift 2 ;;
        --disk)    DISK="${2:-}"; shift 2 ;;
        --yes|-y)  ASSUME_YES=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "未知参数：$1" ;;
    esac
done

confirm() {
    [ "$ASSUME_YES" -eq 1 ] && return 0
    [ -t 0 ] || die "非交互环境，请加上 --yes"
    printf '%s [y/N] ' "$1"
    read -r answer
    case "$answer" in y|Y|yes|YES) return 0 ;; *) die "已取消" ;; esac
}

cleanup() {
    if [ -n "$TMP" ] && [ -n "$BOOT_MNT" ] && mountpoint -q "$BOOT_MNT" 2>/dev/null; then
        sync
        umount "$BOOT_MNT" 2>/dev/null || true
    fi
    [ -n "$TMP" ] && rm -rf "$TMP"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Locate / mount the FAT boot partition.
# ---------------------------------------------------------------------------
if [ -n "$BOOT_ARG" ]; then
    [ -f "$BOOT_ARG/config.txt" ] || die "$BOOT_ARG 不像启动分区（缺 config.txt）"
    BOOT_MNT="$BOOT_ARG"
    [ "$(id -u)" -eq 0 ] || die "需要 root 才能写入启动分区"
elif [ -n "$DISK" ]; then
    [ "$(id -u)" -eq 0 ] || die "需要 root，请用 sudo 运行"
    BOOT_DEV="$(lsblk -rno NAME,FSTYPE,PKNAME \
        | awk -v d="${DISK#/dev/}" '$3==d && ($2=="vfat" || $2=="fat") {print "/dev/"$1; exit}')"
    [ -n "$BOOT_DEV" ] || die "在 $DISK 上找不到 FAT 启动分区"
    TMP="$(mktemp -d "${TMPDIR:-/tmp}/zerosnap-fat.XXXXXX")"
    BOOT_MNT="$TMP/boot"
    mkdir -p "$BOOT_MNT"
    mount -o rw "$BOOT_DEV" "$BOOT_MNT"
else
    [ "$(id -u)" -eq 0 ] || die "需要 root，请用 sudo 运行"
    BOOT_DEV="$(lsblk -rno NAME,LABEL,FSTYPE \
        | awk '$2=="bootfs" && ($3=="vfat" || $3=="fat") {print "/dev/"$1; exit}')"
    [ -n "$BOOT_DEV" ] || die "找不到 bootfs 分区。请用 --boot /挂载点 或 --disk /dev/sdX 指定"
    TMP="$(mktemp -d "${TMPDIR:-/tmp}/zerosnap-fat.XXXXXX")"
    BOOT_MNT="$TMP/boot"
    mkdir -p "$BOOT_MNT"
    mount -o rw "$BOOT_DEV" "$BOOT_MNT"
fi

[ -f "$BOOT_MNT/config.txt" ] || die "$BOOT_MNT 里没有 config.txt"
[ -f "$BOOT_MNT/cmdline.txt" ] || die "$BOOT_MNT 里没有 cmdline.txt"

log "启动分区：$BOOT_MNT"

if [ -f "$BOOT_MNT/zerosnap-firstboot.status" ]; then
    log "上一次首次安装结果：$(cat "$BOOT_MNT/zerosnap-firstboot.status" 2>/dev/null)"
fi
confirm "把 ZeroSnap 部署包写入 $BOOT_MNT，并在 Pi 下次开机时自动安装？"

# ---------------------------------------------------------------------------
# Payload.
# ---------------------------------------------------------------------------
DEST="$BOOT_MNT/zerosnap-deploy"
[ -x "$REPO_DIR/deploy/prebuilt/zerosnap-ui" ] \
    || warn "缺少 deploy/prebuilt/zerosnap-ui，Pi 上将需要 gcc 才能编译"

log "复制部署包到 $DEST"
rm -rf "$DEST"
mkdir -p "$DEST"
if command -v rsync >/dev/null 2>&1; then
    # vfat has no POSIX owner/mode, so -a would fail on chown: use -rltL.
    rsync -rltL \
        --exclude '.git' --exclude '__pycache__' --exclude '*.pyc' \
        --exclude 'native/build' \
        "$REPO_DIR/" "$DEST/"
else
    ( cd "$REPO_DIR" && tar -cf - \
        --exclude='.git' --exclude='__pycache__' --exclude='*.pyc' \
        --exclude='native/build' . ) \
        | ( cd "$DEST" && tar -xf - --no-same-owner --no-same-permissions )
fi

# Reset one-shot markers from an earlier attempt, keeping the old log.
if [ -f "$BOOT_MNT/zerosnap-firstboot.log" ]; then
    mv -f "$BOOT_MNT/zerosnap-firstboot.log" "$BOOT_MNT/zerosnap-firstboot.log.prev" 2>/dev/null || true
fi
rm -f "$BOOT_MNT/zerosnap-firstboot.status" "$BOOT_MNT/zerosnap-firstboot.done"

# Make sure the entry script is stored with LF line endings.
if grep -q $'\r' "$DEST/deploy/firstboot.sh" 2>/dev/null; then
    sed -i 's/\r$//' "$DEST/deploy/firstboot.sh"
fi

# ---------------------------------------------------------------------------
# Append the one-shot systemd.run hook to cmdline.txt.
# ---------------------------------------------------------------------------
CMDLINE="$BOOT_MNT/cmdline.txt"
cp -a "$CMDLINE" "$CMDLINE.zerosnap.bak" 2>/dev/null || true
TMPLINE="$(mktemp)"

sed -E \
    -e 's/[[:space:]]*systemd\.run=[^[:space:]]+//g' \
    -e 's/[[:space:]]*systemd\.run_(success|failure)_action=[^[:space:]]+//g' \
    -e 's/[[:space:]]*systemd\.unit=kernel-command-line\.target//g' \
    "$CMDLINE" \
    | tr -s ' ' | sed -E -e 's/^ //' -e 's/ $//' > "$TMPLINE"

# cmdline.txt must be a single line: the firmware does not parse a second one.
{
    tr -d '\n' < "$TMPLINE"
    printf ' systemd.run=/boot/firmware/zerosnap-deploy/deploy/firstboot.sh'
    printf ' systemd.run_success_action=reboot'
    printf ' systemd.run_failure_action=reboot'
    printf ' systemd.unit=kernel-command-line.target\n'
} > "$CMDLINE"
rm -f "$TMPLINE"

sync
log "已配置首次开机自动安装。"
log "把卡插回 Pi 开机：第一次会自动安装并重启（约 1-3 分钟），之后进入相机。"
[ -n "$TMP" ] && umount "$BOOT_MNT" && BOOT_MNT="" && log "已卸载 $BOOT_DEV"
