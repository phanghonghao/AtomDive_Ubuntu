"""XInput2 takeover events and XTEST clicks on the current X11 display."""

from ctypes import (
    CDLL, POINTER, Structure, Union, byref, c_char_p, c_int, c_ubyte, c_uint,
    c_ulong, c_void_p, cast,
)


RAW_KEY_PRESS = 13
RAW_BUTTON_PRESS = 15
KEY_REPEAT = 1 << 16
XI_ALL_MASTER_DEVICES = 1
GENERIC_EVENT = 35
ESCAPE = 0xFF1B


class EventMask(Structure):
    _fields_ = [("deviceid", c_int), ("mask_len", c_int), ("mask", POINTER(c_ubyte))]


class Cookie(Structure):
    _fields_ = [("type", c_int), ("serial", c_ulong), ("send_event", c_int),
                ("display", c_void_p), ("extension", c_int), ("evtype", c_int),
                ("cookie", c_uint), ("data", c_void_p)]


class Event(Union):
    _fields_ = [("type", c_int), ("cookie", Cookie), ("padding", c_ulong * 24)]


class RawEvent(Structure):
    _fields_ = [("type", c_int), ("serial", c_ulong), ("send_event", c_int),
                ("display", c_void_p), ("extension", c_int), ("evtype", c_int),
                ("time", c_ulong), ("deviceid", c_int), ("sourceid", c_int),
                ("detail", c_int), ("flags", c_int)]


class DeviceInfo(Structure):
    _fields_ = [("deviceid", c_int), ("name", c_char_p), ("use", c_int),
                ("attachment", c_int), ("enabled", c_int), ("num_classes", c_int),
                ("classes", c_void_p)]


def bind(library, name, result, *arguments):
    function = getattr(library, name)
    function.restype = result
    function.argtypes = arguments
    return function


