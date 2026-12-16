# Desktop and Live

Start the [Realtime server](realtime.md#start-the-server). On Apple silicon, the
[source build](#build-the-app) targets macOS 14 or later. The published
[v0.8.0-rt.1 ZIP](https://github.com/thuasta/AtomDive/releases/tag/v0.8.0-rt.1)
still requires macOS 26+. It is ad hoc signed, not notarized. Verify its checksum before opening.

## Client

The app runs in the menu bar. Use **检查引擎连接** to check a real session or **红色按钮演示**
for synthetic targets, cancellation and two simulated clicks. Neither needs desktop input.
The app bundles its Python peer. It exchanges frames over local WebRTC with its own loopback
relay, which uses WebSocket to the configured Basalt port. [Choose a paired LAN/VPN
connection or a local port](realtime.md#connect-the-mac). Pairing and **本次少确认**
are source-build features, not in the `-rt.1` download.
The [standalone adapter](../client/bridge/README.md) is optional, not a prerequisite for Live.

- Type a goal or use the microphone for one-shot dictation. Confirm the display before sharing.
  The waveform opens **Live** with microphone and display confirmation. Pause stops capture;
  resume requires confirmation. Muting stops the microphone but does not stop screen sharing.
- Screen Recording is for selected displays. Accessibility is for inspection and input.
  Microphone and Speech Recognition are for on-device dictation. Live requires Apple Speech
  to support on-device recognition for the selected language (Mandarin or US English).
  It does not fall back to cloud recognition. The optional standalone SenseVoice adapter is for
  one-shot dictation only. Contacts lookup is optional and local.
- Treat the server as trusted. It sees screen pixels, task text, Live transcripts and tool results.
  Secure AX fields are masked, but the pixels themselves can contain sensitive information.
  Contact search results stay in the picker; selecting one adds the address to the task.
  Ordinary task history is opt-in. Live does not read or persist this profile.
- The menu shows actual assigned shortcuts (preferred: Option-Space to toggle, Option-period to stop and hide).
  Detected clicks, drags, scrolling and keyboard input invalidate outstanding work; pointer
  motion alone does not. Two detected Esc presses within one second pause sharing.
  The ordinary-task **全部允许** setting persists;
  leave it off on sensitive screens. Expired proposals are not executed. A cancelled action
  cannot roll back a side effect that has already happened.

## Live

The interaction is inspired by [Freefall Live](https://github.com/walidboulanouar/freefall/blob/e369e3ecf6733df6e6de389d2050f487c8f361cf/README.md#live-mode-preview).
Here Apple Speech streams text hypotheses to a vision agent. No live microphone audio goes
to the GPU, and this is not a native duplex speech model.

| Spoken so far | Client and server |
| --- | --- |
| 去邮箱 | A stable launch request can open Mail before the utterance ends. Mentioning an address alone is not a launch request. |
| 去邮箱里给老师写封邮件 | Keep Mail open. Request a blank Mail draft and offer a local recipient lookup; do not guess which teacher. |
| 李老师 | Continue the request with the clarification. An address is added when selected. Sending still requires approval. |

After `session.created` use a single `session.update`, then send revisions on the same
connection alongside desktop frames. Example messages in order:

```jsonl
{"type":"session.update","session":{"instructions":"Follow the user's spoken task.","desktop_tools":true,"live":true}}
{"type":"input.speech","revision":1,"text":"去邮箱","final":false,"prepare":"Mail"}
{"type":"input.speech","revision":2,"text":"去邮箱里给老师写封邮件","final":false,"prepare":"Mail","draft":true}
{"type":"input.speech","revision":3,"text":"去邮箱里给老师写封邮件\n李老师","final":true,"prepare":"Mail","draft":true}
```

`input.speech.text` is a nonblank replacement, not a delta (8192 UTF-8 bytes max).
Positive revisions increase over the session. Old revisions are ignored. `live.updated`
acknowledges a revision; `action.created.speech_revision` ties work to the transcript.
Coalescing takes up to 180 ms for changing partials; 950 ms of silence requests an endpoint.
These are client timers, not end-to-end latency guarantees.

While partial, the model may inspect or wait. Only explicit local intent can prepare one of
Mail, Notes, Safari, Calendar, Reminders, Contacts or Finder, or request `mail_draft`
(blank `mailto:` in Mail). The client rechecks that intent and deduplicates completed preparations.
Clarifications preserve progress; a correction or takeover revokes stale work. A new transcript
revokes a pending `confirm` click even after approval, including during the countdown.
A spoken stop such as "别删" or "don't pay" pauses the session.
After final speech the app asks for individual input approval by default,
disallows `seq` and rejects control characters in `type`. `live.done` ends one turn and leaves
capture active for the next request until the user pauses or stops.

**本次少确认** is opt-in for one Live session. Once speech is final, it covers pointer
motion, scrolling, and a limited set of recognized native navigation and editing controls.
Examples include the Mail compose button and a focused Notes text area. The client rechecks
the speech revision and control identity before acting. Sending, deleting, unknown controls
and shortcuts are not granted by this switch. Pause, error and stop clear it. It does not
inherit or change the ordinary-task auto-approval setting.

### Live recordings

The [homepage player](index.html#live) follows two separate 1× recordings. Times below
are seconds from recording start, **not** latency estimates for Mail.app.

| Run | Inbox opens | Blank draft | First sentence ends | Friday in body | Correction (`input.nack`) | Monday in same draft |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| [English](assets/live-mail-en.mp4) · [JSONL](assets/live-mail-en.jsonl) | 1.463 | 2.513 | ~6.89 | 12.306 | 15.188 | 19.317 |
| [中文](assets/live-mail-zh.mp4) · [JSONL](assets/live-mail-zh.jsonl) | 1.963 | 3.416 | ~7.22 | 12.651 | 15.456 | 20.261 |

The recorder feeds Kokoro v1.0 speech in real time to Apple `DictationTranscriber` on
the Mac, in 40 ms chunks. The same synthetic source is audible in the MP4. The waveform
shows input level, and the text shows changing recognition results. The first pause is
measured in the audio (silence below −42 dB for at least 350 ms), **before** the
first `asr` event with `final: true`.

Check `fixture.open_app` and `fixture.mail_draft`: both have `final: false` and occur
before that pause. Match their IDs to `action.created` and `action.acknowledged`.
`LiveSpeech` recognizes the preparation intent; these two actions do not wait for a model
to write the message. The recorder uses the Realtime connection and Qwen4-35B-A3B
for the body. After clarification, compare the two `fixture.type` events around
`input.nack`. The first edit had already finished when the correction arrived. This
shows a change to an existing draft, not a decode interrupted mid-generation.

This is an isolated mailbox, not the shipping app operating Mail.app. The recorder
simulates contact selection and accepts only test-window actions, including selecting
the focused body and replacing it in memory. It does not exercise the microphone,
Contacts, OS input or approval UI. No email is sent.

## Build the app

Build on Apple silicon with the Swift toolchain and macOS 26+ SDK. The SDK is needed
to compile the Liquid Glass APIs, not to run the app on macOS 14 or 15.

```sh
uv sync --frozen --python 3.12
uv pip install --python .venv/bin/python -r serve/realtime/requirements.txt pyinstaller==6.22.3
bash client/build.sh
```

Open the printed `.app` path. No other desktop app or artwork is required. On macOS 26+
the client uses native Liquid Glass. On macOS 14 and 15 the input bar and panels use
SwiftUI's ultra-thin material and ink backdrops use `NSVisualEffectView`. Both paths
keep the two bundled Metal passes; the cursor and mark are drawn locally
and microphone sounds are synthesized at build time. The `--verify` app argument runs the
synthetic demo against the configured server and exits.

## Desktop tools

Set `"desktop_tools": true` in `session.update.session` to extend the action set with pointing
inside the shared picture. Every desktop pointer action (`click`, `click_ex`, `move`,
`drag`, `scroll`, `confirm`) and every `inspect` bound uses ONE coordinate scale:
integers 0..1000 over the full image shown (the composite of all shared displays), top
left (0,0) to bottom right (1000,1000). There is no `space` field, no image-pixel scale
and no global desktop-point scale. The client receives server-normalized 0..1000
coordinates over the active display in `action.created`, as for plain sessions.

The display shown large (red border) is the active display; small thumbnails in the
same image show the other shared displays. A pointer action on another display becomes
`{"type":"peek","target":"<display id>"}`; it is never clicked through. `peek` switches
the large view, `screenshot` asks for a fresh frame after the current one. The frame
label's `View` summary lists the active display id, the image size, all display ids and
the thumbnail order (top to bottom), plus `active_picture`, the active display's pixel
rectangle in the image. `ink` still uses those picture pixels (that is why the rectangle
remains model-visible); every pointer action and inspect bound uses the 0..1000 scale.
Each display's `picture` and `bounds` rectangles remain in the frame metadata for the
protocol.

Desktop adds to the action set: `confirm {ms,x,y}` (the client first waits for the
user's approval, then shows a cancellable countdown of `ms` before a left click) and
`inspect {bounds}`. `bounds` is `[x1,y1,x2,y2]` in 0..1000 over the full image; full
screen is `[0,0,1000,1000]`. The server maps the bounds to the active display's 0..1000
scale before the client filters the AX tree. The centers reported in the inspect line
tree use the same full-image 0..1000 scale.

`open_app {name}` is an atomic desktop action that launches or activates an application
by name, for example `{"say":"","action":{"type":"open_app","name":"Safari"}}`. The client
resolves the name with NSWorkspace and does not use Spotlight or the Dock. `name` is 1
to 128 characters; a failed lookup is acknowledged with a reason so the model can try
another name. `open_app` is not part of `seq`. The desktop prompt says this is macOS,
lists the common cmd shortcuts (cmd+c/v/a/z, cmd+l, cmd+t/w, cmd+f, cmd+q, cmd+,) and
prefers `open_app` over Spotlight for launching or switching apps.

When the user must enter a password, sign in, confirm something, or provide information,
the model uses `say` to state what the user needs to do and returns a `wait` action with
`ms: 0`. The task stays open; the next changed frame resumes the observation loop.

Desktop views are always the full composite: desktop sessions do not use changed-region
crops (plain sessions still do), so the same 0..1000 grid stays valid until the display
layout changes. A completed click leaves a small red ring at its landing point on the
next view (drawn only into the model-facing image; change detection and target
validation still compare the original pixels), so the model can see where its last click
landed and correct the next one. The ring is skipped and forgotten if the layout
generation or active display changed after the click.

### seq: short deterministic chains

A desktop decision may return one `seq` action instead of a single action:

```json
{"say":"","action":{"type":"seq","steps":[
  {"type":"click","x":120,"y":80},
  {"type":"type","text":"freefall"},
  {"type":"key","key":"Enter"}]}}
```

`steps` is 2 to 4 items from `click`, `click_ex`, `move`, `scroll`, `type`, `key`, `hotkey`
(same fields as ordinary desktop actions). It is one proposal and one
approval; the client runs the steps in order with no new frame between them: step 0 passes
the full checks, later steps only the basic state checks (AX permission, secure input,
frontmost app, cancellation) because step 0 may already have changed focus. While a
started `seq` is outstanding the server neither revokes it on a changed frame nor starts
another decision; the final ACK ends the chain. Only use it for steps that do not depend
on seeing an intermediate result.

### inspect

An `inspect` proposal arrives as a normal `action.created`. Its action object carries the
AX line-tree budgets and baseline mode:

```json
{"type":"inspect","bounds":[0,0,1000,1000],"depth":8,"line_budget":80,"mode":"full"}
```

The client replies through `tool.result.submit`:

```json
{"type":"tool.result.submit","call_id":"a1","status":"completed","output":"+ btn \"Save\" [840,120]",
 "mode":"diff","truncated":false,"frame_id":12}
```

`output` is limited to 16 KiB of UTF-8. `action_id` and `tree` are accepted aliases for `call_id` and `output`; `status` may be
omitted when `tree` is present. `frame_id` must match the proposed action's frame.
The line tree becomes a timeline report prefixed to the next frame label (never to the
system prompt). After timeline eviction the baseline is invalid and the next `inspect`
proposal has `mode:"full"` so the client sends a full tree instead of a diff.

### Frame header and input takeover

Desktop frame metadata may carry `rtt_ms` and `modifiers` (short names: `cmd`, `shift`,
`opt`, `ctrl`, `fn`). Precede each binary desktop frame with `input_video_frame.context`
containing a positive `input_video_capture_ntp_ms` and its display `metadata` (64 KiB
maximum for the context message). On layout change increase `generation`. Each view label starts

```text
Frame 12 at 1540 ms | rtt=38ms | mods=[cmd,shift]
```

Both segments are omitted when the client did not report them.

A client that sees the user take over physical input releases held keys and buttons and
sends

```json
{"type":"input.nack","scope":"desktop","nack_ts_ms":1540000000000}
```

`nack_ts_ms` uses the same millisecond clock as `input_video_capture_ntp_ms`. The server
keeps `acked_nack_ts_ms` and ignores NACKs that are not newer. A new NACK cancels the
current decode, revokes the outstanding action and makes the session wait for a frame
captured at or after `nack_ts_ms`; it replies
`{"type":"input.nack.acknowledged","scope":"desktop","nack_ts_ms":...,"acked_nack_ts_ms":...}`.
