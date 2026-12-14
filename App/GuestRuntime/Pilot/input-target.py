#!/usr/bin/python3
"""Paint a test pixel when the dedicated X11 window receives each input sample."""

import ctypes as c
import os
from pathlib import Path
import sys

MOTION, BUTTON_PRESS, BUTTON_RELEASE, EXPOSE = 6, 4, 5, 12
SAMPLES = (
    (MOTION, 120, 120, 0xE93F57),
    (MOTION, 160, 150, 0x3ED6A2),
    (MOTION, 200, 180, 0x579AFF),
    (BUTTON_PRESS, 240, 210, 0xEFA939),
)
BACKGROUND = 0x202020
SAMPLE_COUNT = 8 * len(SAMPLES)


class WindowAttributes(c.Structure):
    _fields_ = [
        ("background_pixmap", c.c_ulong), ("background_pixel", c.c_ulong),
        ("border_pixmap", c.c_ulong), ("border_pixel", c.c_ulong),
        ("bit_gravity", c.c_int), ("win_gravity", c.c_int), ("backing_store", c.c_int),
        ("backing_planes", c.c_ulong), ("backing_pixel", c.c_ulong), ("save_under", c.c_int),
        ("event_mask", c.c_long), ("do_not_propagate_mask", c.c_long), ("override_redirect", c.c_int),
        ("colormap", c.c_ulong), ("cursor", c.c_ulong),
    ]


class PointerEvent(c.Structure):
    _fields_ = [
        ("kind", c.c_int), ("serial", c.c_ulong), ("sent", c.c_int), ("display", c.c_void_p),
        ("window", c.c_ulong), ("root", c.c_ulong), ("subwindow", c.c_ulong), ("time", c.c_ulong),
        ("x", c.c_int), ("y", c.c_int), ("root_x", c.c_int), ("root_y", c.c_int),
        ("state", c.c_uint), ("button", c.c_uint), ("same_screen", c.c_int),
    ]


class Event(c.Union):
    _fields_ = [("kind", c.c_int), ("pointer", PointerEvent), ("storage", c.c_long * 24)]


def bind(library, name, result, *arguments):
    function = getattr(library, name)
    function.restype = result
    function.argtypes = arguments
    return function


def run(ready):
    if os.getuid() != 1000 or not os.environ.get("DISPLAY"):
        raise ValueError("The target requires the unprivileged pilot display")
    x11 = c.CDLL("libX11.so.6")
    display, window, gc = c.c_void_p, c.c_ulong, c.c_void_p
    integer, unsigned = c.c_int, c.c_uint
    connection = bind(x11, "XOpenDisplay", display, c.c_char_p)(None)
    if not connection:
        raise RuntimeError("Unable to open the pilot X11 display")
    close = bind(x11, "XCloseDisplay", integer, display)
    try:
        root = bind(x11, "XDefaultRootWindow", window, display)(connection)
        create = bind(x11, "XCreateSimpleWindow", window, display, window, integer, integer,
                      unsigned, unsigned, unsigned, c.c_ulong, c.c_ulong)
        target = create(connection, root, 16, 16, 320, 240, 0, 0, BACKGROUND)
        if not target:
            raise RuntimeError("Unable to create the pilot input target")
        attributes = WindowAttributes(override_redirect=1)
        change = bind(x11, "XChangeWindowAttributes", integer, display, window, c.c_ulong, c.POINTER(WindowAttributes))
        change(connection, target, 1 << 9, c.byref(attributes))  # CWOverrideRedirect keeps root geometry fixed.
        select = bind(x11, "XSelectInput", integer, display, window, c.c_long)
        select(connection, target, (1 << 6) | (1 << 2) | (1 << 3) | (1 << 15))
        graphics = bind(x11, "XCreateGC", gc, display, window, c.c_ulong, c.c_void_p)(connection, target, 0, None)
        if not graphics:
            raise RuntimeError("Unable to create the pilot target graphics context")
        color_pixel = bind(x11, "XSetForeground", integer, display, gc, c.c_ulong)
        fill = bind(x11, "XFillRectangle", integer, display, window, gc, integer, integer, unsigned, unsigned)
        sync = bind(x11, "XSync", integer, display, integer)
        next_event = bind(x11, "XNextEvent", integer, display, c.POINTER(Event))
        bind(x11, "XMapRaised", integer, display, window)(connection, target)

        def paint(color):
            color_pixel(connection, graphics, color)
            fill(connection, target, graphics, 0, 0, 48, 32)
            sync(connection, 0)

        color, index = BACKGROUND, 0
        paint(color)
        ready.touch(exist_ok=False)
        print("STEAMINGAPPLE_PILOT_INPUT_TARGET=ready", flush=True)
        event = Event()
        waiting_release = False
        while True:
            next_event(connection, c.byref(event))
            pointer = event.pointer
            position = (pointer.root_x, pointer.root_y)
            if event.kind == EXPOSE:
                paint(color)
            elif waiting_release:
                if event.kind == BUTTON_RELEASE and position == (240, 210) and pointer.button == 1:
                    waiting_release = False
            elif index < SAMPLE_COUNT:
                kind, x, y, expected_color = SAMPLES[index % len(SAMPLES)]
                if (event.kind == kind and position == (x, y)
                        and (kind != BUTTON_PRESS or pointer.button == 1)):
                    color = expected_color
                    paint(color)
                    waiting_release = kind == BUTTON_PRESS
                    index += 1
                    print(f"STEAMINGAPPLE_PILOT_INPUT_SAMPLE={index}", flush=True)
    finally:
        close(connection)


if __name__ == "__main__":
    try:
        run(Path(sys.argv[1]))
    except (OSError, RuntimeError, ValueError):
        print("STEAMINGAPPLE_PILOT_INPUT_TARGET=failed", flush=True)
        raise SystemExit(1)
