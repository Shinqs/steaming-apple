#!/usr/bin/env python3
"""Check copy metadata and preserve Linux flags with a cross-filesystem meaning."""

import array
import fcntl
import hashlib
import os
import stat
import sys

GETFLAGS = 0x80086601
SETFLAGS = 0x40086602
PORTABLE_FLAGS = 0x000100F8  # dirsync, noatime, nodump, append, immutable, sync


def read_flags(fd):
    flags = array.array("L", [0])
    fcntl.ioctl(fd, GETFLAGS, flags)
    return flags[0]


def copy_flags(source, target):
    with_fd = os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW
    source_fd = os.open(source, with_fd)
    try:
        flags = read_flags(source_fd) & PORTABLE_FLAGS
    finally:
        os.close(source_fd)
    if flags == 0:
        return 0
    target_fd = os.open(target, with_fd)
    try:
        current = read_flags(target_fd)
        updated = (current & ~PORTABLE_FLAGS) | flags
        if updated != current:
            fcntl.ioctl(target_fd, SETFLAGS, array.array("L", [updated]))
        if read_flags(target_fd) & PORTABLE_FLAGS != flags:
            raise ValueError(f"Linux flag mismatch for {source}")
    finally:
        os.close(target_fd)
    return 1


def xattrs(path):
    return {
        name: os.getxattr(path, name, follow_symlinks=False)
        for name in os.listxattr(path, follow_symlinks=False)
    }


def verify(source, destination):
    source_links = {}
    destination_links = {}
    counts = {"entries": 0, "xattrs": 0, "capabilities": 0, "hardlinks": 0, "flags": 0, "btrfs_compression": 0}
    source_device = os.lstat(source).st_dev
    destination_device = os.lstat(destination).st_dev
    if source_device == destination_device:
        raise ValueError("source and destination must be separate filesystems")
    pending = [""]
    while pending:
        suffix = pending.pop()
        original = os.path.join(source, suffix) if suffix else source
        copied = os.path.join(destination, suffix) if suffix else destination
        left = os.lstat(original)
        right = os.lstat(copied)
        if left.st_dev != source_device or right.st_dev != destination_device:
            raise ValueError(f"unexpected nested mount at {suffix}")
        if (left.st_mode, left.st_uid, left.st_gid, left.st_mtime_ns) != (right.st_mode, right.st_uid, right.st_gid, right.st_mtime_ns):
            raise ValueError(f"mode, owner or timestamp mismatch at {suffix}: {left!r} != {right!r}")
        attrs = xattrs(original)
        counts["btrfs_compression"] += attrs.pop("btrfs.compression", None) is not None
        if attrs != xattrs(copied):
            raise ValueError(f"xattr mismatch at {suffix}")
        counts["xattrs"] += len(attrs)
        counts["capabilities"] += "security.capability" in attrs
        counts["entries"] += 1
        if stat.S_ISDIR(left.st_mode):
            children = set(os.listdir(original))
            if children != set(os.listdir(copied)):
                raise ValueError(f"directory inventory mismatch at {suffix}")
            pending.extend(os.path.join(suffix, child) for child in children)
        elif stat.S_ISLNK(left.st_mode) and os.readlink(original) != os.readlink(copied):
            raise ValueError(f"symlink mismatch at {suffix}")
        elif stat.S_ISREG(left.st_mode) and left.st_size != right.st_size:
            raise ValueError(f"file size mismatch at {suffix}")
        elif stat.S_ISCHR(left.st_mode) or stat.S_ISBLK(left.st_mode):
            if left.st_rdev != right.st_rdev:
                raise ValueError(f"device node mismatch at {suffix}")

        if not stat.S_ISDIR(left.st_mode) and (left.st_nlink != right.st_nlink or left.st_nlink > 1):
            left_inode, right_inode = left.st_ino, right.st_ino
            if (left.st_nlink != right.st_nlink or source_links.setdefault(left_inode, right_inode) != right_inode
                    or destination_links.setdefault(right_inode, left_inode) != left_inode):
                raise ValueError(f"hardlink mismatch at {suffix}")
            counts["hardlinks"] += 1
        if stat.S_ISDIR(left.st_mode) or stat.S_ISREG(left.st_mode):
            counts["flags"] += copy_flags(original, copied)
    for name in ("usr/lib/systemd/systemd", "usr/lib/steam/steam.tar.zst"):
        with open(os.path.join(source, name), "rb") as original, open(os.path.join(destination, name), "rb") as copied:
            digest = hashlib.file_digest(original, "sha256").hexdigest()
            if digest != hashlib.file_digest(copied, "sha256").hexdigest():
                raise ValueError(f"data mismatch at {name}")
            print("STEAMOS_ROOT_DATA_VERIFIED", name, digest, flush=True)
    print("STEAMOS_ROOT_METADATA_VERIFIED", *(f"{name}={count}" for name, count in counts.items()), flush=True)


if __name__ == "__main__":
    verify(*sys.argv[1:])
