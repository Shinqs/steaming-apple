#!/bin/bash
set -euo pipefail

project=$(cd "$(dirname "$0")/../.." && pwd)
bundle=${1:-"$project/Steaming Apple.app"}
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$bundle/Contents/Info.plist")
destination=${2:-"$project/Release/Steaming Apple $version – Vorschau.zip"}
test ! -e "$destination" || { printf 'Ziel existiert bereits: %s\n' "$destination" >&2; exit 1; }
codesign --verify --deep --strict "$bundle"

mkdir -p "$project/Local" "$(dirname "$destination")"
stage=$(mktemp -d "$project/Local/.package.XXXXXX")
trap 'rm -rf "$stage"' EXIT
folder="$stage/Steaming Apple"
mkdir -p "$folder/Local/Boot"
ditto "$bundle" "$folder/Steaming Apple.app"
install -m 644 "$project/App/Build/Erste Schritte.md" "$folder/Erste Schritte.md"
for name in home.extents command-line.txt; do
    install -m 644 "$project/Local/Boot/$name" "$folder/Local/Boot/$name"
done
ditto -c -k --keepParent "$folder" "$stage/Steaming Apple.zip"
mv -n "$stage/Steaming Apple.zip" "$destination"
test ! -e "$stage/Steaming Apple.zip"
printf '%s\n' "$destination"
