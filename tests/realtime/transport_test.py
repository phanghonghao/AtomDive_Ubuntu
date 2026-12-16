"""Loopback integration tests for the HTTP adapter; no model required."""

import asyncio
import json
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from types import SimpleNamespace
from unittest.mock import AsyncMock

from aiohttp import ClientSession, FormData, WSMsgType, web

from serve.handler_body import body_reading
from serve.realtime.transport import MAX_BYTES, TEXT_LIMIT, Runtime


class TransportTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        closed = self.closed = threading.Event()

        class Echo:
            def __init__(self, send):
                self.send = send

            async def start(self, settings):
                if settings.get("model") == "invalid":
                    raise ValueError("Invalid model")
                await self.send(settings)

            async def receive(self, text):
                await self.send({"text": text})

            async def video(self, frame, ms):
                await self.send({"bytes": len(frame), "ms": ms})

            async def close(self):
                await asyncio.sleep(0.01)  # Cleanup can span multiple turns during shutdown.
                closed.set()

        runtime = self.runtime = Runtime(Echo)

        class Handler(body_reading(SimpleNamespace(max_payload=1 << 20)), BaseHTTPRequestHandler):
            def do_GET(self):
                runtime.websocket(self)

            def do_POST(self):
                runtime.offer(self)

            def _json(self, status, obj):
                self.send_response(status)
                self.end_headers()
                self.wfile.write(json.dumps(obj).encode())

            def _cors(self):
                self.send_header("Access-Control-Allow-Origin", "http://localhost")

            def log_message(self, *args):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{server.server_port}/v1/realtime"
        threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.addCleanup(runtime.close)

    async def asyncSetUp(self):
        self.client = await self.enterAsyncContext(ClientSession())

    async def test_websocket(self):
        async with self.client.ws_connect(self.url + "?model=m") as ws:
            self.assertEqual(await ws.receive_json(), {"model": "m"})
            await ws.send_str("session.stop")
            self.assertEqual((await ws.receive_json())["text"], "session.stop")
            await ws.send_str("session.update")
            self.assertEqual((await ws.receive_json())["text"], "session.update")
            now = time.time_ns() // 1_000_000
            await ws.send_bytes(b"\xff\xd8" + bytes(200000))
            message = await ws.receive_json()
            self.assertEqual(message["bytes"], 200002)
            self.assertGreaterEqual(message["ms"], now)
            await ws.send_str("x" * (TEXT_LIMIT + 1))
            self.assertEqual((await ws.receive()).data, 1009)
        self.assertTrue(await asyncio.to_thread(self.closed.wait, 2))

    async def test_rejections(self):
        async with self.client.get(self.url) as response:
            self.assertEqual(response.status, 400)
        async with self.client.ws_connect(self.url + "?model=invalid") as ws:
            self.assertEqual((await ws.receive_json())["type"], "error")
            self.assertEqual((await ws.receive()).data, 1008)
        self.assertTrue(await asyncio.to_thread(self.closed.wait, 2))

    async def test_shutdown(self):
        async with self.client.ws_connect(self.url) as ws:
            self.assertEqual(await ws.receive_json(), {})
            await asyncio.to_thread(self.runtime.close)
            self.assertIn((await ws.receive()).type, (WSMsgType.CLOSE, WSMsgType.CLOSED, WSMsgType.ERROR))
        self.assertTrue(self.closed.is_set())
        self.assertFalse(self.runtime._thread.is_alive())

    async def test_signaling(self):
        url = self.url + "/calls?model=query"
        headers = {"Content-Type": "application/sdp"}
        async with self.client.post(url, headers=headers, data=b"invalid") as response:
            self.assertEqual(response.status, 400)
        offer = self.runtime.rtc.offer = AsyncMock(return_value="answer")
        async with self.client.post(url, headers=headers, data=b"offer") as response:
            self.assertEqual(response.status, 201)
            self.assertEqual(response.content_type, "application/sdp")
            self.assertEqual(await response.text(), "answer")
        offer.assert_awaited_with("offer", {"model": "query"})
        data = FormData(default_to_multipart=True)
        data.add_field("sdp", "offer")
        data.add_field("session", '{"model":"form","instructions":"中文"}')
        async with self.client.post(url, data=data) as response:
            self.assertEqual(response.status, 201)
        offer.assert_awaited_with("offer", {"model": "form", "instructions": "中文"})
        offer.side_effect = web.HTTPTooManyRequests()
        async with self.client.post(url, headers=headers, data=b"offer") as response:
            self.assertEqual(response.status, 429)
        async with self.client.post(url, headers=headers, data=bytes(MAX_BYTES + 1)) as response:
            self.assertEqual(response.status, 413)
        async with self.client.post(url, data=b"invalid") as response:
            self.assertEqual(response.status, 415)
