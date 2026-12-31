#!/bin/bash
# ZeroSnap: one-command, PC-side deployment onto an already-flashed SD card.
#
# This is the Linux path: it mounts both partitions and installs directly, so
# the card is ready as soon as it is unmounted (no first boot needed).
#
# Linux (run from the repository):
#     sudo bash deploy/deploy.sh
#     sudo bash deploy/deploy.sh --disk /dev/sdX
#     sudo bash deploy/deploy.sh --disk /dev/sdX --image raspios.img.xz
#
# Windows cannot read ext4; use the FAT first-boot deployer instead:
#     powershell -ExecutionPolicy Bypass -File deploy\deploy.ps1
# On Linux without clang you can use the same FAT path:
#     sudo bash deploy/deploy-fat.sh
#
# The card must already contain Raspberry Pi OS Bookworm 32-bit **with the
# desktop** (LXDE / LightDM).  A Lite image can run the camera but cannot use
# "退出到桌面".
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

ROOT=""
BOOT=""
DISK=""
IMAGE=""
ASSUME_YES=0
EXTERNAL=0

log()  { printf '[deploy] %s\n' "$*"; }
warn() { printf '[deploy] 警告：%s\n' "$*" >&2; }
die()  { printf '[deploy] 错误：%s\n' "$*" >&2; exit 1; }

usage() {
    sed -n '2,19p' "$0"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --root)      ROOT="${2:-}"; ROOT="${ROOT%/}"; shift 2 ;;
        --boot)      BOOT="${2:-}"; BOOT="${BOOT%/}"; shift 2 ;;
        --disk)      DISK="${2:-}"; shift 2 ;;
        --image)     IMAGE="${2:-}"; shift 2 ;;
        --yes|-y)    ASSUME_YES=1; shift ;;
        -h|--help)   usage; exit 0 ;;
        *) die "未知参数：$1" ;;
    esac
done

confirm() {
    [ "$ASSUME_YES" -eq 1 ] && return 0
    [ -t 0 ] || die "非交互环境，请加上 --yes"
    printf '%s [y/N] ' "$1"
    read -r answer
    case "$answer" in
        y|Y|yes|YES) return 0 ;;
        *) die "已取消" ;;
    esac
}

# Explicit --root/--boot: the partitions are already mounted.
if [ -n "$ROOT" ] || [ -n "$BOOT" ]; then
    [ -n "$ROOT" ] && [ -n "$BOOT" ] \
        || die "--root 和 --boot 必须同时给出"
    [ -f "$ROOT/etc/os-release" ] || die "$ROOT 不像根分区（缺 /etc/os-release）"
    [ -f "$BOOT/config.txt" ]     || die "$BOOT 不像启动分区（缺 config.txt）"
    EXTERNAL=1
fi

