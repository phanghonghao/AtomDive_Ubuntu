<p align="center">
  <a href="https://thuasta.github.io/AtomDive/"><img src="docs/assets/app-icon.png" width="84" alt="AtomDive"></a>
</p>
<h1 align="center">AtomDive</h1>
<p align="center"><strong>An open-source, self-hosted real-time desktop agent for macOS.</strong></p>
<p align="center">
  <a href="https://thuasta.github.io/AtomDive/">Website · EN / 中文</a> ·
  <a href="#get-started">Get started</a> ·
  <a href="docs/realtime-ubuntu.md">Ubuntu X11 preview</a> ·
  <a href="https://thuasta.github.io/AtomDive/#compare">Replay benchmarks</a> ·
  <a href="docs/realtime.md">Protocol</a> ·
  <a href="CONTRIBUTING.md">Contribute</a>
</p>

Say **“Open Mail and write an email to my professor…”** Live can open Mail and start a blank draft
before you finish the sentence. It asks which professor you mean instead of guessing the recipient.
Change Friday to Monday and it can revise the same draft. Sending still needs your approval.

<p align="center">
  <a href="https://thuasta.github.io/AtomDive/#live"><img src="docs/assets/live-mail-en.png" width="680" alt="Watch Live open a draft while the speaker is still asking for a meeting"></a>
</p>

