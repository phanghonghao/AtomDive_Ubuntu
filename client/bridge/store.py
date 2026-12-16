"""Optional client-owned profile. Never open a profile on behalf of a remote peer.

The local schema mirrors the *roles* in the article, not Skydive's DB format.
Payloads and note names are encrypted. SQLite row counts, sizes, revision
numbers and opaque identifiers are not. The separate key is local to the
profile, not protection against a process with access to the whole account.
"""

import base64
import hmac
import json
import os
import sqlite3
import stat
import uuid
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from .memory import (
    ATTACHMENT_LIMIT,
    BOOTSTRAP_LIMIT,
    MESSAGE_LIMIT,
    SNAPSHOT_LIMIT,
    _encode,
    _revision,
)

_SCHEMA = """
CREATE TABLE IF NOT EXISTS state (slot INTEGER PRIMARY KEY CHECK(slot=1), revision INTEGER, data BLOB);
CREATE TABLE IF NOT EXISTS pending (revision INTEGER PRIMARY KEY, id TEXT UNIQUE, data BLOB);
CREATE TABLE IF NOT EXISTS history (id INTEGER PRIMARY KEY, data BLOB);
CREATE TABLE IF NOT EXISTS history_blobs (id TEXT PRIMARY KEY, data BLOB);
CREATE TABLE IF NOT EXISTS files (id TEXT PRIMARY KEY, data BLOB);
CREATE TABLE IF NOT EXISTS rtc_reservation (slot INTEGER PRIMARY KEY CHECK(slot=1), data BLOB);
PRAGMA user_version=4;
"""


def _private_file(path: Path, flags: int) -> int:
    fd = os.open(path, flags | os.O_NOFOLLOW, 0o600)
    info = os.fstat(fd)
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
            or info.st_mode & 0o077 or info.st_nlink != 1):
        os.close(fd)
        raise PermissionError("Profile files must be private regular files")
    return fd


