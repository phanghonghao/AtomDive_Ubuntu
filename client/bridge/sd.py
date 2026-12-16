"""Local /realtime/sd subset. Run as `python -m client.bridge.sd`."""

import argparse
import asyncio
import base64
import json
import secrets
import uuid
from collections import deque
from collections.abc import Awaitable, Callable
from pathlib import Path

from aiohttp import ClientError, ClientSession, DummyCookieJar, Fingerprint, TraceConfig, web
from aiortc import RTCRtpReceiver, RTCSessionDescription
from aiortc.exceptions import InvalidStateError, OperationError
from aiortc.mediastreams import MediaStreamError
from av import AudioResampler
from av.sidedata.sidedata import Type

from serve.realtime import rtc
from serve.realtime.pair import lan_address
from . import memory

PORT = 8091
DOT_ID = "basalt-local"
FRAME_WINDOW = 128
UPSTREAM = "ws://127.0.0.1:8080/v1/realtime"
MODEL = "Qwen4-35B-A3B"
TASK_LIMIT = 8192
CONTEXT_LIMIT = 32 << 10
TOOL_OUTPUT_LIMIT = 16 << 10
RESULT_TOOLS = ("inspect", "screenshot", "peek", "ink")
HTTP_LIMIT = 10 << 20
PULL_CACHE_LIMIT = memory.BOOTSTRAP_LIMIT + memory.ATTACHMENT_LIMIT
ASR = Callable[[bytes], Awaitable[str | None]]


async def no_redirect(*_):
    raise ClientError("Unexpected upstream redirect")


def paired_server(code: bytes):
    # The credential belongs to the private peer, never to an SDP offer or URL.
    try:
        version, host, port, pin, token = code.decode("ascii").split()
        host = lan_address(host)
        if version != "ad1" or not 1 <= int(port) <= 65535:
            raise ValueError
        if any(len(key) != 64 or len(bytes.fromhex(key)) != 32 for key in (pin, token)):
            raise ValueError
    except ValueError:
        raise ValueError("配对码无效，请重新配对。") from None
    authority = f"[{host}]" if ":" in host else host
    return f"wss://{authority}:{int(port)}/v1/realtime", {
        "ssl": Fingerprint(bytes.fromhex(pin)), "headers": {"Authorization": f"Bearer {token}"}}


def compact_json(event):
    return memory._encode(event, memory.MESSAGE_LIMIT).decode()


MODIFIERS = ("cmd", "shift", "opt", "ctrl", "fn")
BUTTONS = ("left", "right", "middle")
SEQ_TYPES = {"click", "click_ex", "move", "scroll", "type", "key", "hotkey"}
NAMED_KEYS = ("Enter", "Tab", "Escape", "Backspace", "Delete", "Space", "Up", "Down", "Left",
              "Right", "Home", "End", "PageUp", "PageDown",
              "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12")
KEYS = NAMED_KEYS + tuple("abcdefghijklmnopqrstuvwxyz0123456789") + tuple("-=[];',./\\`")
INSPECT_ADDED = {"depth": 8, "line_budget": 80}


def _point(value):
    return type(value) is int and 0 <= value <= 1000


def _delta(value):
    return type(value) is int and -1000 <= value <= 1000


def _modifiers(value):
    return (isinstance(value, list) and len(value) <= 4
            and all(isinstance(item, str) and item in MODIFIERS for item in value)
            and len(set(value)) == len(value))


def _text(value):
    return isinstance(value, str) and 0 < len(value) <= 512


def _valid_inspect(action, keys):
    if not ({"type", "bounds"} <= keys <= {"type", "bounds", *INSPECT_ADDED, "mode"}):
        return False
    bounds = action["bounds"]
    if not (isinstance(bounds, list) and len(bounds) == 4 and all(_point(item) for item in bounds)):
        return False
    if bounds[0] > bounds[2] or bounds[1] > bounds[3]:
        return False
    if "depth" in action and (type(action["depth"]) is not int or action["depth"] != INSPECT_ADDED["depth"]):
        return False
    if "line_budget" in action and (type(action["line_budget"]) is not int
                                    or action["line_budget"] != INSPECT_ADDED["line_budget"]):
        return False
    if "mode" in action and action["mode"] not in ("full", "diff"):
        return False
    return True


