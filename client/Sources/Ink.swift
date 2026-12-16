import AppKit
import ApplicationServices

private enum InkFailure: LocalizedError {
    case command, display, duplicate, anchor
    var errorDescription: String? {
        switch self {
        case .command: return "标注语法无效或超出当前画面"
        case .display: return "标注所在的显示器已改变"
        case .duplicate: return "标注名称已使用"
        case .anchor: return "标注锚点与当前画面不一致"
        }
    }
}

struct InkSurface: Equatable {
    let picture: CGRect
    let bounds: CGRect

    init(display: CGDirectDisplayID, metadata: [String: Any]) throws {
        func rectangle(_ value: Any?) throws -> CGRect {
            guard let v = value as? [Int], v.count == 4, v[0] < v[2], v[1] < v[3] else {
                throw InkFailure.display
            }
            return CGRect(x: CGFloat(v[0]), y: CGFloat(v[1]),
                          width: CGFloat(v[2]) - CGFloat(v[0]), height: CGFloat(v[3]) - CGFloat(v[1]))
        }
        guard metadata["active_display"] as? String == String(display),
              let size = metadata["image_size"] as? [Int], size.count == 2,
              let displays = metadata["displays"] as? [[String: Any]],
              let entry = displays.first(where: { ($0["id"] as? String) == String(display) }) else {
            throw InkFailure.display
        }
        picture = try rectangle(entry["picture"])
        bounds = try rectangle(entry["bounds"])
        guard picture.minX >= 0, picture.minY >= 0,
              picture.maxX <= CGFloat(size[0]), picture.maxY <= CGFloat(size[1]) else {
            throw InkFailure.display
        }
    }
}


// MARK: - Window anchor tracking math (pure; AX reading lives below)

/// Pure conversion from an AX window delta (screen points, top-left origin) to
/// picture pixels. `display` is CGDisplayBounds and `picture` is the tile's
/// rectangle in the composite picture.
enum InkAnchorMath {
    static func translation(initial: CGRect, current: CGRect,
                            display: CGRect, picture: CGRect) -> CGPoint {
        guard display.width > 0, display.height > 0 else { return .zero }
        return CGPoint(x: (current.minX - initial.minX) * picture.width / display.width,
                       y: (current.minY - initial.minY) * picture.height / display.height)
    }

    /// Translation plus optional scaling about the window's original top-left
    /// corner (picture-space). With `scales == false` this is translation only.
    static func transform(initial: CGRect, current: CGRect, display: CGRect, picture: CGRect,
                          scales: Bool) -> CGAffineTransform {
        let delta = translation(initial: initial, current: current, display: display, picture: picture)
        var sx: CGFloat = 1
        var sy: CGFloat = 1
        if scales, initial.width > 0, initial.height > 0, current.width > 0, current.height > 0 {
            sx = min(max(current.width / initial.width, 0.25), 4)
            sy = min(max(current.height / initial.height, 0.25), 4)
        }
        guard sx != 1 || sy != 1 else {
            return CGAffineTransform(translationX: delta.x, y: delta.y)
        }
        guard display.width > 0, display.height > 0 else { return .identity }
        let origin = CGPoint(x: (initial.minX - display.minX) * picture.width / display.width,
                             y: (initial.minY - display.minY) * picture.height / display.height)
        return CGAffineTransform(a: sx, b: 0, c: 0, d: sy,
                                 tx: origin.x * (1 - sx) + delta.x,
                                 ty: origin.y * (1 - sy) + delta.y)
    }
}

/// What an anchored annotation is attached to: an AX window, its frame at draw
/// time, and the display/picture rectangles needed to map screen points to the
/// composite picture's pixels.
struct InkWindowAnchor {
    let window: AXUIElement
    let windowFrame: CGRect
    let display: CGRect
    let picture: CGRect
    /// When true a window resize also scales anchored drawings; default false
    /// keeps the translation-only behaviour that matches InkTracking.
    let scalesWithWindow: Bool

    init(window: AXUIElement, windowFrame: CGRect, display: CGRect, picture: CGRect,
         scalesWithWindow: Bool = false) {
        self.window = window
        self.windowFrame = windowFrame
        self.display = display
        self.picture = picture
        self.scalesWithWindow = scalesWithWindow
    }

