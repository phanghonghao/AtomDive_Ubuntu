"""Request an action on a synthetic WebRTC video stream. Never execute it."""

import argparse
import asyncio
import json
from typing import Any

from aiohttp import ClientSession
from aiortc import (
    RTCConfiguration,
    RTCPeerConnection,
    RTCSessionDescription,
    VideoStreamTrack,
)
from av import VideoFrame
from PIL import Image, ImageDraw
from yarl import URL

from serve.realtime.rtc import HOST, configure_loopback, validate_sdp

MODEL = "Qwen4-35B-A3B"


class Target(VideoStreamTrack):
    async def recv(self) -> VideoFrame:
        pts, base = await self.next_timestamp()
        image = Image.new("RGB", (1280, 720), "white")
        draw = ImageDraw.Draw(image)
        draw.rounded_rectangle((640, 144, 1152, 432), radius=36, fill="red")
        draw.text((896, 288), "TARGET", fill="white", anchor="mm", font_size=84)
        # Keep frames distinct without turning every sample into a scene change.
        x = (pts // 60) % 1260
        draw.ellipse((x, 690, x + 16, 706), fill="lightgray")
        frame = VideoFrame.from_image(image)
        frame.pts, frame.time_base = pts, base
        return frame


async def call(client: ClientSession, url: URL) -> None:
    pc = RTCPeerConnection(RTCConfiguration(iceServers=[]))
    try:
        channel = pc.createDataChannel("oai-events")
        incoming: asyncio.Queue[str | None] = asyncio.Queue()
        channel.on("message", incoming.put_nowait)
        channel.on("close", lambda: incoming.put_nowait(None))
        pc.addTransceiver(Target(), direction="sendonly")
        await pc.setLocalDescription(await pc.createOffer())
        raw = pc.localDescription.sdp
        validate_sdp(raw)
        async with client.post(
            url.with_query(model=MODEL),
            data=raw,
            headers={"Content-Type": "application/sdp"},
            allow_redirects=False,
        ) as response:
            if (
                response.status not in (200, 201)
                or response.content_type != "application/sdp"
            ):
                raise RuntimeError(f"Unexpected RTC response: {response.status}")
            answer = await response.text()
        validate_sdp(answer, answer=True)
        await pc.setRemoteDescription(RTCSessionDescription(answer, "answer"))

        async def receive() -> dict[str, Any]:
            message = await incoming.get()
            if message is None:
                raise ConnectionError("Data channel closed")
            event: dict[str, Any] = json.loads(message)
            if event["type"] == "error":
                raise RuntimeError(event["error"].get("message", "RTC session error"))
            return event

        if (await receive())["type"] != "session.created":
            raise RuntimeError("Expected session.created")
        settings = {
            "mode": "agent",
            "instructions": "Click the center of the large red TARGET button.",
        }
        channel.send(json.dumps({"type": "session.update", "session": settings}))
        frames: set[int] = set()
        clicked = None
        while len(frames) < 2 or clicked is None:
            event = await receive()
            if event["type"] == "input_video_frame.accepted":
                if type(event["frame_id"]) is not int:
                    raise RuntimeError("Expected an integer frame ID")
                frames.add(event["frame_id"])
            elif event["type"] == "action.created":
                action = event["action"]
                x, y = action.get("x"), action.get("y")
                if (
                    not event.get("action_id")
                    or type(event.get("frame_id")) is not int
                    or event["frame_id"] not in frames
                    or action.get("type") != "click"
                    or type(x) is not int
                    or type(y) is not int
                    or not (500 < x < 900 and 200 < y < 600)
                ):
                    raise RuntimeError("Action does not match the synthetic target")
                clicked = x, y
        print(f"RTC video: {len(frames)} frames accepted, proposed click {clicked}")
    finally:
        await pc.close()


async def smoke(base: str) -> None:
    url = URL(base)
    if url.scheme != "http" or url.raw_host != HOST or url.user is not None:
        raise ValueError("Use http://127.0.0.1:<port> on the RTC server host")
    configure_loopback()
    async with ClientSession() as client:
        async with asyncio.timeout(90):
            await call(client, url / "v1/realtime/calls")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", default="http://127.0.0.1:8080")
    asyncio.run(smoke(parser.parse_args().url))