def valid_tool(action):
    """Local shape check for a server-normalized v2 action (no ``space`` fields)."""
    if not isinstance(action, dict):
        return False
    name = action.get("type")
    keys = set(action)
    if name == "click":
        return keys == {"type", "x", "y"} and _point(action["x"]) and _point(action["y"])
    if name == "click_ex":
        return (keys == {"type", "x", "y", "button", "count", "modifiers"}
                and _point(action["x"]) and _point(action["y"])
                and action["button"] in BUTTONS
                and type(action["count"]) is int and action["count"] in (1, 2)
                and _modifiers(action["modifiers"]))
    if name == "move":
        return keys == {"type", "x", "y"} and _point(action["x"]) and _point(action["y"])
    if name == "drag":
        return (keys == {"type", "x1", "y1", "x2", "y2", "button", "modifiers"}
                and all(_point(action[axis]) for axis in ("x1", "y1", "x2", "y2"))
                and action["button"] in BUTTONS and _modifiers(action["modifiers"]))
    if name == "scroll":
        return (keys == {"type", "x", "y", "dy", "dx"}
                and _point(action["x"]) and _point(action["y"])
                and _delta(action["dy"]) and _delta(action["dx"]))
    if name == "confirm":
        return (keys == {"type", "ms", "x", "y"}
                and type(action["ms"]) is int and 200 <= action["ms"] <= 10000
                and _point(action["x"]) and _point(action["y"]))
    if name == "type":
        return keys == {"type", "text"} and _text(action["text"])
    if name == "ink":
        return keys == {"type", "text"} and _text(action["text"]) and bool(action["text"].strip())
    if name == "key":
        return keys == {"type", "key"} and action["key"] in KEYS
    if name == "hotkey":
        return (keys == {"type", "key", "modifiers"}
                and action["key"] in KEYS and _modifiers(action["modifiers"])
                and len(action["modifiers"]) >= 1)
    if name == "open_app":
        app = action.get("name")
        return (keys == {"type", "name"} and isinstance(app, str)
                and 0 < len(app) <= 128 and bool(app.strip()))
    if name == "mail_draft":
        return keys == {"type"}
    if name == "wait":
        return (keys == {"type", "ms"} and type(action["ms"]) is int
                and 0 <= action["ms"] <= 5000)
    if name == "done":
        return keys == {"type"}
    if name == "inspect":
        return _valid_inspect(action, keys)
    if name == "peek":
        target = action.get("target")
        return (keys == {"type", "target"} and isinstance(target, str) and len(target) <= 32
                and target.isascii() and target.isdecimal())
    if name == "screenshot":
        return keys == {"type"}
    if name == "seq":
        steps = action.get("steps")
        return (keys == {"type", "steps"} and isinstance(steps, list) and 2 <= len(steps) <= 4
                and all(isinstance(step, dict) and step.get("type") in SEQ_TYPES and valid_tool(step)
                        for step in steps))
    return False


def capture_stamp(frame):
    # Local H.264 user_data_unregistered convention: 16-byte UUID, then a JSON object.
    # Don't substitute the decoder clock for a missing or unrecognized capture time.
    # PyAV 19 maps each type to a single value; slicing also retains duplicate
    # unregistered SEI records (e.g. the encoder's own build string).
    for data in frame.side_data[:]:
        if data.type != Type.SEI_UNREGISTERED or data.buffer_size > memory.MESSAGE_LIMIT:
            continue
        try:
            stamp = json.loads(bytes(data)[16:].rstrip(b"\0"))["input_video_capture_ntp_ms"]
            if type(stamp) is int and stamp > 0:
                return stamp
        except (TypeError, ValueError, KeyError, RecursionError):
            pass
    return 0


class SDCall(rtc._Call):
    def __init__(self, asr_factory, *, local_events=False, transcribe_only=False):
        super().__init__()
        self.asr_factory = asr_factory
        self.local_events = local_events
        self.transcribe_only = transcribe_only
        self.audio_epoch = 0
        self.audio_enabled = True
        self.audio_end = None
        self.audio_processed = 0
        self.latest_stamp = 0
        self.pcm = asyncio.Queue(maxsize=100)

    async def send(self, event):
        # The shared transport permits larger messages than the SD protocol.
        try:
            memory._encode(event, memory.MESSAGE_LIMIT)
        except ValueError:
            self.stop()
            raise ConnectionError("Invalid SD downlink event") from None
        await super().send(event)

    def _message(self, raw):
        if isinstance(raw, str) and len(raw.encode()) > memory.MESSAGE_LIMIT:
            self.stop()
            return
        super()._message(raw)

    async def _read(self, track):
        audio = track.kind == "audio"
        if audio:
            resampler = AudioResampler(format="s16", layout="stereo", rate=48000)
        first = True
        if audio and self.asr_factory:
            self._spawn(self._transcribe())
        try:
            while True:
                frame = await track.recv()
                if not self.live:
                    continue
                if not audio:
                    stamp = capture_stamp(frame)
                    self.latest_stamp = max(self.latest_stamp, stamp)
                    self.latest = frame, stamp
                    self.frame_ready.set()
                    continue
                if not self.audio_enabled:
                    continue
                for chunk in resampler.resample(frame):
                    if first:
                        await self.send({"type": "audio.received", "sample_rate": chunk.sample_rate,
                                         "channels": 2, "format": "s16le", "samples": chunk.samples,
                                         "asr": bool(self.asr_factory)})
                        first = False
                    if self.asr_factory:
                        data = bytes(chunk.planes[0])[:chunk.samples * 4]
                        self.pcm.put_nowait((self.audio_epoch, data))
        except MediaStreamError:
            self.stop()

    async def check_audio_end(self):
        # The control channel can deliver the marker before or after the Opus tail.
        if self.audio_end is not None and self.audio_processed >= self.audio_end:
            self.audio_enabled = False
            target, self.audio_end = self.audio_end, None
            await self.send({"type": "input.audio.done", "samples": target})

    async def _transcribe(self):
        epoch = -1
        while True:
            current, pcm = await self.pcm.get()
            if not self.audio_enabled or current != self.audio_epoch:
                continue
            if current != epoch:
                transcribe = self.asr_factory()
                epoch = current
            text = await transcribe(pcm)
            if not self.audio_enabled or current != self.audio_epoch:
                continue
            if text:
                if self.local_events or self.transcribe_only:
                    await self.send({"type": "input.audio.transcript", "text": text})
                if not self.transcribe_only:
                    self._message(json.dumps({"type": "input.text.append", "text": text,
                                              "audio_epoch": current}, ensure_ascii=False))
            self.audio_processed += len(pcm) // 4
            await self.check_audio_end()


