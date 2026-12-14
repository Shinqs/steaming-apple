#!/usr/bin/env python3
"""Stage a durable synthetic SteamOS pilot without starting a guest."""

import argparse
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
LOCAL = HERE.parents[1] / "Local"
SESSION = LOCAL / "GPUPresent/SteamSession"
REFERENCE = SESSION / "Plasma/Live/Build/root.bIETMmtm"
BUILD = LOCAL / "GuestRuntime/Pilot"
AUDIO_RECORD = ".steaming-pilot-audio"


def verify_reference():
    root = REFERENCE / "SteamRoot.raw"
    info = root.lstat()
    original = (LOCAL / "Valve/SteamRoot.raw").stat()
    if (not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o444
            or info.st_size != 12 * 1024**3 or info.st_dev != original.st_dev or info.st_ino == original.st_ino):
        raise ValueError("The verified read-only SteamOS replica is missing")
    with root.open("rb") as source:
        source.seek(1080)
        if source.read(2) != b"\x53\xef":
            raise ValueError("The verified SteamOS replica has no ext4 superblock")
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", REFERENCE / "inspect"], check=True)
    proof = (REFERENCE / "guest/proof-output/plasma-proof.log").read_text().splitlines()
    expected = {"STEAMPLASMA_READY=1", "STEAMPLASMA_POINTER_READY=1", "STEAMPLASMA_DISPLAY_READY=1",
                "STEAMPLASMA_LIVE_CLEAN_STOP=1"}
    if not expected <= set(proof):
        raise ValueError("The reference is missing a successful native Plasma transport run")
    mesa = REFERENCE / "guest/steam-session-software-gl.tar.gz"
    checksum = hashlib.sha256(mesa.read_bytes()).hexdigest()
    if checksum != json.loads((REFERENCE / "provenance.json").read_text())["mesa_sha256"]:
        raise ValueError("The verified software GL payload changed")
    return root, mesa


def stage_input_target(guest, payload):
    target = guest / "pilot-input"
    target.mkdir()
    script = target / "input-target.py"
    shutil.copyfile(HERE / "Pilot/input-target.py", script)
    compile(script.read_text(), str(script), "exec")
    session = payload / "live-session.sh"
    shell = session.read_text()
    before_producer = '\n"$alpine/lib/ld-musl-aarch64.so.1"'
    changes = (
        ("finish() {", """input_target=
finish() {
    if [ -n "$input_target" ]; then
        kill "$input_target" 2>/dev/null || true
        wait "$input_target" 2>/dev/null || true
    fi"""),
        ('rm -f "$ready_dir/ready"', 'rm -f "$ready_dir/ready" "$ready_dir/input-target"'),
        (before_producer, """
/usr/bin/python3 -B -u "$alpine/pilot-input/input-target.py" "$ready_dir/input-target" </dev/null &
input_target=$!
for attempt in $(seq 1 60); do
    [ ! -f "$ready_dir/input-target" ] || break
    kill -0 "$input_target" 2>/dev/null || break
    sleep 0.1
done
if [ ! -f "$ready_dir/input-target" ]; then
    printf '%s\\n' 'STEAMINGAPPLE_PILOT_INPUT_TARGET=failed'
    exit 1
fi
""" + before_producer),
    )
    for anchor, replacement in changes:
        if shell.count(anchor) != 1:
            raise ValueError(f"The supported live input launcher changed at {anchor!r}")
        shell = shell.replace(anchor, replacement)
    session.write_text(shell)


