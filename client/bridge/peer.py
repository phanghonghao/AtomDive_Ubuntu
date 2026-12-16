"""Private RTC peer for Basalt Realtime. Only the parent process supplies media."""

import argparse
import asyncio
import base64
import json
import math
import secrets
import sys
import uuid
from collections import deque
from datetime import datetime
from pathlib import Path

from aiohttp import ClientSession, DummyCookieJar, web
from aiortc import RTCConfiguration, RTCPeerConnection, RTCRtpSender, RTCSessionDescription

from serve.realtime import rtc
from . import memory, sd
from .media import NTP_EPOCH_MS, Screen, Voice, ntp_ms
from .store import LocalStore
from .timing import Timing

PARENT_EOF = object()
VOICE_TIMEOUT = 10


def emit(event):
    print(json.dumps(event, separators=(",", ":"), ensure_ascii=False), flush=True)


def require(condition, message):
    if not condition:
        raise ValueError(message)


IDENTITY_ALIASES = {"sessionID": "id", "stateRevision": "state_revision",
                    "historyID": "history_session_id", "historyId": "history_session_id",
                    "historySessionID": "history_session_id", "historySessionId": "history_session_id"}


def same_created_identity(created, identity):
    """The SD bridge also adds camelCase aliases (sessionID, stateRevision, historyID...)
    to the session.created payload. Accept them only when their values agree; the rest
    of the object must still equal the session from the HTTP answer."""
    if not isinstance(created, dict):
        return False
    core = dict(created)
    for alias, field in IDENTITY_ALIASES.items():
        if alias in core:
            if core.pop(alias) != identity.get(field):
                return False
    return core == identity


def check_identity(answer, session):
    identity = answer["session"]
    require(answer["dot_id"] == sd.DOT_ID and identity["model"] == session["model"]
            and isinstance(identity["id"], str) and identity["id"]
            and type(identity["state_revision"]) is int
            and identity["state_revision"] == session["state_revision"]
            and identity.get("history_session_id") == session.get("history_session_id")
            and identity.get("local_events") is True and answer["transport"]["type"] == "webrtc"
            and identity.get("desktop_tools", False) is session.get("desktop_tools", False)
            and identity.get("reasoning_effort", "none") == session.get("reasoning_effort", "none"),
            "SD 返回的路由、模型、工具或状态版本不匹配")
    return identity


