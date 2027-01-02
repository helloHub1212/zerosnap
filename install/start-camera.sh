#!/bin/bash
# Native camera UI launcher: no X11, no SDL, no window manager.
#
# The C binary owns /dev/fb1 and the touch device; a Python daemon owns the
# camera and the encoder.  They talk through /dev/shm.  This script starts
# both, keeps the daemon alive while the UI runs, and leaves the console
# visible (so the error is readable on the LCD) if the UI keeps crashing.
set -uo pipefail

APP_DIR=/opt/zerosnap
BIN_DIR="$APP_DIR/bin"
UI="$BIN_DIR/zerosnap-ui"
DAEMON_PID=""

# The installer records which user owns the media/session so the daemon writes
# its cache where the person holding the device will look for it.  The old
# build hardcoded /home/camera, which is not a user on this card.
if [ -f /etc/default/zerosnap ]; then
    # shellcheck disable=SC1091
    . /etc/default/zerosnap
fi
if [ -z "${CAMERA_HOME:-}" ] || [ ! -d "${CAMERA_HOME:-}" ]; then
    CAMERA_HOME="$(getent passwd | awk -F: '$3 >= 1000 && $6 ~ /^\/home\// {print $6; exit}')"
fi
if [ -n "${CAMERA_HOME:-}" ] && [ -d "$CAMERA_HOME" ]; then
    HOME="$CAMERA_HOME"
else
    HOME="${HOME:-/root}"
fi
export HOME

CACHE_DIR="$HOME/.cache/zerosnap"
[ -d "$CACHE_DIR" ] || mkdir -p "$CACHE_DIR"

# One fixed, always-findable log, plus a symlink in the user's cache so both
# "~/.cache/zerosnap/app.log" and "/var/log/zerosnap/app.log" work.
[ -d /var/log/zerosnap ] || mkdir -p /var/log/zerosnap
LOG=/var/log/zerosnap/app.log
export CAMERA_LOG_PATH="$LOG"
COUNTER="$CACHE_DIR/crash-count"
FIRST_FAIL="$CACHE_DIR/crash-first"

# Use bash builtins for timestamps/uptime: spawning date/cut on an ARMv6 Pi
# Zero before launching the daemon costs tenths of a second on the critical
# startup path (the boot header alone used to fork six processes).
log() {
    local ts
    printf -v ts '%(%F %T)T' -1
    printf '%s %s\n' "$ts" "$*" >> "$LOG"
}

{
    printf -v ts '%(%F %T %Z)T' -1
    read -r boot_up _ < /proc/uptime 2>/dev/null || boot_up='?'
    IFS= read -r kernel_line < /proc/version 2>/dev/null || kernel_line="$(uname -a)"
    if [ "$EUID" -eq 0 ]; then user_name=root; else user_name="${USER:-user}"; fi
    printf '\n===== native camera start %s =====\n' "$ts"
    printf 'uptime: %s s\n' "$boot_up"
    printf 'user: %s (uid=%s)\n' "$user_name" "$EUID"
    printf 'kernel: %s\n' "$kernel_line"
} >> "$LOG"

# The kernel console shares fb1 with us; stop it from painting log lines over
# the camera UI.  Panics still get through.
if [ -w /proc/sys/kernel/printk ]; then
    printf '1 4 1 7\n' > /proc/sys/kernel/printk || true
fi
[ -d /dev/shm ] || mkdir -p /dev/shm
chmod 1777 /dev/shm 2>/dev/null || true

wait_for_fb() {
    local count=0
    # The panel driver can take a while to appear (module autoload + ILI9340
    # init).  The daemon is already running by now, so waiting longer here only
    # delays the UI, never the camera import.
    while [ "$count" -lt 200 ]; do
        if [ -e /dev/fb1 ]; then
            return 0
        fi
        sleep 0.1
        count=$((count + 1))
    done
    return 1
}