    func translation(for currentFrame: CGRect) -> CGPoint {
        InkAnchorMath.translation(initial: windowFrame, current: currentFrame,
                                  display: display, picture: picture)
    }

    func transform(for currentFrame: CGRect) -> CGAffineTransform {
        InkAnchorMath.transform(initial: windowFrame, current: currentFrame,
                                display: display, picture: picture, scales: scalesWithWindow)
    }

    func matches(_ other: InkWindowAnchor) -> Bool {
        CFEqual(window, other.window) && windowFrame == other.windowFrame &&
        display == other.display && picture == other.picture &&
        scalesWithWindow == other.scalesWithWindow
    }
}

struct InkDrawing {
    enum Shape {
        case rect(CGRect), circle(CGPoint, CGFloat), arc(CGPoint, CGFloat, CGFloat, CGFloat)
        case line([CGPoint]), platter(CGRect), label(CGPoint, String)
    }

    let shape: Shape
    private(set) var name: String?
    private(set) var width: CGFloat = 3
    private(set) var stroke: NSColor = .systemRed
    private(set) var fill: NSColor?
    private(set) var radius: CGFloat = 12
    private(set) var fontName: String?
    private(set) var fontSize: CGFloat = 18
    private(set) var emphasized = false

    private static let colors: [String: NSColor] = [
        "red": .systemRed, "orange": .systemOrange, "yellow": .systemYellow, "green": .systemGreen,
        "mint": .systemMint, "teal": .systemTeal, "cyan": .cyan, "blue": .systemBlue, "indigo": .systemIndigo,
        "purple": .systemPurple, "pink": .systemPink, "magenta": .magenta, "brown": .systemBrown,
        "gray": .gray, "grey": .gray, "black": .black, "white": .white, "clear": .clear, "transparent": .clear
    ]
    private static let styles: [String: CGFloat] = [
        "caption2": 11, "caption": 12, "caption1": 12, "footnote": 13, "subheadline": 15, "callout": 16,
        "body": 17, "headline": 17, "title3": 20, "title2": 22, "title1": 28, "title": 28, "largetitle": 34
    ]

    private static func color(_ token: String) -> NSColor? {
        if let named = colors[token.lowercased()] { return named }
        let digits = token.dropFirst()
        guard token.first == "#", [6, 8].contains(digits.count), digits.allSatisfy(\.isHexDigit),
              let value = UInt32(digits, radix: 16) else { return nil }
        let rgba = digits.count == 6 ? (value << 8) | 255 : value
        func component(_ shift: Int) -> CGFloat { CGFloat((rgba >> shift) & 255) / 255 }
        return NSColor(srgbRed: component(24), green: component(16), blue: component(8), alpha: component(0))
    }

    init(_ source: String, picture: CGRect) throws {
        guard !source.isEmpty, source.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw InkFailure.command
        }
        let parts = source.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let scan = Scanner(string: String(parts[0]))
        scan.locale = Locale(identifier: "en_US_POSIX")
        scan.charactersToBeSkipped = .whitespaces
        let maximum = max(picture.width, picture.height)
        func token() throws -> String {
            guard let word = scan.scanUpToCharacters(from: .whitespaces) else { throw InkFailure.command }
            return word
        }
        func number(comma: Bool = false) throws -> CGFloat {
            if comma, scan.scanString(",") == nil { throw InkFailure.command }
            guard let value = scan.scanDouble(), value.isFinite else { throw InkFailure.command }
            return CGFloat(value)
        }
        func length(comma: Bool = false) throws -> CGFloat {
            let value = try number(comma: comma)
            guard value > 0 else { throw InkFailure.command }
            return min(value, maximum)
        }
        func point(comma: Bool = false) throws -> CGPoint {
            let x = try number(comma: comma), y = try number(comma: true)
            guard x >= picture.minX, x < picture.maxX, y >= picture.minY, y < picture.maxY else {
                throw InkFailure.command
            }
            return CGPoint(x: x - picture.minX, y: y - picture.minY)
        }
        func color() throws -> NSColor {
            guard let result = Self.color(try token()) else { throw InkFailure.command }
            return result
        }

