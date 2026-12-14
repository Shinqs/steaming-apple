"""Send bounded XFixes cursor images over the reverse input stream."""

import ctypes as c
import os
import select
import socket
import struct
import threading
import time


HEADER = struct.Struct('<4sHHHHI')
MAGIC = b'SCS1'
MAX_SIZE = 128
ARROW = HEADER.pack(MAGIC, 0, 0, 0, 0, 0)
HELLO = HEADER.pack(b'SCH1', 0, 0, 0, 0, 0)


def announce(stream):
    try:
        return stream.send(HELLO, socket.MSG_DONTWAIT) == len(HELLO)
    except OSError:
        return False


class Cookie(c.Structure):
    _fields_ = [('sequence', c.c_uint)]


class ScreenIterator(c.Structure):
    _fields_ = [('data', c.POINTER(c.c_uint32)), ('remaining', c.c_int), ('index', c.c_int)]


class Extension(c.Structure):
    _fields_ = [('name', c.c_char_p), ('global_id', c.c_int)]


class ExtensionReply(c.Structure):
    _fields_ = [('type', c.c_uint8), ('pad', c.c_uint8), ('sequence', c.c_uint16),
                ('length', c.c_uint32), ('present', c.c_uint8), ('major', c.c_uint8),
                ('first_event', c.c_uint8)]


class VersionReply(c.Structure):
    _fields_ = [('header', c.c_uint8 * 8), ('major', c.c_uint32), ('minor', c.c_uint32)]


class ImageReply(c.Structure):
    _fields_ = [('header', c.c_uint32), ('length', c.c_uint32), ('position', c.c_int16 * 2),
                ('width', c.c_uint16), ('height', c.c_uint16), ('hot_x', c.c_uint16),
                ('hot_y', c.c_uint16), ('serial', c.c_uint32)]


def bind(library, name, result, *arguments):
    function = getattr(library, name)
    function.restype = result
    function.argtypes = arguments
    return function


class XFixes:
    def __init__(self):
        xcb = c.CDLL('libxcb.so.1')
        fixes = c.CDLL('libxcb-xfixes.so.0')
        pointer, u32 = c.c_void_p, c.c_uint32
        error_out = c.POINTER(pointer)
        self.free = bind(c.CDLL(None), 'free', None, pointer)
        self.disconnect = bind(xcb, 'xcb_disconnect', None, pointer)
        self.has_error = bind(xcb, 'xcb_connection_has_error', c.c_int, pointer)
        screen_index = c.c_int()
        self.connection = bind(xcb, 'xcb_connect', pointer, c.c_char_p, c.POINTER(c.c_int))(None, c.byref(screen_index))
        try:
            if not self.connection or self.has_error(self.connection):
                raise RuntimeError('X11 cursor connection unavailable')
            setup = bind(xcb, 'xcb_get_setup', pointer, pointer)(self.connection)
            screens = bind(xcb, 'xcb_setup_roots_iterator', ScreenIterator, pointer)(setup)
            next_screen = bind(xcb, 'xcb_screen_next', None, c.POINTER(ScreenIterator))
            for _ in range(screen_index.value):
                if screens.remaining <= 0:
                    break
                next_screen(c.byref(screens))
            if screens.remaining <= 0 or not screens.data:
                raise RuntimeError('X11 cursor screen unavailable')
            extension = Extension.in_dll(fixes, 'xcb_xfixes_id')
            get_extension = bind(xcb, 'xcb_get_extension_data', c.POINTER(ExtensionReply), pointer, c.POINTER(Extension))
            capabilities = get_extension(self.connection, c.byref(extension))
            if not capabilities or not capabilities.contents.present:
                raise RuntimeError('XFixes unavailable')
            self.notify = capabilities.contents.first_event + 1  # XFixesCursorNotify = 1.
            version = bind(fixes, 'xcb_xfixes_query_version', Cookie, pointer, u32, u32)(self.connection, 1, 0)
            read_version = bind(fixes, 'xcb_xfixes_query_version_reply', c.POINTER(VersionReply), pointer, Cookie, error_out)
            error = pointer()
            reply = read_version(self.connection, version, c.byref(error))
            try:
                if not reply or error.value or reply.contents.major < 1:
                    raise RuntimeError('XFixes cursor version unavailable')
            finally:
                self.free(reply)
                self.free(error)
            subscribe = bind(fixes, 'xcb_xfixes_select_cursor_input_checked', Cookie, pointer, u32, u32)
            check = bind(xcb, 'xcb_request_check', pointer, pointer, Cookie)
            failure = check(self.connection, subscribe(self.connection, screens.data[0], 1))
            if failure:
                self.free(failure)
                raise RuntimeError('XFixes cursor subscription failed')
            self.descriptor = bind(xcb, 'xcb_get_file_descriptor', c.c_int, pointer)(self.connection)
            if self.descriptor < 0:
                raise RuntimeError('XFixes cursor descriptor unavailable')
            self.poll_event = bind(xcb, 'xcb_poll_for_event', c.POINTER(c.c_uint8), pointer)
            self.get_image = bind(fixes, 'xcb_xfixes_get_cursor_image', Cookie, pointer)
            self.read_image = bind(fixes, 'xcb_xfixes_get_cursor_image_reply', c.POINTER(ImageReply), pointer, Cookie, error_out)
            self.pixels = bind(fixes, 'xcb_xfixes_get_cursor_image_cursor_image', pointer, c.POINTER(ImageReply))
            self.serial = None
        except BaseException:
            if self.connection:
                self.disconnect(self.connection)
            raise

    def events(self):
        changed = False
        for _ in range(32):
            event = self.poll_event(self.connection)
            if not event:
                if self.has_error(self.connection):
                    raise RuntimeError('XFixes cursor connection closed')
                return changed, False
            try:
                changed |= (event[0] & 127) == self.notify
            finally:
                self.free(event)
        return changed, True

    def next_shape(self):
        error = c.c_void_p()
        reply = self.read_image(self.connection, self.get_image(self.connection), c.byref(error))
        try:
            if not reply or error.value:
                self.serial = None
                return ARROW
            shape = reply.contents
            if self.serial == shape.serial:
                return None
            self.serial = shape.serial
            if not valid_shape(shape.width, shape.height, shape.hot_x, shape.hot_y, shape.length):
                return ARROW
            image = self.pixels(reply)
            if not image:
                return ARROW
            # Both guests and hosts are little-endian. XFixes CARD32 ARGB becomes BGRA on the wire.
            return HEADER.pack(MAGIC, shape.width, shape.height, shape.hot_x, shape.hot_y, shape.serial) + \
                c.string_at(image, shape.length * 4)
        finally:
            self.free(reply)
            self.free(error)

    def close(self):
        self.disconnect(self.connection)


