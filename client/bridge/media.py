"""Media tracks owned by the native client's private stdio peer."""

import asyncio
import io
import time
from fractions import Fraction

import av
from aiortc import AudioStreamTrack, VideoStreamTrack
from aiortc.codecs.h264 import H264Encoder
from PIL import Image

VIDEO_TIME_BASE = Fraction(1, 90_000)
NTP_EPOCH_MS = 2_208_988_800_000


def ntp_ms():
    return time.time_ns() // 1_000_000 + NTP_EPOCH_MS


def capture_sei(stamp: int) -> bytes:
    # Local UUID + ASCII JSON contains no start codes. SEI type 5 is unregistered user data.
    if type(stamp) is not int or not 0 < stamp < 1 << 63:
        raise ValueError("Invalid capture time")
    data = b"SkydiveLocalNTP1" + b'{"input_video_capture_ntp_ms":%d}' % stamp
    return b"\x00\x00\x00\x01\x06\x05" + bytes([len(data)]) + data + b"\x80"


class Screen(VideoStreamTrack):
    def __init__(self):
        super().__init__()
        self.queue = asyncio.Queue(maxsize=1)
        self.codec = None
        self.origin = time.monotonic_ns()
        self.last_pts = -1

    def encode(self, data, stamp):
        with Image.open(io.BytesIO(data), formats=("JPEG", "PNG")) as image:
            if max(image.size) > 1024 or min(image.size) < 16:
                raise ValueError("Unsupported screen dimensions")
            width, height = (size - size % 2 for size in image.size)
            frame = av.VideoFrame.from_image(image.convert("RGB")).reformat(width, height, "yuv420p")
        if not self.codec or (self.codec.width, self.codec.height) != (width, height):
            codec = av.CodecContext.create("libx264", "w")
            codec.width, codec.height, codec.pix_fmt = width, height, "yuv420p"
            codec.framerate, codec.time_base = Fraction(8), VIDEO_TIME_BASE
            codec.profile = "Baseline"
            codec.options = {"preset": "veryfast", "tune": "zerolatency", "level": "31",
                             "crf": "20", "g": "16", "maxrate": "4M", "bufsize": "1M"}
            self.codec = codec
        pts = max(self.last_pts + 1, (time.monotonic_ns() - self.origin) * 9 // 100_000)
        frame.time_base, frame.pts = VIDEO_TIME_BASE, pts
        self.last_pts = pts
        encoded, = self.codec.encode(frame)
        # PyAV's side-data mapping keeps only the last SEI of a given type. Place
        # our stamp after x264's initial build metadata and before the first slice.
        units = list(H264Encoder._split_bitstream(bytes(encoded)))
        first_slice = next(i for i, unit in enumerate(units) if unit[0] & 31 in (1, 5))
        units.insert(first_slice, capture_sei(stamp)[4:])
        packet = av.Packet(b"".join(b"\x00\x00\x00\x01" + unit for unit in units))
        packet.pts, packet.time_base = pts, VIDEO_TIME_BASE
        return packet

    async def recv(self):
        data, stamp, on_sent = await self.queue.get()
        packet = await asyncio.to_thread(self.encode, data, stamp)
        on_sent()
        return packet


class Voice(AudioStreamTrack):
    """Only produces Opus input after the user has started dictation."""

    def __init__(self):
        super().__init__()
        self.queue = asyncio.Queue(maxsize=100)
        self.buffer = bytearray()
        self.pts = 0
        self.deadline = 0

    async def push(self, pcm):
        if len(pcm) % 4:
            raise ValueError("Incomplete stereo sample")
        self.buffer.extend(pcm)
        while len(self.buffer) >= 3840:
            await self.queue.put(bytes(self.buffer[:3840]))
            del self.buffer[:3840]

    async def recv(self):
        data = await self.queue.get()
        await asyncio.sleep(max(0, self.deadline - time.monotonic()))
        self.deadline = max(self.deadline, time.monotonic()) + 0.020
        frame = av.AudioFrame(format="s16", layout="stereo", samples=960)
        frame.planes[0].update(data)
        frame.pts, frame.sample_rate, frame.time_base = self.pts, 48000, Fraction(1, 48000)
        self.pts += 960
        return frame
