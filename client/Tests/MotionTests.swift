import CoreGraphics
import Foundation

// Standalone checks for the shared motion vocabulary (no AppKit window needed).
// xcrun swiftc -swift-version 5 -target arm64-apple-macosx26.0 -parse-as-library \
//   client/Sources/Motion.swift client/Tests/MotionTests.swift -o /tmp/skydive-motiontests
@main
struct MotionTests {
    static func main() {
        // A glide starts at zero, eases past the target a little, and lands exactly at duration.
        let move = TimedPointerMove(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 430, y: 220),
                                    startTime: 100, overshoot: 0.6)
        precondition(move.position(at: 100) == CGPoint(x: 10, y: 20))
        precondition(move.position(at: 100 + move.duration) == CGPoint(x: 430, y: 220))
        precondition(move.position(at: 999) == CGPoint(x: 430, y: 220))
        var peak: CGFloat = 0
        for step in 0...120 {
            let t = 100 + move.duration * Double(step) / 120
            peak = max(peak, move.position(at: t).x)
        }
        precondition(peak > 430 && peak < 470, "expected a restrained overshoot, got \(peak)")
        precondition(!move.isFinished(at: 100 + move.duration * 0.5))
        precondition(move.isFinished(at: 100 + move.duration))
        // A zero-distance move still takes a tiny locked duration; it does not teleport.
        let still = TimedPointerMove(from: .zero, to: .zero, startTime: 0)
        precondition(still.position(at: still.duration) == .zero)
        precondition(TimedPointerMove.duration(forDistance: 100) < TimedPointerMove.duration(forDistance: 300))

        // The shared phase speed makes idle the slowest and thinking clearly faster.
        precondition(VisualActivity.idle.phaseSpeed < VisualActivity.listening.phaseSpeed)
        precondition(VisualActivity.thinking.phaseSpeed > VisualActivity.listening.phaseSpeed)
        precondition(VisualActivity.acting.energy > VisualActivity.thinking.energy)
        precondition(VisualActivity.idle.energy < VisualActivity.listening.energy)

        // One-pole filter: rises toward a step, and release is smooth/limited.
        var level = OnePoleValue()
        level.step(toward: 0, dt: 1.0 / 60, attack: 0.05, release: 0.25)
        precondition(level.value == 0) // first sample initialises
        let first = level.step(toward: 1, dt: 1.0 / 60, attack: 0.05, release: 0.25)
        precondition(first > 0 && first < 0.5)
        var attack = OnePoleValue(0); attack.reset(0)
        for _ in 0..<120 { attack.step(toward: 1, dt: 1.0 / 60, attack: 0.05, release: 0.25) }
        var fall = attack
        for _ in 0..<120 { fall.step(toward: 0, dt: 1.0 / 60, attack: 0.05, release: 1.2) }
        precondition(attack.value > 0.95)
        precondition(fall.value > 0.02 && fall.value < 0.8, "release should be damped, got \(fall.value)")

        // Spring round-trip in 2D: overshoots for an underdamped response, settles close, is frame-rate safe.
        var point = SpringPoint(CGPoint(x: 0, y: 0))
        point.reset(.zero)
        var peakX: CGFloat = 0
        for _ in 0..<240 {
            point.step(toward: CGPoint(x: 100, y: 40), dt: 1.0 / 120, response: 0.28, damping: 0.55)
            peakX = max(peakX, point.value.x)
        }
        precondition(peakX > 100)
        precondition(abs(point.value.x - 100) < 0.2 && abs(point.value.y - 40) < 0.1, "\(point.value)")
        var huge = SpringValue(0)
        huge.step(toward: 1, dt: 2.0)
        precondition(huge.value.isFinite && huge.value >= 0)

        print("PASS: pointer glide overshoot/settle, shared phase/energy ordering, damped level filter, 2D spring stability")
    }
}
