import CoreGraphics
import Foundation
import simd

// Pure state-energy model behind the continuous Blossom renderer.
//
// `BlossomSurface.metal` is driven by twelve float4 slots. They are reproduced here
// in the shader's declaration order so the renderer can upload them as one
// contiguous 192-byte block (`MemoryLayout<BlossomUniformSlots>.size`).
//
// Everything in this file is deterministic, clock-driven and independent of
// AppKit/Metal: `step(dt:)` only reads the current VisualActivity, microphone
// level and AudioSpectrum and advances the damped state by dt. That makes the
// motion model directly testable without a window or a GPU.

struct BlossomUniformSlots: Equatable {
    var viewport: SIMD4<Float>       //  0 canvas w/h, resting centre x/y (top-left points)
    var lens: SIMD4<Float>           //  1 rest w/h, blossom progress 0...1, voice presence 0...1
    var motion: SIMD4<Float>         //  2 integrated speech phase, sectors, rings, optical density
    var center: SIMD4<Float>         //  3 displaced centre x/y, smoothed mic level, voice highlight gain
    var lighting: SIMD4<Float>       //  4 inward rim reach, rim light strength, neutral pulse, contrast
    var highlightX: SIMD4<Float>     //  5 four highlight directions, x components
    var highlightY: SIMD4<Float>     //  6 four highlight directions, y components
    var neutralWeights: SIMD4<Float> //  7 per-direction neutral highlight weights
    var voiceWeights: SIMD4<Float>   //  8 per-direction voice highlight weights (spectrum driven)
    var highlightShape: SIMD4<Float> //  9 angular half-width, feather, inward softness, speech response
    var material: SIMD4<Float>       // 10 saturation, breath scale, flight, clear blend
    var tint: SIMD4<Float>           // 11 reserved flight tint (only read when flight > 0.5)

    static let slotCount = 12
    static let byteCount = slotCount * MemoryLayout<SIMD4<Float>>.stride

    /// Convenience for tests/diagnostics; the renderer uploads `self` directly.
    var slots: [SIMD4<Float>] {
        [viewport, lens, motion, center, lighting, highlightX, highlightY,
         neutralWeights, voiceWeights, highlightShape, material, tint]
    }

    subscript(index: Int) -> SIMD4<Float> {
        get {
            switch index {
            case 0: return viewport
            case 1: return lens
            case 2: return motion
            case 3: return center
            case 4: return lighting
            case 5: return highlightX
            case 6: return highlightY
            case 7: return neutralWeights
            case 8: return voiceWeights
            case 9: return highlightShape
            case 10: return material
            case 11: return tint
            default: preconditionFailure("BlossomUniformSlots index \(index) out of range")
            }
        }
        set {
            switch index {
            case 0: viewport = newValue
            case 1: lens = newValue
            case 2: motion = newValue
            case 3: center = newValue
            case 4: lighting = newValue
            case 5: highlightX = newValue
            case 6: highlightY = newValue
            case 7: neutralWeights = newValue
            case 8: voiceWeights = newValue
            case 9: highlightShape = newValue
            case 10: material = newValue
            case 11: tint = newValue
            default: preconditionFailure("BlossomUniformSlots index \(index) out of range")
            }
        }
    }
}

/// Result of one `BlossomMotionModel.step`.
struct BlossomFrame {
    /// The twelve float4 slots for BlossomSurface.metal.
    var uniforms: BlossomUniformSlots
    /// Directional dock-shutter blur in normalised UV space for DockMotionBlur.metal.
    var shutter: SIMD2<Float>
    /// Animated capsule rest size in points (the vertex rim is generated from this).
    var restSize: SIMD2<Float>
    /// Animated resting centre in points; the rim ring is generated around this.
    var restCenter: SIMD2<Float>
    /// Integral speech-phase clock (radians); exported only for diagnostics/tests.
    var phase: Double
    /// Smoothed state energy 0...1.
    var energy: Double
    /// Smoothed microphone level 0...1.
    var level: Double
    /// Spring-smoothed lens blossom progress 0...1.
    var blossom: Double
    /// Spring-smoothed rest-size scale (restSize = viewport * restScale).
    var restScale: Double
    /// Smoothed accent presence 0...1.
    var voice: Double
}