def stage_audio(guest, payload, *, playback, av_proof):
    audio = guest / "pilot-audio"
    audio.mkdir()
    program = "guest-audio.py" if playback else "audio-probe.py"
    assets = [(program, program)]
    if playback:
        assets.append(("audio-probe.py", "audio_probe.py"))
    for source, target in assets:
        script = audio / target
        shutil.copyfile(HERE / "Pilot" / source, script)
        compile(script.read_text(), str(script), "exec")
    duration = " 8" if av_proof else ""

    session = payload / "live-session.sh"
    launch = '\n"$alpine/lib/ld-musl-aarch64.so.1"'
    audio_launch = f"""
export STEAMINGAPPLE_AUDIO_DISPLAY_ACK="$ready_dir/display-ack"
/usr/bin/python3 -B -u "$alpine/pilot-audio/{program}" "$STEAMINGAPPLE_AUDIO_DISPLAY_ACK"{duration} </dev/null &
audio_probe=$!
"""
    if playback:
        audio_launch = """
if [ -n "${STEAMINGAPPLE_EARLY_AUDIO_DIR:-}" ]; then
    case "$STEAMINGAPPLE_EARLY_AUDIO_DIR" in
        "$XDG_RUNTIME_DIR"/steaming-early-audio.*) ;;
        *) exit 1 ;;
    esac
    export STEAMINGAPPLE_AUDIO_DISPLAY_ACK="$STEAMINGAPPLE_EARLY_AUDIO_DIR/display-ack"
    : > "$STEAMINGAPPLE_EARLY_AUDIO_DIR/display-armed" || exit 1
else
""" + audio_launch + "fi\n"
    changes = (
        ("finish() {", """audio_probe=
finish() {
    if [ -n "$audio_probe" ]; then
        kill "$audio_probe" 2>/dev/null || true
        wait "$audio_probe" 2>/dev/null || true
    fi"""),
        ('rm -f "$ready_dir/ready"', 'rm -f "$ready_dir/ready" "$ready_dir/display-ack"'),
        (launch, audio_launch + launch),
    )
    source = session.read_text()
    for anchor, replacement in changes:
        if source.count(anchor) != 1:
            raise ValueError(f"The guest audio launcher changed at {anchor!r}")
        source = source.replace(anchor, replacement)
    session.write_text(source)

    if playback:
        return
    # The isolated tone uses AF_UNIX and private VSOCK only.
    shell = payload / "pilot-session.sh"
    source = shell.read_text()
    network = """printf '%s\\n' pending > "$tools/network-status"
connect_and_report_network &
"""
    if source.count(network) != 1:
        raise ValueError("The isolated audio fixture could not locate the guest network launcher")
    shell.write_text(source.replace(network, """
ip link set eth0 down || fail audio_proof_network
printf '%s\\n' disabled > "$tools/network-status"
printf '%s\\n' 'STEAMINGAPPLE_PILOT_NETWORK=disabled'
""", 1))


def read_profile_manifest(path, *, owner_only=False):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022 or
                not 0 < info.st_size <= 4096):
            raise ValueError("The pilot manifest must be an owned regular file")
        if owner_only and (stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1):
            raise ValueError("The audio upgrade record must be owner-only")
        contents = stream.read(4097)
        if len(contents) != info.st_size:
            raise ValueError("The pilot manifest changed while reading")
        return contents