# Compile the small C helpers on first run (I420->RGB, RGB888->RGB565).
NATIVE_SRC="$APP_DIR/app/backend/native/yuv420.c"
NATIVE_LIB=/opt/zerosnap/lib/libyuv420.so
# The installer prebuilds this.  Only compile when it is actually missing.
# Do NOT compare mtimes: the FAT boot partition can carry a source mtime that
# is in the future relative to the Pi's RTC-less clock, so "-nt" fired on every
# boot and gcc blocked the daemon for ~7 s on the single core.
if [ -f "$NATIVE_SRC" ] && [ ! -f "$NATIVE_LIB" ]; then
    if command -v gcc >/dev/null 2>&1; then
        log "编译颜色转换加速模块"
        mkdir -p /opt/zerosnap/lib 2>/dev/null || true
        if ! gcc -O3 -march=armv6 -mfpu=vfp -mfloat-abi=hard -shared -fPIC \
                -o "$NATIVE_LIB.tmp" "$NATIVE_SRC" >>"$LOG" 2>&1; then
            rm -f "$NATIVE_LIB.tmp"
            NATIVE_LIB="$CACHE_DIR/libyuv420.so"
            log "警告：/opt 不可写，改编译到 $NATIVE_LIB"
            gcc -O3 -march=armv6 -mfpu=vfp -mfloat-abi=hard -shared -fPIC \
                -o "$NATIVE_LIB.tmp" "$NATIVE_SRC" >>"$LOG" 2>&1 || rm -f "$NATIVE_LIB.tmp"
        fi
        if [ -f "$NATIVE_LIB.tmp" ]; then
            mv -f "$NATIVE_LIB.tmp" "$NATIVE_LIB"
            log "颜色转换模块就绪：$NATIVE_LIB"
        fi
    fi
fi

if [ ! -x "$UI" ]; then
    log "错误：找不到 $UI（先在电脑上运行 native/build-arm.sh）"
    printf 'zerosnap-ui 不存在：%s\n' "$UI"
    exit 1
fi

# -S skips site/sitecustomize (apport's hook is useless here) and saves a bit
# of interpreter startup; add the system dist-packages paths site would add.
export PYTHONPATH="$APP_DIR:/usr/lib/python3/dist-packages:/usr/lib/python3.11/dist-packages${PYTHONPATH:+:$PYTHONPATH}"
export PYTHONUNBUFFERED=1
cd "$APP_DIR" || exit 1

# The daemon is supervised in its own process group: if picamera2 or the
# encoder dies, it comes back on its own instead of leaving the UI on
# "camera not started" until the next reboot.
daemon_supervisor() {
    local n=0
    while true; do
        # The daemon does all of the heavy startup work (numpy, picamera2).
        # On a single-core Pi Zero, letting it outrank the static boot screen
        # cuts several seconds off the time to the first frame.  `nice` needs
        # root; a development run simply falls back to normal priority.
        if [ "$EUID" -eq 0 ]; then
            nice -n -10 python3 -S -m app.daemon >> "$LOG" 2>&1
        else
            python3 -S -m app.daemon >> "$LOG" 2>&1
        fi
        local rc=$?
        n=$((n + 1))
        log "daemon 退出（rc=$rc，第 $n 次），2 秒后重启"
        sleep 2
    done
}

start_daemon() {
    set -m
    daemon_supervisor &
    DAEMON_PID=$!
    set +m
    log "daemon 监督进程已启动（pgid=$DAEMON_PID）"
}

# The camera modules are normally loaded at sysinit by modules-load.d.  Keep a
# cheap fallback for an older card or an interrupted unit: only if the sysfs
# entries are missing, let systemd-modules-load finish first and probe the
# pipeline in the background only when it still has not happened while Python
# starts.
camera_module_loaded() {
    [ -d "/sys/module/$1" ]
}

camera_modules_loaded() {
    local m
    for m in i2c_bcm2835 i2c_mux_pinctrl bcm2835_unicam_legacy bcm2835_isp ov5647; do
        camera_module_loaded "$m" || return 1
    done
    return 0
}

camera_module_names() {
    printf '%s\n' \
        i2c-bcm2835 i2c-mux-pinctrl bcm2835-unicam-legacy bcm2835-isp ov5647
}

ensure_camera_modules() {
    local m i
    # start-camera normally races systemd-modules-load; wait briefly so the
    # fallback never duplicates the 15 modules it is already loading.
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        camera_modules_loaded && return 0
        sleep 0.1
    done
    command -v modprobe >/dev/null 2>&1 || return 0
    log "警告：相机内核模块未预加载，后台补载"
    while read -r m; do
        camera_module_loaded "${m//-/_}" || modprobe "$m" >>"$LOG" 2>&1 || true
    done < <(camera_module_names)
}

