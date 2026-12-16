# Qwen4 window benchmark

[Replay the trials](index.html#compare) ·
Timed: [MP4](assets/qwen4-dynamic.mp4) / [JSONL](assets/qwen4-dynamic.jsonl) / [JPEGs](assets/qwen4-dynamic.zip) ·
File list: [MP4](assets/qwen4-desktop.mp4) / [JSONL](assets/qwen4-desktop.jsonl) / [JPEGs](assets/qwen4-desktop.zip) ·
Static: [MP4](assets/qwen4-static.mp4) / [JSONL](assets/qwen4-static.jsonl) / [JPEGs](assets/qwen4-static.zip)

This measures **text goal to last correct mouse-up in one isolated Mac window**.
It is not voice-to-desktop latency. A fresh planner gets an already connected service.
The timer starts when the board is ready, before goal delivery and the first capture.
Network, model inference, waiting, planner decisions, protocol acknowledgements and intermediate
steps count. Connection setup, speech, human approval and global OS injection do not.
Neither a model's `done` nor a successful tool call earns a point.

## Why no native DSH or Codex scores?

The DSH (DeepSeek Harness) and Codex computer-use tools both initialized, but each
requested app-specific access to `AtomDiveBench`. Neither received that grant for this
experiment. No timed trial started, so neither contributes a success, failure or latency.
Using one Qwen4 planner with different native capture and input tools would be a separate
driver comparison, not an end-to-end test of either product's own planner.

The [serial screenshot loop](index.html#evidence) illustrates the order of operations.
It was not a benchmark arm. Freefall keeps a background watcher, even with the Local policy.
The [synthetic target trace](assets/loop-trace.jsonl) is a separate run of `demo.py`,
not a timed benchmark trial or the Live speech recording.

## Timed signals

Standard Qwen4-35B-A3B NVFP4, RTX 5070 Ti at **300 W**. Compare at the **same**
sampling rate first. The experimental Freefall arm changes only the local answer
to the native watcher's replanning question. No second model is involved.

| Sampling | AtomDive | Freefall replan | Freefall Local | Both won, AtomDive vs replan | Paired P50 ms, AtomDive / replan |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 Hz | 20/60 | 3/60 | 2/60 | 3 | 1333.2 / 1747.7 |
| 4 Hz | 42/60 | 11/60 | 6/60 | 11 | 843.2 / 836.1 |
| 8 Hz | 44/60 | 14/60 | 3/60 | 14 | 613.8 / 759.1 |
| All rates | 106/180 (58.9%) | 28/180 (15.6%) | 11/180 (6.1%) | 28 | See individual rates |

At 8 Hz AtomDive was faster on all 14 shared successes (median paired lead 143.7 ms).
That subset has **eight flashes and six jumps**, no relays or memory tasks. Across each
planner's own successes, the P50s reverse (1,030.2 vs 759.1 ms) in part because only
AtomDive finished the longer relays. The P95s were 3,574.5 vs 1,810.5 ms respectively.
At 4 Hz vs 8 Hz AtomDive caught all 12 memory signals at each rate but succeeded only
5 vs 4 times. A higher sampling rate does not guarantee a better outcome.

| 8 Hz task | AtomDive | Freefall replan | Freefall Local |
| --- | ---: | ---: | ---: |
| Timed flash | 19/24 | 8/24 | 3/24 |
| Moving target | 9/12 | 6/12 | 0/12 |
| Flash memory | 4/12 | 0/12 | 0/12 |
| Three-signal relay | 12/12 | 0/12 | 0/12 |

Across the three rates, the experimental arm interrupted **126/180 trials**; 102 made a
subsequent request. All 24 without a later request timed out, 19 after starting with
`wait 10000`. Local made just one planning request on 94 trials, versus 68 with replanning.
No first call reported prefix reuse in the 540 trials. Later calls **did** reuse tokens:
274/280 for AtomDive, 71/196 for Freefall replan and 32/122 for Local. The routes share
an engine. These counts do not isolate any speedup from caching, transport or cancellation.

## File-list workflows

These are two controlled AppKit mockups at 8 Hz, not a test of a full desktop or of
file access. Same standard model and RTX 5070 Ti at **300 W**.

| Task | AtomDive | Freefall replan | Freefall Local | Both won, AtomDive vs replan | Paired P50 ms, AtomDive / replan |
| --- | ---: | ---: | ---: | ---: | ---: |
| Banner shifts the list | 11/12 | 6/12 | 0/12 | 6 | 835.2 / 881.4 |
| Preview unlocks | 10/12 | 1/12 | 1/12 | 1 | 847.3 / 863.6 |
| All | 21/24 | 7/24 | 1/24 | 7 | 843.5 / 863.6 |

The replan watcher interrupted 19 trials and 16 made another request. No first request
reported prefix reuse. The only Local win was **not** shared: compare file-list #26 with
#20 and #32. Local waited 2 s and clicked in time. Both other planners timed out;
AtomDive requested a 5 s wait despite a 2.5 s opportunity. In #52 AtomDive captured
the banner but clicked the original row. Only seven pairs succeeded together under
AtomDive and replan, too few to make a general desktop latency claim.

## What happens on a fixed screen?

Freefall was faster on **73 of 88** shared successes. AtomDive finished more tasks,
particularly the two- and three-page ones. These are separate observations. The table
uses only the same case and pass for latency, but **all attempts** for success.
The common model was standard Qwen4-35B-A3B NVFP4 on an RTX 5070 Ti at **300 W**.

| Static task | AtomDive | Freefall Local | Both won | P50 ms, AtomDive / Freefall | Paired difference ms | AtomDive ACK ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Red tile | 23/24 | 24/24 | 23 | 369.9 / 346.9 | +14.8 | 3.8 |
| Read a label | 24/24 | 24/24 | 24 | 375.6 / 347.4 | +8.7 | 3.6 |
| Two pages | 24/24 | 21/24 | 21 | 858.0 / 857.7 | +32.4 | 12.2 |
| Three pages | 24/24 | 20/24 | 20 | 1324.9 / 1315.5 | +45.8 | 21.7 |
| All | 95/96 | 89/96 | 88 | 454.3 / 439.4 | +16.6 | 5.0 |

The difference is the median of individual AtomDive minus Freefall times, **not** a
subtraction of column medians. The last column sums each task's proposal-to-`started`
receipt intervals and intermediate mouse-up-to-`completed` receipt intervals, then takes
the median. It includes local handling. No final completion receipt is timed. It cannot
explain the whole difference: three-page paired differences shifted from −7.3 to +134.5 ms
between passes. We did not run an arm without ACKs. Watch static #88 for the lone AtomDive miss:
the model said bottom left and clicked top left.

## What changes

| Task | Clock and scoring |
| --- | --- |
| Moving target | Red starts visible, jumps once at 155–325 ms and expires at 1,350 ms. A click must hit the current tile, including before the jump. |
| Timed flash | Red appears after a variable delay and lasts 400, 650, 900 or 1,250 ms. It must still be lit at mouse-up. |
| Flash memory | Red lasts 160, 220 or 300 ms. Its tile remains valid for 1,450 ms after it goes dark. |
| Relay | Three different positions, 1,100 ms each. Click once per interval in order. A hit blanks the tile but does not advance the clock. |
| Layout shift | A sync banner moves all three file rows down one slot at 145–345 ms. Click Preview for the named report in its current row before 2,500 ms. A correct pre-shift click also counts. |
| Async preview | Preview is disabled while the named file is processing. It unlocks at 290–1,140 ms for 2,500 ms. Early clicks fail. |
| Static controls | Click red, read a label, or follow two or three labels across screens. Capture on demand. Eight seconds per task. |

The file list is a simulated workflow, not Finder or a browser. Each report and each row
is targeted equally often. The first wrong click ends a task. All timed tasks except memory allow 350 ms after expiry
to observe late input, never to earn credit. `stale` means the click landed at an expired
position, not necessarily that a particular model request caused the error. A random hit
counts as a window success; check which frames the planner actually requested.

The [AppKit fixture](../tests/realtime/bench/Board.swift) advances on system uptime,
including between samples. It rechecks time at snapshot and mouse-up. The 768 × 480 board
is an NSView. Only it receives the synthetic mouse events. Only it supplies planner JPEGs.
ScreenCaptureKit records the board **and** its separate title and verdict strips, with no
microphone, desktop or system audio. Use the JSONL for precise timing, not the video frame rate.

## Configuration

- December 16, 2026. Mac arm64, macOS 27.3. Linux x64, RTX 5070 Ti at **300 W**,
  driver 595.112.07. Same loaded engine for every arm, expert placement 13.1 GiB GPU,
  6.5 GiB RAM, 0 GiB SSD. One trial at a time. Local port forwarded to the same GPU.
- [Basalt Realtime](https://github.com/thuasta/AtomDive/tree/cfb2679c41ee683cc03c950e9073163158be08df)
  `v0.8.0-rt.1`. Engine SHA256
  `1fdb5f84289a67e703add4ab7c04630fc7b9697ef357ea162d9eea73a41d8e19`.
- Standard `Qwen4-35B-A3B-NVFP4.basalt`, SHA256
  `09bc931b1a7b8e2544fcc2b9d8c567f72e778fd4b4cbad0d7c21f7a74e3d07c0`.
  Alias `Qwen4-35B-A3B`, NVFP4 KV, temperature 0, reasoning `none`, 768-token limit,
  normalized 0–1000 coordinates. Identical source images for identical board states,
  **not** identical prompts, histories, model-side pixels or action formats.
- AtomDive uses the [Realtime session](../serve/realtime/session.py) over WebSocket,
  including `started` acknowledgement, visual history, click feedback and decode cancellation.
  The [Mac capture limit](../client/Sources/Desktop.swift) and [RTC sampler](../serve/realtime/rtc.py)
  are 8 fps. Here a benchmark clock supplies the JPEG stream, not the full RTC client.
- [Freefall](https://github.com/walidboulanouar/freefall/tree/e369e3ecf6733df6e6de389d2050f487c8f361cf)
  uses its `Brain`, `FrameRing`, `ChangeGate`, `OpenAICompatibleProvider`, `SafetyGate` and
  `Executor` with `BrainConfig.dry_run=False` and a non-injecting sink. Both planners omit OS
  hover delays. Model-requested waits still count. No AX tree; Freefall can inspect image crops.
  Both timed suites use `ChangeGate` on the Freefall side. In static controls both planners get an explicit
  refresh at each page change. There is no heartbeat to recover small text-only changes.
- Freefall **Local** (`freefall`) uses the [local decider](https://github.com/walidboulanouar/freefall/blob/e369e3ecf6733df6e6de389d2050f487c8f361cf/src/freefall/decide/local.py#L240).
  It avoids a second model but sets `needs_replan` to 0.1, below the
  [0.6 interrupt threshold](https://github.com/walidboulanouar/freefall/blob/e369e3ecf6733df6e6de389d2050f487c8f361cf/src/freefall/brain/loop.py#L1549).
- Freefall **replan on change** (`change`) is an experimental ablation. It returns **1.0**
  only when the native watcher asks `needs_replan`. It leaves other decisions, prompts,
  risk checks, executor and waits unchanged. Both use the six-turn `BrainConfig` limit,
  not the [Drive limit of ten](https://github.com/walidboulanouar/freefall/blob/e369e3ecf6733df6e6de389d2050f487c8f361cf/src/freefall/config.py#L169).
  `early_max_turns` is counted as a failure. Neither arm runs a second decider model.

Freefall's [ordinary capture setting](https://github.com/walidboulanouar/freefall/blob/e369e3ecf6733df6e6de389d2050f487c8f361cf/src/freefall/config.py#L181)
is 4 fps. Its [Qwen Live backend](https://github.com/walidboulanouar/freefall/blob/e369e3ecf6733df6e6de389d2050f487c8f361cf/src/freefall/live/qwen.py#L34)
caps a different speech path at 1 fps. The 1 Hz sweep does **not** run that backend.

## Did replanning actually happen?

The [watcher](https://github.com/walidboulanouar/freefall/blob/e369e3ecf6733df6e6de389d2050f487c8f361cf/src/freefall/brain/loop.py#L1520)
checks every 100 ms and can skip small changes or changes just after an action. A changed
frame is not a decision. An interrupt sets a flag; it does not by itself wake an
[executor already sleeping](https://github.com/walidboulanouar/freefall/blob/e369e3ecf6733df6e6de389d2050f487c8f361cf/src/freefall/act/executor.py#L88).
The replay counts trials with an interrupt and those with a later planning request separately.

- Dynamic #3, #9 and #15 show one matched 8 Hz jump. Local saw the change but clicked the
  old tile at 346 ms. AtomDive cancelled at 275 ms and hit at 598 ms. The experimental
  Freefall watcher interrupted at 308 ms, requested frame 3 at 312 ms and hit at 762 ms.
- Dynamic #23 shows the opposite: `wait 10000` at 336 ms, an interrupt at 1,013 ms,
  no second request, timeout. Dynamic #202, #320 and #534 reached the six-turn limit after
  already missing the first relay signal.

## Reading the evidence

The [runner](../tests/realtime/bench/compare.py) uses seed 44 for 30 signal schedules at
1, 4 and 8 Hz (540 trials), 45 for 12 file lists at 8 Hz (72), and 42 and 43 for 48
static cases (192). Each arm warms up once per suite. Each case has two passes with
the arm order reversed. Static cases alternate AB / BA. Timed cases rotate three arms
in blocks of six different cases, separating identical first prompts. Rates rotate across
signal cases. An adjacent-arm pilot reused 1,566 of 1,571 prompt tokens on the next arm's
first call; it was discarded before starting this schedule.
These are warm single-machine trials, not a cold engine speedup claim or independent users.
The 8 vs 4 view matches the same case and pass across rates; it is a subset, not extra trials.

- Success is hits / **all attempts**. P50 is the median of successful task times. P95 uses
  nearest rank. Paired P50 only includes matching cases and passes where both succeeded.
  Small groups often have P95 equal to the slowest success. No successes means N/A.
- `schedule` lists the planned onset, any jumps, and expiry in milliseconds. `transitions`
  records observed display state changes. `frames` records captured source pixels and their
  SHA256. File names inside the ZIP are `<sha256>.jpg`. `visible` is the zero-based tile
  or physical button slot, `-1` when no signal is visible.
- `requests[].frame` is a one-based index into `frames`: the Realtime `inference.started`
  frame or the primary image of a Freefall planner request. A request may still be cancelled.
  Captured/submitted counts require the **new** position for jumps and shifts, the enabled
  state for previews, **all three** relay signals or the one flash for flash and memory.
  This does not establish that the model recognized the signal.
- `engine` in both timed suites contains consecutive request IDs and token, reuse and finish
  metrics from the shared server. The runner polls after each scored trial, not during it.
- `actions` lists proposals or executor commands; `trace` includes planner and cancellation
  events. `events` are actual window hits, with coordinates and verdict. `ms` is trial elapsed time.
  `video_s` and `result_s` index the continuous recording; the 400 ms verdict hold is outside scoring.

## Reproduce

Use macOS with the macOS 26+ SDK, `uv`, a clean Freefall checkout and a running
[Realtime server](realtime.md#start-the-server) with the above alias and KV format on local
port 8080. Add `--kv nvfp4 --ple-io direct --max-context 1048576` to the server example.
Keep the service dedicated to one run. On the GPU host run `sha256sum` on the actual loaded
pack and engine. Set `PACK_SHA256` on the Mac to that measured pack digest. The alias and KV
format are checked online; the digest is an operator attestation, not inferred from an alias.
Run from the AtomDive checkout. Use a new output stem per collection.

```sh
git clone https://github.com/walidboulanouar/freefall ../freefall
git -C ../freefall switch --detach e369e3ecf6733df6e6de389d2050f487c8f361cf
export PYTHONPATH="$PWD/../freefall/src"
out=$(mktemp -d)
app="$out/AtomDiveBench.app"
board="$app/Contents/MacOS/AtomDiveBench"
mkdir -p "$app/Contents/MacOS"
cp tests/realtime/bench/Info.plist "$app/Contents"
swiftc -O tests/realtime/bench/Board.swift -o "$board"
codesign --force --sign - "$app"
for suite in static dynamic desktop; do
  flag=""
  if [ "$suite" != static ]; then flag="--$suite"; fi
  uv run --no-project --python 3.12 --with httpx --with pillow --with aiohttp --with websockets --with msgpack \
    python tests/realtime/bench/compare.py --board "$board" --pack-sha256 "${PACK_SHA256:?}" \
    $flag --record --output "$out/qwen4-$suite.jsonl" || break
done
```

Add `--smoke` to collect or verify a short diagnostic run. The measured environment used
Python 3.12.15, httpx 0.29.0, Pillow 13.0.0, aiohttp 3.14.5, websockets 17.4 and msgpack 1.2.4.
Offline verification uses the Python 3.11+ standard library. It checks matching, coordinates, scoring,
event ordering, image hashes, recording presence and video markers. Without `ffprobe` it warns
and skips only the MP4 duration check. The optional `--index` writes compact
replay markers for local `file:` viewing without fetching JSONL.

```sh
python3 tests/realtime/bench/test_compare.py
python3 tests/realtime/bench/compare.py --summary docs/assets/qwen4-dynamic.jsonl \
  docs/assets/qwen4-static.jsonl docs/assets/qwen4-desktop.jsonl
```
