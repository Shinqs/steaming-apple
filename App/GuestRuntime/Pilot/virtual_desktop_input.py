"""Expose virtual keyboard and pointer devices to the SteamOS session."""

from contextlib import ExitStack, contextmanager
import fcntl
import os
from pathlib import Path
import re
import time

from virtual_gamepad import (EV_KEY, SETUP, UI_DEV_CREATE, UI_DEV_SETUP, UI_SET_EVBIT,
                             UI_SET_KEYBIT, VERSION, open_uinput, request)

EV_REL = 2
UI_SET_RELBIT = request(1, 102, VERSION.size)
UI_GET_SYSNAME = request(2, 44, 80)
SYS_INPUT = Path("/sys/devices/virtual/input")
DEVICES = (
    ("Steaming Apple Virtual Keyboard", range(1, 112), ()),
    ("Steaming Apple Virtual Mouse", (0x110, 0x111, 0x112), (0, 1, 8)),
)


def register_device(resources, name, keys, relative_axes):
    descriptor = open_uinput()
    resources.callback(os.close, descriptor)
    fcntl.ioctl(descriptor, UI_SET_EVBIT, EV_KEY)
    for key in keys:
        fcntl.ioctl(descriptor, UI_SET_KEYBIT, key)
    if relative_axes:
        fcntl.ioctl(descriptor, UI_SET_EVBIT, EV_REL)
        for axis in relative_axes:
            fcntl.ioctl(descriptor, UI_SET_RELBIT, axis)
    # BUS_VIRTUAL, with our own generic device identity.
    fcntl.ioctl(descriptor, UI_DEV_SETUP, SETUP.pack(0x06, 0, 1, 1, name.encode("ascii"), 0))
    fcntl.ioctl(descriptor, UI_DEV_CREATE)
    sysname = fcntl.ioctl(descriptor, UI_GET_SYSNAME, bytes(80)).split(b"\0", 1)[0]
    if not re.fullmatch(rb"input[0-9]+", sysname):
        raise OSError("Unrecognized virtual input device path")
    return SYS_INPUT / sysname.decode("ascii")


def event_node_is_readable(device):
    return any(os.access(Path("/dev/input") / node.name, os.R_OK) for node in device.glob("event*"))


@contextmanager
def virtual_desktop_input():
    # Keep both devices alive for the Gaming session. The caller waits for udev
    # before the stock Steam process is started. The early probe can check once.
    with ExitStack() as resources:
        try:
            devices = [register_device(resources, *device) for device in DEVICES]
        except OSError:
            resources.close()
            devices = []

        def wait_until_readable(*, wait=True):
            deadline = time.monotonic() + 2
            ready = False
            try:
                while devices and (not wait or time.monotonic() < deadline):
                    ready = all(event_node_is_readable(device) for device in devices)
                    if ready or not wait:
                        break
                    time.sleep(0.05)
            except OSError:
                resources.close()
            if wait or ready:
                print(f"STEAMINGAPPLE_GAMING_INPUT={'ready' if ready else 'unavailable'}", flush=True)
            return ready

        yield wait_until_readable