[Watch at 1×](https://thuasta.github.io/AtomDive/#live) · [English and Chinese recordings with event traces](docs/realtime-desktop.md#live-recordings).
The demo uses synthetic speech and an isolated test mailbox. No email was sent.

## How Live works

- **Microphone audio stays on the Mac.** Apple Speech must support on-device recognition for the selected language
  (Mandarin or US English). Live never falls back to cloud transcription. Your server receives the
  transcript, shared screen pixels and tool results, not the microphone audio. You can also type a goal.
- **Capture continues during inference.** The Mac streams frames while Basalt works on the next
  action. A changed target can interrupt decoding. The engine can reuse the unchanged part of the prompt
  through its KV cache. [See the real-time loop and frame trace](https://thuasta.github.io/AtomDive/#evidence).
- **You keep control.** Live has no blanket approval. The source build offers fewer prompts for routine
  actions during one session (**本次少确认**). New speech revokes a pending `confirm` click, even during
  its countdown. Press Esc twice within one second to pause sharing.
  Muting only stops the microphone. [Permissions and takeover](docs/realtime-desktop.md#client).

## Choose a Mac build

| Apple silicon Mac | Client | Window material |
| --- | --- | --- |
| macOS 14 or 15 | [Build from source](docs/realtime-desktop.md#build-the-app) | System blur (SwiftUI material and AppKit visual effects) |
| macOS 26 or later | [Build from source](docs/realtime-desktop.md#build-the-app) or use the [v0.8.0-rt.1 ZIP](https://github.com/thuasta/AtomDive/releases/tag/v0.8.0-rt.1) | Native Liquid Glass |

**All source builds require the macOS 26+ SDK** to compile Liquid Glass, even when targeting 14 or 15.
You can build on another Apple silicon Mac and move the `.app` to a Mac running **macOS 14+**.
Live transcription does not require macOS 26. The published `v0.8.0-rt.1` ZIP still does.
The app is ad hoc signed, not notarized. Verify downloaded archives against `SHA256SUMS` before opening.

## Get started

1. **Start the GPU server.** On Linux x64 with NVIDIA Blackwell and CUDA 13, use this fork's
   [server archive](https://github.com/thuasta/AtomDive/releases/tag/v0.8.0-rt.1) or build from source.
   Supply a vision model and [start Basalt with `--realtime`](docs/realtime.md#start-the-server).
   The upstream Basalt download alone does not include this service.
2. **Connect the Mac.** [Pair over a trusted LAN or VPN, or use a local port](docs/realtime.md#connect-the-mac).
   Direct pairing needs current sources on both machines and does not require SSH. For `v0.8.0-rt.1`,
   use a local port, for example via SSH forwarding. Keep the model API on `127.0.0.1`.
3. **Try the red button.** In the Basalt Realtime menu bar app, choose **红色按钮演示**.
   It uses the real server and synthetic targets without screen or input permissions.
   Then select the waveform, review the display and microphone, and [start Live](docs/realtime-desktop.md#live).

## Matched Qwen4 benchmarks

The test window scores the last correct mouse-up, not a model's claim that it finished.
Both experiments use Qwen4-35B-A3B NVFP4 on an RTX 5070 Ti at **300 W**.

| Experiment | What it measures | Evidence |
| --- | --- | --- |
| AtomDive vs Freefall · 804 trials | Text goal to correct click on static screens, timed targets and shifting file lists. Includes a Freefall replan-on-change control. | [Replay](https://thuasta.github.io/AtomDive/#compare) · [Results and traces](docs/realtime-benchmark.md) |
| DSH vs Codex · 360 trials | One serial planner using each tool's native window capture and input. Neither product's own planner is tested. | [Replay](https://thuasta.github.io/AtomDive/#native) · [Results and traces](docs/realtime-native.md) |

The two experiments use different input paths. Compare within each row. Neither measures speech or human approval time.

## Upstream Basalt

AtomDive extends [Basalt](https://github.com/jesdga95/basalt) with Realtime sessions, a local bridge
and a Swift/Metal client. For the desktop agent, follow [Get started](#get-started) above.

<details>
<summary>Basalt engine reference: platforms, standalone setup, models and documentation</summary>

<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset="assets/basalt-lockup-dark.png"><img src="assets/basalt-lockup-light.png" alt="Basalt" width="480"></picture></p>

Basalt is a local inference engine for large language models: **Qwen3.8-Flash-Next**, **DeepSeek-V4.1-Flash**, **Qwen3.8-27B**, **Qwen4-35B-A3B**, **Qwen3.6-35B-A3B**, **Hy4-flash**, **Inkling 2 Mini**, **ERNIE-5.5-Flash**, **Gemma 4** and **GLM-5.3-Flash**. It runs
on an NVIDIA Blackwell GPU (sm_120) on Linux and Windows x64, and on the integrated Blackwell of the DGX Spark and the RTX Spark
(Arm64, sm_121), with what does not fit in VRAM
(the experts of a mixture-of-experts model) in system RAM, and optionally on more GPUs. The server speaks the OpenAI and Anthropic APIs. Website: [basaltllm.com](https://basaltllm.com).

<p align="center"><img src="docs/img/frontend.webp" alt="The Basalt web UI while a reply streams" width="720"></p>

**Help wanted:** spare Blackwell compute for testing? See [Contributing](CONTRIBUTING.md#other-ways-to-help).

Questions, help or just hanging out: join the [Discord](https://discord.gg/HMakYWw9G6).

<p align="center">
  <a href="https://github.com/sponsors/jesdga95"><img src="assets/donate/github.svg" height="44" alt="Sponsor on GitHub"></a>
  <a href="https://ko-fi.com/jesdga"><img src="assets/donate/kofi.svg" height="44" alt="Support on Ko-fi"></a>
  <a href="https://paypal.me/jesdga"><img src="assets/donate/paypal.svg" height="44" alt="Donate on PayPal"></a>
</p>

## Requirements

- Linux x86-64 with AVX2, or Windows 10 1903+ x64, with an NVIDIA Blackwell GPU (compute capability 12.0) ([platforms](docs/platforms.md)).
- Or a DGX Spark or another GB10 machine: Linux Arm64 with its integrated Blackwell GPU (12.1) ([Arm64](docs/arm64.md)).
- Or an RTX Spark laptop: Windows on Arm with the N1X's integrated Blackwell GPU (12.1) and CUDA 13.4+ ([Arm64](docs/arm64.md#windows-on-arm)).
- An NVIDIA driver of the R580 branch or newer, and the CUDA 13 toolkit (or its cuBLAS package): Basalt loads cuBLAS at run time.
- To build: CMake 3.30+ with Ninja and GCC 13+ on Linux, or Visual Studio 2022+ with its C++ workload on Windows.
- Enough system RAM for the experts that do not fit in VRAM.
- The prebuilt Linux archives need glibc 2.38 and a libstdc++ with `GLIBCXX_3.4.32` (GCC 13's), so they do not run on Ubuntu 22.04 (glibc 2.35). Build from source or use the container image there ([platforms](docs/platforms.md#release-archives)).

## Quick start

Either unpack a prebuilt archive (Linux and Windows, x64 and Arm64) from a
[release](https://github.com/jesdga95/basalt/releases) and make the server's Python environment in its folder with
[uv](https://docs.astral.sh/uv/getting-started/installation/):

```sh
cd basalt-vX.Y.Z-linux-x64
uv sync                                 # .venv with the packages uv.lock pins, and a Python 3.12+ if the machine has none
```

Or build from source, which also makes `.venv` (and fetches uv when it is not installed):

```sh
git clone https://github.com/jesdga95/basalt
cd basalt
cmake --workflow --preset release       # every model: bin/basalt, bin/basalt-bench, bin/basalt-vision, and .venv
```

Optional, to build only some models:

```sh
cmake --preset release -DBASALT_MODELS=qwen4exp
cmake --build --preset release
```

The preset builds with Ninja on Linux and with Visual Studio on Windows, so no Developer prompt is needed. A build of
some models only, the tests, or a generator of your own: [building](docs/building.md).

Then check the machine. `basalt doctor` names each missing piece (driver, GPU, cuBLAS, Python packages) in one line with
its fix, and `basalt serve` runs the same checks before it starts. The Windows archive needs the CUDA 13 cuBLAS DLLs at
run time — `cublas64_13.dll` and `cublasLt64_13.dll` — beside `basalt.exe` or on `PATH`; `doctor` names the cuBLAS DLL
it could not load:

```sh
bin/basalt doctor
```

On Windows, run `.\bin\basalt.exe doctor` from PowerShell.

This example uses one Blackwell card. From the Basalt folder, download the [Qwen4 NVFP4 pack](docs/models/qwen4-35b-a3b.md):

```sh
uv tool run --from huggingface-hub hf download jesdga/Qwen4-35B-A3B-Basalt Qwen4-35B-A3B-NVFP4.basalt --local-dir models
```

`uv tool run` runs the Hugging Face CLI in a separate Python environment. If CMake fetched `uv` during a source build,
replace `uv` in the command with the executable path printed after `made by` in the configure output. Quote the path if it
contains spaces. In PowerShell, use `& "<path-to-uv.exe>" tool run ...`.

Put the settings in `basalt_config.json`:

```json
{
  "version": 2,
  "models": [{ "model": "models/Qwen4-35B-A3B-NVFP4.basalt", "alias": "qwen4", "gpu": 0, "kv": "int8", "max-context": 8192 }],
  "server": { "port": 8080 }
}
```

```sh
bin/basalt serve --config basalt_config.json
```

On Windows, start it with `.\bin\basalt.exe serve --config basalt_config.json`. The console logs `loaded` when the weights are ready. A client can check the `loaded` field at `http://127.0.0.1:8080/health`.

Send the first message with the OpenAI-compatible API:

```sh
curl -sS http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"model":"qwen4","messages":[{"role":"user","content":"Reply with the word ready."}],"max_tokens":32,"reasoning_effort":"none"}'
```

In PowerShell:

```powershell
$body = '{"model":"qwen4","messages":[{"role":"user","content":"Reply with the word ready."}],"max_tokens":32,"reasoning_effort":"none"}'
(Invoke-RestMethod -Uri 'http://127.0.0.1:8080/v1/chat/completions' -Method Post -ContentType 'application/json' -Body $body).choices[0].message.content
```

See [configuration](docs/configuration/index.md) and [example configurations](docs/configuration/examples.md) for other context sizes and multi-GPU setups.
The server's own API reference is at `/openapi.json`, rendered as Swagger UI at `/docs` and ReDoc at `/redoc` ([api](docs/api.md)).

## Models

| Model | Context | Drafter | Images | Pack | Precision |
|---|---|---|---|---|---|
| [Qwen3.8-Flash-Next](docs/models/qwen38-flash-next.md) | 262K, longer with YaRN | MTP | yes | [Hugging Face](https://huggingface.co/jesdga/Qwen3.8-Flash-Next-Basalt) | [precision](docs/precision/qwen38-flash-next.md) |
| [DeepSeek-V4.1-Flash](docs/models/deepseek41.md) | 1M | DSpark | yes | [Hugging Face](https://huggingface.co/jesdga/DeepSeek-V4.1-Flash-1017-Basalt) ([STQ](docs/models/deepseek41.md#community-stq-packs)) | [precision](docs/precision/deepseek41.md) |
| [Qwen3.8-27B](docs/models/qwen38-27b.md) | 262K | DFlash 2 | yes | [Hugging Face](https://huggingface.co/jesdga/Qwen3.8-27B-Basalt) | [precision](docs/precision/qwen38-27b.md) |
| [Qwen4-35B-A3B](docs/models/qwen4-35b-a3b.md) | 1M | DFlash 2, MTP | yes | [Hugging Face](https://huggingface.co/jesdga/Qwen4-35B-A3B-Basalt) ([STQ](docs/models/qwen4-35b-a3b.md#community-stq-packs)) | [precision](docs/precision/qwen4-35b-a3b.md) |
| [Qwen3.6-35B-A3B](docs/models/qwen36-35b-a3b.md) | 262K | MTP | yes | [Hugging Face](https://huggingface.co/jesdga/Qwen3.6-35B-A3B-Basalt) | [precision](docs/precision/qwen36-35b-a3b.md) |
| [Hy4-flash](docs/models/hy4-flash.md) | 1M | DFly2 | yes | [Hugging Face](https://huggingface.co/jesdga/Hy4-flash-Basalt) ([hybrids](docs/models/hy4-flash.md#community-hybrid-packs)) | [precision](docs/precision/hy4-flash.md) |
| [Inkling 2 Mini](docs/models/inkling2.md) | 1M | DSpark | yes | [Hugging Face](https://huggingface.co/jesdga/Inkling-2-Mini-Basalt) | [precision](docs/precision/inkling2.md) |
| [ERNIE-5.5-Flash](docs/models/ernie55.md) | 1M | DSpark | no | [Hugging Face](https://huggingface.co/florian862-art/ERNIE-5.5-Flash-Preview-Basalt) | [precision](docs/precision/ernie55.md) |
| [Gemma 4](docs/models/gemma4.md) | 262K | assistant drafter | 26B A4B and 31B | [Hugging Face](https://huggingface.co/jesdga/Gemma-4-Basalt) | [precision](docs/precision/gemma4.md) |
| [GLM-5.3-Flash](docs/models/glm-5-3-flash.md) | the pack's own | next-n, off by default | no | [convert from Unsloth's GGUFs](docs/models/glm-5-3-flash.md#pack) | [precision](docs/models/glm-5-3-flash.md#against-the-bf16-reference) |

Every model reads documents (PDF, text), and its drafter is on by default unless the table says otherwise.

STQ-Trellis (`v8`) packs use mixed-bitrate per-expert trellis quantization (1.50 to 4.00 bpw) for smaller VRAM/RAM footprints; supported for DeepSeek-V4.1-Flash (single GPU, two-GPU `--gpu-mode split`, and multi-GPU `--gpu-mode peer`, with lower KLD at matched size) and Qwen4-35B-A3B (single GPU), with further models to follow.

All models compared, with each one's context limit, flags and cards: [models](docs/models/index.md).

## Video

Qwen4-35B-A3B, Qwen3.8-Flash-Next and Qwen3.8-27B read video; DeepSeek, Hy4-flash, Inkling 2 Mini, ERNIE-5.5-Flash, Gemma 4 and GLM-5.3-Flash do not. A video is named like an image in a chat message, and needs
`--vision` and FFmpeg on the machine. Flash-Next decodes frames on the GPU with NVDEC; the 27B decodes them on the CPU.
How a request names a video, and the limits: [video](docs/running.md#video).

## Documentation

- **About:** [what Basalt is and who makes it](docs/about.md).
- **Run:** [running](docs/running.md), [metrics for sizing](docs/metrics.md), [configuration](docs/configuration/index.md), [models and the router](docs/configuration/models.md),
  [sampling](docs/configuration/sampling.md), [image sources](docs/configuration/image-sources.md),
  [documents](docs/configuration/documents.md),
  [diagnostics](docs/configuration/diagnostics.md), [platforms](docs/platforms.md).
- **Models:** [models](docs/models/index.md), [Flash-Next](docs/models/qwen38-flash-next.md), [DeepSeek](docs/models/deepseek41.md),
  [Qwen3.8-27B](docs/models/qwen38-27b.md), [Qwen4-35B-A3B](docs/models/qwen4-35b-a3b.md), [Qwen3.6-35B-A3B](docs/models/qwen36-35b-a3b.md), [Hy4-flash](docs/models/hy4-flash.md), [Inkling 2 Mini](docs/models/inkling2.md),
  [ERNIE-5.5-Flash](docs/models/ernie55.md), [Gemma 4](docs/models/gemma4.md),
  [the `.basalt` file](docs/model-file.md), [file format changes](docs/basalt-file-changelog.md).
- **Quality:** [precision](docs/precision/index.md), [method](docs/precision/quality-suite.md).
- **Build and develop:** [building](docs/building.md), [adding a model](docs/architecture/adding-a-model.md), [community runs](docs/community.md),
  [changelog](docs/changelog/index.md), [contributing](CONTRIBUTING.md).
- **Coding agents:** In a Basalt checkout, ask your agent to read [AGENTS.md](AGENTS.md) and follow [CONTRIBUTING.md](CONTRIBUTING.md) before changing or benchmarking Basalt.

</details>

## Credits

- **Code:** [Strata](https://github.com/Niko1221/Strata), the project Basalt forks (MIT); [Infernix](https://github.com/Wallawalla47/Infernix)
  (Ian Ranson and contributors, Apache-2.0), whose kernels are adapted; [ggml and llama.cpp](https://github.com/ggml-org/llama.cpp)
  (MIT); and [NInfer](https://github.com/Neroued/ninfer) (Neroued and contributors, Apache-2.0), whose FP8, int8 and expert
  kernels are adapted. Licences: [THIRD_PARTY_LICENSES](THIRD_PARTY_LICENSES).
- **Models:** [Qwen](https://huggingface.co/Qwen), [DeepSeek](https://huggingface.co/deepseek-ai), [Tencent](https://huggingface.co/tencent) (Hy4-flash), Thinking Machines Lab (Inkling 2 Mini), [Baidu](https://huggingface.co/baidu) (ERNIE-5.5-Flash) and [Google](https://huggingface.co/google) (Gemma 4), under the licences on their cards;
  [Unsloth](https://huggingface.co/unsloth)'s GGUFs; [NVIDIA](https://huggingface.co/nvidia)'s NVFP4 checkpoints;
  [QUASAR-QAT](https://huggingface.co/QUASAR-QAT/Qwen3.8-27B-QUASAR-NVFP4)'s NVFP4 27B (Apache-2.0); [z-lab](https://huggingface.co/z-lab/Qwen3.8-27B-DFlash2)'s DFlash 2 drafter.

Thank you to everyone who has [contributed](https://github.com/jesdga95/basalt/graphs/contributors) or
[sponsored](https://github.com/sponsors/jesdga95) the project.

## License

MIT, see [LICENSE](LICENSE).