class Peer:
    """One transport, one desktop generation. The SD relay never executes input."""

    def __init__(self, args, profile=None, ticket=None):
        self.args = args
        self.ticket = ticket
        self.store = profile
        self.pc = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        self.screen, self.voice = Screen(), Voice()
        for track, codec in [(self.screen, "video/h264"), (self.voice, "audio/opus")]:
            transceiver = self.pc.addTransceiver(track, direction="sendonly")
            transceiver.setCodecPreferences([
                item for item in RTCRtpSender.getCapabilities(track.kind).codecs
                if item.mimeType.lower() == codec
            ])
        self.channel = self.pc.createDataChannel("", negotiated=True, id=0)
        self.events = asyncio.Queue(maxsize=512)
        self.channel.on("message", self.incoming)
        self.channel.on("close", lambda: self.enqueue(None))
        self.pc.on("connectionstatechange", self.state_changed)
        self.identity = None
        self.active = False
        self.activating = False
        self.batch = 0
        self.preview = None
        self.seen = set()
        self.released = {}
        self.revoked = deque(maxlen=128)
        self.stamps = {}
        self.accepted = 0
        self.timing = Timing()
        self.stopping = False
        self.voice_samples = 0
        self.voice_target = None
        self.voice_deadline = None
        self.profile_busy = False
        self.history_request = None
        self.context_id = 0

    def enqueue(self, event):
        if self.events.full():
            self.events.get_nowait()
            event = None
        self.events.put_nowait(event)

    def state_changed(self):
        if self.pc.connectionState in ("failed", "closed", "disconnected"):
            self.enqueue(None)

    def incoming(self, raw):
        if isinstance(raw, str) and len(raw.encode()) <= memory.MESSAGE_LIMIT:
            self.enqueue(raw)
        else:
            self.enqueue(None)

    def send(self, event):
        packet = memory._encode(event, memory.MESSAGE_LIMIT).decode()
        require(self.channel.readyState == "open", "控制通道已关闭")
        self.channel.send(packet)

    async def chunks(self, events):
        # Serialize whole transfers on the single dispatch loop, including pending replay.
        sent = False
        for part in events:
            async with asyncio.timeout(5):
                while self.channel.bufferedAmount > 256 << 10:
                    await asyncio.sleep(0.01)
            self.send(part)
            sent = True
        return sent

    def bootstrap(self):
        session = {"model": self.args.model, "confirm_actions": True, "local_events": True,
                   "transcribe_only": self.args.voice, "state_revision": 0, "state_snapshot": {}}
        if self.args.desktop_tools:
            require(not self.args.voice, "听写会话不能开启桌面工具")
            session.update(desktop_tools=True, reasoning_effort=self.args.effort)
        if self.store:
            state = self.store.bootstrap()
            if self.args.reserve:
                # A revision lets us resume the pending journal after confirmation.
                # No previous session ID, snapshot content or history goes into prewarm.
                session["state_revision"] = state["state_revision"]
            else:
                session.update(state)
                session["history_session_id"] = state["state_snapshot"].get("history_session_id")
            session["history_requests"] = [{"kind": "history", "id": "recent"}]
        return session

    async def connect(self):
        args = self.args
        require(1 <= args.port <= 65535, "端口无效")
        base = f"http://{rtc.HOST}:{args.port}"
        session = self.bootstrap()
        await self.pc.setLocalDescription(await self.pc.createOffer())
        offer = self.pc.localDescription.sdp
        rtc.validate_sdp(offer, allow_audio=True)
        body = {"session": session, "transport": {"type": "offer", "sdp": offer},
                "instant_connect": True, "dot_id": sd.DOT_ID}
        headers = {"User-Agent": "BasaltRealtime/1.0 (macOS)",
                   "Content-Type": "application/json"}
        if self.ticket:
            headers["X-Peer-Ticket"] = self.ticket
        async with ClientSession(cookie_jar=DummyCookieJar(), trust_env=False) as http:
            if args.voice:
                async with http.get(base + "/health", allow_redirects=False) as response:
                    require(response.status == 200 and (await response.json()).get("asr") is True,
                            "本机 SenseVoice 未启动")
            async with http.post(base + "/realtime/sd", headers=headers, allow_redirects=False,
                                 data=memory._encode(body, sd.HTTP_LIMIT)) as response:
                require(response.status == 200, f"SD 建连失败：HTTP {response.status}")
                answer = await response.json()
        identity = check_identity(answer, session)
        sdp = answer["transport"]["sdp"]
        rtc.validate_sdp(sdp, answer=True, allow_audio=True)
        await self.pc.setRemoteDescription(RTCSessionDescription(sdp, "answer"))
        first = await self.events.get()
        if self.ticket and (first is None or json.loads(first).get("type") == "error"):
            raise ConnectionError("直连失败，请检查网络、配对码和引擎状态。")
        require(first is not None, "WebRTC 握手中断")
        created = json.loads(first)
        require(created.get("type") == "session.created"
                and same_created_identity(created.get("session"), identity),
                "SD 首条消息和 HTTP 会话不一致")
        self.identity = identity
        if self.store:
            raw = await self.events.get()
            require(isinstance(raw, str), "历史请求中断")
            request = json.loads(raw)
            require(request == {"type": "memory.history.request", "id": "recent"}, "历史请求不匹配")
            self.history_request = request
        emit(created)

    async def record(self, goal):
        if self.history_request:
            # Answer exactly the requested pull, before adding this task to history.
            await self.chunks(self.store.respond(self.history_request))
            self.history_request = None
        self.store.history({"text": goal, "session": self.identity["id"], "at": ntp_ms()})
        self.store.stage({"history_session_id": self.identity["id"], "at": ntp_ms()})
        if not self.profile_busy:
            self.profile_busy = await self.chunks(self.store.pending())

    def verify_frame(self, event):
        frame = event["frame_id"]
        stamp = event.get("input_video_capture_ntp_ms")
        require(type(frame) is int and frame in self.stamps and type(stamp) is int and stamp == self.stamps[frame],
                "画面时间戳不匹配，已停止共享")
        return frame

    def commands(self, event):
        require(type(event["batch_seq"]) is int and event["batch_seq"] == self.batch + 1, "指令批次不连续")
        self.batch += 1
        for update in event["updates"]:
            op, ident = update["op"], update["command_id"]
            require(isinstance(ident, str) and ident, "指令标识无效")
            if op == "cancelled":
                if self.preview and self.preview["command_id"] == ident:
                    self.preview = None
                if self.released.pop(ident, None):
                    # Practice intentionally sends a late completion to exercise action.ignored.
                    self.revoked.append(ident)
                emit({"type": "action.cancelled", "action_id": ident, "reason": update.get("reason")})
                continue
            frame = self.verify_frame(update)
            require(frame <= self.accepted and self.active, "指令引用了尚未确认的画面")
            if op == "begin":
                require(self.preview is None and ident not in self.seen and type(update["revision"]) is int,
                        "指令已存在或尚未撤销")
                self.seen.add(ident)
                self.preview = {"command_id": ident, "command_type": update["command_type"],
                                "frame_id": frame, "revision": update["revision"], "parts": "", "phase": "begin"}
                continue
            self.match(update)
            if op == "delta":
                require(self.preview["phase"] == "begin" and update.get("preview") is True
                        and update["command_type"] in ("type", "ink") and update["field"] == "text"
                        and isinstance(update["append"], str), "指令增量无效")
                self.preview["parts"] += update["append"]
                emit({"type": "action.preview", "action_id": ident, "text": self.preview["parts"]})
            elif op == "ready":
                require(self.preview["phase"] == "allowed" and sd.valid_tool(update["command"])
                        and update["command"] == self.preview["action"],
                        "待执行动作与确认预览不一致")
                self.preview = None
                self.released[ident] = {"type": update["command_type"], "started": False}
                self.result(ident, "started")
            else:
                raise ValueError("无法识别的指令阶段")

    def match(self, event):
        require(self.preview and type(event["revision"]) is int and all(
            self.preview[key] == event[key] for key in ("command_id", "command_type", "frame_id", "revision")),
                "确认信息不属于当前指令")

    def safety_started(self, event):
        self.match(event)
        frame = self.verify_frame(event)
        require(self.active and self.preview["phase"] == "begin" and event["check_id"] == event["command_id"],
                "动作检查标识无效")
        if event.get("auto_review") is True:
            require(event.get("requires_approval") is False and "action" not in event, "自动审查不能执行动作")
            self.preview["phase"] = "auto"
            return
        action = event["action"]
        require(sd.valid_tool(action) and action["type"] == self.preview["command_type"]
                and (self.args.desktop_tools or action["type"] not in sd.RESULT_TOOLS), "动作类型无效")
        if action["type"] in ("type", "ink"):
            require(self.preview["parts"] == action["text"], "输入预览与实际文本不一致")
        self.preview.update(action=action, phase="review")
        speech = {"speech_revision": event["speech_revision"]} if "speech_revision" in event else {}
        emit({"type": "action.created", "action_id": event["command_id"], **speech,
              "frame_id": frame, "revision": event["revision"], "action": action})

    def safety_finished(self, event):
        require(self.preview and event["check_id"] == event["command_id"] == self.preview["command_id"],
                "审批回执标识不匹配")
        phase, outcome = self.preview["phase"], event["outcome"]
        if outcome == "allowed":
            require(phase == "approved" and event.get("approved") is True, "未请求的审批回执")
        elif outcome == "blocked":
            require(phase in ("declined", "auto") and event.get("approved") is False, "拒绝回执不匹配")
        else:
            require(outcome == "cancelled" and event.get("cancelled") is True, "审批结果无效")
        self.preview["phase"] = outcome

    def result(self, ident, status, feedback=""):
        self.send({"type": "computer.command.results", "command_id": ident,
                   "command_result": status, "feedback": feedback, "timestamp": ntp_ms()})

    def finish(self, ident):
        self.released.pop(ident)
        if report := self.timing.finish(ident):
            self.send(report)

    def tool_result(self, event):
        ident, output = event["call_id"], event["output"]
        release = self.released.get(ident)
        if not release:
            return  # A late result after cancellation must not disclose any output.
        require(self.args.desktop_tools and release["type"] in sd.RESULT_TOOLS and release["started"]
                and event["status"] in ("completed", "failed") and isinstance(output, str)
                and len(output.encode()) <= sd.TOOL_OUTPUT_LIMIT, "工具结果无效")
        message = {"type": "tool.result.submit", "call_id": ident,
                   "status": event["status"], "output": output}
        if "mode" in event:
            require(event["mode"] in ("full", "diff"), "工具结果无效")
            message["mode"] = event["mode"]
        if "truncated" in event:
            require(type(event["truncated"]) is bool, "工具结果无效")
            message["truncated"] = event["truncated"]
        if "frame_id" in event:
            require(type(event["frame_id"]) is int and event["frame_id"] > 0, "工具结果无效")
            message["frame_id"] = event["frame_id"]
        self.send(message)
        self.finish(ident)

    def ack(self, event):
        ident, status = event["action_id"], event["status"]
        if self.preview and self.preview["command_id"] == ident:
            require(self.preview["phase"] == "review" and status in ("started", "cancelled"), "审批状态无效")
            approved = status == "started"
            self.preview["phase"] = "approved" if approved else "declined"
            if approved:
                self.timing.starting(ident)
            self.send({"type": "computer.safety.finished", "command_id": ident,
                       "check_id": ident, "approved": approved})
            return
        if ident not in self.released:
            if ident in self.revoked and status in ("completed", "failed", "cancelled"):
                self.revoked.remove(ident)
                self.result(ident, status)
            return
        require(status in ("completed", "failed", "cancelled"), "动作已启动")
        self.result(ident, status, event.get("feedback", ""))
        self.finish(ident)

    async def down(self, event):
        kind = event["type"]
        self.timing.receive(event)
        if kind == "task.activate":
            require(self.activating, "任务未提交")
            self.activating = False
            self.active = True
            emit({"type": "session.updated", "session": self.identity})
        elif kind == "input_video_frame.accepted":
            require(self.verify_frame(event) == self.accepted + 1, "服务端跳过了画面")
            self.accepted += 1
            self.stamps.pop(self.accepted - sd.FRAME_WINDOW, None)
            emit(event)
        elif kind == "computer.commands":
            self.commands(event)
        elif kind == "computer.safety.started":
            self.safety_started(event)
        elif kind == "computer.safety.finished":
            self.safety_finished(event)
        elif kind == "action.acknowledged" and event.get("status") == "started":
            release = self.released.get(event["action_id"])
            require(self.active and release and not release["started"], "没有对应的已批准动作")
            release["started"] = True
            self.timing.inject(event["action_id"])
            emit(event)
        elif kind == "computer.inspect.started":
            emit({**event, "type": "inference.started"})
        elif kind in ("input.nack.acknowledged", "live.updated", "live.done"):
            emit(event)
        elif kind in ("task.finish", "session.stopped", "error"):
            self.active = self.activating = False
            self.preview = None
            self.released.clear()
            emit({**event, "type": "agent.done"} if kind == "task.finish" else event)
        elif kind == "memory.update.ack" and self.store and self.profile_busy:
            self.store.ack(event)
            self.profile_busy = await self.chunks(self.store.pending())
        elif kind in ("memory.history.request", "memory.attachment.request"):
            # The negotiated pull is consumed exactly once in connect().
            self.send({"type": kind.replace(".request", ".unavailable"), "id": event["id"]})
        elif kind == "audio.received":
            require(self.args.voice and event["asr"], "语音识别服务未就绪")
        elif kind == "input.audio.transcript":
            require(self.args.voice, "未申请语音输入")
            emit(event)
        elif kind == "input.audio.done":
            require(self.args.voice and self.voice_deadline is not None and type(event["samples"]) is int
                    and event["samples"] == self.voice_target, "语音识别回执不匹配")
            self.voice_deadline = None
            emit({"type": "audio.done"})
        elif kind in ("inference.delta", "inference.done", "agent.waiting", "agent.say",
                      "action.ignored", "action.acknowledged", "input_video_frame.rejected"):
            if kind in ("action.ignored", "action.acknowledged"):
                self.released.pop(event["action_id"], None)
            emit(event)

    async def frame_metadata(self, stamp, metadata):
        require(isinstance(metadata, dict), "画面元数据无效")
        captured = datetime.fromtimestamp((stamp - NTP_EPOCH_MS) / 1000).astimezone()
        fields = {**metadata, "date": captured.date().isoformat(),
                  "time": captured.timetz().isoformat(timespec="milliseconds"),
                  "frame_time": captured.isoformat(timespec="milliseconds")}
        # Only an RTCP report from this video stream is a measured RTT.
        fields.pop("rtt_s", None)
        fields.pop("rtt_ms", None)
        for stat in (await self.pc.getStats()).values():
            if stat.type == "remote-inbound-rtp" and stat.kind == "video":
                rtt = stat.roundTripTime
                if rtt is not None and math.isfinite(rtt) and rtt >= 0:
                    fields["rtt_s"] = rtt
                    fields["rtt_ms"] = round(rtt * 1000)
                    break
        return fields

    def task_events(self, goal, context, live=False):
        message = {"type": "input.text.append", "event_id": uuid.uuid4().hex,
                   "text": goal, "context": context, "source": "keyboard"}
        if live:
            message["live"] = True
        try:
            memory._encode(message, memory.MESSAGE_LIMIT)
            return (message,)
        except ValueError:
            # Escaped control characters can turn 32 KiB of UTF-8 into 192 KiB
            # of JSON. Send only the context separately, on the same ordered DC.
            self.context_id += 1
            part = {"type": "input.context", "id": self.context_id,
                    "data": base64.b64encode(message.pop("context").encode()).decode()}
            message["context_id"] = self.context_id
            memory._encode(part, memory.MESSAGE_LIMIT)
            memory._encode(message, memory.MESSAGE_LIMIT)
            return part, message

    async def up(self, event):
        kind = event["type"]
        if kind == "session.update":
            goal, context = event["text"], event.get("context", "")
            require(not self.args.voice and not self.active and not self.activating and isinstance(goal, str)
                    and goal.strip() and len(goal.encode()) <= sd.TASK_LIMIT, "任务文本无效")
            require(isinstance(context, str) and len(context.encode()) <= sd.CONTEXT_LIMIT, "自定义指令无效")
            messages = self.task_events(goal, context, event.get("live", False))
            if self.store:
                await self.record(goal)
            for message in messages:
                self.send(message)
            self.activating = True
        elif kind == "input.speech":
            require(self.args.desktop_tools and self.active, "Live 尚未连接")
            self.send(event)
        elif kind == "video":
            frame, stamp = event["frame_id"], event["input_video_capture_ntp_ms"]
            require(self.active and type(frame) is int and frame == self.accepted + 1 and frame not in self.stamps
                    and type(stamp) is int and 0 < stamp < 1 << 63, "画面发送顺序错误")
            data = base64.b64decode(event["data"], validate=True)
            self.stamps[frame] = stamp
            self.timing.submit(frame, stamp)
            if self.args.desktop_tools:
                self.send({"type": "input.video.metadata", "input_video_capture_ntp_ms": stamp,
                           "metadata": await self.frame_metadata(stamp, event["metadata"])})
            self.screen.queue.put_nowait((data, stamp, lambda: self.timing.sent(frame)))
        elif kind == "action.ack":
            self.ack(event)
        elif kind == "tool.result.submit":
            self.tool_result(event)
        elif kind == "input.nack":
            scope, stamp = event.get("scope"), event.get("nack_ts_ms")
            require(scope == "desktop" and self.args.desktop_tools
                    and type(stamp) is int and 0 < stamp < 1 << 63, "输入接管消息无效")
            self.send({"type": "computer.input.nack", "scope": "desktop", "nack_ts_ms": stamp})
        elif kind == "audio" and self.args.voice:
            require(self.voice_target is None, "听写已结束")
            pcm = base64.b64decode(event["data"], validate=True)
            await self.voice.push(pcm)
            self.voice_samples += len(pcm) // 4
        elif kind == "audio.end" and self.args.voice:
            require(self.voice_target is None, "听写已结束")
            # Wait for ASR to consume 800 ms of silence (including the 600 ms VAD
            # tail). Send 200 ms more to drain partial packets and the jitter buffer.
            self.voice_target = self.voice_samples + 38_400
            self.voice_deadline = asyncio.get_running_loop().time() + VOICE_TIMEOUT
            self.send({"type": "input.audio.end", "samples": self.voice_target})
            try:
                async with asyncio.timeout_at(self.voice_deadline):
                    await self.voice.push(bytes(48_000 * 4))
            except TimeoutError:
                raise ConnectionError("发送听写结尾超时") from None
        elif kind == "session.stop":
            self.stopping = True
            if event.get("takeover"):
                self.send({"type": "computer.input.nack", "scope": "user_input"})
            else:
                self.send({"type": "task.dismiss"})
        else:
            raise ValueError("客户端消息无效")

    async def read_parent(self):
        reader = asyncio.StreamReader(limit=6 << 20)
        loop = asyncio.get_running_loop()
        pipe, _ = await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader),
                                               sys.stdin.buffer)
        try:
            while line := await reader.readline():
                await self.events.put(json.loads(line))
        finally:
            pipe.close()
            self.enqueue(PARENT_EOF)

    async def drain(self):
        # Swift closes stdin immediately after session.stop. Wait for the server,
        # not for the local pipe, without accepting any more commands.
        async with asyncio.timeout(1):
            while True:
                raw = await self.events.get()
                if raw is None or (isinstance(raw, str) and json.loads(raw)["type"] == "session.stopped"):
                    return

    async def run(self):
        async with asyncio.timeout(18):
            await self.connect()
        parent = asyncio.create_task(self.read_parent())
        try:
            while not self.stopping:
                try:
                    async with asyncio.timeout_at(self.voice_deadline):
                        event = await self.events.get()
                except TimeoutError:
                    raise ConnectionError("等待语音识别完成超时") from None
                if event is None:
                    raise ConnectionError("WebRTC 已断开")
                if event is PARENT_EOF:
                    await self.up({"type": "session.stop"})
                elif isinstance(event, str):
                    await self.down(json.loads(event))
                else:
                    await self.up(event)
            await self.drain()
        finally:
            parent.cancel()
            await asyncio.gather(parent, return_exceptions=True)


