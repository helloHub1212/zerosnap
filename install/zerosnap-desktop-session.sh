#!/bin/bash
# ZeroSnap desktop session wrapper.
#
# LightDM runs this instead of /usr/bin/startlxde-pi.
#
# Why: on the Pi Zero the stock LXDE session comes up as a black panel with
# only a mouse cursor.  lxpanel and pcmanfm are GTK3 programs and they die with
# SIGSEGV a few seconds after they start; lxsession reloads them a handful of
# times and then gives up ("Application crashed too much"), so nothing is ever
# drawn.  Xorg, LightDM and the fbdev path are all healthy - the crash is inside
# the GTK3 startup path on the 16-bpp fbdev X server.
#
# This wrapper does three things:
#
#   1. exports conservative GDK/GTK settings (X11 backend, no accessibility
#      bridge, no GTK modules, no ARGB visuals, software GL, no shader cache);
#   2. removes per-user GUI caches that can make GTK3 abort while starting;
#   3. watches the session.  If lxpanel/pcmanfm still crash, it writes a
#      diagnostic bundle and switches back to the camera, so a failed desktop
#      never leaves the user staring at a black screen with a cursor.
#
# It never touches photos, and it never edits user configuration.
set -u

HOME="${HOME:-/home/pi}"
# The camera daemon's ~/.cache/zerosnap is root-owned on installed cards, so the
# desktop session needs its own writable directory.
STATE_DIR="$HOME/.cache/zerosnap-desktop"
mkdir -p "$STATE_DIR" 2>/dev/null || true
LOG="$STATE_DIR/desktop.log"
REPORT=/usr/local/bin/zerosnap-desktop-report
RUN_LOG="$HOME/.cache/lxsession/LXDE-pi/run.log"

log() {
    printf '[%s] %s\n' "$(date '+%F %T')" "$*" >>"$LOG" 2>/dev/null || true
    if command -v logger >/dev/null 2>&1; then
        logger -t zerosnap-desktop -- "$*" 2>/dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# 1. Conservative environment for a 16-bpp fbdev X server.
#
# XLIB_SKIP_ARGB_VISUALS makes GDK ignore 32-bit ARGB visuals, which low-depth
# X servers sometimes advertise but cannot actually composite.
# GTK_MODULES= disables loadable GTK modules (event sounds, atk-bridge).
# GSETTINGS_BACKEND=memory keeps GTK away from dconf/D-Bus during startup.
# MESA_SHADER_CACHE_DISABLE avoids loading a possibly corrupt shader cache.
# ---------------------------------------------------------------------------
export GDK_BACKEND=x11
export XDG_SESSION_TYPE=x11
# This card used to autologin into a Wayland session.  A leftover
# WAYLAND_DISPLAY makes GDK pick the Wayland backend while lxpanel/pcmanfm are
# X11 clients; that ends in "invalid cast from GdkWaylandDisplay" and SIGSEGV.
unset WAYLAND_DISPLAY
export NO_AT_BRIDGE=1
export GTK_MODULES=
export XLIB_SKIP_ARGB_VISUALS=1
export LIBGL_ALWAYS_SOFTWARE=1
export GALLIUM_DRIVER=llvmpipe
export MESA_SHADER_CACHE_DISABLE=1
export GSETTINGS_BACKEND=memory

# The kernel does not log "segfault at ..." for these crashes.  A core dump in
# /var/crash/zerosnap gives us a real backtrace instead.  The limit is raised
# here so it applies to startlxde-pi and every GTK app it spawns.
ulimit -c unlimited 2>/dev/null || true

# ---------------------------------------------------------------------------
# 2. Drop stale per-user GUI caches.
#
# The shader cache is only used by software GL and is safe to rebuild.  The
# dconf cache is regenerated on demand.  Neither is user data.
# ---------------------------------------------------------------------------
clear_caches() {
    local dir
    for dir in \
        "$HOME/.cache/mesa_shader_cache" \
        "$HOME/.cache/mesa_shader_cache_db" \
        "$HOME/.cache/dconf" \
        "$HOME/.cache/gtk-3.0"; do
        [ -e "$dir" ] || continue
        if rm -rf -- "$dir" 2>/dev/null; then
            log "cleared $dir"
        fi
    done
}

# ---------------------------------------------------------------------------
# 3. Session watchdog.
# ---------------------------------------------------------------------------
SESSION_PID=""

session_alive() {
    [ -n "$SESSION_PID" ] && kill -0 "$SESSION_PID" 2>/dev/null
}

panel_alive() { pgrep -x lxpanel >/dev/null 2>&1; }
desktop_alive() { pgrep -x pcmanfm >/dev/null 2>&1; }

# Only look at the part of run.log written by *this* session: lxsession rotates
# the previous log to run.log.prev, but it may not have truncated yet when the
# first check runs.
LOG_MARK=0
if [ -f "$RUN_LOG" ]; then
    LOG_MARK="$(wc -c <"$RUN_LOG" 2>/dev/null || echo 0)"
fi

crashed_out() {
    [ -f "$RUN_LOG" ] || return 1
    tail -c "+$((LOG_MARK + 1))" "$RUN_LOG" 2>/dev/null \
        | grep -q 'Application crashed too much'
}

# 0 = healthy, 1 = failed.
watch_session() {
    local start=$SECONDS
    local stable=0
    while session_alive; do
        if crashed_out; then
            log "lxsession gave up: GTK apps keep crashing"
            return 1
        fi
        if panel_alive && desktop_alive; then
            stable=$((stable + 1))
            if [ "$stable" -ge 8 ]; then
                return 0
            fi
        else
            stable=0
        fi
        if [ $((SECONDS - start)) -ge 75 ]; then
            log "timeout: lxpanel/pcmanfm did not stay up"
            return 1
        fi
        sleep 2
    done
    log "session exited before it became healthy"
    return 1
}

# ---------------------------------------------------------------------------
# 4. Run it.
# ---------------------------------------------------------------------------
clear_caches

log "starting LXDE session"
/usr/bin/startlxde-pi &
SESSION_PID=$!

if watch_session; then
    log "desktop is up"
    wait "$SESSION_PID"
    exit $?
fi

log "desktop failed; collecting diagnostics"
if [ -x "$REPORT" ]; then
    "$REPORT" >/dev/null 2>&1 || true
fi

# Starting zerosnap-ui.service stops LightDM (Conflicts=), which tears this
# session down and hands /dev/fb1 back to the camera.  That is the point: a
# broken desktop must not strand the user on a black screen.
log "falling back to the camera"
sudo -n systemctl --no-block start zerosnap-ui.service >/dev/null 2>&1 \
    || log "could not start zerosnap-ui.service automatically"

for _ in 1 2 3 4 5 6 7 8 9 10; do
    session_alive || break
    sleep 1
done
session_alive && kill "$SESSION_PID" 2>/dev/null
wait "$SESSION_PID" 2>/dev/null
exit 1
