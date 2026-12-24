"""Capture one X11 display and remove the AtomDive controls from the image."""

from dataclasses import dataclass
from hashlib import blake2b
from io import BytesIO
from math import hypot

from gi.repository import Gdk
from PIL import Image, ImageDraw

from .actions import Frame, Rectangle


def rectangle(gdk_rectangle) -> Rectangle:
    return Rectangle(gdk_rectangle.x, gdk_rectangle.y, gdk_rectangle.width, gdk_rectangle.height)


@dataclass(frozen=True)
class Display:
    monitor: Gdk.Monitor
    bounds: Rectangle
    scale: int
    primary: bool | None
    name: str
    size_mm: tuple[int, int]

    def label(self, index: int) -> str:
        role = f"Display {index + 1}"
        if self.primary is not None:
            role += " (primary)" if self.primary else " (secondary)"
        name = f" · {self.name}" if self.name else ""
        size = f"{self.bounds.width * self.scale} × {self.bounds.height * self.scale}"
        diagonal = f" · {hypot(*self.size_mm) / 25.4:.1f} in" if min(self.size_mm) > 0 else ""
        return f"{role}{name} · {size}{diagonal}"


def displays(display: Gdk.Display) -> tuple[Display, ...]:
    primary = display.get_primary_monitor()
    result = []
    for index in range(display.get_n_monitors()):
        monitor = display.get_monitor(index)
        result.append(Display(monitor, rectangle(monitor.get_geometry()), monitor.get_scale_factor(),
                              None if primary is None else monitor == primary, monitor.get_model() or "",
                              (monitor.get_width_mm(), monitor.get_height_mm())))
    return tuple(result)


def control_bounds(window, margin: int = 0) -> Rectangle | None:
    gdk_window = window.get_window()
    if gdk_window is None or not gdk_window.is_viewable():
        return None
    bounds = rectangle(gdk_window.get_frame_extents())
    return Rectangle(bounds.x - margin, bounds.y - margin, bounds.width + 2 * margin, bounds.height + 2 * margin)


def capture(display: Rectangle, controls: Rectangle | None) -> tuple[Frame, Image.Image]:
    root = Gdk.get_default_root_window()
    pixels = Gdk.pixbuf_get_from_window(root, display.x, display.y, display.width, display.height)
    if pixels is None or (pixels.get_width(), pixels.get_height()) != (display.width, display.height):
        raise RuntimeError("The selected X11 display could not be captured")
    source_mode = "RGBA" if pixels.get_has_alpha() else "RGB"
    image = Image.frombytes(source_mode, (display.width, display.height), pixels.get_pixels(),
                            "raw", source_mode, pixels.get_rowstride()).convert("RGB")
    if controls is not None:
        ImageDraw.Draw(image).rectangle((controls.x - display.x, controls.y - display.y,
                                         controls.x + controls.width - display.x - 1,
                                         controls.y + controls.height - display.y - 1), fill="black")
    fingerprint = blake2b(image.tobytes(), digest_size=16).digest()
    return Frame(display, controls, fingerprint), image


def encode(image: Image.Image) -> bytes:
    image.thumbnail((1536, 1536), Image.Resampling.LANCZOS)
    output = BytesIO()
    image.save(output, "JPEG", quality=80)
    return output.getvalue()
