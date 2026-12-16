import AppKit

@MainActor
enum Artwork {
    static let root = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.resourceURL! :
        URL(fileURLWithPath: "client", isDirectory: true)

    static let mark: NSImage = {
        let image = NSImage(size: NSSize(width: 17, height: 17), flipped: false) { _ in
            NSColor.black.set()
            let ring = NSBezierPath()
            ring.appendArc(withCenter: NSPoint(x: 8.5, y: 7.75), radius: 6.5,
                           startAngle: 111, endAngle: 69, clockwise: false)
            ring.lineWidth = 1.65
            ring.lineCapStyle = .round
            ring.stroke()
            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: 8, y: 16.5))
            arrow.line(to: NSPoint(x: 7.4, y: 9))
            arrow.line(to: NSPoint(x: 5.5, y: 9.6))
            arrow.line(to: NSPoint(x: 8.5, y: 5))
            arrow.line(to: NSPoint(x: 11.5, y: 9.6))
            arrow.line(to: NSPoint(x: 9.6, y: 9))
            arrow.line(to: NSPoint(x: 9, y: 16.5))
            arrow.close()
            arrow.fill()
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
