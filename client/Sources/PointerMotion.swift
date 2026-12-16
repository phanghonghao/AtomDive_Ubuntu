import CoreGraphics
import Foundation

// Pure, headless motion model for the virtual pointer overlay.
//
// Everything the pointer does is a function of time: the timed glide
// (TimedPointerMove), the press scale spring (SpringValue), the expanding
// click ripple, the countdown ring, the thinking standby bob and the
// interrupt bounce/fade. PointerViews only draws the state produced here and
// PointerOverlay only schedules the display link and owns the NSPanel. Keeping
// the timeline pure makes the timing directly testable without an AppKit run
// loop.

/// Geometry of the overlay in AppKit points. The panel is centred on the
/// cursor hotspot, so the effects can always be drawn around the panel centre.
enum PointerGeometry {
    static let panelSize = CGSize(width: 240, height: 240)
    /// Cursor tip (hotspot) inside the panel. The view is flipped, so the
    /// coordinate is measured from the top-left; being the centre means the
    /// same value in bottom-left AppKit space.
    static let tip = CGPoint(x: panelSize.width / 2, y: panelSize.height / 2)
    /// Arrow canvas in points.
    static let cursorSize = CGSize(width: 28, height: 28)
    /// Hotspot from the top-left corner of the cursor canvas.
    static let cursorHotspot = CGPoint(x: 5, y: 4)
    /// Visual centre of the arrow body relative to its tip (top-left coords).
    static let bodyOffset = CGPoint(x: 8.5, y: 11)
    static let haloRadius: CGFloat = 18
    static let haloArcRadius: CGFloat = 22
    static let countdownRadius: CGFloat = 27.5
    static let countdownLineWidth: CGFloat = 2.8
    static let rippleStartRadius: CGFloat = 10
    static let rippleEndRadius: CGFloat = 54
    /// Standby bob amplitude while thinking and stationary (± points, vertical).
    static let bobAmplitude: CGFloat = 1.5
}

/// Shared timing for the pointer's press spring, fade and ripple.
enum PointerTiming {
    static let appear: TimeInterval = 0.14
    static let dismiss: TimeInterval = 0.19
    static let pressPulse: TimeInterval = 0.13
    static let pressResponse: Double = 0.14
    static let pressDamping: Double = 0.78
    static let pressedScale: Double = 0.80
    static let ripple: TimeInterval = 0.46
    static let interruptBounce: TimeInterval = 0.28
    static let interruptDelay: TimeInterval = 0.06
    static let interruptFade: TimeInterval = 0.27
    static var interruptDuration: TimeInterval { interruptDelay + interruptFade }
    static let trail: TimeInterval = 0.22
    static let ringFadeTau: Double = 0.07
    static let bobRiseTau: Double = 0.10
    static let bobFallTau: Double = 0.055
    static let minMoveDistance: CGFloat = 0.5
}

enum PointerEase {
    static func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }
    static func outCubic(_ value: Double) -> Double {
        let x = clamp(value)
        return 1 - pow(1 - x, 3)
    }
    /// Cubic smoothstep: zero slope at both ends, used for fades.
    static func smoother(_ value: Double) -> Double {
        let x = clamp(value)
        return x * x * (3 - 2 * x)
    }
}

/// The live countdown ring state. Companion publishes `remainingMS` every
/// 50 ms; between those ticks we extrapolate the remainder from the message
/// timestamp so the ring trims smoothly at display refresh instead of stepping
/// at 20 Hz.
struct PointerCountdownState: Equatable {
    let totalMS: Int
    let remainingMS: Int
    let receivedAt: TimeInterval

    var totalSeconds: TimeInterval { Double(max(totalMS, 1)) / 1000 }

    func remaining(at now: TimeInterval) -> TimeInterval {
        let elapsed = max(0, now - receivedAt)
        return max(0, Double(remainingMS) / 1000 - elapsed)
    }

    /// 1 at a fresh countdown, 0 when the remaining time runs out.
    func progress(at now: TimeInterval) -> CGFloat {
        guard totalMS > 0 else { return 0 }
        let fraction = remaining(at: now) / totalSeconds
        return CGFloat(min(max(fraction, 0), 1))
    }

    /// The progress directly implied by the last message (no extrapolation).
    var nominalProgress: CGFloat {
        guard totalMS > 0 else { return 0 }
        return CGFloat(min(max(Double(remainingMS) / Double(totalMS), 0), 1))
    }
}