def clone_warmed_home(source, target, clone):
    source = Path(source).resolve(strict=True)
    owner = os.geteuid()
    folder = source.stat()
    if (not stat.S_ISDIR(folder.st_mode) or folder.st_uid != owner or
            stat.S_IMODE(folder.st_mode) != 0o700):
        raise ValueError("Choose an owned, private Steam pilot fixture")
    lock = os.open(source / "VM.lock", os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(lock)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != owner or info.st_nlink != 1 or
                stat.S_IMODE(info.st_mode) != 0o600):
            raise ValueError("The source pilot lock is not private")
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        manifest = json.loads(read_profile_manifest(source / "manifest.json"))
        machine_id, marker, mac = (manifest.get(key, "") for key in ("machineID", "marker", "macAddress"))
        if (manifest.get("version") != 1 or manifest.get("startSteam") is not True or
                manifest.get("audioProof") or manifest.get("inputLatency") or
                not all(isinstance(value, str) and re.fullmatch("[0-9a-f]{32}", value)
                        for value in (machine_id, marker)) or
                not isinstance(mac, str) or not re.fullmatch("[0-9a-f]{2}(:[0-9a-f]{2}){5}", mac) or
                (int(mac[:2], 16) & 3) != 2):
            raise ValueError("The source is not a supported Steam pilot")
        home = source / "Home.raw"
        with os.fdopen(os.open(home, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
            info = os.fstat(stream.fileno())
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != owner or info.st_nlink != 1 or
                    stat.S_IMODE(info.st_mode) != 0o600 or info.st_size != 80 * 1024**3 or
                    info.st_blocks < 1_048_576):
                raise ValueError("Choose a warmed synthetic Steam Home")
            stream.seek(1024)
            block = stream.read(1024)
        if (len(block) != 1024 or block[0x38:0x3A] != b"\x53\xef" or
                block[0x78:0x88] != b"STASYNTHHOME".ljust(16, b"\0") or block[0x3A:0x3C] != b"\x01\x00" or
                int.from_bytes(block[0x60:0x64], "little") & 4):
            raise ValueError("Shut down the warmed synthetic Steam Home cleanly before cloning")
        clone(home, target)
        return machine_id, marker, mac
    finally:
        os.close(lock)


def stage_guest(guest, mesa, clone, machine_id, marker, **options):
    # The outer fixture is private. The unprivileged user inside the guest must
    # be able to traverse and read the Alpine bind mount and staged assets.
    previous_umask = os.umask(0o022)
    try:
        _stage_guest(guest, mesa, clone, machine_id, marker, **options)
    finally:
        os.umask(previous_umask)


def _stage_guest(guest, mesa, clone, machine_id, marker, *, start_steam, input_latency, audio_proof,
                 audio_output, av_proof, idle_wake, experimental_gaming=False, enable_unturned_venus=False):
    subprocess.run(["/bin/cp", "-cRP", LOCAL / "GPU/guest-root", guest], check=True)
    clone(mesa, guest / "steam-session-software-gl.tar.gz")
    shutil.copyfile(HERE / "Pilot/boot-persistent-pilot.sh", guest / "boot-persistent-pilot.sh")
    (guest / "boot-persistent-pilot.sh").chmod(0o644)

    payload = guest / "pilot-assets"
    payload.mkdir()
    for filename in ("pilot.service", "pilot.target", "pilot-session.sh", "pilot-session.py", "pointer-receiver.py",
                     "virtual_gamepad.py", "live-session.sh", "live-display.lua", "display-profiles.sh",
                     "cursor_shape.py", "cursor-shape", "steam_quit.py", "steam-quit-request", "relative-mouse",
                     "frame-share.lua", "display-sharp-shared", "steam-only"):
        shutil.copyfile(HERE / "Pilot" / filename, payload / filename)
    shutil.copytree(HERE / "Pilot/desktop-apps", payload / "desktop-apps")
    (payload / "display-damage-rectangles").write_text("SAG3\n", encoding="ascii")
    subprocess.run([HERE / "Packed/build.sh", payload / "libsteaming-packed-bgr.so"], check=True)
    subprocess.run([HERE / "Packed/build.sh", payload / "libsteaming-frame-equal.so", "--frame-equality"], check=True)
    subprocess.run([HERE / "Packed/build.sh", payload / "libsteaming-shared-frame.so", "--shared-frame"], check=True)
    packed_display = payload / "display-packed-full-frames"
    packed_display.write_text("SAP4\n", encoding="ascii")
    packed_display.chmod(0o644)
    (payload / "compact-display-all-modes").write_text("SAT1\n", encoding="ascii")
    (payload / "display-1440p").write_text("2560x1440\n", encoding="ascii")
    (payload / "controller-forwarding").write_text("SAC1\n", encoding="ascii")
    style = payload / "desktop-style"
    shutil.copytree(HERE / "Pilot/desktop-style", style)
    for script in style.glob("*.sh"):
        subprocess.run(["/bin/sh", "-n", script], check=True)
    sources = {
        "observe_plasma.py": SESSION / "Plasma/observe-plasma.py",
        "shm-capture.lua": SESSION.parent / "SteamRootProbe/DamageProbe/shm-capture.lua",
        "vfkit-dhcp.py": SESSION / "vfkit-dhcp.py",
    }
    for name, source in sources.items():
        shutil.copyfile(source, payload / name)
    if idle_wake:
        wake = guest / "pilot-idle"
        wake.mkdir()
        for filename in ("idle-wake.lua", "graphics-wake.lua"):
            shutil.copyfile(HERE / "Pilot" / filename, wake / filename)
    if input_latency:
        stage_input_target(guest, payload)
    if audio_proof or audio_output:
        stage_audio(guest, payload, playback=audio_output, av_proof=av_proof)
    if start_steam:
        shutil.copyfile(HERE / "Pilot/pilot-steam.py", payload / "pilot-steam.py")
        shutil.copyfile(HERE / "Pilot/steam_sdk.py", payload / "steam_sdk.py")
        shutil.copyfile(HERE / "Pilot/virtual_desktop_input.py", payload / "virtual_desktop_input.py")
        shutil.copyfile(SESSION / "observe-session.py", payload / "observe_steam.py")
        (payload / "start-steam").touch()
        # Keep the launcher available when a warmed account already refers to it.
        unturned = guest / "diagnostics/unturned-venus"
        unturned.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(HERE / "Pilot/unturned-venus/launch.sh", unturned / "launch.sh")
        limiter = unturned / "allow-75.py"
        shutil.copyfile(HERE / "Pilot/unturned-venus/allow-75.py", limiter)
        limiter.chmod(0o644)
        compile(limiter.read_text(), str(limiter), "exec")
        subprocess.run(["/bin/sh", "-n", unturned / "launch.sh"], check=True)
        if enable_unturned_venus:
            configure = unturned / "configure.py"
            shutil.copyfile(HERE / "Pilot/unturned-venus/configure.py", configure)
            compile(configure.read_text(), str(configure), "exec")
            (unturned / "allow-empty-option").write_bytes(b"304930\n")
        if experimental_gaming:
            (payload / "steam-start-view").write_text("SAS2\n", encoding="ascii")
    (payload / "machine-id").write_text(machine_id + "\n")
    (payload / "marker").write_text(marker + "\n")
    for script in (guest / "boot-persistent-pilot.sh", payload / "pilot-session.sh", payload / "live-session.sh"):
        subprocess.run(["/bin/sh", "-n", script], check=True)
    for script in payload.glob("*.py"):
        compile(script.read_text(), str(script), "exec")


def prepare_audio_upgrade(source, *, enable_unturned_venus=False):
    source = source.resolve(strict=True)
    if source.parent != BUILD.resolve(strict=True) or not source.name.startswith("pilot."):
        raise ValueError("The existing profile must be in the private pilot directory")
    info = source.lstat()
    config = source / "manifest.json"
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise ValueError("The existing profile is not owner controlled")
    previous_guest = (source / "Guest").lstat()
    if (not stat.S_ISDIR(previous_guest.st_mode) or previous_guest.st_uid != os.geteuid() or
            previous_guest.st_mode & 0o022):
        raise ValueError("The existing boot directory is not owner controlled")
    original = read_profile_manifest(config)
    manifest = json.loads(original)
    machine_id = manifest.get("machineID", "")
    marker = manifest.get("marker", "")
    mac = manifest.get("macAddress", "")
    if (manifest.get("version") != 1 or manifest.get("startSteam") is not True or
            any(manifest.get(flag) for flag in ("inputLatency", "audioProof", "boundedHomeOverlay", "sharedHomeClone")) or
            not all(isinstance(value, str) and re.fullmatch(r"[0-9a-f]{32}", value) for value in (machine_id, marker)) or
            not isinstance(mac, str) or not re.fullmatch(r"[0-9a-f]{2}(:[0-9a-f]{2}){5}", mac) or
            (int(mac[:2], 16) & 3) != 2):
        raise ValueError("The existing profile does not describe a durable Steam session")
    if enable_unturned_venus:
        with os.fdopen(os.open(source / "VM.lock", os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK), "r+b") as lock:
            lock_info = os.fstat(lock.fileno())
            if (not stat.S_ISREG(lock_info.st_mode) or lock_info.st_uid != os.geteuid()
                    or lock_info.st_nlink != 1 or stat.S_IMODE(lock_info.st_mode) != 0o600):
                raise ValueError("The existing pilot lock is not private")
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            check_upgrade_home(source, warmed=True)

    _, mesa = verify_reference()
    clone = runpy.run_path(str(SESSION / "ConnectedChecked/stage.py"))["clone_file"]
    upgrade = Path(tempfile.mkdtemp(prefix="upgrade.", dir=BUILD))
    try:
        stage_guest(upgrade / "Guest", mesa, clone, machine_id, marker, start_steam=True, input_latency=False,
                    audio_proof=False, audio_output=True, av_proof=False, idle_wake=True,
                    enable_unturned_venus=enable_unturned_venus)
        # A previously configured Steam title can still reference this per-title launcher.
        terraria_launcher = Path("diagnostics/steam-venus-test/launch.sh")
        previous_launcher = source / "Guest" / terraria_launcher
        if previous_launcher.is_file() and not previous_launcher.is_symlink():
            staged_launcher = upgrade / "Guest" / terraria_launcher
            staged_launcher.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(previous_launcher, staged_launcher)
        if read_profile_manifest(config) != original or (source / "Guest").lstat().st_ino != previous_guest.st_ino:
            raise ValueError("The existing profile identity changed during staging")
        digest = hashlib.sha256(original).hexdigest()
        record = upgrade / "Guest" / AUDIO_RECORD
        with os.fdopen(os.open(record, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as stream:
            stream.write(digest + "\n")
            stream.flush()
            os.fsync(stream.fileno())
        provenance = {"profile": source.name, "profileManifestSHA256": digest, "previousGuestInode": previous_guest.st_ino,
                      "upgradedGuestInode": (upgrade / "Guest").lstat().st_ino}
        (upgrade / "source.json").write_text(json.dumps(provenance, indent=2) + "\n")
        return upgrade
    except BaseException:
        shutil.rmtree(upgrade)
        raise


def owned_pilot_directory(path):
    descriptor = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(descriptor)
        if info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o700:
            raise ValueError("The upgrade and pilot directories must be owner-only")
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


def check_upgrade_home(profile, *, warmed=False):
    path = profile / "Home.raw"
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as home:
        info = os.fstat(home.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1 or
                stat.S_IMODE(info.st_mode) != 0o600 or info.st_size < 1_048_576):
            raise ValueError("The pilot Home is not a writable synthetic disk")
        if warmed and info.st_blocks < 1_048_576:
            raise ValueError("Choose a warmed synthetic Steam Home")
        home.seek(1024)
        block = home.read(1024)
    if (len(block) != 1024 or block[0x38:0x3c] != b"\x53\xef\x01\x00" or
            block[0x78:0x88] != b"STASYNTHHOME".ljust(16, b"\0") or block[0x60] & 4):
        raise ValueError("The pilot Home must be shut down cleanly before switching boot assets")


def select_audio_upgrade(upgrade, enabled):
    root = BUILD.resolve(strict=True)
    upgrade = upgrade.absolute()
    if upgrade.parent.resolve(strict=True) != root or not re.fullmatch(r"upgrade\.[a-z0-9_]+", upgrade.name):
        raise ValueError("Choose an upgrade prepared in the private pilot directory")
    upgrade = root / upgrade.name
    upgrade_fd = owned_pilot_directory(upgrade)
    try:
        receipt = json.loads(read_profile_manifest(upgrade / "source.json"))
        name, digest, previous_inode, upgraded_inode = (receipt.get(key) for key in
            ("profile", "profileManifestSHA256", "previousGuestInode", "upgradedGuestInode"))
        if (not isinstance(name, str) or not re.fullmatch(r"pilot\.[a-z0-9_]+", name) or
                not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest) or
                not all(isinstance(inode, int) and inode > 0 for inode in (previous_inode, upgraded_inode)) or
                previous_inode == upgraded_inode):
            raise ValueError("The upgrade receipt is incomplete")
        profile = root / name
        profile_fd = owned_pilot_directory(profile)
        try:
            lock = os.open("VM.lock", os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=profile_fd)
            try:
                info = os.fstat(lock)
                if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1 or
                        stat.S_IMODE(info.st_mode) != 0o600):
                    raise ValueError("The pilot lock is not private")
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError as error:
                    raise ValueError("The pilot is running. Shut it down before switching boot assets") from error

                manifest = read_profile_manifest(profile / "manifest.json")
                if hashlib.sha256(manifest).hexdigest() != digest:
                    raise ValueError("The prepared upgrade belongs to a different pilot manifest")
                check_upgrade_home(profile)
                expected_record = (digest + "\n").encode()
                slots = []
                for parent, directory_fd in ((profile, profile_fd), (upgrade, upgrade_fd)):
                    guest = parent / "Guest"
                    info = os.stat("Guest", dir_fd=directory_fd, follow_symlinks=False)
                    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022 or
                            info.st_dev != os.fstat(profile_fd).st_dev or info.st_ino not in (previous_inode, upgraded_inode)):
                        raise ValueError("A boot directory is missing or is not owner controlled")
                    try:
                        record = read_profile_manifest(guest / AUDIO_RECORD, owner_only=True)
                    except FileNotFoundError:
                        record = None
                    selected = info.st_ino == upgraded_inode
                    if (selected and record != expected_record) or (not selected and record is not None):
                        raise ValueError("The boot directory and its upgrade record do not match")
                    slots.append(selected)
                if slots[0] == slots[1]:
                    raise ValueError("The prepared boot directory cannot be identified uniquely")
                if slots[0] != enabled:
                    # Darwin RENAME_SWAP exchanges both directories atomically. RENAME_NOFOLLOW_ANY rejects symlinks.
                    swap = ctypes.CDLL(None, use_errno=True).renameatx_np
                    swap.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
                    swap.restype = ctypes.c_int
                    if swap(profile_fd, b"Guest", upgrade_fd, b"Guest", 0x00000002 | 0x00000010) != 0:
                        error = ctypes.get_errno()
                        raise OSError(error, os.strerror(error))
                desired = (upgraded_inode, previous_inode) if enabled else (previous_inode, upgraded_inode)
                actual = tuple(os.stat("Guest", dir_fd=fd, follow_symlinks=False).st_ino for fd in (profile_fd, upgrade_fd))
                if actual != desired:
                    raise ValueError("The boot directories could not be verified after switching")
                os.fsync(profile_fd)
                os.fsync(upgrade_fd)
                return profile
            finally:
                os.close(lock)
        finally:
            os.close(profile_fd)
    finally:
        os.close(upgrade_fd)


