"""Bounded, per-call transfers, not a replacement for the client's encrypted store.

The article specifies event families, non-interleaving, index/count/data and
size limits. Our *local* wire convention is an opaque id, zero-based indices,
independently base64-encoded chunks, one full JSON object per state update,
one JSON array per history page set, and raw attachment bytes. Updates carry
the expected previous revision. The ACK names and telemetry samples (ms) are
also local conventions, not a claim about Skydive's private schema.
"""

import base64
import json
import math

MESSAGE_LIMIT = 64 << 10
SNAPSHOT_LIMIT = 7 << 20
BOOTSTRAP_LIMIT = 8 << 20
ATTACHMENT_LIMIT = 8 << 20
# The article doesn't specify an aggregate history size. Bound each pull
# locally to one bootstrap's worth of data; older history can be requested again.
LIMITS = {"update": SNAPSHOT_LIMIT, "history": BOOTSTRAP_LIMIT, "attachment": ATTACHMENT_LIMIT}
CHUNKS = {"memory.update.chunk": "update", "memory.history.page": "history",
          "memory.attachment.chunk": "attachment"}
STAGES = frozenset((
    "inputPreparation", "videoQueueToSend", "sendToFirstToken", "firstToken",
    "betweenTokens", "submitToAccepted", "acceptedToReady", "submitToReady",
    "captureToReady", "readyToStart", "waitToInject", "execution",
))


def handles(event: dict) -> bool:
    if not isinstance(event, dict):
        return False
    kind = event.get("type")
    return isinstance(kind, str) and (kind in CHUNKS or kind == "telemetry.report")


def _encode(value: object, limit: int) -> bytes:
    encoded = json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode()
    if len(encoded) > limit:
        raise ValueError("Oversized payload")
    return encoded


def _revision(value: int) -> int:
    if type(value) is not int or value < 0:
        raise ValueError("Invalid state revision")
    return value


class Memory:
    def __init__(self, state_revision: int = 0):
        self.state_revision = _revision(state_revision)
        self.snapshot = b"{}"
        self.telemetry: dict[str, tuple[int, float]] = {}
        self._requested: tuple[str, str] | None = None
        self._completed: tuple[str, str, bytes] | None = None
        self._transfer: tuple[str, str, int, int] | None = None
        self._buffer = bytearray()

    @classmethod
    def bootstrap(cls, session: dict) -> "Memory":
        if not isinstance(session, dict):
            raise TypeError("Invalid session")
        _encode(session, BOOTSTRAP_LIMIT)
        state = session.get("state_snapshot")
        if state is None or state == "":
            state = {}
        if not isinstance(state, dict):
            raise TypeError("Invalid snapshot")
        memory = cls(session.get("state_revision", state.get("state_revision", 0)))
        if _revision(state.get("state_revision", memory.state_revision)) != memory.state_revision:
            raise ValueError("Conflicting state revision")
        memory.snapshot = _encode(state, SNAPSHOT_LIMIT)
        return memory

    def request(self, kind: str, id: str) -> dict:
        """Start one explicit pull. Identifiers are never resolved as local file paths."""
        if kind not in ("history", "attachment") or not isinstance(id, str) or not id:
            raise ValueError("Invalid request")
        if self._transfer or self._requested or self._completed:
            raise ValueError("Transfer already pending")
        event = {"type": f"memory.{kind}.request", "id": id}
        _encode(event, MESSAGE_LIMIT)
        self._requested = kind, id
        return event

    def take(self) -> tuple[str, str, bytes] | None:
        """Drain the most recent requested (kind, id, bytes) once."""
        result, self._completed = self._completed, None
        return result

    def unavailable(self, kind: str, id: str) -> None:
        if self._requested != (kind, id) or (self._transfer and self._transfer[:2] != (kind, id)):
            raise ValueError("No matching request")
        self._requested = self._transfer = None
        self._buffer.clear()

    def clear(self) -> None:
        self._requested = self._completed = self._transfer = None
        self._buffer.clear()
        self.snapshot = b"{}"
        self.telemetry.clear()

    def receive(self, event: dict) -> list[dict]:
        try:
            _encode(event, MESSAGE_LIMIT)
            if event["type"] == "telemetry.report" and self._transfer is None:
                if "records" in event:
                    records = event["records"]
                    if not isinstance(records, list):
                        raise ValueError
                    self._report([record["timings"] for record in records])
                else:
                    self._report(event["samples"])
                return []
            return self._chunk(event)
        except (ValueError, KeyError, TypeError, RecursionError, OverflowError):
            # An invalid sequence cannot leave a prefix eligible for a future commit.
            self._buffer.clear()
            self._transfer = None
            raise ValueError("Invalid or stale transfer") from None

    def _chunk(self, event: dict) -> list[dict]:
        kind = CHUNKS[event["type"]]
        id, count, index = event["id"], event["count"], event["index"]
        if (not isinstance(id, str) or not id or type(count) is not int or type(index) is not int
                or not 0 <= index < count <= LIMITS[kind]):
            raise ValueError
        if kind == "update":
            if _revision(event["state_revision"]) != self.state_revision:
                raise ValueError
        elif self._requested != (kind, id):
            raise ValueError
        if (kind, id, count, index) != (self._transfer or (kind, id, count, 0)):
            raise ValueError
        chunk = base64.b64decode(event["data"], validate=True)
        if not chunk or len(self._buffer) + len(chunk) + count - index - 1 > LIMITS[kind]:
            raise ValueError
        self._buffer.extend(chunk)
        if index + 1 < count:
            self._transfer = kind, id, count, index + 1
            return []

        data = bytes(self._buffer)
        if kind != "attachment":
            decoded = json.loads(data.decode("utf-8"))
            if not isinstance(decoded, dict if kind == "update" else list):
                raise ValueError
            data = _encode(decoded, LIMITS[kind])
        if kind == "update":
            if _revision(decoded.get("state_revision", self.state_revision + 1)) != self.state_revision + 1:
                raise ValueError
            self.state_revision += 1
            self.snapshot = data
        else:
            self._requested = None
            self._completed = kind, id, data
        self._buffer.clear()
        self._transfer = None
        return [{"type": f"memory.{kind}.ack", "id": id, "state_revision": self.state_revision}]

    def _report(self, samples: list) -> None:
        if not isinstance(samples, list) or not samples:
            raise ValueError
        # Commit only complete reports. Keep running counts and means, never raw samples.
        summary = self.telemetry.copy()
        for sample in samples:
            if not isinstance(sample, dict) or not sample:
                raise ValueError
            for name, value in sample.items():
                if name not in STAGES or type(value) not in (int, float) or not math.isfinite(value) or value < 0:
                    raise ValueError
                count, mean = summary.get(name, (0, 0.0))
                summary[name] = count + 1, mean + (value - mean) / (count + 1)
        self.telemetry = summary