/// One expanding, transparent ring started by a press. Its origin is stored in
/// AppKit screen points, so it stays at the clicked target even if the pointer
/// settles or fades.
struct PointerRipple: Equatable {
    let startedAt: TimeInterval
    let duration: TimeInterval
    let origin: CGPoint
    let reducedMotion: Bool

    init(startedAt: TimeInterval, origin: CGPoint,
         duration: TimeInterval = PointerTiming.ripple, reducedMotion: Bool = false) {
        self.startedAt = startedAt
        self.duration = duration
        self.origin = origin
        self.reducedMotion = reducedMotion
    }

    func progress(at now: TimeInterval) -> Double {
        guard duration > 0 else { return 1 }
        return PointerEase.clamp((now - startedAt) / duration)
    }

    func isFinished(at now: TimeInterval) -> Bool {
        now - startedAt >= duration
    }

    func radius(at now: TimeInterval) -> CGFloat {
        let p = progress(at: now)
        let eased = PointerEase.outCubic(p)
        let end = reducedMotion
            ? PointerGeometry.rippleStartRadius
                + (PointerGeometry.rippleEndRadius - PointerGeometry.rippleStartRadius) * 0.62
            : PointerGeometry.rippleEndRadius
        return PointerGeometry.rippleStartRadius
            + (end - PointerGeometry.rippleStartRadius) * CGFloat(eased)
    }

    /// Fades out as the ring expands; the ring never becomes opaque.
    func opacity(at now: TimeInterval) -> Double {
        let p = progress(at: now)
        return pow(1 - p, 1.5) * 0.62
    }

    func lineWidth(at now: TimeInterval) -> CGFloat {
        2.4 * (1 - 0.62 * CGFloat(progress(at: now)))
    }

    /// A brief, soft disc flash at the click origin in the first third of the
    /// ripple. Purely visual; separate from the expanding ring.
    func flashOpacity(at now: TimeInterval) -> Double {
        let p = progress(at: now)
        guard p < 0.34 else { return 0 }
        return (1 - p / 0.34) * 0.20
    }
}

/// A point sampled from the glide, for the faint trailing wake.
struct PointerTrailPoint: Equatable {
    let position: CGPoint
    let time: TimeInterval

    func freshness(at now: TimeInterval) -> Double {
        guard PointerTiming.trail > 0 else { return 0 }
        return PointerEase.clamp(1 - (now - time) / PointerTiming.trail)
    }
}

/// One-shot outcomes of a model step, consumed by PointerOverlay to resolve
/// `waitForArrival()` continuations and to order the panel out.
struct PointerStep: Equatable {
    var arrived = false
    var dismissed = false
}

/// The complete pointer timeline. Feed it absolute times (`CACurrentMediaTime`)
/// and call `step(now:)` once per display tick; read `displayPosition`,
/// `displayScale`, `alpha`, `phase`, `ripples`, `trail`, `countdown` and
/// `ringAlpha` to draw the frame.
struct PointerMotionModel: Equatable {
    // MARK: Configuration

    /// `NSWorkspace.shared.accessibilityDisplayShouldReduceMotion`: removes the
    /// glide overshoot and standby bob, and tones the interrupt bounce down.
    var reduceMotion: Bool

    // MARK: Logical / readable state

    private(set) var activity: VisualActivity = .thinking
    /// Logical destination, AppKit screen points (bottom-left origin).
    private(set) var target: CGPoint?
    /// Base (un-bobbed, un-bounced) tip position, AppKit screen points.
    private(set) var visualPosition: CGPoint = .zero
    private(set) var hasPosition = false
    /// True from first aim until a dismiss/interrupt fade has fully completed.
    private(set) var isPresented = false
    private(set) var alpha: Double = 0
    private(set) var phase: Double = 0
    private(set) var scale: Double = 1
    private(set) var isPressed = false
    private(set) var countdown: PointerCountdownState?
    private(set) var ringAlpha: Double = 0
    private(set) var ripples: [PointerRipple] = []
    private(set) var trail: [PointerTrailPoint] = []
    /// The active `TimedPointerMove`, if any.
    private(set) var move: TimedPointerMove?

    // MARK: Private timeline state

