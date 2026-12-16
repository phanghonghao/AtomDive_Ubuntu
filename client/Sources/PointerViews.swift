import AppKit
import CoreGraphics
import QuartzCore

/// The pointer follows VisualActivity; the countdown uses a distinct amber.
struct PointerColor {
    let r: CGFloat
    let g: CGFloat
    let b: CGFloat

    static let space = CGColorSpaceCreateDeviceRGB()
    static let white = PointerColor(r: 1, g: 1, b: 1)
    static let ink = PointerColor(r: 0.02, g: 0.03, b: 0.06)
    static let countdown = PointerColor(r: 1.0, g: 0.76, b: 0.34)

    static func accent(for activity: VisualActivity) -> PointerColor {
        switch activity {
        case .idle: return PointerColor(r: 0.66, g: 0.78, b: 0.95)
        case .listening: return PointerColor(r: 0.38, g: 0.88, b: 1.0)
        case .thinking: return PointerColor(r: 0.40, g: 0.68, b: 1.0)
        case .acting: return PointerColor(r: 0.52, g: 1.0, b: 0.84)
        }
    }

    func color(_ alpha: CGFloat) -> CGColor {
        CGColor(colorSpace: Self.space,
                components: [r, g, b, min(max(alpha, 0), 1)])!
    }
}

/// Draws one frame of the virtual pointer: faint trail, halo glow/rings,
/// click ripples, ClickPacing countdown ring and the CUACursor artwork. The
/// view is flipped (top-left origin); the cursor tip sits at `bounds` centre.
enum PointerRenderer {
    static func draw(in ctx: CGContext, bounds: CGRect, model: PointerMotionModel,
                     cursor: NSImage, now: TimeInterval) {
        let overall = CGFloat(model.alpha)
        guard overall > 0.001, model.isPresented else { return }

        ctx.saveGState()
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        let tip = CGPoint(x: bounds.midX, y: bounds.midY)
        let display = model.displayPosition(at: now)
        let panelOrigin = CGPoint(x: display.x - bounds.width / 2, y: display.y - bounds.height / 2)
        let height = bounds.height
        func local(_ screen: CGPoint) -> CGPoint {
            CGPoint(x: screen.x - panelOrigin.x, y: height - (screen.y - panelOrigin.y))
        }

        let accent = PointerColor.accent(for: model.activity)
        let energy = CGFloat(model.activity.energy)
        let phase = CGFloat(model.phase)
        let body = CGPoint(x: tip.x + PointerGeometry.bodyOffset.x,
                           y: tip.y + PointerGeometry.bodyOffset.y)

        drawTrail(ctx, model: model, now: now, overall: overall, accent: accent,
                  tip: tip, local: local)
        drawHalo(ctx, model: model, center: body, phase: phase, energy: energy,
                 overall: overall, accent: accent)
        drawRipples(ctx, model: model, now: now, overall: overall, accent: accent, local: local)
        drawCountdown(ctx, model: model, now: now, center: body, phase: phase,
                      overall: overall)
        drawCursor(ctx, cursor: cursor, tip: tip, scale: model.displayScale(at: now),
                   overall: overall)

        ctx.restoreGState()
    }

    // MARK: Trail

    private static func drawTrail(_ ctx: CGContext, model: PointerMotionModel, now: TimeInterval,
                                  overall: CGFloat, accent: PointerColor, tip: CGPoint,
                                  local: (CGPoint) -> CGPoint) {
        let alive = model.trail.filter { $0.freshness(at: now) > 0.001 }
        guard !alive.isEmpty else { return }

        // The window is only 240 pt wide, so fade the wake out before it reaches
        // the panel edge; otherwise the clip would read as a cut line.
        var samples: [(point: CGPoint, freshness: CGFloat, edge: CGFloat)] = []
        samples.reserveCapacity(alive.count)
        for sample in alive {
            let p = local(sample.position)
            let distance = hypot(p.x - tip.x, p.y - tip.y)
            let edge = 1 - CGFloat(PointerEase.smoother(Double((distance - 58) / 50)))
            let freshness = CGFloat(sample.freshness(at: now))
            if edge * freshness * freshness > 0.002 {
                samples.append((p, freshness, edge))
            }
        }
        guard !samples.isEmpty else { return }

        // Tapered connecting stroke: per-segment alpha follows the wake's age
        // and edge fade.
        if samples.count >= 2 {
            ctx.saveGState()
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            for index in 1..<samples.count {
                let a = samples[index - 1]
                let b = samples[index]
                let strength = min(a.edge, b.edge) * min(a.freshness, b.freshness)
                let alpha = strength * 0.13 * overall
                guard alpha > 0.0008 else { continue }
                ctx.setLineWidth(1.5 + 1.2 * strength)
                ctx.setStrokeColor(PointerColor.white.color(alpha))
                ctx.move(to: a.point)
                ctx.addLine(to: b.point)
                ctx.strokePath()
            }
            ctx.restoreGState()
        }

        for sample in samples {
            let strength = sample.edge * sample.freshness * sample.freshness
            let radius = 0.6 + 1.9 * sample.freshness
            ctx.setFillColor(accent.color(0.30 * strength * overall))
            ctx.fillEllipse(in: CGRect(x: sample.point.x - radius, y: sample.point.y - radius,
                                       width: radius * 2, height: radius * 2))
        }
    }

