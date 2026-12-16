"""No desktop, microphone, account or app required. The live test sends a synthetic target."""

import asyncio
import base64
import io
import json
import os
import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

from aiohttp.test_utils import TestClient, TestServer
from aiortc import (
    AudioStreamTrack, RTCConfiguration, RTCPeerConnection, RTCSessionDescription,
    VideoStreamTrack, sdp,
)
from av import CodecContext, VideoFrame
from PIL import Image, ImageDraw

from serve.realtime import rtc
from . import media, peer, sd


class TimestampTests(unittest.TestCase):
    def test_h264_sei_with_encoder_metadata(self):
        png = io.BytesIO()
        Image.new("RGB", (128, 128)).save(png, format="PNG")
        packet = media.Screen().encode(png.getvalue(), 123)
        frame, = CodecContext.create("h264", "r").decode(packet)
        self.assertEqual(sd.capture_stamp(frame), 123)

    def test_no_invented_capture_times(self):
        class Data(bytes):
            type = sd.Type.SEI_UNREGISTERED
            buffer_size = 64

        def frame(payload):
            return SimpleNamespace(side_data=[Data(bytes(16) + payload)])

        self.assertEqual(sd.capture_stamp(frame(b"encoder build")), 0)
        self.assertEqual(sd.capture_stamp(frame(b'{"input_video_capture_ntp_ms":true}')), 0)
        self.assertEqual(sd.capture_stamp(frame(b'{"input_video_capture_ntp_ms":123}')), 123)


INSPECT_ACTION = {"type": "inspect", "bounds": [0, 0, 1000, 1000],
                  "depth": 8, "line_budget": 80, "mode": "full"}
V2_ACTIONS = [
    {"type": "click", "x": 0, "y": 1000},
    {"type": "click_ex", "x": 500, "y": 500, "button": "right", "count": 2,
     "modifiers": ["cmd", "shift", "opt", "ctrl"]},
    {"type": "move", "x": 1, "y": 2},
    {"type": "drag", "x1": 0, "y1": 0, "x2": 1000, "y2": 1000, "button": "middle",
     "modifiers": ["fn"]},
    {"type": "scroll", "x": 100, "y": 200, "dy": -1000, "dx": 1000},
    {"type": "confirm", "ms": 200, "x": 100, "y": 200},
    {"type": "type", "text": "hello"},
    {"type": "key", "key": "Enter"},
    {"type": "hotkey", "key": "c", "modifiers": ["cmd"]},
    {"type": "open_app", "name": "Safari"},
    {"type": "wait", "ms": 0},
    {"type": "done"},
    INSPECT_ACTION,
    {"type": "peek", "target": "12"},
    {"type": "screenshot"},
    {"type": "ink", "text": "circle 100,100,10"},
]


