import CoreGraphics
import Foundation

// Standalone, headless checks for the pointer timeline.
//
//   xcrun swiftc -swift-version 5 -target arm64-apple-macosx14.0 -parse-as-library \
//     Sources/Motion.swift Sources/Action.swift Sources/PointerMotion.swift \
//     Tests/PointerMotionTests.swift -o /tmp/skydive-pointertests
//   /tmp/skydive-pointertests
//
// No AppKit window is created: every check drives PointerMotionModel with
// synthetic timestamps, exactly like the display link does at runtime.

@main
struct PointerMotionTests {
    static let hz = 60.0
    static let dt = 1.0 / hz

    static func main() {
        testGlideAndArrival()
        testReaimStartsFromCurrentVisualPosition()
        testDismissFadesInsteadOfPopping()
        testDismissCancelsGlideWithoutArrival()
        testQuickPressAlwaysShrinksAndRipples()
        testRippleTiming()
        testCountdownRing()
        testThinkingStandbyBob()
        testInterruptBounceAndFade()
        testNewAimCancelsInterrupt()
        testReduceMotion()
        print("PASS: pointer glide/re-aim continuity, press pulse + ripple, countdown ring, standby bob, interrupt bounce/fade, dismiss fade, Reduce Motion")
    }

    // MARK: Glide

    static func testGlideAndArrival() {
        var model = PointerMotionModel()
        precondition(!model.isPresented)
        precondition(model.alpha == 0 && model.target == nil && !model.isMoving)

        let mouse = CGPoint(x: 120, y: 90)
        let destination = CGPoint(x: 620, y: 390)
        let immediate = model.aim(at: destination, now: 10, mouse: mouse)
        precondition(!immediate.arrived)
        precondition(model.isPresented && model.target == destination)
        precondition(model.isMoving(at: 10))
        precondition(model.move?.from == mouse && model.move?.to == destination)
        precondition(model.visualPosition == mouse, "the first show starts at the real pointer")

        var time = 10.0
        var arrivals = 0
        var arrivalsAt: TimeInterval?
        var previous = model.visualPosition
        var travelled: CGFloat = 0
        while time < 11.0 {
            time += dt
            let step = model.step(now: time)
            if step.arrived { arrivals += 1; arrivalsAt = time }
            let p = model.displayPosition(at: time)
            travelled += hypot(p.x - previous.x, p.y - previous.y)
            previous = p
            if arrivals > 0 { break }
        }
        precondition(arrivals == 1, "arrival should be reported exactly once")
        precondition(model.visualPosition == destination, "the glide endpoint is exact")
        precondition(!model.isMoving(at: time))
        let expected = TimedPointerMove(from: mouse, to: destination, startTime: 10,
                                        duration: model.move?.duration ?? 0.5, overshoot: 0.6)
        precondition(arrivalsAt! >= 10 + TimedPointerMove.duration(forDistance: hypot(320, 300)) - 1e-9)
        precondition(travelled > hypot(destination.x - mouse.x, destination.y - mouse.y) * 0.9)

        // A second arrival must not be reported when nobody is moving.
        let quiet = model.step(now: time + 1)
        precondition(!quiet.arrived && !quiet.dismissed)

        // Overshoot is the shared TimedPointerMove's; verify it actually leans
        // past the target before settling (reads from the shared type, not a
        // second curve implementation).
        let overshootMove = TimedPointerMove(from: mouse, to: destination, startTime: 0, overshoot: 0.6)
        var peak: CGFloat = 0
        for i in 0...120 {
            peak = max(peak, overshootMove.position(at: overshootMove.duration * Double(i) / 120).x)
        }
        precondition(peak > destination.x && peak < destination.x + 40)
        precondition(expected.duration > 0)
    }

    // MARK: Re-aim

