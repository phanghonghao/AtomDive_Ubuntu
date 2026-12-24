"""Bounded observations. Motion is measured against the last keyframe, not the last packet."""
from __future__ import annotations

import io
import math
from dataclasses import dataclass

from PIL import Image, ImageChops, ImageDraw

FRAME_LIMIT = 4 << 20
DESKTOP_IMAGE_EDGE = 1024
AGENT_IMAGE_EDGE = 1536
TARGETED = ("click", "click_ex", "move", "drag", "scroll", "confirm")


def validate_layout(data: dict) -> dict:
    if not isinstance(data, dict) or type(data.get("generation")) is not int:
        raise ValueError("Missing display fence")
    width, height = data["image_size"]
    if not all(type(n) is int and 16 <= n <= DESKTOP_IMAGE_EDGE for n in (width, height)):
        raise ValueError("Invalid picture dimensions")
    ids = set()
    for display in data["displays"]:
        ident = display["id"]
        if not isinstance(ident, str) or not ident.isdecimal() or ident in ids:
            raise ValueError("Duplicate or invalid display")
        ids.add(ident)
        for kind in ("bounds", "picture"):
            rect = display[kind]
            if not all(type(n) in (int, float) and math.isfinite(n) for n in rect):
                raise ValueError("Invalid display rectangle")
            x, y, right, bottom = rect
            if right <= x or bottom <= y:
                raise ValueError("Empty display")
            if kind == "picture" and (x < 0 or y < 0 or right > width or bottom > height):
                raise ValueError("Display outside picture")
    if data["active_display"] not in ids:
        raise ValueError("Missing active display")
    return data


def _normalize(value, start, end):
    return min(1000, round(1000 * (value - start) / max(1, end - start - 1)))


def _display_for(layout: dict, key: str, x, y) -> dict:
    matches = []
    for display in layout["displays"]:
        left, top, right, bottom = display[key]
        if left <= x < right and top <= y < bottom:
            matches.append(display)
    if len(matches) != 1:
        raise ValueError("point outside shared displays")
    return matches[0]


def _picture_point(layout: dict, x: int, y: int) -> tuple[int, int]:
    """Map a full-image 0..1000 point to the composite picture's pixels."""
    width, height = layout["image_size"]
    return round(x * (width - 1) / 1000), round(y * (height - 1) / 1000)


def desktop_action(action: dict, layout: dict) -> dict:
    """Map full-image 0..1000 coordinates to the client's active-display scale.

    Every desktop pointer action and inspect bound uses one model-facing scale:
    integers 0 to 1000 over the whole image shown. Only the active display's
    normalized 0..1000 coordinates reach the client; a point on another
    display's thumbnail becomes a peek.
    """
    name = action["type"]
    active = next(d for d in layout["displays"] if d["id"] == layout["active_display"])
    if name == "peek":
        if not any(d["id"] == action["target"] for d in layout["displays"]):
            raise ValueError("unknown display")
        return action
    width, height = layout["image_size"]
    if len(layout["displays"]) == 1 and active["picture"] == [0, 0, width, height]:
        # Single display: full-image 0..1000 is already the active-display scale.
        return action
    if name == "inspect":
        left, top, right, bottom = active["picture"]
        if (left, top, right, bottom) == (0, 0, width, height):
            # Single display: the active display is the whole image, so bounds
            # already are on the active-display scale.
            return action
        def to_active(value, span, lo, hi):
            pixel = round(value * (span - 1) / 1000)
            return max(0, min(1000, round(1000 * (pixel - lo) / max(1, hi - lo - 1))))
        bounds = [to_active(action["bounds"][0], width, left, right),
                  to_active(action["bounds"][1], height, top, bottom),
                  to_active(action["bounds"][2], width, left, right),
                  to_active(action["bounds"][3], height, top, bottom)]
        if bounds[0] >= bounds[2] or bounds[1] >= bounds[3]:
            raise ValueError("bounds outside active display")
        return {**action, "bounds": bounds}
    if name == "seq":
        steps = [desktop_action(step, layout) for step in action["steps"]]
        if any(step["type"] not in ("click", "click_ex", "move", "scroll", "type", "key", "hotkey")
               for step in steps):
            raise ValueError("seq step outside active display")
        return {**action, "steps": steps}
    if name == "drag":
        x1, y1 = _picture_point(layout, action["x1"], action["y1"])
        x2, y2 = _picture_point(layout, action["x2"], action["y2"])
        first = _display_for(layout, "picture", x1, y1)
        second = _display_for(layout, "picture", x2, y2)
        if first["id"] != second["id"]:
            raise ValueError("drag crosses displays")
        if first["id"] != layout["active_display"]:
            return {"type": "peek", "target": first["id"]}
        left, top, right, bottom = first["picture"]
        return {"type": "drag",
                "x1": _normalize(x1, left, right), "y1": _normalize(y1, top, bottom),
                "x2": _normalize(x2, left, right), "y2": _normalize(y2, top, bottom),
                "button": action["button"], "modifiers": action["modifiers"]}
    if name not in ("click", "click_ex", "move", "scroll", "confirm"):
        return action
    px, py = _picture_point(layout, action["x"], action["y"])
    try:
        display = _display_for(layout, "picture", px, py)
    except ValueError:
        if name != "scroll":
            raise
        # The scroll point only chooses where the wheel goes. A point in the
        # composite's blank gutter/black area clamps to the active display
        # instead of failing the decision.
        display = active
        left, top, right, bottom = display["picture"]
        px = min(max(px, left), right - 1)
        py = min(max(py, top), bottom - 1)
    if display["id"] != layout["active_display"]:
        return {"type": "peek", "target": display["id"]}
    left, top, right, bottom = display["picture"]
    result = {key_: value for key_, value in action.items() if key_ not in ("x", "y")}
    result.update(x=_normalize(px, left, right), y=_normalize(py, top, bottom))
    return result


