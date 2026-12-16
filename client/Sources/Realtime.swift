import Foundation
import Darwin

struct WireEvent: Decodable {
    struct Session: Decodable, Equatable {
        let id: String
        let model: String
    }
    struct Failure: Decodable { let message: String }

    let type: String
    let session: Session?
    let frameID: Int?
    let revision: Int?
    let speechRevision: Int?
    let actionID: String?
    let action: AgentAction?
    let status: String?
    let reason: String?
    let reused: Int?
    let promptTokens: Int?
    let error: Failure?
    let text: String?
    let delta: String?
    let kind: String?
    let completionTokens: Int?
    let needsRefresh: Bool?
    let captureNTP: Int64?
    let callID: String?
    let waitMS: Int?
    let nackTS: Int64?
    let ackedNackTS: Int64?
    let scope: String?

    enum CodingKeys: String, CodingKey {
        case type, session, revision, action, status, reason, reused, error, text, scope, delta, kind
        case frameID = "frame_id", actionID = "action_id", promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case needsRefresh = "needs_refresh", captureNTP = "input_video_capture_ntp_ms"
        case callID = "call_id"
        case speechRevision = "speech_revision"
        case waitMS = "wait_ms", nackTS = "nack_ts_ms", ackedNackTS = "acked_nack_ts_ms"
    }
}

/// A peer has its own serial writer so a slow encoder cannot stall the UI or a new connection.
private final class LocalPeer {
    let url: URL
    let model: String
    let remember: Bool
    let voice: Bool
    let reserved: Bool
    let effort: String
    let desktopTools: Bool
    let process = Process()
    let input = Pipe()
    let output = Pipe()
    let writes = DispatchQueue(label: "BasaltRealtime.PeerWriter", qos: .userInitiated)

    init(url: URL, model: String, remember: Bool, voice: Bool, reserved: Bool,
         effort: String, desktopTools: Bool) throws {
        self.url = url
        self.model = model
        self.remember = remember
        self.voice = voice
        self.reserved = reserved
        self.effort = effort
        self.desktopTools = desktopTools
        var args: [String] = []
        if Bundle.main.bundleURL.pathExtension == "app" {
            process.executableURL = Bundle.main.resourceURL?.appendingPathComponent("peer/peer")
        } else {
            let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            process.executableURL = directory.appendingPathComponent(".venv/bin/python")
            args = ["-B", "-u", "-m", "client.bridge.peer"]
        }
        let credential = url.scheme == "wss" ? try Pairing.credential(for: url) : nil
        if credential != nil { args.append("--paired") }
        else { args += [url.path == "/v1/realtime" ? "--server-port" : "--port", String(url.port!)] }
        args += ["--model", model]
        if remember { args.append("--remember") }
        if voice { args.append("--voice") }
        if reserved { args.append("--reserve") }
        if effort != "none" { args += ["--effort", effort] }
        if desktopTools { args.append("--desktop-tools") }
        process.arguments = args
        process.standardInput = input
        process.standardOutput = output
        // A peer may exit between checking isRunning and writing the next message.
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw POSIXError(.EPIPE)
        }
        try process.run()
        if let credential {
            do { try input.fileHandleForWriting.write(contentsOf: credential) }
            catch { process.terminate(); throw error }
        }
    }

    func write(_ fields: [String: Any], data: Data? = nil, completion: @escaping @MainActor (Bool) -> Void) {
        writes.async { [input] in
            do {
                var payload = fields
                if let data { payload["data"] = data.base64EncodedString() }
                var line = try JSONSerialization.data(withJSONObject: payload, options: .withoutEscapingSlashes)
                line.append(10)
                try input.fileHandleForWriting.write(contentsOf: line)
                DispatchQueue.main.async { completion(true) }
            } catch {
                DispatchQueue.main.async { completion(false) }
            }
        }
    }

    func close(takeover: Bool) {
        write(["type": "session.stop", "takeover": takeover]) { _ in }
        writes.async { [input] in try? input.fileHandleForWriting.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in
            if process.isRunning { process.terminate() }
        }
    }
}