        let kind = try token().lowercased()
        guard kind == "label" || parts.count == 1 else { throw InkFailure.command }
        let first = try point()
        switch kind {
        case "line":
            shape = .line([first, try point(comma: true)])
        case "polyline":
            var points = [first, try point()]
            while !scan.isAtEnd {
                let cursor = scan.currentIndex
                guard scan.scanDouble() != nil else { break }
                scan.currentIndex = cursor
                points.append(try point())
            }
            shape = .line(points)
        case "rect", "platter":
            let last = try point(comma: true)
            guard last.x > first.x, last.y > first.y else { throw InkFailure.command }
            let rect = CGRect(x: first.x, y: first.y, width: last.x - first.x, height: last.y - first.y)
            shape = kind == "rect" ? .rect(rect) : .platter(rect)
        case "circle":
            shape = .circle(first, try length(comma: true))
        case "arc":
            let r = try length(comma: true)
            let start = try number(comma: true), end = try number(comma: true)
            guard start != end, abs(start) <= 360, abs(end) <= 360 else { throw InkFailure.command }
            shape = .arc(first, r, start, end)
        case "label":
            guard parts.count == 2 else { throw InkFailure.command }
            let text = parts[1].trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { throw InkFailure.command }
            shape = .label(first, text)
        default: throw InkFailure.command
        }

        var selectedSize = false
        while !scan.isAtEnd {
            let word = try token()
            switch word.lowercased() {
            case "stroke" where kind != "label" && kind != "platter":
                stroke = try color()
            case "fill" where ["line", "rect", "circle"].contains(kind):
                fill = try color()
            case "width" where kind != "label" && kind != "platter":
                width = try length()
            case "tint" where kind == "platter":
                fill = try color()
            case "radius" where kind == "platter":
                radius = try length()
            case "emphasized" where kind == "label":
                emphasized = true
            case "style" where kind == "label" && !selectedSize:
                guard let size = Self.styles[try token().lowercased()] else { throw InkFailure.command }
                fontSize = size
                selectedSize = true
            case "size" where kind == "label" && !selectedSize:
                fontSize = try length()
                selectedSize = true
            case "font" where kind == "label":
                guard scan.scanString("\"") != nil, let family = scan.scanUpToString("\""),
                      !family.isEmpty, scan.scanString("\"") != nil,
                      NSFont(name: family, size: fontSize) != nil else { throw InkFailure.command }
                fontName = family
            case "id":
                guard name == nil else { throw InkFailure.command }
                name = try token()
            default:
                guard let base = Self.color(word), kind != "platter" else { throw InkFailure.command }
                stroke = base
            }
        }
    }

    @MainActor func render(in size: CGSize) {
        render(in: size, progress: 1)
    }

    /// Renders the drawing as it appears at `progress` (0 = nothing, 1 = final).
    /// `render(in:)` is exactly `render(in:progress: 1)`.
    @MainActor func render(in size: CGSize, progress: Double) {
        let p = min(max(progress, 0), 1)
        guard p > 0 else { return }
        switch shape {
        case .platter:
            return // Composited by InkCanvas between vector layers.
        case let .label(origin, text):
            renderLabel(origin: origin, text: text, in: size, progress: p)
        case .rect, .circle, .arc, .line:
            renderStroke(progress: p)
        }
    }

    @MainActor
    private func renderLabel(origin: CGPoint, text: String, in size: CGSize, progress: Double) {
        let alpha = InkMotion.labelAlpha(progress)
        guard alpha > 0.001 else { return }
        var font = fontName.flatMap { NSFont(name: $0, size: fontSize) }
            ?? NSFont.systemFont(ofSize: fontSize)
        if emphasized { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        let rect = CGRect(origin: origin, size: CGSize(width: size.width - origin.x, height: size.height - origin.y))
        let scale = InkMotion.labelScale(progress)
        let color = alpha < 0.999 ? stroke.withAlphaComponent(stroke.alphaComponent * CGFloat(alpha)) : stroke
        NSGraphicsContext.saveGraphicsState()
        if scale != 1, let context = NSGraphicsContext.current?.cgContext {
            context.translateBy(x: origin.x, y: origin.y)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -origin.x, y: -origin.y)
        }
        (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: [.font: font, .foregroundColor: color])
        NSGraphicsContext.restoreGraphicsState()
    }

    @MainActor
    private func renderStroke(progress: Double) {
        // Fills keep the full silhouette and fade in as the outline lands.
        if let fill {
            let alpha = fill.alphaComponent * CGFloat(InkMotion.fillAlpha(progress))
            if alpha > 0.001, let path = fillPath() {
                fill.withAlphaComponent(alpha).setFill()
                path.fill()
            }
        }
        guard let centerline = InkGeometry.centerline(for: shape) else { return }
        let trim = InkGeometry.trim(centerline, progress: progress)
        let segments = InkGeometry.pressureSegments(for: trim, baseWidth: width)
        stroke.setStroke()
        for segment in segments {
            let path = NSBezierPath()
            path.move(to: segment.start)
            path.line(to: segment.end)
            path.lineWidth = segment.width
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()
        }
        // The moving pen tip: a soft dot that rides the growing stroke and
        // disappears when the stroke has landed on its final frame.
        if progress < 1 {
            let tipWidth = InkPressure.width(base: width, at: progress)
            let radius = max(1, tipWidth * 0.5 + 0.35)
            stroke.setFill()
            NSBezierPath(ovalIn: CGRect(x: trim.tip.x - radius, y: trim.tip.y - radius,
                                        width: radius * 2, height: radius * 2)).fill()
        }
    }

    private func fillPath() -> NSBezierPath? {
        switch shape {
        case let .rect(rect):
            return NSBezierPath(rect: rect)
        case let .circle(center, radius):
            return NSBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius,
                                               width: radius * 2, height: radius * 2))
        case let .line(points):
            let path = NSBezierPath()
            guard let first = points.first else { return nil }
            path.move(to: first)
            for point in points.dropFirst() { path.line(to: point) }
            return path
        case .arc, .platter, .label:
            return nil
        }
    }
}