async def main(args):
    rtc.configure_loopback()
    runner = None
    ticket = None
    if args.server_port or args.paired:
        paired = None
        if args.paired:
            paired = sd.paired_server(sys.stdin.buffer.raw.readline(256))
            ticket = secrets.token_hex(32)
        else:
            sd.UPSTREAM = f"ws://127.0.0.1:{args.server_port}/v1/realtime"
        runner = web.AppRunner(sd.application(paired=paired, ticket=ticket), access_log=None)
        await runner.setup()
        await web.TCPSite(runner, rtc.HOST, 0).start()
        args.port = sd.PORT = runner.addresses[0][1]
    profile = None
    if args.remember and not args.voice:
        profile = LocalStore(Path.home() / "Library/Application Support/Basalt Realtime/profile")
    peer = Peer(args, profile, ticket)
    try:
        await peer.run()
    finally:
        await peer.pc.close()
        if profile:
            profile.close()
        if runner:
            await runner.cleanup()


def cli():
    parser = argparse.ArgumentParser(description=__doc__)
    target = parser.add_mutually_exclusive_group()
    target.add_argument("--port", default=sd.PORT, type=int)
    target.add_argument("--server-port", type=int, help="Run a private relay to this loopback Basalt port")
    target.add_argument("--paired", action="store_true", help="Read a LAN pairing code from the private pipe")
    parser.add_argument("--model", default=sd.MODEL)
    parser.add_argument("--voice", action="store_true")
    parser.add_argument("--remember", action="store_true")
    parser.add_argument("--reserve", action="store_true")
    parser.add_argument("--desktop-tools", action="store_true")
    parser.add_argument("--effort", choices=("none", "low", "high", "max"), default="none")
    options = parser.parse_args()
    try:
        asyncio.run(main(options))
    except BrokenPipeError:
        pass
    except Exception as exc:
        message = str(exc) if type(exc) in (ValueError, ConnectionError) else type(exc).__name__
        emit({"type": "error", "error": {"message": f"SD {options.port}: {message}"}})
        sys.exit(1)


if __name__ == "__main__":
    cli()
