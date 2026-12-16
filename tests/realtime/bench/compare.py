"""Matched Qwen visual tasks. Only the dedicated Board.swift window accepts input."""
import argparse
import asyncio
import base64
import hashlib
import json
import random
import shutil
import statistics
import subprocess
import sys
import time
import zipfile
from bisect import bisect_right
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from io import BytesIO
from math import ceil
from pathlib import Path

MODEL = "Qwen4-35B-A3B"
PACK_SHA256 = "09bc931b1a7b8e2544fcc2b9d8c567f72e778fd4b4cbad0d7c21f7a74e3d07c0"
BASE = "http://127.0.0.1:8080/v1"
W, H = 768, 480
DISPLAY = {"id": "1", "bounds": [0, 0, W, H], "picture": [0, 0, W, H]}
META = {"generation": 1, "image_size": [W, H], "active_display": "1", "displays": [DISPLAY]}
DEADLINE = 8
ARMS = ("atomdive", "freefall")
TIMED_ARMS = ("atomdive", "change", "freefall")
LABELS = {"atomdive": "AtomDive", "change": "Freefall (p=1)", "freefall": "Freefall"}
KINDS = ("color", "label", "sequence", "triple")
DYNAMIC = ("flash", "jump", "cue", "relay")
DESKTOP = ("shift", "ready")
TASKS = {"static": KINDS, "dynamic": DYNAMIC, "desktop": DESKTOP}
RATES = (1, 4, 8)
DEFAULT = {"atomdive": 8, "freefall": 4, "change": 4}


def cases(seed):
    rng = random.Random(seed)
    labels = ["Inbox", "Outbox", "Drafts", "Archive", "Notes", "Calendar"]
    dates = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    rooms = ["Atlas", "Birch", "Cedar", "Delta", "Elm", "Forest"]
    tasks = []
    second, third = rng.sample(range(6), 6), rng.sample(range(6), 6)
    for i in range(6):
        tiles = [""] * 6
        tiles[i] = "red"
        tasks.append(("color", "Click the red tile.", [tiles], [i]))
        page = rng.sample(labels, 6)
        tasks.append(("label", f"Click the tile labeled {page[i]}.", [page], [i]))
        a, b = rng.sample(labels, 6), rng.sample(dates, 6)
        j, k = second[i], third[i]
        tasks.append(("sequence", f"Click {a[i]}, then on the next screen click {b[j]}.", [a, b], [i, j]))
        a, b, c = rng.sample(labels, 6), rng.sample(dates, 6), rng.sample(rooms, 6)
        goal = f"Click {a[i]}, then {b[j]}, then {c[k]}. Each click opens the next screen."
        tasks.append(("triple", goal, [a, b, c], [i, j, k]))
    rng.shuffle(tasks)
    return tasks


def signals():
    rng = random.Random(44)
    tasks = []
    for kind in DYNAMIC:
        order = rng.sample(range(6), 6)
        # Stratify onsets over an entire second, including the phase of 1 Hz capture.
        count = 12 if kind == "flash" else 6
        for i in range(count):
            start = round(80 + 1000 * (i + rng.uniform(.35, .65)) / count)
            a = order[i % 6]
            b, c = rng.sample([j for j in range(6) if j != a], 2)
            match kind:
                case "flash":
                    goal = "Wait for red. Click it once while it is visible."
                    targets, offsets = [a], [0, (400, 650, 900, 1250)[i % 4]]
                case "jump":
                    start = 0
                    goal = "Click red once. It may move. Only the current red tile counts."
                    targets, offsets = [a, b], [0, (155, 225, 295, 185, 255, 325)[i], 1350]
                case "cue":
                    goal = "Wait for red. Click its tile once, even if the color has faded."
                    targets, offsets = [a], [0, (160, 220, 300)[i % 3]]
                case "relay":
                    goal = "Wait for red. Click each of three flashes once, only while visible."
                    targets, offsets = [a, b, c], [0, 1100, 2200, 3300]
            tasks.append((kind, goal, [[""] * 6], targets, [start + t for t in offsets]))
    rng.shuffle(tasks)
    return tasks


def reports():
    rng = random.Random(45)
    names = ["Design review", "Lab results", "Sprint plan", "Budget notes", "Field report", "Team schedule"]
    tasks = []
    # Each report and each row is a target equally often. Each layout
    # differs even before the asynchronous UI change.
    for kind in DESKTOP:
        for i, name in enumerate(names):
            slot = i % 3
            files = rng.sample([n for n in names if n != name], 2)
            files.insert(slot, name)
            if kind == "shift":
                goal = f'Click Preview for "{name}". The file list may move.'
                targets, times = [slot, slot + 1], [0, (145, 185, 225, 265, 305, 345)[i], 2500]
            else:
                goal = f'Wait until "{name}" is ready, then click its Preview button.'
                onset = (290, 460, 630, 800, 970, 1140)[i]
                targets, times = [slot], [onset, onset + 2500]
            tasks.append((kind, goal, [files], targets, times))
    rng.shuffle(tasks)
    return tasks


