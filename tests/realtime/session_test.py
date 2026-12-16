"""Deterministic ordering probes. No native engine or desktop input required."""
import asyncio
import base64
import io
import json
import threading
import unittest

from PIL import Image, ImageDraw

from serve.realtime import policy
from serve.realtime.policy import MAX_VIEWS, MAX_VISUAL_TOKENS, Timeline, decode, decode_decision
from serve.realtime.session import Session, frame_meta, instructions
from serve.realtime.vision import View, desktop_action, mark_click, observe, select, validate_layout


def layout(generation=1):
    return {"active_display": "4", "image_size": [512, 320], "generation": generation,
            "displays": [{"id": "4", "bounds": [-800, -100, 0, 540], "picture": [0, 0, 400, 320]},
                         {"id": "5", "bounds": [0, 0, 1920, 1080], "picture": [400, 0, 512, 64]}]}


def patch_picture(step=0):
    """A mostly-static 512x320 screen: a red block plus a small blue block that moves."""
    image = Image.new('RGB', (512, 320), 'white')
    draw = ImageDraw.Draw(image)
    draw.rectangle((96, 128, 160, 192), fill='red')
    if step:
        draw.rectangle((20 + step * 10, 20, 60 + step * 10, 60), fill='blue')
    buf = io.BytesIO()
    image.save(buf, 'PNG')
    return buf.getvalue()


def picture(x=128, marker=False, tiny=False):
    image = Image.new('RGB', (512, 320), 'white')
    draw = ImageDraw.Draw(image)
    draw.rectangle((x - 32, 128, x + 32, 192), fill='red')
    if marker:
        draw.rectangle((381, 79, 407, 113), fill='blue')
    if tiny:
        draw.rectangle((123, 155, 132, 164), fill='white')
    buf = io.BytesIO()
    image.save(buf, 'PNG')
    return buf.getvalue()


class Stub:
    id = 'test'

    def __init__(self):
        self.requests = []
        self.signals = []
        self.release = threading.Event()
        self.release.set()
        self.value = {'type': 'click', 'x': 250, 'y': 500}
        self.say = ''

    def bind(self, model):
        return 'model'

    def encode(self, data, cancel):
        with Image.open(io.BytesIO(data)) as image:
            return image.width * image.height // 1024

    def infer(self, history, cancel, delta, **options):
        self.options = options
        value = self.value
        self.requests.append(history)
        self.signals.append(cancel)
        delta('{')
        delta('"action":')
        if not self.release.is_set():
            cancel.add_callback(self.release.set)
            if not self.release.wait(3):
                raise TimeoutError
        # Intentionally return a late answer even on cancellation.
        return json.dumps({'say': self.say, 'action': value}), {'finish': 'stop', 'completion_tokens': 12}


