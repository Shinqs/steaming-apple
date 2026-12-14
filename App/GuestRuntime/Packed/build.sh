#!/bin/sh
set -eu
umask 077

usage='Usage: build.sh OUTPUT.so [--frame-equality | --shared-frame]'
if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    printf '%s\n' "$usage" >&2
    exit 2
fi
output=$1
mode=${2-}
case "$mode" in
    '') source=packed_bgr.c ;;
    --frame-equality) source=frame_equal.c ;;
    --shared-frame) source=../Pilot/shared-frame.c ;;
    *) printf '%s\n' "$usage" >&2; exit 2 ;;
esac
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/steaming-packed-display.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT HUP INT TERM

# Each helper is one freestanding function. The ELF builder rejects relocations,
# additional allocated sections and unresolved symbols in the object.
if [ "$mode" = --shared-frame ]; then
    set -- -mno-outline-atomics
else
    set -- -fno-vectorize -fno-slp-vectorize
fi
/usr/bin/xcrun clang --target=aarch64-linux-musl -U__musl__ -march=armv8-a+simd -std=c17 -O3 \
    -ffreestanding -fno-builtin -fno-stack-protector -fvisibility=hidden -fPIC \
    "$@" -Wall -Wextra -Werror \
    -c "$here/$source" -o "$work/display.o"
/usr/bin/python3 -B "$here/package_elf.py" "$work/display.o" "$work/display.so" ${mode:+"$mode"}
/usr/bin/install -m 0644 "$work/display.so" "$output"
