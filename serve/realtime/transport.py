"""Realtime on the existing HTTP listener, with one shared asyncio loop."""

import asyncio
import base64
import json
import logging
import socket
import threading
import time
from collections.abc import Callable, Coroutine
from concurrent.futures import CancelledError, Future
from contextlib import suppress
from email import policy
from email.errors import MessageError
from email.parser import BytesParser
from functools import partial
from ipaddress import ip_address
from typing import Any
from urllib.parse import parse_qs, urlsplit

import h11
from aiohttp import web
from wsproto import ConnectionType, WSConnection, events
from wsproto.utilities import ProtocolError

from ..handler_body import BadBody
from .rtc import CALL_TIMEOUT, MAX_BYTES, MAX_CALLS, OPEN_TIMEOUT, RTC, Factory, Session
from .vision import FRAME_LIMIT

log = logging.getLogger(__name__)
# Upstream WS envelope, including worst-case JSON escaping of the SD bootstrap goal.
TEXT_LIMIT = 512 << 10
WRITE_LIMIT = 1 << 20


def _settings(path: str) -> dict[str, Any]:
    query = parse_qs(urlsplit(path).query, max_num_fields=16)
    return {"model": query["model"][0]} if "model" in query else {}


def _offer(handler: Any) -> tuple[str, dict[str, Any]]:
    settings = _settings(handler.path)
    kind = handler.headers.get_content_type()
    if kind not in ("application/sdp", "multipart/form-data"):
        raise web.HTTPUnsupportedMediaType()
    raw = handler._body(limit=MAX_BYTES)
    if kind == "application/sdp":
        return raw.decode(), settings
    content_type = handler.headers["Content-Type"].encode("ascii")
    if len(content_type) > 512 or b"\n" in content_type or b"\r" in content_type:
        raise ValueError("Invalid multipart header")
    form = BytesParser(policy=policy.strict).parsebytes(
        b"Content-Type: " + content_type + b"\r\n\r\n" + raw
    )
    fields = {}
    for part in form.iter_parts():
        name = part.get_param("name", header="content-disposition")
        if (
            name not in ("sdp", "session")
            or name in fields
            or part.get_content_disposition() != "form-data"
            or part.is_multipart()
        ):
            raise ValueError("Invalid multipart field")
        payload = part.get_payload(decode=True)
        if not isinstance(payload, bytes):
            raise TypeError("Missing multipart payload")
        fields[name] = payload.decode()
    session = json.loads(fields.get("session", "{}"))
    if not isinstance(session, dict):
        raise web.HTTPBadRequest()
    return fields["sdp"], settings | session


def _upgrade(handler: Any) -> tuple[WSConnection, bytes]:
    keys = handler.headers.get_all("Sec-WebSocket-Key", [])
    if (
        handler.request_version != "HTTP/1.1"
        or len(keys) != 1
        or len(base64.b64decode(keys[0], validate=True)) != 16
        or "Transfer-Encoding" in handler.headers
        or handler.headers.get("Content-Length", "0") != "0"
    ):
        raise ValueError("Invalid WebSocket upgrade")
    ws = WSConnection(ConnectionType.SERVER)
    headers = [(k.encode(), v.encode("latin1")) for k, v in handler.headers.items()]
    ws.initiate_upgrade_connection(headers, handler.path)
    request = next(ws.events(), None)
    if not isinstance(request, events.Request):
        raise TypeError("Invalid WebSocket request")
    protocol = "realtime" if "realtime" in request.subprotocols else None
    return ws, ws.send(events.AcceptConnection(subprotocol=protocol))


