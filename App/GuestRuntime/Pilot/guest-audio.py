#!/usr/bin/python3
"""Forward the SteamOS playback monitor throughout the desktop session."""

from contextlib import ExitStack
import os
from pathlib import Path
import select
import signal
import socket
import subprocess
import sys
import time

from audio_probe import (Cancelled, CHUNK_BYTES, HEADER, PCM, PORT, ProofFailure,
                         cancel, log, pulse, start, wait_for)

SINK = "steaming_apple"
SOCKET_ACCESS = Path("/etc/pipewire/pipewire.conf.d/module-access-args.conf")


def select_default_sink(env):
    deadline = time.monotonic() + 2.5

    def command(*args):
        remaining = deadline - time.monotonic()
        return pulse(env, *args, timeout=min(1.0, remaining)) if remaining > 0 else None

    accepted = False
    while time.monotonic() < deadline:
        # The monitor may appear before the sink's default-routing metadata.
        if not accepted:
            accepted = command("set-default-sink", SINK) is not None
        if accepted and (command("get-default-sink") or "").strip() == SINK:
            return
        time.sleep(min(0.1, max(0, deadline - time.monotonic())))
    raise ProofFailure("default_sink")


def send_playback(stream, descriptor):
    stream.sendall(HEADER)
    log("streaming")
    while True:
        readable, _, _ = select.select([stream, descriptor], [], [], 1)
        if stream in readable:
            if stream.recv(1) != b"":
                raise ProofFailure("unexpected_host_data")
            return
        if descriptor in readable:
            chunk = os.read(descriptor, CHUNK_BYTES)
            if not chunk:
                raise ProofFailure("capture_ended")
            stream.sendall(chunk)


def run(runtime, display_ack, wait_for_display_arm=False):
    ready = runtime / "steaming-audio-ready"
    with ExitStack() as stack:
        pulse_directory = runtime / "pulse"
        pulse_directory.mkdir(mode=0o700, exist_ok=True)
        env = {**os.environ, "PIPEWIRE_RUNTIME_DIR": str(runtime),
               "PULSE_RUNTIME_PATH": str(pulse_directory), "PULSE_SERVER": f"unix:{pulse_directory / 'native'}"}
        if pulse(env, "info") is None:
            core = runtime / "pipewire-0"
            if not core.is_socket():
                start(stack, env, "/usr/bin/pipewire")
                wait_for(core.is_socket, 4, "pipewire_ready")
                wireplumber_env = env
                if SOCKET_ACCESS.is_file():
                    # The policy manager connects via Valve's private manager socket.
                    manager = runtime / "pipewire-0-manager"
                    wait_for(manager.is_socket, 4, "pipewire_manager_ready")
                    wireplumber_env = {**env, "PIPEWIRE_REMOTE": manager.name}
                    log("manager_socket_ready")
                start(stack, wireplumber_env, "/usr/bin/wireplumber")
            start(stack, env, "/usr/bin/pipewire-pulse")
            wait_for(lambda: pulse(env, "info") is not None, 5, "pulse_ready")

        previous = (pulse(env, "get-default-sink") or "").strip()
        module = (pulse(env, "load-module", "module-null-sink", f"sink_name={SINK}",
                        "sink_properties=device.description=Steaming_Apple",
                        "format=s16le", "rate=48000", "channels=2",
                        "channel_map=front-left,front-right") or "").strip()
        if not module.isdecimal():
            raise ProofFailure("null_sink")
        stack.callback(pulse, env, "unload-module", module)
        if previous and previous != SINK:
            stack.callback(pulse, env, "set-default-sink", previous)
        monitor = f"{SINK}.monitor"

        def monitor_visible():
            sources = pulse(env, "list", "short", "sources") or ""
            return any(len(fields) >= 2 and fields[1] == monitor
                       for fields in (line.split(None, 2) for line in sources.splitlines()))

        wait_for(monitor_visible, 3, "monitor_ready")
        select_default_sink(env)

        ready.touch(mode=0o600, exist_ok=False)
        stack.callback(ready.unlink, missing_ok=True)
        log("sink_ready")
        if wait_for_display_arm:
            wait_for(display_ack.with_name("display-armed").is_file, 55, "display_arm")
        wait_for(display_ack.is_file, 18, "display_ack")

        with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as stream:
            stream.settimeout(3)
            stream.connect((socket.VMADDR_CID_HOST, PORT))
            stream.settimeout(0.5)
            capture = start(stack, env, "/usr/bin/parec", "--record", f"--device={monitor}", *PCM,
                            stdout=subprocess.PIPE)
            send_playback(stream, capture.stdout.fileno())
        log("peer_closed")


def main():
    arguments = sys.argv[1:]
    if (len(arguments) not in (1, 2) or (len(arguments) == 2 and arguments[1] != "--wait-for-display-arm")
            or os.getuid() != 1000 or not os.environ.get("XDG_RUNTIME_DIR")):
        return 1
    signal.signal(signal.SIGTERM, cancel)
    try:
        run(Path(os.environ["XDG_RUNTIME_DIR"]), Path(arguments[0]), wait_for_display_arm=len(arguments) == 2)
    except Cancelled:
        log("stopped")
    except ProofFailure as error:
        log(f"unavailable phase={error}")
    except (OSError, subprocess.SubprocessError):
        log("unavailable phase=transport_or_daemon")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
