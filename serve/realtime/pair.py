"""Optional paired LAN listener for an existing loopback Realtime server."""

import argparse
import asyncio
import datetime as dt
import hmac
import ipaddress
import os
import secrets
import ssl
import sys
from pathlib import Path

from aiohttp import ClientError, ClientSession, DummyCookieJar, TraceConfig, WSMsgType, web
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

from .vision import FRAME_LIMIT

PRIVATE = tuple(map(ipaddress.ip_network, (
    "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "fc00::/7",
)))


def lan_address(value: str) -> str:
    ip = ipaddress.ip_address(value)
    if "%" in value or not (ip.is_loopback or any(ip in net for net in PRIVATE)):
        raise ValueError("Use a specific LAN or VPN address")
    return str(ip)


def identity(directory: Path) -> tuple[ssl.SSLContext, str, str]:
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    pem, credential = directory / "server.pem", directory / "token"
    if not pem.exists():
        key = ec.generate_private_key(ec.SECP256R1())
        now = dt.datetime.now(dt.timezone.utc)
        name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, "AtomDive Realtime")])
        cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
                .public_key(key.public_key()).serial_number(x509.random_serial_number())
                .not_valid_before(now - dt.timedelta(minutes=5))
                .not_valid_after(now + dt.timedelta(days=3650)).sign(key, hashes.SHA256()))
        with os.fdopen(os.open(pem, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "wb") as out:
            out.write(cert.public_bytes(serialization.Encoding.PEM))
            out.write(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                        serialization.NoEncryption()))
    if not credential.exists():
        with os.fdopen(os.open(credential, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w") as out:
            out.write(secrets.token_hex(32))
    token = credential.read_text().strip()
    if len(token) != 64 or len(bytes.fromhex(token)) != 32:
        raise ValueError("Invalid pairing credential")
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(pem)
    fingerprint = x509.load_pem_x509_certificate(pem.read_bytes()).fingerprint(hashes.SHA256())
    return context, fingerprint.hex(), token


async def _forward(source, target):
    async for message in source:
        if message.type == WSMsgType.BINARY:
            await target.send_bytes(message.data)
        elif message.type == WSMsgType.TEXT:
            await target.send_str(message.data)
        else:
            break


async def _no_redirect(*_):
    raise ClientError("Unexpected upstream redirect")


def application(token: str, server_port: int) -> web.Application:
    app = web.Application()
    upstream = f"ws://127.0.0.1:{server_port}/v1/realtime"

    async def connect(request: web.Request):
        # Never expose the HTTP API, browser origins, or arbitrary proxy destinations.
        if not request.secure or "Origin" in request.headers:
            raise web.HTTPForbidden()
        auth = request.headers.getall("Authorization", [])
        if len(auth) != 1 or not hmac.compare_digest(auth[0].encode(), f"Bearer {token}".encode()):
            raise web.HTTPUnauthorized()
        socket = web.WebSocketResponse(compress=False, heartbeat=20, max_msg_size=FRAME_LIMIT + 1)
        if not socket.can_prepare(request).ok:
            raise web.HTTPBadRequest()
        params = {"model": request.query["model"]} if "model" in request.query else {}
        trace = TraceConfig()
        trace.on_request_redirect.append(_no_redirect)
        async with ClientSession(cookie_jar=DummyCookieJar(), trace_configs=[trace]) as client:
            try:
                async with asyncio.timeout(8):
                    backend = await client.ws_connect(upstream, params=params, heartbeat=20)
            except (ClientError, TimeoutError):
                raise web.HTTPBadGateway() from None
            async with backend:
                await socket.prepare(request)
                tasks = [asyncio.create_task(_forward(src, dst)) for src, dst in
                         ((socket, backend), (backend, socket))]
                try:
                    await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
                finally:
                    for task in tasks:
                        task.cancel()
                    await asyncio.gather(*tasks, return_exceptions=True)
        return socket

    app.router.add_get("/v1/realtime", connect, allow_head=False)
    return app


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", required=True, type=lan_address, help="GPU host's LAN or private VPN IP")
    parser.add_argument("--port", type=int, default=8443)
    parser.add_argument("--server-port", type=int, default=8080, help="Loopback Basalt HTTP port")
    parser.add_argument("--print-code", action="store_true", help="Print the private pairing code and exit")
    args = parser.parse_args()
    if not all(1 <= port <= 65535 for port in (args.port, args.server_port)):
        parser.error("Invalid port")
    context, pin, token = identity(Path.home() / ".local/share/basalt-realtime/pair")
    if args.print_code or sys.stdout.isatty():
        print(f"ad1 {args.host} {args.port} {pin} {token}", flush=True)
    if not args.print_code:
        web.run_app(application(token, args.server_port), host=args.host, port=args.port,
                    ssl_context=context, access_log=None)


if __name__ == "__main__":
    main()