@MainActor
final class Realtime {
    var onEvent: ((WireEvent) -> Void)?
    var onError: ((String) -> Void)?
    var onCheck: ((String?) -> Void)?
    var effort = "none"
    var desktopTools = false
    var live = false
    var context = ""

    private var peer: LocalPeer?
    private var watchdog: Task<Void, Never>?
    private var pending = 0
    private var sent = 0
    private var accepted = 0
    private var ready = false
    private var voiceEnding = false
    private var goal: String?
    private var created: WireEvent?
    private var lastNackTS: Int64 = 0

    func reserve(url: URL, remember: Bool = false) {
        stop()
        launch(url: url, remember: remember, reserved: true)
    }

    func check(url: URL, completion: @escaping (String?) -> Void) {
        stop()
        onCheck = completion
        launch(url: url, remember: false)
    }

    func connect(url: URL, goal: String, remember: Bool = false) {
        guard !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, goal.utf8.count <= 8192 else {
            stop()
            onError?("任务不可为空，且不能超过 8192 字节。")
            return
        }
        guard context.utf8.count <= 32 << 10 else {
            stop()
            onError?("自定义指令不能超过 32 KiB。")
            return
        }
        if let peer, peer.reserved, self.goal == nil, peer.url == url, peer.remember == remember,
           peer.effort == effort, peer.desktopTools == desktopTools, peer.process.isRunning {
            self.goal = goal
            watch(peer)
            if let created { activate(created) }
        } else {
            stop()
            self.goal = goal
            launch(url: url, remember: remember)
        }
    }

    func startVoice(url: URL) {
        stop()
        launch(url: url, remember: false, voice: true)
    }

    func audio(_ data: Data) {
        guard peer?.voice == true, ready, !voiceEnding, !data.isEmpty else { return }
        enqueue(["type": "audio"], data: data)
    }

    func endAudio() {
        guard let peer, peer.voice, ready, !voiceEnding else { return }
        voiceEnding = true
        enqueue(["type": "audio.end"])
        watch(peer)
    }

