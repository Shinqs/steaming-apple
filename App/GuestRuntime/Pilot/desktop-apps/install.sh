#!/bin/sh
set -eu

assets=$1
root=$2
tools="$root/etc/steaming-lab/desktop-apps"
applications="$root/usr/local/share/applications"

install -d -m 0755 "$tools" "$root/usr/local" "$root/usr/local/share" "$applications"
for script in browser-store.py browser_picker.py; do
    cp "$assets/$script" "$tools/$script"
    chmod 0644 "$tools/$script"
done
for entry in org.kde.discover.desktop local.steamingapple.WebBrowsers.desktop local.steamingapple.Flathub.desktop; do
    cp "$assets/$entry" "$applications/$entry"
    chmod 0644 "$applications/$entry"
done
