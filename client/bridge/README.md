# 本机 `/realtime/sd` 适配器

[Basalt Realtime 客户端](../../docs/realtime-desktop.md)内置本机 WebRTC peer 和临时端口的适配器，通过 WebSocket 连接 Basalt。以下固定端口服务用于单独联调或可选 SenseVoice 听写，不是 Live 的前置依赖，不处理账号、凭据或桌面输入。

## 运行

在仓库根目录执行。已有 `client/.venv` 且依赖齐全时只需最后一行。先确保 `127.0.0.1:8080` 已接到支持 Realtime 的 Basalt。

```sh
uv venv --python 3.12 client/.venv
uv pip install --python client/.venv/bin/python -r serve/realtime/requirements.txt pillow==12.3.0 numpy==2.5.3
client/.venv/bin/python -m client.bridge.sd
```

仅监听 `127.0.0.1:8091`。拒绝浏览器 `Origin`、`Authorization`、其他 Host、非回环 ICE 候选和上游重定向；不向局域网公开。上游固定 `ws://127.0.0.1:8080/v1/realtime`。无本地多用户鉴权，不宜用于不可信共享主机。按 Ctrl+C 停止。

默认 Opus 解码为 48 kHz 立体声 S16LE，首帧报告 `audio.received`，随后丢弃音频，不声称听写。可选 `uv pip install --python client/.venv/bin/python sherpa-onnx==2.0.4`，再给启动命令附加 `--asr /本地/SenseVoice目录`（含 `model.int8.onnx` 与 `tokens.txt`）。CPU 自动识别，约 600 ms 静音后把完整转写作为新任务，过长片段丢弃，接管后旧转写失效。没有模型自动下载或云端识别。

## 协议

`POST http://127.0.0.1:8091/realtime/sd`，`Content-Type: application/json`。示例中的 `sdp` 必须替换为实际采集完 ICE 候选的 SDP。一个发送视频轨（优先 H.264）、可选一个发送音频轨（Opus）及预协商可靠 DataChannel（`negotiated=true, id=0, label=""`）。

```json
{"session":{"model":"Qwen4-35B-A3B","context":"","state_snapshot":{},"confirm_actions":true},"transport":{"type":"offer","sdp":"..."},"instant_connect":true}
```

HTTP 200 返回 `{session:{id,model,state_revision,history_session_id}, transport:{type:"webrtc",sdp}}`。将 answer 写回 peer 后，核对通道首条 `session.created.session` 与 HTTP 一致。建连不主动推理。HTTP 包 ≤10 MiB，SDP ≤256 KiB，session ≤8 MiB，快照 ≤7 MiB，通道单条 ≤64 KiB。视频只将最新帧按最高 8 fps 转 JPEG，发送给 Basalt。

以下字段结构、事件对应与审批都是**本地约定**：

| 方向 | 事件与行为 |
| --- | --- |
| 客户端 → 桥 | `input.text.append` 或 `task.activate` 带 `text`（1–8192 UTF-8 字节），用 `context`（≤32 KiB）+ 换行 + 本次文本更新任务。 |
| 双向 | 桌面任务开启 `live: true` 后发送 `input.speech`，转发 `live.updated`、`live.done` 和动作的 `speech_revision`。 |
| 桥 → 客户端 | 上游确认后 `task.activate`；推理开始 `computer.inspect.started`；真实动作转成 `computer.commands`（`command_id, command_type, frame_id, revision, op`）。`begin` 后 `ready` 才附可执行 `action`，坐标 0–1000。 |
| 双向 | `confirm_actions:true` 时，`begin` 后桥发 `computer.safety.started` 含预览 `action`。客户端仅在真实决定后回 `computer.safety.finished` 含相同 `command_id`、布尔 `approved`。桥回传决定，批准才发 `ready`；拒绝或上游取消发 `cancelled`。默认不启用，非云端风险判断。 |
| 客户端 → 桥 | `computer.command.results` 带 `command_id` 及 `command_result`（`started/completed/failed/cancelled`）转 `action.ack`。`computer.input.nack` 表示接管，停止上游推理并撤销待执行动作，等下一条任务。`task.finish`、`task.dismiss` 同样停止。 |
| 客户端 → 桥 | `memory.update.chunk` 含 `id,state_revision,index,count,data`；从 0 排序，各片独立 Base64，完整 UTF-8 JSON 对象替换快照，版本递增。`telemetry.report.samples` 为毫秒指标字典数组。历史和附件只响应显式的 `Memory.request()`，不自动读盘。状态限当前会话内存。 |

### v2 语义补充

- `valid_tool` 校验服务端归一化后的动作（无 `space`），包括 `open_app`、`mail_draft` 和普通任务的 `seq`。键位、修饰键词表与服务端 `policy.py` 一致（`tests/realtime/contract_test.py` 校验）。
- `tool.result.submit` 除 `call_id/status/output` 外可带 `mode`（full|diff）、`truncated`、`frame_id`，桥原样转上游。
- 带 `nack_ts_ms` 的 `computer.input.nack`（scope desktop）转成上游 `input.nack`，**不停止任务**：上游取消当前推理、撤销动作并等新帧；`input.nack.acknowledged` 原样回传客户端。不带 `nack_ts_ms` 的旧 NACK 仍走原来的停止路径。
- 上游非空 `say` 以 `agent.say` 原样透传客户端；`agent.done.text` 随 `task.finish.text` 保留，peer 再还原成 `agent.done.text`，最终回执不会在桥里丢失。
- 上游帧 metadata 增加 `rtt_ms`（由 RTCP 的 `rtt_s` 取整得到，仍保留 `rtt_s`），`modifiers` 使用短名 `cmd/shift/opt/ctrl/fn`。

仅当 H.264 未注册 SEI 的 16 字节 UUID 后有 JSON `{"input_video_capture_ntp_ms":...}` 时回传时间戳，不将解码时刻当采集时刻。这是本地格式，未证实与原版一致。`instant_connect` 不启用票据预热，历史编号不恢复历史；未实现原版持久化、完整增量 `delta` 和私有音视频扩展。

## 验证

测试使用临时端口。默认测试不连接模型；加 `SD_LIVE=1` 后用合成红按钮和静音轨测试真实上游、审批、动作确认与撤销，不采集桌面或麦克风。另可设置 `SD_ASR` 及 `SD_ASR_WAV` 验证真实模型对包含英文 “click the red button” 的 48 kHz 双声道 S16LE 合成 WAV 的识别。

```sh
SD_LIVE=1 client/.venv/bin/python -B -m unittest -v client.bridge.test_sd client.bridge.test_memory client.bridge.test_asr
```
