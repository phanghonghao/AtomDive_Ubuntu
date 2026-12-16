import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit

// Desktop lifecycle/capture orchestration. Frame capture lives in Capture.swift, AX
// inspection in Accessibility.swift and input injection in InputExecutor.swift.

struct DesktopFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor
final class Desktop: NSObject {
    var onInterruption: ((String) -> Void)?
    var onTakeover: (() -> Void)?
    var onFrame: ((DesktopFrame) -> Void)?
    var onError: ((String) -> Void)?
    /// Visual feedback hooks for the virtual pointer. They fire around real
    /// mouse-button transitions (including AX and confirm clicks) and never
    /// change the input injected into the target application.
    var onPointerPress: (() -> Void)?
    var onPointerRelease: (() -> Void)?
    private var streams = [SCStream]()
    private var sink: CaptureSink?
    var monitor: Any?
    var monitoringKeys = false
    /// Accessibility-first "background" mode: press elements and scroll without moving the pointer.
    var backgroundAX = false
    private var lastSignal: TimeInterval?
    private var generation = 0
    private var layout: DisplayLayout?
    var latest: DesktopFrame?
    let eventTag = Int64.random(in: 1 ... Int64.max)
    var inspectionBaseline: [InspectionLine]?
    var inspectionBaselineGeneration: Int?

