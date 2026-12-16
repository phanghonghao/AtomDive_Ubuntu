import AppKit
import ScreenCaptureKit
import AVFoundation

let nativeInput = CommandLine.arguments.contains("--native-input")

// Record only this process's fixture. The banner and result are siblings of
// the model-facing view, never composited into the JPEG it sends to planners.
final class Recording: NSObject, SCRecordingOutputDelegate {
    private var stream: SCStream?
    private var start: TimeInterval?
    private var finished = false
    var seconds: Double { start.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0 }

    func recordingOutputDidStartRecording(_ output: SCRecordingOutput) {
        let origin = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.async { self.start = origin }
    }
    func recordingOutputDidFinishRecording(_ output: SCRecordingOutput) {
        DispatchQueue.main.async { self.finished = true }
    }
    func recordingOutput(_ output: SCRecordingOutput, didFailWithError error: Error) {
        FileHandle.standardError.write(Data(error.localizedDescription.utf8))
        exit(3)
    }

    @MainActor func begin(_ id: Int, path: String) async throws {
        let list = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = list.windows.first(where: {
            $0.windowID == id && $0.owningApplication?.processID == getpid()
        }) else { throw CocoaError(.fileNoSuchFile) }
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width)
        config.height = Int(window.frame.height)
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        config.capturesAudio = false
        config.captureMicrophone = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        let capture = SCStream(filter: SCContentFilter(desktopIndependentWindow: window),
                               configuration: config, delegate: nil)
        let options = SCRecordingOutputConfiguration()
        options.outputURL = URL(fileURLWithPath: path)
        options.outputFileType = .mp4
        options.videoCodecType = .h264
        try capture.addRecordingOutput(SCRecordingOutput(configuration: options, delegate: self))
        stream = capture
        try await capture.startCapture()
        for _ in 0..<100 where start == nil { try await Task.sleep(for: .milliseconds(40)) }
        guard start != nil else { throw CocoaError(.fileWriteUnknown) }
    }

    @MainActor func stop() async throws {
        try await stream?.stopCapture()
        for _ in 0..<125 where !finished { try await Task.sleep(for: .milliseconds(40)) }
        guard finished else { throw CocoaError(.fileWriteUnknown) }
    }
}

final class Slate: NSView {
    override var isFlipped: Bool { true }
    var run = "Qwen4-35B-A3B"
    var goal = "Visual tasks"
    var result = ""
    var clicks = [String]()
    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.04, green: 0.14, blue: 0.17, alpha: 1).setFill()
        bounds.fill()
        func label(_ text: String, _ x: Int, _ y: Int, _ size: CGFloat, _ color: NSColor = .white) {
            (text as NSString).draw(at: NSPoint(x: x, y: y),
                withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: color])
        }
        label(run, 28, 14, 21, NSColor(srgbRed: 0.48, green: 0.93, blue: 0.84, alpha: 1))
        label(goal, 28, 49, 17)
        label(clicks.joined(separator: "   >   "), 28, 582, 17)
        label(result, 510, 582, 17)
    }
}

final class Board: NSView {
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var pages = [[String]]()
    var goals = [Int]()
    var step = 0
    var finished = true
    var schedule = [Int]()
    var phase = -1
    var mode = ""
    var boardName = ""
    var origin: TimeInterval = 0
    var timer: Timer?
    var transitions = [[String: Any]]()
    var ms: Double { (ProcessInfo.processInfo.systemUptime - origin) * 1000 }
    var visible: Int {
        guard !schedule.isEmpty, goals.indices.contains(phase),
              mode != "relay" || phase >= step else { return -1 }
        return goals[phase]
    }
    let slate = Slate(frame: NSRect(x: 0, y: 0, width: 768, height: 620))
    let recording = Recording()
    var mark: NSPoint?
    let cells = (0..<6).map { i in
        NSRect(x: 36 + 240 * (i % 3), y: 108 + 164 * (i / 3), width: 216, height: 130)
    }
    var reports: Bool { mode == "shift" || mode == "ready" }
    // Slots are physical positions. A late banner moves every button
    // down one slot, leaving the old position occupied by another row.
    let buttons = (0..<4).map { i in NSRect(x: 570, y: 138 + 76 * i, width: 154, height: 44) }

