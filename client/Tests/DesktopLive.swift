// Live Swift -> SD -> Basalt loop. Only synthetic pixels and AX data; never posts input.
import AppKit

@main
struct DesktopLive {
    static func image() -> Data {
        let context = CGContext(data: nil, width: 512, height: 320, bitsPerComponent: 8, bytesPerRow: 2048,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.95, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 512, height: 320))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        let box = CGRect(x: 80, y: 130, width: 352, height: 60)
        context.fill(box)
        context.setStrokeColor(CGColor(red: 0.1, green: 0.4, blue: 0.9, alpha: 1))
        context.stroke(box, width: 3)
        context.stroke(CGRect(x: 94, y: 146, width: 1, height: 28))
        return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    }

    @MainActor
    static func main() async throws {
        let url = URL(string: "http://127.0.0.1:8091/realtime/sd?model=Qwen4-35B-A3B")!
        let link = Realtime(), pixels = image()
        link.desktopTools = true
        link.context = "The text field is already focused. Do not click or press keys."
        let (events, sender) = AsyncStream<WireEvent>.makeStream()
        var iterator = events.makeAsyncIterator()
        var activated = false
        link.onEvent = { event in precondition(activated); sender.yield(event) }
        link.onError = { fatalError($0) }
        let timeout = Task { try await Task.sleep(for: .seconds(45)); sender.finish() }
        defer { timeout.cancel(); link.stop() }
        func next(_ type: String) async -> WireEvent {
            while let event = await iterator.next() {
                if ["inference.started", "inference.delta", "inference.done"].contains(event.type) { continue }
                precondition(event.type == type, "Expected \(type), received \(event)")
                return event
            }
            fatalError("Timed out waiting for \(type)")
        }
        func send(_ frame: Int) async {
            let time = ProcessInfo.processInfo.systemUptime
            let metadata: [String: Any] = [
                "active_display": "42", "generation": 1, "image_size": [512, 320], "monotonic_s": time,
                "displays": [["id": "42", "picture": [0, 0, 512, 320], "bounds": [-1024, 0, 0, 640]]],
                "modifiers": [String](), "cursor": [-512, 320]
            ]
            precondition(link.sendFrame(pixels, capturedAt: time, metadata: metadata) == frame)
            let accepted = await next("input_video_frame.accepted")
            precondition(accepted.frameID == frame && accepted.captureNTP != nil)
        }

        link.reserve(url: url, remember: false)
        try await Task.sleep(for: .milliseconds(800))
        precondition(link.sendFrame(pixels) == nil)
        activated = true
        link.connect(url: url, goal: """
            First use inspect exactly once to find the AXButton title. After inspect completes, use type
            with just that title (six digits) from the inspection result. No other actions.
            """, remember: false)
        _ = await next("session.created")
        _ = await next("session.updated")
        await send(1)
        let inspect = await next("action.created")
        precondition(inspect.frameID == 1 && inspect.action?.type == "inspect", "\(inspect)")
        precondition(inspect.action?.depth == 8 && inspect.action?.lineBudget == 80
                     && inspect.action?.mode == "full", "\(inspect)")
        link.ack(inspect.actionID!, status: "started")
        let started = await next("action.acknowledged")
        precondition(started.actionID == inspect.actionID && started.status == "started")
        let title = String(Int.random(in: 100000...999999))
        link.toolResult(inspect.actionID!, output: "AXButton \(title)\nAXTextField\n",
                        mode: "full", truncated: false, frameID: 1)
        let completed = await next("action.acknowledged")
        precondition(completed.actionID == inspect.actionID && completed.status == "completed")

        await send(2) // Identical pixels: only the completed tool result calls for another decision.
        let preview = await next("action.preview")
        let type = await next("action.created")
        precondition(type.frameID == 2 && type.action?.type == "type" && type.action?.text == title,
                     "Expected \(title), received \(type)")
        precondition(preview.actionID == type.actionID && preview.text == title)
        link.ack(type.actionID!, status: "cancelled")
        let denied = await next("action.cancelled")
        precondition(denied.actionID == type.actionID && denied.reason == "denied")
        let cancelled = await next("action.acknowledged")
        precondition(cancelled.actionID == type.actionID && cancelled.status == "cancelled")
        link.stop(takeover: true)
        precondition(link.sendFrame(pixels) == nil)
        print("PASS: desktop prewarm, metadata, inspect -> AXButton \(title) -> refresh -> type preview, denied, local takeover")
    }
}
