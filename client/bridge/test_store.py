"""Local-only profile tests, backed exclusively by a temporary directory."""

import json
import sqlite3
import tempfile
import unittest
from contextlib import closing
from pathlib import Path

from cryptography.exceptions import InvalidTag

from .memory import ATTACHMENT_LIMIT, MESSAGE_LIMIT, Memory
from .store import LocalStore


class StoreTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name) / "profile"
        self.store = self.open_profile()

    def open_profile(self):
        store = LocalStore(self.root)
        self.addCleanup(store.close)
        return store

    def pull(self, kind, token, **options):
        peer = Memory()
        replies = []
        request = {**peer.request(kind, token), **options}
        for event in self.store.respond(request):
            self.assertLessEqual(len(json.dumps(event).encode()), MESSAGE_LIMIT)
            replies += peer.receive(event)
        self.assertEqual(len(replies), 1)
        pulled_kind, pulled_id, data = peer.take()
        self.assertEqual((pulled_kind, pulled_id), (kind, token))
        return data

    def test_pending_reconnect_and_ack_order(self):
        before = self.store.bootstrap()
        first = {"task": "同步" * 12000}
        second = {"task": "next"}
        token = self.store.stage(first, expected_revision=0)
        token2 = self.store.stage(second, expected_revision=1)
        self.assertEqual(before, self.store.bootstrap())
        sent = list(self.store.pending())
        self.assertGreater(len(sent), 1)
        self.assertEqual({chunk["id"] for chunk in sent}, {token})
        remote = Memory.bootstrap(before)
        replies = [event for chunk in sent for event in remote.receive(chunk)]
        self.assertEqual(len(replies), 1)
        # Simulate disconnect before the first ACK is durably committed.
        self.store.close()
        self.store = self.open_profile()
        self.assertEqual(sent, list(self.store.pending()))
        self.assertEqual(before, self.store.bootstrap())
        for invalid in [{"id": token2, "state_revision": 2}, {"id": token2}, {"state_revision": True},
                        {"state_revision": 2}, {"type": "memory.history.ack"}]:
            with self.assertRaises(ValueError):
                self.store.ack({**replies[0], **invalid})
        self.store.ack(replies[0])
        self.assertEqual(self.store.bootstrap(), {"state_snapshot": first, "state_revision": 1})
        with self.assertRaises(ValueError):
            self.store.ack(replies[0])
        self.store.ack(remote.receive(next(self.store.pending()))[0])
        self.assertEqual(self.store.bootstrap(), {"state_snapshot": second, "state_revision": 2})
        self.assertFalse(list(self.store.pending()))

    def test_concurrent_queue_revision_and_single_use_reservation(self):
        other = self.open_profile()
        self.store.stage({"task": "a"}, expected_revision=0)
        with self.assertRaises(ValueError):
            other.stage({"task": "b"}, expected_revision=0)
        self.store.reserve({"opaque": "old"})
        self.store.reserve({"opaque": "new"})
        self.assertEqual(other.take_reservation(), {"opaque": "new"})
        self.assertIsNone(self.store.take_reservation())
        self.assertIsNone(self.open_profile().take_reservation())

    def test_history_pages_and_attachments(self):
        items = [{"n": i} for i in range(10)]
        self.assertEqual([self.store.history(item) for item in items], list(range(1, 11)))
        self.assertEqual(json.loads(self.pull("history", "recent")), items[-8:])
        self.assertEqual(json.loads(self.pull("history", "recent", limit=1)), items[-1:])
        with self.assertRaises(ValueError):
            self.pull("history", "recent", limit=0)
        self.assertEqual(json.loads(self.pull("history", "0", limit=2)), items[:2])
        self.assertEqual(json.loads(self.pull("history", "4", limit=3)), items[3:6])
        self.assertEqual(json.loads(self.pull("history", "999")), [])
        data = b"\xab" * ATTACHMENT_LIMIT
        token = self.store.blob(data)
        self.assertEqual(self.pull("attachment", token), data)
        with self.assertRaises(ValueError):
            self.store.blob(data + b"x")
        with self.assertRaises(KeyError):
            self.pull("attachment", "../profile.key")
        with self.assertRaises(ValueError):
            self.pull("history", "0", limit=101)
        with self.assertRaises(ValueError):
            list(self.store.respond({"type": "memory.files.request", "id": "memory.md"}))

    def test_notes(self):
        self.store.write("task1/notes.md", "one")
        self.store.append("task1/notes.md", " two")
        self.store.patch("task1/notes.md", "two", "three")
        self.store.append("memory.md", "one one")
        self.assertEqual(self.store.read("task1/notes.md"), "one three")
        self.assertEqual(self.store.list("task1/"), ["task1/notes.md"])
        self.assertEqual(self.store.search("three"), ["task1/notes.md"])
        self.assertEqual(len(self.store.search("one", limit=1)), 1)
        for old in ["", "not here", "one"]:
            with self.assertRaises(ValueError):
                self.store.patch("memory.md", old, "wrong")
        self.assertEqual(self.store.read("memory.md"), "one one")
        for name in ["", "/etc/example", "task1/../preferences.md", "a//b", "./file"]:
            with self.assertRaises(ValueError):
                self.store.write(name, "")

    def test_private_files_authenticated_content_and_no_plaintext(self):
        marker = "private-test-marker"
        self.store.write("private-note-name", marker)
        self.store.write("second-note", "other")
        self.store.blob(marker.encode())
        self.store.reserve({"opaque": marker})
        self.store.history({"text": marker})
        self.store.stage({"text": marker})
        self.store.ack(Memory().receive(next(self.store.pending()))[0])
        self.store.stage({"text": marker})
        self.store.close()
        key = self.root / "profile.key"
        db = self.root / "memory.sqlite3"
        for file in [self.root, key, db]:
            self.assertFalse(file.stat().st_mode & 0o077)
        data = db.read_bytes()
        for plain in [key.read_bytes(), marker.encode(), b"private-note-name"]:
            self.assertNotIn(plain, data)
        with closing(sqlite3.connect(db)) as raw, raw:
            self.assertEqual(raw.execute("PRAGMA user_version").fetchone(), (4,))
            raw.execute("UPDATE files SET data=(SELECT data FROM files WHERE rowid=2) WHERE rowid=1")
        with self.assertRaises(InvalidTag):
            self.open_profile().read("private-note-name")
        key.unlink()
        with self.assertRaises(FileNotFoundError):
            self.open_profile()
        self.assertFalse(key.exists())

    def test_reject_public_profile(self):
        self.root.chmod(0o755)
        with self.assertRaises(PermissionError):
            self.open_profile()
