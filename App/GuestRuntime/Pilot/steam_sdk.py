"""Expose the Steam client SDK paths used by the ARM launcher and x86-64 games."""

import os
from pathlib import Path


def matches_elf(binary, machine):
    try:
        with binary.open("rb") as executable:
            header = executable.read(20)
    except FileNotFoundError:
        return False
    return len(header) == 20 and header[:6] == b"\x7fELF\x02\x01" and int.from_bytes(header[18:20], "little") == machine


def link_if_absent(link, target):
    try:
        link.symlink_to(target, target_is_directory=True)
    except FileExistsError:
        return False
    return True


def ensure_arm64_launch_sdk(home):
    target = home / ".local/share/Steam/linuxarm64"
    wrapper = target / "steam-launch-wrapper"
    if not wrapper.is_file() or not os.access(wrapper, os.X_OK) or not (target / "steamclient.so").is_file():
        return False
    return matches_elf(wrapper, 0xB7) and link_if_absent(home / ".steam/sdkarm64", target)


def ensure_x86_64_client_sdk(home):
    target = home / ".local/share/Steam/linux64"
    client = target / "steamclient.so"
    return client.is_file() and matches_elf(client, 0x3E) and link_if_absent(home / ".steam/sdk64", target)


def ensure_steam_sdk(home):
    return ensure_arm64_launch_sdk(home), ensure_x86_64_client_sdk(home)


if __name__ == "__main__":
    home = Path.home()
    if os.getuid() != 1000 or home != Path("/home/steamos"):
        raise SystemExit("Expected the SteamOS guest account")
    arm_created, x86_created = ensure_steam_sdk(home)
    if not (home / ".steam/sdkarm64/steam-launch-wrapper").is_file():
        raise SystemExit("The ARM64 Steam launcher is unavailable")
    print("STEAMINGAPPLE_STEAM_ARM64_SDK=" + ("created" if arm_created else "available"))
    if not matches_elf(home / ".steam/sdk64/steamclient.so", 0x3E):
        raise SystemExit("The x86-64 Steam client library is unavailable")
    print("STEAMINGAPPLE_STEAM_X86_64_SDK=" + ("created" if x86_created else "available"))