class Relay:
    """One upstream session per negotiated channel. No action is ever executed here."""

    def __init__(self, http, call, identity, memory, paired=None):
        self.http = http
        self.paired = paired
        self.call = call
        self.identity = identity
        self.memory = memory
        self.ws = None
        self.write_lock = asyncio.Lock()
        self.transitions = deque(maxlen=32)
        self.active = False
        self.local_events = False
        self.desktop_tools = False
        self.reasoning_effort = "none"
        self.frames = {}
        self.metadata = {}
        self.last_stamp = 0
        self.generation = None
        self.batch_seq = 0
        self.released = {}
        self.revoked_reviews = deque(maxlen=128)
        self.evicted_through = 0
        self.tool_phase = None
        self.pending = None
        self.review = None
        self.inflight = None
        self.captures = {}
        self.pulls = deque()
        self.results = {}
        self.result_size = 0
        self.reference = ""
        self.deferred_task = None
        self.context_id = 0
        self.pending_context = None

    async def start(self, settings):
        self.context = settings["context"]
        self.desktop_tools = settings.get("desktop_tools", False)
        self.reasoning_effort = settings.get("reasoning_effort", "none")
        self.confirm_actions = self.desktop_tools or settings["confirm_actions"]
        self.local_events = settings["local_events"]
        self.pulls.extend(settings["history_requests"])
        model = self.identity["model"]
        url, options = self.paired or (UPSTREAM, {})
        try:
            self.ws = await self.http.ws_connect(url, params={"model": model}, heartbeat=20, **options)
        except (ClientError, TimeoutError):
            if self.paired:
                await self.call.send({"type": "error", "error": {"message": "直连失败，请检查网络、配对码和引擎状态。"}})
            raise
        event = await self.ws.receive_json()
        if event["type"] != "session.created" or event["session"]["model"] != model:
            raise ConnectionError("Unexpected Basalt session")
        ss = dict(self.identity)
        ss.setdefault("sessionID", self.identity.get("id"))
        ss.setdefault("stateRevision", self.identity.get("state_revision"))
        hid = self.identity.get("history_session_id")
        if hid:
            for k in ("historyID", "historyId", "historySessionID", "historySessionId"):
                ss.setdefault(k, hid)
        await self.call.send({"type": "session.created", "session": ss})
        if self.pulls:
            await self.call.send(self.memory.request(*self.pulls[0]))
        self.call._spawn(self.forward())

    async def next_pull(self, result=None):
        self.pulls.popleft()
        if result is not None:
            kind, ident, data = result
            self.result_size -= len(self.results.pop((kind, ident), b""))
            self.results[kind, ident] = data
            self.result_size += len(data)
            while self.result_size > PULL_CACHE_LIMIT:
                self.result_size -= len(self.results.pop(next(iter(self.results))))
            if kind == "history":
                self.add_reference(data)
        if self.pulls:
            await self.call.send(self.memory.request(*self.pulls[0]))
        elif self.deferred_task is not None:
            task, self.deferred_task = self.deferred_task, None
            await self.update(*task)

    def add_reference(self, data):
        # Keep only recent, explicitly requested history text, separate from instructions.
        pieces = [self.reference] if self.reference else []
        for item in json.loads(data):
            if isinstance(item, dict):
                item = item.get("text", item.get("content"))
            if isinstance(item, str) and item.strip():
                pieces.append(item)
        self.reference = "\n".join(pieces).encode()[-CONTEXT_LIMIT:].decode(errors="ignore")

    async def write(self, event, jpeg=None):
        # A control reply or safety stop must never split a frame's metadata and bytes.
        async with self.write_lock:
            if event is not None and jpeg is not None:
                await self.ws.send_json(event, dumps=compact_json)
            elif event is not None:
                await self.ws.send_json(event)
            if jpeg is not None:
                await self.ws.send_bytes(jpeg)

    def clear_frames(self):
        # Include unpaired entries and any frame still in the RTC JPEG sampler.
        if self.desktop_tools:
            self.last_stamp = max(self.last_stamp, self.call.latest_stamp, *self.frames, *self.metadata)
        self.frames.clear()
        self.metadata.clear()

    def deactivate(self):
        self.active = False
        self.tool_phase = None
        self.pending_context = None
        self.clear_frames()

    def set_audio(self, enabled):
        self.call.audio_epoch += 1
        self.call.audio_enabled = enabled
        self.call.audio_end = None
        self.call.audio_processed = 0

    async def update(self, text, context, live=False):
        self.deactivate()
        if self.pulls:
            self.deferred_task = (text, context, live)
            return
        self.transitions.append("task.activate")
        goal = f"{context}\n{text}" if context else text
        session = {"mode": "agent", "instructions": goal}
        if self.reference:
            session["reference"] = self.reference
        if self.desktop_tools:
            session.update(desktop_tools=True, reasoning_effort=self.reasoning_effort)
        if live:
            session["live"] = True
        await self.write({"type": "session.update", "session": session})

    async def stop_task(self, kind, scope=None):
        self.deactivate()
        self.deferred_task = None
        self.set_audio(False)
        self.transitions.append(kind)
        stop = {"type": "session.stop"}
        if isinstance(scope, str) and scope:
            stop["scope"] = scope
        await self.write(stop)

    async def pair(self, parts, stamp, value):
        # Video RTP and the ordered data channel are independent. Retain a bounded
        # window (one second of sampled frames), never match by arrival order.
        if stamp <= self.last_stamp or stamp in parts:
            return
        parts[stamp] = value
        if len(parts) > 8:
            parts.pop(next(iter(parts)))
        await self.flush_frame()

    async def flush_frame(self):
        if not self.active or self.inflight is not None:
            return
        for stamp in list(self.frames):
            if stamp not in self.metadata:
                continue
            packet, jpeg = self.metadata.pop(stamp), self.frames.pop(stamp)
            generation = packet["metadata"]["generation"]
            if stamp <= self.last_stamp or (self.generation is not None and generation < self.generation):
                continue
            self.inflight = self.last_stamp = stamp
            self.generation = generation
            for parts in (self.frames, self.metadata):
                for stale in [key for key in parts if key <= stamp]:
                    del parts[stale]
            await self.write(packet, jpeg)
            return

    async def video(self, jpeg, timestamp_ms):
        if not self.active:
            return
        if self.desktop_tools:
            if not timestamp_ms:
                await self.call.send({"type": "error", "error": {"message": "Missing video capture timestamp"}})
                return
            await self.pair(self.frames, timestamp_ms, jpeg)
        elif self.inflight is None:
            self.inflight = timestamp_ms
            await self.write(None, jpeg)

    def timing(self, event):
        stamp = self.captures.get(event["frame_id"])
        return {"input_video_capture_ntp_ms": stamp} if stamp else {}

    async def send_command(self, command):
        if self.local_events:
            self.batch_seq += 1
            update = command.copy()
            update.pop("type")
            if command["op"] == "ready":
                update["command"] = update.pop("action")
            elif command["op"] == "delta":
                update["append"] = update.pop("delta")
                update["field"] = "text"
            command = {**command, "batch_seq": self.batch_seq, "updates": [update]}
        await self.call.send(command)

    async def release(self, ready):
        await self.send_command(ready)
        self.released[ready["command_id"]] = ready["command_type"]
        if self.desktop_tools and ready["command_type"] in RESULT_TOOLS:
            self.tool_phase = "released"
        if len(self.released) > 128:
            self.released.pop(next(iter(self.released)))

    async def propose(self, event):
        if self.desktop_tools and 0 < event["frame_id"] <= self.evicted_through:
            await self.write({"type": "action.ack", "action_id": event["action_id"], "status": "cancelled"})
            await self.call.send({"type": "agent.waiting", "needs_refresh": True, "wait_ms": 0})
            return
        self.tool_phase = None
        self.pending = event["action_id"]
        action = event.get("action")
        name = action.get("type") if isinstance(action, dict) else None
        command = {"type": "computer.commands", "command_id": self.pending,
                   "command_type": name if isinstance(name, str) else "invalid", "frame_id": event["frame_id"],
                   "revision": event["revision"], **self.timing(event)}
        if "speech_revision" in event:
            command["speech_revision"] = event["speech_revision"]
        await self.send_command({**command, "op": "begin"})
        if self.desktop_tools and not valid_tool(action):
            ident, self.pending, self.review = self.pending, None, None
            self.active = False
            await self.call.send({**command, "type": "computer.safety.started", "check_id": ident,
                                  "auto_review": True, "requires_approval": False})
            await self.call.send({"type": "computer.safety.finished", "command_id": ident, "check_id": ident,
                                  "approved": False, "outcome": "blocked", "reason": "invalid_tool"})
            await self.send_command({**command, "op": "cancelled", "reason": "invalid_tool"})
            await self.write({"type": "action.ack", "action_id": ident, "status": "cancelled"})
            await self.stop_task("computer.input.nack", "safety")
            return
        if self.local_events and name in ("type", "ink"):
            preview = action["text"]
            for offset in range(0, len(preview), 64):
                await self.send_command({**command, "op": "delta", "preview": True,
                                         "delta": preview[offset:offset + 64]})
        ready = {**command, "op": "ready", "action": action}
        if self.confirm_actions:
            self.review = ready
            await self.call.send({**command, "type": "computer.safety.started",
                                  "check_id": self.pending, "action": action})
        else:
            await self.release(ready)

    async def decide(self, event):
        approved = event["approved"]
        if (not self.review or type(approved) is not bool
                or event.get("check_id", self.pending) != self.pending):
            raise ValueError
        ready, self.review = self.review, None
        await self.call.send({"type": "computer.safety.finished", "command_id": self.pending,
                              "check_id": self.pending, "approved": approved,
                              "outcome": "allowed" if approved else "blocked"})
        if approved:
            await self.release(ready)
        else:
            ready.pop("action")
            await self.send_command({**ready, "op": "cancelled", "reason": "denied"})
            ident, self.pending = self.pending, None
            await self.write({"type": "action.ack", "action_id": ident, "status": "cancelled"})

    async def receive(self, raw):
        if len(self.transitions) == self.transitions.maxlen:
            self.call.stop()
            return
        # Only the very next input may consume a detached context, even on error.
        pending_context, self.pending_context = self.pending_context, None
        try:
            event = json.loads(raw)
            kind = event["type"]
            if kind == "input.context":
                self._receive_context(event, pending_context)
            elif kind in ("input.text.append", "task.activate"):
                await self._receive_text(event, pending_context)
            elif kind == "input.speech" and self.active and self.desktop_tools:
                await self.write(event)
            elif kind == "input.audio.enable":
                await self._receive_audio_enable(event)
            elif kind == "input.audio.end":
                await self._receive_audio_end(event)
            elif kind == "input.video.metadata":
                await self._receive_video_metadata(event)
            elif kind == "computer.input.nack":
                await self._receive_nack(event)
            elif kind in ("task.dismiss", "task.finish"):
                await self._receive_stop(event)
            elif kind == "computer.safety.finished":
                await self._receive_safety(event)
            elif kind == "computer.command.results":
                await self._receive_result(event)
            elif kind == "tool.result.submit":
                await self._receive_tool_result(event)
            elif kind in ("memory.attachment.unavailable", "memory.history.unavailable"):
                await self._receive_memory_unavailable(event)
            elif memory.handles(event):
                await self._receive_memory(event)
            else:
                raise ValueError
            return
        except (ValueError, KeyError, TypeError, RecursionError):
            pass
        await self.call.send({"type": "error", "error": {"message": "Invalid or stale input"}})

    def _receive_context(self, event, pending_context):
        ident = event["id"]
        data = base64.b64decode(event["data"], validate=True)
        if (pending_context is not None or type(ident) is not int or ident <= self.context_id
                or not 0 < len(data) <= CONTEXT_LIMIT):
            raise ValueError
        self.pending_context = data.decode()
        self.context_id = ident

    async def _receive_text(self, event, pending_context):
        kind = event["type"]
        text = event["text"]
        if pending_context is not None or "context_id" in event:
            if (kind != "input.text.append" or pending_context is None or "context" in event
                    or type(event.get("context_id")) is not int or event["context_id"] != self.context_id):
                raise ValueError
            context = pending_context
        else:
            context = event.get("context", self.context)
        if "audio_epoch" in event and (event["audio_epoch"] != self.call.audio_epoch
                                       or not self.call.audio_enabled):
            return
        if not (isinstance(text, str) and text.strip() and len(text.encode()) <= TASK_LIMIT
                and isinstance(context, str) and len(context.encode()) <= CONTEXT_LIMIT):
            raise ValueError
        live = event.get("live", False)
        if type(live) is not bool or (live and not self.desktop_tools):
            raise ValueError
        await self.update(text, context, live)

    async def _receive_audio_enable(self, event):
        if self.transitions or not self.call.asr_factory or self.call.audio_enabled:
            raise ValueError
        self.set_audio(True)
        await self.call.send({"type": "input.audio.enabled"})

    async def _receive_audio_end(self, event):
        target = event["samples"]
        if (not self.call.transcribe_only or not self.call.asr_factory or not self.call.audio_enabled
                or self.call.audio_end is not None or type(target) is not int or target <= 0):
            raise ValueError
        self.call.audio_end = target
        await self.call.check_audio_end()

    async def _receive_video_metadata(self, event):
        stamp, metadata = event["input_video_capture_ntp_ms"], event["metadata"]
        if (not self.desktop_tools or not self.active or type(stamp) is not int
                or not 0 < stamp < 1 << 63 or not isinstance(metadata, dict)
                or type(metadata.get("generation")) is not int):
            raise ValueError
        packet = {"type": "input_video_frame.context", "input_video_capture_ntp_ms": stamp,
                  "metadata": metadata}
        memory._encode(packet, memory.MESSAGE_LIMIT)
        await self.pair(self.metadata, stamp, packet)

    async def _receive_nack(self, event):
        if "nack_ts_ms" in event:
            # v2 physical takeover: a timestamped NACK keeps the task and its
            # transition log untouched; Basalt resynchronises on a later frame.
            stamp = event["nack_ts_ms"]
            if event.get("scope") != "desktop" or type(stamp) is not int or not 0 < stamp < 1 << 63:
                raise ValueError
            await self.write({"type": "input.nack", "scope": "desktop", "nack_ts_ms": stamp})
            return
        # A physical takeover must also cancel any *in-flight* decode.
        await self.stop_task("computer.input.nack", event.get("scope"))

    async def _receive_stop(self, event):
        await self.stop_task(event["type"])

    async def _receive_safety(self, event):
        if event["command_id"] in self.revoked_reviews:
            return
        if not self.active or not self.pending or event["command_id"] != self.pending:
            raise ValueError
        await self.decide(event)

    async def _receive_result(self, event):
        # A revoked but already released command can have an in-flight ACK.
        # Basalt owns its final state and will reply action.ignored for stale IDs.
        ident = event["command_id"]
        status = event.get("command_result", event.get("status"))
        feedback = event.get("feedback", "")
        if (ident not in self.released or status not in ("started", "completed", "failed", "cancelled")
                or not isinstance(feedback, str) or len(feedback.encode()) > 512):
            raise ValueError
        ack = {"type": "action.ack", "action_id": ident, "status": status}
        if "feedback" in event:
            ack["feedback"] = feedback
        if self.active and self.pending == ident:
            if status != "started":
                self.tool_phase = None
            elif self.tool_phase == "released":
                self.tool_phase = "starting"
        await self.write(ack)

    @staticmethod
    def _result_extras(event):
        extras = {}
        if "mode" in event:
            if event["mode"] not in ("full", "diff"):
                raise ValueError
            extras["mode"] = event["mode"]
        if "truncated" in event:
            if type(event["truncated"]) is not bool:
                raise ValueError
            extras["truncated"] = event["truncated"]
        if "frame_id" in event:
            if type(event["frame_id"]) is not int or event["frame_id"] <= 0:
                raise ValueError
            extras["frame_id"] = event["frame_id"]
        return extras

    async def _receive_tool_result(self, event):
        ident, status, output = event["call_id"], event["status"], event["output"]
        extras = self._result_extras(event)
        async with self.write_lock:
            # Historical IDs permit late ordinary ACKs, never late desktop contents.
            if (not self.desktop_tools or not self.active or ident != self.pending
                    or self.released.get(ident) not in RESULT_TOOLS or self.tool_phase != "started"
                    or status not in ("completed", "failed")
                    or not isinstance(output, str) or len(output.encode()) > TOOL_OUTPUT_LIMIT):
                raise ValueError
            self.tool_phase = None
            await self.ws.send_json({"type": "tool.result.submit", "call_id": ident, "status": status,
                                     "output": output, **extras})

    async def _receive_memory_unavailable(self, event):
        self.memory.unavailable(event["type"].split(".")[1], event["id"])
        await self.next_pull()

    async def _receive_memory(self, event):
        for response in self.memory.receive(event):
            await self.call.send(response)
        if result := self.memory.take():
            await self.next_pull(result)

    async def forward(self):
        try:
            async for message in self.ws:
                await self._forward_event(message.json())
            if not self.call.closed.is_set():
                await self.call.send({"type": "error", "error": {
                    "message": f"Basalt WebSocket closed ({self.ws.close_code})"}})
        finally:
            self.call.stop()

    async def _forward_event(self, event):
        kind = event["type"]
        if kind in ("session.updated", "session.stopped"):
            await self._forward_session(event, kind)
        elif kind == "input_video_frame.accepted":
            await self._forward_accepted(event)
        elif self.local_events and kind in (
                "input_video_frame.rejected", "input_video_frame.encoded",
                "inference.delta", "inference.done"):
            name = "computer.frame.telemetry" if kind == "input_video_frame.encoded" else kind
            await self.call.send({**event, "type": name, **self.timing(event)})
        elif kind == "inference.started" and self.active:
            await self.call.send({**event, "type": "computer.inspect.started", **self.timing(event)})
        elif kind in ("input.nack.acknowledged", "live.updated", "live.done"):
            await self.call.send(event)
        elif kind == "action.created" and self.active:
            await self.propose(event)
        elif kind == "action.cancelled" and self.pending == event["action_id"]:
            await self._forward_cancelled(event)
        elif kind in ("action.acknowledged", "action.ignored"):
            await self._forward_ack(event, kind)
        elif kind in ("agent.done", "agent.waiting", "agent.say", "error"):
            await self._forward_agent(event, kind)

    async def _forward_session(self, event, kind):
        transition = self.transitions.popleft()
        if (transition == "task.activate") != (kind == "session.updated"):
            raise ConnectionError("Unexpected session transition")
        self.active = not self.transitions and kind == "session.updated"
        self.pending = self.review = self.tool_phase = None
        self.clear_frames()
        self.inflight = None
        self.captures.clear()
        if kind == "session.stopped":
            if transition != "computer.input.nack":
                await self.call.send({"type": transition})
            await self.call.send(event)
        elif self.active:
            await self.call.send({"type": "task.activate"})

    async def _forward_accepted(self, event):
        if self.inflight:
            self.captures[event["frame_id"]] = self.inflight
            if len(self.captures) > FRAME_WINDOW:
                self.evicted_through = next(iter(self.captures))
                self.captures.pop(self.evicted_through)
        self.inflight = None
        if self.local_events:
            await self.call.send({**event, **self.timing(event)})
        if self.desktop_tools:
            await self.flush_frame()

    async def _forward_cancelled(self, event):
        self.tool_phase = None
        if self.review:
            self.revoked_reviews.append(self.pending)
            self.review = None
            await self.call.send({"type": "computer.safety.finished",
                                  "command_id": self.pending, "cancelled": True,
                                  "check_id": self.pending, "outcome": "cancelled"})
        await self.send_command({"type": "computer.commands", "op": "cancelled",
                                 "command_id": self.pending, "frame_id": event["frame_id"],
                                 "reason": event["reason"], **self.timing(event)})
        self.pending = None

    async def _forward_ack(self, event, kind):
        if event["action_id"] == self.pending:
            if kind == "action.ignored" or event.get("status") in ("completed", "cancelled", "failed"):
                self.pending = self.tool_phase = None
            elif self.active and event.get("status") == "started" and self.tool_phase == "starting":
                self.tool_phase = "started"
        await self.call.send(event)

    async def _forward_agent(self, event, kind):
        if kind == "agent.say":
            if self.active:
                await self.call.send(event)
            return
        if kind == "error" and self.transitions:
            self.transitions.popleft()
        if kind in ("agent.done", "error"):
            self.deactivate()
            self.set_audio(False)
        await self.call.send({"type": "task.finish", "text": event.get("text", "")}
                             if kind == "agent.done" else event)

    async def close(self):
        self.memory.clear()
        self.results.clear()
        self.pulls.clear()
        self.frames.clear()
        self.metadata.clear()
        self.reference = ""
        self.deferred_task = None
        self.pending_context = None
        if self.ws:
            await self.ws.close()


