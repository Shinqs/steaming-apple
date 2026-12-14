#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root
umask 077
[ ! -c /dev/console ] || exec >/dev/console 2>&1

fail() {
    printf 'STEAMOS_BOOT_FAILURE %s\n' "$*"
    sync
    if [ "$$" = 1 ]; then /bin/busybox poweroff -f; fi
    exit 1
}

boot_stage() {
    if { read -r boot_uptime ignored < "$2"; } 2>/dev/null; then
        printf 'STEAMOS_BOOT_STAGE=%s uptime_s=%s\n' "$1" "$boot_uptime"
    fi
}

root_type=$(awk '$5 == "/" { for (i=7; i<=NF; i++) if ($i == "-") print $(i+1) }' /proc/self/mountinfo | tail -1)
[ "$$" = 1 ] || fail 'the bootstrap is not PID 1'
[ "${STEAM_SESSION_NETWORK:-}" = vfkit ] || fail 'unexpected boot environment'
boot_stage bootstrap /proc/uptime
[ -f /pilot-assets/display-profiles.sh ] && [ ! -L /pilot-assets/display-profiles.sh ] ||
    fail 'missing display profiles'
. /pilot-assets/display-profiles.sh
select_display_profile "${STEAMINGAPPLE_DISPLAY_MODE-standard}" || fail 'invalid SteamOS display profile'
compact_heartbeat=${STEAMINGAPPLE_COMPACT_DISPLAY_HEARTBEAT-0}
case "$compact_heartbeat:$display_mode" in
    0:*|1:uhd) ;;
    1:*)
        compact_capability=/pilot-assets/compact-display-all-modes
        [ -f "$compact_capability" ] && [ ! -L "$compact_capability" ] &&
            printf 'SAT1\n' | cmp -s - "$compact_capability" || fail 'missing SteamOS compact display capability'
        ;;
    *) fail 'invalid SteamOS compact heartbeat setting' ;;
esac
damage_rectangles=${STEAMINGAPPLE_DISPLAY_DAMAGE_RECTANGLES-0}
case "$damage_rectangles:$compact_heartbeat:$display_mode" in
    0:*:*) ;;
    1:1:*)
        damage_capability=/pilot-assets/display-damage-rectangles
        [ -f "$damage_capability" ] && [ ! -L "$damage_capability" ] &&
            printf 'SAG3\n' | cmp -s - "$damage_capability" || fail 'missing SteamOS damage rectangle capability'
        ;;
    *) fail 'invalid SteamOS damage rectangle setting' ;;
esac
start_view=${STEAMINGAPPLE_START_VIEW-desktop}
case "$start_view" in
    desktop) ;;
    gaming)
        view_capability=/pilot-assets/steam-start-view
        [ -f /pilot-assets/start-steam ] && [ -f "$view_capability" ] && [ ! -L "$view_capability" ] &&
            printf 'SAS2\n' | cmp -s - "$view_capability" || fail 'missing Steam start view capability'
        ;;
    *) fail 'invalid Steam start view' ;;
esac
case "${STEAM_SESSION_HOME_MODE:-}" in
    persistent-pilot) home_read_only=0 ;;
    bounded-warm-home) home_read_only=1 ;;
    *) fail 'unexpected Home mode' ;;
esac
[ "$(cat /sys/block/vda/serial)" = steamos-inspect ] && [ "$(cat /sys/block/vda/ro)" = 1 ] ||
    fail 'missing read-only SteamOS system disk'
[ "$(cat /sys/block/vdb/serial)" = steamos-pilot-home ] && [ "$(cat /sys/block/vdb/ro)" = "$home_read_only" ] &&
    [ ! -e /sys/block/vdc ] || fail 'missing direct synthetic Home disk'
[ -e /sys/class/net/eth0 ] || fail 'missing vfkit network device'

mount --make-rprivate / || fail 'make mount tree private'
state=/stage-steamos
new=/newroot
mkdir -p "$state" "$new" || fail 'create stage directories'
mount -t tmpfs -o mode=0755,size=768M tmpfs "$state" || fail 'mount temporary overlay storage'
mkdir -p "$state/lower" "$state/upper" "$state/work" || fail 'create overlay directories'
boot_stage os_mount_begin /proc/uptime
mount -t ext4 -o ro,noload /dev/vda "$state/lower" || fail 'mount SteamOS root'
boot_stage os_mount_end /proc/uptime
chmod "$(stat -c %a "$state/lower")" "$state/upper" || fail 'preserve root permissions'
mount -t overlay -o "lowerdir=$state/lower,upperdir=$state/upper,workdir=$state/work" overlay "$new" ||
    fail 'mount temporary root overlay'
