"""Stream a synthetic UI and verify action and decode cancellation. Never touch the desktop."""
from __future__ import annotations

import argparse
import asyncio
import io
import json
import math
import sys
import time
from contextlib import nullcontext
from dataclasses import dataclass
from pathlib import Path
from typing import Any, TextIO

from aiohttp import ClientError, ClientSession, ClientWebSocketResponse, WSMsgType
from PIL import Image, ImageDraw, ImageFont

URL = "ws://127.0.0.1:8080/v1/realtime?model=Qwen4-35B-A3B"
GOAL = ("Click the red button on every new screen. It moves. Always click the center "
        "of the red button on the LAST image only. This is a continuous task.")
SIZE = (512, 320)
RED = (230, 34, 47)
TARGETS = ((112, 80), (400, 240), (104, 232), (392, 80))
Event = dict[str, Any]


def require(condition: bool, message: str) -> None:
    if not condition:
        raise RuntimeError(message)


def screen(target: tuple[int, int]) -> Image.Image:
    x, y = target
    image = Image.new("RGB", SIZE, (230, 239, 248))
    ImageDraw.Draw(image).rounded_rectangle((x - 50, y - 40, x + 50, y + 40), 15, fill=RED)
    return image


def png(image: Image.Image) -> bytes:
    buf = io.BytesIO()
    image.save(buf, "PNG")
    return buf.getvalue()


def click_pixel(action: Event) -> tuple[int, int]:
    require(action.get("type") == "click", f"Expected a click, got {action!r}")
    x, y = action.get("x"), action.get("y")
    require(all(type(n) is int and 0 <= n <= 1000 for n in (x, y)),
            f"Invalid normalized coordinates: {(x, y)!r}")
    return round(x * (SIZE[0] - 1) / 1000), round(y * (SIZE[1] - 1) / 1000)


@dataclass
class Observation:
    frame_id: int
    click: Event | None = None


