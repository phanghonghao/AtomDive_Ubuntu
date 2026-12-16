"""Streaming transcript, real Session, synthetic desktop and model."""
import asyncio
import base64
import json
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path

from aiohttp import WSMsgType, web
from aiohttp.test_utils import TestServer

from session_test import SessionFixture, Stub, layout, picture
from serve.realtime.policy import decode_decision
from serve.realtime import pair
from serve.realtime.session import Session


class LiveTest(SessionFixture):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "instructions": "Assist the user", "desktop_tools": True, "live": True}}))
        await self.expect("session.updated")

    async def say(self, revision, text, final=False, **options):
        await self.session.receive(json.dumps({"type": "input.speech", "revision": revision, "text": text,
                                               "final": final, **options}))

    async def step(self, status):
        await self.ack(self.session.action.id, status)
        self.assertEqual((await self.expect("action.acknowledged"))["status"], status)

    async def test_mail_while_speaking(self):
        timeline = self.session.timeline
        await self.desktop_frame()
        await self.session.observation.wait()
        self.assertFalse(self.engine.requests)
        await self.say(1, "去邮箱", prepare="Mail")
        await self.desktop_frame()
        event = await self.expect("action.created")
        self.assertEqual(event["action"], {"type": "open_app", "name": "Mail"})
        self.assertEqual(event["speech_revision"], 1)
        await self.say(2, "去邮箱里给老师", prepare="Mail")
        await self.step("started")
        await self.say(3, "去邮箱里给老师写封邮件", prepare="Mail", draft=True)
        self.assertEqual(self.session.action.id, event["action_id"])
        await self.step("completed")
        await self.desktop_frame()
        self.assertEqual((await self.expect("action.created"))["action"], {"type": "mail_draft"})
        await self.step("started")
        await self.say(4, "去邮箱里给老师写封邮件", True, prepare="Mail", draft=True)
        await self.step("completed")
        self.engine.value = {"type": "done", "text": "哪位老师？"}
        await self.desktop_frame()
        self.assertEqual((await self.expect("live.done"))["text"], "哪位老师？")
        self.assertIs(self.session.timeline, timeline)
        self.assertEqual([x["action"]["type"] for x in timeline.confirmed], ["open_app", "mail_draft"])
        self.assertIn("mail_draft", self.engine.requests[-1][-1]["content"][0]["text"])
        self.assertIn("给老师", self.engine.requests[-1][-1]["content"][-1]["text"])
        await self.say(5, "张老师", True)
        self.engine.value = {"type": "type", "text": "张老师"}
        await self.desktop_frame()
        self.assertEqual((await self.expect("action.created"))["action"], self.engine.value)
        self.assertFalse(any(e["type"] == "action.cancelled" for e in self.log))

    async def test_correction_and_takeover(self):
        await self.say(1, "打开邮箱", prepare="Mail")
        await self.desktop_frame()
        old = (await self.expect("action.created"))["action_id"]
        await self.say(2, "改成打开备忘录", prepare="Notes")
        self.assertEqual((await self.expect("action.cancelled"))["action_id"], old)
        await self.say(1, "打开邮箱", True, prepare="Mail")
        await self.desktop_frame()
        self.assertEqual((await self.expect("action.created"))["action"]["name"], "Notes")
        await self.session.receive('{"type":"input.nack","scope":"desktop","nack_ts_ms":1}')
        await self.expect("input.nack.acknowledged")
        self.assertTrue(self.session.timeline.listening)
        await self.desktop_frame()
        await asyncio.sleep(.02)
        self.assertFalse(self.engine.requests)
        self.assertIsNone(self.session.action)

    async def test_new_speech_revokes_started_confirmation(self):
        self.engine.value = {"type": "confirm", "x": 250, "y": 500, "ms": 5000}
        await self.say(1, "删除邮件", True)
        await self.desktop_frame()
        old = (await self.expect("action.created"))["action_id"]
        await self.step("started")
        await self.say(2, "删除邮件\n先别")
        self.assertIsNone(self.session.action)
        self.assertEqual((await self.expect("action.cancelled"))["action_id"], old)
        await self.say(3, "删除邮件\n先别删除", True)
        await self.ack(old, "completed")
        self.assertEqual((await self.expect("action.ignored"))["action_id"], old)
        self.assertFalse(self.session.timeline.confirmed)
        self.assertIsNone(self.session.timeline.last_click)

    async def test_speculation_is_read_only(self):
        with self.assertRaises(ValueError):
            decode_decision('{"say":"","action":{"type":"mail_draft"}}', True)
        await self.say(1, "开", prepare="/tmp/app")
        await self.expect("error")
        await self.say(2, "开", draft=True)
        await self.expect("error")
        await self.say(3, "查找")
        await self.desktop_frame()
        await self.expect("agent.waiting")
        self.assertIsNone(self.session.action)
        await self.say(4, "查找任务", True)
        await self.desktop_frame()
        self.assertEqual((await self.expect("action.created"))["speech_revision"], 4)

    async def test_type_cannot_submit(self):
        await self.say(1, "draft only", True)
        for text in ("hello\n", "to\tbody", "yes\r"):
            self.engine.value = {"type": "type", "text": text}
            await self.desktop_frame()
            self.assertTrue((await self.expect("agent.waiting"))["needs_refresh"])
            self.assertIsNone(self.session.action)


