# Continuous video and action sessions

Give Basalt a text goal, keep sending video, and receive one proposed UI action at a time.
The client owns execution and reports what happened. Basalt does not capture the desktop,
inject input, or process audio. This is a Basalt event protocol, not a chat streaming adapter.
See [Desktop tools and Live](realtime-desktop.md) for client permissions, the two transports
used by the macOS app and the incremental speech protocol.

## Start the server

Use a vision-capable model with its projector and structured output support. Realtime is off
by default. The Linux x64 archive contains the upstream v0.8.0 binaries, the Python server
and its lock file. It does not include a model, GPU libraries or a Python environment.
Check [platform requirements](platforms.md). Keep the CUDA 13 library directory on
`LD_LIBRARY_PATH` if not already found by the system loader. From a fresh checkout with
the engine built, or the extracted archive:

```sh
uv sync --frozen --python 3.12
uv pip install --python .venv/bin/python -r serve/realtime/requirements.txt
.venv/bin/python -m serve.server --engine-bin bin/basalt \
  --model MODEL.basalt --alias Qwen4-35B-A3B --vision dynamic \
  --host 127.0.0.1 --port 8080 --max-running 2 --realtime
```

Substitute the built engine and model paths. For an existing installation, install the
extra dependencies in its server environment and add `--realtime` to the Python server
command, keeping the model's usual engine options. An exact `uv sync` can remove extras.
Omit `--realtime` at startup to disable both routes. No separate model server is needed.

The routes use the existing API listener, require a loopback peer, check the server's
authorization policy and validate `Origin` when supplied. If an API key is configured,
send `Authorization: Bearer KEY` on the upgrade or offer. Keep the listener private.

## Connect the Mac

The sample clients and Mac relay expect a trusted loopback upstream without an API key.
Keep that API on `127.0.0.1` for either connection method.

**Paired LAN or VPN (current sources).** Install the current Realtime dependencies on
the GPU host. In a second interactive terminal, replace `GPU_PRIVATE_IP` with its specific
private address and leave the listener running:

```sh
.venv/bin/python -m serve.realtime.pair --host GPU_PRIVATE_IP
```

In the Mac app, open **连接、快捷键与指令… → 配对直连（局域网 / VPN）** and paste the
whole `ad1` line. It contains a **reusable secret**, not a one-time code. Share it privately.
The Mac pins the TLS certificate and stores the credential in Keychain. Only the authenticated
Realtime WebSocket is forwarded, not chat, HTTP or WebRTC endpoints. Default ports are
8443 (private listener) and 8080 (loopback upstream). Restrict 8443 to trusted peers.

For an unattended listener, run the same command with `--print-code` privately to retrieve
the code without starting another listener. Saving local-port mode forgets the pairing on
that Mac. To revoke all codes, stop the listener, remove its `token` file under
`~/.local/share/basalt-realtime/pair/`, restart it and pair trusted Macs again.

**Local port (including `v0.8.0-rt.1`).** A private tunnel is optional with the new build.
For SSH forwarding, run on the Mac:

```sh
ssh -N -L 127.0.0.1:8080:127.0.0.1:8080 user@gpu-host
```

Use the same alias and, for local mode, the forwarded port in the menu bar settings. The connection check
opens a real session; an HTTP response from `/v1/models` alone is insufficient.

## Connect Ubuntu X11

Use the [Ubuntu client preview](realtime-ubuntu.md) for a local text task with selected-display sharing and click approval.

## Try it without controlling a desktop

The app's red-button demo exercises the connection without screen or input permissions.
For the commands below use a **source checkout** (tests are not in the server archive)
and a second shell with the same environment.
The three live checks use synthetic images, real model decisions and no OS input.

```sh
export PYTHONPATH=.
P=.venv/bin/python
out=$(mktemp -d)
"$P" tests/realtime/demo.py --output "$out/motion.png"
"$P" tests/realtime/live.py --output "$out/history.jsonl"
"$P" tests/realtime/smoke_rtc.py --url http://127.0.0.1:8080
printf 'Traces: %s\n' "$out"
```

- `demo.py` pumps PNGs independently of decisions. It moves the target after `started`,
  sends a late completion, and moves it again during generation. It checks click positions,
  cancellation and KV reuse. It writes an annotated PNG and a sibling JSONL event trace.
- `live.py` changes a small region during an outstanding action, replaces the goal during
  decode, and exercises eviction and subsequent prefix reuse. Its trace path must be new.
  It also reports whether the next view was encoded before the preceding decision ended.
- `smoke_rtc.py` sends a video track and checks that the proposed click lands on the target.
  Run it on the **server host**. For the WebSocket probes use `--url` with a full `ws://` URL.

For deterministic session and transport tests without a model, run:

```sh
.venv/bin/python -m unittest discover -s tests/realtime -p '*_test.py' -q
```

## Connect

