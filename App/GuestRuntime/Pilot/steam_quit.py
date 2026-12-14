"""One negotiated, ordinary exit of the Steam client owned by this guest session."""

import os
from pathlib import Path
import subprocess
import threading
import time

PROC = Path("/proc")
OWNER = 1000
DEADLINE_SECONDS = 5.25


def process_counts(uid, group, native):
    clients = helpers = 0
    for process in PROC.iterdir():
        if not process.name.isdecimal():
            continue
        try:
            if process.stat().st_uid != uid:
                continue
            name = (process / "comm").read_bytes().strip()
            if name not in (b"steam", b"steamwebhelper"):
                continue
            memberships = (process / "cgroup").read_bytes().splitlines()
            if not any(value == group or value.startswith(group + b"/") for value in memberships):
                continue
            state = (process / "stat").read_bytes().rsplit(b")", 1)[-1].split()
            if not state or state[0] in (b"Z", b"X"):
                continue
            if name == b"steam":
                if (process / "exe").resolve(strict=True) == native:
                    clients += 1
            else:
                helpers += 1
        except (OSError, RuntimeError):
            continue
    return clients, helpers


class SteamQuitRequest:
    """Start work only on the one explicitly negotiated request."""

    def __init__(self):
        if os.getuid() != OWNER or not os.environ.get("DISPLAY") or not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
            raise ValueError("steam_quit_user_session")
        groups = (PROC / "self/cgroup").read_bytes().splitlines()
        self.group = next((value for value in groups if value.startswith(b"0::")), None)
        if not self.group or self.group == b"0::/":
            raise ValueError("steam_quit_session_scope")
        self.requested = False

    def request(self, token):
        if self.requested:
            return
        self.requested = True
        try:
            threading.Thread(target=self.complete, args=(token,), daemon=True).start()
        except RuntimeError:
            self.report(token, "unavailable", 0)

    @staticmethod
    def report(token, result, elapsed):
        print(f"STEAMINGAPPLE_PILOT_STEAM_QUIT_RESULT token={token} state={result} elapsed_ms={elapsed}",
              flush=True)

    def complete(self, token):
        start = time.monotonic()
        try:
            result = self.quit(start + DEADLINE_SECONDS)
        except (OSError, RuntimeError):
            result = "unavailable"
        self.report(token, result, round((time.monotonic() - start) * 1000))

    def quit(self, deadline):
        native = Path.home() / ".local/share/Steam/steamrtarm64/steam"
        if not native.is_file() or native.resolve(strict=True) != native:
            return "not_running"
        if not process_counts(OWNER, self.group, native)[0]:
            return "not_running"
        env = os.environ.copy()
        runtime = env.get("XDG_RUNTIME_DIR")
        if runtime:
            pulse = Path(runtime) / "pulse/native"
            if pulse.is_socket():
                env["PULSE_SERVER"] = f"unix:{pulse}"
                env["PULSE_SINK"] = "steaming_apple"
        command = subprocess.Popen(
            ["/usr/bin/steam", "-shutdown"], stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
        while time.monotonic() < deadline:
            reply = command.poll()
            if reply is not None and reply != 0:
                return "request_failed"
            if reply == 0 and process_counts(OWNER, self.group, native) == (0, 0):
                return "confirmed"
            time.sleep(min(0.10, max(0, deadline - time.monotonic())))
        return "timeout"
