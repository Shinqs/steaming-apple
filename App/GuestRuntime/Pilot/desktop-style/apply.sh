#!/bin/sh
set -eu

layout=/etc/steaming-lab/desktop-style.js
[ "$(id -u)" -ne 0 ] && [ -r "$layout" ] && [ -n "$(printenv DBUS_SESSION_BUS_ADDRESS)" ] || exit 0
state() {
    kreadconfig6 --file steaming-apple-desktoprc --group DesktopProfile --key State --default pending
}
clipboard_hidden() {
    [ "$(kreadconfig6 --file steaming-apple-desktoprc --group DesktopProfile --key Clipboard)" = hidden-v1 ]
}
if clipboard_hidden; then
    case "$(state)" in applied-v4|applied-v5|kept-v5) exit 0 ;; esac
fi

script=$(cat "$layout")
for attempt in 1 2 3 4 5 6 7 8; do
    busctl --user --timeout=2s call org.kde.plasmashell /PlasmaShell \
        org.kde.PlasmaShell evaluateScript s "$script" >/dev/null 2>&1 || true
    if clipboard_hidden; then
        case "$(state)" in
            applied-v4|applied-v5) printf '%s\n' 'STEAMINGAPPLE_PILOT_DESKTOP_STYLE=applied'; exit 0 ;;
            kept-v5) printf '%s\n' 'STEAMINGAPPLE_PILOT_DESKTOP_STYLE=layout_kept'; exit 0 ;;
        esac
    fi
    sleep 0.25
done
printf '%s\n' 'STEAMINGAPPLE_PILOT_DESKTOP_STYLE=pending'
