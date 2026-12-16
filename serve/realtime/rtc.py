"""Loopback WebRTC transport: one incoming video track and one control channel."""

import asyncio
import io
import json
import logging
import time
from collections import deque
from collections.abc import Awaitable, Callable, Coroutine
from typing import Any, Protocol

from aiohttp import web
from aioice import ice, stun
from aiortc import (
    MediaStreamTrack,
    RTCConfiguration,
    RTCDataChannel,
    RTCPeerConnection,
    RTCSessionDescription,
    sdp,
)
from aiortc.exceptions import InvalidStateError, OperationError
from aiortc.mediastreams import MediaStreamError
from av import VideoFrame

HOST = "127.0.0.1"
MAX_CALLS = 8
OPEN_TIMEOUT = 20
CALL_TIMEOUT = 1800
MAX_BYTES = 256 * 1024
log = logging.getLogger(__name__)


class Session(Protocol):
    async def start(self, settings: dict[str, Any], /) -> None: ...
    async def receive(self, raw: str, /) -> None: ...
    async def video(self, jpeg: bytes, timestamp_ms: int, /) -> None: ...
    async def close(self) -> None: ...


Send = Callable[[dict[str, Any]], Awaitable[None]]
Factory = Callable[[Send], Session]


class _LocalProtocol(ice.StunProtocol):
    # Filter before ICE can learn peer-reflexive addresses or send replies.
    def datagram_received(self, data: bytes | str, addr: tuple[Any, ...]) -> None:
        if addr[0] == HOST:
            super().datagram_received(data, addr)

    def send_stun(self, message: stun.Message, addr: tuple[str, int]) -> None:
        if addr[0] == HOST:
            super().send_stun(message, addr)

    async def send_data(self, data: bytes, addr: tuple[str, int]) -> None:
        if addr[0] == HOST:
            await super().send_data(data, addr)


def configure_loopback() -> None:
    """Process-wide aioice hooks. Use only in the dedicated server/test process."""
    ice.get_host_addresses = lambda use_ipv4, use_ipv6: [HOST] if use_ipv4 else []
    ice.StunProtocol = _LocalProtocol  # type: ignore[misc]


def validate_sdp(raw: str, *, answer: bool = False, allow_audio: bool = False) -> None:
    # Parse with the same parser as setRemoteDescription, before any mDNS lookup.
    if len(raw.encode()) > MAX_BYTES:
        raise ValueError("SDP too large")
    desc = sdp.SessionDescription.parse(raw)
    kinds = sorted(m.kind for m in desc.media)
    if kinds != ["application", "video"] and not (
        allow_audio and kinds == ["application", "audio", "video"]
    ):
        raise ValueError("Expected one video track and one data channel")
    directions = ("recvonly",) if answer else ("sendonly", "sendrecv")
    if any(m.port == 0 or (m.kind != "application" and m.direction not in directions)
           for m in desc.media):
        raise ValueError("The client must send media and the server only receive it")
    hosts = {None, HOST, "0.0.0.0"}
    candidates = [c for media in desc.media for c in media.ice_candidates]
    if (
        desc.host not in hosts
        or any(m.host not in hosts or m.rtcp_host not in hosts for m in desc.media)
        or not 1 <= len(candidates) <= 6
        or len(candidates) != raw.lower().count("a=candidate:")
        or any(
            c.ip != HOST
            or c.relatedAddress is not None
            or c.protocol.lower() != "udp"
            or c.type != "host"
            or not 1 <= c.port <= 65535
            for c in candidates
        )
    ):
        raise ValueError("Only gathered 127.0.0.1 UDP host candidates are supported")


def _jpeg(frame: VideoFrame) -> bytes:
    scale = min(1, 1024 / max(frame.width, frame.height))
    image = frame.to_image(
        width=max(1, round(frame.width * scale)),
        height=max(1, round(frame.height * scale)),
    )
    buf = io.BytesIO()
    image.save(buf, "JPEG", quality=85)
    return buf.getvalue()


