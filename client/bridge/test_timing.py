"""Offline client timing checks: client/.venv/bin/python -B -m unittest client.bridge.test_timing"""

import unittest
from unittest.mock import patch

from . import timing
from .memory import STAGES, Memory


class TimingTests(unittest.TestCase):
    def setUp(self):
        self.now = self.wall = 0
        self.enterContext(patch.object(timing, "_ms", side_effect=lambda: self.now))
        self.enterContext(patch.object(timing.media, "ntp_ms", side_effect=lambda: 1_000 + self.now + self.wall))
        self.t = timing.Timing()
        self.t.submit(1, 993)

    def event(self, at, kind, **fields):
        self.now = at
        self.t.receive({"type": kind, "frame_id": 1, "input_video_capture_ntp_ms": 993, **fields})

    def test_reviewed_all_stages(self):
        self.now = 3
        self.t.sent(1)
        self.event(8, "input_video_frame.accepted")
        self.event(10, "computer.frame.telemetry", revision=2)
        self.event(15, "computer.inspect.started", revision=2)
        self.event(16, "inference.delta", revision=1, delta="stale")
        self.event(18, "inference.delta", delta="")
        self.event(20, "inference.delta", revision=2, delta="x")
        self.event(24, "inference.done", status="completed", timings={"predicted_per_token_ms": 3.125})
        self.event(25, "computer.commands", command_id="a", op="begin")
        self.event(26, "computer.commands", command_id="a", op="delta", delta="preview")
        self.event(30, "computer.safety.started", command_id="a")
        self.now = 130
        self.t.starting("a")
        self.event(135, "computer.safety.finished", command_id="a", approved=True)
        self.event(140, "computer.commands", command_id="a", op="ready")
        self.now = 155
        self.t.inject("a")
        self.now = 158
        self.wall = -100  # The wall clock changed during the task.
        report = self.t.finish("a")
        self.assertIsNone(self.t.finish("a"))
        self.assertEqual(report["type"], "telemetry.report")
        self.assertTrue(report["event_id"])
        record, = report["records"]
        self.assertEqual(record["type"], "command")
        self.assertEqual(record["observed_at_ntp_ms"], 1058)
        self.assertEqual(record["between_tokens_source"], "predicted_per_token_ms")
        self.assertEqual(record["timings"], {
            "inputPreparation": 7, "videoQueueToSend": 3, "sendToFirstToken": 17,
            "firstToken": 5, "betweenTokens": 3.125, "submitToAccepted": 8,
            "acceptedToReady": 22, "submitToReady": 30, "captureToReady": 37,
            "readyToStart": 100, "waitToInject": 25, "execution": 3,
        })
        memory = Memory()
        self.assertEqual(memory.receive(report), [])
        self.assertEqual(set(memory.telemetry), STAGES)

    def test_no_review_and_interleaved_frames(self):
        self.t.submit(2, 994)
        self.event(2, "input_video_frame.accepted", input_video_capture_ntp_ms=123)
        self.event(8, "inference.delta", delta="a")
        self.event(10, "inference.delta", delta="b")
        self.event(12, "inference.delta", frame_id=2, input_video_capture_ntp_ms=994, delta="other")
        self.event(17, "inference.delta", delta="c")
        self.event(19, "inference.done", timings=None)
        self.event(20, "computer.commands", op="ready", command_id="x")
        self.now = 21
        self.t.starting("x")
        self.now = 24
        self.t.inject("x")
        self.assertIsNone(self.t.finish("incorrect"))
        self.now = 27
        record, = self.t.finish("x")["records"]
        self.assertEqual(record["between_tokens_source"], "delta_gap_ms")
        self.assertEqual(record["timings"], {
            "inputPreparation": 7, "submitToReady": 20, "captureToReady": 27,
            "betweenTokens": 4.5, "readyToStart": 1, "waitToInject": 3, "execution": 3,
        })

    def test_incomplete_observations_not_invented(self):
        self.t.submit(1, 1001)  # Future capture, so no valid capture-relative durations.
        self.event(1, "inference.delta", input_video_capture_ntp_ms=1001, delta="x")
        self.event(2, "inference.done", input_video_capture_ntp_ms=1001,
                   timings={"predicted_per_token_ms": float("nan")})
        self.event(3, "computer.commands", op="ready", command_id="x", input_video_capture_ntp_ms=1001)
        self.now = 5
        self.t.inject("x")
        self.now = 6
        report = self.t.finish("x")
        self.assertEqual(report["records"][0]["timings"], {"submitToReady": 3, "execution": 1})

    def test_cancelled_stale_and_unexecuted_commands(self):
        for event in [
            {"type": "task.finish"}, {"type": "session.stopped"},
            {"type": "computer.commands", "op": "cancelled", "command_id": "x"},
            {"type": "computer.safety.finished", "approved": False, "command_id": "x"},
            {"type": "action.ignored", "action_id": "x"},
        ]:
            with self.subTest(event=event):
                self.t.submit(1, 993)
                self.event(1, "computer.safety.started", command_id="x")
                self.t.receive(event)
                self.t.inject("x")
                self.assertIsNone(self.t.finish("x"))
        self.t.submit(1, 993)
        self.event(2, "computer.safety.started", command_id="x")
        self.t.starting("x")
        self.assertIsNone(self.t.finish("x"))
        self.t.submit(1, 993)
        self.event(3, "computer.safety.started", command_id="x")
        for n in range(2, 162):
            self.t.submit(n, 993)
        self.assertEqual(len(self.t._frames), 160)
        self.t.inject("x")
        self.assertIsNone(self.t.finish("x"))
