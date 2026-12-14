#!/usr/bin/env python3
"""Generate the compact extent template for the empty 12 GiB SteamOS root disk."""

import argparse
import errno
import hashlib
import os
from pathlib import Path
import struct
import subprocess
import tempfile

CAPACITY = 12 * 1024**3
RECORD_SIZE = 1024**2


def write_extents(image, output):
    output.write(struct.pack("<8sQ", b"STAHOME1", CAPACITY))
    offset = 0
    while offset < CAPACITY:
        try:
            start = os.lseek(image.fileno(), offset, os.SEEK_DATA)
        except OSError as error:
            if error.errno == errno.ENXIO:
                break
            raise
        end = min(os.lseek(image.fileno(), start, os.SEEK_HOLE), CAPACITY)
        image.seek(start)
        offset = start
        while offset < end:
            contents = image.read(min(RECORD_SIZE, end - offset))
            if not contents:
                raise ValueError("unexpected end of sparse root template")
            if contents.count(0) != len(contents):
                output.write(struct.pack("<QI", offset, len(contents)))
                output.write(contents)
            offset += len(contents)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mke2fs", type=Path)
    parser.add_argument("mke2fs_conf", type=Path)
    parser.add_argument("template", type=Path)
    args = parser.parse_args()
    # The formatter receives a newly created regular file in a private directory.
    with tempfile.TemporaryDirectory(dir=args.template.parent, prefix="root-template-") as directory:
        image = Path(directory) / "empty-root.raw"
        template = Path(directory) / "root.extents"
        with image.open("xb") as file:
            file.truncate(CAPACITY)
        subprocess.run(
            [str(args.mke2fs.resolve(strict=True)), "-q", "-t", "ext4", "-b", "4096", "-L", "STEAMROOTLAB",
             "-m", "0", "-E", "nodiscard,lazy_itable_init=1,lazy_journal_init=1", str(image)],
            env={**os.environ, "MKE2FS_CONFIG": str(args.mke2fs_conf.resolve(strict=True))},
            check=True,
        )
        with image.open("rb") as source, template.open("xb") as output:
            write_extents(source, output)
        os.link(template, args.template)
    print(f"{hashlib.sha256(args.template.read_bytes()).hexdigest()}  {args.template}")


if __name__ == "__main__":
    main()
