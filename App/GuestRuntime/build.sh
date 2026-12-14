#!/bin/bash
set -euo pipefail
umask 022

if [[ $# != 1 ]]; then
    printf 'Usage: %s NEW_WORKER_PACKAGE\n' "$0" >&2
    exit 2
fi

here=$(cd "$(dirname "$0")" && pwd -P)
gpu="$here/../../Local/GPU"
runtime="$gpu/runtime-1.19.8"
venus="$here/Venus"
patched_runtime="$gpu/runtime-1.19.8-venus-vsock-fixed/libkrun.1.dylib"
parent=$(cd "$(dirname "$1")" && pwd -P)
destination="$parent/$(basename "$1")"
if [[ -e "$destination" || -L "$destination" ]]; then
    printf 'Worker destination already exists: %s\n' "$destination" >&2
    exit 1
fi
if [[ ! -f "$patched_runtime" ]]; then
    printf 'Missing pinned Venus runtime: %s\nSee %s for staging and source provenance.\n' \
        "$patched_runtime" "$venus/README.md" >&2
    exit 1
fi
if ! (cd "$gpu" && shasum -a 256 -c "$venus/patched-runtime.sha256"); then
    printf 'Pinned Venus runtime failed its SHA-256 check: %s\n' "$patched_runtime" >&2
    exit 1
fi
read -r patched_sha256 _ < "$venus/patched-runtime.sha256"

stage=$(mktemp -d "$parent/.guest-worker.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
frameworks="$stage/Contents/Frameworks"
executable="$stage/Contents/MacOS/SteamingAppleGuest"
dependencies="$stage/Contents/Resources/GuestRuntime/Dependencies"
mkdir -p "$frameworks" "$(dirname "$executable")" "$dependencies"

# Keep the original relocated Homebrew inputs independently pinned. The
# corrected libkrun binary has a separate pin and signed package entry.
cat > "$dependencies/local-runtime.sha256" <<'PINS'
08f0057cf56cadf1fe263cbd75f058509f414b62d3a5e8cc01f3eb6d7f4f6aab  runtime-1.19.8/libkrun.1.dylib
92984a49a252522b58a858725cc305e2fb124cd461ce323ce81860ad4e3b261c  runtime-1.19.8/libkrunfw.5.dylib
4038c63a77f0dbad79591e7af7f7bb99ad0230ef139f7986e439deb8d8d190f4  runtime-1.19.8/libMoltenVK.dylib
ba1844e3b16c753dc4ca404b8d444510dd23b6773b08617577594b80ac69fc34  runtime-1.19.8/libepoxy.0.dylib
ff292fc436503f12b2b9149531fbeabea8efef21388afd867586c8888d49210e  libkrun.h
PINS
(
    cd "$gpu"
    shasum -a 256 -c "$dependencies/local-runtime.sha256"
)
cat > "$dependencies/Origins.txt" <<'ORIGINS'
The worker uses firmware, MoltenVK and libepoxy from the pinned Homebrew arm64
Tahoe packages in Local/GPU/runtime-1.19.8, with Mach-O search paths adapted for
the app. See homebrew-bottles.sha256 for the upstream bottle hashes.
libkrun 1.19.8: https://github.com/containers/libkrun/tree/v1.19.8
libkrunfw 5.6.4: https://github.com/containers/libkrunfw/tree/v5.6.4
MoltenVK 1.4.2: https://github.com/KhronosGroup/MoltenVK/tree/v1.4.2
libepoxy 1.5.10: https://github.com/anholt/libepoxy/tree/1.5.10
ORIGINS
cat "$venus/Origins.txt" >> "$dependencies/Origins.txt"
for asset in patched-runtime.sha256 display-vsock-send-buffer.patch fixed-frame-dax.patch \
    virglrenderer-COPYING virglrenderer-COPYRIGHT rutabaga_gfx-LICENSE; do
    install -m 644 "$venus/$asset" "$dependencies/$asset"
done
for manifest in homebrew-bottles.sha256 libkrun-source.sha256 libkrun-headers.sha256; do
    install -m 644 "$gpu/Dependencies/$manifest" "$dependencies/$manifest"
done
for license in libkrun-LICENSE libkrunfw-LICENSE-GPL-2.0-only libkrunfw-LICENSE-LGPL-2.1-only \
    MoltenVK-LICENSE libepoxy-COPYING; do
    install -m 644 "$gpu/Dependencies/$license" "$dependencies/$license"
done

install -m 755 "$patched_runtime" "$frameworks/libkrun.1.dylib"
staged_sha256=$(shasum -a 256 "$frameworks/libkrun.1.dylib")
if [[ ${staged_sha256%% *} != "$patched_sha256" ]]; then
    printf 'Staged Venus runtime differs from its pinned SHA-256.\n' >&2
    exit 1
fi
codesign --verify --strict "$frameworks/libkrun.1.dylib"
for library in libkrunfw.5.dylib libMoltenVK.dylib libepoxy.0.dylib; do
    install -m 755 "$runtime/$library" "$frameworks/$library"
    codesign --force --sign - --timestamp=none "$frameworks/$library"
    codesign --verify --strict "$frameworks/$library"
done
xcrun clang -std=c11 -D_DARWIN_C_SOURCE -Wall -Wextra -Werror -O2 -arch arm64 \
    -I "$gpu" "$here/worker.c" "$frameworks/libkrun.1.dylib" \
    '-Wl,-rpath,@executable_path/../Frameworks' -o "$executable"
codesign --force --sign - --timestamp=none --entitlements "$gpu/local-hypervisor.plist" "$executable"
codesign --verify --strict "$executable"
(
    cd /
    env -i PATH=/usr/bin:/bin "$executable" --check-runtime
)
(
    cd "$stage"
    shasum -a 256 Contents/MacOS/SteamingAppleGuest Contents/Frameworks/*.dylib \
        > "$dependencies/worker-package.sha256"
)

# Publish atomically and reject a destination created by another builder.
/usr/bin/python3 - "$stage" "$destination" <<'PYTHON'
import ctypes
import os
import sys

rename = ctypes.CDLL(None, use_errno=True).renamex_np
rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
rename_exclusive = 0x00000004  # Darwin RENAME_EXCL
if rename(os.fsencode(sys.argv[1]), os.fsencode(sys.argv[2]), rename_exclusive) != 0:
    raise SystemExit(f"Could not publish guest worker: {os.strerror(ctypes.get_errno())}")
PYTHON
printf '%s\n' "$destination"
