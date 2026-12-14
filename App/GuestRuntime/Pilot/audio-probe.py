#!/usr/bin/python3
"""Send a synthetic PipeWire playback monitor to the private host audio test."""

from contextlib import ExitStack
import math
import os
from pathlib import Path
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time

RATE = 48_000
CHANNELS = 2
BITS = 16
PORT = 7121
HEADER = struct.pack("<4sIII", b"SAU1", RATE, CHANNELS, BITS)
FRAME = struct.Struct("<hh")
CHUNK_BYTES = RATE // 100 * FRAME.size
CAPTURE_BYTES = RATE * FRAME.size * 4
SINK = "steaming_apple_proof"
PCM = ("--raw", "--format=s16le", "--rate=48000", "--channels=2", "--latency-msec=20")


class Cancelled(Exception):
    pass


class ProofFailure(Exception):
    pass


def cancel(_number, _frame):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    raise Cancelled


def log(value):
    print(f"STEAMINGAPPLE_PILOT_AUDIO={value}", flush=True)


def wait_for(predicate, timeout, phase):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.05)
    raise ProofFailure(phase)


def stop(child):
    if child.poll() is None:
        child.terminate()
        try:
            child.wait(timeout=1)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()
    if child.stdout is not None:
        child.stdout.close()


def start(stack, env, *command, stdout=subprocess.DEVNULL):
    child = subprocess.Popen(command, env=env, stdin=subprocess.DEVNULL, stdout=stdout,
                             stderr=subprocess.DEVNULL, bufsize=0)
    stack.callback(stop, child)
    return child


def pulse(env, *args, timeout=1.0):
    try:
        result = subprocess.run(("/usr/bin/pactl", *args), env=env, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                text=True, timeout=timeout, check=False)
    except subprocess.TimeoutExpired:
        return None
    return result.stdout if result.returncode == 0 else None


def tone_bytes(seconds=2):
    frames = RATE * seconds
    data = bytearray(frames * FRAME.size)
    for frame in range(frames):
        phase = math.tau * frame / RATE
        FRAME.pack_into(data, frame * FRAME.size, round(6000 * math.sin(440 * phase)),
                        round(6000 * math.sin(880 * phase)))
    return data


def send_pcm(stream, descriptor, limit=CAPTURE_BYTES, timeout=6):
    sent = 0
    deadline = time.monotonic() + timeout
    while sent < limit:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([descriptor], [], [], remaining)[0]:
            break
        chunk = os.read(descriptor, min(CHUNK_BYTES, limit - sent))
        if not chunk:
            break
        stream.sendall(chunk)
        sent += len(chunk)
    return sent


def probe(runtime, ready, seconds):
    wait_for(ready.is_file, 18, "display_ack")
    with tempfile.TemporaryDirectory(prefix="steaming-audio-", dir=runtime) as name, ExitStack() as stack:
        directory = Path(name)
        pulse_directory = directory / "pulse"
        pulse_directory.mkdir(mode=0o700)
        env = {**os.environ, "HOME": name, "XDG_RUNTIME_DIR": name, "PIPEWIRE_RUNTIME_DIR": name,
               "XDG_CONFIG_HOME": str(directory / "config"), "XDG_STATE_HOME": str(directory / "state"),
               "XDG_CACHE_HOME": str(directory / "cache"), "PULSE_RUNTIME_PATH": str(pulse_directory),
               "PULSE_SERVER": f"unix:{pulse_directory / 'native'}"}
        tone = directory / "tone.pcm"
        tone.write_bytes(tone_bytes(seconds))

        start(stack, env, "/usr/bin/pipewire")
        wait_for((directory / "pipewire-0").is_socket, 4, "pipewire_ready")
        start(stack, env, "/usr/bin/wireplumber")
        start(stack, env, "/usr/bin/pipewire-pulse")
        wait_for(lambda: pulse(env, "info") is not None, 5, "pulse_ready")
        if not pulse(env, "load-module", "module-null-sink", f"sink_name={SINK}", "format=s16le",
                     "rate=48000", "channels=2", "channel_map=front-left,front-right"):
            raise ProofFailure("null_sink")
        monitor = f"{SINK}.monitor"
        wait_for(lambda: monitor in (pulse(env, "list", "short", "sources") or ""), 3, "monitor_ready")

        capture = start(stack, env, "/usr/bin/parec", "--record", f"--device={monitor}", *PCM,
                        stdout=subprocess.PIPE)
        wait_for(lambda: bool((pulse(env, "list", "short", "source-outputs") or "").strip()), 3, "capture_ready")
        log("capture_ready")
        with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as stream:
            stream.settimeout(3)
            try:
                stream.connect((socket.VMADDR_CID_HOST, PORT))
            except OSError as error:
                raise ProofFailure(f"vsock_connect errno={error.errno or 0}") from error
            stream.settimeout(0.5)
            stream.sendall(HEADER)
            log("streaming")
            playback = start(stack, env, "/usr/bin/parec", "--playback", f"--device={SINK}", *PCM, str(tone))
            try:
                sent = send_pcm(stream, capture.stdout.fileno(), RATE * FRAME.size * (seconds + 2), seconds + 4)
            except (BrokenPipeError, ConnectionResetError):
                log("peer_closed")
                return 0
            if playback.poll() not in (0, None) or sent < RATE * FRAME.size // 2:
                raise ProofFailure("capture")
            log(f"sent bytes={sent}")
    return 0


def main():
    if (len(sys.argv) not in (2, 3) or (len(sys.argv) == 3 and sys.argv[2] != "8") or
            os.getuid() != 1000 or not os.environ.get("XDG_RUNTIME_DIR")):
        log("failed phase=session_identity")
        return 1
    signal.signal(signal.SIGTERM, cancel)
    try:
        return probe(Path(os.environ["XDG_RUNTIME_DIR"]), Path(sys.argv[1]), 8 if len(sys.argv) == 3 else 2)
    except Cancelled:
        log("stopped")
        return 0
    except ProofFailure as error:
        log(f"failed phase={error}")
    except OSError as error:
        log(f"failed phase=transport_or_daemon errno={error.errno or 0}")
    except subprocess.SubprocessError:
        log("failed phase=daemon_command")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