[ -x "$new/usr/lib/systemd/systemd" ] && grep -Eq '^ID=(steamos|"steamos")$' "$new/usr/lib/os-release" ||
    fail 'verify native SteamOS root'

for directory in dev proc sys run home var etc/steaming-lab etc/systemd/system; do
    [ ! -L "$new/$directory" ] || fail "unexpected SteamOS directory link: $directory"
    mkdir -p "$new/$directory" || fail "mkdir $directory"
done
mount -t tmpfs -o mode=0755,size=128M tmpfs "$new/run" || fail 'mount guest runtime'
# Read the padded ext4 label before allowing a writable mount.
label=$(dd if=/dev/vdb bs=1 skip=1144 count=16 2>/dev/null | tr -d '\000')
[ "$label" = STASYNTHHOME ] || fail 'unexpected synthetic Home label'
# ext4 records filesystem errors in bit 1 of s_state at superblock offset 58.
home_state=$(/bin/busybox od -An -j 1082 -N 1 -tu1 /dev/vdb | tr -d '[:space:]')
case "$home_state" in
    ''|*[!0-9]*) fail 'read SteamOS Home filesystem state' ;;
esac
[ $((home_state & 2)) -eq 0 ] || fail 'SteamOS Home requires an offline ext4 check'
if [ "$home_read_only" = 1 ]; then
    lower="$state/home-lower"
    writes="$state/home-writes"
    mkdir -p "$lower" "$writes" || fail 'create bounded Home mount points'
    mount -t ext4 -o ro,noload,nodev,nosuid /dev/vdb "$lower" || fail 'mount read-only warmed Home'
    mount -t tmpfs -o mode=0755,size=512M tmpfs "$writes" || fail 'mount bounded Home writes'
    mkdir -p "$writes/upper" "$writes/work" || fail 'create Home overlay directories'
    chmod "$(stat -c %a "$lower")" "$writes/upper" || fail 'preserve Home mount permissions'
    mount -t overlay -o "nodev,nosuid,lowerdir=$lower,upperdir=$writes/upper,workdir=$writes/work" \
        overlay "$new/home" || fail 'mount bounded warm Home overlay'
    printf '%s\n' 'STEAMINGAPPLE_PILOT_HOME_OVERLAY_MIB=512'
else
    boot_stage home_mount_begin /proc/uptime
    mount -t ext4 -o nodev,nosuid /dev/vdb "$new/home" || fail 'mount direct persistent Home'
    boot_stage home_mount_end /proc/uptime
fi
boot_stage disks_mounted /proc/uptime

lab="$new/run/steaming-lab"
mkdir -p "$lab/alpine" && chmod 0755 "$lab" || fail 'create guest tools directory'
mount -o bind / "$lab/alpine" && mount -o remount,bind,ro "$lab/alpine" || fail 'mount Alpine tools read-only'
mount -o bind "$new/etc" "$new/etc" || fail 'preserve temporary etc'
printf '%s\n' '# Pilot disks are mounted by the bootstrap.' > "$new/etc/fstab.stage" &&
    mv -f "$new/etc/fstab.stage" "$new/etc/fstab" || fail 'install temporary fstab'
# Use the Home mount already visible in the kernel. The vendor unit pulls in a
# physical SteamOS partition that's absent in this VM, even with an empty fstab.
vendor_home_mount="$new/usr/lib/systemd/system/home.mount"
if grep -Fxq 'What=/dev/disk/by-partsets/shared/home' "$vendor_home_mount" 2>/dev/null; then
    rm -f "$vendor_home_mount" || fail 'isolate the physical SteamOS Home unit'
fi
for unit in systemd-repart.service rauc.service NetworkManager-wait-online.service systemd-networkd.service systemd-networkd-wait-online.service softapmanager.service; do
    ln -snf /dev/null "$new/etc/systemd/system/$unit" || fail "mask guest unit $unit"
done
if [ "$start_view" = gaming ]; then
    # Expose the VM's real Ethernet lease to Steam's setup through NetworkManager.
    nm_config="$new/etc/NetworkManager/conf.d"
    [ ! -L "$new/etc/NetworkManager" ] && [ ! -L "$nm_config" ] && mkdir -p "$nm_config" &&
        (set -C; printf '%s\n' '[main]' 'dns=default' 'rc-manager=file' > "$nm_config/90-steaming-apple-wired.conf") ||
        fail 'configure pilot NetworkManager'