**WebSocket.** Open `ws://127.0.0.1:8080/v1/realtime?model=Qwen4-35B-A3B` using HTTP/1.1.
Use UTF-8 JSON text for control messages (512 KiB limit; field limits also apply).
After setting a task, send one complete JPEG or PNG per binary message, not a data URL,
movie file or JSON wrapper.
Each image is limited to 4 MiB, 12 million pixels and 16 to 8192 pixels per side. A TCP
port forward works for this transport. A socket with no incoming bytes for 90 seconds
expires; keep reading events and use ping frames during idle periods.

**WebRTC.** Offer one sending video track and one ordered data channel (for example,
`oai-events`). POST a fully gathered `application/sdp` offer to
`/v1/realtime/calls?model=Qwen4-35B-A3B`. Alternatively, send `multipart/form-data` with
`sdp` and an optional `session` JSON object containing initial settings. The request body
is limited to 256 KiB. Apply the `201 application/sdp` answer. Send and receive control
events as JSON strings over the data channel; frames come from the track, sampled at up
to 8 fps. Only `127.0.0.1` UDP host ICE candidates are accepted. No audio, trickle ICE,
STUN servers, TURN relays or LAN candidates. TCP forwarding alone cannot carry this media.
See `tests/realtime/smoke_rtc.py` for the loopback-only aiortc setup. Its aioice hooks
are process-wide; use a dedicated process.

Allow 20 seconds for opening. Sessions have a 30-minute lifetime. The server limits
concurrent WebSocket/offer handlers to eight and active RTC calls to eight. Slow readers
can be disconnected rather than silently losing action events. Reconnect with a new task
and a fresh full image; connections do not share a task history.

## Event loop

1. Wait for `session.created` with `session.id`, `session.model` and `session.mode`. Send the following
   message once per task and wait for `session.updated` before streaming frames. Skip this
   step if a task was already supplied in the multipart offer.

   ```json
   {"type":"session.update","session":{"mode":"agent","instructions":"Click the center of the red button on every new screen. Wait if there is no red button."}}
   ```

   Instructions must be nonblank, at most 40,961 UTF-8 bytes (32 KiB context, newline,
   8192 bytes of task text). An update **replaces** the task, cancels outstanding work and resets history,
   even if the text is unchanged. It does not change the model. Frames without an active
   task are ignored.

2. Keep the video producer and event reader independent. Do not wait for a decision per
   frame. `input_video_frame.accepted` assigns a connection-local integer `frame_id`;
   it does not mean the frame has been decoded or selected. Invalid images can produce
   `input_video_frame.rejected`. Duplicate and superseded frames may have no further events.

3. Only `action.created` proposes an executable action. For example:

   ```json
   {"type":"action.created","action_id":"a1","frame_id":1,"revision":1,"action":{"type":"click","x":220,"y":250}}
   ```

   A model decision is `{"say":"...","action":{...}}`. `say` is a short optional message to
   the user (0–140 characters; `""` when there is nothing to say) and is always present in
   the schema. When a valid decision has a non-empty `say`, the server emits `agent.say`
   (with `frame_id`, `revision` and `text`) before `action.created`, `agent.waiting` or
   `agent.done`. It is UI text, not a command; the decoder still accepts legacy decisions
   without `say` as an empty message.

   `click`, `move`, `click_ex`, `drag`, `scroll` and `confirm` use integer `x,y` in
   `[0,1000]` relative to the latest image shown (for plain sessions the full screen or
   admitted crop; for desktop sessions the full shared picture, see [Desktop tools](realtime-desktop.md)), from
   top left to bottom right. Convert using `round(x * (width - 1) / 1000)` and likewise
   for `y`. Do not remap a crop a second time.
   The action set is:

   | Action | Fields | Meaning |
   | --- | --- | --- |
   | `click` | `x,y` | left click, single, no modifiers |
   | `click_ex` | `x,y,button,count,modifiers` | button `left\|right\|middle`, count `1\|2`, modifiers any of `cmd,shift,opt,ctrl,fn` |
   | `move` | `x,y` | move the pointer |
   | `drag` | `x1,y1,x2,y2,button,modifiers` | press, interpolate, release |
   | `scroll` | `x,y,dy,dx` | move to `(x,y)` first, then scroll (`dy` positive down, `dx` positive right; -1000..1000) |
   | `type` | `text` | literal text, 1 to 512 characters; a newline in `text` presses Return, a tab presses Tab |
   | `key` | `key` | one key from the enum (Enter, Tab, Escape, Backspace, Delete, Space, arrows, Home, End, PageUp, PageDown, F1–F12, lowercase letters, digits); key names are case-sensitive |
   | `hotkey` | `key,modifiers` | a chord such as `cmd+c`; at least one modifier, no duplicates |
   | `wait` | `ms` | 0 waits for the next change; a positive value waits that long (0..5000) before looking again |
   | `done` | `text` | task finished; `text` is the one-line receipt shown to the user |

   Desktop sessions expose `confirm`, `inspect`, `peek`, `screenshot`, `ink`, `seq` and
   `open_app` (see [Desktop tools](realtime-desktop.md)). A decision is limited to 96
   output tokens for plain sessions (768 for desktop), so long text may not fit.
   `agent.waiting` and `agent.done` require no action ACK. `agent.done` carries the
   model's `text` receipt; the latter ends the task.
   A decision that decodes to an unusable action (for example a point outside the shared
   displays) is not a session error: the server notes
   `invalid decision (<short reason>); no action sent` for the next frame (for example
   `empty text`, `duplicate modifier` or `bounds inverted`) and emits `agent.waiting`
   with `needs_refresh: true`, so the
   client requests a fresh view and the model tries again. A point outside every
   display's picture is such an invalid decision (`scroll` is the exception: its point
   clamps to the nearest point of the active display, so a wheel point in the
   composite's blank gutter still scrolls). A proposal whose
   frame has expired or was cleared by a reset is likewise not fatal: the client answers
   `action.ack` `cancelled` and asks for a fresh view instead of ending the task.