    // MARK: Halo

    private static func drawHalo(_ ctx: CGContext, model: PointerMotionModel, center: CGPoint,
                                 phase: CGFloat, energy: CGFloat, overall: CGFloat,
                                 accent: PointerColor) {
        // Soft breathing glow: the halo is brighter in higher-energy states.
        let pulse = 0.88 + 0.12 * sin(phase * 0.55 + 0.6)
        let glowAlpha = (0.13 + 0.17 * energy) * overall * pulse
        let glowRadius = 34 + 2.5 * sin(phase * 0.5)
        let gradient = CGGradient(colorsSpace: PointerColor.space,
                                  colors: [accent.color(glowAlpha),
                                           accent.color(glowAlpha * 0.42),
                                           accent.color(0)] as CFArray,
                                  locations: [0, 0.48, 1])
        if let gradient {
            ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0,
                                   endCenter: center, endRadius: glowRadius,
                                   options: [.drawsAfterEndLocation])
        }

        // Fine white halo ring with a little breathing.
        let radius = PointerGeometry.haloRadius * (1 + 0.035 * sin(phase * 0.7 + 0.3))
        strokeCircle(ctx, center: center, radius: radius, lineWidth: 3.0,
                     color: PointerColor.ink.color(0.20 * overall))
        strokeCircle(ctx, center: center, radius: radius, lineWidth: 1.25,
                     color: PointerColor.white.color((0.54 + 0.34 * energy) * overall))

        // Faint orbit track + rotating accent comet. The ring's speed is the
        // shared VisualActivity phase clock, so thinking reads as alive.
        let orbit = PointerGeometry.haloArcRadius
        strokeCircle(ctx, center: center, radius: orbit, lineWidth: 0.8,
                     color: accent.color(0.22 * overall))

