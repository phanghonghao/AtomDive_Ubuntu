"""Real TLS and WebSocket endpoints with a local echo engine."""
import asyncio
import tempfile
import unittest
from pathlib import Path

from aiohttp import (ClientSession, ServerFingerprintMismatch, TraceConfig,
                     WSServerHandshakeError, WSMsgType, web)
from aiohttp.test_utils import TestServer

from client.bridge import sd
from serve.realtime import pair


class PairTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.connections = []
        self.closed = asyncio.Event()

        async def echo(request):
            self.connections.append((dict(request.query), request.headers.get("Authorization")))
            if request.query.get("model") == "redirect":
                raise web.HTTPFound("/v1/realtime")
            ws = web.WebSocketResponse()
            await ws.prepare(request)
            try:
                async for packet in ws:
                    if packet.type == WSMsgType.BINARY:
                        await ws.send_bytes(packet.data)
                    else:
                        await ws.send_str(packet.data)
            finally:
                self.closed.set()
            return ws

        engine = web.Application()
        engine.router.add_get("/v1/realtime", echo)
        backend = TestServer(engine)
        await backend.start_server()
        self.addAsyncCleanup(backend.close)
        folder = Path(self.enterContext(tempfile.TemporaryDirectory()))
        tls, pin, token = pair.identity(folder)
        self.assertEqual(pair.identity(folder)[1:], (pin, token))
        for path in folder.iterdir():
            self.assertEqual(path.stat().st_mode & 0o077, 0)
        listener = TestServer(pair.application(token, backend.port))
        await listener.start_server(ssl=tls)
        self.addAsyncCleanup(listener.close)
        self.code = f"ad1 127.0.0.1 {listener.port} {pin} {token}".encode()
        self.url, self.options = sd.paired_server(self.code)
        trace = TraceConfig()
        trace.on_request_redirect.append(sd.no_redirect)
        self.client = await self.enterAsyncContext(ClientSession(trace_configs=[trace]))

    async def test_pinned_relay_and_close(self):
        async with self.client.ws_connect(self.url, params={"model": "demo", "extra": "ignored"},
                                          **self.options) as ws:
            await ws.send_str("session.update")
            self.assertEqual(await ws.receive_str(), "session.update")
            await ws.send_bytes(b"\x00\xff")
            self.assertEqual(await ws.receive_bytes(), b"\x00\xff")
        await asyncio.wait_for(self.closed.wait(), 2)
        self.assertEqual(self.connections, [({"model": "demo"}, None)])

    async def test_refusals(self):
        for url, headers, status in (
            (self.url, {}, 401),
            (self.url, {"Authorization": "Bearer bad"}, 401),
            (self.url, {**self.options["headers"], "Origin": "https://example.org"}, 403),
            (self.url.replace("/realtime", "/models"), self.options["headers"], 404),
        ):
            with self.assertRaises(WSServerHandshakeError) as error:
                await self.client.ws_connect(url, ssl=self.options["ssl"], headers=headers)
            self.assertEqual(error.exception.status, status)
        bad = self.code.split()
        bad[3] = b"0" * 64
        url, opts = sd.paired_server(b" ".join(bad))
        with self.assertRaises(ServerFingerprintMismatch):
            await self.client.ws_connect(url, **opts)
        self.assertFalse(self.connections)
        with self.assertRaises(WSServerHandshakeError) as error:
            await self.client.ws_connect(self.url, params={"model": "redirect"}, **self.options)
        self.assertEqual(error.exception.status, 502)
        self.assertEqual(len(self.connections), 1)

    async def test_address_and_secret_validation(self):
        for host in ("0.0.0.0", "::", "1.1.1.1", "ff02::1", "localhost", "192.168.1.1/path", "0.0.0.1"):
            with self.assertRaises(ValueError):
                sd.paired_server(self.code.replace(b"127.0.0.1", host.encode()))
        for host in ("10.2.3.4", "172.18.0.2", "192.168.4.5", "100.70.0.2", "fd00::1"):
            self.assertEqual(pair.lan_address(host), host)
        for code in (self.code[:-1], self.code + b"\r\nInjected", b"", b"\xff"):
            with self.assertRaisesRegex(ValueError, "配对码无效"):
                sd.paired_server(code)