class PeerIntegration(unittest.IsolatedAsyncioTestCase):
    """Run the actual child process, embedded SD, H.264, WS and Live state machine."""

    async def test_conversation(self):
        await self.conversation(paired=False)

    async def test_paired_conversation(self):
        await self.conversation(paired=True)

    async def conversation(self, paired):
        engine = Stub()
        engine.value = {"type": "done", "text": "哪位老师？"}

        async def endpoint(request):
            ws = web.WebSocketResponse()
            await ws.prepare(request)
            session = Session(engine, ws.send_json)
            try:
                await session.start({"model": "model"})
                async for message in ws:
                    if message.type == WSMsgType.BINARY:
                        await session.video(message.data, 0)
                    else:
                        await session.receive(message.data)
            finally:
                await session.close()
            return ws

        app = web.Application()
        app.router.add_get("/v1/realtime", endpoint)
        server = TestServer(app, host="127.0.0.1", port=0)
        await server.start_server()
        self.addAsyncCleanup(server.close)
        executable = os.getenv("BASALT_PEER")
        cmd = [executable] if executable else [sys.executable, "-B", "-m", "client.bridge.peer"]
        target = ["--server-port", str(server.port)]
        if paired:
            folder = Path(self.enterContext(tempfile.TemporaryDirectory()))
            tls, pin, token = pair.identity(folder)
            listener = TestServer(pair.application(token, server.port))
            await listener.start_server(ssl=tls)
            self.addAsyncCleanup(listener.close)
            target = ["--paired"]
        peer = await asyncio.create_subprocess_exec(*cmd, "--desktop-tools", "--model", "model",
            *target, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)
        if paired:
            peer.stdin.write(f"ad1 127.0.0.1 {listener.port} {pin} {token}\n".encode())

        async def send(kind, **fields):
            peer.stdin.write(json.dumps({"type": kind, **fields}).encode() + b"\n")
            await peer.stdin.drain()

        async def expect(kind):
            while line := await peer.stdout.readline():
                event = json.loads(line)
                self.assertNotIn(event["type"], ("error", "action.cancelled", "input_video_frame.rejected"), event)
                if event["type"] == kind:
                    return event
            self.fail(f"Child stopped before {kind}")

        async def frame(number):
            stamp = int(time.time() * 1000) + 2_208_988_800_000
            await send("video", frame_id=number, input_video_capture_ntp_ms=stamp, metadata=layout(),
                       data=base64.b64encode(picture()).decode())
            self.assertEqual((await expect("input_video_frame.accepted"))["frame_id"], number)

        try:
            async with asyncio.timeout(18):
                await expect("session.created")
                await send("session.update", text="Assist", live=True)
                await expect("session.updated")
                await send("input.speech", text="去邮箱", revision=1, final=False, prepare="Mail")
                await expect("live.updated")
                for number, action in enumerate(("open_app", "mail_draft"), 1):
                    await frame(number)
                    proposal = await expect("action.created")
                    self.assertEqual(proposal["action"]["type"], action)
                    self.assertEqual(proposal["speech_revision"], number)
                    await send("action.ack", status="started", action_id=proposal["action_id"])
                    self.assertEqual((await expect("action.acknowledged"))["status"], "started")
                    if number == 1:
                        await send("input.speech", text="去邮箱里给老师写封邮件", revision=2,
                                   final=True, prepare="Mail", draft=True)
                        await expect("live.updated")
                    await send("action.ack", status="completed", action_id=proposal["action_id"])
                    self.assertEqual((await expect("action.acknowledged"))["status"], "completed")
                await frame(3)
                self.assertEqual((await expect("live.done"))["text"], "哪位老师？")
                await send("input.speech", text="李老师", revision=3, final=True)
                self.assertEqual((await expect("live.updated"))["revision"], 3)
                await send("session.stop")
                self.assertEqual(await peer.wait(), 0)
        finally:
            if peer.returncode is None:
                peer.terminate()
                await peer.wait()