class ValidToolTests(unittest.TestCase):
    def test_accepts_all_v2_shapes(self):
        for action in V2_ACTIONS:
            with self.subTest(action=action):
                self.assertTrue(sd.valid_tool(action))

    def test_accepts_boundaries_and_variants(self):
        valid = [
            {"type": "click", "x": 1000, "y": 0},
            {"type": "click_ex", "x": 0, "y": 0, "button": "left", "count": 1, "modifiers": []},
            {"type": "click_ex", "x": 0, "y": 0, "button": "middle", "count": 2,
             "modifiers": ["cmd", "shift", "opt", "ctrl"]},
            {"type": "drag", "x1": 0, "y1": 0, "x2": 1000, "y2": 1000, "button": "left", "modifiers": []},
            {"type": "scroll", "x": 0, "y": 1000, "dy": 0, "dx": 0},
            {"type": "confirm", "ms": 10000, "x": 1000, "y": 0},
            {"type": "wait", "ms": 5000},
            {"type": "hotkey", "key": "`", "modifiers": ["opt"]},
            {"type": "hotkey", "key": "F1", "modifiers": ["cmd"]},
            {"type": "key", "key": "F1"}, {"type": "key", "key": "F12"},
            {"type": "type", "text": "é" * 512},
            {"type": "ink", "text": "x"},
            {"type": "open_app", "name": "Google Chrome"},
        ]
        for action in valid:
            with self.subTest(action=action):
                self.assertTrue(sd.valid_tool(action))
        for key in sd.KEYS:
            self.assertTrue(sd.valid_tool({"type": "key", "key": key}), key)
        for bounds in ([0, 0, 1000, 1000], [0, 0, 0, 0], [100, 200, 300, 400]):
            self.assertTrue(sd.valid_tool({"type": "inspect", "bounds": bounds}))
        self.assertTrue(sd.valid_tool({"type": "seq", "steps": [
            {"type": "click", "x": 10, "y": 20}, {"type": "type", "text": "hi"},
            {"type": "key", "key": "Enter"}]}))
        for extra in ({"depth": 8}, {"line_budget": 80}, {"mode": "diff"},
                      {"depth": 8, "line_budget": 80, "mode": "diff"}):
            self.assertTrue(sd.valid_tool({"type": "inspect", "bounds": [0, 0, 1000, 1000], **extra}))

    def test_rejects_invalid_shapes(self):
        modifier_names = ["cmd", "shift", "opt", "ctrl", "fn"]
        invalid = [
            None, [], "click", {}, {"type": "unknown"},
            # `click` is the plain short form; extended clicks use click_ex.
            {"type": "click", "x": 1}, {"type": "click", "x": True, "y": 1},
            {"type": "click", "x": -1, "y": 1}, {"type": "click", "x": 1001, "y": 1},
            {"type": "click", "x": 1.0, "y": 1}, {"type": "click", "x": 1, "y": 2, "button": "left"},
            {"type": "click", "x": 1, "y": 2, "modifiers": ["cmd"]},
            {"type": "click", "x": 1, "y": 2, "space": "image"},
            {"type": "click_ex", "x": 1, "y": 2, "button": "left", "count": 1},
            {"type": "click_ex", "x": 1, "y": 2, "button": "center", "count": 1, "modifiers": []},
            {"type": "click_ex", "x": 1, "y": 2, "button": "left", "count": 0, "modifiers": []},
            {"type": "click_ex", "x": 1, "y": 2, "button": "left", "count": 3, "modifiers": []},
            {"type": "click_ex", "x": 1, "y": 2, "button": "left", "count": True, "modifiers": []},
            {"type": "click_ex", "x": 1, "y": 2, "button": "left", "count": 1, "modifiers": "cmd"},
            {"type": "click_ex", "x": 1, "y": 2, "button": "left", "count": 1, "modifiers": ["super"]},
            {"type": "click_ex", "x": 1, "y": 2, "button": "left", "count": 1, "modifiers": ["cmd", "cmd"]},
            {"type": "click_ex", "x": 1, "y": 2, "button": "left", "count": 1, "modifiers": modifier_names},
            {"type": "click_ex", "x": 1, "y": 2, "button": "left", "count": 1, "modifiers": [],
             "space": "desktop"},
            {"type": "move", "x": 1, "y": 1001}, {"type": "move", "x": 1, "y": 2, "space": "image"},
            {"type": "drag", "x1": 0, "y1": 0, "x2": 1, "y2": 1, "button": "left"},
            {"type": "drag", "x1": 0, "y1": 0, "x2": 1, "y2": 1, "modifiers": []},
            {"type": "drag", "x1": 0, "y1": 0, "x2": 1001, "y2": 1, "button": "left", "modifiers": []},
            {"type": "drag", "x1": 0, "y1": 0, "x2": 1, "y2": 1, "button": "up", "modifiers": []},
            {"type": "drag", "x1": 0, "y1": 0, "x2": 1, "y2": 1, "button": "left", "modifiers": ["meta"]},
            # v2 scroll requires x,y,dy,dx; the old {type,dy} shape is not valid.
            {"type": "scroll", "dy": 5},
            {"type": "scroll", "x": 1, "y": 2, "dy": 5},
            {"type": "scroll", "x": 1, "y": 2, "dy": 1001, "dx": 0},
            {"type": "scroll", "x": 1, "y": 2, "dy": 0, "dx": -1001},
            {"type": "scroll", "x": 1, "y": 2, "dy": True, "dx": 0},
            {"type": "scroll", "x": 1, "y": 2, "dy": 0, "dx": 0, "extra": 0},
            {"type": "confirm", "ms": 199, "x": 1, "y": 1},
            {"type": "confirm", "ms": 10001, "x": 1, "y": 1},
            {"type": "confirm", "ms": True, "x": 1, "y": 1},
            {"type": "confirm", "x": 1, "y": 1},
            {"type": "confirm", "ms": 500, "x": 1, "y": 1, "space": "image"},
            {"type": "type", "text": ""}, {"type": "type", "text": "é" * 513},
            {"type": "type", "text": 1}, {"type": "type", "text": "x", "extra": 1},
            {"type": "ink", "text": ""}, {"type": "ink", "text": "  \n"},
            {"type": "ink", "text": "x" * 513},
            {"type": "key", "key": "F13"}, {"type": "key", "key": "enter"},
            {"type": "key", "key": "A"}, {"type": "key", "key": ""},
            {"type": "key", "key": 1}, {"type": "key"},
            {"type": "hotkey", "key": "c"},
            {"type": "hotkey", "key": "c", "modifiers": []},
            {"type": "hotkey", "key": "F13", "modifiers": ["cmd"]},
            {"type": "hotkey", "key": "c", "modifiers": ["cmd", "cmd"]},
            {"type": "hotkey", "key": "c", "modifiers": ["cmd"], "extra": 1},
            {"type": "open_app"}, {"type": "open_app", "name": ""},
            {"type": "open_app", "name": "   "}, {"type": "open_app", "name": "x" * 129},
            {"type": "open_app", "name": 1}, {"type": "open_app", "name": "Safari", "extra": 1},
            {"type": "wait"}, {"type": "wait", "ms": -1}, {"type": "wait", "ms": 5001},
            {"type": "wait", "ms": True}, {"type": "wait", "ms": 1.0},
            {"type": "wait", "ms": 1, "extra": 1},
            {"type": "done", "ms": 0},
            {"type": "inspect"}, {"type": "inspect", "bounds": [0, 0, 1000]},
            {"type": "inspect", "bounds": [0, 0, 1000, 1000, 0]},
            {"type": "inspect", "bounds": [-1, 0, 1000, 1000]},
            {"type": "inspect", "bounds": [0, 0, 1000, 1001]},
            {"type": "inspect", "bounds": [0.0, 0, 1000, 1000]},
            {"type": "inspect", "bounds": [1000, 0, 0, 1000]},
            {"type": "inspect", "bounds": [0, 900, 1000, 100]},
            {"type": "inspect", "bounds": [0, 0, 1000, 1000], "extra": 1},
            {"type": "inspect", "bounds": [0, 0, 1000, 1000], "depth": 7},
            {"type": "inspect", "bounds": [0, 0, 1000, 1000], "depth": True},
            {"type": "inspect", "bounds": [0, 0, 1000, 1000], "line_budget": 79},
            {"type": "inspect", "bounds": [0, 0, 1000, 1000], "line_budget": "80"},
            {"type": "inspect", "bounds": [0, 0, 1000, 1000], "mode": "partial"},
            {"type": "inspect", "bounds": [0, 0, 1000, 1000], "mode": None},
            {"type": "peek"}, {"type": "peek", "target": ""},
            {"type": "peek", "target": "abc"}, {"type": "peek", "target": "12a"},
            {"type": "peek", "target": "1" * 33}, {"type": "peek", "target": 12},
            {"type": "peek", "target": "١"},
            {"type": "peek", "target": "12", "extra": 1},
            {"type": "screenshot", "x": 1}, {"type": "screenshot", "extra": 1},
            {"type": "seq", "steps": [{"type": "click", "x": 1, "y": 2}]},
            {"type": "seq", "steps": [{"type": "click", "x": 1, "y": 2}, {"type": "confirm",
             "x": 1, "y": 2, "ms": 500}]},
            {"type": "seq", "steps": [{"type": "click", "x": 1, "y": 2}, {"type": "seq",
             "steps": [{"type": "key", "key": "Enter"}, {"type": "key", "key": "Enter"}]}]},
            {"type": "seq", "steps": [{"type": "click", "x": 1, "y": 2, "space": "image"},
             {"type": "key", "key": "Enter"}]},
        ]
        for action in invalid:
            with self.subTest(action=action):
                self.assertFalse(sd.valid_tool(action))