@dataclass(frozen=True)
class Frame:
    number: int
    timestamp: int
    image: bytes
    sample: Image.Image
    size: tuple[int, int]
    layout: dict | None = None
    rtt_ms: int | None = None
    modifiers: tuple[str, ...] | None = None

    def same_view(self, other: Frame) -> bool:
        if self.size != other.size or bool(self.layout) != bool(other.layout):
            return False
        return not self.layout or all(self.layout[k] == other.layout[k]
                                      for k in ("generation", "active_display", "displays"))

    def difference(self, other: Frame) -> Image.Image:
        r, g, b = ImageChops.difference(self.sample, other.sample).split()
        return ImageChops.lighter(r, ImageChops.lighter(g, b))

    def changed(self, other: Frame) -> bool:
        if not self.same_view(other):
            return True
        # Count changed cells in any colour channel. Ignore compression noise and tiny cursor jitter.
        bins = self.difference(other).histogram()
        return sum(bins[24:]) >= 8 or sum(bins[10:]) >= 80

    def _point_unchanged(self, other: Frame, x: int, y: int) -> bool:
        w, h = self.sample.size
        fx, fy = x / 1000, y / 1000
        if self.layout:
            active = self.layout["active_display"]
            left, top, right, bottom = next(d["picture"] for d in self.layout["displays"] if d["id"] == active)
            fx = (left + fx * (right - left - 1)) / (self.size[0] - 1)
            fy = (top + fy * (bottom - top - 1)) / (self.size[1] - 1)
        x, y = round(fx * (w - 1)), round(fy * (h - 1))
        box = (max(0, x - 4), max(0, y - 4), min(w, x + 5), min(h, y + 5))
        a, b = self.sample.crop(box), other.sample.crop(box)
        delta = ImageChops.difference(a, b)
        changed = [sum(ch.histogram()[24:]) for ch in delta.split()]
        if all(count <= 2 for count in changed):
            return True
        # A live desktop always has some small motion around a target (cursor
        # blink, text caret, hover rounding). Tolerate only a bounded amount of
        # STRONG change: a coherent edit costs far more. On this 96x64 sample a
        # 10x10 px target edit is ~2000 and a 20x20 px one ~5700, while a caret
        # is ~800 and a cursor ~125. The old count-only rule (<=2 per channel)
        # could not tell those apart and rejected every live frame.
        energy = sum(sum(ch.histogram()[i] * i for i in range(24, 256)) for ch in delta.split())
        return energy <= 1000

    def valid_target(self, other: Frame, action: dict) -> bool:
        if action["type"] == "seq":
            return self.same_view(other) and not self.changed(other) and all(
                self.valid_target(other, step) for step in action["steps"]
                if step["type"] in TARGETED)
        if not self.same_view(other) or action["type"] not in TARGETED:
            return False
        if action["type"] == "drag":
            points = [(action["x1"], action["y1"]), (action["x2"], action["y2"])]
        else:
            points = [(action["x"], action["y"])]
        return all(self._point_unchanged(other, x, y) for x, y in points)

    def local_change(self, other: Frame) -> bool:
        return self.same_view(other) and sum(self.difference(other).histogram()[24:]) < 100


