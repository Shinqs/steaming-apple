#!/usr/bin/env python3
"""Create a blank, sparse ext4 test volume next to a private guest fixture."""

import argparse
import hashlib
import os
from pathlib import Path
import runpy
import stat
import struct
import tempfile

PROJECT = Path(__file__).resolve().parents[2]
BOOT = PROJECT / "Local/Boot"
TEMPLATE_SHA256 = "91e8e135a20ae4bb730ae5a831ea5e8acb7c1d8d41f240b5d65858eb53232c93"
SUPERBLOCK_SIZE = 1024
VOLUME_LABEL = slice(0x78, 0x88)
CHECKSUM_OFFSET = 0x3FC
TEMPLATE_LABEL = b"STAPPLEHOME".ljust(16, b"\0")
SYNTHETIC_LABEL = b"STASYNTHHOME".ljust(16, b"\0")


def crc32c(data):
    # Ext4 superblocks use the Castagnoli polynomial with an all-ones seed.
    crc = 0xFFFFFFFF
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ (0x82F63B78 if crc & 1 else 0)
    return crc


def read_superblock(image, offset, group):
    image.seek(offset)
    block = bytearray(image.read(SUPERBLOCK_SIZE))
    if (len(block) != SUPERBLOCK_SIZE or block[0x38:0x3A] != b"\x53\xEF"
            or block[0x175] != 1 or struct.unpack_from("<H", block, 0x5A)[0] != group
            or block[VOLUME_LABEL] != TEMPLATE_LABEL
            or struct.unpack_from("<I", block, CHECKSUM_OFFSET)[0] != crc32c(block[:CHECKSUM_OFFSET])):
        raise ValueError("Unexpected ext4 superblock in the verified template")
    return block


def superblock_offsets(primary, capacity):
    block_count = struct.unpack_from("<I", primary, 0x04)[0]
    first_block, block_shift = struct.unpack_from("<II", primary, 0x14)
    blocks_per_group = struct.unpack_from("<I", primary, 0x20)[0]
    compat, _, ro_compat = struct.unpack_from("<III", primary, 0x5C)
    if (first_block != 0 or block_shift != 2 or blocks_per_group != 32768
            or block_count * 4096 != capacity or compat & 0x200
            or (ro_compat & 0x401) != 0x401):
        raise ValueError("Unsupported ext4 layout for the synthetic template")
    group_count = (block_count + blocks_per_group - 1) // blocks_per_group
    backups = {1}
    # The template uses sparse_super, with backups at groups 1 and powers of 3, 5 and 7.
    for base in (3, 5, 7):
        group = base
        while group < group_count:
            backups.add(group)
            group *= base
    return [(0, SUPERBLOCK_SIZE)] + [(group, group * blocks_per_group * 4096) for group in sorted(backups)]


def prepare(destination):
    parent = destination.parent.resolve(strict=True)
    info = parent.stat()
    if (destination.name != "Home.raw" or parent == (PROJECT / "Local/State").resolve()
            or not stat.S_ISDIR(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o700
            or info.st_uid != os.geteuid()):
        raise ValueError("Choose a private fixture directory and a new Home.raw path")
    destination = parent / destination.name
    if os.path.lexists(destination):
        raise FileExistsError(destination)
    template = (BOOT / "home.extents").read_bytes()
    if hashlib.sha256(template).hexdigest() != TEMPLATE_SHA256:
        raise ValueError("The blank Home template does not match the pinned SHA-256")
    restore = runpy.run_path(str(BOOT / "BuildHomeTemplate.py"))["restore"]
    with tempfile.TemporaryDirectory(prefix=".synthetic-home-", dir=parent) as folder:
        checked_template = Path(folder) / "blank.extents"
        checked_template.write_bytes(template)
        staged = Path(folder) / "synthetic.raw"
        restore(checked_template, staged)
        staged.chmod(0o600)
        with staged.open("r+b") as image:
            primary = read_superblock(image, SUPERBLOCK_SIZE, 0)
            offsets = superblock_offsets(primary, staged.stat().st_size)
            for group, offset in offsets:
                block = read_superblock(image, offset, group)
                block[VOLUME_LABEL] = SYNTHETIC_LABEL
                struct.pack_into("<I", block, CHECKSUM_OFFSET, crc32c(block[:CHECKSUM_OFFSET]))
                image.seek(offset)
                image.write(block)
            image.flush()
            os.fsync(image.fileno())
        # A hard-link publication is atomic and refuses to replace an existing Home.raw.
        os.link(staged, destination)
    return destination


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    try:
        print(prepare(args.image))
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")
