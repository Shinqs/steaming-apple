#!/bin/bash
set -euo pipefail

project=$(cd "$(dirname "$0")/../.." && pwd)
app="$project/App"
with_guest_runtime=false
pilot_profile=''
if [[ ${1:-} == --with-guest-runtime ]]; then
    with_guest_runtime=true
    shift
fi
if "$with_guest_runtime" && [[ ${1:-} == --pilot-profile && $# -ge 2 ]]; then
    pilot_profile=$(cd "$2" && pwd -P)
    case "$pilot_profile" in
        "$project"/Local/GuestRuntime/Pilot/pilot.*) ;;
        *) printf 'Der Pilot-Datenträger muss im privaten Projektordner liegen.\n' >&2; exit 2 ;;
    esac
    if [[ ! -f "$pilot_profile/manifest.json" || ! -f "$pilot_profile/VM.lock" ]]; then
        printf 'Der Pilot-Datenträger ist unvollständig.\n' >&2
        exit 2
    fi
    shift 2
fi
if [[ $# -gt 1 || ${1:-} == --* ]]; then
    printf 'Aufruf: %s [--with-guest-runtime [--pilot-profile Ordner]] [Ziel.app]\n' "$0" >&2
    exit 2
fi
destination=${1:-"$project/Steaming Apple.app"}
if [[ -e "$destination" || -L "$destination" ]]; then
    printf 'Ziel existiert bereits: %s\n' "$destination" >&2
    exit 1
fi

mkdir -p "$project/Local"
work=$(mktemp -d "$project/Local/.build.XXXXXX")
cleanup() { rm -rf "$work"; }
trap cleanup EXIT
bundle="$work/Steaming Apple.app"
export CLANG_MODULE_CACHE_PATH="$work/module-cache"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"

xcrun swiftc -disable-sandbox -O -target arm64-apple-macos14.0 \
    -framework Virtualization -framework MetalKit -framework AVFAudio "$app"/Sources/*.swift "$app"/Sources/Display/*.swift \
    -o "$bundle/Contents/MacOS/SteamingApple"
xcrun swift "$app/Build/Icon.swift" "$bundle/Contents/Resources/SteamingApple.icns"
install -m 644 "$app/Build/LaunchBackground.jpg" "$bundle/Contents/Resources/LaunchBackground.jpg"
install -m 644 "$app/Build/Info.plist" "$bundle/Contents/Info.plist"
if [[ -n "$pilot_profile" ]]; then
    plutil -insert SteamingApplePilotPath -string "$pilot_profile" "$bundle/Contents/Info.plist"
    plutil -replace CFBundleIdentifier -string local.steamingapple.pilot "$bundle/Contents/Info.plist"
fi
install -m 644 "$project/Local/Boot/steaming-init.sh" "$bundle/Contents/Resources/steaming-init.sh"
for resource in desktop-profile.sh prepare-root.sh verify-root.py root.extents; do
    install -m 644 "$app/Build/$resource" "$bundle/Contents/Resources/$resource"
done
for resource in steaming-software-gl.tar.gz Mesa-LICENSES.txt; do
    install -m 644 "$project/Local/GLX/Runtime/$resource" "$bundle/Contents/Resources/$resource"
done
if "$with_guest_runtime"; then
    runtime="$work/guest-runtime"
    "$app/GuestRuntime/build.sh" "$runtime" >&2
    mv "$runtime/Contents/MacOS/SteamingAppleGuest" "$bundle/Contents/MacOS/"
    mv "$runtime/Contents/Frameworks" "$bundle/Contents/"
    mv "$runtime/Contents/Resources/GuestRuntime" "$bundle/Contents/Resources/"

    network="$project/Local/GPUPresent/SteamSession/Network"
    proxy="$network/Build/proxy-v0.9.1/gvproxy"
    dependencies="$bundle/Contents/Resources/GuestRuntime/Dependencies"
    /usr/bin/python3 - "$network/run-vfkit.py" "$proxy" <<'PYTHON'
from pathlib import Path
import runpy
import sys

runpy.run_path(sys.argv[1])["verify_proxy"](Path(sys.argv[2]).resolve(strict=True))
PYTHON
    install -m 755 "$proxy" "$bundle/Contents/MacOS/gvproxy"
    install -m 644 "$(dirname "$proxy")/manifest.json" "$dependencies/gvproxy-manifest.json"

    # The pinned gvproxy LICENSE is byte-for-byte the same Apache 2.0 text.
    gvproxy_license_sha256=cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30
    install -m 644 "$dependencies/libkrun-LICENSE" "$dependencies/gvproxy-LICENSE"
    (
        cd "$dependencies"
        printf '%s  gvproxy-LICENSE\n' "$gvproxy_license_sha256" | shasum -a 256 -c - >&2
    )
    cat >> "$dependencies/Origins.txt" <<'ORIGIN'
gvproxy v0.9.1: https://github.com/containers/gvisor-tap-vsock/releases/tag/v0.9.1
gvproxy license: https://github.com/containers/gvisor-tap-vsock/blob/e161590892af8049457a588201bead5788f604fc/LICENSE
ORIGIN
    (
        cd "$bundle"
        shasum -a 256 Contents/MacOS/gvproxy >> "$dependencies/worker-package.sha256"
        shasum -a 256 -c "$dependencies/worker-package.sha256" >&2
    )
fi
codesign --force --sign - --timestamp=none --entitlements "$app/Build/Virtualization.entitlements" "$bundle"
codesign --verify --deep --strict "$bundle"
if "$with_guest_runtime"; then
    (
        cd /
        env -i PATH=/usr/bin:/bin "$bundle/Contents/MacOS/SteamingAppleGuest" --check-runtime >&2
    )
fi
mkdir -p "$(dirname "$destination")"
mv "$bundle" "$destination"
printf '%s\n' "$destination"