class RelayTests(unittest.IsolatedAsyncioTestCase):
    def desktop_relay(self):
        call = SimpleNamespace(send=AsyncMock(), audio_epoch=0, latest_stamp=0, closed=asyncio.Event(), stop=Mock())
        relay = sd.Relay(None, call, {}, None)
        relay.context = ""
        relay.active = relay.desktop_tools = relay.local_events = relay.confirm_actions = True
        relay.ws = AsyncMock()
        return relay

    async def upstream(self, relay, *events):
        relay.call.closed.set()
        relay.ws.__aiter__.return_value = [SimpleNamespace(json=Mock(return_value=event)) for event in events]
        await relay.forward()

    async def test_desktop_context_and_takeover(self):
        relay = self.desktop_relay()
        relay.context, relay.reasoning_effort = "default", "high"
        event = {"type": "input.text.append", "text": "inspect"}
        await relay.receive(json.dumps({**event, "context": "override"}))
        relay.ws.send_json.assert_awaited_with({"type": "session.update", "session": {
            "mode": "agent", "desktop_tools": True, "reasoning_effort": "high",
            "instructions": "override\ninspect"}})
        await relay.receive(json.dumps(event))
        self.assertEqual(relay.ws.send_json.call_args.args[0]["session"]["instructions"], "default\ninspect")
        await relay.receive(json.dumps({**event, "context": "é" * (sd.CONTEXT_LIMIT // 2 + 1)}))
        self.assertEqual(relay.ws.send_json.call_count, 2)
        self.assertEqual(relay.call.send.call_args.args[0]["type"], "error")
        relay.active = True
        await relay.video(b"unpaired", 123)
        await relay.receive(json.dumps({"type": "computer.input.nack", "scope": "user_input"}))
        relay.ws.send_json.assert_awaited_with({"type": "session.stop", "scope": "user_input"})
        self.assertFalse(relay.active)
        self.assertFalse(relay.frames)

    async def test_timestamped_nack_forwarded_without_stopping(self):
        relay = self.desktop_relay()
        relay.pending = "see"
        relay.tool_phase = "started"
        relay.review = {"marker": True}
        stamp = 1_700_000_000_123
        await relay.receive(json.dumps({"type": "computer.input.nack", "scope": "desktop",
                                        "nack_ts_ms": stamp}))
        relay.ws.send_json.assert_awaited_once_with(
            {"type": "input.nack", "scope": "desktop", "nack_ts_ms": stamp})
        self.assertTrue(relay.active)
        self.assertEqual(relay.pending, "see")
        self.assertEqual(relay.tool_phase, "started")
        self.assertEqual(relay.review, {"marker": True})
        self.assertFalse(relay.transitions)

    async def test_timestamped_nack_bad_fields_never_stop_task(self):
        nack = {"type": "computer.input.nack", "scope": "desktop", "nack_ts_ms": 5}
        for change in ({"scope": "user_input"}, {"scope": None}, {"nack_ts_ms": 0},
                       {"nack_ts_ms": -1}, {"nack_ts_ms": True}, {"nack_ts_ms": "5"},
                       {"nack_ts_ms": None}, {"nack_ts_ms": 1 << 63}):
            with self.subTest(change=change):
                relay = self.desktop_relay()
                await relay.receive(json.dumps({**nack, **change}))
                self.assertEqual(relay.call.send.call_args.args[0]["type"], "error")
                relay.ws.send_json.assert_not_called()
                self.assertTrue(relay.active)
                self.assertFalse(relay.transitions)

    async def test_legacy_nack_still_stops_task(self):
        relay = self.desktop_relay()
        await relay.receive(json.dumps({"type": "computer.input.nack", "scope": "user_input"}))
        relay.ws.send_json.assert_awaited_once_with({"type": "session.stop", "scope": "user_input"})
        self.assertFalse(relay.active)
        self.assertEqual(list(relay.transitions), ["computer.input.nack"])
        await relay.receive(json.dumps({"type": "computer.input.nack"}))
        relay.ws.send_json.assert_awaited_with({"type": "session.stop"})
        self.assertEqual(list(relay.transitions), ["computer.input.nack", "computer.input.nack"])

    async def test_upstream_nack_acknowledged_relayed_without_transition(self):
        relay = self.desktop_relay()
        relay.pending = "see"
        relay.tool_phase = "started"
        relay.review = {"marker": True}
        cancelled = {"type": "action.cancelled", "action_id": "see", "frame_id": 1, "reason": "user_input"}
        ack = {"type": "input.nack.acknowledged", "scope": "desktop",
               "nack_ts_ms": 123, "acked_nack_ts_ms": 123}
        await self.upstream(relay, cancelled, ack)
        sent = [item.args[0] for item in relay.call.send.call_args_list]
        self.assertEqual(sent[-1], ack)
        self.assertIsNone(relay.pending)
        self.assertIsNone(relay.tool_phase)
        self.assertIsNone(relay.review)
        self.assertTrue(relay.active)
        self.assertFalse(relay.transitions)

    async def test_upstream_nack_acknowledged_relayed_without_pending(self):
        relay = self.desktop_relay()
        ack = {"type": "input.nack.acknowledged", "scope": "desktop",
               "nack_ts_ms": 123, "acked_nack_ts_ms": 123}
        await self.upstream(relay, ack)
        self.assertEqual([item.args[0] for item in relay.call.send.call_args_list], [ack])
        self.assertTrue(relay.active)
        self.assertFalse(relay.transitions)

    async def test_detached_context_is_single_use_and_exact(self):
        relay = self.desktop_relay()
        relay.context = "default"
        part = {"type": "input.context", "id": 1, "data": base64.b64encode(b"private").decode()}
        message = {"type": "input.text.append", "context_id": 1, "text": "go"}

        async def reject(event):
            relay.call.send.reset_mock()
            await relay.receive(json.dumps(event))
            self.assertEqual(relay.call.send.call_args.args[0]["type"], "error")
            self.assertIsNone(relay.pending_context)

        for change in ({"id": True}, {"id": 0}, {"data": "??"}, {"data": "/w=="},
                       {"data": base64.b64encode(bytes(sd.CONTEXT_LIMIT + 1)).decode()}):
            await reject({**part, **change})
        await reject(message)
        await relay.receive(json.dumps(part))
        relay.ws.send_json.assert_not_called()
        await relay.receive(json.dumps(message))
        self.assertEqual(relay.ws.send_json.call_args.args[0]["session"]["instructions"], "private\ngo")
        await reject(message)
        await reject(part)
        for ident, change in enumerate(({"context_id": 1}, {"context_id": True}, {"context": "inline"},
                                        {"type": "task.activate"}, {"text": ""}), 2):
            await relay.receive(json.dumps({**part, "id": ident}))
            await reject({**message, "context_id": ident, **change})
            await reject({**message, "context_id": ident})
        self.assertEqual(relay.ws.send_json.call_count, 1)
        await relay.receive(json.dumps({**part, "id": 7}))
        await relay.receive(json.dumps({"type": "computer.input.nack"}))
        await reject({**message, "context_id": 7})
        await relay.receive(json.dumps({"type": "input.text.append", "text": "ordinary"}))
        self.assertEqual(relay.ws.send_json.call_args.args[0]["session"]["instructions"], "default\nordinary")

    async def test_desktop_frame_pairing(self):
        relay = self.desktop_relay()
        meta = {"type": "input.video.metadata", "metadata": {"generation": 2}}
        for stamp in (False, 0, -1, "123"):
            await relay.receive(json.dumps({**meta, "input_video_capture_ntp_ms": stamp}))
            self.assertEqual(relay.call.send.call_args.args[0]["type"], "error")
        await relay.video(b"one", 1)
        await relay.receive(json.dumps({**meta, "input_video_capture_ntp_ms": 2}))
        relay.ws.send_json.assert_not_called()
        relay.ws.send_bytes.assert_not_called()
        await relay.receive(json.dumps({**meta, "input_video_capture_ntp_ms": 1,
                                        "metadata": {"generation": 1}}))
        await relay.video(b"two", 2)
        relay.ws.send_bytes.assert_awaited_once_with(b"one")
        relay.call.closed.set()
        relay.ws.__aiter__.return_value = [
            SimpleNamespace(json=Mock(return_value={"type": "input_video_frame.accepted", "frame_id": stamp}))
            for stamp in (1, 2)
        ]
        await relay.forward()
        writes = [item for item in relay.ws.mock_calls if item[0] in ("send_json", "send_bytes")]
        self.assertEqual([item[0] for item in writes], ["send_json", "send_bytes"] * 2)
        for i, expected in enumerate((b"one", b"two")):
            self.assertEqual(writes[i * 2].args[0], {"type": "input_video_frame.context",
                             "metadata": {"generation": i + 1}, "input_video_capture_ntp_ms": i + 1})
            self.assertEqual(writes[i * 2 + 1].args[0], expected)
        self.assertEqual(relay.captures, {1: 1, 2: 2})

    async def test_desktop_stale_pairs_and_old_task(self):
        relay = self.desktop_relay()

        async def pair(stamp, generation=2):
            await relay.receive(json.dumps({"type": "input.video.metadata", "input_video_capture_ntp_ms": stamp,
                                            "metadata": {"generation": generation}}))
            await relay.video(str(stamp).encode(), stamp)

        await pair(2)
        await pair(1)
        await pair(2)
        await pair(3, generation=1)
        await self.upstream(relay, {"type": "input_video_frame.accepted", "frame_id": 1})
        relay.ws.send_bytes.assert_awaited_once_with(b"2")
        await relay.video(b"unpaired", 4)
        await relay.receive(json.dumps({"type": "input.video.metadata", "input_video_capture_ntp_ms": 5,
                                        "metadata": {"generation": 2}}))
        await relay.receive(json.dumps({"type": "computer.input.nack"}))
        await relay.receive(json.dumps({"type": "input.text.append", "text": "new"}))
        relay.call.latest_stamp = 6  # JPEG encoding has begun but hasn't returned.
        await self.upstream(relay, {"type": "session.stopped"}, {"type": "session.updated"})
        for stamp in (1, 2, 4, 5, 6):
            await pair(stamp)
        await pair(7, generation=1)
        await pair(8)
        self.assertEqual([entry.args[0] for entry in relay.ws.send_bytes.call_args_list], [b"2", b"8"])
        self.assertFalse(relay.frames or relay.metadata)

    async def test_v2_actions_flow_through_propose_ready_unchanged(self):
        for local_events in (True, False):
            for action in V2_ACTIONS:
                with self.subTest(local_events=local_events, action=action["type"]):
                    relay = self.desktop_relay()
                    relay.local_events = local_events
                    await relay.propose({"frame_id": 1, "action_id": "v2", "revision": 2,
                                         "action": action})
                    started = relay.call.send.call_args.args[0]
                    self.assertEqual(started["type"], "computer.safety.started")
                    self.assertEqual(started["command_type"], action["type"])
                    self.assertEqual(started["action"], action)
                    self.assertEqual((started["frame_id"], started["revision"]), (1, 2))
                    await relay.receive(json.dumps({"type": "computer.safety.finished",
                                                    "command_id": "v2", "approved": True}))
                    ready = relay.call.send.call_args.args[0]
                    self.assertEqual(ready["type"], "computer.commands")
                    if local_events:
                        self.assertEqual(ready["updates"][0]["op"], "ready")
                        self.assertEqual(ready["updates"][0]["command"], action)
                    else:
                        self.assertEqual(ready["op"], "ready")
                        self.assertEqual(ready["action"], action)
                    self.assertEqual(relay.released["v2"], action["type"])

    async def started_result_relay(self, action=None, ident="see", frame_id=3):
        relay = self.desktop_relay()
        await relay.propose({"frame_id": frame_id, "action_id": ident, "revision": 1,
                             "action": dict(action or INSPECT_ACTION)})
        await relay.receive(json.dumps({"type": "computer.safety.finished",
                                        "command_id": ident, "approved": True}))
        await relay.receive(json.dumps({"type": "computer.command.results",
                                        "command_id": ident, "status": "started"}))
        await self.upstream(relay, {"type": "action.acknowledged", "action_id": ident,
                                    "status": "started"})
        self.assertEqual(relay.tool_phase, "started")
        relay.ws.send_json.reset_mock()
        return relay

    async def test_tool_result_optional_fields_forwarded(self):
        relay = await self.started_result_relay()
        result = {"type": "tool.result.submit", "call_id": "see", "status": "completed",
                  "output": "root \"OK\" [10,20]", "mode": "diff", "truncated": True,
                  "frame_id": 3}
        await relay.receive(json.dumps({**result, "unexpected": "not forwarded"}))
        relay.ws.send_json.assert_awaited_once_with(result)
        self.assertIsNone(relay.tool_phase)

    async def test_tool_result_optional_field_validation(self):
        base = {"type": "tool.result.submit", "call_id": "see", "status": "completed",
                "output": "tree"}
        invalid = ({"mode": "partial"}, {"mode": None}, {"mode": 1},
                   {"truncated": 1}, {"truncated": "false"}, {"truncated": None},
                   {"frame_id": 0}, {"frame_id": -1}, {"frame_id": "3"},
                   {"frame_id": True}, {"frame_id": 3.0})
        for change in invalid:
            with self.subTest(change=change):
                relay = await self.started_result_relay()
                await relay.receive(json.dumps({**base, **change}))
                self.assertEqual(relay.call.send.call_args.args[0]["type"], "error")
                self.assertEqual(relay.tool_phase, "started")
                relay.ws.send_json.assert_not_called()
        for extras in ({}, {"mode": "full"}, {"truncated": False}, {"frame_id": 3}):
            with self.subTest(extras=extras):
                relay = await self.started_result_relay()
                await relay.receive(json.dumps({**base, **extras}))
                relay.ws.send_json.assert_awaited_once_with({**base, **extras})

    async def test_ink_preview_and_tool_result(self):
        relay = self.desktop_relay()
        action = {"type": "ink", "text": "circle 33,44,10"}
        await relay.propose({"frame_id": 1, "action_id": "draw", "revision": 1, "action": action})
        delta = relay.call.send.call_args_list[1].args[0]["updates"][0]
        self.assertEqual((delta["field"], delta["append"]), ("text", action["text"]))
        result = {"type": "tool.result.submit", "call_id": "draw", "status": "completed",
                  "output": "é" * (sd.TOOL_OUTPUT_LIMIT // 2)}
        await relay.receive(json.dumps(result))
        relay.ws.send_json.assert_not_called()
        await relay.receive(json.dumps({"type": "computer.safety.finished", "command_id": "draw",
                                        "approved": True}))
        for invalid in ({"call_id": "other"}, {"status": "started"}, {"output": result["output"] + "x"}):
            await relay.receive(json.dumps({**result, **invalid}))
            self.assertEqual(relay.call.send.call_args.args[0]["type"], "error")
        relay.ws.send_json.assert_not_called()
        await relay.receive(json.dumps({"type": "computer.command.results", "command_id": "draw",
                                        "status": "started"}))
        await relay.receive(json.dumps(result))
        self.assertEqual(relay.ws.send_json.call_count, 1)
        started = {"type": "action.acknowledged", "action_id": "draw", "status": "started"}
        await self.upstream(relay, started)
        for invalid in ({"call_id": "other"}, {"status": "started"}, {"output": result["output"] + "x"}):
            await relay.receive(json.dumps({**result, **invalid}))
        self.assertEqual(relay.ws.send_json.call_count, 1)
        await relay.receive(json.dumps({**result, "unexpected": "must not forward"}))
        relay.ws.send_json.assert_awaited_with(result)
        await self.upstream(relay, started)
        await relay.receive(json.dumps(result))
        self.assertEqual(relay.ws.send_json.call_count, 2)

    async def test_revoked_inspect_never_sends_output(self):
        for event in ({"type": "computer.input.nack"}, {"type": "task.dismiss"}, {"type": "task.finish"},
                      {"type": "input.text.append", "text": "new"},
                      {"type": "agent.done"}, {"type": "error"},
                      {"type": "action.cancelled", "action_id": "a", "frame_id": 1, "reason": "timeout"},
                      {"type": "action.acknowledged", "action_id": "a", "status": "completed"},
                      {"type": "action.ignored", "action_id": "a"},
                      {"type": "computer.command.results", "command_id": "a", "status": "failed"}):
            with self.subTest(event=event):
                relay = self.desktop_relay()
                await relay.propose({"frame_id": 1, "action_id": "a", "revision": 1,
                                     "action": dict(INSPECT_ACTION)})
                await relay.receive(json.dumps({"type": "computer.safety.finished", "command_id": "a",
                                                "approved": True}))
                await relay.receive(json.dumps({"type": "computer.command.results", "command_id": "a",
                                                "status": "started"}))
                started = {"type": "action.acknowledged", "action_id": "a", "status": "started"}
                await self.upstream(relay, started)
                if event["type"].startswith(("agent.", "action.", "error")):
                    await self.upstream(relay, event)
                else:
                    await relay.receive(json.dumps(event))
                await self.upstream(relay, started)
                relay.ws.send_json.reset_mock()
                await relay.receive(json.dumps({"type": "tool.result.submit", "call_id": "a", "status": "completed",
                                                "output": "private"}))
                relay.ws.send_json.assert_not_called()
                self.assertEqual(relay.call.send.call_args.args[0]["type"], "error")
                await relay.receive(json.dumps({"type": "computer.command.results", "command_id": "a",
                                                "status": "completed"}))
                relay.ws.send_json.assert_awaited_once_with({"type": "action.ack", "action_id": "a",
                                                            "status": "completed"})

    async def test_malformed_desktop_tool_is_blocked(self):
        for action in (None, {"type": "unknown"}, {"type": "move", "x": 1, "y": 1001},
                       {"type": "ink", "text": " "}, {"type": "peek", "target": "x"},
                       {"type": "scroll", "dy": 10},
                       {"type": "click_ex", "x": 1, "y": 2, "button": "left", "count": 1},
                       {"type": "drag", "x1": 0, "y1": 0, "x2": 10, "y2": 10, "button": "left"},
                       {"type": "confirm", "ms": 100, "x": 1, "y": 2},
                       {"type": "hotkey", "key": "c"},
                       {"type": "wait", "ms": 5001},
                       {"type": "inspect", "bounds": [0, 0, 1000]},
                       {"type": "click", "x": 1, "y": 2, "space": "image"}):
            relay = self.desktop_relay()
            await relay.propose({"frame_id": 1, "action_id": "bad", "revision": 1, "action": action})
            sent = [item.args[0] for item in relay.call.send.call_args_list]
            self.assertTrue(sent[1]["auto_review"])
            self.assertEqual(sent[2]["outcome"], "blocked")
            self.assertEqual(sent[3]["op"], "cancelled")
            self.assertFalse(any("action" in packet for packet in sent))
            self.assertFalse(relay.active or relay.review or relay.released)
            self.assertEqual([item.args[0] for item in relay.ws.send_json.call_args_list], [
                {"type": "action.ack", "action_id": "bad", "status": "cancelled"},
                {"type": "session.stop", "scope": "safety"}])

    async def test_downlink_limit_and_transcript(self):
        call = sd.SDCall(lambda: AsyncMock(return_value="hello"), local_events=True, transcribe_only=True)
        self.addAsyncCleanup(call.pc.close)
        call.channel = SimpleNamespace(readyState="open", bufferedAmount=0, send=Mock())
        call.pcm.put_nowait((0, b"dummy"))
        worker = asyncio.create_task(call._transcribe())
        await asyncio.sleep(0)
        worker.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await worker
        self.assertEqual(json.loads(call.channel.send.call_args.args[0]),
                         {"type": "input.audio.transcript", "text": "hello"})
        self.assertFalse(call.messages)
        limit = sd.memory.MESSAGE_LIMIT
        text = "é" * ((limit - len('{"text":""}')) // 2) + "x"
        await call.send({"text": text})
        self.assertEqual(len(call.channel.send.call_args.args[0].encode()), limit)
        with self.assertRaises(ConnectionError):
            await call.send({"text": text + "x"})
        self.assertTrue(call.closed.is_set())

    async def test_audio_stop_requires_explicit_reenable(self):
        started, finish = asyncio.Event(), asyncio.Event()

        async def recognize(pcm):
            started.set()
            await finish.wait()
            return pcm.decode()

        factory = Mock(side_effect=lambda: AsyncMock(side_effect=recognize))
        call = sd.SDCall(factory, local_events=True)
        self.addAsyncCleanup(call.pc.close)
        call.channel = SimpleNamespace(readyState="open", bufferedAmount=0, send=Mock())
        relay = sd.Relay(None, call, {}, None)
        relay.context = ""
        relay.ws = AsyncMock()
        worker = asyncio.create_task(call._transcribe())
        self.addCleanup(worker.cancel)
        call.pcm.put_nowait((0, b"old"))
        async with asyncio.timeout(1):
            await started.wait()
        await relay.receive(json.dumps({"type": "computer.input.nack"}))
        await relay.receive(json.dumps({"type": "input.audio.enable"}))
        self.assertFalse(call.audio_enabled)
        call.pcm.put_nowait((call.audio_epoch, b"unrequested"))
        finish.set()
        await asyncio.sleep(0)
        self.assertFalse(call.messages)
        self.assertTrue(call.pcm.empty())
        self.assertEqual(factory.call_count, 1)
        await self.upstream(relay, {"type": "session.stopped"})
        await relay.receive(json.dumps({"type": "input.text.append", "text": "keyboard"}))
        await self.upstream(relay, {"type": "session.updated"})
        self.assertFalse(call.audio_enabled)
        await relay.receive(json.dumps({"type": "input.text.append", "text": "stale", "audio_epoch": 0}))
        await relay.receive(json.dumps({"type": "input.text.append", "text": "muted", "audio_epoch": call.audio_epoch}))
        self.assertEqual(relay.ws.send_json.call_count, 2)
        await relay.receive(json.dumps({"type": "input.audio.enable"}))
        self.assertEqual(json.loads(call.channel.send.call_args.args[0]), {"type": "input.audio.enabled"})
        call.pcm.put_nowait((call.audio_epoch, b"new"))
        await asyncio.sleep(0)
        self.assertEqual(factory.call_count, 2)
        self.assertEqual(json.loads(call.messages[0])["text"], "new")
        await self.upstream(relay, {"type": "agent.done"})
        self.assertFalse(call.audio_enabled)
        await relay.receive(call.messages.popleft())
        self.assertEqual(relay.ws.send_json.call_count, 2)
        worker.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await worker

    async def test_explicit_pulls(self):
        call = SimpleNamespace(send=AsyncMock(), audio_epoch=0, _spawn=lambda coro: coro.close())
        http = AsyncMock()
        ws = http.ws_connect.return_value
        identity = {"model": sd.MODEL}
        ws.receive_json.return_value = {"type": "session.created", "session": identity}
        store = sd.memory.Memory.bootstrap({"state_snapshot": {"text": "private"}})
        relay = sd.Relay(http, call, identity, store)
        await relay.start({"local_events": True, "confirm_actions": True, "context": "rules",
                           "history_requests": [("history", "h"), ("attachment", "missing"),
                                                ("attachment", "a")]})
        self.assertEqual([item.args[0]["type"] for item in call.send.call_args_list],
                         ["session.created", "memory.history.request"])
        await relay.receive(json.dumps({"type": "input.text.append", "text": "go"}))
        ws.send_json.assert_not_called()
        history = json.dumps([{"text": "a" * sd.CONTEXT_LIMIT + "selected"}]).encode()
        await relay.receive(json.dumps({"type": "memory.history.page", "id": "h", "count": 1, "index": 0,
                                        "data": base64.b64encode(history).decode()}))
        self.assertEqual(call.send.call_args.args[0], {"type": "memory.attachment.request", "id": "missing"})
        await relay.receive(json.dumps({"type": "memory.attachment.unavailable", "id": "x"}))
        self.assertEqual(call.send.call_args.args[0]["type"], "error")
        await relay.receive(json.dumps({"type": "memory.attachment.unavailable", "id": "missing"}))
        self.assertEqual(call.send.call_args.args[0], {"type": "memory.attachment.request", "id": "a"})
        await relay.receive(json.dumps({"type": "memory.attachment.chunk", "id": "a", "count": 1, "index": 0,
                                        "data": base64.b64encode(b"attachment").decode()}))
        self.assertEqual(relay.results["attachment", "a"], b"attachment")
        self.assertEqual(ws.send_json.call_count, 1)
        session = ws.send_json.call_args.args[0]["session"]
        self.assertEqual(session["instructions"], "rules\ngo")
        self.assertTrue(session["reference"].endswith("selected"))
        self.assertEqual(len(session["reference"].encode()), sd.CONTEXT_LIMIT)
        self.assertNotIn("private", session["reference"])
        self.assertNotIn("attachment", session["reference"])
        await relay.close()
        self.assertFalse(relay.results)

    async def test_frame_events(self):
        call = SimpleNamespace(send=AsyncMock(), closed=asyncio.Event(), stop=Mock())
        call.closed.set()
        relay = sd.Relay(None, call, {}, None)
        relay.ws = AsyncMock()
        relay.active = relay.local_events = True
        relay.inflight = 123
        events = [
            {"type": "input_video_frame.accepted"},
            {"type": "input_video_frame.encoded", "revision": 2, "encode_ms": 4},
            {"type": "inference.started", "revision": 2},
            {"type": "inference.delta", "revision": 2, "delta": "x"},
            {"type": "inference.done", "revision": 2, "status": "completed", "reused": 18},
            {"type": "input_video_frame.rejected", "reason": "invalid_image"},
            {"type": "agent.waiting", "needs_refresh": True},
        ]
        relay.ws.__aiter__.return_value = [
            SimpleNamespace(json=Mock(return_value={**event, "frame_id": 1})) for event in events
        ]
        await relay.forward()
        sent = [item.args[0] for item in call.send.call_args_list]
        self.assertEqual(len(sent), len(events))
        events[1]["type"] = "computer.frame.telemetry"
        events[2]["type"] = "computer.inspect.started"
        for message, event in zip(sent[:-1], events[:-1]):
            self.assertEqual(message, {**event, "frame_id": 1, "input_video_capture_ntp_ms": 123})
        self.assertTrue(sent[-1]["needs_refresh"])

    async def test_agent_say_and_done_text(self):
        relay = self.desktop_relay()
        say = {"type": "agent.say", "frame_id": 1, "revision": 2, "text": "请先登录，我再继续"}
        await self.upstream(relay, say, {"type": "agent.done", "frame_id": 1, "text": "已登录，任务完成"})
        sent = [item.args[0] for item in relay.call.send.call_args_list]
        self.assertEqual(sent, [say, {"type": "task.finish", "text": "已登录，任务完成"}])
        self.assertFalse(relay.active)
        # A late say from an already-deactivated task is not shown to the client.
        await self.upstream(relay, {"type": "agent.say", "frame_id": 2, "text": "迟到"})
        self.assertEqual([item.args[0] for item in relay.call.send.call_args_list], sent)

    async def test_preview_and_late_results(self):
        call = SimpleNamespace(send=AsyncMock(), audio_epoch=0)
        relay = sd.Relay(None, call, {}, None)
        relay.ws = AsyncMock()
        relay.active = relay.local_events = relay.confirm_actions = True
        relay.captures[1] = 456
        text = "界" * 100
        action = {"type": "type", "text": text}
        await relay.propose({"frame_id": 1, "action_id": "ok", "revision": 2, "action": action})
        messages = [item.args[0] for item in call.send.call_args_list]
        self.assertEqual([event["batch_seq"] for event in messages[:-1]], [1, 2, 3])
        self.assertEqual(messages[0]["updates"][0]["op"], "begin")
        self.assertEqual("".join(event["updates"][0]["append"] for event in messages[1:3]), text)
        self.assertTrue(all(event["preview"] and "action" not in event
                            and "command" not in event["updates"][0] for event in messages[1:3]))
        self.assertEqual(messages[-1], {"type": "computer.safety.started", "check_id": "ok",
                                        "command_id": "ok", "action": action, "frame_id": 1,
                                        "revision": 2, "command_type": "type", "input_video_capture_ntp_ms": 456})
        await relay.receive(json.dumps({"type": "computer.safety.finished", "approved": True, "command_id": "ok"}))
        self.assertEqual(call.send.call_args_list[-2].args[0]["outcome"], "allowed")
        self.assertEqual(call.send.call_args.args[0]["updates"][0]["command"], action)
        await relay.receive(json.dumps({"type": "computer.input.nack"}))
        relay.pending = None
        result = {"type": "computer.command.results", "command_id": "ok", "status": "failed"}
        await relay.receive(json.dumps({**result, "feedback": "é" * 257}))
        self.assertEqual(call.send.call_args.args[0]["type"], "error")
        await relay.receive(json.dumps({**result, "feedback": "late"}))
        relay.ws.send_json.assert_awaited_with(
            {"type": "action.ack", "action_id": "ok", "status": "failed", "feedback": "late"})
        self.assertEqual(relay.ws.send_json.call_count, 2)

    async def test_text_limit(self):
        call = SimpleNamespace(send=AsyncMock(), audio_epoch=1)
        relay = sd.Relay(None, call, {}, None)
        relay.ws = AsyncMock()
        relay.context = "x" * sd.CONTEXT_LIMIT
        await relay.receive(json.dumps({"type": "input.text.append", "text": "é" * 4096}))
        sent = relay.ws.send_json.call_args.args[0]["session"]["instructions"]
        self.assertEqual(len(sent.encode()), 40961)
        for text in ("", "é" * 4097):
            await relay.receive(json.dumps({"type": "input.text.append", "text": text}))
            self.assertEqual(call.send.call_args.args[0]["type"], "error")
        await relay.receive(json.dumps({"type": "input.text.append", "text": "old", "audio_epoch": 0}))
        self.assertEqual(relay.ws.send_json.call_count, 1)

    async def test_guard(self):
        call = SimpleNamespace(send=AsyncMock())
        relay = sd.Relay(None, call, {}, None)
        relay.ws = AsyncMock()
        relay.active = relay.confirm_actions = True
        relay.captures[1] = 123
        proposal = {"frame_id": 1, "action_id": "cmd", "revision": 1,
                    "action": {"type": "key", "key": "Enter"}}
        await relay.propose(proposal)
        self.assertEqual(call.send.call_args_list[0].args[0]["input_video_capture_ntp_ms"], 123)
        self.assertEqual(call.send.call_args.args[0]["type"], "computer.safety.started")
        for event in (
            {"type": "computer.command.results", "command_id": "cmd", "command_result": "started"},
            {"type": "computer.safety.finished", "command_id": "old", "approved": True},
            {"type": "computer.safety.finished", "command_id": "cmd", "approved": 1},
        ):
            await relay.receive(json.dumps(event))
            self.assertEqual(call.send.call_args.args[0]["type"], "error")
        await relay.receive(json.dumps(
            {"type": "computer.safety.finished", "command_id": "cmd", "approved": False}))
        self.assertEqual(call.send.call_args.args[0]["op"], "cancelled")
        self.assertFalse(any(item.args[0].get("op") == "ready" for item in call.send.call_args_list))
        await relay.receive(json.dumps(
            {"type": "computer.command.results", "command_id": "cmd", "status": "completed"}))
        self.assertEqual(call.send.call_args.args[0]["type"], "error")
        relay.ws.send_json.assert_awaited_once_with(
            {"type": "action.ack", "action_id": "cmd", "status": "cancelled"})


class Target(VideoStreamTrack):
    async def recv(self):
        pts, base = await self.next_timestamp()
        image = Image.new("RGB", (512, 320), "white")
        ImageDraw.Draw(image).rounded_rectangle((62, 40, 162, 120), radius=12, fill="red")
        frame = VideoFrame.from_image(image)
        frame.pts, frame.time_base = pts, base
        return frame


class SDTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.pcm = []

        async def sink(data):
            if not self.pcm:
                self.pcm.append(len(data))

        app = sd.application(asr_factory=lambda: sink)
        self.client = TestClient(TestServer(app, host=rtc.HOST, port=0))
        self.headers = {"Host": f"{rtc.HOST}:{sd.PORT}"}
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)
        self.pc = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        self.addAsyncCleanup(self.pc.close)
        self.channel = self.pc.createDataChannel("", negotiated=True, id=0)
        self.queue = asyncio.Queue()
        self.channel.on("message", self.queue.put_nowait)
        self.channel.on("close", lambda: self.queue.put_nowait(None))
        self.video = self.pc.addTransceiver(Target(), direction="sendonly").sender
        self.pc.addTransceiver(AudioStreamTrack(), direction="sendonly")
        await self.pc.setLocalDescription(await self.pc.createOffer())
        self.offer = {
            "session": {"model": sd.MODEL, "state_snapshot": {"state_revision": 4}},
            "transport": {"type": "offer", "sdp": self.pc.localDescription.sdp},
            "instant_connect": True,
        }

    async def post(self, headers=None):
        return await self.client.post("/realtime/sd", json=self.offer,
                                      headers={**self.headers, **(headers or {})})

    async def test_large_snapshot_stays_out_of_identity(self):
        self.offer["session"].update(state_snapshot={"memo": "x" * 72000}, context="private")
        _, identity, _, _ = sd.parse_offer(self.offer)
        self.assertEqual(set(identity), {"model", "id", "state_revision", "history_session_id"})
        sd.compact_json({"type": "session.created", "session": identity})

    async def test_local_health(self):
        result = await self.client.get("/health", headers=self.headers)
        self.assertEqual(await result.json(), {"status": "ok", "asr": True})
        request = await self.client.get("/health", headers={**self.headers, "Origin": "null"})
        self.assertEqual(request.status, 403)

    async def test_http_limit_inclusive(self):
        body = json.dumps(self.offer).encode().ljust(sd.HTTP_LIMIT, b" ")
        for extra, expected in ((b"", 200), (b" ", 413)):
            response = await self.client.post("/realtime/sd", data=io.BytesIO(body + extra),
                                              headers={**self.headers, "Content-Type": "application/json"})
            self.assertEqual(response.status, expected, await response.text())

    async def test_rejections(self):
        raw = self.offer["transport"]["sdp"]
        rtc.validate_sdp(raw, allow_audio=True)
        with self.assertRaises(ValueError):
            rtc.validate_sdp(raw)
        for headers in ({"Origin": "null"}, {"Host": "example.org"}, {"Authorization": "x"}):
            self.assertEqual((await self.post(headers=headers)).status, 403)
        for key, value in (("dot_id", "foreign"), ("instant_connect", 1)):
            with self.assertRaises(ValueError):
                sd.parse_offer({**self.offer, key: value})
        for key, value in (("history_requests", None), ("history_requests", [{"kind": "foo", "id": "a"}]),
                           ("history_requests", [{"kind": "attachment", "id": ""}]),
                           ("local_events", "true"), ("transcribe_only", 0), ("desktop_tools", 1),
                           ("reasoning_effort", "pro")):
            with self.assertRaises(ValueError):
                sd.parse_offer({**self.offer, "session": {key: value}})
        for source, replacement in (("H264/", "VP9/"), ("opus/48000/2", "opus/48000/1")):
            self.assertIn(source, raw)
            self.offer["transport"]["sdp"] = raw.replace(source, replacement)
            self.assertEqual((await self.post()).status, 400)
        self.offer["transport"]["sdp"] = raw
        self.offer["session"]["context"] = "x" * (sd.CONTEXT_LIMIT + 1)
        self.assertEqual((await self.post()).status, 400)
        self.offer["session"].pop("context")
        self.offer["transport"]["sdp"] = raw.replace("127.0.0.1", "192.0.2.1")
        self.assertEqual((await self.post()).status, 400)
        self.offer["transport"]["sdp"] = raw.replace("a=sendonly", "a=recvonly")
        self.assertEqual((await self.post()).status, 400)

    async def test_negotiated_media(self):
        self.offer["dot_id"] = sd.DOT_ID
        self.offer["session"].update(history_session_id="h1", context="x" * sd.CONTEXT_LIMIT, local_events=True,
                                     desktop_tools=True, reasoning_effort="max")
        response = await self.post()
        self.assertEqual(response.status, 200, await response.text())
        answer = await response.json()
        self.assertEqual(answer["dot_id"], sd.DOT_ID)
        self.assertTrue(answer["session"]["local_events"])
        self.assertTrue(answer["session"]["desktop_tools"])
        self.assertEqual(answer["session"]["reasoning_effort"], "max")
        self.assertEqual(answer["transport"]["type"], "webrtc")
        self.assertEqual(answer["session"]["state_revision"], 4)
        self.assertEqual(answer["session"]["history_session_id"], "h1")
        raw = answer["transport"]["sdp"]
        rtc.validate_sdp(raw, answer=True, allow_audio=True)
        media = {m.kind: m for m in sdp.SessionDescription.parse(raw).media}
        self.assertEqual({c.mimeType for c in media["video"].rtp.codecs}, {"video/H264"})
        self.assertEqual({c.mimeType for c in media["audio"].rtp.codecs}, {"audio/opus"})

    async def expect(self, expected, **fields):
        while True:
            raw = await self.queue.get()
            self.assertIsNotNone(raw, f"Channel closed before {expected}")
            event = json.loads(raw)
            if event["type"] == "audio.received":
                self.assertEqual(event["sample_rate"], 48000)
                self.assertEqual(event["channels"], 2)
                self.assertTrue(event["asr"])
                self.samples = event["samples"]
                continue
            if event["type"] == "agent.say" and expected == "computer.commands":
                self.assertTrue(event["text"].strip())
                continue
            self.assertEqual(event["type"], expected, event)
            for key, value in fields.items():
                self.assertEqual(event[key], value)
            return event

    @unittest.skipUnless(os.getenv("SD_LIVE") == "1", "Requires local Basalt 8080")
    async def test_live_local_events(self):
        async with asyncio.timeout(45):
            screen = media.Screen()
            self.video.replaceTrack(screen)
            self.offer["session"].update(confirm_actions=True, local_events=True,
                                         history_requests=[{"kind": "history", "id": "h"}])
            response = await self.post()
            self.assertEqual(response.status, 200)
            answer = await response.json()
            await self.pc.setRemoteDescription(RTCSessionDescription(answer["transport"]["sdp"], "answer"))
            created = await self.expect("session.created")
            self.assertTrue(peer.same_created_identity(created["session"], answer["session"]))
            await self.expect("memory.history.request", id="h")
            history = base64.b64encode(b'[{"text":"Synthetic test screen."}]').decode()
            self.channel.send(json.dumps({"type": "memory.history.page", "index": 0, "count": 1,
                                          "data": history, "id": "h"}))
            await self.expect("memory.history.ack", id="h")
            self.channel.send(json.dumps({"type": "input.text.append", "event_id": "e1", "source": "test",
                                          "text": "Click the center of the red button."}))
            await self.expect("task.activate")
            stamp = media.ntp_ms()
            png = io.BytesIO()
            (await Target().recv()).to_image().save(png, format="PNG")
            await screen.queue.put((png.getvalue(), stamp, lambda: None))
            accepted = await self.expect("input_video_frame.accepted", input_video_capture_ntp_ms=stamp)
            fields = {"frame_id": accepted["frame_id"], "input_video_capture_ntp_ms": stamp}
            encoded = await self.expect("computer.frame.telemetry", **fields)
            fields["revision"] = encoded["revision"]
            await self.expect("computer.inspect.started", **fields)
            deltas = []
            while True:
                event = json.loads(await self.queue.get())
                if event["type"] in ("audio.received", "agent.say"):
                    continue
                for key, value in fields.items():
                    self.assertEqual(event[key], value)
                if event["type"] == "inference.done":
                    self.assertEqual(event["status"], "completed")
                    self.assertIn("reused", event)
                    break
                self.assertEqual(event["type"], "inference.delta")
                deltas.append(event["delta"])
            proposal = await self.expect("computer.commands", op="begin", batch_seq=1, **fields)
            ident = proposal["command_id"]
            check = await self.expect("computer.safety.started", command_id=ident, check_id=ident, **fields)
            self.assertEqual(check["command_type"], "click")
            self.channel.send(json.dumps({"type": "computer.safety.finished", "command_id": ident,
                                          "check_id": ident, "approved": True}))
            await self.expect("computer.safety.finished", outcome="allowed")
            ready = await self.expect("computer.commands", op="ready", batch_seq=2, **fields)
            self.assertEqual(ready["updates"][0]["command"], ready["action"])
            self.channel.send(json.dumps({"type": "computer.input.nack"}))
            await self.expect("computer.commands", op="cancelled", batch_seq=3, command_id=ident)
            await self.expect("session.stopped")
            self.channel.send(json.dumps({"type": "computer.command.results", "command_id": ident,
                                          "feedback": "late", "status": "completed"}))
            await self.expect("action.ignored", action_id=ident)
            print("SEI round trip:", stamp, "deltas:", len(deltas), "action:", ready["action"])

    @unittest.skipUnless(os.getenv("SD_LIVE") == "1", "Requires local Basalt 8080")
    async def test_live(self):
        async with asyncio.timeout(45):
            self.offer["session"]["confirm_actions"] = True
            response = await self.post()
            self.assertEqual(response.status, 200)
            answer = await response.json()
            raw = answer["transport"]["sdp"]
            rtc.validate_sdp(raw, answer=True, allow_audio=True)
            await self.pc.setRemoteDescription(RTCSessionDescription(raw, "answer"))
            created = await self.expect("session.created")
            self.assertTrue(peer.same_created_identity(created["session"], answer["session"]))
            self.channel.send(json.dumps({"type": "memory.update.chunk", "index": 0, "count": 1,
                                          "state_revision": 4, "data": "e30=", "id": "u1"}))
            await self.expect("memory.update.ack", state_revision=5)
            for status in ("started", "completed"):
                self.channel.send(json.dumps({"type": "input.text.append",
                                              "text": "Click the center of the red button."}))
                await self.expect("task.activate")
                inspect = await self.expect("computer.inspect.started")
                self.assertNotIn("input_video_capture_ntp_ms", inspect)
                event = await self.expect("computer.commands", op="begin", command_type="click")
                command = event["command_id"]
                await self.expect("computer.safety.started", command_id=command)
                self.channel.send(json.dumps({"type": "computer.safety.finished",
                                              "command_id": command, "approved": True}))
                await self.expect("computer.safety.finished", command_id=command, approved=True)
                reply = await self.expect("computer.commands", op="ready", command_id=command)
                action = reply["action"]
                self.assertTrue(121 < action["x"] < 316 and 125 < action["y"] < 375, action)
                self.channel.send(json.dumps({"type": "computer.command.results",
                                              "command_id": command, "command_result": status}))
                await self.expect("action.acknowledged", action_id=command, status=status)
                stop = "computer.input.nack" if status == "started" else "task.finish"
                self.channel.send(json.dumps({"type": stop}))
                if status == "started":
                    await self.expect("computer.commands", op="cancelled", command_id=command)
                else:
                    await self.expect("task.finish")
                await self.expect("session.stopped")
                print("Synthetic proposal", action, status)
            self.assertEqual(self.pcm, [self.samples * 4])
            print("Opus decoded:", self.samples, "stereo PCM samples per chunk")
