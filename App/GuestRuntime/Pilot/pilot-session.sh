#!/bin/sh
set -eu
umask 022
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C

tools=/etc/steaming-lab
alpine=/run/steaming-lab/alpine
fail() { printf 'STEAMINGAPPLE_PILOT_FAILED=%s\n' "$1"; exit 1; }
grep -Eq '^ID=(steamos|"steamos")$' /usr/lib/os-release || fail os_release
case "$(cat /proc/sys/kernel/core_pattern)" in
    '|/usr/lib/systemd/systemd-coredump '*) printf '%s\n' 'STEAMINGAPPLE_PILOT_CRASH_HANDLER=systemd' ;;
esac
awk '/^(MemTotal|SwapTotal):/ { printf "STEAMINGAPPLE_PILOT_MEMORY %s %d MiB\n", $1, $2 / 1024 }' /proc/meminfo
. "$tools/display-profiles.sh"
display_mode=standard
if [ -e "$tools/display-mode" ] || [ -L "$tools/display-mode" ]; then
    [ -f "$tools/display-mode" ] && [ ! -L "$tools/display-mode" ] || fail display_profile
    display_mode=$(cat "$tools/display-mode") || fail display_profile
fi
select_display_profile "$display_mode" || fail display_profile
compact_heartbeat=0
if [ -f "$tools/compact-display-heartbeat" ] &&
    [ ! -L "$tools/compact-display-heartbeat" ]; then
    compact_heartbeat=1
fi
damage_rectangles=0
if [ "$compact_heartbeat" = 1 ] && [ -f "$tools/display-damage-rectangles" ] &&
    [ ! -L "$tools/display-damage-rectangles" ]; then
    damage_rectangles=1
fi
if [ -f "$tools/bounded-home-overlay" ]; then
    [ "$(findmnt -nr -o SOURCE,FSTYPE --mountpoint /home)" = 'overlay overlay' ] &&
        [ "$(cat /sys/block/vdb/ro)" = 1 ] || fail home_overlay
else
    [ "$(findmnt -nr -o SOURCE,FSTYPE --mountpoint /home)" = '/dev/vdb ext4' ] || fail home_mount
fi
[ "$(blkid -s LABEL -o value /dev/vdb)" = STASYNTHHOME ] || fail home_identity

uid=$(id -u steamos)
gid=$(id -g steamos)
home=/home/steamos
runtime=/run/user/$uid
[ "$uid" = 1000 ] && [ "$gid" = 1000 ] && [ ! -L "$home" ] || fail user_identity
if [ ! -e "$home" ]; then
    install -d -o "$uid" -g "$gid" -m 0700 "$home" || fail home_initialize
fi
[ -d "$home" ] && [ "$(stat -c '%u:%g' "$home")" = "$uid:$gid" ] || fail home_owner
install -d -m 0755 /run/user
install -d -o "$uid" -g "$gid" -m 0700 "$runtime"
as_user() { setpriv --reuid "$uid" --regid "$gid" --init-groups -- "$@"; }

# Scope dynamically created input nodes to the session owner and known guest device names.
setup_input_devices() {
    [ -c /dev/uinput ] && [ ! -L /dev/uinput ] || return 1
    rules=/run/udev/rules.d
    install -d -m 0755 "$rules" || return 1
    if [ -f "$tools/controller-forwarding" ]; then
        printf '%s\n' 'SUBSYSTEM=="input", KERNEL=="event[0-9]*", ATTRS{name}=="Steaming Apple Controller", ENV{ID_INPUT_JOYSTICK}="1", OWNER:="steamos", MODE:="0600"' \
            > "$rules/99-steamingapple-gamepad.rules" || return 1
    fi
    if [ -f "$tools/steam-gaming-view" ]; then
        printf '%s\n' \
            'SUBSYSTEM=="input", KERNEL=="event[0-9]*", ATTRS{name}=="Steaming Apple Virtual Keyboard", ENV{ID_INPUT_KEYBOARD}="1", OWNER:="steamos", MODE:="0600"' \
            'SUBSYSTEM=="input", KERNEL=="event[0-9]*", ATTRS{name}=="Steaming Apple Virtual Mouse", ENV{ID_INPUT_MOUSE}="1", OWNER:="steamos", MODE:="0600"' \
            > "$rules/99-steamingapple-desktop-input.rules" || return 1
    fi
    /usr/bin/udevadm control --reload-rules &&
        chown "$uid:$gid" /dev/uinput && chmod 0600 /dev/uinput
}
if [ -f "$tools/controller-forwarding" ] || [ -f "$tools/steam-gaming-view" ]; then
    if ! setup_input_devices && [ -f "$tools/controller-forwarding" ]; then
        printf '%s\n' 'STEAMPLASMA_GAMEPAD_SETUP=unavailable'
    fi