struct BlossomMotionModel {
    static let sectors = 160
    static let rings = 22
    /// Largest UV offset handed to dockShutter. The shader samples at most
    /// `0.5 * shutter` away from a pixel, so 0.032 is ~1.6% of the width.
    static let shutterLimit: Float = 0.032

    // Integrated clocks. `phase` is never reset or collapsed to zero when the
    // microphone stops; every state adds a positive VisualActivity.phaseSpeed.
    private(set) var phase: Double = 0
    private(set) var time: Double = 0

    private var rotation: Double = 0
    private var activityMix: [OnePoleValue]
    private var levelFilter = OnePoleValue(0)
    private var energyFilter = OnePoleValue(0)
    private var voiceFilter = OnePoleValue(0)
    private var rotationSpeed = OnePoleValue(0)
    private var shutterX = OnePoleValue(0)
    private var shutterY = OnePoleValue(0)
    private var blossomSpring = SpringValue(0)
    private var restScaleSpring = SpringValue(0)
    private var driftSpring = SpringPoint(.zero)
    private var offsetSpring = SpringPoint(.zero)

    // The original highlight directions in local material coordinates.
    private static let baseHighlightX = SIMD4<Float>(-0.80, 0.80, 0.45, -0.60)
    private static let baseHighlightY = SIMD4<Float>(-0.60, 0.60, -0.89, 0.80)
    private static let neutralBase = SIMD4<Float>(0.75, 0.70, 0.35, 0.30)
    private static let voiceBase = SIMD4<Float>(1.00, 0.60, 0.70, 0.90)

    init() {
        activityMix = (0..<4).map { OnePoleValue($0 == VisualActivity.idle.rawValue ? 1 : 0) }
        for index in activityMix.indices { activityMix[index].reset(activityMix[index].value) }
        levelFilter.reset(0)
        energyFilter.reset(VisualActivity.idle.energy)
        voiceFilter.reset(0)
        rotationSpeed.reset(0.10)
        shutterX.reset(0)
        shutterY.reset(0)
        blossomSpring.reset(0.14)
        restScaleSpring.reset(0.900)
        driftSpring.reset(.zero)
        offsetSpring.reset(.zero)
    }

    /// Clear all integrated state. Call when the view is recreated, not when a
    /// VisualActivity changes (state changes must glide, not snap).
    mutating func reset() {
        phase = 0
        time = 0
        rotation = 0
        for index in activityMix.indices {
            activityMix[index].reset(index == VisualActivity.idle.rawValue ? 1 : 0)
        }
        levelFilter.reset(0)
        energyFilter.reset(VisualActivity.idle.energy)
        voiceFilter.reset(0)
        rotationSpeed.reset(0.10)
        shutterX.reset(0)
        shutterY.reset(0)
        blossomSpring.reset(0.14)
        restScaleSpring.reset(0.900)
        driftSpring.reset(.zero)
        offsetSpring.reset(.zero)
    }