@MainActor
private final class InkAnchorTracker {
    let anchor: InkWindowAnchor
    private(set) var currentFrame: CGRect
    private(set) var transform: CGAffineTransform = .identity
    private(set) var consecutiveFailures = 0
    private(set) var isStalled = false

    init(anchor: InkWindowAnchor) {
        self.anchor = anchor
        self.currentFrame = anchor.windowFrame
    }

    /// Reads AX position+size with a short timeout and updates the picture-space
    /// transform. Returns true only when the transform actually changed.
    @discardableResult
    func poll() -> Bool {
        guard let frame = InkAXWindowFrame.read(anchor.window) else {
            consecutiveFailures += 1
            // AX can go away with the window or a revoked permission. Back off
            // after a second of misses instead of polling a dead element forever.
            if consecutiveFailures >= 30 { isStalled = true }
            return false
        }
        return update(currentFrame: frame)
    }

    /// Applies an observed window frame (also the seam used by tests instead of
    /// an AX round trip). Returns true only when the transform changed.
    @discardableResult
    func update(currentFrame frame: CGRect) -> Bool {
        consecutiveFailures = 0
        guard frame != currentFrame else { return false }
        currentFrame = frame
        let next = anchor.transform(for: frame)
        guard next != transform else { return false }
        transform = next
        return true
    }
}

enum InkAXWindowFrame {
    /// One AX round trip for position+size (the same shape as Desktop.bounds,
    /// kept local so Ink compiles standalone with its tests). 80 ms timeout.
    static func read(_ window: AXUIElement) -> CGRect? {
        AXUIElementSetMessagingTimeout(window, 0.08)
        var values: CFArray?
        let attributes = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
        guard AXUIElementCopyMultipleAttributeValues(window, attributes, .stopOnError, &values) == .success,
              let items = values as? [CFTypeRef], items.count == 2,
              items.allSatisfy({ CFGetTypeID($0) == AXValueGetTypeID() }) else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(items[0] as! AXValue, .cgPoint, &origin),
              AXValueGetValue(items[1] as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }
}

@MainActor
private final class InkVectorItem {
    let drawing: InkDrawing
    let timing: InkAnimationTiming
    let playbackID: UInt64
    let anchor: InkAnchorTracker?
    var progress: Double = 0
    var isFinished = false

