"""Frame identity and approval checks for the Ubuntu Realtime client."""

from collections import deque
from dataclasses import dataclass


@dataclass(frozen=True)
class Rectangle:
    x: int
    y: int
    width: int
    height: int

    def contains(self, x: int, y: int) -> bool:
        return self.x <= x < self.x + self.width and self.y <= y < self.y + self.height

    def point(self, x: int, y: int) -> tuple[int, int]:
        return self.x + round(x * (self.width - 1) / 1000), self.y + round(y * (self.height - 1) / 1000)


@dataclass(frozen=True)
class Frame:
    display: Rectangle
    excluded: Rectangle | None
    fingerprint: bytes


@dataclass
class Proposal:
    action_id: str
    frame: Frame
    x: int
    y: int
    expires: float
    approved: bool = False

    @property
    def target(self) -> tuple[int, int]:
        return self.frame.display.point(self.x, self.y)

    def matches(self, frame: Frame, now: float) -> bool:
        return frame == self.frame and now < self.expires


class Actions:
    """Match accepted video frames to captures in WebSocket order."""

    def __init__(self) -> None:
        self.awaiting_acceptance: deque[Frame] = deque()
        self.frames: dict[int, Frame] = {}
        self.last_frame_id = 0
        self.proposal: Proposal | None = None

    def accepted(self, frame_id: int) -> None:
        if type(frame_id) is not int or frame_id != self.last_frame_id + 1 or not self.awaiting_acceptance:
            raise ValueError("Unexpected frame acknowledgement")
        self.last_frame_id = frame_id
        self.frames[frame_id] = self.awaiting_acceptance.popleft()
        if len(self.frames) > 128:
            del self.frames[next(iter(self.frames))]

    def propose(self, event: dict, now: float) -> Proposal:
        if self.proposal is not None:
            raise ValueError("Previous proposal is still pending")
        action = event.get("action")
        if not isinstance(action, dict) or action.get("type") != "click":
            raise ValueError("This client can only left-click. Perform other input manually, then start sharing again.")
        number = event.get("frame_id")
        frame = self.frames.get(number) if type(number) is int else None
        if frame is None:
            raise ValueError("The proposal refers to an expired screen image")
        x, y = action.get("x"), action.get("y")
        if any(type(point) is not int or not 0 <= point <= 1000 for point in (x, y)):
            raise ValueError("The click is outside the shared display")
        if frame.excluded is not None and frame.excluded.contains(*frame.display.point(x, y)):
            raise ValueError("The click is inside the client controls")
        proposal = Proposal(event["action_id"], frame, x, y, now + 12)
        self.proposal = proposal
        return proposal

    def take(self, action_id: str) -> Proposal | None:
        if self.proposal is None or self.proposal.action_id != action_id:
            return None
        proposal, self.proposal = self.proposal, None
        return proposal
