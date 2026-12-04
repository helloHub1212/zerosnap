#!/bin/bash
# Rebuild the ARMv6 binaries committed under deploy/prebuilt.
#
#     bash deploy/build-prebuilt.sh --sysroot /mnt/card
#
# --sysroot points at a mounted Raspberry Pi OS root (the card's rootfs).  The
# resulting binaries match the device's libc exactly.  Requires clang + ld.lld.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT="$SCRIPT_DIR/prebuilt"
SYSROOT=""

log() { printf '[prebuilt] %s\n' "$*"; }
die() { printf '[prebuilt] 错误：%s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --sysroot) SYSROOT="${2:-}"; SYSROOT="${SYSROOT%/}"; shift 2 ;;
        -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
        *) die "未知参数：$1" ;;
    esac
done

[ -n "$SYSROOT" ] || die "请用 --sysroot /mnt/card 指定已挂载的 Pi rootfs"
[ -d "$SYSROOT/usr/include" ] || die "$SYSROOT 不像 Pi rootfs"
command -v clang >/dev/null 2>&1 || die "缺少 clang"
command -v ld.lld >/dev/null 2>&1 || die "缺少 ld.lld"

CC=(clang --target=arm-linux-gnueabihf --sysroot="$SYSROOT"
    -mcpu=arm1176jzf-s -mfpu=vfp -mfloat-abi=hard
    -std=c11 -O2 -Wall -Wextra -D_GNU_SOURCE
    -D_FILE_OFFSET_BITS=64 -D_LARGEFILE_SOURCE
    -I"$REPO_DIR/native/src" -fuse-ld=lld)

mkdir -p "$OUT"
cd "$REPO_DIR/native"

log "building zerosnap-ui"
"${CC[@]}" -o "$OUT/zerosnap-ui" \
    src/fb.c src/gfx.c src/text.c src/text_data.c src/input.c src/ipc.c \
    src/media.c src/touchcal.c src/ui.c src/main.c -lm -lrt -lpthread

log "building zerosnap-bench"
"${CC[@]}" -o "$OUT/zerosnap-bench" src/bench.c src/fb.c src/gfx.c -lm

log "building libyuv420.so"
"${CC[@]}" -O3 -shared -fPIC \
    -o "$OUT/libyuv420.so" "$REPO_DIR/app/backend/native/yuv420.c"

chmod 0755 "$OUT/zerosnap-ui" "$OUT/zerosnap-bench"
chmod 0644 "$OUT/libyuv420.so"
file "$OUT/zerosnap-ui" "$OUT/zerosnap-bench" "$OUT/libyuv420.so" | sed 's/^/[prebuilt] /'
log "done"
