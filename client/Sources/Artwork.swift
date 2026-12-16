import AppKit

@MainActor
enum Artwork {
    static let root = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.resourceURL! :
        URL(fileURLWithPath: "client", isDirectory: true)

    static let mark: NSImage = {
        let image = NSImage(size: NSSize(width: 17, height: 17), flipped: false) { _ in
            NSColor.black.setFill()
            let heights: [CGFloat] = [5, 10, 15, 9, 4]
            for (index, height) in heights.enumerated() {
                let x = 1.5 + CGFloat(index) * 3
                let rect = NSRect(x: x, y: (17 - height) / 2, width: 2, height: height)
                NSBezierPath(roundedRect: rect, xRadius: 0.75, yRadius: 0.75).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Basalt Realtime"
        return image
    }()
    static let cursor = NSImage(size: PointerGeometry.cursorSize, flipped: true) { _ in
        let arrow = NSBezierPath()
        arrow.move(to: PointerGeometry.cursorHotspot)
        arrow.line(to: CGPoint(x: 21, y: 9.5))
        arrow.curve(to: CGPoint(x: 21, y: 13), controlPoint1: CGPoint(x: 23, y: 10.2),
                    controlPoint2: CGPoint(x: 23, y: 12))
        arrow.line(to: CGPoint(x: 15.5, y: 15.7))
        arrow.line(to: CGPoint(x: 12.4, y: 21.5))
        arrow.curve(to: CGPoint(x: 9, y: 21), controlPoint1: CGPoint(x: 11.5, y: 23),
                    controlPoint2: CGPoint(x: 9.5, y: 23))
        arrow.close()
        arrow.lineJoinStyle = .round
        arrow.lineWidth = 1.65
        NSColor.black.setFill()
        arrow.fill()
        NSColor.white.setStroke()
        arrow.stroke()
        return true
    }
    private static var currentCue: NSSound?

    static func cue(_ name: String) {
        currentCue = NSSound(contentsOf: root.appendingPathComponent("VoiceSounds/\(name).wav"), byReference: false)
        currentCue?.play()
    }
}