@dataclass(frozen=True)
class View:
    frame: Frame
    image: bytes
    region: tuple[int, int, int, int] = (0, 0, 1000, 1000)
    box: tuple[int, int, int, int] | None = None
    # True when image carries the last-click ring drawn for the model.
    marked: bool = False

    @property
    def full(self) -> bool:
        return self.image is self.frame.image

    def project(self, action: dict) -> dict:
        if self.full or action['type'] not in TARGETED:
            return action
        x, y, right, bottom = self.region
        def project(px, py):
            return x + round((right - x) * px / 1000), y + round((bottom - y) * py / 1000)
        if action['type'] == 'drag':
            x1, y1 = project(action['x1'], action['y1'])
            x2, y2 = project(action['x2'], action['y2'])
            return {**action, 'x1': x1, 'y1': y1, 'x2': x2, 'y2': y2}
        px, py = project(action['x'], action['y'])
        return {**action, 'x': px, 'y': py}


def select(frame: Frame, base: Frame | None) -> View:
    """A patch depends only on the preceding admitted observation, never a dropped packet."""
    full = View(frame, frame.image)
    if base is None or frame.size != base.size:
        return full
    mask = frame.difference(base).point(lambda value: 255 if value >= 10 else 0)
    bounds = mask.getbbox()
    if bounds is None:
        return full
    lft, top, right, bottom = bounds
    w, h = mask.size
    # Do not crop a scene transition or a distant move. Keep a margin for nearby labels.
    if (right - lft) * 2 > w or (bottom - top) * 2 > h:
        return full
    with Image.open(io.BytesIO(frame.image)) as source:
        width, height = source.size
        x0 = max(0, (lft - 6) * width // w)
        y0 = max(0, (top - 5) * height // h)
        x1 = min(width, (right + 6) * width // w + 1)
        y1 = min(height, (bottom + 5) * height // h + 1)
        if min(x1 - x0, y1 - y0) < 64 or (x1 - x0) * (y1 - y0) > width * height * 0.35:
            return full
        out = io.BytesIO()
        source.crop((x0, y0, x1, y1)).save(out, 'JPEG', quality=92, subsampling=0)
        region = (round(x0 * 1000 / width), round(y0 * 1000 / height),
                  round(x1 * 1000 / width), round(y1 * 1000 / height))
        return View(frame, out.getvalue(), region, (x0, y0, x1, y1))


def mark_click(image: bytes, x: int, y: int) -> bytes:
    """Draw a faint red ring at a full-image 0..1000 point on a view image.

    The ring is only an overlay for the model: it is never part of a Frame's
    sample, so change detection and target validation stay untouched. It shows
    where the previous click actually landed and lets the model correct the
    next attempt instead of clicking the same estimate again.
    """
    with Image.open(io.BytesIO(image)) as source:
        rgb = source.convert("RGB")
    width, height = rgb.size
    px = round(x * (width - 1) / 1000)
    py = round(y * (height - 1) / 1000)
    radius = max(7, round(min(width, height) * 0.016))
    stroke = max(2, round(radius / 4))
    draw = ImageDraw.Draw(rgb)
    color = (230, 48, 48)
    draw.ellipse((px - radius, py - radius, px + radius, py + radius), outline=color, width=stroke)
    arm = round(radius * 0.55)
    draw.line((px - arm, py, px + arm, py), fill=color, width=max(1, stroke - 1))
    draw.line((px, py - arm, px, py + arm), fill=color, width=max(1, stroke - 1))
    out = io.BytesIO()
    rgb.save(out, "JPEG", quality=92, subsampling=0)
    return out.getvalue()


def observe(number: int, timestamp: int, data: bytes, layout: dict | None = None,
            rtt_ms: int | None = None, modifiers: tuple[str, ...] | None = None) -> Frame:
    if not 0 < len(data) <= FRAME_LIMIT:
        raise ValueError("expected one JPEG or PNG up to 4 MiB")
    with Image.open(io.BytesIO(data), formats=("JPEG", "PNG")) as image:
        size = image.size
        if layout and list(size) != layout["image_size"]:
            raise ValueError("Invalid frame geometry")
        if min(size) < 16 or max(size) > 8192 or image.width * image.height > 12_000_000:
            raise ValueError("unsupported frame dimensions")
        edge = DESKTOP_IMAGE_EDGE if layout else AGENT_IMAGE_EDGE
        image.thumbnail((edge, edge), Image.Resampling.LANCZOS)
        rgb = image.convert("RGB")
        sample = rgb.resize((96, 64), Image.Resampling.BOX)
        # Strip metadata, animation and ancillary chunks before the native decoder sees a frame.
        out = io.BytesIO()
        rgb.save(out, "JPEG", quality=90, subsampling=0)
        return Frame(number, timestamp, out.getvalue(), sample, size, layout, rtt_ms, modifiers)