fi

# Discover and Flatpak launchers enumerate the default system installation.
# This VM's system overlay has no repository, so provide an empty local one.
flatpak_system=/var/lib/flatpak
if [ -x /usr/bin/ostree ] && [ ! -L "$flatpak_system" ] &&
    [ ! -e "$flatpak_system/repo" ] && [ ! -L "$flatpak_system/repo" ]; then
    install -d -m 0755 "$flatpak_system/repo" &&
        /usr/bin/ostree --repo="$flatpak_system/repo" init --mode=bare-user-only ||
        printf '%s\n' 'STEAMINGAPPLE_PILOT_FLATPAK_SYSTEM=unavailable'
fi

connect_network() {
    network_backend=dhcp
    if [ -f "$tools/steam-gaming-view" ]; then
        network_backend=networkmanager
        if timeout 8 /usr/bin/systemctl start NetworkManager.service &&
            timeout 14 /usr/bin/nmcli --wait 12 device connect eth0 &&
            ip -4 route show default dev eth0 | grep -q '^default ' &&
            grep -q '^nameserver ' /etc/resolv.conf; then
            printf '%s\n' 'STEAMINGAPPLE_GAMING_WIRED=connected'
            return 0
        fi
        printf '%s\n' 'STEAMINGAPPLE_GAMING_WIRED=unavailable'
        # Stop the first DHCP client before restoring internet access through the desktop path.
        timeout 8 /usr/bin/systemctl stop NetworkManager.service || return 1
        network_backend=dhcp
    fi
    ip link set eth0 up &&
        timeout 12 "$alpine/lib/ld-musl-aarch64.so.1" --library-path "$alpine/usr/lib:$alpine/lib" \
            "$alpine/bin/busybox" udhcpc -f -q -n -t 4 -T 2 -i eth0 -s "$tools/vfkit-dhcp.py" >/dev/null 2>&1 &&
        ip -4 route show default dev eth0 | grep -q '^default '
}
network_time_ms() { awk '{ printf "%.0f\n", $1 * 1000 }' /proc/uptime; }

connect_and_report_network() {
    began=$(network_time_ms) || began=
    if connect_network; then
        state=ready
    else
        state=unavailable
    fi
    printf '%s\n' "$state" > "$tools/network-status"
    printf 'STEAMINGAPPLE_PILOT_NETWORK=%s\n' "$state"
    if [ -n "$began" ] && ended=$(network_time_ms) && [ -n "$ended" ]; then
        resolver=missing
        if grep -Eq '^nameserver[[:space:]]+[^[:space:]#]' /etc/resolv.conf; then
            resolver=configured
        fi
        printf 'STEAMINGAPPLE_PILOT_NETWORK_TIMING backend=%s setup_ms=%d resolver=%s\n' \
            "$network_backend" "$((ended - began))" "$resolver"
    fi
}

mesa=/opt/steaming-plasma/mesa
mkdir -p "$mesa" /usr/lib/dri
tar -xzf "$alpine/steam-session-software-gl.tar.gz" -C "$mesa" || fail software_gl
for library in libEGL_mesa.so.0 libGLX_mesa.so.0 libgbm.so.1 libgallium-25.0.7-2+deb13u1.so; do
    [ -s "$mesa/$library" ] || fail mesa_library
    ln -snf "$mesa/$library" "/usr/lib/$library"
done
for driver in swrast kms_swrast; do
    ln -snf "$mesa/libdril_dri.so" "/usr/lib/dri/${driver}_dri.so"
done

