#!/usr/bin/python3
"""Forward fixed input packets from the local VM host to the SteamOS X11 display."""

from contextlib import closing
import ctypes as c
import os
from pathlib import Path
import socket
import stat
import struct
import sys

from virtual_gamepad import Gamepads, MAGIC as GAMEPAD_MAGIC


PACKET = struct.Struct("<4sIII")
CURSOR_REQUEST = b"SCP1"
STEAM_QUIT_REQUEST = b"SQS1"
RELATIVE_MAGIC = b"SAR1"
RELATIVE_DELTAS = struct.Struct("<ii")
WIDTH, HEIGHT = 1280, 800
HOST_CID, PORT = 2, 7120
RELEASE_ALL = 7
BUTTON_ACTIONS = {1: (1, True), 2: (1, False), 3: (3, True), 4: (3, False),
                  5: (2, True), 6: (2, False)}
WHEEL_BUTTONS = {8: 4, 9: 5, 10: 6, 11: 7}
KEY_ACTIONS = {12: True, 13: False}


def relative_mouse_supported(marker):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
    try:
        descriptor = os.open(marker, flags)
        with os.fdopen(descriptor, "rb") as record:
            info = os.fstat(record.fileno())
            return (stat.S_ISREG(info.st_mode) and not info.st_mode & 0o022 and info.st_nlink == 1
                    and record.read(len(RELATIVE_MAGIC) + 2) == RELATIVE_MAGIC + b"\n")
    except OSError:
        return False


def read_packet(stream, display_size=(WIDTH, HEIGHT), *, cursor_shapes=False, steam_quit=False, relative_mouse=False):
    data = bytearray()
    while len(data) < PACKET.size:
        chunk = stream.recv(PACKET.size - len(data))
        if not chunk:
            if data:
                raise ValueError("Truncated input packet")
            return None
        data.extend(chunk)

    magic, action, x, y = PACKET.unpack(data)
    if magic == GAMEPAD_MAGIC:
        return magic, action, x, y
    if cursor_shapes and magic == CURSOR_REQUEST:
        if action or x or y:
            raise ValueError("Invalid cursor shape request")
        return magic, action, x, y
    if steam_quit and magic == STEAM_QUIT_REQUEST:
        if not action or x or y:
            raise ValueError("Invalid Steam quit request")
        return magic, action, x, y
    if magic == RELATIVE_MAGIC:
        if not relative_mouse:
            raise ValueError("Relative mouse is unavailable for this profile")
        if action == 0:
            x, y = RELATIVE_DELTAS.unpack_from(data, PACKET.size - RELATIVE_DELTAS.size)
            if not (-32768 <= x <= 32767 and -32768 <= y <= 32767):
                raise ValueError("Relative motion is outside the XTEST signed range")
        elif x or y or (action not in BUTTON_ACTIONS and action not in WHEEL_BUTTONS):
            raise ValueError("Invalid position-free pointer packet")
        return magic, action, x, y
    if magic != b"SAI2" or action > 13:
        raise ValueError("Invalid input packet")
    if action == RELEASE_ALL:
        if x or y:
            raise ValueError("Invalid release packet")
    elif action in KEY_ACTIONS:
        if not 8 <= x <= 255 or y:
            raise ValueError("Invalid key packet")
    elif x >= display_size[0] or y >= display_size[1]:
        raise ValueError("Pointer packet is outside the display")
    return magic, action, x, y


def bind(library, name, result, *arguments):
    function = getattr(library, name)
    function.restype = result
    function.argtypes = arguments
    return function


