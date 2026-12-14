#!/bin/sh
# Invoked only after the native Plasma readiness gate, as the regular SteamOS user.
set -u
tools=/etc/steaming-lab
alpine=/run/steaming-lab/alpine
if [ "$(id -u)" -eq 0 ] || [ -z "${DISPLAY:-}" ] || [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
    printf '%s\n' 'STEAMPLASMA_LIVE_FAILED=1'
    exit 1
fi

if [ -f "$tools/probe-venus.py" ]; then
    /usr/bin/python3 -u "$tools/probe-venus.py" </dev/null || exit 1
fi

ready_dir=$(mktemp -d "${XDG_RUNTIME_DIR:?}/steaming-input.XXXXXXXX") || exit 1
unset STEAMINGAPPLE_IDLE_WAKE
if [ -r "$alpine/pilot-idle/idle-wake.lua" ]; then
    export STEAMINGAPPLE_IDLE_WAKE="$ready_dir/idle-wake.sock"
fi
/usr/bin/python3 -u "$tools/pointer-receiver.py" "$ready_dir/ready" </dev/null &
pointer=$!
finish() {
    # An ordinary host disconnect closes the input stream too, so its receiver releases held buttons on EOF.
    for step in 1 2 3 4 5; do
        kill -0 "$pointer" 2>/dev/null || break
        sleep 0.1
    done
    kill "$pointer" 2>/dev/null || true
    wait "$pointer" 2>/dev/null || true
    rm -f "$ready_dir/ready" "$ready_dir/idle-wake.sock"
    rmdir "$ready_dir"
}
trap finish EXIT
# Check early readiness more often, then keep the original six-second sleep budget.
attempt=0
while [ "$attempt" -lt 68 ] && [ ! -f "$ready_dir/ready" ] && kill -0 "$pointer" 2>/dev/null; do
    if [ "$attempt" -lt 10 ]; then
        sleep 0.02
    else
        sleep 0.1
    fi
    attempt=$((attempt + 1))
done
if [ ! -f "$ready_dir/ready" ]; then
    printf '%s\n' 'STEAMPLASMA_LIVE_FAILED=pointer_start'
    exit 1
fi

"$alpine/lib/ld-musl-aarch64.so.1" --library-path "$alpine/usr/lib:$alpine/lib" \
    "$alpine/usr/bin/luajit" "$tools/live-display.lua" "$tools/shm-capture.lua" \
    "$alpine/pilot-assets/libsteaming-packed-bgr.so" </dev/null 2>/dev/null
status=$?
if [ "$status" -eq 0 ]; then
    printf '%s\n' 'STEAMPLASMA_LIVE_CLEAN_STOP=1'
else
    printf '%s\n' 'STEAMPLASMA_LIVE_FAILED=1'
fi
exit "$status"