    static func testReaimStartsFromCurrentVisualPosition() {
        var model = PointerMotionModel()
        let a = CGPoint(x: 100, y: 100)
        let b = CGPoint(x: 700, y: 500)
        _ = model.aim(at: a, now: 0, mouse: CGPoint(x: 40, y: 40))
        var time = 0.0
        for _ in 0..<12 { time += dt; _ = model.step(now: time) }
        precondition(model.isMoving)
        let oldMove = model.move
        precondition(oldMove != nil)

        // Sample the old glide at the exact re-aim instant, then aim somewhere new.
        let reaimTime = time + 0.001
        _ = model.step(now: reaimTime)
        let before = model.displayPosition(at: reaimTime)
        _ = model.aim(at: b, now: reaimTime, mouse: CGPoint(x: 5, y: 5))
        let after = model.displayPosition(at: reaimTime)
        precondition(model.target == b && model.isMoving)
        precondition(hypot(after.x - before.x, after.y - before.y) < 0.001,
                     "a re-aim during a glide must start from the current visual position")
        precondition(model.move?.from == before, "new move starts at the drawn tip")
        precondition(model.move != oldMove, "re-aim starts a fresh glide")

        // Also no jump on the first display tick after the re-aim: the shared
        // ease-out-back starts briskly, but it is a continuation of the curve
        // (a fraction of the remaining distance), never a teleport.
        let next = reaimTime + dt
        _ = model.step(now: next)
        let firstFrame = model.displayPosition(at: next)
        let remaining = hypot(b.x - before.x, b.y - before.y)
        precondition(hypot(firstFrame.x - before.x, firstFrame.y - before.y) < remaining * 0.3,
                     "first frame after re-aim should continue the curve, not jump")
        precondition(hypot(firstFrame.x - model.move!.position(at: next).x,
                           firstFrame.y - model.move!.position(at: next).y) < 1e-9,
                     "the displayed frame is exactly the new TimedPointerMove curve")

        // And it still arrives exactly at the new target.
        var t = next
        var arrived = false
        while t < 3.0 {
            t += dt
            if model.step(now: t).arrived { arrived = true; break }
        }
        precondition(arrived && model.visualPosition == b && !model.isMoving)

        // Aiming at the same target while gliding must not restart the move.
        let c = CGPoint(x: 200, y: 200)
        let d = CGPoint(x: 600, y: 450)
        _ = model.aim(at: c, now: 3.0, mouse: b)
        for _ in 0..<5 { t += dt; _ = model.step(now: t) }
        let moveBefore = model.move
        _ = model.aim(at: c, now: t, mouse: .zero)
        precondition(model.move == moveBefore, "same-target aim must not restart the glide")
        precondition(model.target == c)
        var t2 = t
        while model.isMoving(at: t2) { t2 += dt; _ = model.step(now: t2) }
        precondition(model.visualPosition == c)
        _ = d
    }

    // MARK: Dismiss

    static func testDismissFadesInsteadOfPopping() {
        var model = PointerMotionModel()
        let p = CGPoint(x: 300, y: 220)
        _ = model.aim(at: p, now: 0, mouse: p)      // no distance: already there
        var time = 0.0
        for _ in 0..<30 { time += dt; _ = model.step(now: time) }
        precondition(model.alpha == 1, "pointer should be fully visible")
        precondition(model.isPresented && model.visualPosition == p)

        _ = model.aim(at: nil, now: time)
        precondition(model.target == nil && !model.isMoving(at: time))
        precondition(model.isPresented, "target nil must fade, not pop")

        // Mid-fade: still visible, alpha strictly between 0 and 1.
        var t = time
        for _ in 0..<5 { t += dt; _ = model.step(now: t) }
        precondition(model.isPresented)
        precondition(model.alpha > 0.1 && model.alpha < 0.99,
                     "dismiss should fade through in-between alpha, got \(model.alpha)")

        var dismissedCount = 0
        while t < time + 1.0 {
            t += dt
            let s = model.step(now: t)
            if s.dismissed { dismissedCount += 1; break }
        }
        precondition(dismissedCount == 1)
        precondition(!model.isPresented && model.alpha == 0 && model.target == nil)
        precondition(model.visualPosition != p || !model.hasPosition,
                     "dismiss resets the position for the next first-show")
        // Further ticks are inert.
        let extra = model.step(now: t + 0.5)
        precondition(!extra.arrived && !extra.dismissed)
    }

    static func testDismissCancelsGlideWithoutArrival() {
        var model = PointerMotionModel()
        _ = model.aim(at: CGPoint(x: 800, y: 500), now: 0, mouse: CGPoint(x: 60, y: 60))
        var t = 0.05
        _ = model.step(now: t)
        precondition(model.isMoving)
        let s = model.aim(at: nil, now: t)
        precondition(!s.arrived)
        precondition(!model.isMoving && model.target == nil)
        var sawArrival = false
        var sawDismissed = false
        while t < 1.0 {
            t += dt
            let step = model.step(now: t)
            sawArrival = sawArrival || step.arrived
            if step.dismissed { sawDismissed = true; break }
        }
        precondition(sawDismissed && !sawArrival,
                     "a dismissed glide must not report arrival (waiters must not hang)")
        precondition(!model.isPresented)
    }

    // MARK: Press / ripple