def parse_offer(payload):
    session = payload["session"]
    transport = payload["transport"]
    if not isinstance(session, dict) or transport["type"] != "offer":
        raise ValueError
    if payload.get("dot_id", DOT_ID) != DOT_ID or type(payload.get("instant_connect", False)) is not bool:
        raise ValueError
    model = session.get("model", MODEL)
    context = session.get("context", "")
    if not isinstance(model, str) or not 0 < len(model) <= 256:
        raise ValueError
    if not isinstance(context, str) or len(context.encode()) > CONTEXT_LIMIT:
        raise ValueError
    history = session.get("history_session_id")
    if history is not None and (not isinstance(history, str) or len(history.encode()) > 256):
        raise ValueError
    flags = {name: session.get(name, False) for name in (
        "confirm_actions", "local_events", "transcribe_only", "desktop_tools")}
    if any(type(value) is not bool for value in flags.values()):
        raise ValueError
    effort = session.get("reasoning_effort", "none")
    if effort not in ("none", "low", "high", "max"):
        raise ValueError
    requests = session.get("history_requests", [])
    if not isinstance(requests, list):
        raise ValueError
    pulls = []
    for entry in requests:
        kind, ident = entry["kind"], entry["id"]
        if kind not in ("history", "attachment") or not isinstance(ident, str) or not ident:
            raise ValueError
        memory._encode({"type": f"memory.{kind}.request", "id": ident}, memory.MESSAGE_LIMIT)
        pulls.append((kind, ident))
    raw = transport["sdp"]
    if not isinstance(raw, str):
        raise ValueError
    rtc.validate_sdp(raw, allow_audio=True)
    state = memory.Memory.bootstrap(session)
    identity = {"model": model, "id": uuid.uuid4().hex, "state_revision": state.state_revision,
                "history_session_id": history}
    if flags["local_events"]:
        identity["local_events"] = True
    if flags["desktop_tools"]:
        identity.update(desktop_tools=True, reasoning_effort=effort)
    return raw, identity, {"context": context, "history_requests": pulls,
                            "reasoning_effort": effort, **flags}, state