stop_daemon() {
    if [ -n "$DAEMON_PID" ] && kill -0 "$DAEMON_PID" 2>/dev/null; then
        # Negative PGID: the supervisor and whatever python it spawned.
        kill -TERM -- "-$DAEMON_PID" 2>/dev/null || true
        for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
            kill -0 "$DAEMON_PID" 2>/dev/null || break
            sleep 0.2
        done
        kill -KILL -- "-$DAEMON_PID" 2>/dev/null || true
    fi
    DAEMON_PID=""
}

cleanup() {
    stop_daemon
}
trap cleanup EXIT INT TERM

read_int() {
    local value=""
    if [ -f "$1" ]; then
        IFS= read -r value < "$1" 2>/dev/null || value=""
    fi
    if [[ "$value" =~ ^[0-9]{1,12}$ ]]; then
        printf '%s' "$value"
    else
        printf '%s' "${2:-0}"
    fi
}

count="$(read_int "$COUNTER" 0)"
first="$(read_int "$FIRST_FAIL" 0)"
if [ "$count" -ge 3 ] && [ "$first" -gt 0 ]; then
    printf -v now '%(%s)T' -1
    if [ $((now - first)) -le 120 ]; then
        log "启动在 120 秒内连续失败 $count 次，停止重试；console 留在 tty1 上便于排查"
        printf '0\n' > "$COUNTER"
        printf '0\n' > "$FIRST_FAIL"
        exit 1
    fi
fi

if ! camera_modules_loaded; then
    ensure_camera_modules &
fi

start_daemon
ln -sfn "$LOG" "$CACHE_DIR/app.log" 2>/dev/null || true

# Start the daemon first and wait for the panel in parallel.  Python's import
# of numpy/picamera2 is the long pole, and it does not need /dev/fb1 at all.
if wait_for_fb; then
    read -r boot_up _ < /proc/uptime 2>/dev/null || boot_up='?'
    log "framebuffer /dev/fb1 已就绪 (uptime ${boot_up}s)"
else
    read -r boot_up _ < /proc/uptime 2>/dev/null || boot_up='?'
    log "警告：等待 /dev/fb1 超时（20 秒），继续启动 (uptime ${boot_up}s)"
fi

started=$SECONDS
read -r boot_up _ < /proc/uptime 2>/dev/null || boot_up='?'
log "启动 zerosnap-ui (uptime ${boot_up}s)"
"$UI" >> "$LOG" 2>&1
rc=$?
finished=$SECONDS
duration=$((finished - started))
[ "$duration" -lt 0 ] && duration=0
stop_daemon

if [ "$rc" -eq 0 ]; then
    log "zerosnap-ui 正常退出"
    printf '0\n' > "$COUNTER"
    printf '0\n' > "$FIRST_FAIL"
    exit 0
fi

# 42 is the settings page's "退出到桌面" request.  The daemon has already been
# stopped above; start the desktop in its own unit so systemd does not kill the
# helper when zerosnap-ui.service is stopped by Conflicts=lightdm.service.
if [ "$rc" -eq 42 ]; then
    log "退出到桌面"
    printf '0\n' > "$COUNTER"
    printf '0\n' > "$FIRST_FAIL"
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --no-block start zerosnap-desktop.service >> "$LOG" 2>&1 \
            || log "无法启动 zerosnap-desktop.service"
    else
        log "错误：没有 systemctl，无法启动桌面"
    fi
    exit 0
fi

log "zerosnap-ui 异常退出（rc=$rc，运行 ${duration}s）"

if [ "$duration" -gt 60 ]; then
    count=0
    first=0
else
    count="$(read_int "$COUNTER" 0)"
    first="$(read_int "$FIRST_FAIL" 0)"
    printf -v now '%(%s)T' -1
    if [ "$count" -eq 0 ] || [ "$first" -le 0 ] || [ $((now - first)) -gt 120 ]; then
        count=1
        first="$now"
    else
        count=$((count + 1))
    fi
fi
printf '%s\n' "$count" > "$COUNTER"
printf '%s\n' "$first" > "$FIRST_FAIL"

if [ "$count" -ge 3 ]; then
    log "120 秒内连续失败 $count 次，停止重启；console 留在 tty1 上便于排查"
    printf '0\n' > "$COUNTER"
    printf '0\n' > "$FIRST_FAIL"
    exit 1
fi

exit "$rc"
