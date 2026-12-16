import AppKit
import Combine

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

@MainActor
final class Companion: ObservableObject {
    enum Mode: Equatable {
        case idle, dictating, confirm, connecting, sharing, approval, executing
        case paused, finished, practicing, results, error
    }
    struct Proposal {
        let id: String
        let action: AgentAction
        let frame: DesktopFrame
        let latency: Int
        let frameNumber: Int
        let preparation: Bool
    }
    @Published var draft = ""
    @Published private(set) var mode: Mode = .idle
    @Published private(set) var detail = ""
    @Published private(set) var volume = 0.0
    /// Smoothed FFT bands for the microphone indicator.
    @Published private(set) var spectrum = AudioSpectrum.silence
    @Published private(set) var proposal: Proposal?
    @Published private(set) var preview: String?
    /// Non-nil for the duration of a `confirm` action's cancellable countdown.
    @Published private(set) var countdown: ConfirmCountdown?
    /// The model's `done` text: the task receipt shown after a task ends.
    @Published private(set) var receipt: String?
    /// The latest non-empty interim `say`: shown while the task is running and
    /// kept (as the final bubble) if the task is stopped before `done`.
    @Published private(set) var say: String?

    struct MonitorLine: Identifiable { let id = UUID(); let text: String }
    @Published private(set) var monitorLines: [MonitorLine] = []
    @Published private(set) var monitorOutput = ""
    @Published private(set) var monitorReasoning = ""
    @Published private(set) var monitorShot: NSImage?
    @Published private(set) var monitorShotLabel = ""
    @Published var showMonitor = UserDefaults.standard.bool(forKey: "showMonitor")
    @Published var backgroundAX = UserDefaults.standard.bool(forKey: "backgroundAX")
    @Published private(set) var lastAXPath = ""

    func setBackgroundAX(_ on: Bool) {
        backgroundAX = on
        UserDefaults.standard.set(on, forKey: "backgroundAX")
        desktop.backgroundAX = on
        updateWindows?()
    }

    func setShowMonitor(_ on: Bool) {
        showMonitor = on
        UserDefaults.standard.set(on, forKey: "showMonitor")
        updateWindows?()
    }

    private func note(_ text: String) {
        monitorLines.append(MonitorLine(text: text))
        if monitorLines.count > 40 { monitorLines.removeFirst(monitorLines.count - 40) }
    }

    private var pendingOutput = ""
    private var pendingReasoning = ""
    private var monitorFlush: DispatchWorkItem?