CLIENT_KEY = web.AppKey("client", ClientSession)


def _require_local(request):
    if (request.remote != rtc.HOST or request.host != f"{rtc.HOST}:{PORT}"
            or "Origin" in request.headers or "Authorization" in request.headers):
        raise web.HTTPForbidden()


def _finished(calls, call, task):
    calls.pop(call, None)
    if not task.cancelled() and (exc := task.exception()):
        rtc.log.warning("SD session stopped (%s)", type(exc).__name__)


def _resources(calls):
    async def resources(app):
        trace = TraceConfig()
        trace.on_request_redirect.append(no_redirect)
        async with ClientSession(cookie_jar=DummyCookieJar(), trace_configs=[trace]) as http:
            app[CLIENT_KEY] = http
            yield
            for call in calls:
                call.stop()
            await asyncio.gather(*calls.values(), return_exceptions=True)

    return resources


async def _health(request, asr_factory):
    _require_local(request)
    return web.json_response({"status": "ok", "asr": asr_factory is not None})


async def _offer(request, asr_factory, calls, paired=None):
    _require_local(request)
    if request.content_type != "application/json":
        raise web.HTTPUnsupportedMediaType()
    try:
        payload = await request.json()
        raw, identity, settings, state = parse_offer(payload)
        if len(calls) >= rtc.MAX_CALLS:
            raise web.HTTPTooManyRequests()
        # Reuse rtc.py's bounded queues, loopback ICE, 8 fps sampler and call lifetime.
        call = SDCall(asr_factory, local_events=settings["local_events"],
                      transcribe_only=settings["transcribe_only"])
        pc = call.pc
        relay = Relay(request.app[CLIENT_KEY], call, identity, state, paired)
        task = asyncio.create_task(call.run(lambda _: relay, settings))
        calls[call] = task
        task.add_done_callback(lambda done: _finished(calls, call, done))
        try:
            async with asyncio.timeout(rtc.OPEN_TIMEOUT):
                call._channel(pc.createDataChannel("", negotiated=True, id=0))
                for media in rtc.sdp.SessionDescription.parse(raw).media:
                    if media.kind == "application":
                        continue
                    transceiver = pc.addTransceiver(media.kind, direction="recvonly")
                    codecs = RTCRtpReceiver.getCapabilities(media.kind).codecs
                    required = "video/h264" if media.kind == "video" else "audio/opus"
                    codecs = [c for c in codecs if c.mimeType.lower() == required]
                    if not codecs or not any(c.mimeType.lower() == required
                                             and (media.kind == "video" or c.channels == 2)
                                             for c in media.rtp.codecs):
                        raise ValueError
                    transceiver.setCodecPreferences(codecs)
                await pc.setRemoteDescription(RTCSessionDescription(raw, "offer"))
                await pc.setLocalDescription(await pc.createAnswer())
                answer = pc.localDescription.sdp
                rtc.validate_sdp(answer, answer=True, allow_audio=True)
                result = {"session": identity, "transport": {"type": "webrtc", "sdp": answer}}
                if "dot_id" in payload:
                    result["dot_id"] = payload["dot_id"]
                return web.json_response(result)
        except BaseException:
            call.stop()
            raise
    except (AssertionError, LookupError, ValueError, TypeError, RecursionError,
            InvalidStateError, OperationError):
        raise web.HTTPBadRequest(text="Invalid or unsupported offer") from None
    except TimeoutError:
        raise web.HTTPRequestTimeout() from None


def application(asr_factory: Callable[[], ASR] | None = None, *, paired=None, ticket=None):
    rtc.configure_loopback()
    app = web.Application(client_max_size=HTTP_LIMIT)
    calls = {}

    async def health(request):
        return await _health(request, asr_factory)

    async def offer(request):
        nonlocal ticket
        if paired:
            # Other local processes must not borrow the paired GPU connection.
            supplied = request.headers.get("X-Peer-Ticket", "").encode()
            if not ticket or not secrets.compare_digest(supplied, ticket.encode()):
                raise web.HTTPForbidden()
            ticket = None
        return await _offer(request, asr_factory, calls, paired)

    app.cleanup_ctx.append(_resources(calls))
    app.router.add_get("/health", health)
    app.router.add_post("/realtime/sd", offer)
    return app


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--asr", type=Path, help="Optional on-device recognizer model directory")
    args = parser.parse_args()
    factory = None
    if args.asr:
        from .asr import asr_factory

        factory = asr_factory(args.asr)
    web.run_app(application(factory), host=rtc.HOST, port=PORT, access_log=None)
