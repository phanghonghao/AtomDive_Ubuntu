"""Run on Basalt's existing router, vision cache, slot scheduler and grammar engine."""
from __future__ import annotations

import time
import uuid
from collections.abc import Callable
from contextlib import closing, contextmanager
from pathlib import Path

from serve.api.grammar import REQUEST_KEY as GRAMMAR_KEY
from serve.engine.process import WakeEvent
from serve.frontend import openai_to_messages

from .policy import DESKTOP_FORMAT, FORMAT


class Interrupted(Exception):
    """Cancelled before the native engine could start."""


class Engine:
    def __init__(self, router):
        self.router = router
        self.id = 'rt-' + uuid.uuid4().hex
        self.model = None

    def bind(self, name: str | None) -> str:
        self.router.await_model(name)
        self.model = self.router.service_for(name)
        if self.model is None:
            raise ValueError('specify a served model')
        if self.model.vision is None or not self.model.grammar_engine:
            raise ValueError('realtime needs vision and grammar support')
        return name or self.model.model

    @contextmanager
    def _turn(self, cancel: WakeEvent):
        router = self.router
        turn = router.join(self.model, generation=True, session=self.id)
        try:
            while not router.wait(turn, router.poll_s(turn, 0.05)):
                if cancel.is_set():
                    raise Interrupted
                router.check_timeout(turn)
            if cancel.is_set():
                raise Interrupted
            svc = turn.replica
            svc.load()
            yield svc
        finally:
            router.leave(turn)

    def encode(self, image: bytes, cancel: WakeEvent) -> int:
        # Only sanitized in-memory frames reach this path. ENCM registers a reusable media
        # handle. Release the transient manifest, not the underlying vision cache entry.
        with self._turn(cancel) as svc, svc.fifo:
            if cancel.is_set():
                raise Interrupted
            svc.ensure_loaded()
            manifest, counts = svc.vision.encode([image])
            Path(manifest).unlink(missing_ok=True)
            return counts[0]

    def infer(self, history: list[dict], cancel: WakeEvent, delta: Callable[..., None],
              *, desktop: bool = False, effort: str = 'none') -> tuple[str, dict]:
        grammar = DESKTOP_FORMAT if desktop else FORMAT
        budget = {'none': 768 if desktop else 96, 'low': 2048, 'high': 8192, 'max': 16384}
        req = {'messages': history, 'temperature': 0, 'reasoning_effort': effort, 'max_tokens': budget[effort],
               'response_format': grammar}
        messages, tools, kw = openai_to_messages(req)
        live = self.router.live.open('rt-' + uuid.uuid4().hex, self.id)
        arrived = time.time()
        try:
            with self._turn(cancel) as svc:
                svc.require_grammar(grammar)
                req[GRAMMAR_KEY] = svc.grammar_for(tools, None, None, grammar)
                if not req[GRAMMAR_KEY]:
                    raise ValueError('action grammar unavailable')
                svc.request_ctx.path = '/v1/realtime'
                svc.request_ctx.arrived = arrived
                svc.request_ctx.model = svc.model
                try:
                    ids, thinking, limit = svc.prepare(messages, tools, kw, req['max_tokens'])
                    if cancel.is_set():
                        raise Interrupted
                    chunks: list[str] = []
                    with closing(svc.run(ids, thinking, tools, limit, req, cancel, session=self.id,
                                         live=live, pin_session=True)) as run:
                        for kind, item in run:
                            if kind == 'event' and item.kind == 'content' and item.text:
                                if not cancel.is_set():
                                    delta(item.text)
                                chunks.append(item.text)
                            elif kind == 'event' and item.kind == 'reasoning' and item.text:
                                if not cancel.is_set():
                                    delta(item.text, 'reasoning')
                            elif kind == 'done':
                                return ''.join(chunks), item
                    raise RuntimeError('engine stopped without a result')
                finally:
                    if getattr(svc.embeddings, 'path', None):
                        Path(svc.embeddings.path).unlink(missing_ok=True)
                        svc.embeddings.path = None
                    svc.monitor.finish()
                    for key in ('path', 'arrived', 'model'):
                        delattr(svc.request_ctx, key)
        finally:
            self.router.live.close(live)
