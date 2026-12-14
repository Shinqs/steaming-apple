"""Expose bounded controller state to SteamOS through Linux uinput."""

import fcntl
import os
import struct


MAGIC = b"SAC1"
DISCONNECT, CONNECT, BUTTONS, LEFT_STICK, RIGHT_STICK, TRIGGERS, NEUTRAL = range(7)
SLOTS = 4
DEVICE_NAME = "Steaming Apple Controller"

# Use the standard generic SDL BTN_A/B/X/Y mapping and a single ABS_HAT0 D-pad.
EV_SYN, EV_KEY, EV_ABS = 0, 1, 3
BUTTON_CODES = (0x130, 0x131, 0x133, 0x134, 0x136, 0x137,
                0x13A, 0x13B, 0x13C, 0x13D, 0x13E)
ABS_X, ABS_Y, ABS_Z, ABS_RX, ABS_RY, ABS_RZ = range(6)
ABS_HAT0X, ABS_HAT0Y = 0x10, 0x11
AXIS_RANGES = {
    ABS_X: (-32767, 32767), ABS_Y: (-32767, 32767),
    ABS_RX: (-32767, 32767), ABS_RY: (-32767, 32767),
    ABS_Z: (0, 32767), ABS_RZ: (0, 32767),
    ABS_HAT0X: (-1, 1), ABS_HAT0Y: (-1, 1),
}
AXIS_PAIRS = {LEFT_STICK: (ABS_X, ABS_Y), RIGHT_STICK: (ABS_RX, ABS_RY), TRIGGERS: (ABS_Z, ABS_RZ)}

# Linux asm-generic/ioctl.h and uinput.h. This receiver runs in the ARM64 Linux guest.
EVENT = struct.Struct("@llHHi")
SETUP = struct.Struct("@HHHH80sI")
ABS_SETUP = struct.Struct("@H2xiiiiii")
VERSION = struct.Struct("@I")


def request(direction, number, size=0):
    return direction << 30 | size << 16 | ord("U") << 8 | number


UI_DEV_CREATE = request(0, 1)
UI_DEV_DESTROY = request(0, 2)
UI_DEV_SETUP = request(1, 3, SETUP.size)
UI_ABS_SETUP = request(1, 4, ABS_SETUP.size)
UI_GET_VERSION = request(2, 45, VERSION.size)
UI_SET_EVBIT = request(1, 100, VERSION.size)
UI_SET_KEYBIT = request(1, 101, VERSION.size)
UI_SET_ABSBIT = request(1, 103, VERSION.size)


def open_uinput():
    return os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK | os.O_CLOEXEC | os.O_NOFOLLOW)


def uinput_available():
    try:
        fd = open_uinput()
        try:
            version = fcntl.ioctl(fd, UI_GET_VERSION, bytes(VERSION.size))
            return VERSION.unpack(version)[0] >= 5
        finally:
            os.close(fd)
    except OSError:
        return False


def unpack_values(action, slot, value):
    if not 0 <= slot < SLOTS or not 0 <= action <= NEUTRAL:
        raise ValueError("Invalid controller action or slot")
    if action in (CONNECT, DISCONNECT, NEUTRAL):
        if value:
            raise ValueError("Unexpected value in controller control packet")
        return ()
    if action == BUTTONS:
        if value > 0x7FFF:
            raise ValueError("Invalid controller button mask")
        return (value,)
    if action == TRIGGERS:
        unpacked = struct.unpack("<HH", value.to_bytes(4, "little"))
        if any(axis > 32767 for axis in unpacked):
            raise ValueError("Invalid controller trigger value")
    else:
        unpacked = struct.unpack("<hh", value.to_bytes(4, "little"))
        if -32768 in unpacked:
            raise ValueError("Invalid controller stick value")
    return unpacked


