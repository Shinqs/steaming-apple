#!/bin/sh
# Select Unturned's Vulkan renderer through the guest's opt-in Venus driver.

[ "$#" -gt 0 ] || exit 64
[ "${STEAM_COMPAT_APP_ID:-${SteamAppId:-}}" = 304930 ] &&
    [ "${HOME:-}" = /home/steamos ] || exec "$@"

assets="$HOME/.cache/steaming-apple/terraria-venus"
icd="$assets/share/vulkan/icd.d/virtio_icd.aarch64.json"
shim="$assets/probe-align-glibc.so"
[ -r "$icd" ] && [ -r "$assets/lib/libvulkan_virtio.so" ] && [ -r "$shim" ] || exec "$@"

settings="$HOME/.config/steaming-apple"
cap_helper="${0%/*}/allow-75.py"
if [ -f "$settings/unturned-limit-75" ] && [ -r "$cap_helper" ] &&
    /usr/bin/python3 -B "$cap_helper" "$HOME" "$@"; then
    set -- "$@" -FrameRateLimit=75
    printf '%s\n' 'STEAMING_UNTURNED_FRAME_RATE_LIMIT_ARG=75'
fi

export PRESSURE_VESSEL_FILESYSTEMS_RO="$assets${PRESSURE_VESSEL_FILESYSTEMS_RO:+:$PRESSURE_VESSEL_FILESYSTEMS_RO}"
export VK_DRIVER_FILES="$icd"
export VK_ICD_FILENAMES="$icd"
export LD_PRELOAD="$shim${LD_PRELOAD:+:$LD_PRELOAD}"
export PROTON_USE_ARM64=1
# Unturned renders directly with Vulkan. WineD3D keeps auxiliary Direct3D
# initialization from starting a second Vulkan backend through DXVK.
export PROTON_USE_WINED3D=1
if [ -f "$HOME/.config/steaming-apple/unturned-fps" ] && [ -r /usr/lib/libMangoHud.so ]; then
    export MANGOHUD=1
    export MANGOHUD_CONFIG="${MANGOHUD_CONFIG:-legacy_layout=0,fps,frametime,frame_timing,fps_limit=0,position=top-right,font_size=26}"
fi
exec "$@" -force-vulkan