    static func testQuickPressAlwaysShrinksAndRipples() {
        var model = PointerMotionModel()
        let p = CGPoint(x: 420, y: 260)
        _ = model.aim(at: p, now: 0, mouse: p)
        var time = 0.0
        for _ in 0..<20 { time += dt; _ = model.step(now: time) }
        precondition(model.alpha == 1)

        // Down and up in the same run-loop turn: no display tick in between.
        model.press(now: time)
        model.release(now: time + 0.004)
        precondition(model.ripples.count == 1)
        let ripple = model.ripples[0]

        var minScale = 1.0
        var maxRippleRadiusAt = time
        var sawVisibleRipple = false
        var t = time
        for i in 0..<70 {
            t += dt
            _ = model.step(now: t)
            minScale = min(minScale, model.scale)
            if i == 6 {
                // ~100 ms after the back-to-back press/release: the shrink and
                // the expanded ripple must both be visible.
                precondition(model.ripples.count == 1)
                precondition(model.ripples[0].radius(at: t) > 20,
                             "ripple should be expanding after an instant release")
                sawVisibleRipple = model.ripples[0].progress(at: t) > 0.1
                maxRippleRadiusAt = t
            }
        }
        precondition(sawVisibleRipple)
        precondition(minScale < 0.85,
                     "a back-to-back down/up must still visibly shrink the cursor (min \(minScale))")
        precondition(model.ripples.isEmpty, "ripple should finish and be pruned")
        precondition(!model.isPressed)
        precondition(abs(model.scale - 1) < 0.02, "release eases the cursor back to 1")
        precondition(ripple.progress(at: time) == 0)
        _ = maxRippleRadiusAt

        // While held, the cursor stays shrunk around 0.8.
        var held = PointerMotionModel()
        _ = held.aim(at: p, now: 0, mouse: p)
        held.press(now: 0)
        var th = 0.0
        for _ in 0..<30 { th += dt; _ = held.step(now: th) }
        precondition(abs(held.scale - 0.80) < 0.02, "held press should sit near 0.8, got \(held.scale)")
        held.release(now: th)
        for _ in 0..<30 { th += dt; _ = held.step(now: th) }
        precondition(abs(held.scale - 1) < 0.02)
    }

    static func testRippleTiming() {
        let origin = CGPoint(x: 10, y: 20)
        let ripple = PointerRipple(startedAt: 100, origin: origin, duration: 0.4)
        precondition(ripple.progress(at: 100) == 0)
        precondition(abs(ripple.progress(at: 100.2) - 0.5) < 1e-9)
        precondition(ripple.progress(at: 100.4) == 1)
        precondition(ripple.isFinished(at: 100.4) && !ripple.isFinished(at: 100.39))
        precondition(ripple.radius(at: 100) == PointerGeometry.rippleStartRadius)
        precondition(ripple.radius(at: 100.2) > ripple.radius(at: 100))
        precondition(ripple.radius(at: 100.4) > ripple.radius(at: 100.2))
        precondition(ripple.opacity(at: 100) > ripple.opacity(at: 100.2))
        precondition(ripple.opacity(at: 100.2) > ripple.opacity(at: 100.4))
        precondition(ripple.opacity(at: 100) <= 0.62 + 1e-9, "ripple is transparent, never opaque")
        precondition(ripple.lineWidth(at: 100) > ripple.lineWidth(at: 100.4))
        precondition(ripple.origin == origin)

        let calm = PointerRipple(startedAt: 0, origin: origin, reducedMotion: true)
        precondition(calm.radius(at: 0.4) < ripple.radius(at: 100.4),
                     "Reduce Motion scales the ripple down")
    }

    // MARK: Countdown ring