    init(drawing: InkDrawing, timing: InkAnimationTiming, playbackID: UInt64, anchor: InkAnchorTracker?) {
        self.drawing = drawing
        self.timing = timing
        self.playbackID = playbackID
        self.anchor = anchor
    }
}

@MainActor
final class InkMaterialPlatter: NSVisualEffectView {
    convenience init(frame: CGRect, tint: NSColor?) {
        self.init(frame: frame)
        material = .popover
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.masksToBounds = true
        if let tint {
            let overlay = NSView(frame: bounds)
            overlay.autoresizingMask = [.width, .height]
            overlay.wantsLayer = true
            overlay.layer?.backgroundColor = tint.cgColor
            addSubview(overlay)
        }
    }
}

@MainActor
private final class InkPlatterItem {
    let view: NSView
    let rect: CGRect
    let radius: CGFloat
    let timing: InkAnimationTiming
    let playbackID: UInt64
    let anchor: InkAnchorTracker?
    var progress: Double = 0
    var isFinished = false

    init(rect: CGRect, radius: CGFloat, tint: NSColor?,
         timing: InkAnimationTiming, playbackID: UInt64, anchor: InkAnchorTracker?) {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: rect)
            glass.tintColor = tint
            view = glass
        } else {
            view = InkMaterialPlatter(frame: rect, tint: tint)
        }
        self.rect = rect
        self.radius = radius
        self.timing = timing
        self.playbackID = playbackID
        self.anchor = anchor
        view.alphaValue = 0
        updateRadius(scale: 1)
    }

    func updateRadius(scale: CGFloat) {
        let limit = min(view.frame.width, view.frame.height) / 2
        let value = max(0, min(radius * scale, limit))
        if #available(macOS 26.0, *), let glass = view as? NSGlassEffectView {
            glass.cornerRadius = value
        } else {
            view.layer?.cornerRadius = value
        }
    }
}

@MainActor
private final class InkView: NSView {
    override var isFlipped: Bool { true }
    var items: [InkVectorItem] = []

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: bounds).addClip()
        let context = NSGraphicsContext.current?.cgContext
        for item in items {
            NSGraphicsContext.saveGraphicsState()
            if let transform = item.anchor?.transform, !transform.isIdentity, let context {
                context.concatenate(transform)
            }
            item.drawing.render(in: bounds.size, progress: item.progress)
            NSGraphicsContext.restoreGraphicsState()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Advances every item; returns the playbacks whose drawing just completed.
    func advance(to time: TimeInterval) -> (changed: Bool, finished: [UInt64]) {
        var changed = false
        var finished: [UInt64] = []
        for item in items where !item.isFinished {
            let progress = item.timing.progress(at: time)
            if progress != item.progress {
                item.progress = progress
                changed = true
            }
            if item.timing.isFinished(at: time) {
                item.progress = 1
                item.isFinished = true
                changed = true
                finished.append(item.playbackID)
            }
        }
        if changed { needsDisplay = true }
        return (changed, finished)
    }

    var hasUnfinishedItems: Bool { items.contains { !$0.isFinished } }

    /// Snap matching items to the final frame without waiting for the timer.
    func finishImmediately(playbackID: UInt64) -> [UInt64] {
        var finished: [UInt64] = []
        for item in items where !item.isFinished && item.playbackID == playbackID {
            item.progress = 1
            item.isFinished = true
            finished.append(item.playbackID)
        }
        if !finished.isEmpty { needsDisplay = true }
        return finished
    }
}

@MainActor
private final class InkPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // The capture covers the entire display, not just the visible frame below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
final class InkCanvas: NSView {
    override var isFlipped: Bool { true }

    /// Called when one appended drawing finishes its animation (or is snapped).
    var onPlaybackFinished: ((UInt64) -> Void)?

    private var platterItems: [InkPlatterItem] = []
    private var anchorTrackers: [InkAnchorTracker] = []
    private var animationTimer: Timer?
    private var anchorTimer: Timer?