def suite_for(row):
    if row["task"] in DESKTOP:
        return "desktop"
    return "dynamic" if row["task"] in DYNAMIC else "static"


def schedule(smoke, suite):
    if suite == "static":
        tasks, rates = [(*task, []) for task in cases(42) + cases(43)], (0,)
    elif suite == "desktop":
        tasks, rates = reports(), (8,)
    else:
        tasks, rates = signals(), RATES
    if smoke:
        tasks = [next(t for t in tasks if t[0] == kind) for kind in TASKS[suite]]
    for repeat in range(1 if smoke else 2):
        for sweep in range(len(rates)):
            for base in range(0, len(tasks), 6):
                block = list(enumerate(tasks[base:base+6], base))
                # Keep the two Freefall arms from handing each other the
                # identical image and prompt in the engine's warm slots.
                if suite != "static":
                    for phase in range(3) if not repeat else reversed(range(3)):
                        for i, task in block:
                            hz = rates[(i + sweep) % len(rates)]
                            yield i, task, TIMED_ARMS[(i + 2*sweep + phase) % 3], hz, repeat
                else:
                    for i, task in block:
                        for arm in ARMS if (i + repeat) % 2 == 0 else reversed(ARMS):
                            yield i, task, arm, 0, repeat


def deadline(kind, times):
    if not times:
        return DEADLINE * 1000
    # A late click is observable but cannot score, except on the memory task.
    return times[-1] + (1450 if kind == "cue" else 350)


class Board:
    def __init__(self, proc, pack_sha256):
        self.proc = proc
        self.pack_sha256 = pack_sha256
        self.images = {}
        self.lock = asyncio.Lock()

    async def read(self):
        return json.loads(await self.proc.stdout.readline())

    async def request(self, op, **data):
        async with self.lock:
            self.proc.stdin.write((json.dumps({"op": op, **data}) + "\n").encode())
            reply = asyncio.create_task(self.read())
            try:
                return await asyncio.shield(reply)
            except asyncio.CancelledError:
                # Never leave a JPEG or a click receipt for the next command.
                await reply
                raise

    async def reset(self, task, arm, run, case, hz, repeat):
        kind, goal, pages, goals, times = task
        self.hz = hz
        self.limit = deadline(kind, times)
        title = f"Run {run:03d}     /     {LABELS[arm]}     /     Qwen4-35B-A3B" if run else "Warm-up"
        if hz is None:
            title += f"     /     On demand     /     {kind.title()}"
        elif hz:
            title += f"     /     {hz} Hz     /     {kind.title()}"
        ack = await self.request("reset", pages=pages, goals=goals, goal=goal, run=title,
                                 board=f"Signal board     /     {case + 1:02d}", mode=kind, schedule=times)
        self.start = time.perf_counter()
        if not ack.get("ready"):
            raise RuntimeError("Unexpected board event")
        self.record = dict(task=kind, goal=goal, pages=pages, targets=goals,
                           case=case, repeat=repeat, hz=hz, schedule=times, deadline_ms=self.limit,
                           events=[], frames=[], actions=[], requests=[], trace=[], model=MODEL,
                           pack_sha256=self.pack_sha256, run=run, arm=arm)
        if ack["video_s"] > 0:
            self.record["video_s"] = round(ack["video_s"], 3)
        self.end = None

    def elapsed(self):
        return round((time.perf_counter() - self.start) * 1000, 2)

    async def image(self):
        reply = await self.request("frame")
        if reply.get("finished"):
            return None
        jpeg = base64.b64decode(reply.pop("jpeg"))
        digest = hashlib.sha256(jpeg).hexdigest()
        self.images[digest] = jpeg
        self.record["frames"].append(dict(**reply, sha256=digest))
        return jpeg

    @asynccontextmanager
    async def sampling(self, capture):
        async def periodic():
            tick = 1
            while self.end is None:
                await asyncio.sleep(max(0, self.start + tick / self.hz - time.perf_counter()))
                if self.end is not None:
                    break
                await capture()
                tick = max(tick + 1, int((time.perf_counter() - self.start) * self.hz) + 1)

        await capture()
        async with asyncio.TaskGroup() as group:
            ticker = group.create_task(periodic()) if self.hz else None
            try:
                yield
            finally:
                if ticker:
                    ticker.cancel()

    def finish(self, reason, ms=None):
        if self.end is None:
            self.end = self.elapsed() if ms is None else ms
            if self.end > self.limit:
                reason = "timeout"
            self.record.update(status=reason, ms=self.end)

    async def click(self, x, y):
        hit = await self.request("click", x=x, y=y)
        self.record["events"].append(hit)
        if hit["finished"]:
            self.finish(outcome(self.record, hit), hit["ms"])


