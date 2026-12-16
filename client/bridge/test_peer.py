"""Synthetic peer tests: no desktop, microphone, saved profile or deployed services."""

import asyncio
import base64
import io
import json
import tempfile
import unittest
from datetime import datetime
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from aiohttp import WSMsgType, web
from aiohttp.test_utils import TestServer
from PIL import Image

from serve.realtime import rtc
from . import memory, peer, sd
from .media import NTP_EPOCH_MS, ntp_ms
from .store import LocalStore


def options(**kwargs):
    args = dict(model=sd.MODEL, port=sd.PORT, desktop_tools=True, effort="high", voice=False, reserve=False)
    return SimpleNamespace(**{**args, **kwargs})


class PeerTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.out = []
        self.enterContext(patch.object(peer, "emit", self.out.append))
        self.sent = []
        self.p = peer.Peer(options())
        self.addAsyncCleanup(self.p.pc.close)
        self.p.send = self.sent.append
        self.p.accepted = 1
        self.p.stamps[1] = 123
        self.p.active = True
        self.cmd = {"command_id": "one", "command_type": "click", "frame_id": 1, "revision": 2,
                    "input_video_capture_ntp_ms": 123}
        self.action = {"type": "click", "x": 1, "y": 43}
        self.review = {"type": "computer.safety.started", **self.cmd, "check_id": "one", "action": self.action}
        self.allowed = {"type": "computer.safety.finished", "command_id": "one", "check_id": "one",
                        "approved": True, "outcome": "allowed"}

    async def command(self, op, **fields):
        await self.p.down({"type": "computer.commands", "batch_seq": self.p.batch + 1,
                           "updates": [{**self.cmd, "op": op, **fields}]})

    async def approve(self):
        await self.command("begin")
        await self.p.down(self.review)
        await self.p.up({"type": "action.ack", "action_id": "one", "status": "started"})
        self.assertEqual(self.sent[-1], {"type": "computer.safety.finished", "command_id": "one",
                                         "check_id": "one", "approved": True})

    async def test_negotiated_identity(self):
        session = self.p.bootstrap()
        identity = {"id": "s", "model": sd.MODEL, "local_events": True, "desktop_tools": True,
                    "reasoning_effort": "high", "state_revision": 0}
        answer = {"dot_id": sd.DOT_ID, "session": identity, "transport": {"type": "webrtc"}}
        self.assertEqual(peer.check_identity(answer, session), identity)
        for changed in ({"desktop_tools": False}, {"reasoning_effort": "none"}, {"state_revision": False},
                        {"id": ""}, {"model": "other"}, {"local_events": 1}):
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                peer.check_identity({**answer, "session": {**identity, **changed}}, session)

    async def test_created_identity_aliases(self):
        identity = {"id": "s", "model": sd.MODEL, "local_events": True, "desktop_tools": True,
                    "reasoning_effort": "high", "state_revision": 0}
        self.assertTrue(peer.same_created_identity(identity, identity))
        withhid = {**identity, "history_session_id": "h"}
        aliased = {**withhid, "sessionID": "s", "stateRevision": 0,
                   "historyID": "h", "historySessionId": "h"}
        self.assertTrue(peer.same_created_identity(aliased, withhid))
        for bad in ({**identity, "sessionID": "other"}, {**identity, "stateRevision": 1},
                    {**identity, "historyID": "h"}, {**identity, "extra": 1}, None):
            with self.subTest(bad=bad):
                self.assertFalse(peer.same_created_identity(bad, identity))

    async def test_real_timing_only(self):
        stamp = ntp_ms()
        self.p.pc.getStats = AsyncMock(return_value={})
        fields = await self.p.frame_metadata(stamp, {"rtt_s": 99, "rtt_ms": 99000, "monotonic_s": 1,
                                                    "modifiers": ["cmd", "shift"]})
        captured = datetime.fromisoformat(fields["frame_time"])
        self.assertEqual(round(captured.timestamp() * 1000) + NTP_EPOCH_MS, stamp)
        self.assertEqual(fields["date"], captured.date().isoformat())
        self.assertNotIn("rtt_s", fields)
        self.assertNotIn("rtt_ms", fields)
        self.assertEqual(fields["modifiers"], ["cmd", "shift"])
        self.p.pc.getStats.return_value = {
            "audio": SimpleNamespace(type="remote-inbound-rtp", kind="audio", roundTripTime=0.2),
            "video": SimpleNamespace(type="remote-inbound-rtp", kind="video", roundTripTime=0.014),
        }
        measured = await self.p.frame_metadata(stamp, {})
        self.assertEqual(measured["rtt_s"], 0.014)
        self.assertEqual(measured["rtt_ms"], 14)
        self.assertEqual(measured["rtt_ms"], round(measured["rtt_s"] * 1000))
        self.p.pc.getStats.return_value = {
            "video": SimpleNamespace(type="remote-inbound-rtp", kind="video", roundTripTime=0.0146),
        }
        self.assertEqual((await self.p.frame_metadata(stamp, {}))["rtt_ms"], 15)
        self.p.pc.getStats.return_value = {
            "audio": SimpleNamespace(type="remote-inbound-rtp", kind="audio", roundTripTime=0.2),
        }
        self.assertNotIn("rtt_ms", await self.p.frame_metadata(stamp, {}))

    async def test_escaped_context_preserves_utf8_budgets_before_record(self):
        self.p.active = False
        self.p.store = object()
        self.p.record = AsyncMock()
        event = {"type": "session.update", "context": "\\" * sd.CONTEXT_LIMIT, "text": "\x01" * sd.TASK_LIMIT}
        for field in ("text", "context"):
            with self.assertRaises(ValueError):
                await self.p.up({**event, field: event[field] + "x"})
        # The base64 context fits here but the escaped task does not.
        with patch.object(memory, "MESSAGE_LIMIT", 44_000), self.assertRaises(ValueError):
            await self.p.up(event)
        self.p.record.assert_not_awaited()
        self.assertFalse(self.sent)
        await self.p.up(event)
        self.p.record.assert_awaited_once_with(event["text"])
        part, message = self.sent
        self.assertEqual(part["type"], "input.context")
        self.assertEqual(base64.b64decode(part["data"], validate=True).decode(), event["context"])
        self.assertEqual((message["context_id"], message["text"]), (part["id"], event["text"]))
        self.assertNotIn("context", message)
        for packet in self.sent:
            self.assertLessEqual(len(memory._encode(packet, memory.MESSAGE_LIMIT)), memory.MESSAGE_LIMIT)
        inline, = self.p.task_events("go", "ordinary")
        self.assertEqual(inline["context"], "ordinary")
        self.assertNotIn("context_id", inline)

    async def test_ready_needs_matching_allowed_and_action(self):
        await self.approve()
        with self.assertRaises(ValueError):
            await self.command("ready", command=self.action)
        for changed in ({"check_id": "other"}, {"command_id": "other"}, {"approved": 1},
                        {"outcome": "blocked"}):
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                await self.p.down({**self.allowed, **changed})
        await self.p.down(self.allowed)
        for changed in ({"command": {**self.action, "x": True}}, {"command": {**self.action, "x": 2}},
                        {"command_id": "other"}, {"revision": 3}, {"input_video_capture_ntp_ms": 456}):
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                await self.command("ready", **{"command": self.action, **changed})
        self.assertEqual(len(self.sent), 1)
        await self.command("ready", command=self.action)
        self.assertEqual(self.sent[-1]["command_result"], "started")
        await self.p.down({"type": "action.acknowledged", "action_id": "one", "status": "started"})
        await self.command("cancelled")
        await self.p.up({"type": "action.ack", "action_id": "one", "status": "completed"})
        self.assertEqual(self.sent[-1]["command_result"], "completed")
        with self.assertRaises(ValueError):
            await self.command("begin")

    async def test_auto_block_never_exposes_action_or_allows_result(self):
        self.cmd["command_type"] = "inspect"
        await self.command("begin")
        await self.p.down({"type": "computer.safety.started", **self.cmd, "check_id": "one",
                           "auto_review": True, "requires_approval": False})
        await self.p.down({**self.allowed, "approved": False, "outcome": "blocked"})
        await self.command("cancelled", reason="invalid_tool")
        await self.p.up({"type": "tool.result.submit", "call_id": "one", "status": "completed", "output": "no"})
        self.assertFalse(self.sent)
        self.assertEqual(self.out, [{"type": "action.cancelled", "action_id": "one", "reason": "invalid_tool"}])

    async def test_ink_delta_must_match_review(self):
        self.cmd["command_type"] = "ink"
        await self.command("begin")
        await self.command("delta", field="text", preview=True, append="circle 10,12,4")
        with self.assertRaises(ValueError):
            await self.p.down({**self.review, **self.cmd, "action": {"type": "ink", "text": "circle 20,20,5"}})
        self.assertEqual([e["type"] for e in self.out], ["action.preview"])

    async def test_takeover_drains_past_parent_eof(self):
        await self.p.up({"type": "session.stop", "takeover": True})
        self.assertEqual(self.sent, [{"type": "computer.input.nack", "scope": "user_input"}])
        self.p.events.put_nowait(peer.PARENT_EOF)
        self.p.events.put_nowait(json.dumps({"type": "session.stopped"}))
        await self.p.drain()
        self.assertTrue(self.p.events.empty())

    async def test_input_nack_forwards_timestamp(self):
        nack = {"type": "input.nack", "scope": "desktop", "nack_ts_ms": 1_700_000_000_123}
        await self.p.up(nack)
        self.assertEqual(self.sent, [{"type": "computer.input.nack", "scope": "desktop",
                                      "nack_ts_ms": 1_700_000_000_123}])
        for change in ({"scope": "user_input"}, {"scope": None}, {"nack_ts_ms": 0},
                       {"nack_ts_ms": -1}, {"nack_ts_ms": True}, {"nack_ts_ms": "1"},
                       {"nack_ts_ms": None}, {"nack_ts_ms": 1 << 63}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                await self.p.up({**nack, **change})
            self.assertEqual(len(self.sent), 1)

    async def test_input_nack_acknowledged_emitted(self):
        ack = {"type": "input.nack.acknowledged", "scope": "desktop",
               "nack_ts_ms": 123, "acked_nack_ts_ms": 123}
        self.p.released["one"] = {"type": "inspect", "started": True}
        await self.p.down(ack)
        self.assertEqual(self.out[-1], ack)
        self.assertTrue(self.p.active)
        self.assertIn("one", self.p.released)
        self.assertEqual(self.sent, [])

    async def test_agent_say_and_done_text_forwarded(self):
        say = {"type": "agent.say", "frame_id": 1, "revision": 2, "text": "请先登录，我再继续"}
        await self.p.down(say)
        self.assertEqual(self.out[-1], say)
        await self.p.down({"type": "task.finish", "text": "已登录，任务完成"})
        self.assertEqual(self.out[-1], {"type": "agent.done", "text": "已登录，任务完成"})
        self.assertFalse(self.p.active)
        await self.p.down({"type": "task.finish"})
        self.assertEqual(self.out[-1], {"type": "agent.done"})

    async def test_tool_result_passes_inspect_extras(self):
        base = {"type": "tool.result.submit", "call_id": "i", "status": "completed", "output": "TREE"}
        result = {**base, "mode": "diff", "truncated": True, "frame_id": 4}
        self.p.released["i"] = {"type": "inspect", "started": True}
        self.p.tool_result(result)
        self.assertEqual(self.sent[-1], result)
        self.assertNotIn("i", self.p.released)
        self.p.released["i"] = {"type": "inspect", "started": True}
        self.p.tool_result(base)
        self.assertEqual(self.sent[-1], base)
        for change in ({"mode": "partial"}, {"mode": None}, {"mode": 1},
                       {"truncated": 1}, {"truncated": "true"}, {"truncated": None},
                       {"frame_id": 0}, {"frame_id": -1}, {"frame_id": True},
                       {"frame_id": "4"}, {"frame_id": 4.0}):
            with self.subTest(change=change):
                self.p.released["i"] = {"type": "inspect", "started": True}
                before = len(self.sent)
                with self.assertRaises(ValueError):
                    self.p.tool_result({**result, **change})
                self.assertEqual(len(self.sent), before)
                self.assertIn("i", self.p.released)
        # Optional extras may be absent; unknown extras are not forwarded.
        self.p.released["i"] = {"type": "inspect", "started": True}
        self.p.tool_result({**base, "junk": 1})
        self.assertEqual(self.sent[-1], base)

    async def test_voice_requires_matching_completion(self):
        self.p.args.voice = True
        self.p.args.desktop_tools = False
        await self.p.up({"type": "audio", "data": base64.b64encode(bytes(100 * 4)).decode()})
        await self.p.up({"type": "audio.end"})
        self.assertEqual(self.sent, [{"type": "input.audio.end", "samples": 38_500}])
        with self.assertRaises(ValueError):
            await self.p.down({"type": "input.audio.done", "samples": 1})
        with self.assertRaises(ValueError):
            await self.p.up({"type": "voice.drained"})
        self.assertFalse(self.out)
        await self.p.down({"type": "input.audio.done", "samples": 38_500})
        self.assertEqual(self.out, [{"type": "audio.done"}])
        with self.assertRaises(ValueError):
            await self.p.down({"type": "input.audio.done", "samples": 38_500})

    async def test_voice_timeout_never_emits_done(self):
        self.p.args.voice = True
        self.p.args.desktop_tools = False
        self.p.connect = AsyncMock()
        self.p.read_parent = asyncio.Event().wait
        self.p.enqueue({"type": "audio.end"})
        with patch.object(peer, "VOICE_TIMEOUT", 0.02), self.assertRaisesRegex(ConnectionError, "超时"):
            await self.p.run()
        self.assertFalse(self.out)


class RelayOrderingTests(unittest.IsolatedAsyncioTestCase):
    def relay(self):
        call = SimpleNamespace(send=AsyncMock(), latest_stamp=0)
        relay = sd.Relay(None, call, {}, None)
        relay.active = relay.desktop_tools = relay.local_events = relay.confirm_actions = True
        relay.ws = AsyncMock()
        return relay

    async def test_late_approval_never_authorizes_replacement(self):
        relay = self.relay()
        action = {"frame_id": 1, "revision": 1, "action": {"type": "key", "key": "Enter"}}
        await relay.propose({**action, "action_id": "A"})
        await relay._forward_cancelled({"frame_id": 1, "reason": "target_changed"})
        await relay.propose({**action, "action_id": "B"})
        relay.call.send.reset_mock()
        await relay.receive(json.dumps({"type": "computer.safety.finished", "command_id": "A",
                                        "check_id": "A", "approved": True}))
        relay.call.send.assert_not_awaited()
        self.assertEqual(relay.review["command_id"], "B")
        self.assertFalse(relay.released)

    async def test_eviction_requests_refresh_before_preview(self):
        relay = self.relay()
        for frame in range(1, sd.FRAME_WINDOW + 2):
            relay.inflight = frame * 100
            await relay._forward_accepted({"type": "input_video_frame.accepted", "frame_id": frame})
        relay.call.send.reset_mock()
        await relay.propose({"frame_id": 1, "action_id": "old", "revision": 1,
                             "action": {"type": "key", "key": "Enter"}})
        relay.ws.send_json.assert_awaited_once_with(
            {"type": "action.ack", "action_id": "old", "status": "cancelled"})
        self.assertTrue(relay.call.send.call_args.args[0]["needs_refresh"])
        self.assertIsNone(relay.review)


class SyntheticRTCTests(unittest.IsolatedAsyncioTestCase):
    async def bridge(self, model, asr_factory=None):
        app = web.Application()
        app.router.add_get("/realtime", model)
        backend = TestServer(app, host=rtc.HOST, port=0)
        await backend.start_server()
        self.addAsyncCleanup(backend.close)
        self.enterContext(patch.object(sd, "UPSTREAM", str(backend.make_url("/realtime").with_scheme("ws"))))
        bridge = TestServer(sd.application(asr_factory), host=rtc.HOST, port=0)
        await bridge.start_server()
        self.addAsyncCleanup(bridge.close)
        self.enterContext(patch.object(sd, "PORT", bridge.port))
        return bridge

    async def test_maximum_escaped_context_and_task_over_dc(self):
        upstream = []

        async def model(request):
            ws = web.WebSocketResponse()
            await ws.prepare(request)
            await ws.send_json({"type": "session.created", "session": {"model": sd.MODEL}})
            async for message in ws:
                upstream.append(message.json())
                await ws.send_json({"type": "session.updated"})
            return ws

        bridge = await self.bridge(model)
        self.enterContext(patch.object(peer, "emit"))
        p = peer.Peer(options(port=bridge.port))
        self.addAsyncCleanup(p.pc.close)
        context, goal = "\x00" * sd.CONTEXT_LIMIT, "\x01" * sd.TASK_LIMIT
        async with asyncio.timeout(5):
            await p.connect()
            await p.up({"type": "session.update", "text": goal, "context": context})
            await p.down(json.loads(await p.events.get()))
        self.assertTrue(p.active)
        self.assertEqual(len(upstream), 1)
        self.assertEqual(upstream[0]["session"]["instructions"], f"{context}\n{goal}")

    async def test_desktop_nack_round_trip(self):
        seen, out = [], []
        stamp = 1_700_000_000_123

        async def model(request):
            ws = web.WebSocketResponse()
            await ws.prepare(request)
            await ws.send_json({"type": "session.created", "session": {"model": sd.MODEL}})
            async for message in ws:
                if message.type != WSMsgType.TEXT:
                    continue
                event = message.json()
                seen.append(event)
                if event["type"] == "session.update":
                    await ws.send_json({"type": "session.updated"})
                elif event["type"] == "input.nack":
                    await ws.send_json({"type": "input.nack.acknowledged", "scope": "desktop",
                                        "nack_ts_ms": event["nack_ts_ms"],
                                        "acked_nack_ts_ms": event["nack_ts_ms"]})
            return ws

        bridge = await self.bridge(model)
        self.enterContext(patch.object(peer, "emit", out.append))
        p = peer.Peer(options(port=bridge.port))
        self.addAsyncCleanup(p.pc.close)
        async with asyncio.timeout(10):
            await p.connect()
            await p.up({"type": "session.update", "text": "watch", "context": ""})
            while not p.active:
                await p.down(json.loads(await p.events.get()))
            await p.up({"type": "input.nack", "scope": "desktop", "nack_ts_ms": stamp})
            while not any(item.get("type") == "input.nack.acknowledged" for item in out):
                await p.down(json.loads(await p.events.get()))
        self.assertTrue(p.active)
        self.assertEqual(seen[-1], {"type": "input.nack", "scope": "desktop", "nack_ts_ms": stamp})
        self.assertFalse(any(item["type"] == "session.stop" for item in seen))
        self.assertEqual(out[-1], {"type": "input.nack.acknowledged", "scope": "desktop",
                                    "nack_ts_ms": stamp, "acked_nack_ts_ms": stamp})

    async def test_slow_voice_transcript_before_done(self):
        upstream, out = [], []
        started, release = asyncio.Event(), asyncio.Event()

        async def model(request):
            ws = web.WebSocketResponse()
            await ws.prepare(request)
            await ws.send_json({"type": "session.created", "session": {"model": sd.MODEL}})
            async for message in ws:
                upstream.append(message)
            return ws

        async def recognize(_):
            if not started.is_set():
                started.set()
                await release.wait()
                return "last sentence"

        bridge = await self.bridge(model, lambda: recognize)
        self.enterContext(patch.object(peer, "emit", out.append))
        p = peer.Peer(options(port=bridge.port, voice=True, desktop_tools=False))
        self.addAsyncCleanup(p.pc.close)
        async with asyncio.timeout(6):
            await p.connect()
            await p.up({"type": "audio", "data": base64.b64encode(bytes(100 * 4)).decode()})
            await p.up({"type": "audio.end"})
            await started.wait()
            await p.down(json.loads(await p.events.get()))
            # Even after all queued Opus packets drain, the recognizer is blocked.
            with self.assertRaises(TimeoutError):
                await asyncio.wait_for(p.events.get(), 2.1)
            release.set()
            while out[-1]["type"] != "audio.done":
                await p.down(json.loads(await p.events.get()))
        self.assertEqual(out[1:], [{"type": "input.audio.transcript", "text": "last sentence"},
                                   {"type": "audio.done"}])
        self.assertFalse(upstream)

    async def test_reserved_desktop_inspect(self):
        """Use the real loopback SDP, data channel and H264; only the WS model is synthetic."""
        upstream = []

        async def model(request):
            ws = web.WebSocketResponse()
            await ws.prepare(request)
            await ws.send_json({"type": "session.created", "session": {"model": sd.MODEL}})
            async for message in ws:
                if message.type == WSMsgType.BINARY:
                    upstream.append(message.data)
                    await ws.send_json({"type": "input_video_frame.accepted", "frame_id": 1})
                    await ws.send_json({"type": "action.created", "frame_id": 1, "revision": 1,
                                        "action_id": "inspect",
                                        "action": {"type": "inspect", "bounds": [0, 0, 1000, 1000],
                                                   "depth": 8, "line_budget": 80, "mode": "full"}})
                    continue
                event = message.json()
                upstream.append(event)
                if event["type"] == "session.update":
                    await ws.send_json({"type": "session.updated"})
                elif event["type"] in ("action.ack", "tool.result.submit"):
                    await ws.send_json({"type": "action.acknowledged", "action_id": "inspect",
                                        "status": event["status"]})
                elif event["type"] == "session.stop":
                    await ws.send_json({"type": "session.stopped"})
            return ws

        bridge = await self.bridge(model)
        folder = self.enterContext(tempfile.TemporaryDirectory())
        store = LocalStore(Path(folder) / "profile")
        self.addCleanup(store.close)
        store.history({"text": "prior history"})
        store.stage({"history_session_id": "private-id"})
        store.ack(memory.Memory().receive(next(store.pending()))[0])
        store.stage({"history_session_id": "pending-private-id"})
        p = peer.Peer(options(port=bridge.port, reserve=True), store)
        self.addAsyncCleanup(p.pc.close)
        out, sent = [], []
        self.enterContext(patch.object(peer, "emit", out.append))
        send = p.send

        def capture(event):
            sent.append(event)
            send(event)

        p.send = capture

        async def wait(kind):
            while out[-1]["type"] != kind:
                raw = await p.events.get()
                self.assertIsInstance(raw, str)
                await p.down(json.loads(raw))

        async with asyncio.timeout(10):
            self.assertNotIn("private-id", json.dumps(p.bootstrap()))
            await p.connect()
            self.assertEqual(out[-1]["type"], "session.created")
            self.assertFalse(sent)
            self.assertFalse(upstream)
            await p.up({"type": "session.update", "text": "inspect", "context": "test"})
            await wait("session.updated")
            self.assertEqual(upstream[0]["session"], {"mode": "agent", "instructions": "test\ninspect",
                "desktop_tools": True, "reasoning_effort": "high", "reference": "prior history"})
            image = io.BytesIO()
            Image.new("RGB", (160, 96), "teal").save(image, format="PNG")
            stamp = ntp_ms()
            await p.up({"type": "video", "frame_id": 1, "input_video_capture_ntp_ms": stamp,
                        "data": base64.b64encode(image.getvalue()).decode(), "metadata": {"generation": 3}})
            await wait("action.created")
            self.assertEqual(upstream[1]["input_video_capture_ntp_ms"], stamp)
            self.assertEqual(upstream[1]["metadata"]["generation"], 3)
            self.assertTrue(upstream[2].startswith(b"\xff\xd8"))
            await p.up({"type": "action.ack", "action_id": "inspect", "status": "started"})
            await wait("action.acknowledged")
            self.assertEqual(out.pop()["status"], "started")
            tool = {"type": "tool.result.submit", "call_id": "inspect", "status": "completed",
                    "output": "ok", "mode": "full", "truncated": False, "frame_id": 1}
            await p.up(tool)
            await wait("action.acknowledged")
            self.assertEqual(out[-1]["status"], "completed")
            self.assertEqual(upstream[-1], tool)
            self.assertEqual(sent[-1]["type"], "telemetry.report")
            self.assertEqual(store.bootstrap()["state_revision"], 3)
            await p.up({"type": "session.stop", "takeover": True})
            await p.drain()
            self.assertEqual(upstream[-1], {"type": "session.stop", "scope": "user_input"})
