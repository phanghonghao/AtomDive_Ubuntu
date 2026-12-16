"""Probe overlap, task replacement and bounded visual history on a live Basalt connection."""
import argparse
import asyncio
from contextlib import nullcontext
from itertools import pairwise
from pathlib import Path

from aiohttp import ClientSession
from demo import TARGETS, URL, Demo, click_pixel, png, require, screen
from PIL import ImageDraw

RED_GOAL = ("Click the center of the red button on each new screen. While a click is in progress, "
            "wait. Ignore blue markers. This is a continuous task.")
GREEN_GOAL = ("Wait until a green square appears, then click its center. Ignore red and blue. "
              "If there is no green square, wait. This is a continuous task.")
GREEN = (0, 190, 60)
FULL = [0, 0, 1000, 1000]


class Probe(Demo):
    async def update(self, goal: str) -> None:
        await self.send({"type": "session.update", "session": {"instructions": goal}})
        await self.expect("session.updated")

    async def frame(self, marker: int | None = None, *, green: bool = False) -> int:
        image = screen(TARGETS[self.scene])
        if marker is not None:
            ImageDraw.Draw(image).rectangle((marker, 200, marker + 28, 228), fill=GREEN if green else "blue")
        await self.ws.send_bytes(png(image))
        self.packets.append(self.scene)
        n = len(self.packets)
        self.trace("->", {"type": "png", "packet": n, "target_px": TARGETS[self.scene],
                          "marker_x": marker, "green": green})
        return n

    async def run(self) -> None:
        await self.expect("session.created")
        await self.update(RED_GOAL)
        first = await self.frame()
        full = await self.expect("input_video_frame.encoded", frame_id=first)
        pending = await self.click()  # The simulated executor sends started, but not completed yet.
        second = await self.frame(380)
        patch = await self.expect("input_video_frame.encoded", frame_id=second)
        require(full["region"] == FULL and patch["region"] != FULL
                and patch["visual_tokens"] < full["visual_tokens"], "Expected a cheaper local update")
        await self.expect("inference.started", frame_id=second, executing=pending)
        await self.expect("inference.done", frame_id=second, status="completed")
        await self.ack(pending, "completed")

        # Replace the goal during a real decode. The old task must not issue a click.
        self.scene = 1
        old = await self.frame()
        await self.expect("inference.delta", frame_id=old)
        await self.update(GREEN_GOAL)
        self.scene = 0
        start = await self.frame()
        await self.expect("inference.started", frame_id=start)
        ahead = await self.frame(300)
        await self.expect("inference.done", frame_id=start)
        overlapped = ahead in self.encoded
        await self.expect("agent.waiting", frame_id=ahead)

        # Pace subsequent changes by decisions so the latest-frame mailbox cannot skip the budget test.
        for i in range(12):
            n = await self.frame(300 + (i + 1) * 9)
            await self.expect("agent.waiting", frame_id=n)
        final = await self.frame(408, green=True)
        event = await self.expect("action.created", frame_id=final)
        x, y = click_pixel(event["action"])
        require(408 <= x <= 436 and 200 <= y <= 228, f"Missed the new green square: {(x, y)}")
        await self.ack(event["action_id"], "started")
        await self.ack(event["action_id"], "completed")
        await self.send({"type": "session.stop"})
        await self.expect("session.stopped", frames=final)

        require(old not in self.results, "Obsolete task completed after replacement")
        history = [self.results[n] for n in range(start, final + 1)]
        for index, result in enumerate(history, 1):
            require(0 < result["views"] <= 10 and 0 < result["visual_context"] <= 4096
                    and result["evicted"] + result["views"] == index, f"Invalid history: {result}")
        require(any(a["evicted"] > 0 and b["evicted"] == a["evicted"] and b["reused"] >= a["prompt_tokens"]
                    for a, b in pairwise(history)), "Expected prefix reuse after eviction")
        print(f"PASS: {full['visual_tokens']} -> {patch['visual_tokens']} visual tokens during action; "
              f"next view encoded before previous decision ended: {overlapped}; "
              f"{history[-1]['evicted']} views evicted; prefix reused; green click at {(x, y)} px.")


async def main(url: str, output: Path | None) -> None:
    with output.open("x", encoding="utf-8") if output else nullcontext() as log:
        async with asyncio.timeout(120), ClientSession() as client, client.ws_connect(url) as ws:
            await Probe(ws, log).run()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", default=URL)
    parser.add_argument("--output", type=Path, help="New JSONL file for the event trace")
    args = parser.parse_args()
    asyncio.run(main(args.url, args.output))