if [ "$EXTERNAL" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
    die "需要 root 来挂载 SD 卡，请用 sudo 运行"
fi
[ "$(id -u)" -eq 0 ] || die "需要 root（安装脚本要写系统文件）"

# ---------------------------------------------------------------------------
# Prerequisites on the PC.
# ---------------------------------------------------------------------------
if command -v clang >/dev/null 2>&1 && command -v ld.lld >/dev/null 2>&1; then
    BUILD_MODE="clang"
elif command -v qemu-arm-static >/dev/null 2>&1; then
    BUILD_MODE="qemu"
else
    die "缺少编译工具。请安装其一：
         Debian/Ubuntu: sudo apt install -y clang lld rsync python3 e2fsprogs util-linux dosfstools
         或（不用交叉编译）: sudo apt install -y qemu-user-static rsync python3 e2fsprogs util-linux dosfstools"
fi
command -v rsync   >/dev/null 2>&1 || die "缺少 rsync"
command -v python3 >/dev/null 2>&1 || die "缺少 python3"
command -v blkid   >/dev/null 2>&1 || die "缺少 blkid（util-linux），请安装：sudo apt install -y util-linux"
command -v lsblk   >/dev/null 2>&1 || die "缺少 lsblk（util-linux），请安装：sudo apt install -y util-linux"

log "编译方式：$BUILD_MODE"

# ---------------------------------------------------------------------------
# Optional: flash the image first (requires Raspberry Pi Imager with --cli).
# ---------------------------------------------------------------------------
if [ -n "$IMAGE" ]; then
    [ -n "$DISK" ] || die "使用 --image 时必须用 --disk /dev/sdX 指定整张卡"
    [ -f "$IMAGE" ] || die "镜像不存在：$IMAGE"
    command -v rpi-imager >/dev/null 2>&1 \
        || die "需要 Raspberry Pi Imager（rpi-imager）来烧录镜像"
    (rpi-imager --help 2>&1 || true) | grep -q -- '--cli' \
        || die "这个 rpi-imager 不支持 --cli，请升级 Raspberry Pi Imager"
    log "即将烧录 $IMAGE 到 $DISK（整张卡会被清空）"
    confirm "继续烧录？"
    while read -r name mnt; do
        [ -n "$mnt" ] && umount "/dev/$name" 2>/dev/null || true
    done < <(lsblk -rno NAME,MOUNTPOINT "$DISK")
    rpi-imager --cli "$IMAGE" "$DISK"
    command -v udevadm >/dev/null 2>&1 && udevadm settle || true
    sleep 2
fi

# ---------------------------------------------------------------------------
# Locate the card when it was not passed explicitly.
# ---------------------------------------------------------------------------
TMP=""
cleanup() {
    if [ -n "$TMP" ]; then
        mountpoint -q "$TMP/boot/Camera" 2>/dev/null && umount "$TMP/boot/Camera" 2>/dev/null || true
        mountpoint -q "$TMP/boot" 2>/dev/null && umount "$TMP/boot" 2>/dev/null || true
        mountpoint -q "$TMP/root" 2>/dev/null && umount "$TMP/root" 2>/dev/null || true
        rm -rf "$TMP"
    fi
}
trap cleanup EXIT

find_partitions() {
    if [ -n "$DISK" ]; then
        local base="${DISK#/dev/}"
        ROOT_DEV="$(lsblk -rno NAME,FSTYPE,PKNAME \
            | awk -v d="$base" '$3==d && $2=="ext4" {print "/dev/"$1; exit}')"
        BOOT_DEV="$(lsblk -rno NAME,FSTYPE,PKNAME \
            | awk -v d="$base" '$3==d && ($2=="vfat" || $2=="fat") {print "/dev/"$1; exit}')"
    else
        ROOT_DEV="$(lsblk -rno NAME,LABEL,FSTYPE \
            | awk '$2=="rootfs" && $3=="ext4" {print "/dev/"$1; exit}')"
        BOOT_DEV="$(lsblk -rno NAME,LABEL,FSTYPE \
            | awk '$2=="bootfs" && ($3=="vfat" || $3=="fat") {print "/dev/"$1; exit}')"
    fi

    [ -n "$ROOT_DEV" ] || die "找不到 rootfs 分区。请用 --disk /dev/sdX 指定整张卡"
    [ -n "$BOOT_DEV" ] || die "找不到 bootfs 分区。请用 --disk /dev/sdX 指定整张卡"

    # Never touch the disk that hosts the running system.
    local host_src host_disk card_disk
    # findmnt may append a btrfs subvolume, e.g. /dev/sda2[/@]; strip it.
    host_src="$(findmnt -no SOURCE / 2>/dev/null | sed 's/\[.*\]//' || true)"
    host_disk="$(lsblk -no PKNAME "$host_src" 2>/dev/null | head -n1 || true)"
    card_disk="$(lsblk -no PKNAME "$ROOT_DEV" 2>/dev/null | head -n1 || true)"
    if [ -n "$host_disk" ] && [ "$host_disk" = "$card_disk" ]; then
        die "$ROOT_DEV 属于正在运行的系统盘，拒绝操作"
    fi
    if [ "$(lsblk -no PKNAME "$BOOT_DEV" 2>/dev/null | head -n1)" != "$card_disk" ]; then
        die "bootfs 和 rootfs 不在同一张卡上"
    fi

    # Refuse a card that is already mounted somewhere else.
    for dev in "$ROOT_DEV" "$BOOT_DEV"; do
        if findmnt -no TARGET "$dev" >/dev/null 2>&1; then
            die "$dev 已经挂载，请先卸载"
        fi
    done
}

PHOTO_DEV=""
if [ "$EXTERNAL" -eq 0 ]; then
    find_partitions
    log "根分区：$ROOT_DEV"
    log "启动分区：$BOOT_DEV"

    ASKED=0
    CARD_DISK_NAME="$(lsblk -no PKNAME "$ROOT_DEV" 2>/dev/null | head -n1 || true)"
    [ -n "$CARD_DISK_NAME" ] || die "无法确定 $ROOT_DEV 所在的整卡设备"
    CARD_DISK="/dev/$CARD_DISK_NAME"
    ROOT_PART_NUM="$(cat "/sys/class/block/$(basename "$ROOT_DEV")/partition" 2>/dev/null || true)"
    case "$CARD_DISK_NAME" in
        *[0-9]) PHOTO_SEP=p ;;
        *)      PHOTO_SEP="" ;;
    esac
    PHOTO_DEV="/dev/${CARD_DISK_NAME}${PHOTO_SEP}3"

    if [ -b "$PHOTO_DEV" ] || [ -e "/sys/class/block/${PHOTO_DEV##*/}" ]; then
        log "照片分区已存在：$PHOTO_DEV（保留现有照片，不重新分区）"
    else
        MISSING=""
        for tool in dumpe2fs e2fsck resize2fs; do
            command -v "$tool" >/dev/null 2>&1 || MISSING="$MISSING $tool"
        done
        if [ -n "$MISSING" ]; then
            die "缺少离线分区工具：$MISSING。请安装：sudo apt install -y e2fsprogs util-linux dosfstools"
        fi
        if [ "$ROOT_PART_NUM" != "2" ]; then
            warn "根分区不是第 2 分区（当前：${ROOT_PART_NUM:-未知}），跳过照片分区，沿用 bootfs 照片目录"
            PHOTO_DEV=""
        elif ! sh "$REPO_DIR/install/photo-repartition.sh" --plan \
                "$ROOT_DEV" "$CARD_DISK" "$ROOT_PART_NUM"; then
            warn "这张卡不满足按比例划分照片分区的条件，将沿用原来的 bootfs 照片目录"
            PHOTO_DEV=""
        else
            confirm "即将把 ZeroSnap 部署到这张卡，并把剩余空间按 50/50 重新划分为系统分区和照片分区（会修改卡上的系统文件）？"
            ASKED=1
            if command -v mkfs.fat >/dev/null 2>&1 || command -v mkfs.vfat >/dev/null 2>&1; then
                REPART_MODE="--apply"
            else
                warn "缺少 mkfs.fat（dosfstools）：照片分区将在 Pi 首次开机时格式化和迁移"
                REPART_MODE="--apply-noformat"
            fi
            log "正在离线调整分区（缩容/扩容 ext4 需要等待一会儿）..."
            if ! sh "$REPO_DIR/install/photo-repartition.sh" "$REPART_MODE" \
                    "$ROOT_DEV" "$CARD_DISK" "$ROOT_PART_NUM"; then
                die "分区调整失败，已停止部署；卡上的原系统仍可启动"
            fi
            command -v udevadm >/dev/null 2>&1 \
                && udevadm settle --timeout=10 >/dev/null 2>&1 || true
        fi
    fi

    if [ "$ASKED" -eq 0 ]; then
        confirm "即将把 ZeroSnap 部署到这张卡（会修改卡上的系统文件）？"
    fi

    TMP="$(mktemp -d "${TMPDIR:-/tmp}/zerosnap-deploy.XXXXXX")"
    mkdir -p "$TMP/root" "$TMP/boot"
    mount -o rw "$BOOT_DEV" "$TMP/boot"
    mount -o rw "$ROOT_DEV" "$TMP/root"
    ROOT="$TMP/root"
    BOOT="$TMP/boot"