    func start(displayID: CGDirectDisplayID, allDisplays: Bool = false) async throws {
        stop()
        let id = generation
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard generation == id, !Task.isCancelled else { throw CancellationError() }
        let selected = content.displays.filter { allDisplays || $0.displayID == displayID }
        let bounds = Dictionary(uniqueKeysWithValues: selected.map { ($0.displayID, CGDisplayBounds($0.displayID)) })
        guard let layout = DisplayLayout(active: displayID, bounds: bounds),
              let ownApp = content.applications.first(where: { $0.processID == getpid() }) else {
            throw DesktopFailure("无法选择显示器或排除本应用窗口")
        }
        let sink = CaptureSink(layout: layout, generation: id)
        let streams = try selected.map { display -> SCStream in
            let config = SCStreamConfiguration()
            let size = DisplayLayout.streamSize(CGDisplayBounds(display.displayID))
            config.width = Int(size.width)
            config.height = Int(size.height)
            config.minimumFrameInterval = CMTime(value: 1, timescale: 8)
            config.queueDepth = 3
            // Keep the real cursor out of the frame: it changes the pixels around
            // the target while a click executes and would trip target validation.
            // The server instead draws a red ring at the last click point on the
            // next view (see vision.mark_click / session.last_click).
            config.showsCursor = false
            config.capturesAudio = false
            let filter = SCContentFilter(display: display, excludingApplications: [ownApp], exceptingWindows: [])
            let stream = SCStream(filter: filter, configuration: config, delegate: sink)
            try sink.add(stream, id: display.displayID)
            return stream
        }
        sink.deliver = { [weak self] data, time, frameGeneration in
            DispatchQueue.main.async {
                guard let self, self.generation == frameGeneration, let current = self.layout else { return }
                guard current.tiles.allSatisfy({ CGDisplayBounds($0.id) == $0.bounds }) else {
                    self.interrupt("显示器布局已改变")
                    return
                }
                self.lastSignal = time
                guard let data else { return }
                guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
                    self.latest = nil
                    return
                }
                let target = AXIsProcessTrusted() ? self.focusedTarget(pid) : nil
                guard !IsSecureEventInputEnabled(), !self.isProtected(target?.focus) else {
                    self.interrupt("安全输入已开启")
                    return
                }
                let frame = DesktopFrame(data: data, capturedAt: time, generation: frameGeneration, layout: current,
                                         frontmost: pid, focus: target?.focus, window: target?.window,
                                         focusBounds: target?.focus.flatMap(self.focusBounds),
                                         cursor: CGEvent(source: nil)?.location, modifiers: Self.modifiers(NSEvent.modifierFlags))
                self.latest = frame
                self.onFrame?(frame)
            }
        }
        sink.failure = { [weak self, weak sink] message in
            DispatchQueue.main.async {
                guard let self, let sink, self.sink === sink else { return }
                self.stop()
                self.onError?(message)
            }
        }
        self.layout = layout
        self.sink = sink
        self.streams = streams
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.willSleepNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayChanged), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(displayChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        monitoringKeys = AXIsProcessTrusted() && CGPreflightListenEventAccess()
        // Physical input now means "the user took over", not "stop sharing". Capture
        // keeps running so the next frame after the NACK can resynchronise the task.
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .keyDown, .flagsChanged, .scrollWheel]) { [weak self, weak sink] event in
                guard let self, let sink, self.sink === sink,
                      event.cgEvent?.getIntegerValueField(.eventSourceUserData) != self.eventTag else { return }
                if event.type == .keyDown, event.keyCode == kVK_Escape, !event.isARepeat {
                    if let previous = self.escapeTime, event.timestamp - previous <= 1 {
                        self.interrupt("已停止共享")
                        return
                    }
                    self.escapeTime = event.timestamp
                }
                self.takeover()
            }
        do {
            for stream in streams {
                try await stream.startCapture()
                guard self.sink === sink, !Task.isCancelled else { throw CancellationError() }
            }
        } catch {
            if self.sink === sink { stop() } else {
                for stream in streams { try? await stream.stopCapture() }
            }
            throw error
        }
    }

    func peek(_ displayID: CGDirectDisplayID) async throws {
        guard let current = layout, let sink, !Task.isCancelled,
              current.tiles.allSatisfy({ CGDisplayBounds($0.id) == $0.bounds }),
              let next = DisplayLayout(active: displayID,
                                       bounds: Dictionary(uniqueKeysWithValues: current.tiles.map { ($0.id, $0.bounds) }))
        else { throw DesktopFailure("目标显示器未共享或已改变") }
        if current.active.id != displayID {
            // Fence old commands synchronously, before the capture queue can publish the new layout.
            generation &+= 1
            lastSignal = nil
            latest = nil
            layout = next
            inspectionBaseline = nil
            inspectionBaselineGeneration = nil
        }
        sink.refresh(next, generation: generation)
    }

    func refresh() {
        if let layout { sink?.refresh(layout, generation: generation) }
    }

    private var escapeTime: TimeInterval?

    func stop() {
        escapeTime = nil
        generation &+= 1
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        monitoringKeys = false
        lastSignal = nil
        for stream in streams { Task { try? await stream.stopCapture() } }
        streams.removeAll()
        layout = nil
        sink = nil
        latest = nil
        inspectionBaseline = nil
        inspectionBaselineGeneration = nil
    }

    private func interrupt(_ reason: String) {
        stop()
        onInterruption?(reason)
    }

    private func takeover() {
        // Cancelling the executing task unwinds only its own down/up pairs.
        onTakeover?()
    }

    @objc private func displayChanged(_ notification: Notification) {
        if sink != nil { interrupt("显示器状态已改变") }
    }

    func isCurrent(_ frame: DesktopFrame) -> Bool {
        currentIssue(frame) == nil
    }

    /// Nil when the frame is current; otherwise a short reason for the log.
    func currentIssue(_ frame: DesktopFrame) -> String? {
        let now = ProcessInfo.processInfo.systemUptime
        if sink == nil { return "stopped" }
        if generation != frame.generation { return "generation \(generation) != \(frame.generation)" }
        if layout != frame.layout { return "layout changed" }
        let age = now - frame.capturedAt
        if !(0..<Double(Self.frameWindow) / 8).contains(age) { return String(format: "frame age %.2fs", age) }
        if !Self.healthy(lastSignal, at: now) {
            return lastSignal.map { String(format: "signal age %.2fs", now - $0) } ?? "signal nil"
        }
        if !frame.layout.tiles.allSatisfy({ CGDisplayBounds($0.id) == $0.bounds }) { return "display bounds" }
        return nil
    }

    nonisolated static let frameWindow = 128

    /// Resolve a user-facing application name to its bundle URL. The
    /// LaunchServices lookup is case-insensitive and follows localized names
    /// (for example "System Settings" on newer macOS); a bundle identifier is
    /// accepted as an explicit fallback. No application is launched here.
    nonisolated static func applicationURL(named rawName: String) -> URL? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.unicodeScalars.count <= 128 else { return nil }
        if name.hasPrefix("/") {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: name, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return nil }
            return URL(fileURLWithPath: name)
        }
        if let path = NSWorkspace.shared.fullPath(forApplication: name) {
            return URL(fileURLWithPath: path)
        }
        if name.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) {
            return url
        }
        return nil
    }

    /// Launch an application, or activate its running instance, in one atomic
    /// action. This avoids the fragile Spotlight launch sequence entirely.
    func openApplication(named rawName: String) async throws -> NSRunningApplication {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = Self.applicationURL(named: name) else {
            throw DesktopFailure("找不到应用：\(name)")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            // Give the app a moment to come frontmost so the next captured view
            // shows it instead of the desktop it is replacing.
            for _ in 0..<10 where !app.isActive {
                if Task.isCancelled { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return app
        } catch {
            throw DesktopFailure("无法打开应用：\(name)")
        }
    }
}