    private static let animationInterval: TimeInterval = 1.0 / 60.0
    private static let anchorInterval: TimeInterval = 1.0 / 30.0

    /// True while any appended drawing is still growing.
    var isAnimating: Bool {
        for view in subviews.compactMap({ $0 as? InkView }) where view.hasUnfinishedItems { return true }
        return platterItems.contains { !$0.isFinished }
    }

    /// Diagnostic for tests: the frame timer must be gone once all ink settled.
    var animationTimerScheduled: Bool { animationTimer != nil }

    func append(_ drawing: InkDrawing, anchor: InkWindowAnchor? = nil, playbackID: UInt64 = 0) {
        let timing = InkAnimationTiming(start: ProcessInfo.processInfo.systemUptime,
                                        duration: InkMotion.duration(for: drawing))
        let tracker = anchor.map { tracker(for: $0) }
        if case let .platter(rect) = drawing.shape {
            let item = InkPlatterItem(rect: rect, radius: drawing.radius, tint: drawing.fill,
                                       timing: timing, playbackID: playbackID, anchor: tracker)
            addSubview(item.view)
            platterItems.append(item)
            if tracker != nil { ensureAnchorTimer() }
            ensureAnimationTimer()
            return
        }
        // Keep consecutive vector marks together, without drawing labels behind the glass.
        let layer: InkView
        if let existing = subviews.last as? InkView {
            layer = existing
        } else {
            layer = InkView(frame: bounds)
            addSubview(layer)
        }
        layer.items.append(InkVectorItem(drawing: drawing, timing: timing,
                                         playbackID: playbackID, anchor: tracker))
        layer.needsDisplay = true
        if tracker != nil { ensureAnchorTimer() }
        ensureAnimationTimer()
    }

    private func tracker(for anchor: InkWindowAnchor) -> InkAnchorTracker {
        if let existing = anchorTrackers.first(where: { $0.anchor.matches(anchor) }) { return existing }
        let tracker = InkAnchorTracker(anchor: anchor)
        anchorTrackers.append(tracker)
        return tracker
    }

    // MARK: Animation timer

    private func ensureAnimationTimer() {
        guard animationTimer == nil else { return }
        let timer = Timer(timeInterval: Self.animationInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickAnimations() }
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    private func stopAnimationTimer() {
        animationTimer?.invalidate()
        animationTimer = nil
    }

    private func tickAnimations() {
        advanceAnimations(to: ProcessInfo.processInfo.systemUptime)
    }

    /// Steps every animation to `time`. The timer calls this with system uptime;
    /// headless tests can call it directly to avoid sleeping on a run loop.
    func advanceAnimations(to time: TimeInterval) {
        var finished: [UInt64] = []
        for view in subviews.compactMap({ $0 as? InkView }) {
            finished.append(contentsOf: view.advance(to: time).finished)
        }
        for item in platterItems where !item.isFinished {
            let progress = item.timing.progress(at: time)
            if progress != item.progress {
                item.progress = progress
                item.view.alphaValue = InkMotion.platterAlpha(progress)
            }
            if item.timing.isFinished(at: time) {
                item.progress = 1
                item.view.alphaValue = 1
                item.isFinished = true
                finished.append(item.playbackID)
            }
        }
        for id in finished { onPlaybackFinished?(id) }
        if !isAnimating { stopAnimationTimer() }
    }

    /// Fast-forwards drawings belonging to one playback (used when a wait is
    /// cancelled so no stroke is left half drawn).
    func finishImmediately(playbackID: UInt64) {
        var finished: [UInt64] = []
        for view in subviews.compactMap({ $0 as? InkView }) {
            finished.append(contentsOf: view.finishImmediately(playbackID: playbackID))
        }
        for item in platterItems where !item.isFinished && item.playbackID == playbackID {
            item.progress = 1
            item.view.alphaValue = 1
            item.isFinished = true
            finished.append(item.playbackID)
        }
        for id in finished { onPlaybackFinished?(id) }
        if !isAnimating { stopAnimationTimer() }
    }

    // MARK: Window anchor polling

    private func ensureAnchorTimer() {
        guard anchorTimer == nil else { return }
        guard anchorTrackers.contains(where: { !$0.isStalled }) else { return }
        let timer = Timer(timeInterval: Self.anchorInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollAnchors() }
        }
        RunLoop.main.add(timer, forMode: .common)
        anchorTimer = timer
    }