    /// Advance the motion model by `dt` seconds and return one frame of uniforms.
    ///
    /// - Parameters:
    ///   - activity: shared VisualActivity (idle/listening/thinking/acting).
    ///   - level: smoothed microphone level 0...1 (also accepted via `spectrum.level`).
    ///   - spectrum: 16-band FFT energy from Dictation; `.silence` is safe.
    ///   - viewport: view size in points (not drawable pixels).
    mutating func step(dt rawDt: Double,
                       activity: VisualActivity,
                       level rawLevel: Double,
                       spectrum: AudioSpectrum = .silence,
                       viewport: CGSize = CGSize(width: 240, height: 36)) -> BlossomFrame {
        let dt = min(max(rawDt.isFinite ? rawDt : 0, 0), 0.1)
        let vw = max(8.0, viewport.width.isFinite ? Double(viewport.width) : 0)
        let vh = max(8.0, viewport.height.isFinite ? Double(viewport.height) : 0)

        let bands = spectrum.bands
        let low = Self.mean(bands, 0..<4)
        let midLow = Self.mean(bands, 4..<8)
        let midHigh = Self.mean(bands, 8..<12)
        let air = Self.mean(bands, 12..<16)
        let bandMean = (low + midLow + midHigh + air) * 0.25

        // Cross-fade the four activity targets so state changes never hard-switch.
        let activeIndex = min(max(activity.rawValue, 0), 3)
        for index in activityMix.indices {
            activityMix[index].step(toward: index == activeIndex ? 1 : 0,
                                    dt: dt, attack: 0.16, release: 0.34)
        }
        let mixSum = max(0.000001, activityMix.reduce(0) { $0 + $1.value })
        let wIdle = activityMix[0].value / mixSum
        let wListen = activityMix[1].value / mixSum
        let wThink = activityMix[2].value / mixSum
        let wAct = activityMix[3].value / mixSum

        time += dt
        let breath = 0.5 - 0.5 * cos(time * 1.55)      // slow idle breathing, ~4 s period
        let shimmer = 0.5 + 0.5 * sin(time * 5.7)      // fast thinking shimmer

        // Microphone level: first-order low-pass with a faster attack than release.
        let rawInput = max(rawLevel.isFinite ? rawLevel : 0, spectrum.level.isFinite ? spectrum.level : 0)
        let levelGate = activity == .listening ? 1.0 : 0.0
        let level = levelFilter.step(toward: Self.clamp01(rawInput) * levelGate, dt: dt,
                                     attack: 0.055, release: 0.24)

        // State energy: shared VisualActivity scale, modulated by FFT loudness.
        let listeningEnergy = VisualActivity.listening.energy * (0.62 + 0.38 * level) + 0.06 * bandMean
        let energyTarget = Self.clamp01(
            wIdle * VisualActivity.idle.energy
                + wListen * listeningEnergy
                + wThink * (VisualActivity.thinking.energy + 0.04 * shimmer)
                + wAct * VisualActivity.acting.energy
                + wIdle * 0.020 * (breath - 0.5))
        let energy = energyFilter.step(toward: energyTarget, dt: dt, attack: 0.085, release: 0.28)

        // Integral phase clock. Listening speed follows the voice; thinking is
        // much faster than idle; the clock never depends on listening being true.
        let phaseSpeed = wIdle * VisualActivity.idle.phaseSpeed
            + wListen * (VisualActivity.listening.phaseSpeed * (0.70 + 0.60 * level))
            + wThink * VisualActivity.thinking.phaseSpeed
            + wAct * VisualActivity.acting.phaseSpeed
        phase += phaseSpeed * dt

        // Lens blossom progress: spring with a gentle overshoot, so expanding
        // into listening and collapsing afterwards both read clearly.
        let blossomTarget = Self.clamp01(
            wIdle * (0.14 + 0.05 * breath)
                + wListen * (0.34 + 0.66 * level)
                + wThink * 0.68
                + wAct * 1.0)
        let blossom = Self.clamp01(blossomSpring.step(toward: blossomTarget, dt: dt,
                                                      response: 0.44, damping: 0.72))

        // Rest size drives the vertex rim: idle is a compact capsule, listening
        // and acting swell toward the full glass width, and it collapses again.
        let restTarget = wIdle * (0.900 + 0.006 * breath)
            + wListen * (0.938 + 0.037 * level)
            + wThink * 0.928
            + wAct * 0.975
        let restRaw = restScaleSpring.step(toward: restTarget, dt: dt, response: 0.38, damping: 0.63)
        let restScale = min(0.985, max(0.80, restRaw))

        // Accent presence: idle is neutral graphite; listening/acting invite the
        // accent colour in; thinking keeps a dim standby tint.
        let voiceTarget = Self.clamp01(wListen * (0.36 + 0.50 * level) + wThink * 0.22 + wAct * 0.88)
        let voice = voiceFilter.step(toward: voiceTarget, dt: dt, attack: 0.10, release: 0.30)

        // Highlight direction rotation: nearly still at rest, fast while thinking.
        let rotationTarget = wIdle * (0.10 + 0.05 * energy)
            + wListen * (0.30 + 0.30 * level + 0.35 * (midHigh + air))
            + wThink * 2.35
            + wAct * 1.25
        let rotSpeed = rotationSpeed.step(toward: rotationTarget, dt: dt, attack: 0.12, release: 0.30)
        rotation += rotSpeed * dt

        // The resting centre floats gently, so the capsule breathes even when
        // every other parameter is at rest. A second, phase-driven displacement
        // becomes the shader's "displaced centre".
        let driftTarget = CGPoint(
            x: sin(rotation * 0.8 + 0.4) * (0.35 + 0.45 * energy),
            y: cos(rotation * 0.9) * (0.15 + 0.25 * energy))
        driftSpring.step(toward: driftTarget, dt: dt, response: 0.85, damping: 0.86)

        let offsetTarget = CGPoint(
            x: sin(phase * 0.85) * 0.55 * energy,
            y: cos(phase * 0.69 + 0.6) * 0.32 * energy)
        offsetSpring.step(toward: offsetTarget, dt: dt, response: 0.50, damping: 0.68)

        let restW = vw * restScale
        let restH = vh * restScale
        let marginX = max(0, (vw - restW) * 0.5)
        let marginY = max(0, (vh - restH) * 0.5)
        let limitX = max(0, marginX - 0.12)
        let limitY = max(0, marginY - 0.12)
        let shiftX = min(max(driftSpring.value.x + offsetSpring.value.x, -limitX), limitX)
        let shiftY = min(max(driftSpring.value.y + offsetSpring.value.y, -limitY), limitY)

        // Centre displacement: the mesh is shifted by `shift`, while the rim's
        // resting centre only takes 60% so the interior shears toward the motion.
        let centreX = vw * 0.5 + shiftX
        let centreY = vh * 0.5 + shiftY
        let restCentreX = vw * 0.5 + shiftX * 0.6
        let restCentreY = vh * 0.5 + shiftY * 0.6

        // Shutter velocity: the spring's own derivative is the morph velocity.
        // Sampling it at 60/120 Hz gives a directional vector that peaks during
        // expand/collapse and decays to zero once the spring settles.
        let scaleVelocity = restScaleSpring.velocity
        let rawShutterX = (scaleVelocity * vw * 0.5
                           + offsetSpring.velocity.x * 1.6
                           + driftSpring.velocity.x * 0.8) / vw * 0.180
        let rawShutterY = (scaleVelocity * vh * 0.5
                           + offsetSpring.velocity.y * 1.6
                           + driftSpring.velocity.y * 0.8) / vh * 0.180
        let shutterCap = Double(Self.shutterLimit)
        let sx = shutterX.step(toward: min(max(rawShutterX, -shutterCap), shutterCap),
                               dt: dt, attack: 0.035, release: 0.11)
        let sy = shutterY.step(toward: min(max(rawShutterY, -shutterCap), shutterCap),
                               dt: dt, attack: 0.035, release: 0.11)
        let shutter = SIMD2<Float>(Float(sx), Float(sy))

        // ---- Derived shading parameters -------------------------------------
        let spectral = bandMean * wListen
        let highBand = (midHigh * 0.55 + air * 0.45) * wListen
        let lowBand = (low * 0.60 + midLow * 0.40) * wListen

        let saturation = Self.clampRange(0.97 + 0.11 * energy + 0.08 * spectral, 0.8, 1.4)
        let breathScale = min(1.08, max(0.90,
            1.0 + 0.022 * sin(phase * 2.1) * (0.5 + 0.5 * energy)
                + 0.036 * level * wListen * sin(phase * 3.3)
                + 0.030 * spectral * sin(phase * 3.1)   // FFT-driven surface ripple
                + 0.012 * shimmer * wThink))
        let opacity = Self.clampRange(
            0.42 + 0.60 * energy + 0.10 * level + 0.05 * spectral
                + 0.06 * (breath - 0.5) * wIdle, 0.35, 1.4)

        let rimLight = Self.clampRange(
            0.82 + 0.32 * energy + 0.10 * level + 0.06 * spectral
                + 0.09 * (shimmer - 0.5) * wThink
                + 0.05 * (breath - 0.5) * wIdle
                + 0.08 * wAct, 0.30, 3.0)
        let inwardReach = Self.clampRange(
            0.58 + 0.30 * energy + 0.08 * lowBand
                + 0.06 * (shimmer - 0.5) * wThink
                + 0.04 * (breath - 0.5) * wIdle, 0.25, 1.5)
        let neutralPulse = Self.clampRange(
            0.20 + 0.30 * energy + 0.22 * breath * wIdle + 0.22 * shimmer * wThink
                + 0.10 * wAct + 0.06 * lowBand, 0.05, 3.0)
        let contrast = Self.clampRange(0.96 + 0.15 * energy + 0.05 * wAct, 0.80, 1.6)

        let shapeWidth = Self.clampRange(
            0.28 + 0.06 * energy + 0.10 * highBand + 0.06 * (shimmer - 0.5) * wThink, 0.18, 0.60)
        let shapeFeather = Self.clampRange(0.16 + 0.05 * energy + 0.08 * (midLow * wListen), 0.08, 0.45)
        let shapeSoftness = Self.clampRange(
            0.68 + 0.20 * energy + 0.14 * lowBand + 0.10 * shimmer * wThink, 0.30, 1.6)
        let shapeResponse = Self.clampRange(
            0.80 + 0.35 * wListen + 0.15 * wAct + 0.10 * wThink, 0.40, 1.6)

        let voiceGain = 0.85 + 1.50 * energy + 0.25 * level

        // Per-direction highlight weights. Neutral weights sway slowly; voice
        // weights follow four spectrum band groups so the light ripples with FFT.
        let sway = SIMD4<Float>(
            Float(0.85 + 0.20 * sin(rotation * 0.9 + 0.30)),
            Float(0.85 + 0.20 * sin(rotation * 0.9 + 1.75)),
            Float(0.85 + 0.20 * sin(rotation * 0.9 + 3.20)),
            Float(0.85 + 0.20 * sin(rotation * 0.9 + 4.65)))
        let neutralWeights = Self.clamped(Self.neutralBase * sway, 0.05, 1.0)

        let g0 = max(low, level * 0.55)
        let g1 = max(midLow, level * 0.55)
        let g2 = max(midHigh, level * 0.55)
        let g3 = max(air, level * 0.55)
        let standby0 = 0.30 + 0.30 * shimmer * (0.6 + 0.4 * sin(rotation * 1.2 + 0.0))
        let standby1 = 0.30 + 0.30 * shimmer * (0.6 + 0.4 * sin(rotation * 1.2 + 1.9))
        let standby2 = 0.30 + 0.30 * shimmer * (0.6 + 0.4 * sin(rotation * 1.2 + 3.8))
        let standby3 = 0.30 + 0.30 * shimmer * (0.6 + 0.4 * sin(rotation * 1.2 + 5.7))
        func voiceWeight(_ index: Int, _ group: Double, _ standby: Double) -> Float {
            let blend = wIdle * 0.42 + wAct * 0.80 + wListen * group + wThink * standby
            let value = Double(Self.voiceBase[index]) * (0.55 + 0.65 * blend)
            return Float(Self.clampRange(value, 0.05, 1.8))
        }
        let voiceWeights = SIMD4<Float>(
            voiceWeight(0, g0, standby0), voiceWeight(1, g1, standby1),
            voiceWeight(2, g2, standby2), voiceWeight(3, g3, standby3))

        // Rotate the four original highlight directions. rotation == 0 at rest,
        // so the idle pose starts from the shader's original authored directions.
        let c = Float(cos(rotation))
        let s = Float(sin(rotation))
        let highlightX = Self.baseHighlightX * c - Self.baseHighlightY * s
        let highlightY = Self.baseHighlightX * s + Self.baseHighlightY * c

        // Reserved flight tint (ignored by the shader because flight == 0). It
        // still tracks the accent and spectrum so all twelve slots stay live.
        let tint = SIMD4<Float>(
            0.208 + 0.020 * Float(0.5 + 0.5 * sin(rotation * 1.3)),
            0.400 + 0.020 * Float(0.5 - 0.5 * sin(rotation * 1.3)),
            0.941 - 0.030 * Float(highBand),
            0)

        // The shader multiplies phase by 0.97 and 0.72; 200*pi is a common period
        // for those two frequencies, so wrap the float to avoid precision drift.
        let shaderPhase = Float(phase.truncatingRemainder(dividingBy: 200 * Double.pi))

        let uniforms = BlossomUniformSlots(
            viewport: SIMD4<Float>(Float(vw), Float(vh), Float(restCentreX), Float(restCentreY)),
            lens: SIMD4<Float>(Float(restW), Float(restH), Float(blossom), Float(voice)),
            motion: SIMD4<Float>(shaderPhase, Float(Self.sectors), Float(Self.rings), Float(opacity)),
            center: SIMD4<Float>(Float(centreX), Float(centreY), Float(level), Float(voiceGain)),
            lighting: SIMD4<Float>(Float(inwardReach), Float(rimLight), Float(neutralPulse), Float(contrast)),
            highlightX: highlightX,
            highlightY: highlightY,
            neutralWeights: neutralWeights,
            voiceWeights: voiceWeights,
            highlightShape: SIMD4<Float>(Float(shapeWidth), Float(shapeFeather),
                                         Float(shapeSoftness), Float(shapeResponse)),
            material: SIMD4<Float>(Float(saturation), Float(breathScale), 0, 0),
            tint: tint)

        return BlossomFrame(
            uniforms: uniforms,
            shutter: shutter,
            restSize: SIMD2<Float>(Float(restW), Float(restH)),
            restCenter: SIMD2<Float>(Float(restCentreX), Float(restCentreY)),
            phase: phase,
            energy: energy,
            level: level,
            blossom: blossom,
            restScale: restScale,
            voice: voice)
    }

    // MARK: - Helpers

    private static func mean(_ bands: [Double], _ range: Range<Int>) -> Double {
        var sum = 0.0
        var count = 0
        for index in range where index < bands.count {
            let value = bands[index]
            sum += value.isFinite ? min(max(value, 0), 1) : 0
            count += 1
        }
        return count > 0 ? sum / Double(count) : 0
    }

    private static func clamp01(_ value: Double) -> Double {
        min(max(value.isFinite ? value : 0, 0), 1)
    }

    private static func clampRange(_ value: Double, _ low: Double, _ high: Double) -> Double {
        min(max(value.isFinite ? value : low, low), high)
    }

    private static func clamped(_ value: SIMD4<Float>, _ low: Float, _ high: Float) -> SIMD4<Float> {
        SIMD4<Float>(min(max(value.x, low), high), min(max(value.y, low), high),
                     min(max(value.z, low), high), min(max(value.w, low), high))
    }
}