        // During a ClickPacing countdown, calm the orbit so the amber ring is
        // the only moving trim on screen.
        let calm = 1 - 0.85 * CGFloat(model.ringAlpha)
        if calm > 0.05 {
            let start = phase - .pi / 2
            let sweep: CGFloat = 1.08
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 5, color: accent.color(0.60 * overall * calm))
            strokeArc(ctx, center: center, radius: orbit, start: start, sweep: sweep,
                      lineWidth: 1.9, color: accent.color(0.88 * overall * calm))
            ctx.restoreGState()
            strokeArc(ctx, center: center, radius: orbit, start: start + 0.12, sweep: sweep * 0.52,
                      lineWidth: 0.9, color: PointerColor.white.color(0.78 * overall * calm))
        }
    }

    // MARK: Ripples

    private static func drawRipples(_ ctx: CGContext, model: PointerMotionModel, now: TimeInterval,
                                    overall: CGFloat, accent: PointerColor,
                                    local: (CGPoint) -> CGPoint) {
        for ripple in model.ripples {
            let progress = ripple.progress(at: now)
            guard progress < 1 else { continue }
            let center = local(ripple.origin)

            // A soft flash at the click origin during the first third.
            let flash = CGFloat(ripple.flashOpacity(at: now))
            if flash > 0.002 {
                let radius = 8 + 22 * CGFloat(PointerEase.outCubic(progress))
                let gradient = CGGradient(colorsSpace: PointerColor.space,
                                          colors: [accent.color(flash * overall),
                                                   accent.color(flash * 0.35 * overall),
                                                   accent.color(0)] as CFArray,
                                          locations: [0, 0.55, 1])
                if let gradient {
                    ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0,
                                           endCenter: center, endRadius: radius,
                                           options: [])
                }
            }

            let radius = ripple.radius(at: now)
            let opacity = CGFloat(ripple.opacity(at: now)) * overall
            let lineWidth = ripple.lineWidth(at: now)

            // Dark underlay keeps the thin ring legible on bright desktops.
            strokeCircle(ctx, center: center, radius: radius, lineWidth: lineWidth + 1.7,
                         color: PointerColor.ink.color(opacity * 0.32))
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 6, color: accent.color(opacity * 0.85))
            strokeCircle(ctx, center: center, radius: radius, lineWidth: lineWidth,
                         color: PointerColor.white.color(opacity))
            ctx.restoreGState()
            strokeCircle(ctx, center: center, radius: radius, lineWidth: max(0.6, lineWidth * 0.42),
                         color: accent.color(opacity * 0.95))
        }
    }

    // MARK: Countdown ring

    private static func drawCountdown(_ ctx: CGContext, model: PointerMotionModel,
                                      now: TimeInterval, center: CGPoint, phase: CGFloat,
                                      overall: CGFloat) {
        guard let countdown = model.countdown else { return }
        let ringAlpha = CGFloat(model.ringAlpha) * overall
        guard ringAlpha > 0.004 else { return }

        let radius = PointerGeometry.countdownRadius
        let progress = CGFloat(countdown.progress(at: now))
        let warm = PointerColor.countdown

        // Clear, visible track: dark keyline + soft white circle.
        strokeCircle(ctx, center: center, radius: radius, lineWidth: 4.4,
                     color: PointerColor.ink.color(0.30 * ringAlpha))
        strokeCircle(ctx, center: center, radius: radius, lineWidth: 2.2,
                     color: PointerColor.white.color(0.20 * ringAlpha))

        guard progress > 0.001 else { return }
        let start = -CGFloat.pi / 2             // 12 o'clock
        let sweep = 2 * CGFloat.pi * progress   // clockwise in the flipped view

        // Underlay, glow and bright core.
        strokeArc(ctx, center: center, radius: radius, start: start, sweep: sweep,
                  lineWidth: 5.0, color: PointerColor.ink.color(0.34 * ringAlpha))
        let breathing = 0.9 + 0.1 * sin(phase * 1.6)
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 7, color: warm.color(0.72 * ringAlpha * breathing))
        strokeArc(ctx, center: center, radius: radius, start: start, sweep: sweep,
                  lineWidth: 2.9, color: warm.color(0.96 * ringAlpha))
        ctx.restoreGState()
        strokeArc(ctx, center: center, radius: radius, start: start, sweep: sweep,
                  lineWidth: 1.1, color: PointerColor.white.color(0.82 * ringAlpha * breathing))

        // A small bright bead at the leading end makes the trim direction read
        // as clockwise and gives the eye a precise remaining-time marker.
        let endAngle = start + sweep
        let bead = CGPoint(x: center.x + cos(endAngle) * radius,
                           y: center.y + sin(endAngle) * radius)
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 4, color: warm.color(0.85 * ringAlpha))
        ctx.setFillColor(PointerColor.white.color(0.95 * ringAlpha))
        ctx.fillEllipse(in: CGRect(x: bead.x - 2.2, y: bead.y - 2.2, width: 4.4, height: 4.4))
        ctx.restoreGState()
    }

    // MARK: Cursor

    private static func drawCursor(_ ctx: CGContext, cursor: NSImage, tip: CGPoint,
                                   scale: CGFloat, overall: CGFloat) {
        let hotspot = PointerGeometry.cursorHotspot
        let size = PointerGeometry.cursorSize
        let rect = CGRect(x: tip.x - hotspot.x * scale,
                          y: tip.y - hotspot.y * scale,
                          width: size.width * scale,
                          height: size.height * scale)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 1.6), blur: 3.2,
                      color: PointerColor.ink.color(0.55 * overall))
        cursor.draw(in: rect, from: .zero, operation: .sourceOver, fraction: overall,
                    respectFlipped: true, hints: nil)
        ctx.restoreGState()
    }

    // MARK: Path helpers

    private static func strokeCircle(_ ctx: CGContext, center: CGPoint, radius: CGFloat,
                                     lineWidth: CGFloat, color: CGColor) {
        guard radius > 0, lineWidth > 0 else { return }
        ctx.saveGState()
        ctx.setLineWidth(lineWidth)
        ctx.setStrokeColor(color)
        ctx.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                  width: radius * 2, height: radius * 2))
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// Sampled arc path (y-down view coordinates: increasing angle is clockwise
    /// on screen). Sampling instead of CGContext.addArc keeps the direction
    /// unambiguous under the flipped view transform.
    private static func strokeArc(_ ctx: CGContext, center: CGPoint, radius: CGFloat,
                                  start: CGFloat, sweep: CGFloat, lineWidth: CGFloat,
                                  color: CGColor) {
        guard radius > 0, lineWidth > 0, sweep > 0 else { return }
        let path = CGMutablePath()
        let steps = max(3, Int(abs(sweep) * radius / 1.25) + 1)
        for index in 0...steps {
            let angle = start + sweep * CGFloat(index) / CGFloat(steps)
            let point = CGPoint(x: center.x + cos(angle) * radius,
                                y: center.y + sin(angle) * radius)
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(lineWidth)
        ctx.setStrokeColor(color)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }
}

/// The click-through, borderless panel that hosts the pointer. It never
/// becomes key/main, never takes mouse events and rides above normal windows on
/// every Space and over full-screen apps.
final class PointerPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(size: CGSize) {
        super.init(contentRect: CGRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "Basalt Realtime · 虚拟指针"
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        animationBehavior = .none
        isMovable = false
        isMovableByWindowBackground = false
        isExcludedFromWindowsMenu = true
        isRestorable = false
        // The dock-panel look is not wanted here: no titlebar, no traffic lights.
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
    }
}

/// Retained drawing surface. `present(_:now:)` just records a snapshot and
/// asks AppKit to repaint; all timing decisions live in PointerMotionModel.
final class PointerView: NSView {
    var cursorImage: NSImage = NSImage()
    private var model = PointerMotionModel()
    private var frameTime: TimeInterval = 0

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

    func present(_ model: PointerMotionModel, now: TimeInterval) {
        self.model = model
        self.frameTime = now
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        PointerRenderer.draw(in: ctx, bounds: bounds, model: model,
                             cursor: cursorImage, now: frameTime)
    }
}