def stage(start_steam=False, input_latency=False, audio_proof=False, audio_output=False,
          audio_output_from=None, av_proof=False, bounded_audio_from=None, *, idle_wake=True, experimental_gaming=False,
          enable_unturned_venus=False):
    if sum((start_steam, input_latency, audio_proof, audio_output, audio_output_from is not None,
            av_proof, bounded_audio_from is not None)) > 1:
        raise ValueError("Choose one isolated pilot mode")
    if enable_unturned_venus and (audio_output_from is None or bounded_audio_from is not None):
        raise ValueError("Unturned Vulkan requires a warmed writable Steam pilot")
    if bounded_audio_from is not None:
        audio_output_from = bounded_audio_from
    audio_output = audio_output or audio_output_from is not None
    start_steam = start_steam or audio_output
    if experimental_gaming and not start_steam:
        raise ValueError("The Gaming preview requires a Steam pilot")
    input_latency = input_latency or av_proof
    audio_proof = audio_proof or av_proof
    system, mesa = verify_reference()
    helpers = runpy.run_path(str(SESSION / "ConnectedChecked/stage.py"))
    clone = helpers["clone_file"]
    machine_id = secrets.token_hex(16)
    marker = secrets.token_hex(16)
    mac = "02:" + ":".join(f"{byte:02x}" for byte in secrets.token_bytes(5))
    BUILD.mkdir(parents=True, exist_ok=True)
    fixture = Path(tempfile.mkdtemp(prefix="pilot.", dir=BUILD))
    try:
        if audio_output_from is not None:
            machine_id, marker, mac = clone_warmed_home(audio_output_from, fixture / "Home.raw", clone)
            if bounded_audio_from is not None:
                (fixture / "Home.raw").chmod(0o444)
        clone(system, fixture / "SteamRoot.raw")
        stage_guest(fixture / "Guest", mesa, clone, machine_id, marker, start_steam=start_steam,
                    input_latency=input_latency, audio_proof=audio_proof, audio_output=audio_output,
                    av_proof=av_proof, idle_wake=idle_wake, experimental_gaming=experimental_gaming,
                    enable_unturned_venus=enable_unturned_venus)

        if audio_output_from is None:
            subprocess.run([sys.executable, "-B", HERE / "prepare-synthetic-home.py", fixture / "Home.raw"],
                           check=True, stdout=sys.stderr)
        with open(fixture / "VM.lock", "xb", opener=lambda path, flags: os.open(path, flags, 0o600)):
            pass
        manifest = {"version": 1, "machineID": machine_id, "macAddress": mac, "marker": marker,
                    "startSteam": start_steam, "inputLatency": input_latency, "audioProof": audio_proof,
                    "audioOutput": audio_output, "sharedHomeClone": audio_output_from is not None,
                    "boundedHomeOverlay": bounded_audio_from is not None}
        (fixture / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
        return fixture
    except BaseException:
        shutil.rmtree(fixture)
        raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--start-steam", action="store_true",
                      help="start the native Valve client in the isolated pilot desktop")
    mode.add_argument("--input-latency", action="store_true",
                      help="show the synthetic X11 input target in the isolated pilot desktop")
    mode.add_argument("--audio-proof", action="store_true",
                      help="send a synthetic PipeWire tone over the private host audio test channel")
    mode.add_argument("--audio-output", action="store_true",
                      help="enable live SteamOS playback with a new synthetic Home")
    mode.add_argument("--audio-output-from", type=Path, metavar="PILOT",
                      help="enable live playback by cloning a stopped pilot's warmed synthetic Home")
    mode.add_argument("--bounded-audio-from", type=Path, metavar="PILOT",
                      help="use a read-only warmed Steam Home with a bounded temporary overlay")
    mode.add_argument("--prepare-audio-upgrade-from", type=Path, metavar="PILOT",
                      help="prepare new boot assets and config for an existing pilot without opening its disk")
    mode.add_argument("--activate-audio-upgrade", type=Path, metavar="UPGRADE",
                      help="exchange the boot assets for an existing, shut-down pilot")
    mode.add_argument("--revert-audio-upgrade", type=Path, metavar="UPGRADE",
                      help="restore the previous boot assets for a shut-down pilot")
    mode.add_argument("--av-proof", action="store_true",
                      help="combine the synthetic input target and eight seconds of test audio")
    parser.add_argument("--experimental-gaming", action="store_true",
                        help="also stage the experimental Big Picture startup path for a new Steam pilot")
    parser.add_argument("--enable-unturned-venus", action="store_true",
                        help="offer the Unturned Vulkan launcher to a warmed writable Steam pilot")
    options = vars(parser.parse_args())
    upgrade_from = options.pop("prepare_audio_upgrade_from")
    activate = options.pop("activate_audio_upgrade")
    revert = options.pop("revert_audio_upgrade")
    if options["experimental_gaming"] and any((upgrade_from, activate, revert)):
        parser.error("--experimental-gaming only stages a new Steam pilot")
    if options["enable_unturned_venus"] and upgrade_from is None and options["audio_output_from"] is None:
        parser.error("--enable-unturned-venus requires --prepare-audio-upgrade-from or --audio-output-from")
    if upgrade_from is not None:
        print(prepare_audio_upgrade(upgrade_from, enable_unturned_venus=options["enable_unturned_venus"]))
    elif activate is not None or revert is not None:
        print(select_audio_upgrade(activate if activate is not None else revert, enabled=activate is not None))
    else:
        print(stage(**options))
