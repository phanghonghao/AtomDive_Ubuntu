import AppKit
import QuartzCore

/// The virtual pointer overlay.
///
/// Owns a click-through, borderless `NSPanel` at `.statusBar` level (no shadow,
/// clear background, joins all Spaces/full-screen aux) that draws the CUACursor
/// artwork with a refined halo. Movement and feedback are driven by
/// `PointerMotionModel` at display refresh through a `CADisplayLink`.
///
/// Points use the same AppKit-global bottom-left screen coordinate convention
/// as `Companion.mark` / `Desktop.point(for:in:)`.
@MainActor
final class PointerOverlay: NSObject {
    private let panel: PointerPanel
    private let view: PointerView
    private var model = PointerMotionModel()
    private var link: CADisplayLink?
    private var windowIsUp = false
    private var lastWindowOrigin = CGPoint.zero
    private var hasWindowOrigin = false
    private var waiters: [UInt64: CheckedContinuation<Bool, Never>] = [:]
    private var nextWaiterID: UInt64 = 0

    // MARK: Read-only diagnostics

    /// True while the panel is on screen (including a fade-out).
    var isVisible: Bool { model.isPresented }
    /// True while a glide is in flight.
    var isMoving: Bool { model.isMoving(at: CACurrentMediaTime()) }
    /// Logical destination, AppKit screen points.
    var targetPoint: CGPoint? { model.target }
    /// Base (un-bobbed) tip position, AppKit screen points.
    var visualPoint: CGPoint { model.visualPosition }
    /// Where the cursor tip is drawn right now (includes standby bob/hop).
    var displayPoint: CGPoint { model.displayPosition(at: CACurrentMediaTime()) }

    // MARK: Lifecycle

