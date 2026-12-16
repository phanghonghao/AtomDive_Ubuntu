"""Offline contract checks: python3 -m unittest client.bridge.test_memory"""

import base64
import json
import unittest

from .memory import (
    ATTACHMENT_LIMIT,
    BOOTSTRAP_LIMIT,
    MESSAGE_LIMIT,
    SNAPSHOT_LIMIT,
    STAGES,
    Memory,
    handles,
)


def packet(data=b"{}", **fields):
    return {"type": "memory.update.chunk", "id": "u1", "state_revision": 0,
            "index": 0, "count": 1, "data": base64.b64encode(data).decode("ascii"), **fields}


class MemoryTests(unittest.TestCase):
    def test_bootstrap(self):
        session = {"model": "demo", "state_revision": 2, "state_snapshot": {"state_revision": 2, "task": "test"}}
        memory = Memory.bootstrap(session)
        self.assertEqual(memory.state_revision, 2)
        self.assertEqual(json.loads(memory.snapshot), session["state_snapshot"])
        for invalid in [{"state_revision": True}, {"state_revision": -1}, {"state_snapshot": []},
                        {**session, "state_revision": 3}, {"state_snapshot": {"x": "x" * SNAPSHOT_LIMIT}},
                        {"state_snapshot": None, "other": "x" * BOOTSTRAP_LIMIT}]:
            with self.subTest(fields=list(invalid)), self.assertRaises((ValueError, TypeError)):
                Memory.bootstrap(invalid)

    def test_update_atomic_revision_and_scope(self):
        memory = Memory()
        old = packet(b'{"a":', count=2)
        self.assertTrue(handles(old))
        self.assertEqual(memory.receive(old), [])
        self.assertEqual(memory.snapshot, b"{}")
        self.assertEqual(memory.state_revision, 0)
        self.assertEqual(memory.receive(packet(b"1}", count=2, index=1)),
                         [{"type": "memory.update.ack", "state_revision": 1, "id": "u1"}])
        self.assertEqual(memory.snapshot, b'{"a":1}')
        for replay in [packet(), packet(b"[]", state_revision=1),
                       packet(b'{"state_revision":9}', state_revision=1),
                       packet(b'{"v":NaN}', state_revision=1)]:
            with self.assertRaises(ValueError):
                memory.receive(replay)
        self.assertEqual(memory.state_revision, 1)
        self.assertEqual(memory.snapshot, b'{"a":1}')
        self.assertEqual(Memory().state_revision, 0)
        memory.clear()
        self.assertEqual(memory.snapshot, b"{}")

    def test_noninterleaving_and_invalid_sequences(self):
        for fault in [{"index": 0}, {"index": 2}, {"index": True}, {"id": "other"}, {"count": 4},
                      {"state_revision": 1}, {"state_revision": False}, {"data": "!"}, {"data": ""},
                      {"type": "telemetry.report", "samples": [{"firstToken": 1}]}]:
            memory = Memory()
            memory.receive(packet(b'{"x":', count=3))
            with self.subTest(fault=fault), self.assertRaises(ValueError):
                memory.receive({**packet(b"1", count=3, index=1), **fault})
            with self.assertRaises(ValueError):
                memory.receive(packet(b"1", count=3, index=1))
            self.assertEqual(memory.state_revision, 0)
            memory.receive(packet())
            self.assertEqual(memory.state_revision, 1)

    def test_history_requires_request_and_drains_once(self):
        memory = Memory()
        event = packet(b'[{"message":"x"}]', type="memory.history.page", id="h1")
        with self.assertRaises(ValueError):
            memory.receive(event)
        self.assertEqual(memory.request("history", "h1"), {"type": "memory.history.request", "id": "h1"})
        with self.assertRaises(ValueError):
            memory.receive({**event, "id": "h2"})
        self.assertEqual(memory.receive(event)[0]["type"], "memory.history.ack")
        self.assertEqual(memory.take(), ("history", "h1", b'[{"message":"x"}]'))
        self.assertIsNone(memory.take())
        with self.assertRaises(ValueError):
            memory.receive(event)

    def test_attachment_limits(self):
        memory = Memory()
        self.assertEqual(memory.request("attachment", "img"), {"type": "memory.attachment.request", "id": "img"})
        with self.assertRaises(ValueError):
            memory.request("history", "history")

        def transfer(size):
            width = 45 << 10
            count = (size + width - 1) // width
            for index, offset in enumerate(range(0, size, width)):
                part = b"\xff" * min(size - offset, width)
                reply = memory.receive(packet(part, type="memory.attachment.chunk", id="img", index=index, count=count))
                if index + 1 < count:
                    self.assertEqual(reply, [])
            return reply

        with self.assertRaises(ValueError):
            transfer(ATTACHMENT_LIMIT + 1)
        self.assertIsNone(memory.take())
        self.assertEqual(transfer(ATTACHMENT_LIMIT)[0]["type"], "memory.attachment.ack")
        self.assertEqual(memory.take(), ("attachment", "img", b"\xff" * ATTACHMENT_LIMIT))

    def test_unavailable_aborts_only_matching_pull(self):
        memory = Memory()
        memory.request("attachment", "img")
        memory.receive(packet(b"x", type="memory.attachment.chunk", id="img", count=2))
        with self.assertRaises(ValueError):
            memory.unavailable("attachment", "other")
        memory.unavailable("attachment", "img")
        memory.request("history", "recent")
        self.assertIsNone(memory.take())
        memory.unavailable("history", "recent")
        memory.receive({"type": "telemetry.report", "records": [{"timings": {"firstToken": 2}}]})
        self.assertEqual(memory.telemetry["firstToken"], (1, 2.0))

    def test_packet_limit_and_base64(self):
        for invalid in [packet(b"x" * MESSAGE_LIMIT), packet(data=b"not JSON"),
                        packet(b"\xff"), packet(count=0), packet(count=True), packet(count=SNAPSHOT_LIMIT + 1)]:
            with self.assertRaises(ValueError):
                Memory().receive(invalid)

    def test_telemetry_batched_and_atomic(self):
        memory = Memory()
        report = {"type": "telemetry.report", "samples": [dict.fromkeys(STAGES, 1), {"firstToken": 4}]}
        self.assertTrue(handles(report))
        self.assertFalse(handles({"type": "input.text.append"}))
        self.assertEqual(memory.receive(report), [])
        self.assertEqual(len(memory.telemetry), 12)
        self.assertEqual(memory.telemetry["firstToken"], (2, 2.5))
        self.assertEqual(memory.telemetry["captureToReady"], (1, 1.0))
        for malformed in [{"text": "no"}, {"firstToken": -1}, {"firstToken": True}, {"firstToken": float("inf")}]:
            with self.assertRaises(ValueError):
                memory.receive({**report, "samples": [{"firstToken": 100}, malformed]})
        self.assertEqual(memory.telemetry["firstToken"], (2, 2.5))
        memory.clear()
        self.assertFalse(memory.telemetry)