    private func scheduleMonitorFlush() {
        guard monitorFlush == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.monitorFlush = nil
            if !self.pendingReasoning.isEmpty {
                self.monitorReasoning += self.pendingReasoning
                self.pendingReasoning = ""
            }
            if !self.pendingOutput.isEmpty {
                self.monitorOutput += self.pendingOutput
                self.pendingOutput = ""
                if self.active, !self.isTest, self.speech.question == nil,
                   let streamed = SayStream.text(from: self.monitorOutput) {
                    let text = streamed.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty && text != self.say {
                        self.say = text
                        self.updateWindows?()
                    }
                }
            }
        }
        monitorFlush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }
    @Published var displayID: CGDirectDisplayID = CGMainDisplayID()
    @Published var locale = "zh-CN"
    @Published var port = UserDefaults.standard.object(forKey: "serverPort") as? Int ?? 8080
    @Published var model = UserDefaults.standard.string(forKey: "serverModel") ?? "Qwen4-35B-A3B"
    @Published private(set) var live = false
    @Published private(set) var fewerPrompts = false
    private var liveGrant: (target: Desktop.LiveGrant, revision: Int)?
    @Published private(set) var transcript = ""
    @Published private(set) var listening = false
    @Published private(set) var muted = false
    private var speech = LiveSpeech()
    let contacts = LiveContacts()
    @Published private(set) var recipientQuery: String?
    private var selectedAddress: String?
    private var partial: Task<Void, Never>?
    private var endpointTimer: Task<Void, Never>?
    private var utterance = ""
    private var liveCueActive = false
    @Published var effort = "none"
    @Published var allDisplays = false
    @Published var remember = false
    @Published var context = ""
    /// When on, proposals execute without the per-action "允许一次" prompt. Persisted.
    @Published var autoApprove = UserDefaults.standard.bool(forKey: "autoApprove")
    let practice = Practice()
    var updateWindows: (() -> Void)?
    var onResult: ((String?) -> Void)?
    var mark: ((CGPoint?) -> Void)?
    /// Visual hooks installed by Application. Optional so headless verification
    /// and the demo still work without a cursor overlay.
    var onPointerPress: (() -> Void)?
    var onPointerRelease: (() -> Void)?
    var onPointerInterrupt: (() -> Void)?
    var awaitPointerArrival: (() async -> Void)?
    private let dictation = Dictation()
    private let desktop = Desktop()
    private let link = Realtime()
    private let voice = Realtime()
    private let ink = Ink()
    private enum VoiceState { case connecting, recording, finishing }
    private var voiceState: VoiceState?
    private var speechPrefix = ""
    private var starting: Task<Void, Never>?
    private var execution: Task<Void, Never>?
    private var waitRefresh: Task<Void, Never>?
    private var frames = [Int: DesktopFrame]()
    private var latest: DesktopFrame?
    private var minCaptureTime: TimeInterval = 0
    private var pendingResult: String?
    private var generation = 0
    private var isTest = false
    private var countdownCancelRequested = false

    var isPractice: Bool { isTest }
    var canEdit: Bool { [.idle, .paused, .finished, .error, .dictating, .confirm].contains(mode) && !isTest && !live }
    var active: Bool { [.connecting, .sharing, .approval, .executing, .practicing].contains(mode) }
    /// Shared phase for the microphone indicator and pointer overlay.
    var visualActivity: VisualActivity {
        if listening && mode == .sharing { return .listening }
        switch mode {
        case .dictating: return .listening
        case .executing: return .acting
        case .connecting, .sharing, .approval, .practicing: return .thinking
        default: return .idle
        }
    }
    var screen: NSScreen? { NSScreen.screens.first { $0.displayID == displayID } }
    var goal: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    var serverLabel: String { Pairing.address ?? "127.0.0.1:\(port)" }
    var endpoint: URL {
        let scheme = Pairing.address == nil ? "http" : "wss"
        var address = URLComponents(string: "\(scheme)://\(serverLabel)/v1/realtime") ?? URLComponents()
        address.queryItems = [URLQueryItem(name: "model", value: model)]
        return address.url!
    }

    init() {
        link.desktopTools = true
        desktop.backgroundAX = backgroundAX
        link.onEvent = { [weak self] in self?.receive($0) }
        link.onError = { [weak self] in self?.fail($0) }
        desktop.onError = { [weak self] in self?.fail($0) }
        desktop.onInterruption = { [weak self] reason in self?.pause(reason, takeover: true) }
        desktop.onTakeover = { [weak self] in self?.takeover() }
        desktop.onPointerPress = { [weak self] in self?.onPointerPress?() }
        desktop.onPointerRelease = { [weak self] in self?.onPointerRelease?() }
        desktop.onFrame = { [weak self] frame in
            guard let self, frame.capturedAt >= self.minCaptureTime else { return }
            self.latest = frame
            self.flush()
        }
        practice.onFinish = { [weak self] error in
            guard let self, self.mode == .practicing else { return }
            self.transition(error == nil ? .results : .error, error ?? "演示完成")
            self.onResult?(error)
        }
        dictation.onListening = { [weak self] in
            guard let self, self.live else { return }
            if !self.liveCueActive {
                Artwork.cue("start")
                self.liveCueActive = true
            }
            self.listening = true
        }
        dictation.onText = { [weak self] text in
            guard let self else { return }
            if self.live { self.heard(text) }
            else if self.mode == .dictating { self.draft = self.speechPrefix + text }
        }
        dictation.onLevel = { [weak self] level in self?.volume = level }
        dictation.onSpectrum = { [weak self] spectrum in
            guard let self, self.mode == .dictating || self.live else { return }
            self.spectrum = spectrum
        }
        voice.onError = { [weak self] in self?.endVoice($0) }
        voice.onEvent = { [weak self] event in
            guard let self, self.mode == .dictating else { return }
            switch event.type {
            case "session.created" where self.voiceState == .connecting:
                self.voiceState = .recording
                self.transition(.dictating, "SenseVoice · 本机听写")
                Artwork.cue("start")
                self.dictation.start(locale: .current, rtc: true)
            case "input.audio.transcript":
                if let text = event.text { self.draft += text }
            case "audio.done":
                self.endVoice(self.draft == self.speechPrefix ? "未识别到语音" : nil)
            default: break
            }
        }
        dictation.onPCM = { [weak self] in self?.voice.audio($0) }
        dictation.onFinish = { [weak self] message in
            guard let self else { return }
            if self.live && self.active {
                self.listening = false
                if let message { self.fail(message); return }
                self.publishSpeech(final: true)
                self.listen()
                return
            }
            guard self.mode == .dictating else { return }
            if self.voiceState == .recording && message == nil {
                self.voiceState = .finishing
                self.transition(.dictating, "正在转写…")
                self.voice.endAudio()
            } else {
                self.endVoice(message)
            }
        }
    }

    private func transition(_ next: Mode, _ text: String = "") {
        detail = text
        mode = next
        updateWindows?()
    }

    func startLive() {
        guard canEdit, mode != .dictating, screen != nil else { return }
        stop()
        live = true
        say = nil
        monitorLines.removeAll()
        link.live = true
        link.effort = effort
        link.context = context
        transition(.confirm)
    }

    private func listen() {
        partial?.cancel()
        endpointTimer?.cancel()
        utterance = ""
        speech.beginUtterance()
        guard live, active, !muted else { return }
        dictation.start(locale: Locale(identifier: locale == "sensevoice" ? "zh-CN" : locale), continuous: true)
    }

    private func heard(_ text: String) {
        guard active, !muted, utterance != text else { return }
        let intent = LiveSpeech.Intent(text)
        if intent.stop { pause("已按语音暂停", takeover: true); return }
        let previous = LiveSpeech.Intent(utterance)
        let recipient = LiveSpeech.Intent(speech.request(text)).recipient
        if speech.intent.recipient != recipient || (speech.question != nil && !text.hasPrefix(utterance)) {
            resetContacts()
        }
        let revised = !text.hasPrefix(utterance) && previous.app != nil && previous.app != intent.app
        if (intent.correction && !previous.correction) || revised {
            clearProposal()
            link.nack()
            speech.endTurn()
            resetContacts()
            transition(.sharing, "已停下 · 正在听更正")
        }
        // Once the server has released the action, cancel its remaining key/click
        // steps immediately. Before release, execute() fences the delayed ACK.
        if liveGrant != nil, execution != nil, let item = proposal { discardStale(item.id) }
        let stable = intent.app != nil && intent == LiveSpeech.Intent(utterance)
        transcript = text
        utterance = text
        partial?.cancel()
        if proposal?.action.type == "confirm" || (stable && intent != speech.intent) {
            publishSpeech(final: false)
        } else {
            partial = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                self?.publishSpeech(final: false)
            }
        }
        endpointTimer?.cancel()
        endpointTimer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(950)) } catch { return }
            self?.dictation.stop()
        }
    }

    private func publishSpeech(final: Bool) {
        let address = selectedAddress.map { "\nSelected recipient: " + $0 } ?? ""
        guard speech.request(utterance).utf8.count + address.utf8.count <= 8192 else {
            pause("语音任务超过 8192 字节")
            return
        }
        guard let fields = speech.update(utterance, final: final, address: selectedAddress) else { return }
        if liveGrant != nil, execution != nil, let item = proposal { discardStale(item.id) }
        if selectedAddress == nil {
            recipientQuery = speech.recipientQuery
            contacts.find(recipientQuery)
        }
        if let item = proposal, item.action.type == "confirm" || (mode == .approval && !speech.allows(item.action)) {
            // Between approval and the started ACK the peer can't accept a second
            // decision. The speech revision revokes the action on the server.
            if mode == .approval || execution != nil { link.ack(item.id, status: "cancelled") }
            clearProposal()
            transition(.sharing, "正在听补充")
        }
        say = speech.question == nil ? nil : "要写给哪一位？请说姓名或邮箱地址。"
        link.speech(fields)
        updateWindows?()
    }

    private func resetContacts() {
        contacts.reset()
        recipientQuery = nil
        selectedAddress = nil
    }

    func chooseRecipient(_ match: LiveContacts.Match) {
        guard live, active, contacts.matches.contains(match) else { return }
        resetContacts()
        selectedAddress = match.address
        if utterance.isEmpty {
            publishSpeech(final: true)
            speech.beginUtterance()
        } else {
            publishSpeech(final: false)
        }
    }

    func toggleMute() {
        guard live, active, mode != .connecting else { return }
        muted.toggle()
        if muted {
            listening = false
            dictation.cancel()
            endLiveCue()
            if !utterance.isEmpty { publishSpeech(final: true) }
        }
        listen()
    }

    private func endLiveCue() {
        guard liveCueActive else { return }
        liveCueActive = false
        Artwork.cue("end")
    }

    func speak() {
        if mode == .dictating {
            if voiceState == .connecting { endVoice(nil) }
            else if voiceState != .finishing { dictation.stop() }
            return
        }
        guard canEdit else { return }
        link.stop()
        speechPrefix = draft
        spectrum = .silence
        volume = 0
        if locale == "sensevoice" {
            voiceState = .connecting
            transition(.dictating, "连接本机语音…")
            voice.startVoice(url: URL(string: "http://127.0.0.1:8091/realtime/sd?model=Qwen4-35B-A3B")!)
        } else {
            transition(.dictating, "本机听写")
            Artwork.cue("start")
            dictation.start(locale: Locale(identifier: locale))
        }
    }

    private func endVoice(_ message: String?) {
        dictation.cancel()
        voice.stop()
        spectrum = .silence
        if voiceState != .connecting { Artwork.cue("end") }
        voiceState = nil
        transition(.idle, message ?? "")
    }

    func demo() {
        stop()
        say = nil
        isTest = true
        transition(.practicing, "红色按钮")
        practice.start(url: endpoint)
    }

    func checkConnection() {
        stop()
        say = nil
        link.effort = effort
        transition(.connecting, "检查 \(model)…")
        link.check(url: endpoint) { [weak self] error in
            guard let self else { return }
            if let error { self.transition(.idle, error) }
            else { self.transition(.idle, "\(self.model) · 连接正常") }
        }
    }

    func submit() {
        guard canEdit else { return }
        if mode == .dictating { speak(); return }
        guard !goal.isEmpty else { transition(.idle); return }
        guard goal.utf8.count <= 8192 else { transition(.idle, "任务超过 8192 字节"); return }
        guard context.utf8.count <= 32 << 10 else { transition(.idle, "自定义指令超过 32 KiB"); return }
        receipt = nil
        say = nil
        monitorLines = []
        monitorOutput = ""
        guard screen != nil else { transition(.idle, "请选择可用的显示器"); return }
        link.effort = effort
        link.context = context
        link.reserve(url: endpoint, remember: remember)
        transition(.confirm)
    }

    func share() {
        guard mode == .confirm, screen != nil, live || !goal.isEmpty else { return }
        transition(.connecting, "连接 \(model)…")
        link.connect(url: endpoint, goal: live ? "Follow the user's spoken task." : goal, remember: !live && remember)
    }

    static func captureFailure(_ error: Error) -> String {
        let text = error.localizedDescription
        if text.localizedCaseInsensitiveContains("TCC") || text.localizedCaseInsensitiveContains("declined")
            || text.localizedCaseInsensitiveContains("rejected") || text.contains("拒绝") {
            return "没有屏幕录制权限：到 系统设置 → 隐私与安全性 → 录屏与系统录音，把 Basalt Realtime 关一下再开，然后点重试"
        }
        return text
    }

    private func startCapture() {
        guard mode == .connecting else { return }
        let id = generation
        transition(.sharing, "等待第一帧")
        starting = Task { [weak self] in
            guard let self, self.generation == id else { return }
            do {
                try await self.desktop.start(displayID: self.displayID, allDisplays: self.allDisplays)
                if self.generation == id && self.live {
                    self.transition(.sharing, "等待语音")
                    self.listen()
                }
            }
            catch {
                if self.generation == id { self.fail(Self.captureFailure(error)) }
            }
        }
    }

    // Backpressure keeps only one unsent frame. Keep originals until a proposal can be checked.
    private func flush() {
        guard mode == .sharing || mode == .approval, let latest, desktop.isCurrent(latest),
              let number = link.sendFrame(latest.data, capturedAt: latest.capturedAt, metadata: latest.metadata)
        else { return }
        self.latest = nil
        frames[number] = latest
        frames.removeValue(forKey: number - Desktop.frameWindow)
        if let image = NSImage(data: latest.data) {
            monitorShot = image
            monitorShotLabel = String(format: "第 %d 帧 · %.0f×%.0f · %d KB", number,
                                      image.size.width, image.size.height, latest.data.count / 1024)
        }
    }

    private func scheduleWaitRefresh(ms: Int) {
        waitRefresh?.cancel()
        let id = generation
        waitRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(ms)) } catch { return }
            guard !Task.isCancelled, let self, self.generation == id,
                  [.sharing, .approval, .executing].contains(self.mode) else { return }
            self.desktop.refresh()
        }
    }

    private func receive(_ event: WireEvent) {
        guard active, !isTest else { return }
        switch event.type {
        case "session.updated":
            note("会话就绪 · 开始共享")
            startCapture()
        case "live.updated" where live:
            desktop.refresh()
        case "live.done" where live:
            guard event.revision == speech.revision else { return }
            speech.endTurn()
            resetContacts()
            say = event.text
            transition(.sharing, "等待下一句")
        case "input_video_frame.accepted":
            flush()
        case "input_video_frame.rejected":
            fail("服务拒绝了画面")
        case "inference.started":
            monitorFlush?.cancel()
            monitorFlush = nil
            pendingOutput = ""
            pendingReasoning = ""
            monitorOutput = ""
            monitorReasoning = ""
            note("推理开始 · 第 \(event.frameID ?? 0) 帧")
            if mode == .sharing { transition(.sharing, "正在观察 · 第 \(event.frameID ?? 0) 帧") }
        case "inference.delta":
            // A long think streams hundreds of deltas a second. Publishing a @Published
            // change for each one starves the main actor (and can trip the response
            // watchdog), so batch them and repaint at ~20 Hz.
            if event.kind == "reasoning" { pendingReasoning += event.delta ?? "" }
            else { pendingOutput += event.delta ?? "" }
            scheduleMonitorFlush()
        case "agent.waiting":
            let wait = event.waitMS ?? 0
            if event.needsRefresh == true { desktop.refresh() }
            if wait > 0 { scheduleWaitRefresh(ms: wait) }
            if mode == .sharing {
                transition(.sharing, wait > 0 ? "等待 \(wait) ms" : "等待画面变化")
            }
        case "inference.done":
            note("推理结束 · \(event.status ?? "?") · in \(event.promptTokens ?? 0) out \(event.completionTokens ?? 0)")
            if mode == .sharing && event.status == "cancelled" {
                transition(.sharing, "等待画面变化")
            }
        case "agent.say":
            let text = (event.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty && text != say && speech.question == nil {
                say = text
                updateWindows?()
            }
        case "input.nack.acknowledged":
            // The local takeover already stayed in .sharing; the ack just confirms
            // the server dropped pre-takeover work. Keep waiting for a fresh frame.
            note("输入接管 · 已确认")
            if mode == .sharing { transition(.sharing, "已交还控制 · 等待新画面") }
            desktop.refresh()
            flush()
        case "agent.done":
            note("任务完成")
            let summary = (event.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            cleanup()
            let final = summary.isEmpty ? (say ?? "") : summary
            receipt = final.isEmpty ? nil : final
            say = nil
            transition(.finished, final.isEmpty ? "任务结束，已停止共享" : "任务结束 · 回执")
        case "action.cancelled" where event.reason == "invalid_tool":
            pause("安全检查已拦截异常动作")
        case "action.cancelled" where event.reason == "timeout":
            guard event.actionID == proposal?.id || event.actionID == pendingResult else { return }
            pause("动作确认已超时")
        case "session.stopped":
            pause("服务已停止任务")
        case "action.cancelled":
            note("已撤销 · \(event.reason ?? "")")
            // Always clear our proposal: a cancellation from the server wins even if
            // the event carries no action id. Ignore a stale id for a newer proposal.
            if let id = event.actionID, id != proposal?.id, id != pendingResult { return }
            guard proposal != nil || pendingResult != nil || mode != .sharing else { return }
            clearProposal()
            transition(.sharing, "动作已撤销 · 等待新画面")
            desktop.refresh()
            flush()
        case "action.ignored":
            guard let id = event.actionID, id == proposal?.id || id == pendingResult else { return }
            clearProposal()
            transition(.sharing, "动作已撤销 · 等待新画面")
            desktop.refresh()
            flush()
        case "action.preview" where mode == .sharing:
            preview = event.text
            updateWindows?()
        case "action.created":
            guard let action = event.action, let id = event.actionID, action.valid,
                  let number = event.frameID else {
                NSLog("BasaltRealtime action.created malformed: %@", String(describing: event.action))
                pause("动作或画面已失效"); return
            }
            if live {
                let preparation = speech.allows(action)
                guard !speech.text.isEmpty, LiveSpeech.singleStep(action),
                      action.type != "confirm" || utterance.isEmpty,
                      preparation || (event.speechRevision == speech.revision && action.type != "mail_draft"
                          && (speech.final || Self.readOnlyActions.contains(action.type))) else {
                    link.ack(id, status: "cancelled")
                    desktop.refresh()
                    return
                }
            } else if action.type == "mail_draft" {
                pause("非 Live 会话拒绝草稿操作"); return
            }
            guard let frame = frames[number], desktop.isCurrent(frame) else {
                // The proposal points at a frame that has expired or was cleared by an
                // intervening reset. Do not kill the task: cancel it server-side and ask
                // for a fresh view so the model can simply propose again.
                let issue = frames[number].flatMap { desktop.currentIssue($0) } ?? "frame \(number) unknown"
                NSLog("BasaltRealtime stale action.created: %@ (action %@)", issue, action.type)
                discardStale(id)
                return
            }
            if action.type == "peek", !allDisplays || !frame.layout.tiles.contains(where: { String($0.id) == action.target }) {
                pause("目标显示器未共享"); return
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - frame.capturedAt
            note("提案 · \(action.label)")
            clearProposal()
            proposal = Proposal(id: id, action: action, frame: frame, latency: Int(elapsed * 1000),
                                frameNumber: number, preparation: live && speech.allows(action))
            mark?(desktop.point(for: action, in: frame))
            transition(.approval)
            if shouldAutoApprove(action) { approve(id) }
            else { approveRoutineAction() }
        case "action.acknowledged":
            guard let id = event.actionID else { return }
            if let status = event.status { note("确认 · \(status)") }
            if event.status == "started", mode == .executing, let item = proposal, item.id == id {
                guard execution == nil else { return }
                execution = Task { [weak self] in await self?.execute(item) }
            } else if event.status == "completed", pendingResult == id {
                pendingResult = nil
                // Frames buffered during execution do not include the acknowledged result.
                minCaptureTime = ProcessInfo.processInfo.systemUptime
                latest = nil
                frames.removeAll()
                transition(.sharing, "操作已发送 · 等待新画面")
                desktop.refresh()
            }
            flush()
        default: break
        }
    }

    /// Read-only observation and view switching never change the page, so they do
    /// not need a per-action confirmation. Anything that can mutate state still
    /// asks once unless the user turned on `autoApprove`.
    static let readOnlyActions: Set<String> = ["inspect", "screenshot", "peek"]

    func shouldAutoApprove(_ action: AgentAction) -> Bool {
        Self.readOnlyActions.contains(action.type) || (live ? speech.allows(action) : autoApprove)
    }

    func setFewerPrompts(_ enabled: Bool) {
        guard live, mode == .confirm || active else { return }
        fewerPrompts = enabled
        if !enabled, liveGrant != nil {
            takeover()
        } else if enabled {
            approveRoutineAction()
        }
        updateWindows?()
    }

    private func approveRoutineAction() {
        guard live, fewerPrompts, mode == .approval, speech.final, utterance.isEmpty,
              let item = proposal, let grant = desktop.liveGrant(item.action, from: item.frame) else { return }
        liveGrant = (grant, speech.revision)
        approve(item.id)
    }

    /// Menu toggle / "全部允许": persist the choice and approve a pending proposal.
    func setAutoApprove(_ on: Bool) {
        guard !live else { return }
        autoApprove = on
        UserDefaults.standard.set(on, forKey: "autoApprove")
        updateWindows?()
        if on, mode == .approval, let item = proposal { approve(item.id) }
    }

    func approveAll(_ id: String) {
        guard !live, proposal?.id == id else { return }
        setAutoApprove(true)
        approve(id)
    }

    func approve(_ id: String) {
        guard mode == .approval, let item = proposal, item.id == id else { return }
        guard desktop.isCurrent(item.frame) else { discardStale(id); return }
        guard !item.action.needsAccessibility || AXIsProcessTrusted() else {
            pause("请先允许辅助功能")
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            return
        }
        transition(.executing, item.action.type == "type" ? "正在输入" : item.action.label)
        link.ack(id, status: "started")
    }

    /// Cancel a pending `confirm` countdown from the pill's cancel button. The
    /// countdown never approves on timeout: only an explicit approve starts it.
    func cancelCountdown() {
        guard countdown != nil else { return }
        countdownCancelRequested = true
        execution?.cancel()
    }

    private func countdown(_ item: Proposal) async throws {
        let ms = min(max(item.action.ms ?? 0, 0), 10_000)
        countdownCancelRequested = false
        countdown = ConfirmCountdown(id: item.id, totalMS: ms, remainingMS: ms)
        updateWindows?()
        let completed = await ConfirmCountdownRunner.run(id: item.id, ms: ms) { [weak self] value in
            self?.countdown = value
        }
        countdown = nil
        updateWindows?()
        guard completed, !Task.isCancelled, !countdownCancelRequested,
              proposal?.id == item.id else { throw CancellationError() }
    }

    private func execute(_ item: Proposal) async {
        guard !Task.isCancelled, proposal?.id == item.id else { return }
        if item.preparation {
            let latestIntent = LiveSpeech.Intent(speech.request(utterance))
            guard speech.allows(item.action), latestIntent.app == speech.intent.app,
                  item.action.type != "mail_draft" || latestIntent.draft else {
                discardStale(item.id)
                return
            }
        }
        guard desktop.isCurrent(item.frame) else {
            recoverAfterFailure(item, "画面已过期")
            return
        }
        // The pointer overlay starts gliding as soon as the proposal is shown.
        // Wait for it to arrive before posting a click so the visible cursor and
        // the real button-down land together, even when auto-approved.
        if ["click", "click_ex", "move", "drag", "scroll", "confirm"].contains(item.action.type) {
            await awaitPointerArrival?()
            guard !Task.isCancelled, proposal?.id == item.id else { return }
            guard desktop.isCurrent(item.frame) else {
                recoverAfterFailure(item, "画面已过期")
                return
            }
        }
        do {
            var output: String?
            var mode: String?
            var truncated = false
            var feedback = ""
            switch item.action.type {
            case "peek":
                guard allDisplays, let id = item.action.target.flatMap(UInt32.init) else {
                    pause("目标显示器未共享"); return
                }
                latest = nil
                frames.removeAll()
                try await desktop.peek(id)
                guard !Task.isCancelled, proposal?.id == item.id else { return }
                displayID = id
                output = "Selected display \(id); use the next frame."
            case "inspect":
                let result = try desktop.inspect(item.frame, action: item.action)
                output = result.tree
                mode = result.mode
                truncated = result.truncated
            case "screenshot":
                output = "Fresh frame requested; use the next frame."
            case "ink":
                let playback = try ink.draw(item.action.text ?? "", display: item.frame.activeDisplayID,
                                            metadata: item.frame.metadata, anchor: inkAnchor(for: item.frame))
                let finished = await playback.wait()
                try Task.checkCancellation()
                guard finished, proposal?.id == item.id else { return }
                output = "Drawing applied to display \(item.frame.activeDisplayID)."
            case "confirm":
                try await countdown(item)
                guard !Task.isCancelled, proposal?.id == item.id else { return }
                try await desktop.confirmClick(item.action, from: item.frame)
                output = nil
            case "open_app":
                let name = item.action.name ?? ""
                let path = item.preparation ? LiveSpeech.apps[name] : nil
                let app = try await desktop.openApplication(named: path ?? name)
                feedback = "Opened \(app.localizedName ?? name)"
                output = nil
            case "mail_draft":
                guard live, speech.allows(item.action) else { throw DesktopFailure("已取消新建草稿") }
                _ = try await NSWorkspace.shared.open([URL(string: "mailto:")!],
                    withApplicationAt: URL(fileURLWithPath: LiveSpeech.apps["Mail"]!),
                    configuration: NSWorkspace.OpenConfiguration())
                feedback = "Requested a blank Mail draft. Verify the window; no recipient selected."
            default:
                if let liveGrant, !speech.permitsRoutine(revision: liveGrant.revision, utterance: utterance) {
                    discardStale(item.id)
                    return
                }
                try await desktop.execute(item.action, from: item.frame, grant: liveGrant?.target)
                output = nil
            }
            guard !Task.isCancelled, proposal?.id == item.id else { return }
            if live { speech.completed(item.action) }
            execution = nil
            clearProposal()
            pendingResult = item.id
            if let output {
                if let mode {
                    link.toolResult(item.id, output: output, mode: mode, truncated: truncated,
                                    frameID: item.frameNumber)
                } else {
                    link.toolResult(item.id, output: output)
                }
            } else {
                link.ack(item.id, status: "completed", feedback: feedback)
            }
        } catch is CancellationError {
            // Server cancellation, cleanup or takeover already cleared the proposal.
            guard proposal?.id == item.id else { return }
            countdown = nil
            if countdownCancelRequested {
                countdownCancelRequested = false
                link.ack(item.id, status: "cancelled")
                clearProposal()
                transition(.sharing, "已取消确认点击 · 等待新画面")
                desktop.refresh()
                flush()
            }
        } catch {
            guard !Task.isCancelled, proposal?.id == item.id else { return }
            countdown = nil
            let note = error.localizedDescription
            NSLog("BasaltRealtime action %@ failed: %@", item.action.type, note)
            if Self.isRecoverable(note) {
                recoverAfterFailure(item, note)
                return
            }
            link.ack(item.id, status: "failed", feedback: note)
            clearProposal()
            pause(note)
        }
    }

    /// A proposal whose frame is gone cannot be reasoned about: cancel it server-side
    /// (the server forgets it), then wait for a fresh view and let the model plan again.
    private func discardStale(_ id: String) {
        note("画面已更新 · 重新观察")
        link.ack(id, status: "cancelled", feedback: "stale frame; wait for a fresh view")
        clearProposal()
        transition(.sharing, "画面已更新 · 等待重新观察")
        desktop.refresh()
    }

    /// A target/focus change between the frame and the action is not a task failure:
    /// report the reason to the model (it lands in the next frame's Execution reports)
    /// and continue on a fresh frame instead of pausing the whole task.
    private func recoverAfterFailure(_ item: Proposal, _ note: String) {
        self.note("画面已变化 · 重新观察")
        link.ack(item.id, status: "failed", feedback: note)
        clearProposal()
        transition(.sharing, "画面已变化 · 重新观察")
        desktop.refresh()
        flush()
    }

    /// Failures caused by the screen/focus moving; everything else (permissions,
    /// secure input, unsafe targets) still pauses the task.
    static func isRecoverable(_ message: String) -> Bool {
        let markers = ["画面过期", "画面已过期", "键盘焦点已改变", "目标已改变", "请松开鼠标或修饰键",
                       "无法确认输入目标", "前台窗口不在", "窗口已改变", "采集画面时无法确认前台窗口",
                       "输入内容包含", "找不到应用", "无法打开应用"]
        return markers.contains { message.contains($0) }
    }

    private func clearProposal() {
        execution?.cancel()
        execution = nil
        liveGrant = nil
        countdown = nil
        countdownCancelRequested = false
        mark?(nil)
        preview = nil
        proposal = nil
        pendingResult = nil
    }

    /// Attach the current focused window when an ink action runs. The Ink layer
    /// then follows that window's AX frame while it is dragged. Without AX
    /// permission (or a known window) the drawing still renders, unanchored.
    private func inkAnchor(for frame: DesktopFrame) -> InkWindowAnchor? {
        guard let window = frame.window, let windowFrame = desktop.bounds(window) else { return nil }
        return InkWindowAnchor(window: window, windowFrame: windowFrame,
                               display: CGDisplayBounds(frame.activeDisplayID),
                               picture: frame.layout.active.picture)
    }

    private func cleanup(takeover: Bool = false) {
        generation &+= 1
        fewerPrompts = false
        starting?.cancel()
        starting = nil
        waitRefresh?.cancel()
        waitRefresh = nil
        partial?.cancel()
        endpointTimer?.cancel()
        utterance = ""
        transcript = ""
        listening = false
        muted = false
        speech = LiveSpeech()
        resetContacts()
        dictation.cancel()
        endLiveCue()
        voice.stop()
        voiceState = nil
        volume = 0
        spectrum = .silence
        receipt = nil
        practice.stop()
        desktop.stop()
        ink.clear()
        if mode == .approval, let item = proposal { link.ack(item.id, status: "cancelled") }
        clearProposal()
        link.stop(takeover: takeover)
        frames.removeAll()
        latest = nil
        minCaptureTime = 0
    }

    /// Physical input takeover: drop the in-flight proposal/execution locally,
    /// NACK the server so it cancels decode and waits for a fresh frame, and stay
    /// in the same task in `.sharing` (never pause or stop). Desktop capture and
    /// its monitor keep running, so the next post-takeover frame resumes the loop.
    private func takeover() {
        guard active, !isTest, [.sharing, .approval, .executing].contains(mode) else { return }
        waitRefresh?.cancel()
        waitRefresh = nil
        clearProposal()
        onPointerInterrupt?()
        latest = nil
        frames.removeAll()
        minCaptureTime = ProcessInfo.processInfo.systemUptime
        transition(.sharing, "已交还控制 · 等待新画面")
        link.nack()
        if live {
            speech.endTurn()
            resetContacts()
            if !utterance.isEmpty { listen() }
        }
        desktop.refresh()
    }

    func pause(_ message: String = "已暂停共享", takeover: Bool = false) {
        cleanup(takeover: takeover)
        transition(.paused, message)
    }

    func stop() {
        cleanup()
        isTest = false
        live = false
        link.live = false
        say = nil
        monitorShot = nil
        monitorShotLabel = ""
        transition(.idle)
    }

    func retry() {
        if isTest { demo() }
        else if live { stop(); startLive() }
        else { submit() }
    }

    private func fail(_ text: String) {
        cleanup()
        transition(.error, text)
    }
}