def _key(directory: Path, existing_database: bool) -> bytes:
    path = directory / "profile.key"
    if not existing_database:
        try:
            fd = _private_file(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
        except FileExistsError:
            pass
        else:
            with os.fdopen(fd, "wb") as out:
                out.write(AESGCM.generate_key(bit_length=256))
                out.flush()
                os.fsync(out.fileno())
    with os.fdopen(_private_file(path, os.O_RDONLY), "rb") as source:
        key = source.read(33)
    if len(key) != 32:
        raise ValueError("Invalid profile key")
    return key


def _chunks(payload: bytes, **envelope) -> Iterator[dict]:
    size = 45 << 10  # Leaves 4 KiB for the JSON envelope after base64.
    count = (len(payload) + size - 1) // size
    for index, start in enumerate(range(0, len(payload), size)):
        data = base64.b64encode(payload[start:start + size]).decode("ascii")
        event = dict(envelope, data=data, index=index, count=count)
        _encode(event, MESSAGE_LIMIT)
        yield event


class LocalStore:
    """One opt-in, private directory per profile. SQLite is never opened at import."""

    def __init__(self, root: Path | str):
        directory = Path(root).expanduser()
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        info = directory.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise PermissionError("Use a private profile directory (0700)")
        path = directory / "memory.sqlite3"
        key = _key(directory, path.exists())
        self._cipher = AESGCM(key)
        self._names = hmac.digest(key, b"local-vfs-index-v1", "sha256")
        os.close(_private_file(path, os.O_CREAT | os.O_RDWR))
        self._db = sqlite3.connect(path)
        try:
            self._db.execute("PRAGMA trusted_schema=OFF")
            existing = self._db.execute("SELECT name FROM sqlite_master WHERE type='table'")
            tables = {row[0] for row in existing}
            if tables and tables != {"state", "pending", "history", "files", "history_blobs", "rtc_reservation"}:
                raise ValueError("Not a Basalt Realtime profile")
            if self._db.execute("PRAGMA user_version").fetchone()[0] not in (0, 4):
                raise ValueError("Unsupported local profile version")
            self._db.executescript(_SCHEMA)
            with self._transaction():
                self._db.execute("INSERT OR IGNORE INTO state VALUES (1,0,?)", (self._seal("state:0", b"{}"),))
                self.bootstrap()  # Reject a mismatched key before accepting any new writes.
        except BaseException:
            self.close()
            raise

    @contextmanager
    def _transaction(self):
        with self._db:
            self._db.execute("BEGIN IMMEDIATE")
            yield

    def close(self) -> None:
        self._db.close()

    def _seal(self, label: str, data: bytes) -> bytes:
        nonce = os.urandom(12)
        return nonce + self._cipher.encrypt(nonce, data, label.encode())

    def _open(self, label: str, sealed: bytes) -> bytes:
        return self._cipher.decrypt(sealed[:12], sealed[12:], label.encode())

    def bootstrap(self) -> dict:
        revision, data = self._db.execute("SELECT revision,data FROM state WHERE slot=1").fetchone()
        return {"state_revision": revision, "state_snapshot": json.loads(self._open(f"state:{revision}", data))}

    def stage(self, state: dict, *, expected_revision: int | None = None) -> str:
        """Queue a full replacement. expected_revision is the current *queue tip*."""
        if not isinstance(state, dict):
            raise TypeError("Expected a state object")
        payload = _encode(state, SNAPSHOT_LIMIT)
        token = uuid.uuid4().hex
        with self._transaction():
            tip, = self._db.execute(
                "SELECT COALESCE((SELECT MAX(revision) FROM pending), (SELECT revision FROM state))"
            ).fetchone()
            if expected_revision is not None and _revision(expected_revision) != tip:
                raise ValueError("Stale queue revision")
            revision = tip + 1
            if _revision(state.get("state_revision", revision)) != revision:
                raise ValueError("Invalid snapshot revision")
            sealed = self._seal(f"pending:{revision}:{token}", payload)
            self._db.execute("INSERT INTO pending VALUES (?,?,?)", (revision, token, sealed))
        return token

    def pending(self) -> Iterator[dict]:
        row = self._db.execute("SELECT revision,id,data FROM pending ORDER BY revision LIMIT 1").fetchone()
        if row:
            revision, token, data = row
            payload = self._open(f"pending:{revision}:{token}", data)
            yield from _chunks(payload, type="memory.update.chunk", id=token, state_revision=revision - 1)

    def ack(self, event: dict) -> None:
        token = event.get("id")
        if event.get("type") != "memory.update.ack" or not isinstance(token, str):
            raise ValueError("Invalid update acknowledgement")
        revision = _revision(event.get("state_revision"))
        with self._transaction():
            row = self._db.execute(
                "SELECT data FROM pending WHERE id=? AND revision=? AND revision=(SELECT revision+1 FROM state)",
                (token, revision),
            ).fetchone()
            if not row:
                raise ValueError("Stale update acknowledgement")
            payload = self._open(f"pending:{revision}:{token}", row[0])
            self._db.execute("UPDATE state SET revision=?,data=? WHERE slot=1",
                             (revision, self._seal(f"state:{revision}", payload)))
            self._db.execute("DELETE FROM pending WHERE id=?", (token,))

    def reserve(self, record: dict) -> None:
        if not isinstance(record, dict):
            raise TypeError("Expected a reservation object")
        payload = self._seal("rtc_reservation", _encode(record, BOOTSTRAP_LIMIT))
        with self._transaction():
            self._db.execute("INSERT OR REPLACE INTO rtc_reservation VALUES (1,?)", (payload,))

    def take_reservation(self) -> dict | None:
        with self._transaction():
            row = self._db.execute("SELECT data FROM rtc_reservation WHERE slot=1").fetchone()
            if not row:
                return None
            self._db.execute("DELETE FROM rtc_reservation WHERE slot=1")
            return json.loads(self._open("rtc_reservation", row[0]))

    def history(self, entry: dict) -> int:
        if not isinstance(entry, dict):
            raise TypeError("Expected a history object")
        payload = _encode(entry, BOOTSTRAP_LIMIT - 2)
        with self._transaction():
            row, = self._db.execute("SELECT COALESCE(MAX(id),0)+1 FROM history").fetchone()
            self._db.execute("INSERT INTO history VALUES (?,?)", (row, self._seal(f"history:{row}", payload)))
        return row

    def blob(self, data: bytes) -> str:
        if not isinstance(data, bytes) or not 0 < len(data) <= ATTACHMENT_LIMIT:
            raise ValueError("Invalid attachment")
        token = uuid.uuid4().hex
        with self._transaction():
            self._db.execute("INSERT INTO history_blobs VALUES (?,?)",
                             (token, self._seal(f"attachment:{token}", data)))
        return token

    def respond(self, request: dict) -> Iterator[dict]:
        """Only history and explicit blob IDs are addressable; never expose local notes or reservations."""
        kind, token = request.get("type"), request.get("id")
        if not isinstance(token, str) or not 0 < len(token) <= 32:
            raise ValueError("Invalid memory request ID")
        if kind == "memory.attachment.request":
            row = self._db.execute("SELECT data FROM history_blobs WHERE id=?", (token,)).fetchone()
            if not row:
                raise KeyError("Unknown attachment")
            yield from _chunks(self._open(f"attachment:{token}", row[0]), type="memory.attachment.chunk", id=token)
            return
        if kind != "memory.history.request":
            raise ValueError("Unknown memory request")
        if token == "recent":
            rows = self._db.execute("SELECT id,data FROM history ORDER BY id DESC LIMIT ?",
                                    (self._limit(request.get("limit", 8)),))
        elif token.isascii() and token.isdecimal() and int(token) < 1 << 63:
            rows = self._db.execute("SELECT id,data FROM history WHERE id>=? ORDER BY id LIMIT ?",
                                    (int(token), self._limit(request.get("limit", 8))))
        else:
            raise ValueError("Invalid history cursor")
        items = []
        remaining = BOOTSTRAP_LIMIT - 2
        for row, sealed in rows:
            item = self._open(f"history:{row}", sealed)
            if len(item) > remaining:
                break
            items.append(item)
            remaining -= len(item) + 1
        if token == "recent":
            items.reverse()
        yield from _chunks(b"[" + b",".join(items) + b"]", type="memory.history.page", id=token)

    @staticmethod
    def _limit(value: int) -> int:
        if type(value) is not int or not 1 <= value <= 100:
            raise ValueError("Expected 1 to 100 results")
        return value

    def _name_id(self, name: str) -> str:
        if not name or "\x00" in name or any(part in ("", ".", "..") for part in name.split("/")):
            raise ValueError("Invalid logical file name")
        return hmac.digest(self._names, name.encode(), "sha256").hex()

    def read(self, name: str) -> str:
        token = self._name_id(name)
        record = self._db.execute("SELECT data FROM files WHERE id=?", (token,)).fetchone()
        if not record:
            raise KeyError("No such note")
        return json.loads(self._open(f"file:{token}", record[0]))["text"]

    def _write(self, name: str, text: str) -> None:
        token = self._name_id(name)
        if not isinstance(text, str):
            raise TypeError("Expected note text")
        data = self._seal(f"file:{token}", _encode({"name": name, "text": text}, SNAPSHOT_LIMIT))
        self._db.execute("INSERT OR REPLACE INTO files VALUES (?,?)", (token, data))

    def write(self, name: str, text: str) -> None:
        with self._transaction():
            self._write(name, text)

    def append(self, name: str, text: str) -> None:
        with self._transaction():
            try:
                original = self.read(name)
            except KeyError:
                original = ""
            self._write(name, original + text)

    def patch(self, name: str, old: str, new: str) -> None:
        with self._transaction():
            text = self.read(name)
            if not old or text.find(old) < 0 or text.find(old) != text.rfind(old):
                raise ValueError("Expected exactly one match")
            self._write(name, text.replace(old, new, 1))

    def search(self, query: str, prefix: str = "", limit: int = 100) -> list[str]:
        """Return logical names only. No plaintext full-text search index."""
        self._limit(limit)
        matches = []
        remaining = SNAPSHOT_LIMIT
        for token, sealed in self._db.execute("SELECT id,data FROM files ORDER BY rowid"):
            record = json.loads(self._open(f"file:{token}", sealed))
            if record["name"].startswith(prefix) and query in record["text"]:
                remaining -= len(record["name"].encode())
                if remaining < 0:
                    break
                matches.append(record["name"])
                if len(matches) == limit:
                    break
        return matches

    def list(self, prefix: str = "", limit: int = 100) -> list[str]:
        return self.search("", prefix, limit)