    /// Pass `cursor` only to override the artwork (e.g. in a snapshot test);
    /// the default is `Artwork.cursor`. Evaluated inside the
    /// main-actor initializer so the shared `Artwork` cache stays isolated.
    init(cursor: NSImage? = nil) {
        view = PointerView(frame: CGRect(origin: .zero, size: PointerGeometry.panelSize))
        panel = PointerPanel(size: PointerGeometry.panelSize)
        super.init()
        view.cursorImage = cursor ?? Artwork.cursor
        view.autoresizingMask = [.width, .height]
        panel.contentView = view
        model.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    // MARK: Input / presentation API

    /// Aim the pointer at an AppKit-global point (bottom-left origin, same
    /// convention as `Companion.mark`). The first show starts from the real
    /// mouse position and glides from there. `nil` dismisses after a short
    /// fade and cancels any pending `waitForArrival()` waiters.
    func aim(at point: CGPoint?) {
        let now = CACurrentMediaTime()
        refreshMotionPreference()
        _ = model.aim(at: point, now: now, mouse: NSEvent.mouseLocation)

        guard model.isPresented else {
            resolveWaiters(false)
            stopAndHide()
            return
        }

        _ = advance(now)
        guard model.isPresented else {
            // A fade that was already in flight finished right before this aim.
            resolveWaiters(false)
            stopAndHide()
            return
        }
        if !model.isMoving(at: now) {
            // No glide (already parked, or a zero-distance aim): either the
            // live target is reached or the pointer is dismissing.
            resolveWaiters(model.target != nil)
        }
        view.present(model, now: now)
        updateWindow(now: now)
        ensureLink()
    }

    /// Press feedback: shrink the cursor to ~0.8 and emit an expanding,
    /// transparent ripple. The minimum visible pulse means back-to-back
    /// down/up events still read as a click; the ripple always plays out even
    /// if `release()` arrives immediately after.
    func press() {
        let now = CACurrentMediaTime()
        refreshMotionPreference()
        model.press(now: now)
        guard model.isPresented else { return }
        _ = advance(now)
        guard model.isPresented else { stopAndHide(); return }
        view.present(model, now: now)
        updateWindow(now: now)
        ensureLink()
    }

    /// Release the press: the scale spring eases the cursor back to 1.
    func release() {
        let now = CACurrentMediaTime()
        model.release(now: now)
        guard model.isPresented else { return }
        _ = advance(now)
        guard model.isPresented else { stopAndHide(); return }
        view.present(model, now: now)
        updateWindow(now: now)
        ensureLink()
    }

    /// Physical takeover / EventTap: a small bounce and fade-out rather than an
    /// abrupt disappearance. Cancels pending arrival waiters; a new `aim(at:)`
    /// during the fade cancels it and glides on from the current drawn spot.
    func interrupt() {
        let now = CACurrentMediaTime()
        refreshMotionPreference()
        model.interrupt(now: now)
        resolveWaiters(false)
        guard model.isPresented else {
            stopAndHide()
            return
        }
        _ = model.step(now: now)
        view.present(model, now: now)
        updateWindow(now: now)
        ensureLink()
    }

    /// Feed Companion's shared state: `VisualActivity` drives the shared phase
    /// clock / halo / thinking standby bob; `ConfirmCountdown?` drives the
    /// amber ClickPacing ring (remaining/total, 1 → 0, clockwise). Pass `nil`
    /// to clear the ring. Call with both values whenever either changes.
    func update(activity: VisualActivity, countdown: ConfirmCountdown?) {
        let now = CACurrentMediaTime()
        refreshMotionPreference()
        model.update(activity: activity, countdown: countdown, now: now)
        guard model.isPresented else { return }
        _ = advance(now)
        guard model.isPresented else { stopAndHide(); return }
        view.present(model, now: now)
        updateWindow(now: now)
        ensureLink()
    }

    /// Immediate hide (app hide / terminate / cleanup): no fade, resets the
    /// pointer and resolves any waiters with `false`.
    func hide() {
        model.hideImmediately()
        resolveWaiters(false)
        stopAndHide()
    }

    /// Suspend until the current glide has arrived (or been cancelled).
    ///
    /// - Returns: `true` when the pointer is settled at a live target (also
    ///   immediately when no glide is running); `false` if the aim was
    ///   dismissed with `aim(at: nil)`, interrupted, hidden, or the calling
    ///   task was cancelled.
    ///
    /// A newer `aim(at:)` during a glide keeps the waiter alive and resolves
    /// it when the new destination arrives. The wait is cancellation-safe.
    @discardableResult
    func waitForArrival() async -> Bool {
        let now = CACurrentMediaTime()
        guard model.isMoving(at: now) else {
            return model.isPresented && model.target != nil
        }

        let id = nextWaiterID
        nextWaiterID &+= 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                waiters[id] = continuation
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id)
            }
        }
    }

    // MARK: Display link

    private func ensureLink() {
        guard link == nil else { return }
        let newLink = view.displayLink(target: self, selector: #selector(displayTick(_:)))
        newLink.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        newLink.add(to: .main, forMode: .common)
        link = newLink
    }

    @objc private func displayTick(_ displayLink: CADisplayLink) {
        let now = CACurrentMediaTime()
        _ = advance(now)
        guard model.isPresented else {
            stopAndHide()
            return
        }
        updateWindow(now: now)
        view.present(model, now: now)
    }

    // MARK: Stepping / window plumbing

    /// Step the pure model and turn its one-shot outcomes into waiter
    /// continuations / window teardown.
    @discardableResult
    private func advance(_ now: TimeInterval) -> PointerStep {
        let step = model.step(now: now)
        if step.arrived { resolveWaiters(true) }
        if step.dismissed {
            resolveWaiters(false)
            stopAndHide()
        }
        return step
    }

    private func refreshMotionPreference() {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if model.reduceMotion != reduce { model.reduceMotion = reduce }
    }

    /// Position the panel so the cursor tip lands exactly on the model's drawn
    /// tip. Since the panel is centred on the tip, this is just tip - size/2 in
    /// AppKit's bottom-left screen space.
    private func updateWindow(now: TimeInterval) {
        let display = model.displayPosition(at: now)
        let origin = CGPoint(x: display.x - PointerGeometry.panelSize.width / 2,
                             y: display.y - PointerGeometry.panelSize.height / 2)

        if !windowIsUp {
            panel.setFrame(CGRect(origin: origin, size: PointerGeometry.panelSize), display: false)
            lastWindowOrigin = origin
            hasWindowOrigin = true
            panel.ignoresMouseEvents = true
            // First show: paint the initial frame before ordering the panel in,
            // so there is no blank-window flash at the old cursor position.
            view.displayIfNeeded()
            panel.orderFrontRegardless()
            windowIsUp = true
            return
        }
        guard !hasWindowOrigin
            || abs(origin.x - lastWindowOrigin.x) > 0.001
            || abs(origin.y - lastWindowOrigin.y) > 0.001 else { return }
        panel.setFrameOrigin(origin)
        lastWindowOrigin = origin
        hasWindowOrigin = true
    }

    private func stopAndHide() {
        link?.invalidate()
        link = nil
        if windowIsUp {
            panel.orderOut(nil)
            windowIsUp = false
        }
        hasWindowOrigin = false
    }

    // MARK: Arrival waiters

    private func resolveWaiters(_ value: Bool) {
        guard !waiters.isEmpty else { return }
        let pending = waiters
        waiters.removeAll()
        for (_, continuation) in pending { continuation.resume(returning: value) }
    }

    private func cancelWaiter(_ id: UInt64) {
        guard let continuation = waiters.removeValue(forKey: id) else { return }
        continuation.resume(returning: false)
    }
}