    static func testCountdownRing() {
        var model = PointerMotionModel()
        let p = CGPoint(x: 300, y: 300)
        _ = model.aim(at: p, now: 0, mouse: p)
        var time = 0.0
        for _ in 0..<10 { time += dt; _ = model.step(now: time) }
        precondition(model.countdown == nil && model.ringAlpha < 0.001)

        let full = ConfirmCountdown(id: "a", totalMS: 1000, remainingMS: 1000)
        model.update(activity: .acting, countdown: full, now: 1.0)
        precondition(model.activity == .acting)
        precondition(model.countdown != nil)
        precondition(abs((model.countdown?.nominalProgress ?? 0) - 1) < 1e-9)
        precondition(abs((model.countdown?.progress(at: 1.0) ?? 0) - 1) < 1e-9)

        // Ring fades in over a few display ticks.
        var t = 1.0
        for _ in 0..<12 { t += dt; _ = model.step(now: t) }
        precondition(model.ringAlpha > 0.8, "ring should be visible during the countdown, got \(model.ringAlpha)")

        // 50 ms cadence messages: remaining/total drives the trim and the
        // value is extrapolated smoothly between updates.
        model.update(activity: .acting, countdown: ConfirmCountdown(id: "a", totalMS: 1000, remainingMS: 500), now: 2.0)
        precondition(abs((model.countdown?.progress(at: 2.0) ?? 0) - 0.5) < 1e-9)
        precondition(abs((model.countdown?.progress(at: 2.25) ?? 0) - 0.25) < 1e-9)
        precondition(model.countdown?.progress(at: 2.9) == 0, "progress is clamped at 0")
        precondition(abs((model.countdown?.progress(at: 1.9) ?? 0) - 0.5) < 1e-9,
                     "clamp elapsed before the message timestamp")
        // Progress never increases toward the future; 1 -> 0 clockwise.
        var last: CGFloat = 1
        for i in 0...25 {
            let value = model.countdown!.progress(at: 2.0 + Double(i) * 0.02)
            precondition(value <= last + 1e-9)
            last = value
        }

        // Clearing the countdown removes the ring.
        model.update(activity: .acting, countdown: nil, now: 2.1)
        precondition(model.countdown == nil)
        var clearT = 2.1
        for _ in 0..<30 { clearT += dt; _ = model.step(now: clearT) }
        precondition(model.ringAlpha < 0.01, "ring should fade away when countdown clears, got \(model.ringAlpha)")

        // Ring is not drawn while the pointer is hidden even if state lingers.
        precondition(model.alpha == 1) // pointer still parked
        let c = ConfirmCountdown(id: "b", totalMS: 1000, remainingMS: 1000)
        model.update(activity: .thinking, countdown: c, now: clearT)
        for _ in 0..<10 { clearT += dt; _ = model.step(now: clearT) }
        precondition(model.ringAlpha > 0.5)
        model.hideImmediately()
        precondition(model.ringAlpha == 0 && model.countdown == nil)
    }

    // MARK: Standby bob

    static func testThinkingStandbyBob() {
        var model = PointerMotionModel()
        let p = CGPoint(x: 300, y: 300)
        _ = model.aim(at: p, now: 0, mouse: p)   // zero distance, no glide
        var t = 0.0
        var minBob: CGFloat = 0
        var maxBob: CGFloat = 0
        for _ in 0..<140 {          // ~2.3 s, enough for a full low-frequency cycle
            t += dt
            _ = model.step(now: t)
            precondition(abs(model.bobOffset) <= PointerGeometry.bobAmplitude + 0.001,
                         "bob must stay within ±1.5 pt (got \(model.bobOffset))")
            minBob = min(minBob, model.bobOffset)
            maxBob = max(maxBob, model.bobOffset)
        }
        precondition(maxBob > 1.2 && minBob < -1.2,
                     "thinking standby should gently bob ±~1.5pt, got [\(minBob), \(maxBob)]")
        precondition(abs(model.displayPosition(at: t).y - model.visualPosition.y - model.bobOffset) < 1e-9)

        // While pressed, the bob is suppressed (eased out quickly).
        model.press(now: t)
        for _ in 0..<20 { t += dt; _ = model.step(now: t) }
        precondition(abs(model.bobOffset) < 0.05, "do not bob while pressed, got \(model.bobOffset)")
        model.release(now: t)
        for _ in 0..<30 { t += dt; _ = model.step(now: t) }

        // While moving, the bob is suppressed.
        let far = CGPoint(x: 900, y: 520)
        _ = model.aim(at: far, now: t, mouse: .zero)
        let moveStart = t
        while model.isMoving(at: t) && t < moveStart + 1.5 {
            let wasMoving = model.isMoving(at: t)
            t += dt
            _ = model.step(now: t)
            if wasMoving && model.isMoving(at: t) {
                precondition(abs(model.bobOffset) < 0.01, "do not bob while moving, got \(model.bobOffset)")
            }
        }
        precondition(!model.isMoving(at: t) && model.visualPosition == far)

        // Other activities are steady as well.
        model.update(activity: .listening, countdown: nil, now: t)
        for _ in 0..<40 { t += dt; _ = model.step(now: t) }
        precondition(abs(model.bobOffset) < 0.01, "standby bob is a thinking-only cue")

        // And a countdown keeps the pointer steady while it is being paced.
        model.update(activity: .thinking, countdown: ConfirmCountdown(id: "c", totalMS: 1000, remainingMS: 900), now: t)
        for _ in 0..<40 { t += dt; _ = model.step(now: t) }
        precondition(abs(model.bobOffset) < 0.01, "no bob while the countdown ring is active")
    }

