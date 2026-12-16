"""Client-observed SD command timings, in milliseconds.

Use the capture NTP clock only to measure preparation at submit. All subsequent
intervals are monotonic. First token means the first nonempty text delta we saw;
the engine may batch tokens, so label a delta-gap fallback explicitly.
"""

import math
import time
import uuid
from dataclasses import dataclass

from . import media


def _ms() -> float:
    return time.monotonic_ns() / 1_000_000


@dataclass
class _Frame:
    stamp: int
    submit: float
    capture: float | None
    sent: float | None = None
    accepted: float | None = None
    revision: int | None = None
    inspect: float | None = None
    first: float | None = None
    last: float | None = None
    deltas: int = 0
    per_token: float | None = None


@dataclass
class _Command:
    ident: str
    frame_id: int
    ready: float
    started: float | None = None
    injected: float | None = None


class Timing:
    def __init__(self):
        self._frames: dict[int, _Frame] = {}
        # Basalt allows one outstanding proposal; a replacement revokes the old one.
        self._command: _Command | None = None

    def submit(self, frame_id: int, stamp: int) -> None:
        now = _ms()
        age = media.ntp_ms() - stamp
        capture = now - age if stamp > 0 and age >= 0 else None
        self._frames[frame_id] = _Frame(stamp, now, capture)
        if len(self._frames) > 160:  # Same window as Relay.captures (20 s at 8 fps).
            self._frames.pop(next(iter(self._frames)))

    def sent(self, frame_id: int) -> None:
        frame = self._frames.get(frame_id)
        if frame and frame.sent is None:
            frame.sent = _ms()

    def receive(self, event: dict) -> None:
        kind = event.get("type")
        if kind in ("task.activate", "task.dismiss", "task.finish", "session.stopped", "error"):
            self._frames.clear()
            self._command = None
            return
        ident = event.get("command_id", event.get("action_id"))
        if (kind == "action.ignored"
                or (kind == "computer.commands" and event.get("op") == "cancelled")
                or (kind == "computer.safety.finished" and not event.get("approved"))):
            if self._command and self._command.ident == ident:
                self._command = None
            return

        frame_id = event.get("frame_id")
        frame = self._frames.get(frame_id) if type(frame_id) is int else None
        if not frame or event.get("input_video_capture_ntp_ms", frame.stamp) != frame.stamp:
            return
        revision = event.get("revision")
        if revision is not None:
            if frame.revision is not None and revision != frame.revision:
                return
            frame.revision = revision
        now = _ms()
        if kind == "input_video_frame.accepted" and frame.accepted is None:
            frame.accepted = now
        elif kind == "input_video_frame.rejected":
            del self._frames[frame_id]
        elif kind == "computer.inspect.started" and frame.inspect is None:
            frame.inspect = now
        elif kind == "inference.delta" and event.get("delta"):
            if frame.first is None:
                frame.first = now
            frame.last = now
            frame.deltas += 1
        elif kind == "inference.done":
            if event.get("status") in ("cancelled", "failed"):
                del self._frames[frame_id]
                return
            timings = event.get("timings")
            if isinstance(timings, dict):
                value = timings.get("predicted_per_token_ms")
                if type(value) in (float, int) and math.isfinite(value) and value >= 0:
                    frame.per_token = value
        # A review preview starts the approval wait. Do not reset on the post-approval ready.
        elif ((kind == "computer.safety.started" or (kind == "computer.commands" and event.get("op") == "ready"))
              and isinstance(ident, str) and ident and (not self._command or self._command.ident != ident)):
            self._command = _Command(ident, frame_id, now)

    def starting(self, command_id: str) -> None:
        cmd = self._command
        if cmd and cmd.ident == command_id and cmd.started is None:
            cmd.started = _ms()

    def inject(self, command_id: str) -> None:
        cmd = self._command
        if cmd and cmd.ident == command_id and cmd.injected is None:
            cmd.injected = _ms()

    def finish(self, command_id: str) -> dict | None:
        cmd = self._command
        if not cmd or cmd.ident != command_id:
            return None
        self._command = None
        frame = self._frames.pop(cmd.frame_id, None)
        if not frame or cmd.injected is None:
            return None

        intervals = {
            "inputPreparation": (frame.capture, frame.submit),
            "videoQueueToSend": (frame.submit, frame.sent),
            "sendToFirstToken": (frame.sent, frame.first),
            "firstToken": (frame.inspect, frame.first),
            "submitToAccepted": (frame.submit, frame.accepted),
            "acceptedToReady": (frame.accepted, cmd.ready),
            "submitToReady": (frame.submit, cmd.ready),
            "captureToReady": (frame.capture, cmd.ready),
            "readyToStart": (cmd.ready, cmd.started),
            "waitToInject": (cmd.started, cmd.injected),
            "execution": (cmd.injected, _ms()),
        }
        samples = {name: round(end - start, 3) for name, (start, end) in intervals.items()
                   if start is not None and end is not None and end >= start}
        record = {"type": "command", "command_id": cmd.ident, "frame_id": cmd.frame_id,
                  "observed_at_ntp_ms": media.ntp_ms(), "input_video_capture_ntp_ms": frame.stamp,
                  "timings": samples}
        if frame.per_token is not None:
            samples["betweenTokens"] = frame.per_token
            record["between_tokens_source"] = "predicted_per_token_ms"
        elif frame.deltas > 1:
            samples["betweenTokens"] = round((frame.last - frame.first) / (frame.deltas - 1), 3)
            record["between_tokens_source"] = "delta_gap_ms"
        return {"type": "telemetry.report", "event_id": uuid.uuid4().hex, "records": [record]}