class Input:
    def __init__(self) -> None:
        try:
            self.xlib = CDLL("libX11.so.6")
            self.xi = CDLL("libXi.so.6")
            self.xtest = CDLL("libXtst.so.6")
        except OSError as error:
            raise RuntimeError("Install the X11, XInput2 and XTEST runtime libraries") from error

        self.close_display = bind(self.xlib, "XCloseDisplay", c_int, c_void_p)
        self.display = bind(self.xlib, "XOpenDisplay", c_void_p, c_char_p)(None)
        if not self.display:
            raise RuntimeError("Could not open the X11 display")
        try:
            self.configure()
        except Exception:
            self.close()
            raise

    def configure(self) -> None:
        self.root = bind(self.xlib, "XDefaultRootWindow", c_ulong, c_void_p)(self.display)
        self.fd = bind(self.xlib, "XConnectionNumber", c_int, c_void_p)(self.display)
        self.escape = bind(self.xlib, "XKeysymToKeycode", c_ubyte, c_void_p, c_ulong)(self.display, ESCAPE)
        self.pending = bind(self.xlib, "XPending", c_int, c_void_p)
        self.next_event = bind(self.xlib, "XNextEvent", c_int, c_void_p, POINTER(Event))
        self.get_cookie = bind(self.xlib, "XGetEventData", c_int, c_void_p, POINTER(Cookie))
        self.free_cookie = bind(self.xlib, "XFreeEventData", None, c_void_p, POINTER(Cookie))
        self.sync = bind(self.xlib, "XSync", c_int, c_void_p, c_int)
        self.query_pointer = bind(self.xlib, "XQueryPointer", c_int, c_void_p, c_ulong,
                                  POINTER(c_ulong), POINTER(c_ulong), POINTER(c_int),
                                  POINTER(c_int), POINTER(c_int), POINTER(c_int), POINTER(c_uint))
        self.move = bind(self.xtest, "XTestFakeMotionEvent", c_int, c_void_p, c_int, c_int, c_int, c_ulong)
        self.button = bind(self.xtest, "XTestFakeButtonEvent", c_int, c_void_p, c_uint, c_int, c_ulong)
        query = bind(self.xlib, "XQueryExtension", c_int, c_void_p, c_char_p,
                     POINTER(c_int), POINTER(c_int), POINTER(c_int))
        opcode, event, error = c_int(), c_int(), c_int()
        if not query(self.display, b"XInputExtension", byref(opcode), byref(event), byref(error)):
            raise RuntimeError("The X11 display lacks XInput2 takeover events")
        self.opcode = opcode.value
        major, minor = c_int(2), c_int(2)
        version = bind(self.xi, "XIQueryVersion", c_int, c_void_p, POINTER(c_int), POINTER(c_int))
        if version(self.display, byref(major), byref(minor)) != 0 or (major.value, minor.value) < (2, 2):
            raise RuntimeError("The X11 display needs XInput 2.2 or later")
        query_xtest = bind(self.xtest, "XTestQueryExtension", c_int, c_void_p,
                           POINTER(c_int), POINTER(c_int), POINTER(c_int), POINTER(c_int))
        if not query_xtest(self.display, byref(event), byref(error), byref(major), byref(minor)):
            raise RuntimeError("The X11 display lacks XTEST pointer input")
        self.synthetic_pointers = self.find_synthetic_pointers()
        bits = (c_ubyte * 2)(0, (1 << (RAW_KEY_PRESS - 8)) | (1 << (RAW_BUTTON_PRESS - 8)))
        mask = EventMask(XI_ALL_MASTER_DEVICES, len(bits), bits)
        select = bind(self.xi, "XISelectEvents", c_int, c_void_p, c_ulong, POINTER(EventMask), c_int)
        if select(self.display, self.root, byref(mask), 1) != 0:
            raise RuntimeError("Could not watch X11 input")
        self.sync(self.display, 0)

    def find_synthetic_pointers(self) -> set[int]:
        query = bind(self.xi, "XIQueryDevice", POINTER(DeviceInfo), c_void_p, c_int, POINTER(c_int))
        free = bind(self.xi, "XIFreeDeviceInfo", None, POINTER(DeviceInfo))
        count = c_int()
        devices = query(self.display, 0, byref(count))
        try:
            return {device.deviceid for device in devices[:count.value]
                    if device.name and device.name.endswith(b" XTEST pointer")}
        finally:
            if devices:
                free(devices)

    def pointer(self) -> tuple[int, int] | None:
        root, child = c_ulong(), c_ulong()
        x, y, window_x, window_y, mask = c_int(), c_int(), c_int(), c_int(), c_uint()
        if not self.query_pointer(self.display, self.root, byref(root), byref(child), byref(x), byref(y),
                                  byref(window_x), byref(window_y), byref(mask)):
            return None
        return x.value, y.value

    def events(self, *, injected_click: bool = False):
        event = Event()
        while self.pending(self.display):
            self.next_event(self.display, byref(event))
            if event.type != GENERIC_EVENT or event.cookie.extension != self.opcode:
                continue
            if not self.get_cookie(self.display, byref(event.cookie)):
                continue
            try:
                raw = cast(event.cookie.data, POINTER(RawEvent)).contents
                if raw.evtype == RAW_KEY_PRESS and not raw.flags & KEY_REPEAT:
                    yield "escape" if raw.detail == self.escape else "key", None
                elif raw.evtype == RAW_BUTTON_PRESS:
                    if not injected_click or raw.sourceid not in self.synthetic_pointers:
                        yield "button", self.pointer()
            finally:
                self.free_cookie(self.display, byref(event.cookie))

    def click(self, x: int, y: int) -> None:
        if not self.move(self.display, -1, x, y, 0):
            raise RuntimeError("X11 rejected the pointer move")
        pressed = self.button(self.display, 1, 1, 0)
        released = self.button(self.display, 1, 0, 0)
        self.sync(self.display, 0)
        if not pressed or not released:
            raise RuntimeError("X11 rejected the click")

    def close(self) -> None:
        self.close_display(self.display)