class X11Input:
    def __init__(self, display_size=(WIDTH, HEIGHT), *, relative_mouse=False):
        self.idle_wake = None
        x11 = c.CDLL("libX11.so.6")
        xtest = c.CDLL("libXtst.so.6")
        display, integer = c.c_void_p, c.c_int
        open_display = bind(x11, "XOpenDisplay", display, c.c_char_p)
        self.close_display = bind(x11, "XCloseDisplay", integer, display)
        self.flush_display = bind(x11, "XFlush", integer, display)
        self.move_pointer = bind(xtest, "XTestFakeMotionEvent", integer, display, integer, integer, integer, c.c_ulong)
        self.move_relative_pointer = None
        if relative_mouse:
            self.move_relative_pointer = bind(xtest, "XTestFakeRelativeMotionEvent", integer,
                                              display, integer, integer, c.c_ulong)
        self.set_pointer_button = bind(xtest, "XTestFakeButtonEvent", integer, display, c.c_uint, integer, c.c_ulong)
        self.set_keyboard_key = bind(xtest, "XTestFakeKeyEvent", integer, display, c.c_uint, integer, c.c_ulong)
        query = bind(xtest, "XTestQueryExtension", integer, display, *(c.POINTER(integer),) * 4)
        default_screen = bind(x11, "XDefaultScreen", integer, display)
        width = bind(x11, "XDisplayWidth", integer, display, integer)
        height = bind(x11, "XDisplayHeight", integer, display, integer)

        self.display = open_display(None)
        if not self.display:
            raise RuntimeError("X11 display is unavailable")
        self.screen = default_screen(self.display)
        details = [integer() for _ in range(4)]
        if not query(self.display, *(c.byref(value) for value in details)):
            self.close()
            raise RuntimeError("xtest_extension")
        if (width(self.display, self.screen), height(self.display, self.screen)) != display_size:
            self.close()
            raise RuntimeError("display_dimensions")

        self.idle_wake_path = os.environ.get("STEAMINGAPPLE_IDLE_WAKE")
        if self.idle_wake_path:
            try:
                self.idle_wake = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
                self.idle_wake.setblocking(False)
            except OSError:
                if self.idle_wake is not None:
                    self.idle_wake.close()
                    self.idle_wake = None

    def motion(self, x, y):
        if not self.move_pointer(self.display, self.screen, x, y, 0):
            raise RuntimeError("XTEST motion failed")

    def relative_motion(self, dx, dy):
        if self.move_relative_pointer is None or not self.move_relative_pointer(self.display, dx, dy, 0):
            raise RuntimeError("XTEST relative motion failed")

    def button(self, number, down):
        if not self.set_pointer_button(self.display, number, int(down), 0):
            raise RuntimeError("XTEST button failed")

    def key(self, number, down):
        if not self.set_keyboard_key(self.display, number, int(down), 0):
            raise RuntimeError("XTEST key failed")

    def flush(self):
        self.flush_display(self.display)
        if self.idle_wake is not None:
            try:
                self.idle_wake.sendto(b"\x01", self.idle_wake_path)
            except OSError:
                # Capture timing remains independent of this optional notification.
                pass

    def close(self):
        try:
            self.close_display(self.display)
        finally:
            if self.idle_wake is not None:
                self.idle_wake.close()


def set_held(held, send, number, down):
    if down == (number in held):
        return
    send(number, down)
    if down:
        held.add(number)
    else:
        held.remove(number)


class HeldInputs:
    def __init__(self, device):
        self.device = device
        self.buttons = set()
        self.keys = set()

    def button(self, number, down):
        set_held(self.buttons, self.device.button, number, down)

    def key(self, number, down):
        set_held(self.keys, self.device.key, number, down)

    def release(self):
        for number in sorted(self.buttons):
            self.button(number, False)
        for number in sorted(self.keys):
            self.key(number, False)
        self.device.flush()


