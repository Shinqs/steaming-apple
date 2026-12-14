#!/usr/bin/python3
"""Verify the synthetic Home marker and run the native unprivileged desktop."""

from contextlib import ExitStack
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time

from observe_plasma import TOOLS, command, real_window_manager, report, session_has, shell_windows

MARKER = ".steaming-apple-pilot-marker"
AUDIO = Path("/run/steaming-lab/alpine/pilot-audio/guest-audio.py")


def verify_persistence(home, expected):
    if not re.fullmatch(rb"[0-9a-f]{32}\n", expected):
        raise ValueError("Invalid synthetic fixture marker")
    marker = home / MARKER
    created = False
    if not os.path.lexists(marker):
        with tempfile.NamedTemporaryFile(dir=home, prefix=f"{MARKER}.") as temp:
            temp.write(expected)
            temp.flush()
            os.fsync(temp.fileno())
            os.link(temp.name, marker)
            created = True
        directory = os.open(home, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    descriptor = os.open(marker, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or stat.S_IMODE(info.st_mode) != 0o600 or stream.read(len(expected) + 1) != expected):
            raise ValueError("The synthetic Home belongs to a different pilot")
    return "created" if created else "retained"


def start_early_audio():
    directory = None
    try:
        directory = tempfile.TemporaryDirectory(prefix="steaming-early-audio.", dir=os.environ["XDG_RUNTIME_DIR"])
        display_ack = Path(directory.name) / "display-ack"
        process = subprocess.Popen([sys.executable, "-B", "-u", AUDIO, display_ack, "--wait-for-display-arm"],
                                   stdin=subprocess.DEVNULL)
    except OSError:
        if directory is not None:
            directory.cleanup()
        return None
    return process, directory


def stop_early_audio(audio):
    if audio is None:
        return
    process, directory = audio
    try:
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
    finally:
        directory.cleanup()


def early_audio_environment(audio, ready):
    if audio is None:
        return None
    process, directory = audio
    if process.poll() is None and ready.is_file():
        print("STEAMOS_STARTUP_EARLY_AUDIO=adopted", flush=True)
        return {**os.environ, "STEAMINGAPPLE_EARLY_AUDIO_DIR": directory.name}
    stop_early_audio(audio)
    print("STEAMOS_STARTUP_EARLY_AUDIO=fallback", flush=True)
    return None


def start_steam(env):
    return subprocess.Popen([sys.executable, "-B", "-u", TOOLS / "pilot-steam.py"],
                            stdin=subprocess.DEVNULL, env=env)


def steam_audio_environment(runtime):
    return {**os.environ, "PULSE_SINK": "steaming_apple",
            "PULSE_SERVER": f"unix:{runtime / 'pulse/native'}"}


def stop_steam(observer):
    if observer is not None and observer.poll() is None:
        observer.terminate()
        try:
            observer.wait(timeout=3)
        except subprocess.TimeoutExpired:
            observer.kill()
            observer.wait()


def stream_desktop(inputs, wait_for_gaming_input, early_audio, steam_already_started):
    steam_observer = None
    desktop = None
    style = TOOLS / "desktop-style.sh"
    appearance = subprocess.Popen(["/usr/bin/sh", style], stdin=subprocess.DEVNULL) if style.is_file() else None
    command = ["/usr/bin/sh", TOOLS / "live-session.sh"]
    try:
        steam_env = None
        if AUDIO.is_file():
            runtime = Path(os.environ["XDG_RUNTIME_DIR"])
            ready = runtime / "steaming-audio-ready"
            desktop = subprocess.Popen(command, env=early_audio_environment(early_audio, ready))
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline and desktop.poll() is None and not ready.is_file():
                time.sleep(0.05)
            if ready.is_file():
                steam_env = steam_audio_environment(runtime)
        if not steam_already_started and (TOOLS / "start-steam").is_file():
            if wait_for_gaming_input is not None:
                wait_for_gaming_input()
            steam_observer = start_steam(steam_env)
        return desktop.wait() if desktop is not None else subprocess.run(command, check=False).returncode
    finally:
        inputs.close()
        stop_steam(steam_observer)
        if desktop is not None and desktop.poll() is None:
            desktop.terminate()
            desktop.wait()
        if appearance is not None and appearance.poll() is None:
            appearance.terminate()
            appearance.wait()


def stop_plasma(plasma):
    # The outer dbus-run-session and Xvfb are still alive at this point.
    address = os.environ["DBUS_SESSION_BUS_ADDRESS"]
    bus = ["/usr/bin/busctl", f"--address={address}", "--auto-start=no", "--timeout=250ms"]
    services = ("org.kde.plasmashell", "org.kde.kded6", "org.kde.ksmserver")
    deadline = time.monotonic() + 1.0

    def call(*arguments):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return None
        try:
            result = subprocess.run([*bus, *arguments], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, text=True, errors="replace",
                                    check=False, timeout=min(remaining, 0.25))
            return result.stdout if result.returncode == 0 else None
        except (OSError, subprocess.TimeoutExpired):
            return None

    # Use KDE's application quit method without activating stopped services.
    # ksmserver's exit also wakes the stock startplasma-x11 session watcher.
    for service in services:
        call("--expect-reply=no", "call", service, "/MainApplication", "org.qtproject.Qt.QCoreApplication", "quit")

    owners = "unknown"
    while time.monotonic() < deadline:
        names = call("call", "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ListNames")
        if names is None:
            break
        owners = "active" if any(f'"{service}"' in names.split() for service in services) else "released"
        if owners == "released" and plasma.poll() is not None:
            break
        time.sleep(min(max(deadline - time.monotonic(), 0), 0.05))

    launcher = "exited"
    if plasma.poll() is None:
        try:
            plasma.terminate()
            plasma.wait(timeout=0.2)
            launcher = "terminated"
        except (OSError, subprocess.TimeoutExpired):
            launcher = "pending"
    print(f"STEAMINGAPPLE_PILOT_PLASMA_STOP=services_{owners} launcher_{launcher}", flush=True)


def desktop_steam_active():
    active = command("/usr/bin/xprop", "-root", "_NET_ACTIVE_WINDOW")
    window = re.search(r"0x[0-9a-fA-F]+", active)
    if not window or window[0] == "0x0":
        return False
    properties = command("/usr/bin/xprop", "-id", window[0], "WM_CLASS", "_NET_WM_NAME",
                         "_NET_WM_STATE", "WM_TRANSIENT_FOR")
    return (re.search(r'^WM_CLASS.*"steam"', properties, re.M | re.I) is not None
            and re.search(r'^_NET_WM_NAME.*= "Steam"\s*$', properties, re.M) is not None
            and "_NET_WM_STATE_FULLSCREEN" not in properties
            and not re.search(r"^WM_TRANSIENT_FOR.*0x0*[1-9a-fA-F]", properties, re.M))


def monitor_steam_only(desktop, steam, width, height):
    from observe_steam import mapped_steam_windows

    misses = 0
    while desktop.poll() is None:
        if steam.poll() is not None:
            if steam.returncode != 0:
                print("STEAMINGAPPLE_KIOSK=closed", flush=True)
                break
            running = bool(command("/usr/bin/pgrep", "-u", str(os.getuid()), "-x", "steam").strip())
            # Ignore ordinary Steam dialogs and foreground games. Catch the desktop
            # Steam window only when the gaming window is actually absent.
            if not running or (desktop_steam_active() and not any(
                    kind in ("STEAM_TITLE", "STEAM_CLASS")
                    for kind, _ in mapped_steam_windows((width, height)))):
                misses += 1
                if misses >= 2:
                    print("STEAMINGAPPLE_KIOSK=closed", flush=True)
                    break
            else:
                misses = 0
        time.sleep(0.65)
    # The host owns the clean shutdown and closes the display connection.
    return desktop.wait()


def run_steam_only(active_mode, width, height):
    # The installed SteamOS image supplies Openbox. Use an empty policy so
    # right-clicking the root window and window-manager shortcuts launch nothing.
    config = """<openbox_config xmlns="http://openbox.org/3.4/rc">
    <desktops><number>1</number></desktops><keyboard/><mouse/><menu/>
    </openbox_config>"""
    with tempfile.TemporaryDirectory(prefix="steaming-kiosk-", dir=os.environ["XDG_RUNTIME_DIR"]) as directory:
        policy = Path(directory) / "openbox.xml"
        policy.write_text(config)
        manager = subprocess.Popen(["/usr/bin/openbox", "--sm-disable", "--config-file", str(policy)],
                                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            from virtual_desktop_input import virtual_desktop_input
            with virtual_desktop_input() as wait_for_input:
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline and manager.poll() is None:
                    root = command("/usr/bin/xprop", "-root", "_NET_SUPPORTING_WM_CHECK")
                    window = re.search(r"0x[0-9a-fA-F]+", root)
                    if window and '"Openbox"' in command("/usr/bin/xprop", "-id", window[0], "_NET_WM_NAME") and (
                            active_mode.search(command("/usr/bin/xrandr", "--current"))):
                        break
                    time.sleep(0.08)
                else:
                    print("STEAMINGAPPLE_PILOT_FAILED=kiosk_window_manager", flush=True)
                    return 1

                display = steam = None
                try:
                    runtime = Path(os.environ["XDG_RUNTIME_DIR"])
                    ready = runtime / "steaming-audio-ready"
                    display = subprocess.Popen(["/usr/bin/sh", TOOLS / "live-session.sh"])
                    if AUDIO.is_file():
                        deadline = time.monotonic() + 3
                        while time.monotonic() < deadline and display.poll() is None and not ready.is_file():
                            time.sleep(0.05)
                    wait_for_input()
                    env = steam_audio_environment(runtime) if ready.is_file() else os.environ.copy()
                    env["BROWSER"] = "/usr/bin/false"
                    steam = start_steam(env)
                    print("STEAMINGAPPLE_KIOSK=ready", flush=True)
                    return monitor_steam_only(display, steam, width, height)
                finally:
                    stop_steam(steam)
                    if display is not None and display.poll() is None:
                        display.terminate()
                        display.wait(timeout=4)
        finally:
            if manager.poll() is None:
                manager.terminate()
                manager.wait(timeout=4)


def run_session():
    if os.getuid() != 1000 or not os.environ.get("DISPLAY") or not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        return 1
    try:
        width = int(os.environ.get("STEAMINGAPPLE_DISPLAY_WIDTH", "1280"))
        height = int(os.environ.get("STEAMINGAPPLE_DISPLAY_HEIGHT", "800"))
        if (width, height) not in {(1280, 800), (1920, 1200), (2560, 1440), (3840, 2160)}:
            raise ValueError("Invalid display dimensions")
    except ValueError:
        print("STEAMINGAPPLE_PILOT_FAILED=display_profile", flush=True)
        return 1
    active_mode = re.compile(rf"^\s+{width}x{height}\s+.*\*", re.MULTILINE)
    try:
        persistence = verify_persistence(Path.home(), (TOOLS / "marker").read_bytes())
    except (OSError, ValueError):
        print("STEAMINGAPPLE_PILOT_FAILED=persistence_marker", flush=True)
        return 1
    print(f"STEAMINGAPPLE_PILOT_PERSISTENCE={persistence}", flush=True)
    kiosk = Path("/run/steaming-lab/alpine/pilot-assets/steam-only")
    if kiosk.is_file() and (TOOLS / "steam-gaming-view").is_file() and (TOOLS / "start-steam").is_file():
        try:
            return run_steam_only(active_mode, width, height)
        except (OSError, subprocess.SubprocessError):
            print("STEAMINGAPPLE_PILOT_FAILED=kiosk_session", flush=True)
            return 1
    plasma = subprocess.Popen(["/usr/bin/startplasma-x11"], stdin=subprocess.DEVNULL,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    inputs = ExitStack()
    gaming = (TOOLS / "steam-gaming-view").is_file()
    early_audio = None
    early_steam = None
    early_steam_attempted = False
    runtime = Path(os.environ["XDG_RUNTIME_DIR"]) if gaming and AUDIO.is_file() else None
    can_prepare_audio = gaming and (TOOLS / "start-steam").is_file() and AUDIO.is_file()
    try:
        started_at = time.monotonic()
        deadline = started_at + 55
        wait_for_gaming_input = None
        # The verified X11 session already has its private user bus. PipeWire can
        # prepare the sink while KWin starts; the full desktop still arms audio.
        if can_prepare_audio:
            early_audio = start_early_audio()
            print(f"STEAMOS_STARTUP_EARLY_AUDIO={'started' if early_audio else 'unavailable'}", flush=True)
        if gaming and (TOOLS / "start-steam").is_file():
            from virtual_desktop_input import virtual_desktop_input
            wait_for_gaming_input = inputs.enter_context(virtual_desktop_input())
        # Keep frequent subprocess checks within the normal Plasma startup window.
        fast_poll_until = started_at + 5
        while time.monotonic() < deadline and plasma.poll() is None:
            if real_window_manager():
                resolution = None
                if session_has("org.kde.plasmashell"):
                    resolution = resolution or command("/usr/bin/xrandr", "--current")
                    windows = dict(shell_windows())
                    if active_mode.search(resolution) and windows.get("DESKTOP") == (width, height):
                        print("STEAMINGAPPLE_PILOT_PLASMA=ready uid=1000", flush=True)
                        report("READY", "1")
                        return stream_desktop(inputs, wait_for_gaming_input, early_audio, early_steam is not None)
                if (not early_steam_attempted and wait_for_gaming_input is not None and early_audio is not None
                        and early_audio[0].poll() is None and (runtime / "steaming-audio-ready").is_file()):
                    resolution = resolution or command("/usr/bin/xrandr", "--current")
                    if active_mode.search(resolution) and wait_for_gaming_input(wait=False):
                        early_steam_attempted = True
                        try:
                            early_steam = start_steam(steam_audio_environment(runtime))
                            print("STEAMOS_STARTUP_EARLY_STEAM=launched", flush=True)
                        except OSError:
                            print("STEAMOS_STARTUP_EARLY_STEAM=fallback", flush=True)
            time.sleep(0.2 if time.monotonic() < fast_poll_until else 0.55)
        print("STEAMINGAPPLE_PILOT_FAILED=plasma_readiness", flush=True)
        return 1
    finally:
        inputs.close()
        try:
            stop_steam(early_steam)
        finally:
            try:
                stop_early_audio(early_audio)
            finally:
                if gaming:
                    stop_plasma(plasma)


if __name__ == "__main__":
    raise SystemExit(run_session())
