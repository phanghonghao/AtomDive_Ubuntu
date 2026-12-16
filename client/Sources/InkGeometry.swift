import AppKit

// MARK: - Deterministic ink motion (pure math, testable without a run loop)

/// Timeline-free timing for one appended drawing. Time is an absolute monotonic
/// timestamp supplied by the caller, so the same math drives the view timer and
/// headless tests.
struct InkAnimationTiming: Equatable {
    let start: TimeInterval
    let duration: TimeInterval

    init(start: TimeInterval = 0, duration: TimeInterval) {
        self.start = start
        self.duration = max(0, duration)
    }

    func linearProgress(at time: TimeInterval) -> Double {
        guard duration > 0 else { return time >= start ? 1 : 0 }
        return min(1, max(0, (time - start) / duration))
    }

    /// Eased 0...1 visual progress (smoothstep), matching a pen that accelerates
    /// then settles. `progress(at: start + duration / 2)` is exactly 0.5.
    func progress(at time: TimeInterval) -> Double {
        InkMotion.easeInOut(linearProgress(at: time))
    }

    func isFinished(at time: TimeInterval) -> Bool {
        time >= start + duration
    }
}

enum InkMotion {
    /// Smoothstep: ease in and out.
    static func easeInOut(_ t: Double) -> Double {
        let x = min(max(t, 0), 1)
        return x * x * (3 - 2 * x)
    }

    static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        guard edge1 > edge0 else { return x >= edge1 ? 1 : 0 }
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Fill fades in only after enough of the outline has been drawn.
    static func fillAlpha(_ progress: Double) -> Double {
        smoothstep(0.25, 0.95, progress)
    }

    /// Labels pop in: fade quickly and scale from 86% to full size.
    static func labelAlpha(_ progress: Double) -> Double {
        smoothstep(0, 0.55, progress)
    }

    static func labelScale(_ progress: Double) -> CGFloat {
        let x = min(max(progress, 0), 1)
        if x <= 0 { return 0.86 }
        if x >= 1 { return 1 }
        // A restrained ease-out-back so the text overshoots by a hair then lands.
        let c1 = 0.55
        let c3 = c1 + 1
        let y = x - 1
        let eased = 1 + c3 * y * y * y + c1 * y * y
        return 0.86 + 0.14 * CGFloat(eased)
    }

    /// Platter glass fades in rather than popping.
    static func platterAlpha(_ progress: Double) -> CGFloat {
        CGFloat(smoothstep(0, 1, progress))
    }

    static func duration(for drawing: InkDrawing) -> TimeInterval {
        switch drawing.shape {
        case .platter: return 0.32
        case .label: return 0.30
        case let .line(points):
            return strokeDuration(forLength: InkGeometry.length(of: points))
        case let .rect(rect):
            return strokeDuration(forLength: 2 * (rect.width + rect.height))
        case let .circle(_, radius):
            return strokeDuration(forLength: 2 * .pi * radius)
        case let .arc(_, radius, start, end):
            let sweep = InkGeometry.arcSweep(startAngle: start, endAngle: end)
            return strokeDuration(forLength: radius * sweep * .pi / 180)
        }
    }

    /// Long strokes take longer but settle just as crisply as short ones.
    static func strokeDuration(forLength length: CGFloat) -> TimeInterval {
        min(0.82, max(0.22, 0.18 + Double(max(0, length)) / 1500))
    }
}

/// Deterministic simulated pen pressure: touch-down, pressure swell, lift.
enum InkPressure {
    static let minimum: CGFloat = 0.55

    /// 0.55 at both ends, 1.0 at the middle of the stroke.
    static func value(at t: Double) -> CGFloat {
        let x = min(max(t, 0), 1)
        if x <= 0 || x >= 1 { return minimum }
        return minimum + (1 - minimum) * CGFloat(pow(sin(Double.pi * x), 0.7))
    }

    static func width(base: CGFloat, at t: Double) -> CGFloat {
        max(0, base) * value(at: t)
    }
}

/// One straight slice of a pressure-weighted stroke.
struct InkStrokeSegment: Equatable {
    let start: CGPoint
    let end: CGPoint
    let width: CGFloat
    let fraction: Double
}

/// Pure geometry that treats every strokable primitive as a polyline and trims
/// it by arc length (the AppKit freehand equivalent of strokeEnd).
enum InkGeometry {
    struct Trim: Equatable {
        let points: [CGPoint]
        let tip: CGPoint
        let fraction: Double
        let totalLength: CGFloat
    }

    static func length(of points: [CGPoint]) -> CGFloat {
        guard points.count > 1 else { return 0 }
        var total: CGFloat = 0
        for index in 1..<points.count {
            total += hypot(points[index].x - points[index - 1].x, points[index].y - points[index - 1].y)
        }
        return total
    }

