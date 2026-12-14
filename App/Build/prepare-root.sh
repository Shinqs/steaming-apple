# Sourced by steaming-init after mounting and identifying the SteamOS recovery root.
[ "$root_device" = /dev/vda3 ] || fail "unexpected SteamOS recovery device"
[ "$(bb cat /sys/class/block/vda/ro)" = 1 ] || fail "SteamOS recovery disk is not read-only"
bb awk -v lower="$lower" '
    $1 == "/dev/vda3" && $2 == lower && $3 == "btrfs" && $4 ~ /^ro(,|$)/ { found = 1 }
    END { exit !found }
' /proc/mounts || fail "SteamOS recovery root is not mounted read-only"

[ "$(bb cat /sys/class/block/vdb/size)" = 25165824 ] &&
    [ "$(bb cat /sys/class/block/vdb/ro)" = 0 ] || fail "unexpected root preparation disk"
"$modprobe" ext4 || fail "ext4 module"

# The recovery tree supplies the GNU tools and Python. The tool environment is temporary.
bb mount -t overlay -o "lowerdir=$lower,upperdir=/run/steaming/upper,workdir=/run/steaming/work" overlay /newroot || fail "root preparation tools"
bb mkdir -p /newroot/dev /newroot/mnt/source /newroot/mnt/destination || fail "root preparation mount points"
bb mount -o bind /dev /newroot/dev || fail "expose root preparation devices"
metadata=$(bb chroot /newroot /usr/bin/blkid -p -o export /dev/vdb) || fail "probe root preparation disk"
printf '%s\n' "$metadata" | bb grep -qx 'TYPE=ext4' &&
    printf '%s\n' "$metadata" | bb grep -qx 'LABEL=STEAMROOTLAB' &&
    ! printf '%s\n' "$metadata" | bb grep -q '^PTTYPE=' || fail "unrecognized root preparation disk"
bb mount -o bind "$lower" /newroot/mnt/source || fail "expose recovery root"
target=/newroot/mnt/destination
bb mount -t ext4 -o nodev,nosuid /dev/vdb "$target" || fail "mount root preparation disk"
[ "$(bb ls -A "$target")" = lost+found ] &&
    [ ! -L "$target/lost+found" ] &&
    bb rmdir "$target/lost+found" || fail "root preparation disk is not empty"
bb cp /steaming-verify-root.py /newroot/mnt/.steaming-verify-root.py || fail "prepare root verifier"

log "STEAMOS_ROOT_COPY_STARTED"
bb chroot /newroot /usr/bin/bash -c '
    set -euo pipefail
    /usr/bin/tar --create --file=- --format=pax --sparse --one-file-system \
        --numeric-owner --acls --xattrs --xattrs-include="*" --xattrs-exclude=btrfs.compression \
        --selinux --directory=/mnt/source . |
    /usr/bin/tar --extract --file=- --numeric-owner --same-owner --same-permissions \
        --acls --xattrs --xattrs-include="*" --selinux --directory=/mnt/destination
    /usr/bin/python3 /mnt/.steaming-verify-root.py /mnt/source /mnt/destination
' || fail "ext4 root copy or verification"
bb sync || fail "flush prepared ext4 root"
bb umount "$target" || fail "unmount prepared ext4 root"
bb umount /newroot/mnt/source || fail "unmount copy source"
bb umount /newroot/dev || fail "unmount copy devices"
bb umount /newroot || fail "unmount copy tools"
log "STEAMOS_ROOT_PREPARED"
bb poweroff -f
exec "$busybox" sleep 86400