    private func stopAnchorTimer() {
        anchorTimer?.invalidate()
        anchorTimer = nil
    }

    /// Test/simulation seam: apply an observed window frame to a known anchor
    /// without waiting for the 30 Hz AX poll. Returns false for unknown anchors.
    @discardableResult
    func applyAnchorFrame(_ frame: CGRect, for anchor: InkWindowAnchor) -> Bool {
        guard let tracker = anchorTrackers.first(where: { $0.anchor.matches(anchor) }) else { return false }
        guard tracker.update(currentFrame: frame) else { return false }
        for view in subviews.compactMap({ $0 as? InkView }) { view.needsDisplay = true }
        for item in platterItems { applyAnchor(to: item) }
        return true
    }

    /// Diagnostic for tests: the anchor transform applied to each vector drawing,
    /// in draw order.
    var vectorAnchorTransforms: [CGAffineTransform] {
        subviews.compactMap({ $0 as? InkView }).flatMap { view in
            view.items.map { $0.anchor?.transform ?? .identity }
        }
    }

    /// One ~30 Hz AX poll: position+size for every live anchored window.
    private func pollAnchors() {
        var changed = false
        for tracker in anchorTrackers where !tracker.isStalled {
            if tracker.poll() { changed = true }
        }
        if changed {
            for view in subviews.compactMap({ $0 as? InkView }) { view.needsDisplay = true }
            for item in platterItems { applyAnchor(to: item) }
        }
        if !anchorTrackers.contains(where: { !$0.isStalled }) { stopAnchorTimer() }
    }

    private func applyAnchor(to item: InkPlatterItem) {
        guard let tracker = item.anchor else { return }
        let transform = tracker.transform
        let frame = item.rect.applying(transform)
        let scale = min(hypot(transform.a, transform.b), hypot(transform.c, transform.d))
        item.view.frame = frame
        item.updateRadius(scale: scale)
    }

    /// Invalidate timers and drop state; called by `Ink.clear()` before closing
    /// the panel, so no callback or timer outlives the ink layer.
    func cancelAll() {
        stopAnimationTimer()
        stopAnchorTimer()
        onPlaybackFinished = nil
        for view in subviews.compactMap({ $0 as? InkView }) { view.items.removeAll() }
        platterItems.removeAll()
        anchorTrackers.removeAll()
    }

    deinit {
        animationTimer?.invalidate()
        anchorTimer?.invalidate()
    }
}

/// Awaitable handle returned by `Ink.draw`.
@MainActor
final class InkPlayback {
    let id: UInt64
    private weak var ink: Ink?
    private(set) var isFinished = false
    private(set) var wasCancelled = false
    private var remaining = 1
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    init(id: UInt64, ink: Ink? = nil) {
        self.id = id
        self.ink = ink
    }

    /// Called by Ink/canvas when one animated item of this draw completed.
    func completeOne() {
        guard !isFinished else { return }
        remaining -= 1
        guard remaining <= 0 else { return }
        finish(cancelled: wasCancelled)
    }

    private func finish(cancelled: Bool) {
        guard !isFinished else { return }
        wasCancelled = cancelled
        isFinished = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending.values { continuation.resume(returning: !cancelled) }
        ink?.playbackDidFinish(self)
    }

    /// Fast-forward the drawing(s) belonging to this playback and complete it.
    func cancelAndFinish() {
        guard !isFinished else { return }
        wasCancelled = true
        if let ink { ink.snapPlayback(id: id) }
        if !isFinished { finish(cancelled: true) }
    }

    /// Abort without fast-forwarding; `Ink.clear()` tears the views down anyway.
    func abort() {
        guard !isFinished else { return }
        wasCancelled = true
        finish(cancelled: true)
    }

    private func waitWasCancelled(_ waiter: UUID) {
        guard let continuation = waiters.removeValue(forKey: waiter) else { return }
        wasCancelled = true
        if let ink { ink.snapPlayback(id: id) }
        if !isFinished { finish(cancelled: true) }
        continuation.resume(returning: false)
    }