# Session defaults live in the temporary root overlay. The generated Home keeps its own settings.
kde="$tools/kde"
mkdir -p "$kde/autostart"
printf '%s\n' '[General]' 'systemdBoot=false' > "$kde/startkderc"
printf '%s\n' '[Compositing]' 'Enabled=false' > "$kde/kwinrc"
if [ -f /etc/xdg/autostart/org.kde.discover.notifier.desktop ]; then
    # The update notifier crashes in the virtual desktop. Discover itself stays available.
    printf '%s\n' '[Desktop Entry]' 'Type=Application' 'Name=Discover Notifier' 'Hidden=true' \
        > "$kde/autostart/org.kde.discover.notifier.desktop"
fi
for entry in /etc/xdg/autostart/*.desktop; do
    [ -f "$entry" ] || continue
    if grep -Eq '^Exec=.*(^|[[:space:]/])steam([[:space:]]|$)|^Exec=steam([[:space:]]|$)' "$entry"; then
        printf '%s\n' '[Desktop Entry]' 'Type=Application' 'Name=Steam' 'Hidden=true' > "$kde/autostart/${entry##*/}"
    fi
done

export DISPLAY=:94 LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=llvmpipe LIBGL_DRIVERS_PATH=/usr/lib/dri
set --
[ -z "$display_dpi" ] || set -- -dpi "$display_dpi"
# Keep the local desktop available while DHCP is still negotiating or retrying.
printf '%s\n' pending > "$tools/network-status"
connect_and_report_network &
/usr/bin/Xvfb "$DISPLAY" -screen 0 "${display_width}x${display_height}x24" "$@" -noreset -nolisten tcp -ac >/dev/null 2>&1 &
xvfb=$!
trap 'kill "$xvfb" 2>/dev/null || true; wait "$xvfb" 2>/dev/null || true' EXIT
x11_ready=0
for attempt in $(seq 1 48); do
    if [ -S /tmp/.X11-unix/X94 ] && /usr/bin/xwininfo -root >/dev/null 2>&1; then
        x11_ready=1
        break
    fi
    kill -0 "$xvfb" 2>/dev/null || fail x11_exit
    # Check more often during the usual startup window while retaining the four-second bound.
    if [ "$attempt" -le 10 ]; then
        sleep 0.02
    else
        sleep 0.1
    fi
done
[ "$x11_ready" -eq 1 ] || fail x11_connection
if [ "$display_mode" = uhd ]; then
    screen_output=$(/usr/bin/xrandr --current | awk '$2 == "connected" { print $1; exit }')
    case "$screen_output" in
        ''|*[!A-Za-z0-9._-]*) fail x11_display_output ;;
    esac
    # Set the same logical scale as the Plasma X11 display control, at native pixel resolution.
    printf '[KScreen]\nScaleFactor=2\nScreenScaleFactors=%s=2;\n' "$screen_output" > "$kde/kdeglobals"
    export STEAM_FORCE_DESKTOPUI_SCALING=2.0
fi
printf 'STEAMINGAPPLE_PILOT_MACHINE_ID=%s\n' "$(cat /etc/machine-id)"
# This session bypasses the login shell that normally registers Flatpak desktop exports.
desktop_data="/usr/local/share:$home/.local/share/flatpak/exports/share:/var/lib/flatpak/exports/share:${XDG_DATA_DIRS:-/usr/share}"
as_user /usr/bin/env HOME="$home" USER=steamos LOGNAME=steamos XDG_RUNTIME_DIR="$runtime" \
    STEAMINGAPPLE_DISPLAY_MODE="$display_mode" STEAMINGAPPLE_DISPLAY_WIDTH="$display_width" \
    STEAMINGAPPLE_DISPLAY_HEIGHT="$display_height" \
    STEAMINGAPPLE_COMPACT_DISPLAY_HEARTBEAT="$compact_heartbeat" \
    STEAMINGAPPLE_DISPLAY_DAMAGE_RECTANGLES="$damage_rectangles" \
    XDG_DATA_DIRS="$desktop_data" XDG_CONFIG_DIRS="$kde:/etc/xdg" \
    XDG_SESSION_TYPE=x11 XDG_SESSION_DESKTOP=KDE XDG_CURRENT_DESKTOP=KDE \
    STEAMINGAPPLE_IDLE_FRAME_SUPPRESSION=1 QT_QPA_PLATFORM=xcb QT_QUICK_BACKEND=software LANG=C.UTF-8 \
    /usr/bin/dbus-run-session -- \
    /usr/bin/python3 -B -u "$tools/pilot-session.py"
