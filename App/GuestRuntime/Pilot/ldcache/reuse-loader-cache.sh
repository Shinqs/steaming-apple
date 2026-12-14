#!/bin/sh
# Invoked in the native SteamOS root by the stock ldconfig.service.
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
assets=/run/steaming-lab/alpine/pilot-assets/ldcache
cache=/etc/ld.so.cache
expected_cache=fd55d78ef29f7cab0454fcc8d445412d3dd6c84af292ba52c4aac12d8a968c87

same_loader_paths() {
    [ "$(cat /sys/block/vda/ro)" = 1 ] &&
        [ "$(blkid -p -s UUID -o value /dev/vda)" = a588bfb2-eefc-49a2-bae3-93c21c97d772 ] &&
        [ "$(readlink /lib)" = usr/lib ] && [ "$(readlink /sbin)" = usr/bin ] &&
        [ ! -e /lib64 ] && [ ! -L /lib64 ] &&
        [ ! -e /etc/ld.so.preload ] && [ ! -L /etc/ld.so.preload ] &&
        [ -d /etc/ld.so.conf.d ] && [ ! -L /etc/ld.so.conf.d ] &&
        [ -f /etc/ld.so.conf ] && [ ! -L /etc/ld.so.conf ] &&
        [ -f /etc/ld.so.conf.d/perf.conf ] && [ ! -L /etc/ld.so.conf.d/perf.conf ] || return 1
    set -- /etc/ld.so.conf.d/*.conf
    [ "$#" -eq 1 ] && [ "$1" = /etc/ld.so.conf.d/perf.conf ] || return 1
    awk '$5 ~ /^\/(usr|lib|lib64|sbin)(\/|$)/ || $5 ~ /^\/etc\// { extra=1 } END { exit extra }' /proc/self/mountinfo &&
        sha256sum -c --status "$assets/loader.sha256"
}

if [ -f "$cache" ] && [ ! -L "$cache" ] &&
    printf '%s  %s\n' "$expected_cache" "$cache" | sha256sum -c --status &&
    same_loader_paths; then
    printf '%s\n' 'STEAMOS_LDCACHE=vendor_reused'
    exit 0
fi
printf '%s\n' 'STEAMOS_LDCACHE=vendor_rebuild'
exec /sbin/ldconfig -X