fi

# ---------------------------------------------------------------------------
# Sanity checks: this must be a 32-bit Bookworm image with the desktop.
# ---------------------------------------------------------------------------
[ -f "$ROOT/usr/bin/python3" ] \
    || die "根分区里没有 /usr/bin/python3，确认是 32 位 Raspberry Pi OS 镜像"
[ -d "$ROOT/etc/lightdm" ] || [ -f "$ROOT/usr/sbin/lightdm" ] \
    || die "镜像里没有 LightDM/LXDE。请使用 Raspberry Pi OS Bookworm 32 位「with desktop」，不是 Lite"
if [ -f "$ROOT/etc/os-release" ]; then
    grep -qiE 'raspbian|raspberry' "$ROOT/etc/os-release" \
        || warn "这看起来不是 Raspberry Pi OS，继续但可能失败"
fi

# ---------------------------------------------------------------------------
# Make "退出到桌面" work on a fresh image: pick the first normal user and make
# LightDM log it in automatically.  exit-to-desktop.sh sets the session name
# later; this only adds autologin-user.
# ---------------------------------------------------------------------------
python3 - "$ROOT" <<'PY'
import os
import re
import sys

root = sys.argv[1]
users = []
try:
    with open(os.path.join(root, "etc/passwd"), encoding="utf-8") as handle:
        for line in handle:
            parts = line.rstrip("\n").split(":")
            if len(parts) < 7:
                continue
            try:
                uid = int(parts[2])
            except ValueError:
                continue
            if 1000 <= uid < 60000 and parts[5].startswith("/home/"):
                users.append((parts[0], parts[5]))