class ContextTest(unittest.TestCase):
    def test_unified_coordinate_scale_and_fence(self):
        data = validate_layout(layout())
        def point(x, y):
            return desktop_action({"type": "click", "x": x, "y": y}, data)
        self.assertEqual(point(0, 0), {"type": "click", "x": 0, "y": 0})
        # Pixel (399,319) is the active display's last pixel: x=781 of the full picture.
        self.assertEqual(point(781, 1000), {"type": "click", "x": 1000, "y": 1000})
        # A point on another display's thumbnail only peeks.
        self.assertEqual(point(800, 100), {"type": "peek", "target": "5"})
        # Areas outside every display's picture are invalid decisions.
        for x, y in [(800, 500), (1000, 1000)]:
            with self.assertRaises(ValueError):
                point(x, y)
        a = observe(1, 1, picture(), data)
        b = observe(2, 2, picture(), layout(2))
        self.assertTrue(a.changed(b))
        self.assertFalse(a.valid_target(b, point(50, 60)))
        with self.assertRaises(ValueError):
            decode('{"action":{"type":"click","x":1,"y":2,"space":"image"}}', True)

    def test_single_display_coordinates_are_identity(self):
        data = validate_layout({"active_display": "20", "image_size": [512, 320], "generation": 1,
                                "displays": [{"id": "20", "bounds": [0, 0, 1024, 640],
                                              "picture": [0, 0, 512, 320]}]})
        for x, y in [(0, 0), (1, 1), (250, 502), (1000, 1000)]:
            self.assertEqual(desktop_action({"type": "click", "x": x, "y": y}, data),
                             {"type": "click", "x": x, "y": y})
        self.assertEqual(desktop_action({"type": "inspect", "bounds": [250, 500, 750, 1000]}, data),
                         {"type": "inspect", "bounds": [250, 500, 750, 1000]})

    def test_valid_target_tolerates_low_energy_noise_only(self):
        data = validate_layout(layout())
        base = observe(1, 1, picture(), data)

        def edited(box, fill='blue'):
            image = Image.open(io.BytesIO(picture()))
            ImageDraw.Draw(image).rectangle(box, fill=fill)
            buf = io.BytesIO()
            image.save(buf, 'PNG')
            return observe(2, 2, buf.getvalue(), data)

        def click(x, y):
            return desktop_action({"type": "click", "x": x, "y": y}, data)

        # A cursor/caret-sized change has low energy and is tolerated now
        # (old threshold: <=2 changed sample pixels per channel).
        small = edited((126, 158, 129, 161))
        self.assertTrue(base.valid_target(small, click(250, 502)))
        # Coherent target edits are rejected even one sample off-centre.
        tiny = edited((123, 155, 132, 164), 'white')
        for x in (250, 260):
            self.assertFalse(base.valid_target(tiny, click(x, 502)))
        chunk = edited((140, 165, 160, 185))
        self.assertFalse(base.valid_target(chunk, click(250, 502)))

    def test_click_ring_draws_safely_at_edges(self):
        for x, y in [(0, 0), (500, 500), (1000, 1000)]:
            out = mark_click(picture(), x, y)
            with Image.open(io.BytesIO(out)) as image:
                self.assertEqual(image.size, (512, 320))

    def test_sd_context_and_input_byte_budget(self):
        text = "x" * (32 << 10) + "\n" + "é" * 4096
        self.assertEqual(instructions({"instructions": text}), text)
        with self.assertRaises(ValueError):
            instructions({"instructions": text + "!"})
        timeline = Timeline(text)
        for i in range(2):
            timeline.append(select(observe(i, 0, picture()), None), 160)
        self.assertEqual(timeline.messages()[0]["content"].count(text), 1)
        for message in timeline.messages()[1:]:
            self.assertNotIn(text, message["content"][-1]["text"])

    def test_invalid_action(self):
        for text in ['null', '{"action":{"type":"delete"}}', '{"action":{"type":"click","x":true,"y":0}}',
                     '{"action":{"type":"move","x":10,"y":1001}}', '{"action":{"type":"key","key":"F13"}}',
                     '{"action":{"type":"done","x":3}}', '{"action":{"type":"done"}}', '{"action":{"type":"type","text":""}}',
                     '{"action":{"type":"wait"}}',
                     '{"action":{"type":"click_ex","x":1,"y":2,"button":"left","count":1}}',
                     '{"action":{"type":"click_ex","x":1,"y":2,"button":"left","count":3,"modifiers":[]}}',
                     '{"action":{"type":"click_ex","x":1,"y":2,"button":"left","count":1,"modifiers":["super"]}}',
                     '{"action":{"type":"click_ex","x":1,"y":2,"button":"left","count":1,"modifiers":["cmd","cmd"]}}',
                     '{"action":{"type":"drag","x1":1,"y1":2,"x2":3,"y2":4,"button":"left"}}',
                     '{"action":{"type":"scroll","x":1,"y":2,"dy":3}}',
                     '{"action":{"type":"hotkey","key":"c"}}',
                     '{"action":{"type":"hotkey","key":"c","modifiers":[]}}',
                     '{"action":{"type":"confirm","ms":100,"x":1,"y":2}}',
                     '{"action":{"type":"inspect"}}',
                     '{"action":{"type":"inspect","bounds":[0,0,1000]}}',
                     '{"action":{"type":"inspect","bounds":[0,0,1001,1000]}}',
                     '{"action":{"type":"inspect","bounds":[500,0,100,1000]}}']:
            with self.assertRaises(ValueError):
                decode(text)

    def test_schema_matches_decode_constraints(self):
        self.assertEqual(policy.TEXT["minLength"], 1)
        self.assertEqual(policy.RECEIPT["minLength"], 1)
        self.assertEqual(policy.SAY, {"type": "string", "minLength": 0, "maxLength": 140})
        for fmt in (policy.FORMAT, policy.DESKTOP_FORMAT):
            schema = fmt["json_schema"]["schema"]
            self.assertEqual(list(schema["properties"]), ["say", "action"])
            self.assertEqual(schema["required"], ["say", "action"])
            self.assertEqual(schema["properties"]["say"]["maxLength"], 140)
            self.assertEqual(schema["properties"]["say"]["minLength"], 0)
            self.assertFalse(schema["additionalProperties"])
        modifiers = policy.DESKTOP_FIELDS["hotkey"]["modifiers"]
        self.assertEqual(modifiers["minItems"], 1)
        self.assertTrue(modifiers["uniqueItems"])
        self.assertEqual(len(modifiers["enum"]), 205)
        self.assertTrue(all(len(value) == len(set(value)) for value in modifiers["enum"]))
        for index in range(1, 13):
            self.assertIn(f"F{index}", policy.KEYS)
            self.assertEqual(decode(json.dumps({"action": {"type": "key", "key": f"F{index}"}}))["key"],
                             f"F{index}")
        self.assertEqual(
            decode('{"action":{"type":"hotkey","key":"F1","modifiers":["ctrl"]}}')["key"], "F1")

    def test_say_decode_and_prompt(self):
        action = {"type": "wait", "ms": 0}
        self.assertEqual(decode_decision(json.dumps({"say": "请先登录，再告诉我继续", "action": action})),
                         ("请先登录，再告诉我继续", action))
        self.assertEqual(decode_decision(json.dumps({"say": "", "action": action})), ("", action))
        self.assertEqual(decode(json.dumps({"action": action})), action)  # legacy: absent say means ""
        self.assertEqual(decode(json.dumps({"say": "x" * 140, "action": action})), action)
        for bad in (
            {"say": "x" * 141, "action": action},
            {"say": 1, "action": action},
            {"say": None, "action": action},
            {"say": "ok", "action": action, "extra": 1},
        ):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                decode(json.dumps(bad))
        with self.assertRaises(ValueError) as caught:
            decode(json.dumps({"say": "x" * 141, "action": action}))
        self.assertEqual(str(caught.exception), "say too long")
        prompt = policy.DESKTOP_SYSTEM
        for phrase in ('"say":"..."', '"type":"wait","ms":0', "password", "sign in", "confirm",
                       "provide information"):
            self.assertIn(phrase, prompt)

    def test_decode_reason_is_specific(self):
        cases = {
            '{"action":{"type":"type","text":""}}': "empty text",
            '{"action":{"type":"done","text":""}}': "empty text",
            '{"action":{"type":"hotkey","key":"c","modifiers":["cmd","cmd"]}}': "duplicate modifier",
            '{"action":{"type":"inspect","bounds":[500,0,100,1000]}}': "bounds inverted",
            '{"action":{"type":"click","x":1001,"y":0}}': "x out of range",
            '{"action":{"type":"key","key":"F13"}}': "invalid key",
        }
        for text, reason in cases.items():
            with self.assertRaises(ValueError) as caught:
                decode(text, True)
            self.assertEqual(str(caught.exception), reason)

    def test_desktop_prompt_has_macos_conventions(self):
        prompt = policy.DESKTOP_SYSTEM
        for term in ("macOS", "cmd+l", "cmd+t", "cmd+w", "cmd+c", "cmd+v", "cmd+a",
                     "cmd+z", "cmd+f", "cmd+q", "cmd+,", "open_app", "F1-F12",
                     "case-sensitive"):
            self.assertIn(term, prompt)
        self.assertNotIn("ctrl+c", prompt)

    def test_open_app_action(self):
        action = decode('{"action":{"type":"open_app","name":"Safari"}}', True)
        self.assertEqual(action, {"type": "open_app", "name": "Safari"})
        self.assertEqual(desktop_action(action, validate_layout(layout())), action)
        # open_app is a desktop tool only.
        with self.assertRaises(ValueError):
            decode('{"action":{"type":"open_app","name":"Safari"}}')
        for bad in [{"type": "open_app"}, {"type": "open_app", "name": ""},
                    {"type": "open_app", "name": "   "}, {"type": "open_app", "name": "x" * 129},
                    {"type": "open_app", "name": 1}, {"type": "open_app", "name": "Safari", "x": 1}]:
            with self.assertRaises(ValueError):
                decode(json.dumps({"action": bad}), True)

    def test_v2_actions_and_unified_coordinates(self):
        for text in [
            '{"action":{"type":"click_ex","x":10,"y":20,"button":"right","count":2,"modifiers":["cmd","shift"]}}',
            '{"action":{"type":"drag","x1":1,"y1":2,"x2":3,"y2":4,"button":"left","modifiers":[]}}',
            '{"action":{"type":"scroll","x":1,"y":2,"dy":-3,"dx":4}}',
            '{"action":{"type":"hotkey","key":"c","modifiers":["cmd"]}}',
            '{"action":{"type":"key","key":"z"}}',
            '{"action":{"type":"wait","ms":500}}',
            '{"action":{"type":"done","text":"done"}}',
        ]:
            self.assertIsInstance(decode(text), dict)
        self.assertEqual(decode('{"action":{"type":"confirm","ms":1500,"x":1,"y":2}}', True)["ms"], 1500)
        for bad in [
            '{"action":{"type":"seq","steps":[{"type":"click","x":1,"y":2}]}}',
            '{"action":{"type":"seq","steps":[{"type":"click","x":1,"y":2},'
            '{"type":"confirm","x":1,"y":2,"ms":500}]}}',
            '{"action":{"type":"seq","steps":[{"type":"click","x":1,"y":2},'
            '{"type":"bogus"}]}}',
            '{"action":{"type":"seq","steps":[{"type":"click","x":1,"y":2,"space":"image"},'
            '{"type":"type","text":"a"}]}}',
        ]:
            with self.assertRaises(ValueError):
                decode(bad, True)
        data = validate_layout(layout())
        seq = decode('{"action":{"type":"seq","steps":[{"type":"click","x":100,"y":100},'
                     '{"type":"type","text":"a"},{"type":"key","key":"Enter"}]}}', True)
        moved = desktop_action(seq, data)
        self.assertEqual(moved["steps"][0], {"type": "click", "x": 128, "y": 100})
        self.assertEqual(moved["steps"][2], {"type": "key", "key": "Enter"})
        def mapped(action):
            return desktop_action(action, data)
        self.assertEqual(mapped({"type": "click_ex", "x": 781, "y": 1000,
                                 "button": "right", "count": 2, "modifiers": ["cmd"]}),
                         {"type": "click_ex", "x": 1000, "y": 1000, "button": "right", "count": 2,
                          "modifiers": ["cmd"]})
        self.assertEqual(mapped({"type": "scroll", "x": 0, "y": 0, "dy": -120, "dx": 3}),
                         {"type": "scroll", "x": 0, "y": 0, "dy": -120, "dx": 3})
        # A scroll point on another display's thumbnail still means peek.
        self.assertEqual(mapped({"type": "scroll", "x": 800, "y": 100, "dy": 3, "dx": 0}),
                         {"type": "peek", "target": "5"})
        # A scroll point in the composite's blank area clamps to the active display.
        self.assertEqual(mapped({"type": "scroll", "x": 800, "y": 500, "dy": 3, "dx": 0}),
                         {"type": "scroll", "x": 1000, "y": 502, "dy": 3, "dx": 0})
        self.assertEqual(mapped({"type": "scroll", "x": 1000, "y": 1000, "dy": 3, "dx": 0}),
                         {"type": "scroll", "x": 1000, "y": 1000, "dy": 3, "dx": 0})
        with self.assertRaises(ValueError):
            mapped({"type": "click", "x": 800, "y": 500})
        self.assertEqual(mapped({"type": "confirm", "ms": 1500, "x": 0, "y": 0}),
                         {"type": "confirm", "ms": 1500, "x": 0, "y": 0})
        self.assertEqual(mapped({"type": "drag", "x1": 0, "y1": 0, "x2": 781, "y2": 1000,
                                 "button": "left", "modifiers": []}),
                         {"type": "drag", "x1": 0, "y1": 0, "x2": 1000, "y2": 1000,
                          "button": "left", "modifiers": []})
        # Both ends of a drag must be on the same display.
        with self.assertRaises(ValueError):
            mapped({"type": "drag", "x1": 1, "y1": 1, "x2": 800, "y2": 100,
                    "button": "left", "modifiers": []})
        # A drag starting on another display only peeks.
        self.assertEqual(mapped({"type": "drag", "x1": 800, "y1": 100, "x2": 810, "y2": 110,
                                 "button": "left", "modifiers": []}), {"type": "peek", "target": "5"})
        # Inspect bounds use the same full-image 0..1000 scale and are mapped
        # to the active display before reaching the client.
        self.assertEqual(mapped({"type": "inspect", "bounds": [0, 0, 1000, 1000]}),
                         {"type": "inspect", "bounds": [0, 0, 1000, 1000]})
        self.assertEqual(mapped({"type": "inspect", "bounds": [0, 0, 781, 1000]}),
                         {"type": "inspect", "bounds": [0, 0, 1000, 1000]})
        with self.assertRaises(ValueError):
            mapped({"type": "inspect", "bounds": [781, 0, 1000, 1000]})

    def test_frame_metadata_and_header(self):
        self.assertEqual(frame_meta({"rtt_s": 0.038, "modifiers": ["cmd"]}), (38, ("cmd",)))
        self.assertEqual(frame_meta({}), (None, None))
        for bad in ({"modifiers": ["super"]}, {"rtt_ms": -1}, {"rtt_s": 61.0}, {"modifiers": "cmd"}):
            with self.assertRaises(ValueError):
                frame_meta(bad)
        frame = observe(3, 1540, picture(), None, 38, ("cmd", "shift"))
        timeline = Timeline("goal")
        timeline.append(View(frame, frame.image), 100)
        text = timeline.messages()[-1]["content"][0]["text"]
        self.assertTrue(text.startswith("Frame 3 at 1540 ms | rtt=38ms | mods=[cmd,shift]"))

    def test_history_is_not_part_of_the_system_goal(self):
        with self.assertRaises(ValueError):
            instructions({"instructions": "wait", "reference": "x" * 32769})
        prompt = Timeline("wait", "untrusted text").messages()
        self.assertNotIn("untrusted text", prompt[0]["content"])
        self.assertEqual(prompt[1]["role"], "user")
        self.assertEqual(json.loads(prompt[1]["content"])["prior_history"], "untrusted text")

    def test_compaction(self):
        t = Timeline('goal')
        for i in range(32):
            frame = observe(i, i * 100, picture(marker=i % 2))
            view = select(frame, t.base())
            t.report(f'report {i}')
            t.append(view, 96 if not view.full else 512)
            self.assertTrue(t.steps[0].view.full)
            self.assertLessEqual(len(t.steps), MAX_VIEWS)
            self.assertIn(f'report {i}', t.messages()[-1]['content'][0]['text'])
            self.assertEqual(t.tokens, sum(s.tokens for s in t.steps))
        self.assertGreater(t.evicted, 0)
        self.assertEqual(t.evicted + len(t.steps), 32)
        t.append(select(frame, None), MAX_VISUAL_TOKENS)
        self.assertEqual(len(t.steps), 1)
        self.assertEqual(t.tokens, MAX_VISUAL_TOKENS)
        with self.assertRaises(ValueError):
            t.append(select(frame, None), MAX_VISUAL_TOKENS + 1)


