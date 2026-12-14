#!/bin/sh
# Install the guest desktop resources into the SteamOS session overlay.
set -eu
source_dir=$1
root=$2
tools="$root/etc/steaming-lab"
local_data="$root/usr/local/share"
install -d -m 0755 "$tools/kde" "$root/usr/local" "$local_data" "$local_data/applications" "$local_data/wallpapers"
install -m 0644 "$source_dir/dolphinrc" "$tools/kde/dolphinrc"
install -d -m 0755 "$root/usr/local/lib/steaming-apple"
install -m 0644 "$source_dir/appearance.py" "$source_dir/appearance.js" "$root/usr/local/lib/steaming-apple/"
install -m 0644 "$source_dir/steamingapple-appearance.desktop" "$local_data/applications/"
install -m 0644 "$source_dir/mixer.py" "$tools/mixer.py"
install -m 0644 "$source_dir/steamingapple-wallpaper.desktop" "$source_dir/steamingapple-mixer.desktop" \
    "$local_data/applications/"

for preset in steaming-blue-hour steaming-pine-mist steaming-ember-coast; do
    destination="$local_data/wallpapers/$preset"
    install -d -m 0755 "$destination" "$destination/contents" "$destination/contents/images"
    install -m 0644 "$source_dir/wallpapers/$preset/metadata.json" "$destination/"
    install -m 0644 "$source_dir/wallpapers/$preset/contents/images/3840x2160.jpg" "$destination/contents/images/"
done

# Preserve Dolphin's normal desktop ID, command, MIME associations and actions.
original="$root/usr/share/applications/org.kde.dolphin.desktop"
if [ -f "$original" ]; then
    awk '
        $0 == "[Desktop Entry]" {
            in_entry = 1
            print
            print "Name=Dateien"
            print "Name[en]=Files"
            next
        }
        /^\[/ { in_entry = 0 }
        in_entry && /^Name(\[[^]]+\])?=/ { next }
        { print }
    ' "$original" > "$local_data/applications/org.kde.dolphin.desktop"
    chmod 0644 "$local_data/applications/org.kde.dolphin.desktop"
fi
install -m 0644 "$source_dir/layout.js" "$tools/desktop-style.js"
install -m 0644 "$source_dir/apply.sh" "$tools/desktop-style.sh"
