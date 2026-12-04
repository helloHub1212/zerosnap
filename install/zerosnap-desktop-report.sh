#!/bin/bash
# Collect diagnostics for the "exit to desktop" black-screen bug.
#
#     zerosnap-desktop-report       # write a bundle, print where it went
#     zerosnap-desktop-report -     # print the bundle to stdout
#
# The session wrapper calls this automatically when lxpanel/pcmanfm keep
# crashing.  The bundle is written to ~/.cache/zerosnap/desktop-crash.log and,
# when possible, copied to the FAT boot partition (zerosnap-desktop-crash.log)
# so it can be read from any PC without logging into the Pi.
set -u

MODE="${1:-file}"
HOME="${HOME:-/home/pi}"
CACHE="$HOME/.cache/zerosnap-desktop"
mkdir -p "$CACHE" 2>/dev/null || true
LOCAL="$CACHE/desktop-crash.log"

as_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    elif sudo -n true 2>/dev/null; then
        sudo -n "$@"
    else
        return 1
    fi
}

collect() {
    echo "ZeroSnap desktop crash report"
    echo "generated: $(date '+%F %T %z')"
    echo "host: $(hostname 2>/dev/null)  user: $(id -un 2>/dev/null) uid=$(id -u 2>/dev/null)"
    echo
    echo "== system"
    uname -a 2>/dev/null
    if [ -r /proc/cpuinfo ]; then
        grep -m1 -E '^(Model|Hardware|Revision|CPU part|CPU architecture)' /proc/cpuinfo
    fi
    echo
    echo "== memory / disk"
    free -m 2>/dev/null
    df -h / /boot/firmware 2>/dev/null | sed -n '1,6p'
    echo
    echo "== desktop environment"
    printf 'DISPLAY=%s\nGDK_BACKEND=%s\nGTK_THEME=%s\nXDG_CURRENT_DESKTOP=%s\n' \
        "${DISPLAY:-}" "${GDK_BACKEND:-}" "${GTK_THEME:-}" "${XDG_CURRENT_DESKTOP:-}"
    env 2>/dev/null | grep -E '^(GTK|GDK|QT|LIBGL|MESA|NO_AT|XLIB|GSETTINGS)' | sort
    echo
    echo "== preloaded libraries (/etc/ld.so.preload)"
    cat /etc/ld.so.preload 2>/dev/null
    echo
    echo "== relevant packages"
    dpkg-query -W -f='${Package} ${Version} ${Status}\n' \
        libgtk-3-0 libglib2.0-0 libc6 lxpanel pcmanfm lxsession openbox \
        xserver-xorg-core xserver-xorg-video-fbdev raspberrypi-ui-mods \
        fonts-piboto 2>/dev/null
    echo
    echo "== kernel segfaults / OOM this boot"
    as_root journalctl -k -b --no-pager 2>/dev/null \
        | grep -i -E 'segfault|trap|alignment|oom|killed process' | tail -40
    as_root dmesg 2>/dev/null \
        | grep -i -E 'segfault|trap|alignment|oom|killed process' | tail -40
    echo
    echo "== core dump settings / captured cores"
    cat /proc/sys/kernel/core_pattern 2>/dev/null
    cat /proc/sys/debug/exception-trace 2>/dev/null
    as_root ls -la /var/crash/zerosnap/ 2>/dev/null
    echo
    echo "== processes"
    ps -eo pid,ppid,stat,etime,comm,args 2>/dev/null \
        | grep -E 'lxsession|lxpanel|pcmanfm|openbox|Xorg|lightdm|gtk-nop' \
        | grep -v grep
    echo
    echo "== gtk-nop linkage"
    ldd /usr/bin/gtk-nop 2>&1
    echo
    echo "== lxsession log (tail)"
    tail -n 80 "$HOME/.cache/lxsession/LXDE-pi/run.log" 2>/dev/null
    echo
    echo "== ~/.xsession-errors (tail)"
    tail -n 60 "$HOME/.xsession-errors" 2>/dev/null
    echo
    echo "== Xorg log (tail)"
    as_root tail -n 60 /var/log/Xorg.0.log 2>/dev/null
    echo
    echo "== desktop wrapper log (tail)"
    tail -n 80 "$CACHE/desktop.log" 2>/dev/null
}

if [ "$MODE" = "-" ]; then
    collect
    exit 0
fi

collect >"$LOCAL" 2>&1
echo "report: $LOCAL"

for target in \
    /boot/firmware/zerosnap-desktop-crash.log \
    /boot/zerosnap-desktop-crash.log; do
    [ -d "$(dirname "$target")" ] || continue
    if as_root cp -f "$LOCAL" "$target" 2>/dev/null; then
        echo "report: $target"
        break
    fi
done