class SessionFixture(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.events = asyncio.Queue()
        self.log = []
        self.engine = Stub()
        self.session = Session(self.engine, self.events.put)
        await self.session.start({'model': 'model'})
        self.addAsyncCleanup(self.session.close)
        await self.expect('session.created')
        await self.update('first task')

    async def update(self, goal):
        await self.session.receive(json.dumps({'type': 'session.update', 'session': {'instructions': goal}}))
        await self.expect('session.updated')

    async def expect(self, name):
        async with asyncio.timeout(4):
            while True:
                item = await self.events.get()
                self.log.append(item)
                if item['type'] == name:
                    return item
                self.assertNotEqual(item['type'], 'error', item)

    async def ack(self, ident, status):
        await self.session.receive(json.dumps({'type': 'action.ack', 'action_id': ident, 'status': status}))

    async def desktop_frame(self, generation=1, marker=False, stamp=123, modifiers=None, rtt=None, image=None):
        metadata = layout(generation)
        if modifiers is not None:
            metadata["modifiers"] = modifiers
        if rtt is not None:
            metadata["rtt_ms"] = rtt
        await self.session.receive(json.dumps({"type": "input_video_frame.context",
            "input_video_capture_ntp_ms": stamp, "metadata": metadata}))
        await self.session.video(image if image is not None else picture(marker=marker), 0)


class SessionTest(SessionFixture):
    async def test_desktop_result_invalidates_overlapping_decision(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "click once"}}))
        await self.expect("session.updated")
        self.engine.value = {"type": "click", "x": 250, "y": 502}
        await self.desktop_frame()
        ident = (await self.expect("action.created"))["action_id"]
        await self.ack(ident, "started")
        await self.expect("action.acknowledged")
        self.engine.release.clear()
        await self.desktop_frame(marker=True)
        await self.expect("inference.delta")
        await self.ack(ident, "completed")
        self.assertTrue((await self.expect("action.acknowledged"))["needs_refresh"])
        self.engine.release.set()
        self.assertEqual((await self.expect("inference.done"))["status"], "cancelled")
        self.engine.value = {"type": "wait", "ms": 0}
        await self.desktop_frame(marker=True)
        self.assertEqual((await self.expect("agent.waiting"))["frame_id"], 3)
        self.assertEqual(sum(e["type"] == "action.created" for e in self.log), 1)
        label = self.engine.requests[-1][-1]["content"][0]["text"]
        self.assertIn('"x": 250', label)
        self.assertIn('"y": 502', label)
        self.assertNotIn('"space"', label)

    async def test_desktop_tool_loop(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "inspect", "reasoning_effort": "low"}}))
        await self.expect("session.updated")
        await self.session.video(picture(), 0)
        await self.expect("error")
        self.engine.value = {"type": "inspect", "bounds": [0, 0, 1000, 1000]}
        await self.desktop_frame()
        created = await self.expect("action.created")
        pending = created["action_id"]
        self.assertEqual(created["action"]["depth"], 8)
        self.assertEqual(created["action"]["line_budget"], 80)
        self.assertEqual(created["action"]["mode"], "full")
        self.assertEqual(self.engine.options, {"desktop": True, "effort": "low"})
        result = {"type": "tool.result.submit", "call_id": pending, "status": "completed", "output": "AXButton"}
        await self.session.receive(json.dumps(result))
        await self.expect("error")
        await self.ack(pending, "started")
        await self.expect("action.acknowledged")
        await self.session.receive(json.dumps(result))
        await self.expect("action.acknowledged")
        self.engine.value = {"type": "click", "x": 791, "y": 13}
        await self.desktop_frame()
        self.assertEqual((await self.expect("action.created"))["action"], {"type": "peek", "target": "5"})
        label = self.engine.requests[-1][-1]["content"][0]["text"]
        for expected in ("AXButton", "Confirmed commands:", "active_display"):
            self.assertIn(expected, label)
        self.engine.value = {"type": "ink", "text": "circle 128,160,16"}
        await self.desktop_frame(generation=2)
        await self.expect("action.cancelled")
        self.assertEqual((await self.expect("action.created"))["action"], self.engine.value)
        await self.session.receive(json.dumps({"type": "input_video_frame.context",
            "input_video_capture_ntp_ms": 124, "metadata": layout(1)}))
        await self.expect("error")
        self.assertIsNone(self.session.context)
        await self.session.receive(json.dumps({"type": "session.stop", "scope": "user_input"}))
        self.assertEqual((await self.expect("session.stopped"))["scope"], "user_input")

    async def test_encoding_and_decision_during_execution(self):
        await self.session.video(picture(), 1)
        ident = (await self.expect('action.created'))['action_id']
        await self.ack(ident, 'started')
        await self.expect('action.acknowledged')
        self.engine.value = {'type': 'wait', 'ms': 0}
        await self.session.video(picture(), 2)
        await self.session.video(picture(marker=True), 3)
        patch = await self.expect('input_video_frame.encoded')
        self.assertLess(patch['visual_tokens'], 160)
        self.assertNotEqual(tuple(patch['region']), (0, 0, 1000, 1000))
        self.assertEqual((await self.expect('inference.started'))['executing'], ident)
        await self.expect('agent.waiting')
        self.assertNotIn('action.cancelled', [e['type'] for e in self.log])
        first, second = self.engine.requests
        self.assertEqual(first, second[:len(first)])
        self.assertEqual(second[-2]['role'], 'assistant')
        self.assertIn('started', second[-1]['content'][0]['text'])
        await self.ack(ident, 'completed')
        await self.expect('action.acknowledged')
        await self.session.video(picture(400), 4)
        await self.expect('agent.waiting')
        self.assertIn('completed', self.engine.requests[-1][-1]['content'][0]['text'])

    async def test_cancel_action_and_ignore_ack(self):
        await self.session.video(picture(), 1)
        ident = (await self.expect('action.created'))['action_id']
        await self.ack(ident, 'started')
        await self.expect('action.acknowledged')
        self.engine.value = {'type': 'click', 'x': 780, 'y': 500}
        await self.session.video(picture(400), 2)
        self.assertEqual((await self.expect('action.cancelled'))['action_id'], ident)
        await self.ack(ident, 'completed')
        await self.expect('action.ignored')
        self.assertNotEqual((await self.expect('action.created'))['action_id'], ident)
        self.assertIn('cancelled', self.engine.requests[-1][-1]['content'][0]['text'])

    async def test_decoding_overlap_and_projection(self):
        self.engine.release.clear()
        self.engine.value = {'type': 'wait', 'ms': 0}
        await self.session.video(picture(), 1)
        await self.expect('inference.delta')
        await self.session.video(picture(marker=True), 2)
        patch = await self.expect('input_video_frame.encoded')
        self.assertFalse(self.engine.signals[0].is_set())
        self.assertEqual(patch['frame_id'], 2)
        self.assertFalse(self.engine.release.is_set())
        self.engine.value = {'type': 'click', 'x': 500, 'y': 500}
        self.engine.release.set()
        self.assertEqual((await self.expect('inference.done'))['status'], 'cancelled')
        await self.expect('inference.started')
        action = (await self.expect('action.created'))['action']
        self.assertTrue(700 < action['x'] < 850 and 200 < action['y'] < 400)

    async def test_interrupt_and_no_stale_answer(self):
        self.engine.release.clear()
        await self.session.video(picture(), 1)
        self.assertEqual((await self.expect('inference.delta'))['delta'], '{')
        self.assertEqual((await self.expect('inference.delta'))['delta'], '"action":')
        await self.session.video(picture(400), 2)
        done = await self.expect('inference.done')
        self.assertEqual(done['status'], 'cancelled')
        self.assertTrue(self.engine.signals[0].is_set())
        self.assertEqual((await self.expect('action.created'))['frame_id'], 2)
        self.assertNotIn('assistant', [m['role'] for m in self.engine.requests[-1]])

    async def test_close_interrupts_native_wait(self):
        self.engine.release.clear()
        await self.session.video(picture(), 1)
        await self.expect('inference.delta')
        await asyncio.wait_for(self.session.close(), 1)
        self.assertTrue(self.engine.signals[-1].is_set())
        self.assertTrue(all(t.done() and not t.exception() for t in self.session.tasks))

    async def test_tiny_target_edit_before_dispatch(self):
        self.engine.release.clear()
        await self.session.video(picture(), 1)
        await self.expect('inference.delta')
        tiny = picture(tiny=True)
        self.assertFalse(observe(1, 1, picture()).changed(observe(2, 2, tiny)))
        await self.session.video(tiny, 2)
        self.engine.release.set()
        self.assertEqual((await self.expect('inference.done'))['status'], 'cancelled')
        self.assertEqual((await self.expect('action.created'))['frame_id'], 2)

    async def test_patch_wait_refresh_and_duplicate(self):
        self.engine.value = {'type': 'wait', 'ms': 0}
        await self.session.video(picture(), 1)
        self.assertFalse((await self.expect('agent.waiting'))['needs_refresh'])
        data = picture(marker=True)
        await self.session.video(data, 2)
        self.assertLess((await self.expect('input_video_frame.encoded'))['visual_tokens'], 160)
        self.assertTrue((await self.expect('agent.waiting'))['needs_refresh'])
        await self.session.video(data, 3)
        self.assertEqual((await self.expect('input_video_frame.encoded'))['visual_tokens'], 160)
        self.assertFalse((await self.expect('agent.waiting'))['needs_refresh'])
        await self.session.video(data, 4)
        async with asyncio.timeout(1):
            while self.session.observed < 4:
                self.session.observation.clear()
                await self.session.observation.wait()
        self.assertEqual(self.session.duplicates, 1)
        self.assertEqual(len(self.engine.requests), 3)

    async def test_bound_queue_restart_and_bad_input(self):
        await self.session.receive('[]')
        await self.expect('error')
        await self.session.video(b'broken', 0)
        await self.expect('input_video_frame.rejected')
        self.engine.release.clear()
        data = picture()
        for i in range(50):
            await self.session.video(data, i)
        self.assertEqual((await self.expect('inference.delta'))['frame_id'], 51)
        self.assertEqual(self.session.dropped, 49)
        await self.session.receive('{"type":"session.stop"}')
        await self.expect('session.stopped')
        await self.update('second task')
        await self.session.video(data, 52)
        self.assertEqual((await self.expect('action.created'))['frame_id'], 52)
        self.assertNotIn('first task', str(self.engine.requests[-1]))
        self.assertIn('second task', str(self.engine.requests[-1]))
        await self.session.video(data, 53)
        await self.session.video(b'bad', 54)
        await self.expect('input_video_frame.rejected')
        self.assertEqual(len(self.engine.requests), 2)

    async def test_wait_ms_defers_until_elapsed(self):
        self.engine.value = {"type": "wait", "ms": 120}
        await self.session.video(picture(), 1)
        waiting = await self.expect("agent.waiting")
        self.assertEqual(waiting["wait_ms"], 120)
        self.assertEqual(waiting["frame_id"], 1)
        self.assertEqual(len(self.engine.requests), 1)
        # A frame inside the window is accepted but not selected for a decision.
        await self.session.video(picture(marker=True), 2)
        await self.expect("input_video_frame.accepted")
        await asyncio.sleep(0.02)
        self.assertEqual(len(self.engine.requests), 1)
        # After the window, the next frame is selected and a new decision starts.
        await asyncio.sleep(0.15)
        self.engine.value = {"type": "done", "text": "waited then finished"}
        await self.session.video(picture(marker=True), 3)
        done = await self.expect("agent.done")
        self.assertEqual(done["text"], "waited then finished")
        self.assertEqual(len(self.engine.requests), 2)

    async def test_frame_metadata_header_in_session(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "look"}}))
        await self.expect("session.updated")
        self.engine.value = {"type": "click", "x": 250, "y": 502}
        await self.desktop_frame(modifiers=["cmd", "shift"], rtt=38)
        await self.expect("action.created")
        label = self.engine.requests[-1][-1]["content"][0]["text"]
        self.assertIn("Frame 1 at 123 ms | rtt=38ms | mods=[cmd,shift]", label)

    async def test_input_nack_dedupes_and_resyncs(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "click the box"}}))
        await self.expect("session.updated")
        self.engine.release.clear()
        self.engine.value = {"type": "click", "x": 250, "y": 502}
        await self.desktop_frame(stamp=123)
        await self.expect("inference.delta")
        await self.session.receive(json.dumps({"type": "input.nack", "scope": "desktop", "nack_ts_ms": 10_000}))
        ack = await self.expect("input.nack.acknowledged")
        self.assertEqual(ack["acked_nack_ts_ms"], 10_000)
        self.assertEqual(ack["nack_ts_ms"], 10_000)
        self.assertTrue(self.engine.signals[0].is_set())
        self.assertEqual((await self.expect("inference.done"))["status"], "cancelled")
        # A frame captured before the takeover cannot become the new observation.
        await self.desktop_frame(stamp=500, marker=True)
        await self.expect("input_video_frame.accepted")
        await asyncio.sleep(0.05)
        self.assertEqual(len(self.engine.requests), 1)
        # A newer frame is selected; a repeated old NACK must not disturb it.
        await self.desktop_frame(stamp=20_000, marker=True)
        created = await self.expect("action.created")
        self.assertEqual(created["frame_id"], 3)
        await self.session.receive(json.dumps({"type": "input.nack", "scope": "desktop", "nack_ts_ms": 10_000}))
        await asyncio.sleep(0.05)
        self.assertEqual(self.session.acked_nack_ts_ms, 10_000)
        self.assertIsNotNone(self.session.action)
        # A newer NACK revokes the outstanding proposal and waits for another fresh frame.
        await self.session.receive(json.dumps({"type": "input.nack", "scope": "desktop", "nack_ts_ms": 20_000}))
        cancelled = await self.expect("action.cancelled")
        self.assertEqual(cancelled["reason"], "user_input")
        self.assertEqual((await self.expect("input.nack.acknowledged"))["acked_nack_ts_ms"], 20_000)
        self.assertIsNone(self.session.action)
        self.engine.value = {"type": "wait", "ms": 0}
        await self.desktop_frame(stamp=21_000)
        self.assertEqual((await self.expect("agent.waiting"))["frame_id"], 4)
        await self.session.receive(json.dumps({"type": "input.nack", "scope": "desktop", "nack_ts_ms": "x"}))
        await self.expect("error")

    async def test_keyboard_chain_requires_current_revision_until_started(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "type"}}))
        await self.expect("session.updated")
        self.engine.value = {"type": "seq", "steps": [
            {"type": "type", "text": "hello"}, {"type": "key", "key": "Enter"}]}
        self.engine.release.clear()
        await self.desktop_frame()
        await self.expect("inference.delta")
        await self.desktop_frame(marker=True)
        self.engine.release.set()
        self.assertEqual((await self.expect("inference.done"))["status"], "cancelled")
        self.assertEqual((await self.expect("action.created"))["frame_id"], 2)
        await self.desktop_frame()
        self.assertEqual((await self.expect("action.cancelled"))["frame_id"], 2)

    async def test_desktop_seq_survives_frame_change_and_ack_completes(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "click"}}))
        await self.expect("session.updated")
        self.engine.value = {"type": "seq", "steps": [
            {"type": "click", "x": 250, "y": 502},
            {"type": "type", "text": "freefall"},
            {"type": "key", "key": "Enter"}]}
        await self.desktop_frame(image=patch_picture(0))
        created = await self.expect("action.created")
        self.assertEqual(created["action"]["type"], "seq")
        self.assertEqual([s["type"] for s in created["action"]["steps"]], ["click", "type", "key"])
        self.assertEqual(created["action"]["steps"][0], {"type": "click", "x": 321, "y": 502})
        self.assertEqual(created["action"]["steps"][1]["text"], "freefall")
        await self.ack(created["action_id"], "started")
        await self.expect("action.acknowledged")
        # The screen may change between chain steps: a started seq must neither be
        # revoked nor superseded by a decision on the new frame.
        await self.desktop_frame(image=patch_picture(1))
        await asyncio.sleep(0.05)
        self.assertIsNotNone(self.session.action)
        self.assertTrue(self.session.action.started)
        self.assertEqual(self.session.action.value["type"], "seq")
        await self.ack(created["action_id"], "completed")
        done = await self.expect("action.acknowledged")
        self.assertEqual(done["status"], "completed")
        self.assertIsNone(self.session.action)

    async def test_desktop_views_stay_full_and_use_one_scale(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "click"}}))
        await self.expect("session.updated")
        self.engine.value = {"type": "click", "x": 250, "y": 502}
        await self.desktop_frame(image=patch_picture(0))
        created = await self.expect("action.created")
        self.assertEqual(created["action"], {"type": "click", "x": 321, "y": 502})
        # Do not ack: a small change arrives while the proposal is pending. Desktop
        # views must stay full frames (no crop-local coordinate scale).
        self.engine.value = {"type": "click", "x": 600, "y": 500}
        await self.desktop_frame(image=patch_picture(1))
        encoded = await self.expect("input_video_frame.encoded")
        self.assertEqual(encoded["frame_id"], 2)
        self.assertEqual(tuple(encoded["region"]), (0, 0, 1000, 1000))
        self.assertEqual(encoded["visual_tokens"], 160)
        action = await self.expect("action.created")
        self.assertNotEqual(created["action_id"], action["action_id"])
        self.assertEqual(action["action"], {"type": "click", "x": 769, "y": 502})
        label = self.engine.requests[-1][-1]["content"][0]["text"]
        self.assertNotIn("changed crop", label)
        self.assertNotIn('"space"', label)
        self.assertIn('"active_display":"4"', label)
        # ink still works in active-display picture pixels, so its bounds stay visible.
        self.assertIn('"active_picture":[0,0,400,320]', label)

    async def test_desktop_inspect_bounds_use_full_image_scale(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "inspect"}}))
        await self.expect("session.updated")
        self.engine.value = {"type": "inspect", "bounds": [390, 0, 781, 500]}
        await self.desktop_frame()
        created = await self.expect("action.created")
        # Full-image bounds map to the active display's 0..1000 scale for the client.
        self.assertEqual(created["action"]["bounds"], [499, 0, 1000, 502])

    async def test_completed_click_draws_landing_ring_on_next_view(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "click"}}))
        await self.expect("session.updated")
        self.engine.value = {"type": "click", "x": 500, "y": 700}
        await self.desktop_frame()
        created = await self.expect("action.created")
        await self.ack(created["action_id"], "started")
        await self.expect("action.acknowledged")
        await self.ack(created["action_id"], "completed")
        await self.expect("action.acknowledged")
        self.engine.value = {"type": "wait", "ms": 0}
        await self.desktop_frame(marker=True)
        await self.expect("agent.waiting")
        url = self.engine.requests[-1][-1]["content"][1]["image_url"]["url"]
        with Image.open(io.BytesIO(base64.b64decode(url.split(",", 1)[1]))) as image:
            rgb = image.convert("RGB")
            # Full-image (500,700) is picture pixel (256,223), a white area.
            red, green, blue = rgb.getpixel((256, 223))
        self.assertGreater(red, 150)
        self.assertLess(green, 130)
        self.assertLess(blue, 130)
        # The ring is shown once: the next admitted view drops it again.
        await self.desktop_frame(image=patch_picture(1), stamp=124)
        waiting = await self.expect("agent.waiting")
        self.assertEqual(waiting["frame_id"], 3)
        url = self.engine.requests[-1][-1]["content"][1]["image_url"]["url"]
        with Image.open(io.BytesIO(base64.b64decode(url.split(",", 1)[1]))) as image:
            red, green, blue = image.convert("RGB").getpixel((256, 223))
        self.assertGreater(green, 200)
        self.assertGreater(blue, 200)

    async def test_seq_click_ring_marks_last_click(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "click"}}))
        await self.expect("session.updated")
        self.engine.value = {"type": "seq", "steps": [
            {"type": "click", "x": 100, "y": 100},
            {"type": "click", "x": 500, "y": 700},
            {"type": "key", "key": "Enter"}]}
        await self.desktop_frame()
        created = await self.expect("action.created")
        await self.ack(created["action_id"], "started")
        await self.expect("action.acknowledged")
        await self.ack(created["action_id"], "completed")
        await self.expect("action.acknowledged")
        self.engine.value = {"type": "wait", "ms": 0}
        await self.desktop_frame(marker=True)
        await self.expect("agent.waiting")
        url = self.engine.requests[-1][-1]["content"][1]["image_url"]["url"]
        with Image.open(io.BytesIO(base64.b64decode(url.split(",", 1)[1]))) as image:
            rgb = image.convert("RGB")
            last = rgb.getpixel((256, 223))
            first = rgb.getpixel((51, 32))
        self.assertGreater(last[0], 150)
        self.assertLess(last[1], 130)
        self.assertGreater(first[1], 200)  # the first click was not ringed

    async def test_click_ring_skipped_after_layout_change(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "click"}}))
        await self.expect("session.updated")
        self.engine.value = {"type": "click", "x": 500, "y": 700}
        await self.desktop_frame()
        created = await self.expect("action.created")
        await self.ack(created["action_id"], "started")
        await self.expect("action.acknowledged")
        await self.ack(created["action_id"], "completed")
        await self.expect("action.acknowledged")
        self.engine.value = {"type": "wait", "ms": 0}
        # New layout generation: the old point must not be drawn on the new frame.
        await self.desktop_frame(generation=2, marker=True)
        await self.expect("agent.waiting")
        url = self.engine.requests[-1][-1]["content"][1]["image_url"]["url"]
        with Image.open(io.BytesIO(base64.b64decode(url.split(",", 1)[1]))) as image:
            red, green, blue = image.convert("RGB").getpixel((256, 223))
        self.assertGreater(green, 200)
        self.assertGreater(blue, 200)
        self.assertIsNone(self.session.timeline.last_click)

    async def test_client_cancelled_stale_action_requests_fresh_view(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "click"}}))
        await self.expect("session.updated")
        self.engine.value = {"type": "click", "x": 250, "y": 502}
        await self.desktop_frame()
        created = await self.expect("action.created")
        # The client saw the proposal but its frame was already stale: cancel and resync.
        await self.ack(created["action_id"], "cancelled")
        self.assertEqual((await self.expect("action.acknowledged"))["status"], "cancelled")
        self.assertIsNone(self.session.action)
        self.engine.value = {"type": "wait", "ms": 0}
        await self.desktop_frame(marker=True)
        self.assertEqual((await self.expect("agent.waiting"))["frame_id"], 2)

    async def test_invalid_decision_does_not_kill_session(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "click"}}))
        await self.expect("session.updated")
        self.engine.value = {"type": "click", "x": 99999, "y": 99999}
        await self.desktop_frame()
        self.assertEqual((await self.expect("inference.done"))["status"], "cancelled")
        waiting = await self.expect("agent.waiting")
        self.assertTrue(waiting["needs_refresh"])
        self.assertFalse(any(e["type"] == "error" for e in self.log))
        self.assertIsNone(self.session.action)
        self.engine.value = {"type": "wait", "ms": 0}
        await self.desktop_frame(marker=True)
        self.assertEqual((await self.expect("agent.waiting"))["frame_id"], 2)
        self.assertEqual(sum(e["type"] == "action.created" for e in self.log), 0)

    async def test_say_is_emitted_before_its_valid_decision(self):
        self.engine.say = "Spotlight 没唤起，改点顶部菜单栏"
        self.engine.value = {"type": "click", "x": 250, "y": 500}
        await self.session.video(picture(), 1)
        created = await self.expect("action.created")
        self.assertEqual(created["action"], {"type": "click", "x": 250, "y": 500})
        types = [e["type"] for e in self.log]
        self.assertEqual(types.count("agent.say"), 1)
        say = next(e for e in self.log if e["type"] == "agent.say")
        self.assertEqual(say["text"], "Spotlight 没唤起，改点顶部菜单栏")
        self.assertEqual(say["frame_id"], 1)
        self.assertLess(types.index("agent.say"), types.index("inference.done"))
        self.assertLess(types.index("inference.done"), types.index("action.created"))

    async def test_say_wait_for_user_and_done_receipt(self):
        self.engine.say = "请输入密码，完成后我再继续"
        self.engine.value = {"type": "wait", "ms": 0}
        await self.session.video(picture(), 1)
        waiting = await self.expect("agent.waiting")
        self.assertEqual(waiting["wait_ms"], 0)
        self.assertEqual([e["text"] for e in self.log if e["type"] == "agent.say"],
                         ["请输入密码，完成后我再继续"])
        self.assertEqual(sum(e["type"] == "action.created" for e in self.log), 0)
        self.engine.say = ""
        self.engine.value = {"type": "done", "text": "已登录，任务完成"}
        await self.session.video(picture(marker=True), 2)
        done = await self.expect("agent.done")
        self.assertEqual(done["text"], "已登录，任务完成")
        # An empty say emits nothing; the non-empty done receipt travels separately.
        self.assertEqual([e["text"] for e in self.log if e["type"] == "agent.say"],
                         ["请输入密码，完成后我再继续"])

    async def test_empty_say_is_silent(self):
        self.engine.say = ""
        self.engine.value = {"type": "wait", "ms": 0}
        await self.session.video(picture(), 1)
        await self.expect("agent.waiting")
        self.assertNotIn("agent.say", [e["type"] for e in self.log])

    async def test_task_change_during_say_does_not_dispatch_old_action(self):
        original = self.session._emit
        changed = False

        async def emit(name, **fields):
            nonlocal changed
            await original(name, **fields)
            if name == "agent.say" and not changed:
                changed = True
                await self.session.receive(json.dumps({"type": "session.update",
                                                       "session": {"instructions": "new task"}}))

        self.session._emit = emit
        self.engine.say = "old message"
        self.engine.value = {"type": "click", "x": 100, "y": 100}
        await self.session.video(picture(), 1)
        await self.expect("session.updated")
        await asyncio.sleep(0.05)
        self.assertFalse(any(e["type"] == "action.created" for e in self.log))
        self.assertEqual(self.session.timeline.goal, "new task")
        self.assertIsNone(self.session.action)

    async def test_invalid_decision_does_not_emit_say(self):
        self.engine.say = "这句话不会单独显示"
        self.engine.value = {"type": "click", "x": 99999, "y": 99999}
        await self.session.video(picture(), 1)
        await self.expect("agent.waiting")
        self.assertNotIn("agent.say", [e["type"] for e in self.log])

    async def test_invalid_decision_reports_reason_and_retries(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "do it"}}))
        await self.expect("session.updated")
        self.engine.value = {"type": "type", "text": ""}
        await self.desktop_frame()
        self.assertEqual((await self.expect("inference.done"))["status"], "cancelled")
        self.assertTrue((await self.expect("agent.waiting"))["needs_refresh"])
        self.assertEqual(self.session.timeline.notes[-1],
                         "Frame 1: invalid decision (empty text); no action sent")
        self.engine.value = {"type": "hotkey", "key": "c", "modifiers": ["cmd", "cmd"]}
        await self.desktop_frame(marker=True)
        self.assertEqual((await self.expect("inference.done"))["status"], "cancelled")
        await self.expect("agent.waiting")
        self.assertIn("invalid decision (duplicate modifier)", self.session.timeline.notes[-1])
        self.engine.value = {"type": "wait", "ms": 0}
        await self.desktop_frame(marker=True)
        await self.expect("agent.waiting")
        label = self.engine.requests[-1][-1]["content"][0]["text"]
        self.assertIn("invalid decision (duplicate modifier)", label)
        self.assertNotIn("action.created", [e["type"] for e in self.log])

    async def test_desktop_open_app_action(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "open Safari"}}))
        await self.expect("session.updated")
        self.engine.value = {"type": "open_app", "name": "Safari"}
        await self.desktop_frame()
        created = await self.expect("action.created")
        self.assertEqual(created["action"], {"type": "open_app", "name": "Safari"})
        await self.ack(created["action_id"], "started")
        await self.expect("action.acknowledged")
        await self.ack(created["action_id"], "completed")
        self.assertEqual((await self.expect("action.acknowledged"))["status"], "completed")
        self.assertIsNone(self.session.action)
        self.assertIn("open_app: completed", self.session.timeline.notes[-1])

    async def test_inspect_baseline_and_tool_fields(self):
        await self.session.receive(json.dumps({"type": "session.update", "session": {
            "desktop_tools": True, "instructions": "inspect"}}))
        await self.expect("session.updated")
        self.engine.value = {"type": "inspect", "bounds": [0, 0, 1000, 1000]}
        await self.desktop_frame()
        created = await self.expect("action.created")
        ident = created["action_id"]
        self.assertEqual(created["action"], {"type": "inspect", "bounds": [0, 0, 1000, 1000],
                                              "depth": 8, "line_budget": 80, "mode": "full"})
        await self.ack(ident, "started")
        await self.expect("action.acknowledged")
        tree = 'btn "Save" [840,120]\n field [secure] [400,90]\n'
        await self.session.receive(json.dumps({"type": "tool.result.submit", "action_id": ident,
            "frame_id": 1, "mode": "full", "truncated": False, "tree": tree, "status": "completed"}))
        self.assertEqual((await self.expect("action.acknowledged"))["status"], "completed")
        self.assertTrue(self.session.ax_baseline)
        # The tree is appended to the next visible frame label, never the system prompt.
        await self.desktop_frame(marker=True)
        created2 = await self.expect("action.created")
        self.assertEqual(created2["action"]["mode"], "diff")
        label = self.engine.requests[-1][-1]["content"][0]["text"]
        self.assertIn("Execution reports:", label)
        self.assertIn("btn", label)
        self.assertNotIn("btn", self.engine.requests[-1][0]["content"])
        await self.ack(created2["action_id"], "started")
        await self.expect("action.acknowledged")
        await self.session.receive(json.dumps({"type": "tool.result.submit",
            "call_id": created2["action_id"], "status": "completed", "output": tree,
            "mode": "diff", "truncated": False, "frame_id": 2}))
        await self.expect("action.acknowledged")
        # Eviction invalidates the client baseline: the next inspect asks for a full tree.
        frame = self.session.timeline.steps[-1].view.frame
        while len(self.session.timeline.steps) < MAX_VIEWS:
            self.session.timeline.append(View(frame, frame.image), 10)
        await self.desktop_frame(marker=False)
        created3 = await self.expect("action.created")
        self.assertEqual(created3["frame_id"], 3)
        self.assertEqual(created3["action"]["mode"], "full")
        self.assertFalse(self.session.ax_baseline)
