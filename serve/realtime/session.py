"""Continuous video agent. Only the event loop owns session state."""
from __future__ import annotations

import asyncio
import json
import logging
import math
import time
import uuid
from collections.abc import Awaitable, Callable
from dataclasses import dataclass, replace

from PIL import Image

from serve.engine.process import WakeEvent

from .engine import Engine, Interrupted
from .policy import INSPECT_DEPTH, INSPECT_LINES, MAX_VISUAL_TOKENS, Timeline, decode_decision
from .vision import TARGETED, Frame, View, desktop_action, mark_click, observe, select, validate_layout

log = logging.getLogger(__name__)
FRAME_MODIFIERS = frozenset(('cmd', 'shift', 'opt', 'ctrl', 'fn'))
LIVE_APPS = ('Mail', 'Notes', 'Safari', 'Calendar', 'Reminders', 'Contacts', 'Finder')


@dataclass
class Action:
    id: str
    frame: Frame
    value: dict
    source: dict | None = None
    started: bool = False


# The SD bridge joins session.context, one newline and input.text.append.
MAX_INSTRUCTIONS = (32 << 10) + 1 + 8192


def instructions(settings: dict) -> str:
    if not isinstance(settings, dict) or set(settings) - {
        'instructions', 'mode', 'model', 'reference', 'desktop_tools', 'reasoning_effort', 'live'
    }:
        raise ValueError('invalid settings')
    if (type(settings.get('desktop_tools', False)) is not bool or type(settings.get('live', False)) is not bool
            or (settings.get('live') and not settings.get('desktop_tools'))
            or settings.get('reasoning_effort', 'none') not in ('none', 'low', 'high', 'max')):
        raise ValueError('unsupported desktop settings')
    reference = settings.get('reference', '')
    if not isinstance(reference, str) or len(reference.encode()) > 32 << 10:
        raise ValueError('invalid reference')
    text = settings.get('instructions', '')
    if settings.get('mode', 'agent') != 'agent' or not isinstance(text, str) or len(text.encode()) > MAX_INSTRUCTIONS:
        raise ValueError('invalid task')
    return text.strip()


def frame_meta(metadata: dict) -> tuple[int | None, tuple[str, ...] | None]:
    """The small per-frame header: client-reported round trip and held modifiers."""
    rtt = metadata.get('rtt_ms')
    if rtt is None and 'rtt_s' in metadata:
        rtt_s = metadata['rtt_s']
        if type(rtt_s) is float or type(rtt_s) is int:
            if not math.isfinite(rtt_s) or not 0 <= rtt_s <= 60:
                raise ValueError('invalid rtt')
            rtt = round(rtt_s * 1000)
    if rtt is not None and (type(rtt) is not int or not 0 <= rtt <= 60000):
        raise ValueError('invalid rtt')
    mods = metadata.get('modifiers')
    if mods is None:
        return rtt, None
    if (not isinstance(mods, list) or len(mods) > 8
            or any(not isinstance(name, str) or name not in FRAME_MODIFIERS for name in mods)):
        raise ValueError('invalid modifiers')
    return rtt, tuple(mods)


def brief_reason(exc: Exception) -> str:
    """A short, single-line validation reason for the model's execution report."""
    text = ' '.join(str(exc).split()).strip("'\"")
    return (text or 'malformed decision')[:160]