    private func launch(url: URL, remember: Bool, voice: Bool = false, reserved: Bool = false) {
        let local = url.scheme == "http" && url.host == "127.0.0.1" && ["/realtime/sd", "/v1/realtime"].contains(url.path)
        let paired = !voice && url.scheme == "wss" && url.path == "/v1/realtime"
        guard local || paired, url.user == nil, url.password == nil, let port = url.port, (1...65535).contains(port),
              let model = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "model" })?.value, (1...256).contains(model.utf8.count) else {
            if !reserved { fail("请检查连接设置和模型名称。") }
            return
        }
        do {
            let client = try LocalPeer(url: url, model: model, remember: remember, voice: voice, reserved: reserved,
                                       effort: voice ? "none" : effort, desktopTools: !voice && desktopTools)
            peer = client
            watch(client)
            Task.detached { [weak self] in
                do {
                    for try await line in client.output.fileHandleForReading.bytes.lines {
                        let event = try JSONDecoder().decode(WireEvent.self, from: Data(line.utf8))
                        await self?.receive(event, from: client)
                    }
                    await self?.disconnected(client, message: "WebRTC 连接已关闭。")
                } catch {
                    await self?.disconnected(client, message: "无法读取 WebRTC 会话。")
                }
            }
        } catch {
            if !reserved { fail("未能启动本地 WebRTC：\(error.localizedDescription)") }
        }
    }

    private func watch(_ client: LocalPeer) {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            let start = ContinuousClock.now
            var waitingFor: Int?
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                guard let self, self.peer === client else { return }
                if !self.ready {
                    if start.duration(to: .now) > .seconds(20) { self.fail("建立会话超时。"); return }
                    continue
                }
                if self.voiceEnding && start.duration(to: .now) > .seconds(10) {
                    self.fail("听写超时。")
                    return
                }
                if self.sent > self.accepted && self.sent == waitingFor {
                    self.fail("实时服务没有响应。")
                    return
                }
                waitingFor = self.sent > self.accepted ? self.sent : nil
            }
        }
    }

    private func disconnected(_ client: LocalPeer, message: String) {
        if peer === client { fail(message) }
    }

    private func activate(_ event: WireEvent) {
        guard let goal else { return } // A reservation never submits a task on its own.
        enqueue(["type": "session.update", "text": goal, "context": context, "live": live])
        onEvent?(event)
    }

    func speech(_ fields: [String: Any]) {
        guard ready, live, peer?.desktopTools == true else { return }
        enqueue(fields)
    }

    private func receive(_ event: WireEvent, from client: LocalPeer) {
        guard peer === client else { return }
        switch event.type {
        case "error":
            fail(event.error?.message ?? "实时服务出错。")
            return
        case "session.created":
            guard created == nil, let info = event.session, !info.id.isEmpty, info.model == client.model else {
                fail("会话标识无效。"); return
            }
            created = event
            if let onCheck {
                stop()
                onCheck(nil)
                return
            }
            if client.voice { ready = true }
            else { activate(event); return }
        case "session.updated":
            guard !ready, goal != nil, created != nil, event.session == created?.session else {
                fail("实时会话不匹配。"); return
            }
            ready = true
        case "input_video_frame.accepted":
            guard event.frameID == accepted + 1, accepted < sent else {
                fail("画面编号不同步。"); return
            }
            accepted += 1
        case "action.created":
            guard ready, !client.voice, let frame = event.frameID, frame > 0, frame <= accepted,
                  event.actionID?.isEmpty == false, event.action != nil else {
                fail("动作缺少有效画面或标识。"); return
            }
        default: break
        }
        onEvent?(event)
    }

    @discardableResult
    func sendFrame(_ data: Data, capturedAt: TimeInterval? = nil, metadata: [String: Any] = [:]) -> Int? {
        guard ready, peer?.voice == false, sent == accepted, pending < 15 else { return nil }
        guard !data.isEmpty, data.count <= 4 << 20 else {
            fail("画面为空或超过 4 MiB。"); return nil
        }
        guard metadata.isEmpty || JSONSerialization.isValidJSONObject(metadata) else {
            fail("画面元数据无效。"); return nil
        }
        let age = capturedAt.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
        let stamp = NTPClock.milliseconds(since1970: Date().timeIntervalSince1970 - age)
        sent += 1
        enqueue(["type": "video", "frame_id": sent, "input_video_capture_ntp_ms": stamp,
                 "metadata": metadata], data: data)
        return sent
    }

    func ack(_ id: String, status: String, feedback: String = "") {
        guard ready, peer?.voice == false else { return }
        var note = feedback
        while note.utf8.count > 512 { note.removeLast() }
        enqueue(["type": "action.ack", "action_id": id, "status": status, "feedback": note])
    }

    nonisolated static func toolResultFields(id: String, output: String, mode: String? = nil,
                                             truncated: Bool? = nil, frameID: Int? = nil) -> [String: Any] {
        var fields: [String: Any] = ["type": "tool.result.submit", "call_id": id,
                                     "status": "completed", "output": output]
        if let mode { fields["mode"] = mode }
        if let truncated { fields["truncated"] = truncated }
        if let frameID { fields["frame_id"] = frameID }
        return fields
    }

    func toolResult(_ id: String, output: String, mode: String? = nil, truncated: Bool? = nil,
                    frameID: Int? = nil) {
        guard ready, peer?.desktopTools == true else { return }
        enqueue(Self.toolResultFields(id: id, output: output, mode: mode, truncated: truncated, frameID: frameID))
    }

    /// NACK timestamp: same NTP clock as input_video_capture_ntp_ms, made strictly
    /// increasing so two takeovers in one millisecond are not deduped by the server.
    nonisolated static func nackTimestamp(now: Date = Date(), previous: Int64 = 0) -> Int64 {
        max(NTPClock.now(now), previous + 1)
    }

    nonisolated static func nackFields(now: Date = Date(), previous: Int64 = 0) -> [String: Any] {
        ["type": "input.nack", "scope": "desktop", "nack_ts_ms": nackTimestamp(now: now, previous: previous)]
    }

    /// Tell the server the user physically took over input; the task stays active.
    func nack() {
        guard ready, peer?.desktopTools == true else { return }
        lastNackTS = Self.nackTimestamp(previous: lastNackTS)
        enqueue(["type": "input.nack", "scope": "desktop", "nack_ts_ms": lastNackTS])
    }

    private func enqueue(_ fields: [String: Any], data: Data? = nil) {
        guard let peer else { return }
        guard pending < 16 else { fail("实时连接拥塞。"); return }
        pending += 1
        peer.write(fields, data: data) { [weak self] success in
            guard let self, self.peer === peer else { return }
            self.pending -= 1
            if !success { self.fail("WebRTC 通道已断开。") }
        }
    }

    private func fail(_ message: String) {
        if let onCheck {
            stop()
            onCheck(message)
            return
        }
        // Once session.update has been queued, retrying can duplicate history or tasks.
        if let peer, peer.reserved, !ready, goal == nil || created == nil {
            let retry = goal
            stop()
            if let retry { connect(url: peer.url, goal: retry, remember: peer.remember) }
            return
        }
        stop()
        onError?(message)
    }

    func stop(takeover: Bool = false) {
        watchdog?.cancel()
        watchdog = nil
        peer?.close(takeover: takeover)
        peer = nil
        created = nil
        onCheck = nil
        goal = nil
        ready = false
        voiceEnding = false
        sent = 0
        accepted = 0
        pending = 0
        lastNackTS = 0
    }

    deinit {
        watchdog?.cancel()
        peer?.close(takeover: false)
    }
}