def valid_shape(width, height, hot_x, hot_y, words):
    return (0 < width <= MAX_SIZE and 0 < height <= MAX_SIZE and 0 <= hot_x < width
            and 0 <= hot_y < height and words == width * height)


class LatestShape:
    def __init__(self):
        self.current = None
        self.next = None
        self.offset = 0

    def put(self, shape):
        if self.offset:
            self.next = shape
        else:
            self.current = shape

    def flush(self, stream):
        try:
            sent = stream.send(memoryview(self.current)[self.offset:], socket.MSG_DONTWAIT)
        except (BlockingIOError, InterruptedError):
            return
        if sent <= 0:
            raise OSError('cursor receiver closed')
        self.offset += sent
        if self.offset == len(self.current):
            self.current, self.next = self.next, None
            self.offset = 0


class CursorShapes:
    def __init__(self, stream, source=XFixes):
        reader, self.stop_write = os.pipe()
        try:
            self.thread = threading.Thread(target=self.run, args=(reader, stream, source), daemon=True)
            self.thread.start()
        except BaseException:
            os.close(reader)
            os.close(self.stop_write)
            raise

    def close(self):
        try:
            os.close(self.stop_write)  # EOF wakes select; the input socket remains usable until normal shutdown.
        finally:
            self.thread.join(timeout=0.15)

    @staticmethod
    def run(stop, stream, source):
        observer = None
        outgoing = LatestShape()
        try:
            observer = source()
            print('STEAMINGAPPLE_PILOT_CURSOR_SHAPES=ready', flush=True)
            dirty = True
            while True:
                changed, buffered = observer.events()
                if dirty or changed:
                    dirty = False
                    record = observer.next_shape()
                    if record is not None:
                        outgoing.put(record)
                watched = [stream] if outgoing.current is not None else []
                readable, writable, _ = select.select([stop, observer.descriptor], watched, [], 0 if buffered else None)
                if stop in readable:
                    return
                if stream in writable:
                    outgoing.flush(stream)
        except (OSError, ValueError, RuntimeError, AttributeError):
            # A shape-channel fault never tears down keyboard or pointer input.
            print('STEAMINGAPPLE_PILOT_CURSOR_SHAPES=unavailable', flush=True)
            outgoing.put(ARROW)
            deadline = time.monotonic() + 0.4
            try:
                while outgoing.current is not None:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        break
                    stopped, writable, _ = select.select([stop], [stream], [], remaining)
                    if stopped or not writable:
                        break
                    outgoing.flush(stream)
            except OSError:
                pass
        finally:
            if observer is not None:
                observer.close()
            os.close(stop)
