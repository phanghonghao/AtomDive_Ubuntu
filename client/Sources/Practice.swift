import AppKit
import Combine

/// Runs demo.py's moving-target exercise over the real connection. The cursor is never sent.
@MainActor
final class Practice: ObservableObject {
    @Published private(set) var scene = 0
    @Published private(set) var pointer: CGPoint?
    @Published private(set) var caption = "待命"
    @Published private(set) var hits = 0
    @Published private(set) var latency: Int?
    @Published private(set) var verdicts = Array(repeating: "待命", count: 4)
    var image: NSImage { frames[scene].image }
    var onFinish: ((String?) -> Void)?

    private enum Phase: Equatable {
        case idle, connecting, click, started(String), dwell
        case cancel(String), ignored(String), completed(String), decoding, interrupt(Int)
    }

    private let frames = [CGPoint(x: 112, y: 80), CGPoint(x: 400, y: 240),
                          CGPoint(x: 104, y: 232), CGPoint(x: 392, y: 80)].map(Frame.init)
    private struct Frame {
        let image: NSImage
        let data: Data
        let target: CGPath

        init(_ point: CGPoint) {
            let context = CGContext(data: nil, width: 512, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.translateBy(x: 0, y: 320)
            context.scaleBy(x: 1, y: -1)
            context.setFillColor(red: 230/255, green: 239/255, blue: 248/255, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 512, height: 320))
            context.setFillColor(red: 230/255, green: 34/255, blue: 47/255, alpha: 1)
            target = CGPath(roundedRect: CGRect(x: point.x - 50, y: point.y - 40, width: 101, height: 81),
                            cornerWidth: 15, cornerHeight: 15, transform: nil)
            context.addPath(target)
            context.fillPath()
            let bitmap = context.makeImage()!
            image = NSImage(cgImage: bitmap, size: NSSize(width: 512, height: 320))
            data = NSBitmapImageRep(cgImage: bitmap).representation(using: .png, properties: [:])!
        }
    }

    private let connection = Realtime()
    private var phase: Phase = .idle
    private var pump: Task<Void, Never>?
    private var dwell: Task<Void, Never>?
    private var sent = [Int: (scene: Int, time: TimeInterval)]()
    private var seenActions = Set<String>()
    private var needsFrame = false
    private var reused = 0

    func start(url: URL) {
        stop()
        hits = 0
        scene = 0
        latency = nil
        pointer = nil
        caption = "正在连接"
        verdicts = Array(repeating: "待命", count: frames.count)
        sent.removeAll()
        seenActions.removeAll()
        reused = 0
        phase = .connecting
        connection.onError = { [weak self] in self?.finish($0) }
        connection.onEvent = { [weak self] in self?.receive($0) }
        let deadline = ContinuousClock.now + .seconds(60)
        pump = Task { [weak self] in
            while !Task.isCancelled, let self {
                if .now >= deadline { self.finish("演示超时"); return }
                if self.phase != .connecting && (self.phase != .decoding || self.needsFrame) {
                    self.transmit()
                }
                do { try await Task.sleep(for: .milliseconds(125)) } catch { return }
            }
        }
        connection.connect(url: url, goal: "Click the red button on every new screen. It moves. Always click " +
                           "the center of the red button on the LAST image only. This is a continuous task.")
    }

    func stop() {
        phase = .idle
        pump?.cancel()
        dwell?.cancel()
        connection.stop()
    }

    private func finish(_ error: String? = nil) {
        guard phase != .idle else { return }
        stop()
        caption = error ?? "演示通过"
        if error != nil { verdicts[scene] = "失败" }
        print("Practice: \(caption), \(hits) completed clicks, \(sent.count) frames, KV max \(reused)")
        onFinish?(error)
    }

    private func transmit() {
        if let id = connection.sendFrame(frames[scene].data) {
            sent[id] = (scene, ProcessInfo.processInfo.systemUptime)
            needsFrame = false
        }
    }