def receive(stream, device, gamepads, display_size=(WIDTH, HEIGHT), *, cursor_shapes=False, steam_quit=None,
            relative_mouse=False):
    held = HeldInputs(device)
    cursor = None
    requested_cursor = False
    if cursor_shapes:
        try:
            from cursor_shape import CursorShapes, announce
            cursor_shapes = announce(stream)
        except (ImportError, OSError):
            cursor_shapes = False
    try:
        while packet := read_packet(stream, display_size, cursor_shapes=cursor_shapes,
                                   steam_quit=steam_quit is not None, relative_mouse=relative_mouse):
            magic, action, x, y = packet
            if magic == STEAM_QUIT_REQUEST:
                steam_quit.request(action)
                continue
            if magic == CURSOR_REQUEST:
                if not requested_cursor:
                    requested_cursor = True
                    try:
                        cursor = CursorShapes(stream)
                    except (ImportError, OSError, RuntimeError):
                        print("STEAMINGAPPLE_PILOT_CURSOR_SHAPES=unavailable", flush=True)
                continue
            if magic == GAMEPAD_MAGIC:
                gamepads.packet(action, x, y)
                continue
            if action == RELEASE_ALL:
                held.release()
                continue
            if action in KEY_ACTIONS:
                held.key(x, KEY_ACTIONS[action])
            elif magic == RELATIVE_MAGIC and action == 0:
                if not (x or y):
                    continue
                device.relative_motion(x, y)
            else:
                if magic != RELATIVE_MAGIC:
                    device.motion(x, y)
                if action in BUTTON_ACTIONS:
                    held.button(*BUTTON_ACTIONS[action])
                elif action in WHEEL_BUTTONS:
                    number = WHEEL_BUTTONS[action]
                    held.button(number, True)
                    held.button(number, False)
            device.flush()
    finally:
        try:
            held.release()
        finally:
            if cursor is not None:
                cursor.close()


def steam_quit_handler():
    marker = Path(__file__).with_name("steam-quit-request")
    try:
        if marker.is_symlink() or marker.read_bytes() != b"SQS1\n":
            return None
        if not marker.with_name("start-steam").is_file():
            return None
        from steam_quit import SteamQuitRequest
        handler = SteamQuitRequest()
    except (ImportError, OSError, ValueError):
        return None
    print("STEAMINGAPPLE_PILOT_STEAM_QUIT_READY=SQS1", flush=True)
    return handler


def main(ready_path=None):
    phase = "x11"
    try:
        display_size = (
            int(os.environ.get("STEAMINGAPPLE_DISPLAY_WIDTH", str(WIDTH))),
            int(os.environ.get("STEAMINGAPPLE_DISPLAY_HEIGHT", str(HEIGHT))),
        )
        if display_size not in {(WIDTH, HEIGHT), (1920, 1200), (2560, 1440), (3840, 2160)}:
            raise ValueError("display_dimensions")
        relative_mouse = relative_mouse_supported(Path(__file__).with_name("relative-mouse"))
        with closing(X11Input(display_size, relative_mouse=relative_mouse)) as device:
            phase = "socket"
            controllers = Path(__file__).with_name("controller-forwarding").is_file()
            with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as stream, closing(Gamepads(controllers)) as gamepads:
                phase = "connect"
                stream.settimeout(5)
                stream.connect((HOST_CID, PORT))
                stream.settimeout(None)
                if ready_path is not None:
                    Path(ready_path).write_text("1\n", encoding="ascii")
                phase = "input"
                print("STEAMPLASMA_POINTER_READY=1", flush=True)
                cursor_marker = Path(__file__).with_name("cursor-shape")
                cursor_shapes = cursor_marker.is_file()
                receive(stream, device, gamepads, display_size, cursor_shapes=cursor_shapes,
                        steam_quit=steam_quit_handler(), relative_mouse=relative_mouse)
    except (OSError, ValueError, RuntimeError, AttributeError) as error:
        print(f"STEAMPLASMA_POINTER_FAILURE_PHASE={phase}", flush=True)
        if isinstance(error, OSError) and error.errno is not None:
            print(f"STEAMPLASMA_POINTER_FAILURE_ERRNO={error.errno}", flush=True)
        if phase == "x11" and str(error) in ("xtest_extension", "display_dimensions"):
            print(f"STEAMPLASMA_POINTER_X11_ERROR={error}", flush=True)
        print("STEAMPLASMA_POINTER_FAILED=1", flush=True)
        return 1
    return 0


if __name__ == "__main__":
    if len(sys.argv) > 2:
        raise SystemExit("Unexpected input receiver argument")
    raise SystemExit(main(sys.argv[1] if len(sys.argv) == 2 else None))
