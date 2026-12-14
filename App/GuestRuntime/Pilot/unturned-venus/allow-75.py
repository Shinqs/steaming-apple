#!/usr/bin/python3
"""Check the opt-in and defer to a saved native Unturned frame limit."""

import json
import os
from pathlib import Path
import stat
import sys

MAX_GRAPHICS_BYTES = 64 * 1024


def read_regular(path, max_bytes, *, private=False):
    descriptor = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
    with os.fdopen(descriptor, "rb") as file:
        info = os.fstat(file.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or info.st_size > max_bytes
                or (private and (info.st_nlink != 1 or stat.S_IMODE(info.st_mode) != 0o600))):
            raise ValueError("Unexpected configuration file")
        data = file.read(max_bytes + 1)
        if len(data) > max_bytes:
            raise ValueError("Configuration file exceeded the read limit")
        return data


def unique_object(pairs):
    values = dict(pairs)
    if len(values) != len(pairs):
        raise ValueError("Ambiguous graphics preferences")
    return values


def native_uncapped(home):
    userdata = home / ".local/share/Steam/userdata"
    if userdata.resolve() != userdata:
        return False
    try:
        accounts = tuple(userdata.iterdir())
    except FileNotFoundError:
        return True
    for account in accounts:
        if not (account.name.isascii() and account.name.isdecimal()):
            continue
        if account.is_symlink():
            return False
        if not account.is_dir():
            continue
        remote = account / "304930/remote"
        for folder in (remote, remote / "Settings", remote / "Cloud"):
            if folder.resolve() != folder:
                return False
            for name in ("Graphics.json", "graphics.json"):
                try:
                    data = read_regular(folder / name, MAX_GRAPHICS_BYTES)
                except FileNotFoundError:
                    continue
                graphics = json.loads(data, object_pairs_hook=unique_object)
                if (not isinstance(graphics, dict) or graphics.get("UseTargetFrameRate") is not False
                        or graphics.get("IsVSyncEnabled", False) is not False):
                    return False
    return True


def allow_75(home, arguments):
    if any(arg.partition("=")[0].casefold() in ("-frameratelimit", "--frameratelimit") for arg in arguments):
        return False
    try:
        marker = home / ".config/steaming-apple/unturned-limit-75"
        return (marker.parent.resolve() == marker.parent
                and read_regular(marker, 3, private=True) == b"75\n"
                and native_uncapped(home))
    except (OSError, ValueError, RuntimeError):
        return False


if __name__ == "__main__":
    sys.exit(0 if len(sys.argv) >= 3 and allow_75(Path(sys.argv[1]), sys.argv[2:]) else 1)