    // MARK: Interrupt

    static func testInterruptBounceAndFade() {
        var model = PointerMotionModel()
        let p = CGPoint(x: 300, y: 300)
        _ = model.aim(at: p, now: 0, mouse: p)
        var t = 0.0
        for _ in 0..<30 { t += dt; _ = model.step(now: t) }
        precondition(model.alpha == 1)
        let interruptStart = t
        _ = model.interrupt(now: interruptStart)
        precondition(model.target == nil && !model.isMoving)
        precondition(model.isPresented && model.alpha > 0.99,
                     "interrupt must fade, not vanish")
        precondition(model.isInterrupting)

        var peakScale: CGFloat = 0
        var peakHop: CGFloat = 0
        var sawMidFade = false
        var dismissed = 0
        var step: PointerStep
        while t < interruptStart + 0.6 {
            t += dt
            step = model.step(now: t)
            if step.arrived { preconditionFailure("interrupt must not report an arrival") }
            if step.dismissed { dismissed += 1; break }
            peakScale = max(peakScale, model.displayScale(at: t))
            peakHop = max(peakHop, model.displayPosition(at: t).y - model.visualPosition.y)
            if model.alpha > 0.05 && model.alpha < 0.95 { sawMidFade = true }
        }
        precondition(peakScale > 1.05, "interrupt should overshoot the scale a little, got \(peakScale)")
        precondition(peakHop > 0.5, "interrupt should hop a little, got \(peakHop)")
        precondition(sawMidFade, "interrupt fades through in-between alpha")
        precondition(dismissed == 1)
        precondition(!model.isPresented && model.alpha == 0)
        precondition(model.interruptedAt == nil)
        let quiet = model.step(now: t + 0.5)
        precondition(!quiet.dismissed && !quiet.arrived)
    }

    static func testNewAimCancelsInterrupt() {
        var model = PointerMotionModel()
        let p = CGPoint(x: 300, y: 300)
        _ = model.aim(at: p, now: 0, mouse: p)
        var t = 0.0
        for _ in 0..<20 { t += dt; _ = model.step(now: t) }
        _ = model.interrupt(now: t)
        for _ in 0..<5 { t += dt; _ = model.step(now: t) }
        precondition(model.isInterrupting && model.alpha < 1)

        let drawn = model.displayPosition(at: t)
        let newTarget = CGPoint(x: 100, y: 120)
        _ = model.aim(at: newTarget, now: t, mouse: .zero)
        precondition(!model.isInterrupting && model.target == newTarget && model.isPresented)
        let after = model.displayPosition(at: t)
        precondition(hypot(after.x - drawn.x, after.y - drawn.y) < 0.001,
                     "new aim during an interrupt fade continues from the drawn tip")

        var arrived = false
        let start = t
        while t < start + 2.0 {
            t += dt
            if model.step(now: t).arrived { arrived = true; break }
        }
        precondition(arrived && model.visualPosition == newTarget)
        for _ in 0..<20 { t += dt; _ = model.step(now: t) }
        precondition(model.alpha == 1, "cancelling the interrupt restores full opacity")
    }

    // MARK: Reduce Motion

    static func testReduceMotion() {
        var model = PointerMotionModel(reduceMotion: true)
        let mouse = CGPoint(x: 80, y: 80)
        let target = CGPoint(x: 820, y: 560)
        _ = model.aim(at: target, now: 0, mouse: mouse)
        precondition(model.move?.overshoot == 0, "Reduce Motion disables glide overshoot")
        var t = 0.0
        var arrived = false
        while t < 2.0 {
            t += dt
            if model.step(now: t).arrived { arrived = true; break }
        }
        precondition(arrived && model.visualPosition == target)
        var maxBob: CGFloat = 0
        for _ in 0..<120 { t += dt; _ = model.step(now: t); maxBob = max(maxBob, abs(model.bobOffset)) }
        precondition(maxBob < 0.001, "Reduce Motion removes the standby bob")

        _ = model.interrupt(now: t)
        var peak: CGFloat = 0
        var tt = t
        while tt < t + 0.5 {
            tt += dt
            let s = model.step(now: tt)
            if s.dismissed { break }
            peak = max(peak, model.displayScale(at: tt))
        }
        precondition(peak < 1.05, "Reduce Motion tones the interrupt bounce down (peak \(peak))")
        precondition(!model.isPresented)
    }
}