    private(set) var interruptedAt: TimeInterval?
    private(set) var pressPulseUntil: TimeInterval = 0
    private var dismissStart: TimeInterval?
    private var dismissFromAlpha: Double = 0
    private var appearStart: TimeInterval?
    private var appearFromAlpha: Double = 0
    private var interruptFromAlpha: Double = 0
    private var bobWeight: Double = 0
    private var scaleSpring = SpringValue(1)
    private var lastStepAt: TimeInterval?

    init(reduceMotion: Bool = false) {
        self.reduceMotion = reduceMotion
    }

    // MARK: Derived reads

    var isMoving: Bool { move != nil }

    /// Whether a glide is still running at `now` (closed-form; does not need a
    /// tick first).
    func isMoving(at now: TimeInterval) -> Bool {
        guard let move else { return false }
        return !move.isFinished(at: now)
    }

    var isInterrupting: Bool { interruptedAt != nil }
    var isDismissing: Bool { dismissStart != nil }

    /// True while the press hold (including the short minimum-visible pulse
    /// that makes a back-to-back down/up still read as a click) is active.
    func pressActive(at now: TimeInterval) -> Bool {
        isPressed || now < pressPulseUntil
    }

    /// Gentle thinking standby bob. Its weight is eased so pressing or arriving
    /// does not produce a positional snap; the offset never exceeds ±1.5 pt.
    var bobOffset: CGFloat {
        guard !reduceMotion, bobWeight > 0.0001 else { return 0 }
        return PointerGeometry.bobAmplitude * CGFloat(bobWeight) * CGFloat(sin(phase))
    }

    /// Where the cursor tip is actually drawn at `now`: base position plus the
    /// thinking bob (when allowed) or the short interrupt hop.
    func displayPosition(at now: TimeInterval) -> CGPoint {
        var point = visualPosition
        if let t0 = interruptedAt {
            let u = min(max((now - t0) / PointerTiming.interruptBounce, 0), 1)
            let curve = sin(Double.pi * u) * (1 - u)
            point.y += CGFloat(curve) * (reduceMotion ? 0.8 : 3.5)
        } else {
            point.y += bobOffset
        }
        return point
    }

    /// Cursor artwork scale at `now`: press shrink from the shared spring, plus
    /// a small scale overshoot during the interrupt bounce.
    func displayScale(at now: TimeInterval) -> CGFloat {
        var value = scale
        if let t0 = interruptedAt {
            let u = min(max((now - t0) / PointerTiming.interruptBounce, 0), 1)
            let curve = sin(Double.pi * u) * (1 - u)
            value += (reduceMotion ? 0.04 : 0.14) * curve
        }
        return CGFloat(value)
    }

    /// Current fade opacity. Time-based so fades are short and predictable; a
    /// new aim during a fade resumes from the in-between value rather than
    /// popping to full opacity.
    func currentAlpha(at now: TimeInterval) -> Double {
        if let t0 = interruptedAt {
            let elapsed = max(0, now - t0)
            let p = PointerEase.smoother((elapsed - PointerTiming.interruptDelay) / PointerTiming.interruptFade)
            return interruptFromAlpha * (1 - p)
        }
        if let t0 = dismissStart {
            let p = PointerEase.smoother((now - t0) / PointerTiming.dismiss)
            return dismissFromAlpha * (1 - p)
        }
        if let t0 = appearStart {
            let p = PointerEase.outCubic((now - t0) / PointerTiming.appear)
            return appearFromAlpha + (1 - appearFromAlpha) * p
        }
        return isPresented ? 1 : 0
    }

    // MARK: Aim / input events