class VirtualGamepad:
    def __init__(self):
        self.fd = open_uinput()
        self.buttons = 0
        self.axes = dict.fromkeys(AXIS_RANGES, 0)
        try:
            fcntl.ioctl(self.fd, UI_SET_EVBIT, EV_KEY)
            fcntl.ioctl(self.fd, UI_SET_EVBIT, EV_ABS)
            for code in BUTTON_CODES:
                fcntl.ioctl(self.fd, UI_SET_KEYBIT, code)
            for code, (minimum, maximum) in AXIS_RANGES.items():
                fcntl.ioctl(self.fd, UI_SET_ABSBIT, code)
                fcntl.ioctl(self.fd, UI_ABS_SETUP, ABS_SETUP.pack(code, 0, minimum, maximum, 0, 0, 0))
            # BUS_VIRTUAL. Use our own generic device identity rather than a physical controller ID.
            fcntl.ioctl(self.fd, UI_DEV_SETUP, SETUP.pack(0x06, 0, 1, 1, DEVICE_NAME.encode("ascii"), 0))
            fcntl.ioctl(self.fd, UI_DEV_CREATE)
        except BaseException:
            os.close(self.fd)
            raise

    def button_events(self, mask):
        changed = mask ^ self.buttons
        for bit, code in enumerate(BUTTON_CODES):
            if changed & (1 << bit):
                yield EV_KEY, code, (mask >> bit) & 1
        self.buttons = mask
        left = (mask >> 13) & 1
        right = (mask >> 14) & 1
        up = (mask >> 11) & 1
        down = (mask >> 12) & 1
        yield from self.axis_events(((ABS_HAT0X, right - left), (ABS_HAT0Y, down - up)))

    def axis_events(self, values):
        for code, value in values:
            if self.axes[code] != value:
                self.axes[code] = value
                yield EV_ABS, code, value

    def send(self, events):
        data = bytearray()
        for kind, code, value in events:
            data.extend(EVENT.pack(0, 0, kind, code, value))
        if data:
            data.extend(EVENT.pack(0, 0, EV_SYN, 0, 0))
            if os.write(self.fd, data) != len(data):
                raise OSError("Incomplete uinput event")

    def update(self, action, values):
        if action == BUTTONS:
            self.send(self.button_events(*values))
        else:
            self.send(self.axis_events(zip(AXIS_PAIRS[action], values)))

    def neutral(self):
        def events():
            yield from self.button_events(0)
            yield from self.axis_events((code, 0) for code in AXIS_RANGES)

        self.send(events())

    def close(self):
        try:
            try:
                self.neutral()
            finally:
                fcntl.ioctl(self.fd, UI_DEV_DESTROY)
        finally:
            os.close(self.fd)


class Gamepads:
    def __init__(self, enabled, factory=VirtualGamepad, probe=uinput_available):
        self.devices = {}
        self.factory = factory
        self.available = enabled and probe()
        self.failed_slots = set()
        if enabled:
            print("STEAMPLASMA_GAMEPAD_FORWARDING=" + ("ready" if self.available else "unavailable"), flush=True)

    def packet(self, action, slot, value):
        values = unpack_values(action, slot, value)
        if not self.available:
            return
        if action == DISCONNECT:
            self.disconnect(slot)
            return
        try:
            device = self.devices.get(slot)
            if action == CONNECT:
                if device is None and slot not in self.failed_slots:
                    self.devices[slot] = self.factory()
                    print(f"STEAMPLASMA_GAMEPAD_ATTACHED slot={slot}", flush=True)
            elif device is not None:
                if action == NEUTRAL:
                    device.neutral()
                else:
                    device.update(action, values)
        except OSError:
            self.disconnect(slot)
            self.failed_slots.add(slot)
            print(f"STEAMPLASMA_GAMEPAD_UNAVAILABLE slot={slot}", flush=True)

    def disconnect(self, slot):
        device = self.devices.pop(slot, None)
        self.failed_slots.discard(slot)
        if device is not None:
            try:
                device.close()
            except OSError:
                # The descriptor is always closed; the kernel removes the virtual device.
                pass
            print(f"STEAMPLASMA_GAMEPAD_DETACHED slot={slot}", flush=True)

    def close(self):
        for slot in tuple(self.devices):
            self.disconnect(slot)