else
    ln -snf /dev/null "$new/etc/systemd/system/NetworkManager.service" || fail 'mask guest NetworkManager'
fi

# This SteamOS build loads hardware-specific audio components which fail in the VM.
wp_dir="$new/etc/wireplumber/wireplumber.conf.d"
if grep -Fxq 'BUILD_ID=20261201.6121205' "$new/usr/lib/os-release" &&
    [ -f "$wp_dir/70-spatial-node-config.conf" ] && [ ! -L "$new/etc/wireplumber" ] && [ ! -L "$wp_dir" ]; then
    wp_config="$wp_dir/99-steaming-apple-audio.conf"
    (set -C; printf '%s\n' 'wireplumber.profiles = { main = { "steamos.spatial-node-config" = disabled "steamos.microphone-tracker" = disabled } }' > "$wp_config") &&
        chmod 0644 "$wp_config" || fail 'configure pilot WirePlumber profile'
fi

# SteamOS offloads /var/lib/systemd/coredump to Home. Keep crash records in the journal
# without spooling full process images into the host-backed virtual disk.
dump_config="$new/etc/systemd/coredump.conf.d"
[ ! -L "$dump_config" ] && mkdir -p "$dump_config" || fail 'create temporary crash configuration'
printf '%s\n' '[Coredump]' 'Storage=none' 'ProcessSizeMax=0' > "$dump_config/90-steaming-apple.conf" &&
    chmod 0644 "$dump_config/90-steaming-apple.conf" || fail 'limit guest crash storage'
# The SteamOS crash upload hook can hold a failed process in the kernel while it copies
# the dump. Use the guest's systemd handler above so the process can exit and restart.
sysctl_config="$new/etc/sysctl.d"
[ ! -L "$sysctl_config" ] && mkdir -p "$sysctl_config" || fail 'create temporary kernel configuration'
ln -snf /dev/null "$sysctl_config/60-crash-hook.conf" || fail 'select systemd guest crash handler'

tools="$new/etc/steaming-lab"
chmod 0755 "$tools" || fail 'permit unprivileged session tools'
display_record=$(mktemp "$tools/display-mode.XXXXXXXX") || fail 'create display profile state'
[ ! -L "$tools/display-mode" ] && [ ! -d "$tools/display-mode" ] &&
    printf '%s\n' "$display_mode" > "$display_record" && chmod 0444 "$display_record" &&
    mv -f "$display_record" "$tools/display-mode" || fail 'install display profile state'
if [ "$compact_heartbeat" = 1 ]; then
    (set -C; : > "$tools/compact-display-heartbeat") || fail 'enable compact display heartbeat'
fi
if [ "$damage_rectangles" = 1 ]; then
    (set -C; : > "$tools/display-damage-rectangles") || fail 'enable display damage rectangles'
fi
if [ "$start_view" = gaming ]; then
    (set -C; : > "$tools/steam-gaming-view") || fail 'enable Steam Gaming start view'
    cp /pilot-assets/virtual_desktop_input.py "$tools/virtual_desktop_input.py" &&
        chmod 0644 "$tools/virtual_desktop_input.py" || fail 'install Steam Gaming input support'
fi
if [ "$home_read_only" = 1 ]; then
    : > "$tools/bounded-home-overlay" || fail 'signal bounded Home to the session'
fi
for file in display-profiles.sh pilot-session.sh pilot-session.py observe_plasma.py live-session.sh live-display.lua shm-capture.lua pointer-receiver.py virtual_gamepad.py vfkit-dhcp.py marker; do
    cp "/pilot-assets/$file" "$tools/$file" && chmod 0644 "$tools/$file" || fail "install $file"
done
if [ "${STEAMINGAPPLE_SHARED_FRAME:-}" = 1 ]; then
    enable_shared_frames() {
        [ "$display_mode" = sharp ] && [ "$damage_rectangles" = 1 ] || return 1
        shared_capability=/pilot-assets/display-sharp-shared
        [ -f "$shared_capability" ] && [ ! -L "$shared_capability" ] &&
            printf 'SAF5\n' | cmp -s - "$shared_capability" || return 1
        for shared_helper in frame-share.lua libsteaming-shared-frame.so; do
            [ -f "/pilot-assets/$shared_helper" ] && [ ! -L "/pilot-assets/$shared_helper" ] &&
                cp "/pilot-assets/$shared_helper" "$tools/$shared_helper" &&
                chmod 0444 "$tools/$shared_helper" || return 1
        done
        shared_mount="$new/run/steaming-frame-share"
        mkdir -m 0755 "$shared_mount" || return 1
        # systemd starts a fresh service environment. Only expose the capability
        # to the unprivileged display process once the optional mount succeeds.
        shared_record=$(mktemp "$tools/shared-display.XXXXXXXX") || return 1
        if printf 'SAF5\n' > "$shared_record" && chmod 0444 "$shared_record" &&
            mount -t virtiofs -o dax=always steaming_probe "$shared_mount"; then
            if mv -f "$shared_record" "$tools/display-sharp-shared"; then return 0; fi
            /bin/busybox umount "$shared_mount" || :
        fi
        rm -f "$shared_record"
        return 1
    }
    if enable_shared_frames; then
        printf '%s\n' 'STEAMINGAPPLE_SHARED_FRAME_MOUNT=ready'
    else
        printf '%s\n' 'STEAMINGAPPLE_SHARED_FRAME_MOUNT=raw_fallback'
    fi