    /// Aim at an AppKit screen point (bottom-left origin, the same convention
    /// as `Companion.mark`). `nil` dismisses after a short fade. On the first
    /// show (or after a completed fade) the glide starts from `mouse` — pass
    /// `NSEvent.mouseLocation` — so the virtual cursor never teleports.
    @discardableResult
    mutating func aim(at point: CGPoint?, now: TimeInterval, mouse: CGPoint = .zero) -> PointerStep {
        var result = PointerStep()

        // Fold a glide that reached its endpoint in wall-clock time before
        // this aim arrives (the display link may not have ticked yet).
        if let current = move {
            if now >= current.startTime + current.duration {
                visualPosition = current.to
                move = nil
                result.arrived = true
            } else {
                visualPosition = current.position(at: now)
            }
        }

        guard let point else {
            // Target nil = dismiss after a short fade, never pop.
            if isPresented {
                if interruptedAt != nil {
                    dismissFromAlpha = currentAlpha(at: now)
                    dismissStart = now
                    interruptedAt = nil
                } else if dismissStart == nil {
                    dismissFromAlpha = currentAlpha(at: now)
                    dismissStart = now
                }
            }
            target = nil
            move = nil
            return result
        }

        // Re-aiming at the same live target while gliding/parked is a no-op:
        // do not restart the glide or drop pending arrival continuations.
        if isPresented, hasPosition, let existing = target,
           hypot(existing.x - point.x, existing.y - point.y) < 0.01,
           interruptedAt == nil, dismissStart == nil,
           move != nil || hypot(visualPosition.x - point.x, visualPosition.y - point.y) < 0.01 {
            return result
        }

        let wasVisible = isPresented && hasPosition
        let priorPosition = displayPosition(at: now)

        if wasVisible {
            if interruptedAt != nil || dismissStart != nil {
                // A new aim cancels an interrupt/dismiss fade in place: keep
                // the current opacity and start the glide from the drawn tip.
                let priorAlpha = currentAlpha(at: now)
                interruptedAt = nil
                dismissStart = nil
                appearFromAlpha = priorAlpha
                appearStart = now
            }
        } else {
            // First show, or first show after the previous fade completed.
            visualPosition = mouse
            hasPosition = true
            isPresented = true
            appearFromAlpha = 0
            appearStart = now
            interruptedAt = nil
            dismissStart = nil
            bobWeight = 0
            alpha = 0
        }

        target = point
        let start = wasVisible ? priorPosition : mouse
        let distance = hypot(point.x - start.x, point.y - start.y)
        if distance <= PointerTiming.minMoveDistance {
            visualPosition = point
            move = nil
            bobWeight = 0
        } else {
            // Gentle overshoot, cancelled for Reduce Motion; the endpoint is
            // still exact at start + duration.
            let duration = TimedPointerMove.duration(forDistance: distance) * (reduceMotion ? 0.85 : 1)
            move = TimedPointerMove(from: start, to: point, startTime: now, duration: duration,
                                    overshoot: reduceMotion ? 0 : 0.6)
            visualPosition = start
            bobWeight = 0
        }
        return result
    }

    /// Press feedback: the scale spring shrinks to ~0.8 and a ripple starts.
    /// `pressPulse` guarantees the shrink is visible even when the synthetic
    /// down/up are posted in the same run-loop turn; the ripple always plays to
    /// completion independently of release.
    mutating func press(now: TimeInterval) {
        guard isPresented, target != nil, interruptedAt == nil, dismissStart == nil else { return }
        isPressed = true
        pressPulseUntil = max(pressPulseUntil, now + PointerTiming.pressPulse)
        ripples.append(PointerRipple(startedAt: now, origin: displayPosition(at: now),
                                     reducedMotion: reduceMotion))
        if ripples.count > 4 { ripples.removeFirst(ripples.count - 4) }
    }

    /// Release: let the shared spring ease the scale back to 1. A short press
    /// still finishes its minimum visible pulse first.
    mutating func release(now: TimeInterval) {
        isPressed = false
    }

    /// Physical takeover / event tap. Starts a small bounce (+ scale overshoot)
    /// and a short fade-out rather than vanishing; a new aim cancels it.
    @discardableResult
    mutating func interrupt(now: TimeInterval) -> PointerStep {
        let result = PointerStep()
        guard isPresented else { return result }
        interruptFromAlpha = currentAlpha(at: now)
        interruptedAt = now
        dismissStart = nil
        appearStart = nil
        target = nil
        move = nil
        isPressed = false
        pressPulseUntil = 0
        countdown = nil
        alpha = interruptFromAlpha
        return result
    }

    /// `update(activity:countdown:)` from Companion: activity drives the shared
    /// phase clock and standby bob; a countdown shows the ClickPacing ring.
    mutating func update(activity: VisualActivity, countdown: ConfirmCountdown?, now: TimeInterval) {
        self.activity = activity
        if let countdown, countdown.totalMS > 0 {
            self.countdown = PointerCountdownState(totalMS: countdown.totalMS,
                                                  remainingMS: countdown.remainingMS,
                                                  receivedAt: now)
        } else {
            self.countdown = nil
        }
    }