/// Reads the top-level `say` string from a JSON decision that is still streaming in.
/// `say` precedes `action` in the schema, so the bubble can appear before the action
/// object has finished generating. This never parses or executes an action.
enum SayStream {
    static func text(from raw: String) -> String? {
        let trimmed = raw.drop(while: { $0.isWhitespace })
        guard trimmed.first == "{", let key = trimmed.range(of: "\"say\"") else { return nil }
        let before = trimmed[..<key.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        guard before == "{" else { return nil }
        var index = key.upperBound
        func skipSpace() {
            while index < trimmed.endIndex, trimmed[index].isWhitespace {
                index = trimmed.index(after: index)
            }
        }
        skipSpace()
        guard index < trimmed.endIndex, trimmed[index] == ":" else { return nil }
        index = trimmed.index(after: index)
        skipSpace()
        guard index < trimmed.endIndex, trimmed[index] == "\"" else { return nil }
        let bodyStart = trimmed.index(after: index)
        var cursor = bodyStart
        var escaped = false
        var close: String.Index?
        while cursor < trimmed.endIndex {
            let character = trimmed[cursor]
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                close = cursor
                break
            }
            cursor = trimmed.index(after: cursor)
        }
        if let close {
            let token = String(trimmed[index...close])
            return try? JSONDecoder().decode(String.self, from: Data(token.utf8))
        }
        // The value is still arriving. Drop chars only from the tail until the
        // partial string (maybe ending mid-escape) can be decoded by Foundation.
        var candidate = String(trimmed[bodyStart...])
        while !candidate.isEmpty {
            let quoted = "\"\(candidate)\""
            if let value = try? JSONDecoder().decode(String.self, from: Data(quoted.utf8)) {
                return value
            }
            candidate.removeLast()
        }
        return nil
    }
}