def outcome(row, hit):
    if hit["ok"]:
        return "success"
    if row["schedule"]:
        if hit["phase"] < 0:
            return "premature"
        if hit["hit"] in row["targets"][:hit["phase"]]:
            return "stale"
    return "miss"


async def atomdive(board, ws):
    await ws.send_json({"type": "session.update", "session": {
        "instructions": board.record["goal"], "desktop_tools": True, "reasoning_effort": "none"}})

    async def frame():
        jpeg = await board.image()
        if not jpeg:
            return
        await ws.send_json({"type": "input_video_frame.context", "metadata": META,
                            "input_video_capture_ntp_ms": time.time_ns() // 1_000_000 + 2_208_988_800_000})
        await ws.send_bytes(jpeg)

    async with board.sampling(frame):
        await receive(board, ws, frame)


async def receive(board, ws, frame):
    pending = {}
    while board.end is None:
        event = await ws.receive_json()
        name = event["type"]
        if name == "inference.started":
            board.record["requests"].append(dict(ms=board.elapsed(), frame=event["frame_id"]))
        if name in ("inference.done", "action.ignored", "action.cancelled", "agent.waiting", "agent.say",
                    "action.acknowledged", "input_video_frame.accepted"):
            board.record["trace"].append(dict(ms=board.elapsed(), **{
                k: event[k] for k in ("type", "frame_id", "action_id", "status", "reason", "wait_ms",
                                      "finish", "reused", "prompt_tokens", "text") if k in event}))
        ident = event.get("action_id")
        if name in ("action.ignored", "action.cancelled"):
            pending.pop(ident, None)
        elif name == "action.created":
            pending[ident] = event["action"]
            board.record["actions"].append(dict(ms=board.elapsed(), action=event["action"],
                                                frame=event["frame_id"], action_id=ident))
            await ws.send_json({"type": "action.ack", "status": "started", "action_id": ident})
        elif name == "action.acknowledged" and event["status"] == "started" and ident in pending:
            act = pending.pop(ident)
            if act["type"] in ("inspect", "screenshot"):
                await ws.send_json({"type": "tool.result.submit", "call_id": ident,
                                    "output": "No accessibility tree. Use the screen image."})
                continue
            for step in act["steps"] if act["type"] == "seq" else [act]:
                if step["type"] == "move":
                    continue
                if (step["type"] not in ("click", "click_ex") or step.get("button", "left") != "left"
                        or step.get("count", 1) != 1 or step.get("modifiers")):
                    board.finish("not_click")
                    return
                await board.click(round(step["x"] * (W - 1) / 1000), round(step["y"] * (H - 1) / 1000))
                if board.end is not None:
                    return
            await ws.send_json({"type": "action.ack", "status": "completed", "action_id": ident})
        elif name == "action.acknowledged" and event["status"] == "completed" and not board.hz:
            await frame()
        elif name in ("error", "session.error", "input_video_frame.rejected"):
            raise RuntimeError(event)
        elif name == "agent.waiting" and not board.hz and (event.get("needs_refresh") or event.get("wait_ms")):
            await asyncio.sleep(event.get("wait_ms", 0) / 1000)
            await frame()
        elif name == "agent.done":
            board.finish(name)


def change_decider(local):
    # Use the native watcher and native executor. This arm changes only
    # the answer to the watcher's question, not the safety decisions.
    class OnChange(local):
        async def decide(self, questions, **kwargs):
            answers = await super().decide(questions, **kwargs)
            for answer in answers:
                if answer.name == "needs_replan":
                    answer.probability = 1.0
                    answer.backend = "change"
            return answers

    return OnChange()


async def freefall(board):
    from freefall.act.executor import Executor
    from freefall.act.quartz import DryRunBackend
    from freefall.brain import Brain, BrainConfig
    from freefall.capture.gate import ChangeGate
    from freefall.capture.ring import FrameRing
    from freefall.clock import SessionClock
    from freefall.decide.local import LocalDecider
    from freefall.providers.openai_compatible import OpenAICompatibleProvider
    from freefall.safety.gate import SafetyGate
    from freefall.safety.killswitch import KillSwitch
    from freefall.types import Frame
    from PIL import Image

    class MatchedProvider(OpenAICompatibleProvider):
        def payload(self, messages, images, max_tokens):
            board.record["requests"].append(dict(ms=board.elapsed(), frame=images[0].seq))
            return {**super().payload(messages, images, max_tokens), "temperature": 0}

    class Trace:
        def event(self, kind, **fields):
            if kind in ("decision", "decision_error", "interrupt", "turn_done", "rejected", "replan_skipped"):
                board.record["trace"].append(dict(ms=board.elapsed(), type=kind, **{
                    k: fields[k] for k in ("turn", "answers", "reason", "commands", "ttft_ms", "input_tokens",
                                           "frame_seq", "why")
                    if k in fields}))

    ring, clock, switch = FrameRing(), SessionClock(), KillSwitch()
    gate = ChangeGate()
    decider = change_decider(LocalDecider) if board.record["arm"] == "change" else LocalDecider()
    provider = MatchedProvider(MODEL, None, BASE, reasoning_effort="none")

    async def frame():
        t = clock.now()
        jpeg = await board.image()
        if not jpeg:
            return
        if not board.hz:
            # Static runs have no periodic heartbeat. Each requested page is
            # an explicit refresh, including small text-only transitions.
            ring.push(Frame(jpeg, W, H, t))
            return
        with Image.open(BytesIO(jpeg)) as image:
            keep, changed, score = gate.check(image, t)
        board.record["frames"][-1].update(kept=keep, changed=changed, diff=score)
        if keep:
            ring.push(Frame(jpeg, W, H, t, changed=changed, diff=score), seq=len(board.record["frames"]))
        else:
            ring.newest().meta["verified_t"] = t

    class Sink(Executor):
        async def execute(self, cmd, source):
            board.record["actions"].append(dict(ms=board.elapsed(), action=cmd.as_written, frame=source.seq))
            result = await super().execute(cmd, source)
            if result.error:
                board.finish("execution_error")
            if cmd.verb in ("say", "inspect", "done", "note", "task", "move"):
                return result
            if (cmd.verb not in ("click", "wait") or cmd.args.get("modifiers")
                    or cmd.args.get("count", 1) != 1 or cmd.args.get("button", "left") != "left"):
                board.finish("not_click")
            for event in result.events:
                if board.end is not None:
                    break
                if event.kind == "mouse_up" and event.button == "left":
                    await board.click(int(event.x), int(event.y))
                    if board.end is None and not board.hz:
                        await frame()
                elif event.kind not in ("mouse_move", "mouse_down", "sleep"):
                    board.finish("not_click")
            if board.end is not None:
                switch.trigger("board finished")
            return result

    # Keep Brain's feedback and replanning. Neither sink simulates OS hover delays.
    brain = Brain(provider=provider, decider=decider, ring=ring, clock=clock,
                  executor=Sink(DryRunBackend(), clock, switch, live=False), gate=SafetyGate(decider),
                  killswitch=switch, config=BrainConfig(coordinate_space="norm1000", max_tokens=768, dry_run=False),
                  telemetry=Trace(), printer=lambda _: None)
    async with board.sampling(frame):
        result = await brain.run(board.record["goal"])
    if result.status == "error" and board.end is None:
        raise RuntimeError(result.error)
    board.finish("early_" + result.status)


async def attempt(board, client, task, arm, run=0, case=0, hz=0, repeat=0):
    ws = None
    if arm == "atomdive":
        ws = await client.ws_connect(f"{BASE}/realtime?model={MODEL}")
        hello = await ws.receive_json()
        if hello["type"] != "session.created" or hello["session"]["model"] != MODEL:
            await ws.close()
            raise RuntimeError("Wrong Realtime server or model")
    await board.reset(task, arm, run, case, hz, repeat)
    board.record["utc"] = datetime.now(timezone.utc).isoformat()
    try:
        async with asyncio.timeout_at(asyncio.get_running_loop().time() + (board.limit - board.elapsed()) / 1000):
            if ws is not None:
                await atomdive(board, ws)
            else:
                await freefall(board)
    except TimeoutError:
        board.finish("timeout")
    finally:
        if ws is not None:
            await ws.close()
    text = f"{board.record['status'].upper()}    {board.record['ms']:.0f} ms"
    ack = await board.request("result", text=text)
    board.record["transitions"] = ack["transitions"]
    if ack["video_s"] > 0:
        board.record["result_s"] = round(ack["video_s"], 3)
    return board.record


def verify(rows, smoke, video=None):
    frames = {}
    last = 0
    engine_id = None
    suite = suite_for(rows[0])
    for n, (row, spec) in enumerate(zip(rows, schedule(smoke, suite), strict=True), 1):
        if row["pack_sha256"] != PACK_SHA256:
            raise ValueError(f"run {n}: expected the standard NVFP4 pack")
        case, task, arm, hz, repeat = spec
        actual = tuple(row[k] for k in ("task", "goal", "pages", "targets", "schedule"))
        if actual != task or (row["run"], row["case"], row["arm"], row["model"], row["hz"], row["repeat"]) != (
                n, case, arm, MODEL, hz, repeat):
            raise ValueError(f"run {n}: task, order or model mismatch")
        verify_trial(row)
        if not row["frames"]:
            raise ValueError(f"run {n}: no observation")
        if hz:
            path = "/v1/realtime" if arm == "atomdive" else "/v1/chat/completions"
            for request in row["engine"]:
                current = int(request["id"].removeprefix("r_"))
                if request["path"] != path or (engine_id is not None and current != engine_id + 1):
                    raise ValueError(f"run {n}: nonconsecutive or unrelated engine request")
                engine_id = current
        for frame in row["frames"]:
            state = frame["visible"] if hz else frame["step"]
            key = (case, frame["phase"] if suite == "desktop" else state)
            if frames.setdefault(key, frame["sha256"]) != frame["sha256"]:
                raise ValueError(f"run {n}: different input at {key}")
        if video:
            if row["video_s"] < last or (row["result_s"] - row["video_s"]) * 1000 < row["ms"] - 3:
                raise ValueError(f"run {n}: invalid video markers")
            last = row["result_s"]
    if video:
        check_duration(video, last)


def check_duration(video, last):
    if not video.is_file():
        raise FileNotFoundError(video)
    if not shutil.which("ffprobe"):
        print(f"Warning: ffprobe not found; skipped MP4 duration check for {video}.", file=sys.stderr)
        return
    duration = float(subprocess.check_output(["ffprobe", "-v", "error", "-show_entries", "format=duration",
                                              "-of", "csv=p=0", video]))
    if not last <= duration <= last + 2:
        raise ValueError(f"recording ends at {duration}s; last result at {last}s")


def verify_trial(row):
    task, times, targets = row["task"], row["schedule"], row["targets"]
    limit = deadline(task, times)
    events = row["events"]

    def check(ok):
        if not ok:
            raise ValueError(f"run {row['run']}: inconsistent timestamps, observations or verdict")

    def state(ms, step):
        phase = bisect_right(times, ms) - 1
        visible = targets[phase] if 0 <= phase < len(targets) and (task != "relay" or phase >= step) else -1
        return phase, visible

    check(row["deadline_ms"] == limit and row["ms"] >= 0)
    for entry in row["trace"]:
        check(entry["type"] != "decision_error")
        for answer in entry.get("answers", []):
            if answer["name"] == "needs_replan":
                check(answer["probability"] == (1.0 if row["arm"] == "change" else 0.1))
    for key in ("events", "frames", "requests", "actions", "transitions", "trace"):
        stamps = [v["ms"] for v in row[key]]
        check(stamps == sorted(stamps) and all(t >= 0 for t in stamps))
    for frame in row["frames"]:
        if row["hz"] is None:
            # Native tools report an interval, not the instant the OS took a screenshot.
            check(frame["ms"] <= frame["returned_ms"])
            continue
        step = sum(e["ms"] < frame["ms"] for e in events)
        check(frame["step"] == step + 1 and state(frame["ms"], step) == (frame["phase"], frame["visible"]))
    for item in row["requests"] + row["actions"]:
        check(1 <= item["frame"] <= len(row["frames"]))
        frame = row["frames"][item["frame"] - 1]
        check(frame.get("returned_ms", frame["ms"]) <= item["ms"] + 1)
    verdict = None
    for step, hit in enumerate(events):
        check(verdict is None and hit["step"] == step + 1)
        x, y = hit["x"], hit["y"]
        if task in DESKTOP:
            cell = next((i for i in range(4) if 570 <= x < 724 and 0 <= y - 138 - 76 * i < 44), -1)
        else:
            cell = next((i for i in range(6) if 0 <= x - 36 - 240 * (i % 3) < 216
                         and 0 <= y - 108 - 164 * (i // 3) < 130), -1)
        phase, target = state(hit["ms"], step)
        if not times or (task == "cue" and phase >= 0):
            target = targets[step]
        ok = cell >= 0 and cell == target and (task != "relay" or step == phase)
        finished = not ok or step + 1 == (len(targets) if not times or task == "relay" else 1)
        check((cell, phase, target, ok, finished) ==
              (hit["hit"], hit["phase"], hit["target"], hit["ok"], hit["finished"]))
        if finished:
            check(row["ms"] == hit["ms"])
            verdict = outcome(row, hit)
    if row["ms"] > limit or (row["ms"] == limit and verdict is None):
        verdict = "timeout"
    if verdict:
        check(row["status"] == verdict)
    else:
        check(row["status"] in ("not_click", "execution_error", "agent.done") or row["status"].startswith("early_"))


def stats(values):
    if not values:
        return "n/a"
    return f"median={statistics.median(values):.1f} p95={sorted(values)[ceil(.95*len(values))-1]:.1f}"


def coverage(row):
    # The starting tile reveals nothing about a jump. Every relay stage
    # has a distinct position, so one early frame cannot cover all three.
    required = set(row["targets"][1:] if row["task"] in ("jump", "shift") else row["targets"])
    samples = [f["visible"] for f in row["frames"]]
    planned = {samples[q["frame"] - 1] for q in row["requests"]}
    return len(required.intersection(samples)), len(required & planned), len(required)


def ack_intervals(row):
    # The final click ends scoring. Only earlier completions block another page.
    starts = {a["action_id"]: a["ms"] for a in row["actions"]}
    receipts = [t for t in row["trace"] if t["type"] == "action.acknowledged"]
    opened = [t["ms"] - starts[t["action_id"]] for t in receipts if t["status"] == "started"]
    closed = [t["ms"] for t in receipts if t["status"] == "completed"]
    if len(opened) != len(row["events"]) or len(closed) != len(row["events"]) - 1:
        return None  # A chain or a read-only tool is not one ack per click.
    return sum(opened) + sum(end - hit["ms"] for end, hit in zip(closed, row["events"]))


def replay_index(row):
    # Keep just the playback cues in the offline page. Raw timings and full
    # planner events stay in the downloadable, independently checked JSONL.
    result = {k: row[k] for k in ("run", "case", "repeat", "hz", "arm", "task", "status", "ms",
                                   "video_s", "result_s")}
    # A native tool return can be <1 ms before the next capture request.
    def stamp(event):
        return event["ms"] if row["hz"] is None else round(event["ms"])

    result["samples"] = [[stamp(f), f.get("visible")] for f in row["frames"]]
    result["requests"] = [[stamp(q), q["frame"]] for q in row["requests"]]
    result["signals"] = [[stamp(t), t["visible"]] for t in row["transitions"] if t["ms"] <= row["ms"]]
    result["clicks"] = [[stamp(e), e["x"], e["y"], e["ok"]] for e in row["events"]]
    if row["hz"] is None:
        result["returned"] = [f["returned_ms"] for f in row["frames"]]
        result["tool_returns"] = [t["returned_ms"] for t in row["trace"]]
        result["late"] = [q["returned_ms"] for q in row["requests"] if q["returned_ms"] >= row["deadline_ms"]]
    elif row["hz"]:
        result["coverage"] = coverage(row)
    elif row["arm"] == "atomdive" and row["status"] == "success":
        result["ack_ms"] = ack_intervals(row)
    def command(action):
        if isinstance(action, str):
            return action.split()[0]
        if row["hz"] is None:
            if action["type"] == "wait":
                return f"wait {action['ms']} ms"
            if action["type"] == "click":
                return f"click ({action['x']}, {action['y']}) / 1000"
        return action["type"]

    result["proposals"] = [[stamp(a), a["frame"], command(a["action"])] for a in row["actions"]]
    result["replan"] = [[round(t["ms"]), a["probability"]] for t in row["trace"]
                        for a in t.get("answers", []) if a["name"] == "needs_replan"]
    result["cancel"] = [round(t["ms"]) for t in row["trace"]
                        if t["type"] in ("action.cancelled", "interrupt") or t.get("status") == "cancelled"]
    if row["arm"] == "change":
        result["requestedAgain"] = bool(replan_counts([row])[1])
    return result


def replan_counts(group):
    signals = next_calls = 0
    for row in group:
        interrupts = [t["ms"] for t in row["trace"] if t["type"] == "interrupt" and t["reason"] == "needs_replan"]
        if interrupts:
            signals += 1
            next_calls += any(q["ms"] > interrupts[0] for q in row["requests"])
    return signals, next_calls


def paired_summary(group, comparator):
    # A median of paired differences need not equal the difference of medians.
    wins = {(r["case"], r["repeat"], r["arm"]): r["ms"] for r in group if r["status"] == "success"}
    pairs = [(rep, ms - wins[case, rep, comparator]) for (case, rep, arm), ms in wins.items()
             if arm == "atomdive" and (case, rep, comparator) in wins]
    deltas = [d for _, d in pairs]
    print(f"  AtomDive - {comparator} n={len(deltas)}", stats(deltas),
          f"faster={sum(d < 0 for d in deltas)} slower={sum(d > 0 for d in deltas)}")
    if not group[0]["hz"]:
        for repeat in sorted({r["repeat"] for r in group}):
            print(f"    pass {repeat + 1}:", stats([d for rep, d in pairs if rep == repeat]))


def summary(rows, smoke=False, video=None):
    verify(rows, smoke, video)
    suite = suite_for(rows[0])
    dynamic = suite != "static"
    if dynamic:
        reused = sum(bool(r["engine"] and r["engine"][0]["reused"]) for r in rows)
        mismatch = [r["run"] for r in rows if len(r["engine"]) != len(r["requests"])]
        print(f"{suite}: first request reuse in {reused}/{len(rows)}; planner/engine count mismatches: {mismatch}")
        for arm in TIMED_ARMS:
            group = [r for r in rows if r["arm"] == arm]
            later = [q for r in group for q in r["engine"][1:]]
            print(arm, f"success={sum(r['status'] == 'success' for r in group)}/{len(group)}",
                  f"one request={sum(len(r['requests']) == 1 for r in group)}",
                  f"later requests with reuse={sum(q['reused'] > 0 for q in later)}/{len(later)}")
            if arm == "change":
                fired, again = replan_counts(group)
                print(f"  trials interrupted={fired} requested again={again}")
    for rate in {"static": (0,), "desktop": (8,), "dynamic": ("default", *RATES)}[suite]:
        selected = [r for r in rows if r["hz"] == (DEFAULT[r["arm"]] if rate == "default" else rate)]
        comparator = "change" if dynamic else "freefall"
        wins_by_arm = {a: {(r["case"], r["repeat"]) for r in selected
                           if r["arm"] == a and r["status"] == "success"} for a in (TIMED_ARMS if dynamic else ARMS)}
        for task in ("all", *TASKS[suite]):
            subset = [r for r in selected if task in ("all", r["task"])]
            for arm in wins_by_arm:
                group = [r for r in subset if r["arm"] == arm]
                wins = [r for r in group if r["status"] == "success"]
                other = comparator if arm == "atomdive" else "atomdive"
                paired = [r for r in wins if (r["case"], r["repeat"]) in wins_by_arm[other]]
                both = [r["ms"] for r in paired]
                print(rate, arm, task, f"{len(wins)}/{len(group)}", stats([r["ms"] for r in wins]),
                      f"paired={len(both)}", stats(both), f"stale={sum(r['status'] == 'stale' for r in group)}")
                if not dynamic and arm == "atomdive":
                    waits = [ms for r in paired if (ms := ack_intervals(r)) is not None]
                    print(f"  ack intervals per paired task n={len(waits)}", stats(waits))
                if dynamic and arm == "change":
                    signals, next_calls = replan_counts(group)
                    print(f"  trials interrupted={signals} requested again={next_calls}")
                if dynamic and task != "all":
                    counts = [coverage(r) for r in group]
                    captured = sum(n == total for n, _, total in counts)
                    submitted = sum(n == total for _, n, total in counts)
                    onset = 1 if task in ("jump", "shift") else 0
                    print(f"  captured={captured} submitted={submitted} signal to first hit",
                          stats([r["events"][0]["ms"] - r["schedule"][onset] for r in wins
                                 if r["events"][0]["ms"] >= r["schedule"][onset]]))
            paired_summary(subset, comparator)


async def engine_log(client, last=None):
    # Poll outside the scored interval. Use only numeric timings and counts,
    # never console contents or a user's machine identifiers.
    async with client.get(BASE.removesuffix("/v1") + "/metrics") as reply:
        reply.raise_for_status()
        recent = (await reply.json())["requests"]
    if last is None:
        return recent[0]["id"], []
    boundary = next(i for i, r in enumerate(recent) if r["id"] == last)
    fields = ("id", "path", "prompt_tokens", "reused", "output_tokens", "prompt_ms", "ttft_s", "finish")
    return recent[0]["id"], [{k: req[k] for k in fields} for req in reversed(recent[:boundary])]


async def measure(args, board, client):
    for arm in TIMED_ARMS if args.suite != "static" else ARMS:
        r = await attempt(board, client, (*cases(0)[0], []), arm)
        print("warmup", arm, r["status"], r["ms"], flush=True)
    board.images.clear()
    if args.suite != "static":
        last, _ = await engine_log(client)
    rows = []
    with args.output.open("x") as out:
        if args.record:
            reply = await board.request("record", path=str(args.output.with_suffix(".mp4").resolve()))
            if not reply.get("recording"):
                raise RuntimeError(reply)
            await asyncio.sleep(0.5)
        try:
            for i, task, arm, hz, repeat in schedule(args.smoke, args.suite):
                row = await attempt(board, client, task, arm, len(rows) + 1, i, hz, repeat)
                rows.append(row)
                await asyncio.sleep(0.4)  # Let final cancellations settle and keep the verdict visible.
                if hz:
                    last, row["engine"] = await engine_log(client, last)
                print(json.dumps(row, separators=(",", ":")), file=out, flush=True)
                print(row["run"], arm, hz, row["task"], row["status"], round(row["ms"], 1), flush=True)
        finally:
            if args.record:
                reply = await board.request("stop")
                if not reply.get("recording"):
                    raise RuntimeError(reply)
    with zipfile.ZipFile(args.output.with_suffix(".zip"), "x") as archive:
        for digest, jpeg in board.images.items():
            archive.writestr(digest + ".jpg", jpeg)
    summary(rows, args.smoke, args.output.with_suffix(".mp4") if args.record else None)


async def run(args):
    if args.summary:
        index = []
        for path in args.summary:
            rows = [json.loads(line) for line in path.read_text().splitlines()]
            with zipfile.ZipFile(path.with_suffix(".zip")) as archive:
                expected = {f["sha256"] for row in rows for f in row["frames"]}
                for digest in expected:
                    if hashlib.sha256(archive.read(digest + ".jpg")).hexdigest() != digest:
                        raise ValueError(f"invalid JPEG {digest}")
            summary(rows, args.smoke, path.with_suffix(".mp4") if "video_s" in rows[0] else None)
            if args.index:
                index.extend(replay_index(row) for row in rows)
        if args.index:
            args.index.write_text("window.qwenTrials=" + json.dumps(index, separators=(",", ":")) + ";\n")
        return
    from aiohttp import ClientSession
    from freefall.providers import _http

    proc = await asyncio.create_subprocess_exec(args.board, stdin=asyncio.subprocess.PIPE,
                                                stdout=asyncio.subprocess.PIPE, limit=4 << 20)
    board = Board(proc, args.pack_sha256)
    try:
        if (await board.read())["pid"] != proc.pid:
            raise RuntimeError("Board did not start")
        async with ClientSession() as client:
            async with client.get(BASE + "/models") as reply:
                entries = (await reply.json())["data"]
                if not any(m["id"] == MODEL and m["status"]["value"] == "loaded"
                           and m["basalt"]["kv"] == "nvfp4" for m in entries):
                    raise RuntimeError("Expected loaded Qwen4 model with NVFP4 KV")
            await measure(args, board, client)
    finally:
        proc.stdin.close()
        await proc.wait()
        await _http.aclose_all()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--board", type=Path)
    parser.add_argument("--pack-sha256", help="SHA256 measured on the host for the loaded standard NVFP4 pack")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--summary", nargs="+", type=Path)
    parser.add_argument("--index", type=Path, help="export a browser playback index from verified recordings")
    parser.add_argument("--record", action="store_true", help="record the test window only, without audio")
    parser.add_argument("--smoke", action="store_true")
    suites = parser.add_mutually_exclusive_group()
    suites.add_argument("--dynamic", dest="suite", action="store_const", const="dynamic",
                        help="independently timed 1, 4 and 8 Hz signal trials")
    suites.add_argument("--desktop", dest="suite", action="store_const", const="desktop",
                        help="layout shift and async preview controls at 8 Hz")
    parser.set_defaults(suite="static")
    options = parser.parse_args()
    if not options.summary and not (options.board and options.output):
        parser.error("provide --board and --output, or --summary")
    if not options.summary and options.pack_sha256 != PACK_SHA256:
        parser.error("pass the measured --pack-sha256 of the standard Qwen4-35B-A3B-NVFP4.basalt")
    if options.index and (not options.summary or options.index.suffix != ".js"):
        parser.error("--index needs --summary and a .js destination")
    if options.output and (options.output.suffix != ".jsonl" or
                           any(options.output.with_suffix(s).exists() for s in [".mp4", ".zip", ".jsonl"])):
        parser.error("use a fresh .jsonl output stem")
    asyncio.run(run(options))