    /// Advance the timeline to `now`. Returns one-shot outcomes (arrival /
    /// fade complete); repeat calls with the same time are harmless.
    @discardableResult
    mutating func step(now: TimeInterval) -> PointerStep {
        var result = PointerStep()
        let dt = min(max(now - (lastStepAt ?? now), 0), 0.1)
        lastStepAt = now
        if dt > 0 { phase += dt * activity.phaseSpeed }

        // 1. Closed-form glide.
        var movingNow = false
        if let current = move {
            if now >= current.startTime + current.duration {
                visualPosition = current.to
                move = nil
                result.arrived = true
            } else {
                visualPosition = current.position(at: now)
                movingNow = true
            }
        }

        // Sample the wake while moving (and at the moment of arrival).
        if movingNow || result.arrived {
            let last = trail.last
            let gap = last.map { hypot(visualPosition.x - $0.position.x,
                                       visualPosition.y - $0.position.y) } ?? .greatestFiniteMagnitude
            if gap >= 1.5 {
                trail.append(PointerTrailPoint(position: visualPosition, time: now))
                if trail.count > 36 { trail.removeFirst(trail.count - 36) }
            }
        }
        trail.removeAll { now - $0.time > PointerTiming.trail }

        // 2. Press spring (semi-implicit, substepped by SpringValue).
        let pressedNow = pressActive(at: now)
        let scaleTarget = (pressedNow && interruptedAt == nil) ? PointerTiming.pressedScale : 1.0
        if dt > 0 {
            scaleSpring.step(toward: scaleTarget, dt: dt,
                             response: PointerTiming.pressResponse,
                             damping: PointerTiming.pressDamping)
            scale = scaleSpring.value
        }

        // 3. Standby bob weight. Only while thinking, stationary, unpressed,
        //    not counting down and not fading. Eased so it starts/stops softly.
        let bobAllowed = !reduceMotion && activity == .thinking && target != nil && isPresented
            && !movingNow && !pressedNow && interruptedAt == nil && dismissStart == nil
            && countdown == nil
        if dt > 0 {
            let targetWeight = bobAllowed ? 1.0 : 0.0
            let tau = targetWeight > bobWeight ? PointerTiming.bobRiseTau : PointerTiming.bobFallTau
            bobWeight += (targetWeight - bobWeight) * (1 - exp(-dt / tau))
            if abs(targetWeight - bobWeight) < 0.002 { bobWeight = targetWeight }
        }

        // 4. Click ripples, independent of the press scale.
        ripples.removeAll { $0.isFinished(at: now) }

        // 5. Countdown ring presence (fades out after the countdown clears).
        let ringTarget = (countdown != nil && isPresented) ? 1.0 : 0.0
        if dt > 0 {
            ringAlpha += (ringTarget - ringAlpha) * (1 - exp(-dt / PointerTiming.ringFadeTau))
            if abs(ringTarget - ringAlpha) < 0.002 { ringAlpha = ringTarget }
        } else if ringTarget == 0 {
            ringAlpha = 0
        }

        // 6. Opacity timeline and completion of fades.
        if let t0 = interruptedAt {
            if now - t0 >= PointerTiming.interruptDuration {
                hideImmediately()
                result.dismissed = true
            } else {
                alpha = currentAlpha(at: now)
            }
        } else if let t0 = dismissStart {
            if now - t0 >= PointerTiming.dismiss {
                hideImmediately()
                result.dismissed = true
            } else {
                alpha = currentAlpha(at: now)
            }
        } else if let t0 = appearStart {
            if now - t0 >= PointerTiming.appear {
                appearStart = nil
                alpha = 1
            } else {
                alpha = currentAlpha(at: now)
            }
        } else {
            alpha = isPresented ? 1 : 0
        }
        return result
    }

    /// Immediate hide (app hide/terminate, cleanup). Resets the pointer for the
    /// next first-show; phase/activity/reduceMotion survive so the shared clock
    /// does not jump.
    mutating func hideImmediately() {
        target = nil
        move = nil
        visualPosition = .zero
        hasPosition = false
        isPresented = false
        alpha = 0
        interruptedAt = nil
        isPressed = false
        pressPulseUntil = 0
        dismissStart = nil
        dismissFromAlpha = 0
        appearStart = nil
        appearFromAlpha = 0
        interruptFromAlpha = 0
        bobWeight = 0
        scaleSpring.reset(1)
        scale = 1
        countdown = nil
        ringAlpha = 0
        ripples.removeAll()
        trail.removeAll()
        lastStepAt = nil
    }
}