class _Call:
    def __init__(self) -> None:
        self.pc = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        self.channel: RTCDataChannel | None = None
        self.ready = asyncio.Event()
        self.closed = asyncio.Event()
        self.live = False
        self.wake = asyncio.Event()
        self.messages: deque[str] = deque(maxlen=32)
        self.latest: tuple[VideoFrame, int] | None = None
        self.frame_ready = asyncio.Event()
        self.video: tuple[bytes, int] | None = None
        self.workers: list[asyncio.Task[None]] = []
        self.pc.on("track", lambda track: self._spawn(self._read(track)))
        self.pc.on("datachannel", self._channel)
        self.pc.on("connectionstatechange", self._state)

    def stop(self) -> None:
        self.closed.set()
        self.ready.set()

    def _state(self) -> None:
        if self.pc.connectionState in ("failed", "closed", "disconnected"):
            self.stop()

    def _channel(self, channel: RTCDataChannel) -> None:
        if self.channel is not None or self.closed.is_set():
            channel.close()
            return
        self.channel = channel
        channel.on("message", self._message)
        channel.on("close", self.stop)
        channel.on("open", self.ready.set)
        if channel.readyState == "open":
            self.ready.set()

    def _message(self, raw: str | bytes) -> None:
        if (
            not isinstance(raw, str)
            or len(raw.encode()) > MAX_BYTES
            or len(self.messages) == self.messages.maxlen
        ):
            self.stop()
            return
        self.messages.append(raw)
        self.wake.set()

    async def send(self, event: dict[str, Any]) -> None:
        channel = self.channel
        if (
            not channel
            or channel.readyState != "open"
            or channel.bufferedAmount > 2**20
        ):
            self.stop()
            raise ConnectionError("Data channel closed or congested")
        channel.send(json.dumps(event, ensure_ascii=False, separators=(",", ":")))

    async def _read(self, track: MediaStreamTrack) -> None:
        # Drain aiortc even while waiting for the data channel to avoid stale input.
        while True:
            try:
                frame = await track.recv()
            except MediaStreamError:
                self.stop()
                return
            if self.live and isinstance(frame, VideoFrame):
                self.latest = frame, time.time_ns() // 1_000_000
                self.frame_ready.set()

    async def _sample(self) -> None:
        while True:
            await self.frame_ready.wait()
            self.frame_ready.clear()
            assert self.latest is not None
            frame, timestamp = self.latest
            self.latest = None
            self.video = await asyncio.to_thread(_jpeg, frame), timestamp
            self.wake.set()
            await asyncio.sleep(1 / 8)

    async def _dispatch(self, session: Session) -> None:
        # One writer to session state. Control always precedes queued media.
        while True:
            await self.wake.wait()
            if self.messages:
                await session.receive(self.messages.popleft())
            elif self.video:
                video, self.video = self.video, None
                await session.video(*video)
            else:
                self.wake.clear()

    def _spawn(self, coro: Coroutine[Any, Any, None]) -> None:
        def finished(task: asyncio.Task[None]) -> None:
            if not task.cancelled() and (exc := task.exception()):
                log.warning("RTC worker stopped (%s)", type(exc).__name__)
                self.stop()

        worker = asyncio.create_task(coro)
        worker.add_done_callback(finished)
        self.workers.append(worker)

    async def run(self, factory: Factory, settings: dict[str, Any]) -> None:
        session = None
        try:
            async with asyncio.timeout(OPEN_TIMEOUT):
                await self.ready.wait()
                if self.closed.is_set():
                    return
                session = factory(self.send)
                try:
                    await session.start(settings)
                except ValueError:
                    error = {
                        "type": "invalid_request_error",
                        "message": "Invalid session settings",
                    }
                    await self.send({"type": "error", "error": error})
                    await asyncio.wait_for(self.closed.wait(), 1)
                    return
            self.live = True
            self._spawn(self._sample())
            self._spawn(self._dispatch(session))
            await asyncio.wait_for(self.closed.wait(), CALL_TIMEOUT)
        except (TimeoutError, ConnectionError):
            pass
        finally:
            self.stop()
            for task in self.workers:
                task.cancel()
            await asyncio.gather(*self.workers, return_exceptions=True)
            try:
                if session is not None:
                    async with asyncio.timeout(5):
                        await session.close()
            finally:
                await self.pc.close()


class RTC:
    """Own the loopback calls on the server's realtime event loop."""

    def __init__(self, factory: Factory) -> None:
        configure_loopback()
        self.factory = factory
        self.calls: dict[_Call, asyncio.Task[None]] = {}
        self.closing = False

    def _finished(self, call: _Call, task: asyncio.Task[None]) -> None:
        self.calls.pop(call, None)
        if not task.cancelled() and (exc := task.exception()):
            log.warning("RTC session stopped (%s)", type(exc).__name__)

    async def offer(self, sdp: str, settings: dict[str, Any]) -> str:
        if self.closing:
            raise web.HTTPServiceUnavailable()
        if len(self.calls) >= MAX_CALLS:
            raise web.HTTPTooManyRequests()
        try:
            validate_sdp(sdp)
            call = _Call()
            task = asyncio.create_task(call.run(self.factory, settings))
            self.calls[call] = task
            task.add_done_callback(lambda done: self._finished(call, done))
            try:
                async with asyncio.timeout(OPEN_TIMEOUT):
                    pc = call.pc
                    await pc.setRemoteDescription(RTCSessionDescription(sdp, "offer"))
                    for transceiver in pc.getTransceivers():
                        transceiver.direction = "recvonly"
                    await pc.setLocalDescription(await pc.createAnswer())
                    validate_sdp(pc.localDescription.sdp, answer=True)
                    return pc.localDescription.sdp
            except BaseException:
                call.stop()
                raise
        except (
            AssertionError,
            LookupError,
            ValueError,
            TypeError,
            InvalidStateError,
            OperationError,
        ) as exc:
            raise ValueError("Invalid or non-loopback RTC offer") from exc

    async def close(self) -> None:
        self.closing = True
        for call in self.calls:
            call.stop()
        await asyncio.gather(*self.calls.values(), return_exceptions=True)
        # Already-completed tasks can still have pending done callbacks.
        self.calls.clear()
