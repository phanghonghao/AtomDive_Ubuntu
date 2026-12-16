# DSH and Codex native window tools

[Replay](index.html#native) · [MP4](assets/qwen4-native.mp4) ·
[JSONL](assets/qwen4-native.jsonl) · [Native screenshots and planner JPEGs](assets/qwen4-native.zip)

**One planner, two capture and input paths.** A serial Qwen4 loop uses the actual
computer-use tools of DeepSeek Harness (DSH) and Codex. Neither product's own planner
is part of this test. Do not rank these results against the [804 planner trials](realtime-benchmark.md):
those use a different input sink, planner prompts and sampling strategy.

## Results

Qwen4-35B-A3B NVFP4, RTX 5070 Ti at **300 W**. Success counts include every attempt.
Latency columns are in milliseconds. P50 and nearest-rank P95 use each tool's own successes.
The difference is the median of DSH minus Codex for the *same case and pass*, only when
both succeeded. It is not a subtraction of medians.

| Tool | Static | Timed signals | File lists | All tasks | Success P50 / P95 | Capture P50 / P95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| DSH | 91/96 | 13/60 | 0/24 | 104/180 (57.8%) | 1395.9 / 2868.0 | 312.4 / 493.7 |
| Codex | 94/96 | 3/60 | 1/24 | 98/180 (54.4%) | 1811.3 / 4314.8 | 305.4 / 470.4 |

Capture times cover every screenshot call, including failed trials. The two tools
succeeded on 92 of the same trials, with a median difference of −416.3 ms. **89 of
those 92 were static.** The aggregate largely reflects this task mix, not a general
ranking of desktop agents.

## Static results

| Task | DSH | Codex | DSH P50 / P95 | Codex P50 / P95 | Both | Paired difference |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Red tile | 22/24 | 23/24 | 743.7 / 931.7 | 769.0 / 994.3 | 21 | −35.2 |
| Label | 23/24 | 24/24 | 751.3 / 920.5 | 790.4 / 1072.0 | 23 | −31.4 |
| Two pages | 24/24 | 24/24 | 1568.1 / 1772.5 | 2363.6 / 2973.0 | 24 | −778.7 |
| Three pages | 22/24 | 23/24 | 2451.7 / 3624.0 | 4020.1 / 5666.2 | 21 | −1408.9 |
| All static | 91/96 | 94/96 | 1420.6 / 2868.0 | 2061.0 / 4314.8 | 89 | −615.0 |

The single-click gaps are much smaller than the multi-page gaps. On successful static
tasks, the median interval from an intermediate mouse-up to the next capture request
was **1.3 ms** for DSH (68 intervals) and **621.7 ms** for Codex (70). These intervals
span the fixture and Python clocks, so very small differences include IPC jitter.
In #11, the first mouse-up arrived at 806 ms, but the Codex click tool returned at
1,424 ms. Only then did the next screenshot start. The last mouse-up at 3,676 ms ends scoring, not the last
tool return at 4,273 ms. This shows where time was spent in this serial loop, not why
the tool waited. In #10 the planner returned (18, 71) on the 0..1000 scale and the
window received (14, 34) in points. A bad aim still counts as a failure.

## Timed signals

Same GPU at **300 W**, on demand. Columns use the same units and pairing as above.

| Task | DSH | Codex | DSH P50 / P95 | Codex P50 / P95 | Both | Paired difference |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Timed flash | 3/24 | 0/24 | 1623.3 / 2029.5 | N/A | 0 | N/A |
| Moving target | 2/12 | 1/12 | 898.8 / 983.3 | 1049.5 / 1049.5 | 1 | −235.2 |
| Flash memory | 7/12 | 2/12 | 1343.5 / 1829.1 | 1605.8 / 1827.3 | 2 | −285.6 |
| Three-signal relay | 1/12 | 0/12 | 4115.7 / 4115.7 | N/A | 0 | N/A |
| All signals | 13/60 | 3/60 | 1393.5 / 4115.7 | 1384.3 / 1827.3 | 3 | −235.2 |

Only three common successes. Do not interpret their timings as a general speed ranking.
DSH recorded 23 timeouts, 18 stale clicks, five misses and one early `done`; Codex
recorded 31 timeouts, 16 stale clicks and ten misses. Qwen4 requested an initial wait
of at least one second on 16 DSH trials and 25 Codex trials. None succeeded. The planner
and serial loop both matter here, not just the speed of the screenshot tool.

In #195 and #201, the red tile moved from bottom right to bottom left at about 159 ms.
The DSH image that reached Qwen4 showed the **new** position; the Codex image still
showed the **old** one. Both clicks matched their images. The earlier click (Codex,
950 ms) missed; the later click (DSH, 983 ms) hit. Both screenshot calls returned
after the move. A tool's return timestamp alone cannot tell us what the model saw.

In #246 the last DSH relay hit arrived at 4,116 ms, just before the 4,151 ms expiry.
It accounts for the entire long tail at P95 in this small group. The Codex P95 is also
its slowest success, a memory task, not a relay.

## File lists

These are simulated file lists in the test window, not operations on real files.

| Task | DSH | Codex | DSH P50 / P95 | Codex P50 / P95 | Both |
| --- | ---: | ---: | ---: | ---: | ---: |
| Layout shift | 0/12 | 0/12 | N/A | N/A | 0 |
| Async preview | 0/12 | 1/12 | N/A | 1795.2 / 1795.2 | 0 |

All 24 layout-shift attempts took one screenshot and clicked the previous row.
On async preview, Qwen4 asked to wait two or three seconds on 23 of 24 attempts:
19 timed out and four clicked after expiry. In the only success (#330, Codex),
`wait 0` triggered a second capture at 865 ms. It showed the enabled **Budget notes**
button. The window received the click at 1,795 ms. On the same case (#336, DSH),
Qwen4 chose `wait 2000` and the click arrived at 3,531 ms, after the 3,300 ms cutoff.
One success cannot establish a latency distribution or isolate a tool advantage.

## Protocol

- Same [hardware, engine and standard weight pack](realtime-benchmark.md#configuration):
  RTX 5070 Ti at **300 W**, Qwen4-35B-A3B NVFP4, temperature 0, reasoning `none`,
  768 output tokens. One shared HTTP endpoint, one task at a time.
- The [fixture](../tests/realtime/bench/Board.swift) runs with `--native-input`. This disables
  its synthetic `frame` and `click` commands. A person approves access to `AtomDiveBench`
  for each MCP session. No other app is a target. No audio or desktop recording.
- DSH takes a screenshot of the selected window and clicks it. Codex `get_app_state`
  returns an image and app state. The adapter checks the bundle, PID and window title,
  discards the text, then addresses `click` by **bundle ID**, not window ID.
  Keep only one copy of the fixture open. Tool versions are in `tool` on each row.
- The [shared planner](../tests/realtime/bench/native_compare.py) crops out the 88-point
  header and 52-point footer and resizes the remaining board to 768 × 480 at JPEG quality 90.
  Apart from fixed instructions, a request contains the goal, prior actions and current image only. No accessibility
  tree, target positions, timers or verdicts. The two capture tools can return different pixels.
- Both loops are serial and **on demand**. A `wait` requests another screenshot after the
  specified delay, including zero. Clicks use 0..1000 coordinates. Another capture waits
  for the tool to return and the window to acknowledge input. No background sampling,
  automatic replanning or in-flight cancellation.
- The clock starts when the window is ready. A success ends at the window's last correct
  `mouseUp`, even if the final tool response arrives later. Earlier tool waits count.
  App launch, consent, connection setup and the verdict hold are outside scoring.
  A timeout can be logged after the deadline while a pending call drains. It never earns credit.
- The [tasks and deadlines](realtime-benchmark.md#what-changes) are unchanged. Seeds 42/43
  produce 48 static cases, 44 produces 30 signal cases and 45 produces 12 file lists.
  Each driver runs six different cases before swapping. Block order alternates AB/BA
  and reverses in pass two. One warm-up per tool. No calibration clicks or pilot runs count.
- A pilot exposed interference when switching tools immediately after a click. One DSH
  to Codex switch took 4,891 ms for the next capture after a 0.4 s gap, versus 219 ms
  after 5.5 s. The cause was not isolated. Both switch directions therefore get a fixed
  5.5 s pause **before** the next reset. No delay is subtracted within a trial.

## Check the evidence

The 17 min 57.5 s window recording covers 360 trials, with 634 screenshots, 615 consecutive
engine requests and 443 mouse-ups. All 615 requests reported zero reused prompt tokens.
The archive deduplicates images by content. Nineteen captures did not lead to a model
request before the deadline. The recording shows the window, not the exact pixels
returned by the tools; use the archived JPEGs to check individual observations.

`frames[].ms` and `returned_ms` bracket each screenshot call, not the OS exposure time.
`raw_sha256` names the original image (`.raw`, WebP for DSH or JPEG for Codex), `sha256`
the cropped JPEG (`.jpg`). Each `requests[].frame` points to the corresponding JPEG
using a one-based index. `requests` records model calls and raw decisions. `engine` comes
from the server after scoring. `trace` records native click dispatch, return and receipt
read times. `events` are the AppKit window's own mouse-up timestamps, relative to reset.
`video_s` and `result_s` locate the task in the uninterrupted recording.

From the checkout, use Python 3.12 and Pillow 12.3.0 for byte-for-byte JPEG regeneration.
With `ffprobe` installed the verifier also checks the duration of the MP4.

```sh
python3 tests/realtime/bench/test_compare.py
uv run --no-project --python 3.12 --with pillow==12.3.0 \
  python tests/realtime/bench/native_compare.py --summary docs/assets/qwen4-native.jsonl
```

Use `--index docs/assets/qwen4-native.js` with `--summary` to regenerate the offline replay index.

## Collect a new run

Use the [same server and signed fixture build](realtime-benchmark.md#reproduce), without
running `compare.py`. Freefall is not needed. The [native adapter](../tests/realtime/bench/native_cua.py)
requires a Mac with screen capture and accessibility access, a DSH home with the `cua-mcp`
profile, and a Codex Computer Use MCP session launched by its authenticated host. The host
must read JSON-RPC lines from `requests.fifo` and write replies to `responses.fifo` in a
private directory (mode 0700, FIFOs 0600). A standalone shell cannot supply host authentication.
Both sessions must request app access interactively. Do not use a saved blanket grant.

```sh
uv run --no-project --python 3.12 --with pillow==12.3.0 --with aiohttp==3.14.5 \
  python tests/realtime/bench/native_compare.py --board "$board" --pack-sha256 "${PACK_SHA256:?}" \
  --dsh-home "${DSH_HOME:?}" --codex-pipes "${CODEX_PIPES:?}" --output "$out/qwen4-native.jsonl"
```

Use a fresh output stem. Add `--smoke` on both collection and verification for a short run.
Leave the window open and untouched. Missing or mismatched mouse-up receipts abort collection.