    func emit(_ result: [String: Any]) {
        var data = try! JSONSerialization.data(withJSONObject: result)
        data.append(10)
        FileHandle.standardOutput.write(data)
    }

    // Advance even if neither planner is requesting images. Recheck at the
    // actual capture and mouse-up instants, including between timer callbacks.
    func advance(_ now: Double) {
        guard !finished, !schedule.isEmpty else { return }
        let current = schedule.filter { Double($0) <= now }.count - 1
        if current != phase {
            phase = current
            transitions.append(["ms": now, "phase": phase, "visible": visible])
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        guard !pages.isEmpty else { return }
        if reports { drawReports() } else { drawTiles() }
        if let mark {
            let ring = NSBezierPath(ovalIn: NSRect(x: mark.x - 17, y: mark.y - 17, width: 34, height: 34))
            NSColor.white.setStroke()
            ring.lineWidth = 7
            ring.stroke()
            NSColor(srgbRed: 0.75, green: 0.05, blue: 0.13, alpha: 1).setStroke()
            ring.lineWidth = 4
            ring.stroke()
        }
    }

    private func drawReports() {
        let ink = NSColor(srgbRed: 0.08, green: 0.16, blue: 0.21, alpha: 1)
        let teal = NSColor(srgbRed: 0.02, green: 0.40, blue: 0.43, alpha: 1)
        let muted = NSColor(srgbRed: 0.35, green: 0.41, blue: 0.46, alpha: 1)
        func text(_ s: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: NSColor, bold: Bool = false) {
            (s as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [
                .font: NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular), .foregroundColor: color])
        }
        let offset = mode == "shift" && phase >= 1 ? 1 : 0
        let pending = mode == "ready" && phase < 0
        text("Workspace   /   Shared files", 40, 22, 16, muted)
        text("Project reports", 40, 52, 30, ink, bold: true)
        text("3 documents", 598, 64, 17, muted)
        if offset == 1 {
            NSColor(srgbRed: 0.85, green: 0.92, blue: 1, alpha: 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: 36, y: 122, width: 696, height: 66), xRadius: 7, yRadius: 7).fill()
            text("Sync complete. You're viewing the latest shared versions.", 56, 143, 18, ink)
        }
        for (i, name) in pages[0].enumerated() {
            let rect = buttons[i + offset]
            let loading = pending && i == goals[0]
            let expired = phase >= goals.count && i == goals[0]
            let disabled = loading || expired
            NSColor.separatorColor.setFill()
            NSRect(x: 40, y: rect.minY - 16, width: 684, height: 1).fill()
            text("PDF", 42, rect.minY + 12, 15, .systemRed, bold: true)
            text(name, 105, rect.minY + 9, 20, ink, bold: true)
            let state = expired ? "Expired" : loading ? "Processing..." : "Ready"
            text(state, 402, rect.minY + 11, 17, disabled ? muted : teal)
            (disabled ? NSColor(white: 0.9, alpha: 1) : teal).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
            text("Preview", rect.minX + 43, rect.minY + 10, 18, disabled ? muted : .white, bold: true)
        }
    }

    private func drawTiles() {
        let title = schedule.isEmpty ? "Workspace     /     \(step + 1) of \(pages.count)" : boardName
        let ink = NSColor(srgbRed: 0.07, green: 0.15, blue: 0.18, alpha: 1)
        (title as NSString).draw(at: NSPoint(x: 36, y: 36),
            withAttributes: [.font: NSFont.systemFont(ofSize: 28, weight: .semibold), .foregroundColor: ink])
        for (index, cell) in cells.enumerated() {
            let label = schedule.isEmpty ? pages[step][index] : (index == visible ? "red" : "")
            let red = label == "red"
            (red ? NSColor.systemRed : NSColor(srgbRed: 0.85, green: 0.91, blue: 0.94, alpha: 1)).setFill()
            NSBezierPath(roundedRect: cell, xRadius: 8, yRadius: 8).fill()
            guard !red else { continue }
            let attr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 27), .foregroundColor: ink]
            let size = (label as NSString).size(withAttributes: attr)
            (label as NSString).draw(at: NSPoint(x: cell.midX - size.width/2, y: cell.midY - size.height/2),
                                     withAttributes: attr)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard !finished else { return }
        let now = ms
        advance(now)
        let pt = convert(event.locationInWindow, from: nil)
        let hit = (reports ? buttons : cells).firstIndex { $0.contains(pt) } ?? -1
        let target = schedule.isEmpty ? goals[step] : (mode == "cue" && phase >= 0 ? goals[0] : visible)
        let ok = hit >= 0 && hit == target && (mode != "relay" || phase == step)
        let position = reports ? "button slot \(hit + 1)" : "tile \(hit + 1)"
        let clicked = hit < 0 ? "outside" : (schedule.isEmpty ? pages[step][hit] : position)
        slate.clicks.append(clicked.isEmpty ? "blank" : clicked)
        let count = step + 1
        finished = !ok || count == (schedule.isEmpty || mode == "relay" ? goals.count : 1)
        if finished {
            mark = pt
        } else {
            step = count
            if !schedule.isEmpty { transitions.append(["ms": now, "phase": phase, "visible": visible]) }
        }
        display()
        slate.needsDisplay = true
        emit(["hit": hit, "step": count, "ok": ok, "finished": finished, "x": pt.x, "y": pt.y,
              "ms": now, "phase": phase, "target": target])
    }

    func handle(_ message: [String: Any]) {
        switch message["op"] as? String {
        case "record", "stop":
            Task {
                do {
                    if let path = message["path"] as? String {
                        slate.run = nativeInput ? "DSH    /    Codex    /    Native input" : "AtomDive    /    Freefall"
                        slate.goal = "Qwen4-35B-A3B     /     Window input benchmark"
                        slate.result = ""
                        slate.clicks = []
                        pages = []
                        display()
                        slate.display()
                        try await recording.begin(window!.windowNumber, path: path)
                    } else {
                        try await recording.stop()
                    }
                    emit(["recording": true])
                } catch {
                    emit(["error": error.localizedDescription])
                }
            }
        case "reset":
            timer?.invalidate()
            schedule = message["schedule"] as! [Int]
            mode = message["mode"] as! String
            boardName = message["board"] as! String
            phase = -1
            transitions = []
            pages = message["pages"] as! [[String]]
            goals = message["goals"] as! [Int]
            slate.run = message["run"] as! String
            slate.goal = message["goal"] as! String
            slate.clicks = []
            slate.result = ""
            mark = nil
            step = 0
            finished = false
            advance(0)
            display()
            slate.display()
            origin = ProcessInfo.processInfo.systemUptime
            if !schedule.isEmpty {
                timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
                    guard let self else { return }
                    self.advance(self.ms)
                }
            }
            emit(["ready": true, "video_s": recording.seconds])
        case "result":
            advance(ms)
            timer?.invalidate()
            finished = true
            slate.result = message["text"] as! String
            slate.display()
            emit(["video_s": recording.seconds, "transitions": transitions])
        case "frame" where !nativeInput:
            let now = ms
            advance(now)
            guard !finished else { emit(["finished": true]); return }
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 768, pixelsHigh: 480,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0)!
            bitmap.size = bounds.size
            cacheDisplay(in: bounds, to: bitmap)
            let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9])!
            emit(["jpeg": jpeg.base64EncodedString(), "ms": now, "phase": phase, "visible": visible, "step": step + 1])
        case "click" where !nativeInput:
            // Only dispatch to this view, never to the user's desktop.
            let pt = NSPoint(x: message["x"] as! Double, y: message["y"] as! Double)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: convert(pt, to: nil),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                if type == .leftMouseDown { mouseDown(with: event) } else { mouseUp(with: event) }
            }
        default: NSApp.terminate(nil)
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let board = Board(frame: NSRect(x: 0, y: 88, width: 768, height: 480))
let window = NSWindow(contentRect: board.slate.bounds, styleMask: [.borderless],
                      backing: .buffered, defer: false)
window.title = "AtomDive Bench"
window.contentView = board.slate
board.slate.addSubview(board)
window.ignoresMouseEvents = !nativeInput
window.isMovable = false
window.appearance = NSAppearance(named: .aqua)
window.center()
window.orderFrontRegardless()
board.emit(["pid": getpid(), "window": window.windowNumber])
DispatchQueue.global().async {
    while let line = readLine() {
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { break }
        DispatchQueue.main.sync { board.handle(message) }
    }
    DispatchQueue.main.async { NSApp.terminate(nil) }
}
app.run()
