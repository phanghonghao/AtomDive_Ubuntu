import AppKit
import ApplicationServices
import CoreImage
import ScreenCaptureKit

// MARK: - Frames and screen capture (multi-display composite -> JPEG delivery)

struct DesktopFrame {
    let data: Data
    let capturedAt: TimeInterval
    let generation: Int
    let layout: DisplayLayout
    let frontmost: pid_t
    let focus: AXUIElement?
    let window: AXUIElement?
    var focusBounds: CGRect?
    var cursor: CGPoint?
    var modifiers: [String] = []

    var display: CGRect { layout.active.bounds }
    var activeDisplayID: CGDirectDisplayID { layout.active.id }
    var metadata: [String: Any] {
        var result: [String: Any] = [
            "active_display": String(activeDisplayID), "generation": generation,
            "image_size": [Int(layout.size.width), Int(layout.size.height)],
            "displays": layout.tiles.map(\.metadata), "modifiers": modifiers, "monotonic_s": capturedAt,
        ]
        if let cursor, layout.tiles.contains(where: { $0.bounds.contains(cursor) }) {
            result["cursor"] = [Int(floor(cursor.x)), Int(floor(cursor.y))]
        }
        return result
    }

    @MainActor var frontAppName: String {
        NSRunningApplication(processIdentifier: frontmost)?.localizedName ?? "未知应用"
    }

    func includesFocus(_ bounds: CGRect?) -> Bool {
        guard let bounds, bounds.size.width > 0, bounds.size.height > 0 else { return false }
        return display.contains(bounds)
    }

    func position(_ action: AgentAction) -> CGPoint? {
        guard let local = action.point(width: Int(display.width), height: Int(display.height)) else { return nil }
        return CGPoint(x: display.minX + local.x, y: display.minY + local.y)
    }

    func dragPositions(_ action: AgentAction) -> (start: CGPoint, end: CGPoint)? {
        guard let local = action.dragPoints(width: Int(display.width), height: Int(display.height)) else { return nil }
        return (CGPoint(x: display.minX + local.start.x, y: display.minY + local.start.y),
                CGPoint(x: display.minX + local.end.x, y: display.minY + local.end.y))
    }

    // Dynamic UI noise (hover ramps, caret blink, cursor) can touch a few
    // channel samples in a 16x16 patch without meaning the target changed.
    // Allow about a 4x4 px block in a 1024-wide frame; an 8x8 px block or a
    // real 32x32 target change is still rejected. (Old limit: 6 samples, ~2x2 px.)
    static let matchChannelDelta = 24
    static let matchMaxChangedSamples = 24

    // Compare just the proposed target; unrelated animations should not invalidate a click.
    func matches(_ current: DesktopFrame, at point: CGPoint) -> Bool {
        guard generation == current.generation, layout == current.layout,
              frontmost == current.frontmost, display.contains(point) else { return false }
        if data == current.data { return true }
        // Store only the encoded frame in the pending frame ring, not the raw image.
        func decode(_ data: Data) -> CGImage? {
            guard let provider = CGDataProvider(data: data as CFData) else { return nil }
            return CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        guard let image = decode(data), let other = decode(current.data),
              image.width == other.width, image.height == other.height,
              image.width == Int(layout.size.width), image.height == Int(layout.size.height) else { return false }
        let picture = layout.active.picture
        let x = picture.minX + (point.x - display.minX) * (picture.width - 1) / (display.width - 1)
        let y = picture.minY + (point.y - display.minY) * (picture.height - 1) / (display.height - 1)
        let rect = CGRect(x: x - 16, y: y - 16, width: 32, height: 32).integral
            .intersection(picture)
        func patch(_ source: CGImage) -> [UInt8]? {
            guard let part = source.cropping(to: rect) else { return nil }
            var pixels = [UInt8](repeating: 0, count: 16 * 16 * 4)
            return pixels.withUnsafeMutableBytes { ptr -> Bool in
                guard let context = CGContext(data: ptr.baseAddress, width: 16, height: 16, bitsPerComponent: 8,
                                              bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
                context.draw(part, in: CGRect(x: 0, y: 0, width: 16, height: 16))
                return true
            } ? pixels : nil
        }
        guard let a = patch(image), let b = patch(other) else { return false }
        let changes = zip(a, b).filter { abs(Int($0.0) - Int($0.1)) >= Self.matchChannelDelta }
        return changes.count <= Self.matchMaxChangedSamples
    }
}

final class CaptureSink: NSObject, SCStreamDelegate, SCStreamOutput {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let queue = DispatchQueue(label: "Desktop.Capture")
    private var ids = [ObjectIdentifier: CGDirectDisplayID]()
    private var images = [CGDirectDisplayID: CGImage]()
    private var signals = [CGDirectDisplayID: TimeInterval]()
    private var stale = Set<CGDirectDisplayID>()
    private var layout: DisplayLayout
    private var generation: Int
    private var dirty = false
    var deliver: ((Data?, TimeInterval, Int) -> Void)?
    var failure: ((String) -> Void)?

    init(layout: DisplayLayout, generation: Int) {
        self.layout = layout
        self.generation = generation
    }

    // Register every output before starting the first stream. The serial sample
    // queue then owns all pixels, layout switches, heartbeats and JPEG encoding.
    func add(_ stream: SCStream, id: CGDirectDisplayID) throws {
        ids[ObjectIdentifier(stream)] = id
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    }

    func refresh(_ layout: DisplayLayout, generation: Int) {
        queue.async {
            self.layout = layout
            self.generation = generation
            self.dirty = true
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        failure?(error.localizedDescription)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid, let id = ids[ObjectIdentifier(stream)],
              let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return }
        let time = ProcessInfo.processInfo.systemUptime
        switch status {
        case .idle: break
        case .started, .complete:
            guard let pixels = buffer.imageBuffer else { return }
            let source = CIImage(cvPixelBuffer: pixels)
            // Never retain a stream-owned pixel buffer while awaiting approval.
            guard let image = context.createCGImage(source, from: source.extent) else {
                failure?("屏幕画面转换失败")
                return
            }
            images[id] = image
            dirty = true
        default: failure?("屏幕采集已中断"); return
        }
        signals[id] = time
        // The active stream paces the composite. A refresh waits for a new complete
        // or idle heartbeat, never just assigning a new timestamp to cached pixels.
        guard id == layout.active.id, images[id] != nil else { return }
        let inactive = Set(layout.tiles.dropFirst().map(\.id).filter { !Desktop.healthy(signals[$0], at: time) })
        if inactive != stale {
            stale = inactive
            dirty = true
        }
        guard dirty else { deliver?(nil, time, generation); return }
        guard let image = layout.composite(images, stale: stale),
              let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.85])
        else { failure?("屏幕画面编码失败"); return }
        dirty = false
        deliver?(jpeg, time, generation)
    }
}

extension Desktop {
    nonisolated static func healthy(_ signal: TimeInterval?, at now: TimeInterval) -> Bool {
        // Eight expected capture intervals without a complete or idle frame.
        guard let signal else { return false }
        return (0..<1).contains(now - signal)
    }
}