    private func show(_ index: Int, awaiting next: Phase) {
        phase = next
        pointer = nil
        latency = nil
        scene = index
        verdicts[index] = "识别中"
        caption = "正在定位"
        needsFrame = true
        transmit()
    }

    private func receive(_ event: WireEvent) {
        switch event.type {
        case "session.updated":
            show(0, awaiting: .click)
        case "input_video_frame.accepted" where needsFrame:
            // A scene change can coincide with the previous packet still being in flight.
            transmit()
        // Start the interruption before the first token. The video round trip
        // may take longer than the rest of a short, cached click decision.
        case "inference.started" where phase == .decoding:
            guard let id = event.frameID, sent[id]?.scene == scene else { finish("画面已过期"); return }
            verdicts[scene] = "中断中"
            show(3, awaiting: .interrupt(id))
        case "inference.done":
            reused = max(reused, event.reused ?? 0)
            if event.status == "cancelled", let id = event.frameID, phase == .interrupt(id) {
                print("Practice: decode cancelled for frame \(id)")
                verdicts[2] = "已中断"
                phase = .click
            } else if event.status == "cancelled", phase == .click {
                // A superseded decision or a request for a fresh frame is not a hit.
                caption = "重新定位"
            } else if event.status != "completed" {
                finish("推理意外中止")
            }
        case "action.created":
            guard phase == .click, let id = event.actionID, seenActions.insert(id).inserted,
                  let frameID = event.frameID, let frame = sent[frameID], frame.scene == scene,
                  let action = event.action, action.type == "click",
                  let point = action.point(width: 512, height: 320) else {
                print("Practice: unexpected action during \(phase), frame \(event.frameID ?? -1), scene \(scene + 1)")
                finish("收到意外动作")
                return
            }
            let ms = Int(((ProcessInfo.processInfo.systemUptime - frame.time) * 1000).rounded())
            print("Practice: scene \(scene + 1), frame \(frameID), \(point), \(ms) ms")
            pointer = point
            latency = ms
            guard frames[scene].target.contains(point) else { finish("未命中目标"); return }
            phase = .started(id)
            caption = "已定位"
            verdicts[scene] = "已定位"
            connection.ack(id, status: "started")
        case "action.acknowledged":
            guard let id = event.actionID else { finish("缺少动作编号"); return }
            if phase == .started(id), event.status == "started" {
                phase = .dwell
                dwell = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(550)) } catch { return }
                    guard let self, self.phase == .dwell else { return }
                    if self.scene == 0 {
                        self.verdicts[0] = "撤销中"
                        self.show(1, awaiting: .cancel(id))
                    } else {
                        self.phase = .completed(id)
                        self.connection.ack(id, status: "completed")
                    }
                }
            } else if phase == .completed(id), event.status == "completed" {
                hits += 1
                verdicts[scene] = "已命中"
                if scene == 1 { show(2, awaiting: .decoding) }
                else { finish(reused > 0 ? nil : "未检测到缓存复用") }
            } else { finish("动作回执不匹配") }
        case "action.cancelled":
            guard let id = event.actionID, phase == .cancel(id),
                  event.reason == "target_changed" else { finish("动作意外撤销"); return }
            phase = .ignored(id)
            connection.ack(id, status: "completed") // Deliberately late; it must not count as a hit.
        case "action.ignored":
            guard let id = event.actionID, phase == .ignored(id) else { finish("回执意外丢弃"); return }
            print("Practice: action cancelled, late ACK ignored")
            verdicts[0] = "已撤销"
            phase = .click
        case "agent.waiting":
            // The frame pump is still running. Only an indefinite wait on this
            // static scene would require a change the demo cannot produce.
            if phase == .click {
                if event.needsRefresh == true || (event.waitMS ?? 0) > 0 {
                    caption = "重新定位"
                } else {
                    finish("模型未定位到红色按钮")
                }
            }
        case "agent.done": finish("模型提前结束了演示")
        case "session.stopped": finish("演示连接已停止")
        case "input_video_frame.rejected": finish("服务端拒绝了演示画面")
        default: break
        }
    }
}