def evidence(path: Path, observations: list[Observation], results: dict[int, Event]) -> None:
    """Annotate copies only: the inference input never includes labels or crosshairs."""
    sheet = Image.new("RGB", (1088, 938), "#102233")
    draw = ImageDraw.Draw(sheet)
    title, body = ImageFont.load_default(size=23), ImageFont.load_default(size=16)
    draw.text((22, 16), "BASALT   /   Realtime agent     512 x 320   |   8 fps", "white", font=title)
    labels = ("Action cancelled; late ACK ignored", "Replacement click completed",
              "Decode cancelled after first delta", "Final click completed")
    for i, obs in enumerate(observations):
        x, y = 22 + 532 * (i % 2), 66 + 434 * (i // 2)
        done = results[obs.frame_id]
        draw.text((x, y), f"0{i + 1}   {labels[i]}", "#88e4dc", font=title)
        sheet.paste(screen(TARGETS[i]), (x, y + 36))
        received = "no action"
        if obs.click:
            a = obs.click["action"]
            px, py = click_pixel(a)
            cx, cy = x + px, y + 36 + py
            draw.ellipse((cx - 12, cy - 12, cx + 12, cy + 12), outline="white", width=3)
            draw.ellipse((cx - 4, cy - 4, cx + 4, cy + 4), fill="#102233")
            received = f"({a['x']}, {a['y']}) / 1000  ->  ({px}, {py}) px"
        draw.text((x, y + 364), f"Target {TARGETS[i]} px    |    {received}", "white", font=body)
        draw.text((x, y + 388), f"Frame {obs.frame_id}    |    KV reused: {done['reused']}    |    "
                  f"Prompt: {done['prompt_tokens']}    Output: {done['completion_tokens']}",
                  "#adc9df", font=body)
    sheet.save(path, "PNG")


class Demo:
    def __init__(self, ws: ClientWebSocketResponse, log: TextIO | None) -> None:
        self.ws = ws
        self.log = log
        self.start = time.monotonic()
        self.frames = [png(screen(t)) for t in TARGETS]
        self.scene = 0
        self.changed = asyncio.Event()
        self.packets: list[int] = []  # Server frame IDs count every binary packet, starting at 1.
        self.observations: list[Observation] = []
        self.results: dict[int, Event] = {}
        self.deltas: set[int] = set()
        self.encoded: set[int] = set()
        self.waiting = "session.created"

    def trace(self, direction: str, event: Event, *, quiet: bool = False) -> None:
        elapsed = time.monotonic() - self.start
        if self.log:
            record = {"elapsed_ms": round(elapsed * 1000, 3), "direction": direction, "event": event}
            print(json.dumps(record), file=self.log, flush=True)
        if not quiet:
            keys = ("frame_id", "visual_tokens", "region", "status", "reused", "prompt_tokens",
                    "completion_tokens", "action_id", "revision", "action", "reason", "packet", "target_px")
            detail = " ".join(f"{k}={json.dumps(event[k])}" for k in keys if k in event)
            print(f"{elapsed:7.3f}s {direction} {event['type']} {detail}".rstrip(), flush=True)

    async def send(self, event: Event) -> None:
        await self.ws.send_json(event)
        self.trace("->", event)

    async def video(self) -> None:
        # A scene change wakes the independent 8 fps pump immediately, even mid-decode.
        previous = -1
        while True:
            self.changed.clear()
            i = self.scene
            await self.ws.send_bytes(self.frames[i])
            self.packets.append(i)
            self.trace("->", {"type": "png", "packet": len(self.packets), "target_px": TARGETS[i]},
                       quiet=i == previous)
            previous = i
            try:
                await asyncio.wait_for(self.changed.wait(), 1 / 8)
            except TimeoutError:
                pass

    def move(self) -> None:
        self.scene += 1
        self.changed.set()

    def check_frame(self, frame: int) -> None:
        require(type(frame) is int and 1 <= frame <= len(self.packets)
                and self.packets[frame - 1] == self.scene,
                f"Frame {frame!r} does not match the current target {TARGETS[self.scene]}")

    async def expect(self, kind: str, **fields: Any) -> Event:
        self.waiting = f"{kind} {fields}"
        while True:
            msg = await self.ws.receive()
            require(msg.type == WSMsgType.TEXT,
                    f"Socket returned {msg.type.name} ({msg.data!r}) waiting for {self.waiting}")
            event = msg.json()
            name = event["type"]
            duplicate = name == "inference.delta" and event["frame_id"] in self.deltas
            quiet = name in ("input_video_frame.accepted", "input_video_frame.ignored",
                             "input_video_frame.duplicate", "input_video_frame.skipped")
            self.trace("<-", event, quiet=quiet or duplicate)
            if duplicate:
                continue
            if name == "inference.delta":
                self.deltas.add(event["frame_id"])
            elif name == "input_video_frame.encoded":
                require(type(event["frame_id"]) is int and type(event.get("visual_tokens")) is int
                        and event["visual_tokens"] > 0
                        and "region" in event, f"Invalid encoded frame: {event!r}")
                self.encoded.add(event["frame_id"])
            elif name == "inference.done":
                frame = event["frame_id"]
                require(type(frame) is int and frame not in self.results,
                        f"Invalid or repeated inference.done for frame {frame}")
                require(event["status"] in ("completed", "cancelled"), f"Inference failed: {event!r}")
                self.results[frame] = event
            if name == kind:
                require(all(event.get(k) == v for k, v in fields.items()),
                        f"Expected {self.waiting}, got {event!r}")
                return event
            if (name == "error" or name.endswith(".error") or name.startswith("action.")
                    or name in ("session.stopped", "input_video_frame.rejected")
                    or (name == "inference.done" and event["status"] == "cancelled")):
                raise RuntimeError(f"Expected {self.waiting}, got {event!r}")

    async def ack(self, action_id: str, status: str, *, late: bool = False) -> None:
        await self.send({"type": "action.ack", "action_id": action_id, "status": status})
        if late:
            await self.expect("action.ignored", action_id=action_id)
        else:
            await self.expect("action.acknowledged", action_id=action_id, status=status)

    async def click(self) -> str:
        event = await self.expect("action.created")
        frame, revision, action_id = event["frame_id"], event["revision"], event["action_id"]
        self.check_frame(frame)
        require(type(revision) is int and bool(action_id),
                f"Invalid action identity: {event!r}")
        for obs in self.observations:
            if obs.click:
                require(action_id != obs.click["action_id"] and revision > obs.click["revision"],
                        f"Stale action identity: {event!r}")
        point = click_pixel(event["action"])
        target = TARGETS[self.scene]
        require(screen(target).getpixel(point) == RED,
                f"Click missed: received {point} px, target {target} px on frame {frame}")
        self.observations.append(Observation(frame, event))
        await self.ack(action_id, "started")
        return action_id

    async def exercise(self) -> None:
        first = await self.click()
        self.move()  # Invalidate an action already started but not completed.
        await self.expect("action.cancelled", action_id=first)
        self.check_frame(len(self.packets))
        await self.ack(first, "completed", late=True)
        replacement = await self.click()
        await self.ack(replacement, "completed")

        self.move()
        frame = (await self.expect("inference.delta"))["frame_id"]
        self.check_frame(frame)
        self.observations.append(Observation(frame))
        self.move()  # Invalidate the unfinished decode, not another issued action.
        await self.expect("inference.done", frame_id=frame, status="cancelled")
        self.check_frame(len(self.packets))
        final = await self.click()
        await self.ack(final, "completed")

    async def run(self) -> None:
        await self.expect("session.created")
        await self.send({"type": "session.update", "session": {"mode": "agent", "instructions": GOAL}})
        video = asyncio.create_task(self.video())
        try:
            await self.exercise()
        finally:
            video.cancel()
            try:
                await video
            except asyncio.CancelledError:
                pass
        await self.send({"type": "session.stop"})
        await self.expect("session.stopped")
        for obs in self.observations:
            frame = obs.frame_id
            require(frame in self.results and frame in self.encoded,
                    f"Missing inference.done or encoded telemetry for frame {frame}")
            result = self.results[frame]
            for key in ("reused", "prompt_tokens", "completion_tokens"):
                require(type(result.get(key)) is int and result[key] >= 0,
                        f"Invalid {key} for frame {frame}")
        require(any(self.results[o.frame_id]["reused"] > 0 for o in self.observations),
                "No positive KV reuse reported")


async def main(url: str, timeout: float, output: Path | None) -> None:
    demo = None
    log_path = output.with_suffix(".jsonl") if output else None
    try:
        with log_path.open("w", encoding="utf-8") if log_path else nullcontext() as log:
            async with asyncio.timeout(timeout), ClientSession() as client, client.ws_connect(url) as ws:
                demo = Demo(ws, log)
                await demo.run()
    except TimeoutError as exc:
        state = demo.waiting if demo else "WebSocket connection"
        raise RuntimeError(f"Timeout after {timeout:g}s waiting for {state}") from exc
    if output:
        evidence(output, demo.observations, demo.results)
        print(f"Evidence: {output} and {log_path}")
    print(f"PASS: {len(demo.packets)} PNG packets; action cancelled, late ACK ignored, "
          "decode cancelled, two clicks completed, KV reuse observed.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", default=URL, help=f"Realtime WebSocket URL (default: {URL})")
    parser.add_argument("--timeout", type=float, default=120, help="Overall timeout in seconds (default: 120)")
    parser.add_argument("--output", type=Path, help="Write timed .jsonl trace and, on success, annotated .png")
    args = parser.parse_args()
    if args.output and args.output.suffix.lower() != ".png":
        parser.error("--output must be a .png path")
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--timeout must be finite and positive")
    try:
        asyncio.run(main(args.url, args.timeout, args.output))
    except (RuntimeError, OSError, ValueError, ClientError) as exc:
        print(f"FAIL: {type(exc).__name__}: {exc}", file=sys.stderr)
        sys.exit(1)