    /// Trims a polyline to `progress` of its arc length, returning the pen tip.
    static func trim(_ points: [CGPoint], progress: Double) -> Trim {
        let fraction = min(max(progress, 0), 1)
        guard let start = points.first else {
            return Trim(points: [], tip: .zero, fraction: fraction, totalLength: 0)
        }
        let total = length(of: points)
        guard total > 0, points.count > 1 else {
            return Trim(points: [start], tip: start, fraction: fraction, totalLength: total)
        }
        if fraction <= 0 {
            return Trim(points: [start], tip: start, fraction: 0, totalLength: total)
        }
        if fraction >= 1 {
            return Trim(points: points, tip: points[points.count - 1], fraction: 1, totalLength: total)
        }
        let target = CGFloat(fraction) * total
        var result: [CGPoint] = [start]
        var travelled: CGFloat = 0
        for index in 1..<points.count {
            let a = points[index - 1], b = points[index]
            let segment = hypot(b.x - a.x, b.y - a.y)
            if travelled + segment < target {
                result.append(b)
                travelled += segment
                continue
            }
            let remain = target - travelled
            let t: CGFloat = segment > 0 ? min(max(remain / segment, 0), 1) : 0
            let tip = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            result.append(tip)
            return Trim(points: result, tip: tip, fraction: fraction, totalLength: total)
        }
        return Trim(points: points, tip: points[points.count - 1], fraction: 1, totalLength: total)
    }

    /// `NSBezierPath.appendArc` always sweeps counterclockwise (positive angle
    /// direction) and wraps when endAngle <= startAngle. Mirror that here.
    static func arcSweep(startAngle: CGFloat, endAngle: CGFloat) -> CGFloat {
        var sweep = endAngle - startAngle
        while sweep <= 0 { sweep += 360 }
        return sweep
    }

    static func circlePolyline(center: CGPoint, radius: CGFloat) -> [CGPoint] {
        let count = max(24, min(180, Int(ceil(2 * CGFloat.pi * radius / 2.5))))
        var points: [CGPoint] = []
        points.reserveCapacity(count + 1)
        for index in 0...count {
            let angle = -CGFloat.pi / 2 + 2 * CGFloat.pi * CGFloat(index) / CGFloat(count)
            points.append(CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius))
        }
        points[count] = points[0]
        return points
    }

    static func arcPolyline(center: CGPoint, radius: CGFloat,
                            startAngle: CGFloat, endAngle: CGFloat) -> [CGPoint] {
        let sweep = arcSweep(startAngle: startAngle, endAngle: endAngle)
        let length = radius * sweep * .pi / 180
        let count = max(12, min(180, Int(ceil(length / 2.5))))
        var points: [CGPoint] = []
        points.reserveCapacity(count + 1)
        for index in 0...count {
            let angle = (startAngle + sweep * CGFloat(index) / CGFloat(count)) * .pi / 180
            points.append(CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius))
        }
        return points
    }

    /// Clockwise from the top-left corner in the flipped view coordinates.
    static func rectPolyline(_ rect: CGRect) -> [CGPoint] {
        [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
         CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY),
         CGPoint(x: rect.minX, y: rect.minY)]
    }

    /// Centerline for a strokable shape; nil for label/platter.
    static func centerline(for shape: InkDrawing.Shape) -> [CGPoint]? {
        switch shape {
        case let .line(points): return points
        case let .rect(rect): return rectPolyline(rect)
        case let .circle(center, radius):
            return circlePolyline(center: center, radius: radius)
        case let .arc(center, radius, start, end):
            return arcPolyline(center: center, radius: radius, startAngle: start, endAngle: end)
        case .platter, .label: return nil
        }
    }

    /// Subdivides the visible part of a stroke so its width can follow pressure.
    static func pressureSegments(for trim: Trim, baseWidth: CGFloat,
                                 maxSegmentLength: CGFloat = 4) -> [InkStrokeSegment] {
        let points = trim.points
        guard points.count > 1, trim.totalLength > 0 else { return [] }
        var segments: [InkStrokeSegment] = []
        var travelled: CGFloat = 0
        let step = max(0.5, maxSegmentLength)
        for index in 1..<points.count {
            let a = points[index - 1], b = points[index]
            let dx = b.x - a.x, dy = b.y - a.y
            let length = hypot(dx, dy)
            guard length > 0 else { continue }
            let count = max(1, Int(ceil(length / step)))
            for part in 0..<count {
                let t0 = CGFloat(part) / CGFloat(count)
                let t1 = CGFloat(part + 1) / CGFloat(count)
                let start = CGPoint(x: a.x + dx * t0, y: a.y + dy * t0)
                let end = CGPoint(x: a.x + dx * t1, y: a.y + dy * t1)
                let fraction = Double(min(1, max(0, (travelled + length * (t0 + t1) / 2) / trim.totalLength)))
                segments.append(InkStrokeSegment(start: start, end: end,
                                                 width: InkPressure.width(base: baseWidth, at: fraction),
                                                 fraction: fraction))
            }
            travelled += length
        }
        return segments
    }
}
