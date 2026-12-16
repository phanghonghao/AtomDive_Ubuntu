"""Offline checks for the timed fixture and the playback index."""
import asyncio
import json
import unittest
from collections import Counter
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from compare import (ARMS, RATES, TIMED_ARMS, change_decider, check_duration, coverage,
                     deadline, replay_index, schedule, verify_trial)
import native_compare as native
from native_cua import NativeCUA


def example(kind, times, targets, clicks):
    events = []
    for step, (at, phase, cell, target) in enumerate(clicks, 1):
        ok = cell == target
        events.append(dict(ms=at, phase=phase, x=144 + 240 * (cell % 3), y=173 + 164 * (cell // 3),
                           step=step, hit=cell, target=target, ok=ok,
                           finished=not ok or kind != "relay" or step == len(targets)))
    return dict(run=1, case=0, repeat=0, hz=8, arm="atomdive", task=kind, status="success",
                ms=events[-1]["ms"], deadline_ms=deadline(kind, times), schedule=times, targets=targets,
                events=events, frames=[dict(ms=5, phase=-1, visible=-1, step=1)], requests=[], trace=[],
                actions=[], transitions=[], video_s=1, result_s=3)


class TimingTests(unittest.TestCase):
    def test_matched_schedule(self):
        order = {}
        cases = {}
        history = []
        for case, task, arm, hz, repeat in schedule(False, "dynamic"):
            self.assertNotIn(case, history[-5:])
            history.append(case)
            self.assertEqual(cases.setdefault(case, task), task)
            order.setdefault((case, hz, repeat), []).append(arm)
        self.assertEqual(len(cases), 30)
        for case in cases:
            for hz in RATES:
                self.assertCountEqual(order[case, hz, 0], TIMED_ARMS)
                self.assertEqual(order[case, hz, 0], order[case, hz, 1][::-1])
        for hz in RATES:
            self.assertEqual(Counter(order[i, hz, 0][0] for i in cases), dict.fromkeys(TIMED_ARMS, 10))
        self.assertEqual([a for _, _, a, _, _ in schedule(False, "static")][:4], [*ARMS, *reversed(ARMS)])

    def test_report_buttons(self):
        runs = list(schedule(False, "desktop"))
        self.assertEqual(len(runs), 72)
        self.assertEqual(len({tuple(task[2][0]) for _, task, *_ in runs}), 12)
        for task, schedule_ms, targets, time, phase, slot, target, status in (
            ("shift", [0, 225, 2500], [0, 1], 224, 0, 0, 0, "success"),
            ("shift", [0, 225, 2500], [0, 1], 225, 1, 0, 1, "stale"),
            ("shift", [0, 225, 2500], [0, 1], 225, 1, 1, 1, "success"),
            ("shift", [0, 225, 2500], [0, 1], 2500, 2, 1, -1, "stale"),
            ("ready", [290, 2790], [2], 289, -1, 2, -1, "premature"),
            ("ready", [290, 2790], [2], 290, 0, 2, 2, "success"),
            ("ready", [290, 2790], [2], 2790, 1, 2, -1, "stale"),
        ):
            r = example(task, schedule_ms, targets, [(time, phase, slot, target)])
            r.update(status=status)
            if task == "shift":
                r["frames"][0].update(phase=0, visible=0)
            r["events"][0].update(x=647, y=160 + 76 * slot)
            verify_trial(r)

    def test_change_overrides_only_replan(self):
        class Local:
            async def decide(self, questions, **kwargs):
                return [SimpleNamespace(name=q, probability=0.1, backend="local") for q in questions]

        answers = asyncio.run(change_decider(Local).decide(["needs_replan", "risk"], images=[]))
        self.assertEqual([(a.probability, a.backend) for a in answers], [(1.0, "change"), (0.1, "local")])

    def test_missing_probe_warns_but_still_requires_recording(self):
        with patch("compare.shutil.which", return_value=None), patch("sys.stderr") as stderr:
            check_duration(Path(__file__), 10)
            self.assertIn("skipped MP4 duration", stderr.write.call_args_list[0].args[0])
            with self.assertRaises(FileNotFoundError):
                check_duration(Path(__file__).with_suffix(".missing.mp4"), 10)

    def test_disappearing_signal(self):
        r = example("flash", [100, 500], [2], [(500, 1, 2, -1)])
        with self.assertRaises(ValueError):
            verify_trial(r)
        r["status"] = "stale"
        verify_trial(r)
        r = example("cue", [100, 500], [2], [(500, 1, 2, 2)])
        verify_trial(r)
        r["events"][0]["x"] = 145
        with self.assertRaises(ValueError):
            verify_trial(r)

    def test_move_and_relay(self):
        r = example("jump", [100, 325, 1450], [1, 2], [(325, 1, 1, 2)])
        r["status"] = "stale"
        verify_trial(r)
        r = example("relay", [100, 1200, 2300, 3400], [1, 2, 3],
                    [(200, 0, 1, 1), (1210, 1, 2, 2), (2600, 2, 3, 3)])
        verify_trial(r)
        r["events"].pop(1)
        r["events"][-1]["step"] = 2
        with self.assertRaises(ValueError):
            verify_trial(r)

    def test_capture_does_not_imply_planning_or_success(self):
        r = example("flash", [100, 500], [1], [(510, 1, 1, -1)])
        r.update(status="stale", requests=[dict(ms=10, frame=1)],
                 trace=[dict(ms=250, type="inference.done", status="cancelled")])
        r["frames"].append(dict(ms=125, phase=0, visible=1, step=1))
        verify_trial(r)
        index = replay_index(r)
        self.assertEqual(index["cancel"], [250])
        self.assertEqual(index["samples"][1], [125, 1])
        self.assertEqual(index["requests"], [[10, 1]])
        self.assertEqual(index["status"], "stale")

    def test_signal_coverage_uses_new_position_and_all_relay_stages(self):
        r = example("jump", [0, 200, 1350], [2, 4], [(450, 1, 2, 4)])
        r.update(arm="freefall", status="stale", frames=[dict(ms=5, phase=0, visible=2, step=1)],
                 requests=[dict(ms=10, frame=1)], actions=[dict(ms=448, frame=1, action="click 188 700")],
                 trace=[dict(ms=306, answers=[dict(name="needs_replan", probability=0.1)], type="decision")])
        self.assertEqual(coverage(r), (0, 0, 1))
        r["frames"].append(dict(ms=251, phase=1, visible=4, step=1))
        verify_trial(r)
        index = replay_index(r)
        self.assertEqual(index["coverage"], (1, 0, 1))
        self.assertEqual(index["replan"], [[306, 0.1]])
        self.assertEqual(index["proposals"], [[448, 1, "click"]])
        r["arm"] = "change"
        with self.assertRaises(ValueError):
            verify_trial(r)
        r.update(task="relay", targets=[2, 4, 1])
        r["frames"].extend([dict(visible=-1), dict(visible=1)])
        r["requests"].extend([dict(frame=1), dict(frame=3), dict(frame=4)])
        self.assertEqual(coverage(r), (3, 2, 3))


class NativeTests(unittest.TestCase):
    def test_balanced_native_order(self):
        trials = list(native.schedule(False))
        self.assertEqual(len(trials), 360)
        order = {}
        for i, (case, task, arm, repeat) in enumerate(trials):
            self.assertNotIn(task, [t for _, t, _, _ in trials[max(0, i - 5):i]])
            order.setdefault((task[0], case, repeat), []).append(arm)
        for (kind, case, repeat), pair in order.items():
            self.assertCountEqual(pair, native.ARMS)
            self.assertEqual(pair, order[kind, case, 1 - repeat][::-1])

    def test_mouse_up_requires_corresponding_decision(self):
        row = example("flash", [100, 900], [0], [(700, 0, 0, 0)])
        act = dict(type="click", x=188, y=361)
        row.update(arm="codex", hz=None, frames=[dict(ms=0, returned_ms=220)],
                   requests=[dict(ms=230, frame=1, returned_ms=560, response=json.dumps({"action": act}))],
                   engine=[{}], actions=[dict(ms=562, frame=1, action=act)],
                   trace=[dict(type="click", ms=562, x=144, y=173, returned_ms=1200, receipt_ms=1201)])
        native.verify_chain(row)
        self.assertEqual(replay_index(row)["returned"], [220])
        self.assertEqual(replay_index(row)["proposals"][0][2], "click (188, 361) / 1000")
        for key in ("actions", "events", "trace", "engine", "requests", "frames"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                native.verify_chain({**row, key: []})
        row["trace"][0]["ms"] = 710
        with self.assertRaises(ValueError):
            native.verify_chain(row)
        row["trace"][0]["ms"] = 562
        row["actions"][0]["action"]["x"] += 100
        with self.assertRaises(ValueError):
            native.verify_chain(row)

    def test_capture_can_outlast_signal(self):
        row = example("flash", [100, 500], [0], [(501, 1, 0, -1)])
        row.update(arm="dsh", hz=None, frames=[dict(ms=1, returned_ms=890)], events=[],
                   status="timeout", ms=900, engine=[])
        native.verify_chain(row)
        row["status"] = "success"
        with self.assertRaises(ValueError):
            native.verify_chain(row)

    def test_wait_and_done_are_different(self):
        row = example("flash", [100, 900], [0], [(700, 0, 0, 0)])
        wait, done = dict(type="wait", ms=300), dict(type="done", text="done")
        row.update(arm="dsh", hz=None, events=[], status="agent.done", ms=800, engine=[{}, {}],
                   frames=[dict(ms=1, returned_ms=100), dict(ms=520, returned_ms=621)],
                   requests=[dict(ms=102, frame=1, returned_ms=200, response=json.dumps({"action": wait})),
                             dict(ms=625, frame=2, returned_ms=790, response=json.dumps({"action": done}))],
                   actions=[dict(ms=210, frame=1, action=wait), dict(ms=798, frame=2, action=done)])
        native.verify_chain(row)
        self.assertEqual(replay_index(row)["proposals"][0][2], "wait 300 ms")
        row["frames"][1]["ms"] = 215
        with self.assertRaises(ValueError):
            native.verify_chain(row)
        row["frames"][1]["ms"] = 520
        row["actions"][1]["action"] = wait
        row["requests"][1]["response"] = json.dumps({"action": wait})
        with self.assertRaises(ValueError):
            native.verify_chain(row)

    def test_failed_capture_invalidates_prior_click(self):
        async def exercise():
            tool = NativeCUA("dsh")
            tool.granted, tool.scale = True, 2
            with patch.object(tool, "program", side_effect=RuntimeError("lost window")):
                with self.assertRaises(RuntimeError):
                    await tool.screenshot()
                with self.assertRaises(ValueError):
                    await tool.click(144, 173)
            await tool.close()
            self.assertFalse(tool.granted)
        asyncio.run(exercise())


if __name__ == "__main__":
    unittest.main()
