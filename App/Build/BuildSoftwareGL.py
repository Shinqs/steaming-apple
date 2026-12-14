#!/usr/bin/env python3
"""Build the ARM64 software graphics payload from verified Debian Mesa packages."""

import argparse
import hashlib
import io
from pathlib import Path
import subprocess
import tarfile


VERSION = "25.0.7-2+deb13u1"
BASE = "https://deb.debian.org/debian/pool/main/m/mesa/"
NOTICES = "./usr/share/doc/mesa-libgallium/copyright"
LIB = "./usr/lib/aarch64-linux-gnu/"
PACKAGES = (
    ("libegl-mesa0", "e344e0c87657d91ebfcb059bee3a3c87ba05871e2918079c3f9393665d4472af", "libEGL_mesa.so.0"),
    ("libgbm1", "2beb8d20ca715a01b7b2352c1167c0d7097c9d8a486704a9a966f95d4077cdfc", "libgbm.so.1"),
    ("libgl1-mesa-dri", "628245ff9d8e4f11edb66c0854915018402853e0eb588343d472111f6c4fb582", "dri/libdril_dri.so"),
    ("libglx-mesa0", "18c02afcdd88f547ba66d3ae9290f93ab155381bf8d96b0127f9028374acfc64", "libGLX_mesa.so.0"),
    ("mesa-libgallium", "a27576030704ff305adaef8bd143954b281680861d5bfe21aabd7d376a939149", f"libgallium-{VERSION}.so"),
)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("packages", type=Path, help=f"Folder containing the pinned packages from {BASE}")
    parser.add_argument("output", type=Path, help="Destination directory")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    with tarfile.open(args.output / "steaming-software-gl.tar.gz", "w:gz") as runtime:
        for name, expected, library in PACKAGES:
            package = args.packages / f"{name}_{VERSION}_arm64.deb"
            if hashlib.sha256(package.read_bytes()).hexdigest() != expected:
                raise ValueError(f"Unexpected Debian package digest for {package.name}")
            compressed = subprocess.check_output(["/usr/bin/ar", "p", str(package), "data.tar.xz"])
            with tarfile.open(fileobj=io.BytesIO(compressed), mode="r:xz") as files:
                binary = files.extractfile(LIB + library).read()
                item = tarfile.TarInfo(Path(library).name)
                item.size = len(binary)
                item.mode = 0o755
                runtime.addfile(item, io.BytesIO(binary))
                if name == "mesa-libgallium":
                    (args.output / "Mesa-LICENSES.txt").write_bytes(files.extractfile(NOTICES).read())


if __name__ == "__main__":
    main()