class Session:
    def __init__(self, engine: Engine, send: Callable[[dict], Awaitable[None]]):
        self.engine = engine
        self.send = send
        self.model = ''
        self.timeline: Timeline | None = None
        self.action: Action | None = None
        self.expiry: asyncio.Task | None = None
        self.number = self.observed = self.revision = 0
        self.dropped = self.duplicates = self.interruptions = 0
        self.closed = False
        self.latest: Frame | None = None
        self.current: Frame | None = None  # Also includes changes below the keyframe threshold.
        self.refresh = False
        self.decoding: Frame | None = None
        self.encode_cancel, self.cancel = WakeEvent(), WakeEvent()
        # One unprocessed packet, one selected frame and one encoded view at most.
        self.packet: tuple[Timeline, int, int, bytes, dict | None, int | None,
                           tuple[str, ...] | None] | None = None
        self.context: tuple[int, dict, int | None, tuple[str, ...] | None] | None = None
        self.display_fence: tuple[int, str, list] | None = None
        self.processed_through = 0
        self.ready: tuple[Timeline, int, View, int] | None = None
        self.input, self.changed, self.encoded = asyncio.Event(), asyncio.Event(), asyncio.Event()
        self.admitted, self.observation = asyncio.Event(), asyncio.Event()
        self.admitted.set()
        self.tasks: list[asyncio.Task] = []
        self.acked_nack_ts_ms = 0
        self.nack_ts_ms: int | None = None
        self.wait_until: float | None = None
        self.ax_baseline = False

    async def _emit(self, name: str, **fields) -> None:
        if not self.closed:
            await self.send({'type': name, **fields})

    async def _error(self, message: str, kind: str = 'invalid_request_error') -> None:
        await self._emit('error', error={'type': kind, 'message': message})

    async def start(self, settings: dict) -> None:
        goal = instructions(settings)
        model = settings.get('model')
        if model is not None and (not isinstance(model, str) or not 0 < len(model) <= 256):
            raise ValueError('invalid model')
        self.model = await asyncio.to_thread(self.engine.bind, model)
        if goal:
            self.timeline = self._timeline(goal, settings)
        await self._emit('session.created', session={'id': self.engine.id, 'model': self.model, 'mode': 'agent'})
        self.tasks = [asyncio.create_task(fn()) for fn in (self._observe, self._encode, self._decide)]

    @staticmethod
    def _timeline(goal: str, settings: dict) -> Timeline:
        return Timeline(goal, settings.get('reference', ''), settings.get('desktop_tools', False),
                        settings.get('reasoning_effort', 'none'), settings.get('live', False))

    async def receive(self, raw: str) -> None:
        try:
            msg = json.loads(raw)
            if not isinstance(msg, dict):
                raise TypeError
            kind = msg.get('type')
            if kind == 'session.update':
                settings = msg.get('session')
                if not isinstance(settings, dict):
                    raise ValueError
                goal = instructions(settings)
                if not goal or settings.get('model', self.model) != self.model:
                    raise ValueError
                await self._reset('task_changed')
                self.timeline = self._timeline(goal, settings)
                await self._emit('session.updated', session={'id': self.engine.id, 'model': self.model, 'mode': 'agent'})
            elif kind == 'input.speech':
                await self._speech(msg)
            elif kind == 'session.stop':
                await self._reset('stopped')
                await self._emit('session.stopped', frames=self.number, coalesced=self.dropped,
                                 duplicates=self.duplicates, scope=msg.get('scope', 'session'))
            elif kind == 'input_video_frame.context':
                stamp = msg.get('input_video_capture_ntp_ms')
                if (not self.timeline or not self.timeline.desktop or self.context is not None
                        or type(stamp) is not int or stamp <= 0 or len(raw.encode()) > 65536):
                    self.context = None
                    raise ValueError
                metadata = msg['metadata']
                layout = validate_layout(metadata)
                rtt, modifiers = frame_meta(metadata)
                fence = layout['generation'], layout['active_display'], layout['displays']
                if (self.display_fence and fence != self.display_fence
                        and fence[0] <= self.display_fence[0]):
                    raise ValueError
                self.display_fence = fence
                self.context = stamp, layout, rtt, modifiers
            elif kind == 'tool.result.submit':
                ident = msg.get('call_id', msg.get('action_id'))
                status = msg.get('status', 'completed' if 'tree' in msg else None)
                output = msg.get('output', msg.get('tree'))
                if (not self.timeline or not self.timeline.desktop
                        or status not in ('completed', 'failed') or not isinstance(output, str)):
                    raise ValueError
                await self._ack({'action_id': ident, 'status': status, 'feedback': output},
                                tool=True, details=msg)
            elif kind == 'input.nack':
                scope, stamp = msg.get('scope'), msg.get('nack_ts_ms')
                if (not self.timeline or not self.timeline.desktop or scope != 'desktop'
                        or type(stamp) is not int or not 0 < stamp < 1 << 63):
                    raise ValueError
                if stamp > self.acked_nack_ts_ms:
                    self.acked_nack_ts_ms = stamp
                    await self._takeover(stamp, scope)
                return
            elif kind == 'action.ack':
                await self._ack(msg)
            else:
                raise ValueError
        except (TypeError, ValueError, KeyError, RecursionError, OverflowError):
            await self._error('Invalid control message, task or action acknowledgement')

    async def _speech(self, msg: dict) -> None:
        t = self.timeline
        text, revision, final, prepare = msg.get('text'), msg.get('revision'), msg.get('final'), msg.get('prepare')
        if (not t or not t.live or type(revision) is not int or revision <= 0 or type(final) is not bool
                or not isinstance(text, str) or not text.strip() or len(text.encode()) > 8192
                or (prepare is not None and prepare not in LIVE_APPS)
                or type(msg.get('draft', False)) is not bool or (msg.get('draft') and prepare != 'Mail')):
            raise ValueError
        if revision <= t.speech_revision:
            return
        if t.listening:
            t.prepared.clear()
        previous = t.speech
        continuing = not t.final and not t.listening and text.startswith(previous)
        t.speech, t.speech_revision, t.final, t.listening = text, revision, final, False
        t.prepare = [prepare] if prepare else []
        if msg.get('draft'):
            t.prepare.append('mail_draft')
        t.prepare = [step for step in t.prepare if step not in t.prepared]
        self.wait_until = None
        a = self.action
        # A started confirmation is still a pending click, approved for the previous transcript only.
        keep = a and ((a.started and a.value['type'] != 'confirm')
                      or (a.value['type'] == 'open_app' and a.value['name'] == prepare)
                      or (a.value['type'] == 'mail_draft' and msg.get('draft'))
                      or (a.value['type'] == 'inspect' and continuing))
        if a and not keep:
            await self._revoke('speech_updated')
        # An in-flight read can still help an extended phrase. A correction,
        # final instruction or new fast path must fence the old decision.
        if not continuing or final or t.prepare:
            self.cancel.set()
            self.encode_cancel.set()
            self.processed_through = self.number
        self.refresh = True
        await self._emit('live.updated', revision=revision, final=final)

    async def video(self, jpeg: bytes, timestamp_ms: int) -> None:
        if not self.timeline:
            return
        layout = rtt = modifiers = None
        if self.timeline.desktop:
            if self.context is None:
                await self._error('Missing display context')
                return
            (timestamp_ms, layout, rtt, modifiers), self.context = self.context, None
        self.number += 1
        if self.packet:
            self.dropped += 1
        self.packet = self.timeline, self.number, timestamp_ms, jpeg, layout, rtt, modifiers
        self.input.set()
        await self._emit('input_video_frame.accepted', frame_id=self.number, coalesced=self.dropped)

    def _forget_action(self) -> None:
        self.action = None
        if self.expiry and self.expiry is not asyncio.current_task():
            self.expiry.cancel()
        self.expiry = None

    async def _revoke(self, reason: str) -> None:
        if action := self.action:
            self._forget_action()
            if self.timeline:
                self.timeline.report(f'Frame {action.frame.number}: cancelled ({reason}); success unknown')
            await self._emit('action.cancelled', action_id=action.id, frame_id=action.frame.number, reason=reason)

    async def _expire(self, action: Action) -> None:
        # A confirm countdown only starts after approval, so give it its own budget.
        grace = action.value.get('ms', 0) / 1000 if action.value['type'] == 'confirm' else 0
        await asyncio.sleep(15 + grace)
        if self.action is action:
            await self._revoke('timeout')

    async def _ack(self, msg: dict, *, tool: bool = False, details: dict | None = None) -> None:
        ident, status = msg.get('action_id'), msg.get('status')
        note = msg.get('feedback', '')
        if (not isinstance(ident, str) or not 0 < len(ident.encode()) <= 128 or not isinstance(note, str)
                or len(note.encode()) > (16 << 10 if tool else 512)
                or status not in ('started', 'completed', 'failed', 'cancelled')):
            raise ValueError
        action = self.action
        if not self.timeline or not action or action.id != ident or (status == 'started' and action.started):
            await self._emit('action.ignored', action_id=ident)
            return
        if self.timeline.desktop and status in ('completed', 'failed') and not action.started:
            raise ValueError
        if tool and action.value['type'] not in ('inspect', 'screenshot', 'peek', 'ink'):
            raise ValueError
        extras = ''
        if tool and action.value['type'] == 'inspect' and status == 'completed':
            details = details or {}
            mode, truncated, frame_id = details.get('mode', 'full'), details.get('truncated', False), details.get('frame_id')
            if mode not in ('full', 'diff') or type(truncated) is not bool:
                raise ValueError
            if frame_id is not None and (type(frame_id) is not int or frame_id != action.frame.number):
                raise ValueError
            self.ax_baseline = True
            extras = f' [{mode} truncated={str(truncated).lower()}]'
        if status == 'started':
            action.started = True
        else:
            self._forget_action()
            if self.timeline.desktop:
                # A queued observation or concurrent decode predating this result
                # cannot plan the next step, even when its target looks unchanged.
                self.processed_through = self.number
                self.cancel.set()
                self.encode_cancel.set()
                self.refresh = True
        if status == 'completed' and self.timeline.desktop and not tool:
            if self.timeline.live and action.value['type'] in ('open_app', 'mail_draft'):
                step = action.value.get('name', 'mail_draft')
                self.timeline.prepared.add(step)
                self.timeline.prepare = [s for s in self.timeline.prepare if s != step]
            self.timeline.confirmed = (self.timeline.confirmed + [
                {'frame_id': action.frame.number, 'action': action.source or action.value}
            ])[-6:]
            layout = action.frame.layout or {}
            generation, active = layout.get('generation'), layout.get('active_display')
            if action.value['type'] in ('click', 'click_ex', 'confirm'):
                point = action.source or action.value
                self.timeline.last_click = (action.frame.number, point['x'], point['y'],
                                             generation, active)
            elif action.value['type'] == 'seq' and action.source:
                for step in action.source.get('steps', []):
                    if step.get('type') in ('click', 'click_ex', 'confirm') and 'x' in step:
                        self.timeline.last_click = (action.frame.number, step['x'], step['y'],
                                                     generation, active)
        report = f'Frame {action.frame.number} {action.value["type"]}: {status}.{extras}'
        self.timeline.report(f'{report} {note}')
        refresh = {'needs_refresh': True} if self.timeline.desktop and status == 'completed' else {}
        await self._emit('action.acknowledged', action_id=ident, status=status, **refresh)

    async def _reset(self, reason: str) -> None:
        self.cancel.set()
        self.encode_cancel.set()
        self.timeline = self.latest = self.decoding = self.packet = self.ready = None
        self.current = None
        self.context = None
        self.display_fence = None
        self.refresh = False
        self.wait_until = None
        self.nack_ts_ms = None
        self.ax_baseline = False
        self.changed.clear()
        self.observed = self.number
        self.observation.set()
        self.admitted.set()
        self.interruptions = 0
        await self._revoke(reason)

    async def _takeover(self, stamp: int, scope: str) -> None:
        """A physical takeover: drop in-flight work and resynchronise on a fresh frame."""
        self.cancel.set()
        self.encode_cancel.set()
        await self._revoke('user_input')
        self.packet = None
        self.ready = None
        self.latest = None
        self.current = None
        self.decoding = None
        self.context = None
        self.processed_through = self.number
        self.observed = self.number
        self.observation.set()
        self.admitted.set()
        self.changed.clear()
        self.encoded.clear()
        self.refresh = True
        self.wait_until = None
        self.ax_baseline = False
        self.nack_ts_ms = stamp
        self.interruptions = 0
        self.timeline.report('User took over input; wait for a new frame')
        if self.timeline.live:
            self.timeline.listening = True
            self.timeline.prepare.clear()
        await self._emit('input.nack.acknowledged', scope=scope, nack_ts_ms=stamp,
                         acked_nack_ts_ms=self.acked_nack_ts_ms)

    async def close(self) -> None:
        self.closed = True
        await self._reset('disconnected')
        for event in (self.input, self.changed, self.encoded):
            event.set()
        await asyncio.gather(*self.tasks, return_exceptions=True)

    async def _observe(self) -> None:
        while not self.closed:
            await self.input.wait()
            self.input.clear()
            packet, self.packet = self.packet, None
            if not packet:
                continue
            timeline, number, timestamp, data, layout, rtt, modifiers = packet
            try:
                frame = await asyncio.to_thread(observe, number, timestamp, data, layout, rtt, modifiers)
            except (OSError, ValueError, SyntaxError, Image.DecompressionBombError):
                if timeline is self.timeline:
                    await self._emit('input_video_frame.rejected', frame_id=number, reason='invalid_image')
                continue
            finally:
                self.observed = max(self.observed, number)
                self.observation.set()
            if timeline is not self.timeline or number <= self.processed_through:
                continue
            if self.nack_ts_ms is not None:
                # Timestamps are capture times. A frame from before the takeover cannot be
                # the new picture the model resynchronises on.
                if frame.timestamp < self.nack_ts_ms:
                    continue
                self.nack_ts_ms = None
            if self.wait_until is not None:
                if time.monotonic() < self.wait_until:
                    self.duplicates += 1
                    continue
                self.wait_until = None
                self.refresh = True
            self.current = frame
            if timeline.live:
                if timeline.listening or self.action:
                    if self.action and not self.action.started and self.action.value['type'] in TARGETED:
                        if not self.action.frame.valid_target(frame, self.action.value):
                            await self._revoke('target_changed')
                            self.refresh = True
                    continue
                if timeline.prepare:
                    name = timeline.prepare.pop(0)
                    action = {'type': 'mail_draft'} if name == 'mail_draft' else {'type': 'open_app', 'name': name}
                    self.revision += 1
                    await self._dispatch(timeline, self.revision, frame, action, None, preparation=True)
                    continue
                if not timeline.final and timeline.inspected == timeline.speech_revision:
                    continue
            moved = self.refresh or self.latest is None or self.latest.changed(frame)
            a = self.action
            if a and a.value['type'] == 'seq' and a.started:
                # A started chain runs its steps without a new frame: keep observing
                # but neither revoke it nor start encoding another view until its ACK.
                continue
            if a and (moved or a.value['type'] in (*TARGETED, 'seq')) and not a.frame.valid_target(frame, a.value):
                moved = True
                await self._revoke('target_changed')
            if not moved:
                self.duplicates += 1
                continue
            self._select(frame)
            # Abort a stale decode immediately, without queuing behind the GPU. On continuous
            # motion occasionally finish a decode and check its actual target before dispatch.
            if self.decoding and not self.decoding.local_change(frame) and self.interruptions < 2:
                self.cancel.set()

    def _select(self, frame: Frame) -> None:
        if self.changed.is_set():
            self.dropped += 1
        self.latest = frame
        self.revision += 1
        self.changed.set()

    async def _encode(self) -> None:
        while not self.closed:
            await self.admitted.wait()
            await self.changed.wait()
            self.changed.clear()
            timeline, frame, rev = self.timeline, self.latest, self.revision
            if not timeline or not frame or frame.number <= self.processed_through:
                continue
            wake = self.encode_cancel = WakeEvent()
            start = time.monotonic()
            source_frame = frame
            try:
                base = None if self.refresh else timeline.base()
                self.refresh = False
                if timeline.desktop:
                    # Desktop views always show the full composite. Crop-local
                    # coordinates were a second scale to reason about and must
                    # not come back here.
                    view = View(frame, frame.image)
                    click = timeline.last_click
                    if click is not None and frame.number > click[0]:
                        same_view = (frame.layout is not None
                                     and frame.layout.get('generation') == click[3]
                                     and frame.layout.get('active_display') == click[4])
                        if same_view:
                            marked = await asyncio.to_thread(mark_click, view.image, click[1], click[2])
                            frame = replace(frame, image=marked)
                            view = View(frame, marked, marked=True)
                        else:
                            # A layout or active-display change makes the stored
                            # point meaningful only on the old screen: drop it.
                            timeline.last_click = None
                else:
                    view = await asyncio.to_thread(select, frame, base)
                tokens = await asyncio.to_thread(self.engine.encode, view.image, wake)
                if not view.full and timeline.tokens + tokens > MAX_VISUAL_TOKENS:
                    view = View(frame, frame.image)
                    tokens = await asyncio.to_thread(self.engine.encode, view.image, wake)
                if not 0 < tokens <= MAX_VISUAL_TOKENS:
                    raise ValueError('invalid visual token count')
            except Interrupted:
                continue
            except Exception:
                if timeline is self.timeline:
                    log.exception('Video encoding failed')
                    if self.latest is source_frame:
                        self.latest = None
                    await self._error('Video encoding failed', 'server_error')
                continue
            if timeline is not self.timeline or frame.number <= self.processed_through:
                continue
            await self._emit('input_video_frame.encoded', frame_id=frame.number, visual_tokens=tokens, region=view.region,
                             encode_ms=round((time.monotonic() - start) * 1000, 2), revision=rev)
            self.ready = timeline, rev, view, tokens
            self.admitted.clear()
            self.encoded.set()

    async def _decide(self) -> None:
        while not self.closed:
            await self.encoded.wait()
            self.encoded.clear()
            item, self.ready = self.ready, None
            self.admitted.set()
            if not item:
                continue
            timeline, rev, view, tokens = item
            if timeline is not self.timeline or view.frame.number <= self.processed_through:
                continue
            if self.latest and not view.frame.local_change(self.latest) and self.interruptions < 2:
                self.dropped += 1
                self.interruptions += 1
                continue
            self.decoding, self.cancel = view.frame, WakeEvent()
            try:
                evicted = timeline.evicted
                timeline.append(view, tokens)
                if view.marked and timeline.last_click is not None:
                    timeline.last_click = None
                if timeline.evicted != evicted:
                    self.ax_baseline = False
                await self._infer(timeline, rev, view, self.cancel)
            except Exception:
                if timeline is self.timeline:
                    log.exception('Video decision failed')
                    timeline.report('No action issued: decision failed')
                    await self._emit('inference.done', frame_id=view.frame.number, revision=rev, status='failed')
                    await self._error('Video decision failed', 'server_error')
            finally:
                self.decoding = None

    async def _infer(self, timeline: Timeline, rev: int, view: View, cancel: WakeEvent) -> None:
        frame = view.frame
        loop = asyncio.get_running_loop()

        async def emit_delta(text: str, kind: str = 'content') -> None:
            if timeline is self.timeline and not cancel.is_set():
                await self._emit('inference.delta', frame_id=frame.number, revision=rev,
                                 delta=text, kind=kind)

        def notify(text: str, kind: str = 'content') -> None:
            asyncio.run_coroutine_threadsafe(emit_delta(text, kind), loop).result(timeout=3)

        await self._emit('inference.started', frame_id=frame.number, revision=rev,
                         executing=self.action.id if self.action and self.action.started else None)
        try:
            options = {'desktop': timeline.desktop, 'effort': timeline.effort} if (
                timeline.desktop or timeline.effort != 'none') else {}
            text, result = await asyncio.to_thread(self.engine.infer, timeline.messages(), cancel, notify, **options)
        except Interrupted:
            text, result = '', {'finish': 'cancel'}
        # Validate against packets already accepted at decode completion, not future ones.
        watermark = self.number
        while timeline is self.timeline and self.observed < watermark and not cancel.is_set():
            self.observation.clear()
            await self.observation.wait()
        if timeline is not self.timeline:
            return
        action = None
        say = ''
        invalid = False
        invalid_reason = ''
        if not cancel.is_set() and result['finish'] != 'cancel':
            self.interruptions = 0
            if result['finish'] != 'stop':
                raise ValueError('incomplete model decision')
            try:
                say, raw = decode_decision(text, timeline.desktop)
                if timeline.desktop:
                    action = desktop_action(raw, frame.layout)
                else:
                    action = view.project(raw)
            except (ValueError, KeyError) as exc:
                invalid = True
                invalid_reason = brief_reason(exc)
            if action is not None and action['type'] not in TARGETED and rev != self.revision:
                action = None
            elif action is not None and (action['type'] in TARGETED or action['type'] == 'seq'):
                if self.current and not frame.valid_target(self.current, action):
                    action = None
                    # Small target edits can fall below the scene-wide motion threshold.
                    if rev == self.revision:
                        self._select(self.current)
        else:
            self.interruptions += 1
        if invalid:
            log.warning('Invalid model decision for frame %s: %s', frame.number, invalid_reason)
            timeline.report(f'Frame {frame.number}: invalid decision ({invalid_reason}); no action sent')
        elif action is None:
            timeline.report(f'Frame {frame.number}: superseded, no action sent')
        else:
            timeline.steps[-1].answer = text
        send_say = bool(say and action and timeline is self.timeline and frame.number > self.processed_through
                        and not (self.action and self.action.started
                                 and self.action.value['type'] == 'seq'))
        if send_say:
            await self._emit('agent.say', frame_id=frame.number, revision=rev, text=say)
            if timeline is not self.timeline:
                return
        counts = {k: result.get(k) or 0 for k in ('reused', 'prompt_tokens', 'completion_tokens')}
        await self._emit('inference.done', frame_id=frame.number, revision=rev, **counts,
                         status='completed' if action else 'cancelled', finish=result['finish'],
                         timings=result.get('timings'), views=len(timeline.steps), visual_context=timeline.tokens,
                         evicted=timeline.evicted, duplicates=self.duplicates, coalesced=self.dropped)
        if invalid and timeline is self.timeline:
            # A malformed proposal must not end the task: ask for a fresh view and retry.
            self.refresh = True
            await self._emit('agent.waiting', frame_id=frame.number, needs_refresh=True, wait_ms=0)
        if (action and timeline is self.timeline and frame.number > self.processed_through
                and not (self.action and self.action.started and self.action.value['type'] == 'seq')):
            # A target outside a patch may still be on screen. Check one full frame,
            # but do not restart a pending action or spin on an unchanged full image.
            if action['type'] == 'wait' and not view.full and not self.action:
                self.refresh = True
            source = raw if timeline.desktop and (action['type'] in TARGETED or action['type'] == 'seq') else None
            await self._dispatch(timeline, rev, frame, action, source)

    async def _dispatch(self, timeline: Timeline, rev: int, frame: Frame, value: dict, source: dict | None,
                        *, preparation: bool = False) -> None:
        if timeline.live:
            if self.action or timeline.listening or frame.number <= self.processed_through:
                return
            if not timeline.final and not preparation:
                timeline.inspected = timeline.speech_revision
            compound = value['type'] == 'seq' or (value['type'] == 'type' and
                       any(c in value['text'] for c in '\r\n\t\u0085\u2028\u2029'))
            if (not timeline.final and not preparation and value['type'] not in ('inspect', 'wait')) or compound:
                timeline.report('Wait for final speech. Use single steps only. Enter and Tab require separate key actions.')
                self.refresh = timeline.final
                await self._emit('agent.waiting', frame_id=frame.number, needs_refresh=timeline.final, wait_ms=0)
                return
        if value['type'] == 'wait':
            ms = value.get('ms', 0)
            if ms > 0:
                self.wait_until = time.monotonic() + ms / 1000
            await self._emit('agent.waiting', frame_id=frame.number, needs_refresh=self.refresh, wait_ms=ms)
            return
        if value['type'] == 'done':
            summary = value.get('text', '')
            if timeline.live:
                timeline.listening = True
                self.processed_through = self.number
                await self._emit('live.done', frame_id=frame.number, text=summary, revision=timeline.speech_revision)
                return
            await self._reset('finished')
            await self._emit('agent.done', frame_id=frame.number, text=summary)
            return
        if self.action and self.action.value == value:
            timeline.report('Duplicate proposal not executed')
            return
        await self._revoke('superseded')
        if value['type'] == 'inspect':
            value = {**value, 'depth': INSPECT_DEPTH, 'line_budget': INSPECT_LINES,
                     'mode': 'diff' if self.ax_baseline else 'full'}
        action = self.action = Action(uuid.uuid4().hex, frame, value, source)
        self.expiry = asyncio.create_task(self._expire(action))
        timeline.report(f'Frame {frame.number}: proposed {value["type"]}, awaiting approval' if timeline.desktop else
                        f'Frame {frame.number}: proposed {json.dumps(value, ensure_ascii=False)} (screen coordinates)')
        speech = {'speech_revision': timeline.speech_revision} if timeline.live else {}
        await self._emit('action.created', action_id=action.id, frame_id=frame.number, revision=rev, action=value, **speech)