fi
if [ -f /pilot-assets/relative-mouse ] && [ ! -L /pilot-assets/relative-mouse ] &&
    [ "$(wc -c </pilot-assets/relative-mouse)" -eq 5 ] &&
    [ "$(cat /pilot-assets/relative-mouse)" = SAR1 ]; then
    cp /pilot-assets/relative-mouse "$tools/relative-mouse" &&
        chmod 0444 "$tools/relative-mouse" || fail 'install relative mouse transport marker'
fi
if [ -f /pilot-assets/controller-forwarding ] && [ ! -L /pilot-assets/controller-forwarding ] &&
    [ "$(cat /pilot-assets/controller-forwarding)" = SAC1 ]; then
    cp /pilot-assets/controller-forwarding "$tools/controller-forwarding" &&
        chmod 0444 "$tools/controller-forwarding" || fail 'install controller transport marker'
fi
if [ -f /pilot-assets/cursor-shape ] && [ ! -L /pilot-assets/cursor-shape ] &&
    [ "$(wc -c </pilot-assets/cursor-shape)" -eq 5 ] && [ "$(cat /pilot-assets/cursor-shape)" = SCP1 ]; then
    cp /pilot-assets/cursor_shape.py "$tools/cursor_shape.py" &&
        cp /pilot-assets/cursor-shape "$tools/cursor-shape" &&
        chmod 0444 "$tools/cursor_shape.py" "$tools/cursor-shape" || fail 'install cursor shape transport'
fi
if [ -f /pilot-assets/steam-quit-request ] && [ ! -L /pilot-assets/steam-quit-request ] &&
    [ "$(wc -c </pilot-assets/steam-quit-request)" -eq 5 ] &&
    [ "$(cat /pilot-assets/steam-quit-request)" = SQS1 ] &&
    [ -f /pilot-assets/steam_quit.py ] && [ ! -L /pilot-assets/steam_quit.py ]; then
    cp /pilot-assets/steam_quit.py "$tools/steam_quit.py" &&
        chmod 0444 "$tools/steam_quit.py" &&
        cp /pilot-assets/steam-quit-request "$tools/steam-quit-request" &&
        chmod 0444 "$tools/steam-quit-request" ||
        rm -f "$tools/steam-quit-request"
fi
if [ -d /pilot-assets/desktop-apps ]; then
    /bin/sh /pilot-assets/desktop-apps/install.sh /pilot-assets/desktop-apps "$new" || fail 'install desktop apps'
fi
if [ -f /pilot-assets/start-steam ]; then
    for file in pilot-steam.py steam_sdk.py observe_steam.py start-steam; do
        cp "/pilot-assets/$file" "$tools/$file" && chmod 0644 "$tools/$file" || fail "install $file"
    done
fi
chmod 0755 "$tools/vfkit-dhcp.py" || fail 'enable DHCP callback'
if [ -f /pilot-assets/desktop-style/install.sh ] &&
    ! /bin/sh /pilot-assets/desktop-style/install.sh /pilot-assets/desktop-style "$new"; then
    printf '%s\n' 'STEAMINGAPPLE_PILOT_DESKTOP_STYLE=installation_failed'
fi
for unit in pilot.service pilot.target; do
    cp "/pilot-assets/$unit" "$new/etc/systemd/system/$unit" &&
        chmod 0644 "$new/etc/systemd/system/$unit" || fail "install $unit"
done
grep -Eq '^[0-9a-f]{32}$' /pilot-assets/machine-id && [ "$(wc -c </pilot-assets/machine-id)" -eq 33 ] ||
    fail 'invalid fixture machine-id'
