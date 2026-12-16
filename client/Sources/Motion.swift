import CoreGraphics
import Foundation

// The microphone, pointer and countdown share one activity scale.
enum VisualActivity: Int, CaseIterable, Sendable {
    case idle, listening, thinking, acting

    /// Resting energy for the fluid surface: idle breathes, listening is driven
    /// by the FFT level, thinking flows faster and acting is crisp and bright.
    var energy: Double {
        switch self {
        case .idle: return 0.16
        case .listening: return 0.72
        case .thinking: return 0.56
        case .acting: return 0.92
        }
    }

    /// Base angular speed (radians/second) for the shared phase clock. The phase
    /// is an integral, never a function of `isListening`, so it keeps moving in
    /// every state instead of snapping back to zero.
    var phaseSpeed: Double {
        switch self {
        case .idle: return 0.46
        case .listening: return 1.35
        case .thinking: return 3.9
        case .acting: return 2.6
        }
    }
}

/// First-order low-pass filter (`value += (target - value) * (1 - e^-dt/tau)`).
/// Attack and release can use different constants, which is the "smoothly
/// damped" envelope needed for microphone level and state energy.
struct OnePoleValue: Equatable {
    var value: Double
    private(set) var initialized = false

    init(_ value: Double = 0) {
        self.value = value
    }

    mutating func reset(_ target: Double) {
        value = target
        initialized = true
    }

    @discardableResult
    mutating func step(toward target: Double, dt: Double,
                       attack: Double, release: Double) -> Double {
        let delta = max(0, dt)
        guard delta > 0 else { return value }
        if !initialized {
            value = target
            initialized = true
            return value
        }
        let tau = target >= value ? max(attack, 0.0001) : max(release, 0.0001)
        let alpha = 1 - exp(-delta / tau)
        value += (target - value) * alpha
        if abs(target - value) < 0.0001 { value = target }
        return value
    }
}

/// A damped spring integrated with semi-implicit Euler. Small substeps keep the
/// response stable at any display refresh rate (60, 120 Hz, or a skipped frame).
struct SpringValue: Equatable {
    var value: Double
    var velocity: Double

    init(_ value: Double = 0) {
        self.value = value
        self.velocity = 0
    }

    mutating func reset(_ target: Double) {
        value = target
        velocity = 0
    }

    @discardableResult
    mutating func step(toward target: Double, dt: Double,
                       response: Double = 0.32, damping: Double = 0.78) -> Double {
        guard dt > 0 else { return value }
        let total = min(max(dt, 0), 0.1)
        let omega = 2 * Double.pi / max(response, 0.02)
        let zeta = max(damping, 0.01)
        let count = max(1, Int(ceil(total / (1.0 / 240.0))))
        let h = total / Double(count)
        for _ in 0..<count {
            let accel = -omega * omega * (value - target) - 2 * zeta * omega * velocity
            velocity += accel * h
            value += velocity * h
        }
        return value
    }
}

/// A straight-line pointer glide with gentle overshoot followed by a settle.
/// The endpoint is exact at `start + duration`; the curve deliberately passes
/// the target by a few percent so the eye can read the destination before the
/// click lands.
struct TimedPointerMove: Equatable {
    let from: CGPoint
    let to: CGPoint
    let startTime: TimeInterval
    let duration: TimeInterval
    let overshoot: CGFloat

    init(from: CGPoint, to: CGPoint, startTime: TimeInterval,
         duration: TimeInterval? = nil, overshoot: CGFloat = 0.6) {
        let distance = hypot(to.x - from.x, to.y - from.y)
        self.from = from
        self.to = to
        self.startTime = startTime
        self.duration = duration ?? Self.duration(forDistance: distance)
        self.overshoot = overshoot
    }

    static func duration(forDistance distance: CGFloat) -> TimeInterval {
        let scaled = 0.16 + Double(distance) / 1500
        return min(0.52, max(0.18, scaled))
    }

    func progress(at time: TimeInterval) -> CGFloat {
        guard duration > 0 else { return 1 }
        if time <= startTime { return 0 }
        let t = min((time - startTime) / duration, 1)
        if t >= 1 { return 1 }
        // Ease-out-back with a restrained overshoot. c1=0 gives a pure cubic
        // ease-out, while c1 > 0 makes the cursor lean past the target once.
        let c1 = 1.70158 * overshoot
        let c3 = c1 + 1
        let x = CGFloat(t) - 1
        return 1 + c3 * x * x * x + c1 * x * x
    }

    func position(at time: TimeInterval) -> CGPoint {
        let p = progress(at: time)
        return CGPoint(x: from.x + (to.x - from.x) * p,
                       y: from.y + (to.y - from.y) * p)
    }

    func isFinished(at time: TimeInterval) -> Bool {
        time >= startTime + duration
    }
}

/// Convenience for a 2D spring used by view code.
struct SpringPoint: Equatable {
    var value: CGPoint
    var velocity: CGPoint

    init(_ value: CGPoint = .zero) {
        self.value = value
        self.velocity = .zero
    }

    mutating func reset(_ target: CGPoint) {
        value = target
        velocity = .zero
    }

    @discardableResult
    mutating func step(toward target: CGPoint, dt: Double,
                       response: Double = 0.3, damping: Double = 0.8) -> CGPoint {
        var x = SpringValue(Double(value.x))
        x.velocity = Double(velocity.x)
        x.step(toward: Double(target.x), dt: dt, response: response, damping: damping)
        var y = SpringValue(Double(value.y))
        y.velocity = Double(velocity.y)
        y.step(toward: Double(target.y), dt: dt, response: response, damping: damping)
        value = CGPoint(x: x.value, y: y.value)
        velocity = CGPoint(x: x.velocity, y: y.velocity)
        return value
    }
}