except FileNotFoundError:
    sys.exit(0)

if not users:
    print("[deploy] 警告：镜像里没有普通用户，跳过自动登录配置")
    sys.exit(0)

user = users[0][0]
conf = os.path.join(root, "etc/lightdm/lightdm.conf")
if not os.path.exists(conf):
    sys.exit(0)

st = os.stat(conf)
with open(conf, encoding="utf-8", errors="replace") as handle:
    lines = handle.readlines()


def set_key(lines, key, value):
    out = []
    found = False
    for line in lines:
        stripped = line.strip()
        if not stripped.startswith("#") and re.match(r"^%s\s*=" % re.escape(key), stripped):
            if not found:
                out.append("%s=%s\n" % (key, value))
                found = True
            continue
        out.append(line)
    if found:
        return out
    for index, line in enumerate(out):
        if line.strip() == "[Seat:*]":
            out.insert(index + 1, "%s=%s\n" % (key, value))
            return out
    out.append("\n[Seat:*]\n")
    out.append("%s=%s\n" % (key, value))
    return out


lines = set_key(lines, "autologin-user", user)
lines = set_key(lines, "autologin-user-timeout", "0")
tmp = conf + ".zerosnap-tmp"
with open(tmp, "w", encoding="utf-8") as handle:
    handle.writelines(lines)
os.chmod(tmp, st.st_mode & 0o7777)
try:
    os.chown(tmp, st.st_uid, st.st_gid)
except PermissionError:
    pass
os.replace(tmp, conf)
print("[deploy] 自动登录用户：%s" % user)
PY

# ---------------------------------------------------------------------------
# Run the normal installer against the mounted card.
# ---------------------------------------------------------------------------
log "开始部署（首次会编译原生界面，Pi Zero 上无需编译）"
INSTALL_ARGS=(--root "$ROOT" --boot "$BOOT")
if [ -n "$PHOTO_DEV" ] && { [ -b "$PHOTO_DEV" ] || [ -e "/sys/class/block/${PHOTO_DEV##*/}" ]; }; then
    INSTALL_ARGS+=(--photo-dev "$PHOTO_DEV")
fi
bash "$REPO_DIR/install/install.sh" "${INSTALL_ARGS[@]}"

sync
log "完成。拔出 SD 卡，插到 Pi 上开机即可。"
log "首次开机会先进入两点触摸校准，然后进相机。"
log "照片保存在独立的 FAT32 照片分区（Windows/macOS 可直接读取）。"
log "回到桌面：设置 -> 退出到桌面"