    /// Wait until this draw call's ink has finished growing.
    /// Returns true when the animation reached its final frame; false when the
    /// calling task was cancelled (or the playback was cancelled/cleared).
    /// A cancelled wait fast-forwards the ink to its final frame first.
    @discardableResult
    func wait() async -> Bool {
        if isFinished { return !wasCancelled }
        if Task.isCancelled {
            cancelAndFinish()
            return false
        }
        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if isFinished {
                    continuation.resume(returning: !wasCancelled)
                } else if Task.isCancelled {
                    cancelAndFinish()
                    continuation.resume(returning: false)
                } else {
                    waiters[waiter] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.waitWasCancelled(waiter)
            }
        }
    }
}

/// ScreenCaptureKit excludes this app's entire process, including panels added after capture starts.
@MainActor
final class Ink {
    private var panels = [CGDirectDisplayID: NSPanel]()
    private var names = Set<String>()
    private var playbacks: [UInt64: InkPlayback] = [:]
    private var nextPlaybackID: UInt64 = 1

    @discardableResult
    func draw(_ text: String, display: CGDirectDisplayID, metadata: [String: Any],
              anchor: InkWindowAnchor? = nil) throws -> InkPlayback {
        let surface = try InkSurface(display: display, metadata: metadata)
        let drawing = try InkDrawing(text, picture: surface.picture)
        guard CGDisplayBounds(display) == surface.bounds,
              let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display
              }) else { throw InkFailure.display }
        if let anchor {
            guard anchor.display == surface.bounds, anchor.picture == surface.picture else { throw InkFailure.anchor }
        }
        if let name = drawing.name, names.contains(name) { throw InkFailure.duplicate }
        let panel: NSPanel
        if let current = panels[display] {
            panel = current
        } else {
            panel = InkPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            let view = InkCanvas(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.onPlaybackFinished = { [weak self] id in self?.playbackItemFinished(id) }
            panel.contentView = view
            view.bounds = CGRect(origin: .zero, size: surface.picture.size)
            panels[display] = panel
        }
        guard let view = panel.contentView as? InkCanvas, view.bounds.size == surface.picture.size,
              panel.frame == screen.frame else { throw InkFailure.display }
        if let name = drawing.name { names.insert(name) }
        let id = nextPlaybackID
        nextPlaybackID &+= 1
        let playback = InkPlayback(id: id, ink: self)
        playbacks[id] = playback
        view.append(drawing, anchor: anchor, playbackID: id)
        panel.orderFrontRegardless()
        return playback
    }

    fileprivate func playbackItemFinished(_ id: UInt64) {
        playbacks[id]?.completeOne()
    }

    fileprivate func playbackDidFinish(_ playback: InkPlayback) {
        if playbacks[playback.id] === playback { playbacks.removeValue(forKey: playback.id) }
    }

    fileprivate func snapPlayback(id: UInt64) {
        for panel in panels.values {
            (panel.contentView as? InkCanvas)?.finishImmediately(playbackID: id)
        }
    }

    /// Wait for every ink animation that is currently in flight.
    /// Returns true when they all reached their final frame; false when waiting
    /// was cancelled (remaining drawings snap to their final frames).
    @discardableResult
    func waitForPlayback() async -> Bool {
        let active = playbacks.values.filter { !$0.isFinished }
        guard !active.isEmpty else { return !Task.isCancelled }
        for (index, playback) in active.enumerated() {
            if Task.isCancelled {
                for rest in active[index...] where !rest.isFinished { rest.cancelAndFinish() }
                return false
            }
            if !(await playback.wait()) {
                for rest in active[(index + 1)...] where !rest.isFinished { rest.cancelAndFinish() }
                return false
            }
        }
        return true
    }

    func clear() {
        let active = Array(playbacks.values)
        playbacks.removeAll()
        for playback in active { playback.abort() }
        for panel in panels.values {
            (panel.contentView as? InkCanvas)?.cancelAll()
            panel.close()
        }
        panels.removeAll()
        names.removeAll()
    }
}
