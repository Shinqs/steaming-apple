#!/usr/bin/python3
"""Launch the stock client and report fixed window-readiness milestones."""

import os
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import threading
import time

from observe_steam import CLIENT, observe_client, report_bootstrap, validate_native_client
from steam_sdk import ensure_steam_sdk

ARCHIVE = Path("/usr/lib/steam/steam.tar.zst")
DOWNLOAD = re.compile(rb"Downloading update \(([\d,]+) of ([\d,]+) KB\)", re.I)
UNTURNED = Path("/run/steaming-lab/alpine/diagnostics/unturned-venus")


def install_seed(home):
    destination = home / ".local/share/Steam"
    if not destination.exists():
        destination.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=".steaming-seed.", dir=destination.parent) as directory:
            seed = Path(directory) / "Steam"
            seed.mkdir(mode=0o700)
            subprocess.run(["/usr/bin/tar", "--no-same-owner", "--no-same-permissions", "--zstd",
                            "-xf", ARCHIVE, "-C", seed], stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, timeout=120)
            validate_native_client(seed)
            seed.rename(destination)
        print("STEAMINGAPPLE_PILOT_STEAM=seeded", flush=True)
    alias = home / ".steam"
    alias.mkdir(mode=0o700, exist_ok=True)
    for name in ("root", "steam"):
        link = alias / name
        if not os.path.lexists(link):
            link.symlink_to(destination, target_is_directory=True)


def watch_update(log, before, stop):
    last = None
    while not stop.wait(5):
        try:
            with log.open("rb") as file:
                info = os.fstat(file.fileno())
                previous = before.st_size if before and before.st_ino == info.st_ino and before.st_size <= info.st_size else 0
                file.seek(max(previous, info.st_size - 32_768))
                contents = file.read(32_768)
        except OSError:
            continue
        if any(phase in contents.lower() for phase in (b"extracting package", b"installing update")):
            if last != "installing":
                print("STEAMINGAPPLE_PILOT_STEAM_PHASE=installing", flush=True)
                last = "installing"
            continue
        progress = DOWNLOAD.findall(contents)
        if not progress or last == "installing":
            continue
        current, total = (int(value.replace(b",", b"")) // 1024 for value in progress[-1])
        step = (current // 16, total)
        if step != last:
            print(f"STEAMINGAPPLE_PILOT_STEAM_DOWNLOAD_MIB={current}/{total}", flush=True)
            last = step


def configure_unturned():
    try:
        if not (UNTURNED / "allow-empty-option").is_file():
            return
        configure = runpy.run_path(str(UNTURNED / "configure.py"))["configure"]
        result = configure()
    except (OSError, ValueError, KeyError, TypeError, RuntimeError, SyntaxError):
        result = "skipped"
    if result in ("configured", "preserved", "profile_unavailable", "skipped"):
        print(f"STEAMINGAPPLE_UNTURNED_VENUS={result}", flush=True)


def wait_for_network(gaming):
    status = Path(__file__).with_name("network-status")
    deadline = time.monotonic() + (45 if gaming else 13)
    while time.monotonic() < deadline:
        try:
            state = status.read_text().strip()
        except OSError:
            return "unknown"
        if state != "pending":
            return state if state in ("ready", "unavailable", "disabled") else "unknown"
        time.sleep(0.1)
    return "timeout"


def run():
    if (os.getuid() != 1000 or not os.environ.get("DISPLAY") or not os.environ.get("DBUS_SESSION_BUS_ADDRESS")
            or not os.access(CLIENT, os.X_OK)):
        print("STEAMINGAPPLE_PILOT_STEAM=startup_failed", flush=True)
        return 1
    print("STEAMINGAPPLE_PILOT_STEAM=starting", flush=True)
    try:
        home = Path.home()
        install_seed(home)
        ensure_steam_sdk(home)
        configure_unturned()
        gaming = Path(__file__).with_name("steam-gaming-view").is_file()
        gaming_display = None
        if gaming:
            gaming_display = (int(os.environ["STEAMINGAPPLE_DISPLAY_WIDTH"]),
                              int(os.environ["STEAMINGAPPLE_DISPLAY_HEIGHT"]))
        network_wait_started = time.monotonic()
        network_state = wait_for_network(gaming)
        waited_ms = round((time.monotonic() - network_wait_started) * 1000)
        print(f"STEAMINGAPPLE_PILOT_STEAM_NETWORK_GATE state={network_state} wait_ms={waited_ms}", flush=True)
        log = home / ".local/share/Steam/logs/bootstrap_log.txt"
        before = log.stat() if log.is_file() else None
        stop = threading.Event()
        watch = threading.Thread(target=watch_update, args=(log, before, stop), daemon=True)
        watch.start()
        started = time.monotonic()
        print(f"STEAMINGAPPLE_PILOT_STEAM_LAUNCH={'gaming' if gaming else 'desktop'}", flush=True)
        # This observer only checks the running helper and mapped X11 window metadata.
        try:
            status = observe_client(600, request_main_window=False, client_arguments=("-gamepadui",) if gaming else (),
                                    gaming_display=gaming_display)
        finally:
            stop.set()
            watch.join(timeout=1)
            report_bootstrap(log, before)
        if status == 0:
            ensure_steam_sdk(home)
            milestone = "GAMING" if gaming else "SIGNIN"
            print(f"STEAMINGAPPLE_PILOT_STEAM_{milestone}_MS={round((time.monotonic() - started) * 1000)}", flush=True)
    except (KeyError, OSError, RuntimeError, ValueError, subprocess.SubprocessError):
        print("STEAMINGAPPLE_PILOT_STEAM=startup_failed", flush=True)
        return 1
    result = ("gaming" if gaming else "signin") if status == 0 else "unconfirmed"
    print(f"STEAMINGAPPLE_PILOT_STEAM={result}", flush=True)
    return status


if __name__ == "__main__":
    raise SystemExit(run())