cp /pilot-assets/machine-id "$new/etc/.steaming-pilot-machine-id" &&
    chmod 0444 "$new/etc/.steaming-pilot-machine-id" &&
    mv -f "$new/etc/.steaming-pilot-machine-id" "$new/etc/machine-id" || fail 'install stable machine-id'
mkdir -p "$new/var/lib/dbus" && ln -snf /etc/machine-id "$new/var/lib/dbus/machine-id" ||
    fail 'configure D-Bus machine-id'

# Cache reuse is optional and only admitted for the proven vendor service.
ldcache_assets=/pilot-assets/ldcache
if [ -d "$ldcache_assets" ] && [ ! -L "$ldcache_assets" ] &&
    [ -f "$ldcache_assets/reuse" ] && [ ! -L "$ldcache_assets/reuse" ] &&
    printf 'SAL1\n' | cmp -s - "$ldcache_assets/reuse" &&
    [ -f "$ldcache_assets/reuse-loader-cache.sh" ] && [ ! -L "$ldcache_assets/reuse-loader-cache.sh" ] &&
    [ -f "$ldcache_assets/loader.sha256" ] && [ ! -L "$ldcache_assets/loader.sha256" ]; then
    install_ldcache_override() {
        printf '%s  %s\n' \
            2df5ebf3aa497ef27dd0f1d5c7c24bce1c674d7b9d18401ea536427444020d67 "$ldcache_assets/reuse-loader-cache.sh" \
            ecac15346a338be0ecb319b1f66be97c1b27ea9e6e3e5d436ea09a61d82572d3 "$ldcache_assets/loader.sha256" |
            sha256sum -c -s || return 1
        ldcache_unit="$new/usr/lib/systemd/system/ldconfig.service"
        [ -f "$ldcache_unit" ] && [ ! -L "$ldcache_unit" ] &&
            printf '%s  %s\n' 638d37b89c8f0d22e4102374721bb047cf30e11093f8bfa04dae6e404518918e "$ldcache_unit" |
            sha256sum -c -s || return 1
        for ldcache_override in "$new/etc/systemd/system" "$new/run/systemd/system" "$new/usr/local/lib/systemd/system"; do
            [ ! -e "$ldcache_override/ldconfig.service" ] && [ ! -L "$ldcache_override/ldconfig.service" ] ||
                return 1
        done
        for ldcache_override in "$new/etc/systemd/system" "$new/run/systemd/system" "$new/usr/local/lib/systemd/system" "$new/usr/lib/systemd/system"; do
            [ ! -e "$ldcache_override/ldconfig.service.d" ] && [ ! -L "$ldcache_override/ldconfig.service.d" ] ||
                return 1
        done
        ldcache_dropin="$new/etc/systemd/system/ldconfig.service.d"
        mkdir -m 0755 "$ldcache_dropin" || return 1
        ldcache_temporary="$ldcache_dropin/.steaming-cache.tmp"
        if printf '%s\n' '[Service]' 'ExecStart=' \
            'ExecStart=/usr/bin/sh /run/steaming-lab/alpine/pilot-assets/ldcache/reuse-loader-cache.sh' > "$ldcache_temporary" &&
            chmod 0644 "$ldcache_temporary" &&
            mv "$ldcache_temporary" "$ldcache_dropin/90-steaming-cache.conf"; then
            return 0
        fi
        rm -f "$ldcache_temporary"
        rmdir "$ldcache_dropin" || :
        return 1
    }
    install_ldcache_override || printf '%s\n' 'STEAMOS_LDCACHE=vendor_unit_unchanged'
fi

# The early virtual mounts can exhaust systemd's five-event burst. Keep the
# one-second mount monitor limit while admitting this bounded group.
export SYSTEMD_DEFAULT_MOUNT_RATE_LIMIT_BURST=32

for directory in dev proc sys; do
    mount --move "/$directory" "$new/$directory" || fail "move /$directory to SteamOS"
done
if [ "$root_type" = rootfs ] || [ "$root_type" = ramfs ] || [ "$root_type" = tmpfs ]; then
    boot_stage systemd "$new/proc/uptime"
    exec /bin/busybox switch_root "$new" /usr/lib/systemd/systemd --system --unit=pilot.target
fi
mkdir -p "$new/run/steaming-lab/oldroot" || fail 'prepare pivot point'
cd "$new" || fail 'enter new root'
/bin/busybox pivot_root . run/steaming-lab/oldroot || fail 'pivot from Alpine root'
cd / || fail 'enter native root'
/usr/bin/umount --lazy /run/steaming-lab/oldroot || fail 'detach former root mount'
boot_stage systemd /proc/uptime
exec /usr/lib/systemd/systemd --system --unit=pilot.target