4. Check the proposed action against local permissions and the current target. The client
   can reject it. For a simulated executor, send `started` and then a terminal status,
   substituting the received ID. Optional `feedback` is limited to 512 UTF-8 bytes.

   ```json
   {"type":"action.ack","action_id":"a1","status":"started"}
   ```

   ```json
   {"type":"action.ack","action_id":"a1","status":"completed","feedback":"Simulated click landed on the button."}
   ```

   Terminal statuses are `completed`, `failed` and `cancelled`. `feedback` is the note the
   model sees on the next frame (for example why an action failed). Expect
   `action.acknowledged` or `action.ignored` for stale or duplicate ACKs. Reports enter
   the next admitted observation; an ACK alone does not trigger another decision.

5. At most one proposal is outstanding. A target change, replacement, task end or 15-second
   timeout can produce `action.cancelled`. Stop pending work for that ID immediately. On
   disconnection, stop outstanding work locally. Cancellation cannot undo a side effect
   that already happened. Never execute a partial `inference.delta` or retry an expired ID.

6. Send `{"type":"session.stop"}` and wait for `session.stopped` with connection counters.
   Close the transport or issue another `session.update`. On `error`, inspect
   `error.type` and `error.message`; do not infer action success from a missing event.

## What the model sees

Observation, visual encoding and decision workers share one session. Latest-frame slots
bound the backlog. The next view can be encoded while a decision or client action is in
progress. Basalt's router, vision cache and generation slots are shared with ordinary
requests; scheduling overlap does not imply simultaneous GPU kernels.

The observer compares 96 by 64 RGB samples. It skips near duplicates and, for plain
sessions, can encode just a padded changed region of at most 35% of the screen. Distant
changes, resizes and periodic refreshes use the full frame. Desktop sessions always
encode the full composite with a 1024-pixel long edge. Plain sessions, including the
Ubuntu client, accept frames with up to 1536 pixels on the long edge after resizing.
This saves visual tokens **before** encoding, not by pruning tokens inside the
vision transformer. After three consecutive patches, or a patch `wait` without a pending
action, the next selected view is full. Pixel checks are heuristic, not a guarantee of
target identity.

The model receives chronological views, task text, execution reports and validated past
answers. A stable engine session lets Basalt reuse the unchanged KV prefix. Each task keeps
at most ten views and 4096 visual tokens, evicting groups at full-frame boundaries so that
no crop outlives its base. Compaction can require rebuilding the prefix. The visual budget
does not include text, and it is not a global GPU-memory limit.

Large changes can interrupt generation. After repeated interruptions, a turn may finish
and be checked for freshness instead. The server rechecks pointer targets against recent
observations before dispatch and while an action is outstanding; a small amount of
off-target motion (cursor, hover, spinner) is tolerated while a change at the target core
still invalidates the action. A task replacement can suppress remaining events for the
old task.

| Event | How to read it |
| --- | --- |
| `input_video_frame.encoded` | `visual_tokens`, `encode_ms`, `revision`, and normalized `[left,top,right,bottom]` in `region`. Timing can include queueing or a cache hit. |
| `inference.started` | `frame_id`, `revision` and `executing` (the ID of a started client action, or null). |
| `inference.delta` | Diagnostic content fragment, with `kind` `"content"` or `"reasoning"`. Never treat it as a command. The client may preview a leading `say` string; `agent.say` is authoritative. |
| `inference.done` | `status` is `completed`, `cancelled` or `failed`. `finish: "cancel"` indicates interrupted work; `finish: "stop"` with `status: "cancelled"` means a finished decision was discarded. |
| `agent.say` | `frame_id`, `revision`, `text`: the current valid decision's non-empty interim message to the user (≤140 characters). Emitted once before that decision's `action.created`, `agent.waiting` or `agent.done`; needs no ACK. |

When available, `inference.done` also reports `reused`, `prompt_tokens`, `completion_tokens`,
engine `timings`, retained `views` and `visual_context`, task `evicted` count, and connection
`duplicates` and `coalesced` counts. A completed decision is not a completed action.