async def _read(
    reader: asyncio.StreamReader,
    writer: asyncio.StreamWriter,
    ws: WSConnection,
    session: Session,
) -> events.CloseConnection:
    message = bytearray()
    while data := await asyncio.wait_for(reader.read(65536), 90):
        ws.receive_data(data)
        for event in ws.events():
            if isinstance(event, events.CloseConnection):
                return event.response()
            if isinstance(event, events.Ping):
                writer.write(ws.send(event.response()))
                await asyncio.wait_for(writer.drain(), 5)
            elif isinstance(event, (events.TextMessage, events.BytesMessage)):
                text = isinstance(event, events.TextMessage)
                message.extend(event.data.encode() if isinstance(event.data, str) else event.data)
                if len(message) > (TEXT_LIMIT if text else FRAME_LIMIT):
                    return events.CloseConnection(code=1009, reason="Message too large")
                if event.message_finished:
                    if text:
                        await session.receive(message.decode())
                    else:
                        await session.video(bytes(message), time.time_ns() // 1_000_000)
                    message.clear()
    raise ConnectionError("WebSocket disconnected")


async def _websocket(
    factory: Factory,
    sock: socket.socket,
    settings: dict[str, Any],
    ws: WSConnection,
    upgrade: bytes,
) -> None:
    reader, writer = await asyncio.open_connection(sock=sock)

    async def send(event: dict[str, Any]) -> None:
        # Never block the session or silently drop actions for a slow reader.
        text = json.dumps(event, ensure_ascii=False, separators=(",", ":"))
        if (
            writer.is_closing()
            or writer.transport.get_write_buffer_size() + len(text.encode())
            > WRITE_LIMIT
        ):
            writer.transport.abort()
            raise ConnectionError("WebSocket closed or congested")
        writer.write(ws.send(events.TextMessage(data=text)))

    session = None
    close = events.CloseConnection(code=1001)
    try:
        writer.write(upgrade)
        session = factory(send)
        async with asyncio.timeout(OPEN_TIMEOUT):
            await session.start(settings)
        async with asyncio.timeout(CALL_TIMEOUT):
            close = await _read(reader, writer, ws, session)
    except ValueError:
        close = events.CloseConnection(code=1008, reason="Invalid session settings")
        await send(
            {
                "type": "error",
                "error": {"type": "invalid_request_error", "message": close.reason},
            }
        )
    except OSError:
        pass
    except (ProtocolError, TypeError, RuntimeError) as exc:
        log.warning("WebSocket session stopped (%s)", type(exc).__name__)
        close = events.CloseConnection(code=1011)
    finally:
        with suppress(OSError, ProtocolError):
            writer.write(ws.send(close))
        writer.close()
        try:
            if session is not None:
                async with asyncio.timeout(5):
                    await session.close()
            await asyncio.wait_for(writer.wait_closed(), 1)
        except OSError:
            writer.transport.abort()


class Runtime:
    """Called by authorized ThreadingHTTPServer handlers, once per connection."""

    def __init__(self, factory: Factory) -> None:
        self.factory = factory
        self.rtc = RTC(factory)
        self._lock = threading.Lock()
        self._clients: set[socket.socket] = set()
        self._streams: set[Future[Any]] = set()
        self._closing = False
        self._stop = asyncio.Event()
        self._ready = threading.Event()
        self._thread = threading.Thread(
            target=asyncio.run, args=(self._serve(),), daemon=True
        )
        self._thread.start()
        self._ready.wait()

    async def _serve(self) -> None:
        self._loop = asyncio.get_running_loop()
        self._ready.set()
        await self._stop.wait()
        # shutdown() wakes readers. Let their finally blocks drain native work
        # before asyncio.run cancels the remaining tasks on this loop.
        with self._lock:
            pending = [asyncio.wrap_future(f) for f in self._streams]
        await self.rtc.close()
        if pending:
            await asyncio.wait(pending, timeout=6)

    def websocket(self, handler: Any) -> None:
        self._request(handler, upgrade=True)

    def offer(self, handler: Any) -> None:
        self._request(handler, upgrade=False)

    def _request(self, handler: Any, *, upgrade: bool) -> None:
        handler.close_connection = True
        sock = handler.connection
        future = None
        try:
            if not ip_address(handler.client_address[0]).is_loopback:
                raise web.HTTPForbidden()
            with self._lock:
                if self._closing:
                    raise web.HTTPServiceUnavailable()
                if len(self._clients) >= MAX_CALLS:
                    raise web.HTTPTooManyRequests()
                self._clients.add(sock)
            sock.settimeout(OPEN_TIMEOUT)
            run: Callable[[], Coroutine[Any, Any, Any]]
            if upgrade:
                run = partial(_websocket, self.factory, sock, _settings(handler.path), *_upgrade(handler))
            else:
                run = partial(self.rtc.offer, *_offer(handler))
            with self._lock:
                if self._closing:
                    return
                future = asyncio.run_coroutine_threadsafe(run(), self._loop)
                if upgrade:
                    self._streams.add(future)
            if upgrade:
                future.result()
                return
            try:
                result = future.result(timeout=OPEN_TIMEOUT)
                if not isinstance(result, str):
                    raise TypeError("Missing SDP answer")
                answer = result.encode()
            except TimeoutError:
                future.cancel()
                raise web.HTTPRequestTimeout() from None
            handler.send_response(201)
            handler.send_header("Content-Type", "application/sdp")
            handler.send_header("Content-Length", str(len(answer)))
            handler._cors()
            handler.end_headers()
            handler.wfile.write(answer)
            return
        except (BadBody, web.HTTPException) as exc:
            status = exc.status
        except (
            ProtocolError,
            h11.ProtocolError,
            MessageError,
            TypeError,
            ValueError,
            LookupError,
            RecursionError,
        ):
            status = 400
        except (OSError, CancelledError):
            return
        finally:
            with self._lock:
                self._clients.discard(sock)
                if future is not None:
                    self._streams.discard(future)
        handler._json(status, {"error": {"message": "Realtime request rejected"}})

    def close(self) -> None:
        with self._lock:
            if self._closing:
                return
            self._closing = True
            for sock in self._clients:
                with suppress(OSError):
                    sock.shutdown(socket.SHUT_RDWR)
            self._loop.call_soon_threadsafe(self._stop.set)
        self._thread.join(timeout=10)
