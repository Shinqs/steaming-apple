#!/usr/bin/env python3
"""Exercise a private SteamOS test Home through two clean guest boots."""

import argparse
from contextlib import ExitStack
import fcntl
import json
import os
from pathlib import Path
import runpy
import secrets
import shutil
import socket
import struct
import subprocess
import tempfile
import time


PROJECT = Path(__file__).resolve().parents[2]
LOCAL = PROJECT / "Local"
SESSION = LOCAL / "GPUPresent/SteamSession"
PRESENTER = LOCAL / "GPUPresent/Presenter/Build/SteamOSPresenter"
PROXY = SESSION / "Network/Build/proxy-v0.9.1/gvproxy"
WORKER = LOCAL / "GuestRuntime/Worker/Contents/MacOS/SteamingAppleGuest"
MIB = 1024 * 1024


def opened_lock(fixture, scope):
    fd = os.open(fixture / "VM.lock", os.O_RDWR | os.O_NOFOLLOW)
    scope.callback(os.close, fd)
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    return fd


def private_service(scope, directory, vfkit):
    server = directory / "vfkit.sock"
    token = directory / "gateway-token"
    with open(token, "x", opener=lambda path, flags: os.open(path, flags, 0o600)) as file:
        file.write(secrets.token_urlsafe(32) + "\n")
    proxy = subprocess.Popen([PROXY, "--listen-vfkit", f"unixgram://{server}", "--api-token-file", token,
                              "--ssh-port=-1"], env={**os.environ, "GODEBUG": "netdns=cgo"},
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    scope.callback(stop_proxy, proxy)
    vfkit["await_listener"](server, proxy)


def stop_proxy(proxy):
    if proxy.poll() is not None:
        return
    proxy.terminate()
    try:
        proxy.wait(timeout=3)
    except subprocess.TimeoutExpired:
        proxy.kill()
        proxy.wait()


def home_is_clean(path):
    with path.open("rb") as image:
        image.seek(1024)
        block = image.read(1024)
    state = struct.unpack_from("<H", block, 0x3A)[0]
    incompatible = struct.unpack_from("<I", block, 0x60)[0]
    return block[0x38:0x3A] == b"\x53\xef" and state == 1 and incompatible & 4 == 0


def boot(fixture, worker, manifest, vfkit, accept, expected, samples):
    space = os.statvfs(fixture)
    if space.f_bavail * space.f_frsize < 4_096 * MIB:
        raise RuntimeError("The private VM proof needs at least 4 GiB of host free space")
    records = Path(tempfile.mkdtemp(prefix="run.", dir=fixture))
    with ExitStack() as scope:
        lock = opened_lock(fixture, scope)
        directory = Path(scope.enter_context(tempfile.TemporaryDirectory(prefix="sa-pilot-", dir="/private/tmp")))
        private_service(scope, directory, vfkit)
        listeners = []
        for name in ("input.sock", "stream.sock"):
            listener = scope.enter_context(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM))
            listener.bind(str(directory / name))
            listener.listen(1)
            listeners.append(listener)
        control_read, control_write = os.pipe()
        scope.callback(os.close, control_read)
        scope.callback(os.close, control_write)
        args = ["--run", fixture, directory, str(lock), str(control_read), manifest["macAddress"]]
        with (records / "worker.log").open("x") as log:
            guest = subprocess.Popen([worker, *args], pass_fds=(lock, control_read), cwd=directory,
                                     env={"PATH": "/usr/bin:/bin"},
                                     stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
        clean_close = False
        try:
            deadline = time.monotonic() + 85
            with ExitStack() as channels:
                _, display = (channels.enter_context(accept(listener, guest, deadline)) for listener in listeners)
                display.setblocking(True)
                with (records / "presenter.log").open("x") as log:
                    subprocess.run([PRESENTER, "--live", "--xrgb", "--validate", f"--samples={samples}", "1280", "800"],
                                   stdin=display, stdout=display, stderr=log, timeout=max(25, samples / 4 + 8), check=True)
                os.write(control_write, b"P")
            status = guest.wait(timeout=28)
            clean_close = status == 0 and home_is_clean(fixture / "Home.raw")
        finally:
            if guest.poll() is None:
                try:
                    os.write(control_write, b"P")
                    guest.wait(timeout=8)
                except (BrokenPipeError, subprocess.TimeoutExpired):
                    guest.kill()
                    guest.wait()
            console = directory / "console.log"
            if console.is_file():
                shutil.copyfile(console, records / "console.log")
    proof = (records / "console.log").read_text(errors="replace") if (records / "console.log").is_file() else ""
    expected_lines = (
        f"STEAMINGAPPLE_PILOT_PERSISTENCE={expected}",
        f"STEAMINGAPPLE_PILOT_MACHINE_ID={manifest['machineID']}",
        "STEAMINGAPPLE_PILOT_PLASMA=ready uid=1000",
        "STEAMPLASMA_POINTER_READY=1",
        "STEAMPLASMA_LIVE_CLEAN_STOP=1",
    )
    if not clean_close or any(line not in proof for line in expected_lines):
        raise RuntimeError(f"The {expected} persistence test did not pass. Logs: {records}")
    print(f"STEAMINGAPPLE_PILOT_CHECK={expected} records={records}", flush=True)


def main(fixture, worker, samples):
    manifest = json.loads((fixture / "manifest.json").read_text())
    if manifest.get("version") != 1:
        raise ValueError("Use a private version 1 persistent pilot fixture")
    vfkit = runpy.run_path(str(SESSION / "Network/run-vfkit.py"))
    vfkit["verify_proxy"](PROXY)
    accept = runpy.run_path(str(PRESENTER.parents[1] / "run.py"))["wait_for_frame_connection"]
    for executable in (worker, PRESENTER):
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", executable], check=True)
    for expected in ("created", "retained"):
        boot(fixture, worker, manifest, vfkit, accept, expected, samples)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("fixture", type=Path)
    cli.add_argument("--worker", type=Path, default=WORKER)
    cli.add_argument("--samples", type=int, default=120, metavar="120–600")
    options = cli.parse_args()
    if not 120 <= options.samples <= 600:
        cli.error("--samples must be between 120 and 600")
    main(options.fixture.resolve(strict=True), options.worker.resolve(strict=True), options.samples)
