import CoreGraphics
import Foundation
import simd

// Headless checks for the continuous Blossom motion model and the FFT analyser.
//
// xcrun swiftc -swift-version 5 -target arm64-apple-macosx14.0 -parse-as-library \
//   client/Sources/Motion.swift client/Sources/Dictation.swift client/Sources/BlossomMotion.swift \
//   client/Tests/BlossomMotionTests.swift -o /tmp/skydive-blossomtests
// /tmp/skydive-blossomtests
@main
struct BlossomMotionTests {
    static let viewport = CGSize(width: 240, height: 36)
    static let dt = 1.0 / 60.0

    static func main() {
        layoutAndFiniteSlots()
        idlePhaseAdvancesFromZero()
        thinkingPhaseFasterThanIdle()
        listeningLevelSmoothing()
        blossomAndRestSizeMorph()
        shutterDuringMorph()
        spectrumDrivesLighting()
        fftBandAnalysis()
        allTwelveSlotsVary()
        frameRateAndViewportRobustness()
        print("PASS: Blossom layout, idle phase, thinking speed, level damping, blossom/rest morph, shutter, spectrum lighting, FFT bands, 12 live uniform slots, viewport/dt robustness")
    }

    // MARK: - Helpers

    static func idleSettled(_ steps: Int = 120) -> BlossomMotionModel {
        var model = BlossomMotionModel()
        for _ in 0..<steps {
            _ = model.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
        }
        return model
    }

    static func spectrum(level: Double, groups: (Double, Double, Double, Double)) -> AudioSpectrum {
        var bands = Array(repeating: 0.0, count: 16)
        for i in 0..<4 {
            bands[i] = groups.0
            bands[4 + i] = groups.1
            bands[8 + i] = groups.2
            bands[12 + i] = groups.3
        }
        return AudioSpectrum(level: level, bands: bands)
    }

    static func slotRanges(_ frames: [BlossomFrame]) -> [SIMD4<Float>] {
        var ranges = [SIMD4<Float>](repeating: .zero, count: 12)
        for slot in 0..<12 {
            var low = frames[0].uniforms[slot]
            var high = low
            for frame in frames.dropFirst() {
                low = simd_min(low, frame.uniforms[slot])
                high = simd_max(high, frame.uniforms[slot])
            }
            ranges[slot] = high - low
        }
        return ranges
    }

    // MARK: - Tests

    static func layoutAndFiniteSlots() {
        // The renderer uploads BlossomUniformSlots as one 192-byte block; field
        // order must match BlossomUniforms in BlossomSurface.metal.
        precondition(MemoryLayout<BlossomUniformSlots>.size == 192,
                     "uniform block is \(MemoryLayout<BlossomUniformSlots>.size) bytes")
        precondition(MemoryLayout<BlossomUniformSlots>.stride == 192)
        precondition(BlossomUniformSlots.byteCount == 192)
        precondition(MemoryLayout<BlossomUniformSlots>.offset(of: \.viewport) == 0)
        precondition(MemoryLayout<BlossomUniformSlots>.offset(of: \.lens) == 16)
        precondition(MemoryLayout<BlossomUniformSlots>.offset(of: \.motion) == 32)
        precondition(MemoryLayout<BlossomUniformSlots>.offset(of: \.highlightShape) == 144)
        precondition(MemoryLayout<BlossomUniformSlots>.offset(of: \.material) == 160)
        precondition(MemoryLayout<BlossomUniformSlots>.offset(of: \.tint) == 176)

        var model = BlossomMotionModel()
        let frame = model.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
        precondition(frame.uniforms.slots.count == 12)
        precondition(frame.uniforms[0].x == 240 && frame.uniforms[0].y == 36)
        precondition(frame.uniforms[2].y == Float(BlossomMotionModel.sectors)
                     && frame.uniforms[2].z == Float(BlossomMotionModel.rings))
        precondition(frame.uniforms[10].z == 0 && frame.uniforms[10].w == 0) // no flight/clear overlay
        precondition(frame.uniforms[11].w == 0)                             // tint unused at rest
        for slot in 0..<12 {
            let value = frame.uniforms[slot]
            precondition(value.x.isFinite && value.y.isFinite && value.z.isFinite && value.w.isFinite,
                         "non-finite uniform slot \(slot): \(value)")
        }
        precondition(frame.shutter.x.isFinite && frame.shutter.y.isFinite)
        precondition(frame.restSize.x > 0 && frame.restSize.y > 0)
        precondition(frame.level == 0 && frame.voice == 0)
    }

    static func idlePhaseAdvancesFromZero() {
        var model = BlossomMotionModel()
        precondition(model.phase == 0)
        let first = model.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
        precondition(first.phase > 0, "idle phase must advance from zero, got \(first.phase)")
        var phase = first.phase
        for _ in 0..<59 {
            let frame = model.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
            precondition(frame.phase > phase, "phase must be an integral, not a function of listening")
            phase = frame.phase
        }
        // One second of pure idle integrates at exactly VisualActivity.idle.phaseSpeed.
        precondition(abs(phase - VisualActivity.idle.phaseSpeed) < 0.002,
                     "idle phase after 1 s was \(phase)")
        // Leaving listening never resets the clock to zero.
        for _ in 0..<30 {
            _ = model.step(dt: dt, activity: .listening, level: 0.8,
                           spectrum: AudioSpectrum(level: 0.8, bands: Array(repeating: 0.6, count: 16)),
                           viewport: viewport)
        }
        let running = model.phase
        let after = model.step(dt: dt, activity: .thinking, level: 0, spectrum: .silence, viewport: viewport)
        precondition(after.phase > running && after.phase < running + 0.2,
                     "phase should continue smoothly across a state change")
        for _ in 0..<60 {
            _ = model.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
        }
        precondition(model.phase > after.phase)
    }

    static func thinkingPhaseFasterThanIdle() {
        var idle = BlossomMotionModel()
        var thinking = BlossomMotionModel()
        for _ in 0..<120 {
            _ = idle.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
            _ = thinking.step(dt: dt, activity: .thinking, level: 0, spectrum: .silence, viewport: viewport)
        }
        let idleStart = idle.phase, thinkStart = thinking.phase
        for _ in 0..<60 {
            _ = idle.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
            _ = thinking.step(dt: dt, activity: .thinking, level: 0, spectrum: .silence, viewport: viewport)
        }
        let idleDelta = idle.phase - idleStart
        let thinkDelta = thinking.phase - thinkStart
        precondition(abs(idleDelta - VisualActivity.idle.phaseSpeed) < 0.02,
                     "idle 1 s delta should equal the shared idle speed, got \(idleDelta)")
        precondition(thinkDelta > idleDelta * 3, "thinking \(thinkDelta) vs idle \(idleDelta)")
        precondition(thinkDelta > 1.5, "thinking should be fast, got \(thinkDelta) rad in 1 s")
    }

    static func listeningLevelSmoothing() {
        var model = idleSettled(30)
        let base = model.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
        precondition(base.level == 0)

        // Level arrives as a step: the first frame must not jump all the way.
        let listening = spectrum(level: 1, groups: (0.5, 0.5, 0.5, 0.5))
        var frame = model.step(dt: dt, activity: .listening, level: 1, spectrum: listening, viewport: viewport)
        precondition(frame.level > 0.02 && frame.level < 0.5,
                     "first listening level should be partially risen, got \(frame.level)")
        var last = frame.level
        for _ in 0..<90 {
            frame = model.step(dt: dt, activity: .listening, level: 1, spectrum: listening, viewport: viewport)
            precondition(frame.level >= last - 0.0001, "attack must not dip: \(last) -> \(frame.level)")
            last = frame.level
        }
        precondition(frame.level > 0.95, "level after 1.5 s attack should be near 1, got \(frame.level)")

        // Release: decays smoothly rather than snapping to zero.
        frame = model.step(dt: dt, activity: .listening, level: 0, spectrum: .silence, viewport: viewport)
        precondition(frame.level > 0.75 && frame.level < last,
                     "first release frame should still be high, got \(frame.level)")
        last = frame.level
        for _ in 0..<90 {
            frame = model.step(dt: dt, activity: .listening, level: 0, spectrum: .silence, viewport: viewport)
            precondition(frame.level <= last + 0.0001, "release must be monotonic")
            last = frame.level
        }
        precondition(frame.level < 0.05, "level after release should be near 0, got \(frame.level)")

        // The spectrum's own level is accepted as fallback when `level` is 0
        // (so the old Pigment(listening:level:) path and onSpectrum-only wiring
        // both keep the blossom alive).
        var viaSpectrum = idleSettled(30)
        for _ in 0..<60 {
            _ = viaSpectrum.step(dt: dt, activity: .listening, level: 0, spectrum: listening, viewport: viewport)
        }
        let sp = viaSpectrum.step(dt: dt, activity: .listening, level: 0, spectrum: listening, viewport: viewport)
        precondition(sp.level > 0.9, "spectrum.level should drive the smoothed level, got \(sp.level)")

        // Thinking uses the release envelope to fade microphone level instead of snapping.
        var fadeOut = viaSpectrum
        let before = fadeOut.step(dt: dt, activity: .thinking, level: 0, spectrum: .silence, viewport: viewport)
        precondition(before.level > 0.6 && before.level < sp.level,
                     "level should still be releasing on entry to thinking, got \(before.level)")
    }

    static func blossomAndRestSizeMorph() {
        var model = idleSettled(120)
        let idle = model.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
        precondition(idle.blossom < 0.30, "idle blossom should be mostly closed, got \(idle.blossom)")
        precondition(idle.restScale < 0.93, "idle capsule should be compact, got \(idle.restScale)")

        let loud = spectrum(level: 1, groups: (0.9, 0.8, 0.7, 0.6))
        let first = model.step(dt: dt, activity: .listening, level: 1, spectrum: loud, viewport: viewport)
        precondition(abs(first.restSize.x - idle.restSize.x) < 2.5,
                     "rest size must not snap on state change: \(idle.restSize.x) -> \(first.restSize.x)")
        precondition(abs(first.blossom - idle.blossom) < 0.12,
                     "blossom must not snap on state change: \(idle.blossom) -> \(first.blossom)")
        precondition(first.energy - idle.energy < 0.10, "energy must ramp, not jump")

        var listening = first
        for _ in 0..<80 {
            listening = model.step(dt: dt, activity: .listening, level: 1, spectrum: loud, viewport: viewport)
        }
        precondition(listening.restSize.x > idle.restSize.x + 10,
                     "capsule should visibly expand: \(idle.restSize.x) -> \(listening.restSize.x)")
        precondition(listening.restSize.y > idle.restSize.y + 1,
                     "capsule should expand vertically too: \(idle.restSize.y) -> \(listening.restSize.y)")
        precondition(listening.blossom > 0.9, "listening blossom should open, got \(listening.blossom)")
        precondition(listening.restSize.x == Float(240) * Float(listening.restScale)
                     || abs(listening.restSize.x - Float(240 * listening.restScale)) < 0.01)
        precondition(listening.uniforms.lens.x == listening.restSize.x
                     && listening.uniforms.lens.y == listening.restSize.y,
                     "lens.xy must match the rest size used to build the rim")

        // Collapse back to idle: spring returns, no snapping.
        var collapsing = listening
        for _ in 0..<120 {
            collapsing = model.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
        }
        precondition(collapsing.restSize.x < idle.restSize.x + 2,
                     "capsule should collapse back: \(collapsing.restSize.x) vs idle \(idle.restSize.x)")
        precondition(collapsing.blossom < 0.3, "blossom should close again, got \(collapsing.blossom)")

        // Acting is the crispest state.
        var actingModel = BlossomMotionModel()
        for _ in 0..<150 {
            _ = actingModel.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
        }
        var actingFrame = actingModel.step(dt: dt, activity: .acting, level: 0, spectrum: .silence, viewport: viewport)
        for _ in 0..<140 {
            actingFrame = actingModel.step(dt: dt, activity: .acting, level: 0, spectrum: .silence, viewport: viewport)
        }
        precondition(actingFrame.energy > listening.energy,
                     "acting should be higher energy than listening: \(actingFrame.energy) vs \(listening.energy)")
        precondition(actingFrame.uniforms.lighting.w > listening.uniforms.lighting.w,
                     "acting should be crisper (higher contrast)")
        precondition(actingFrame.blossom > 0.9, "acting blossom should be open")
    }

    static func shutterDuringMorph() {
        var model = idleSettled(120)
        let idle = model.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)

        // The old call site path: listening + level, no FFT spectrum at all.
        var peak: Float = 0
        var peakFrame = idle
        var first: BlossomFrame?
        for _ in 0..<90 {
            let frame = model.step(dt: dt, activity: .listening, level: 1, spectrum: .silence, viewport: viewport)
            if first == nil { first = frame }
            let magnitude = simd_length(frame.shutter)
            if magnitude > peak { peak = magnitude; peakFrame = frame }
        }
        precondition(peak > 0.01, "shutter should become clearly nonzero during the expand morph, got \(peak)")
        precondition(abs(peakFrame.shutter.x) > 0.005 && abs(peakFrame.shutter.y) > 0.005,
                     "shutter should be a 2D velocity vector, got \(peakFrame.shutter)")
        precondition(first!.shutter.x.isFinite && first!.shutter.y.isFinite)
        precondition(simd_length(first!.shutter) < peak * 0.5,
                     "shutter must ease in rather than snap: first \(simd_length(first!.shutter)) peak \(peak)")

        // Once the spring settles the blur fades away.
        for _ in 0..<240 {
            _ = model.step(dt: dt, activity: .listening, level: 1, spectrum: .silence, viewport: viewport)
        }
        let settled = model.step(dt: dt, activity: .listening, level: 1, spectrum: .silence, viewport: viewport)
        precondition(simd_length(settled.shutter) < peak * 0.15,
                     "shutter should decay once settled, got \(settled.shutter) peak \(peak)")

        // Collapsing back to idle is another morph and must blur again (opposite sign).
        var collapsePeak: Float = 0
        var collapseX: Float = 0
        for _ in 0..<90 {
            let frame = model.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
            collapsePeak = max(collapsePeak, simd_length(frame.shutter))
            if abs(frame.shutter.x) > abs(collapseX) { collapseX = frame.shutter.x }
        }
        precondition(collapsePeak > 0.01, "collapse morph should also blur, got \(collapsePeak)")
        precondition(collapseX * peakFrame.shutter.x < 0, "collapse shutter should reverse direction")
    }

    static func spectrumDrivesLighting() {
        var lowModel = idleSettled(60)
        var highModel = lowModel
        let low = spectrum(level: 1, groups: (1.0, 0.15, 0.05, 0.0))
        let high = spectrum(level: 1, groups: (0.0, 0.05, 0.20, 1.0))
        var lowFrame = lowModel.step(dt: dt, activity: .listening, level: 1, spectrum: low, viewport: viewport)
        var highFrame = highModel.step(dt: dt, activity: .listening, level: 1, spectrum: high, viewport: viewport)
        for _ in 0..<60 {
            lowFrame = lowModel.step(dt: dt, activity: .listening, level: 1, spectrum: low, viewport: viewport)
            highFrame = highModel.step(dt: dt, activity: .listening, level: 1, spectrum: high, viewport: viewport)
        }
        precondition(simd_length(lowFrame.uniforms.voiceWeights - highFrame.uniforms.voiceWeights) > 0.15,
                     "voiceWeights should follow the FFT band groups: \(lowFrame.uniforms.voiceWeights) vs \(highFrame.uniforms.voiceWeights)")
        precondition(lowFrame.uniforms.voiceWeights.x > lowFrame.uniforms.voiceWeights.w,
                     "low bands should weight the first highlight most")
        precondition(highFrame.uniforms.voiceWeights.w > highFrame.uniforms.voiceWeights.x,
                     "high bands should weight the fourth highlight most")
        precondition(lowFrame.uniforms.highlightShape.x != highFrame.uniforms.highlightShape.x,
                     "highlight shape should respond to the spectrum")

        // Brighter/louder input raises level, energy, opacity and rim light.
        var softModel = idleSettled(60)
        var softFrame = softModel.step(dt: dt, activity: .listening, level: 0.15,
                                       spectrum: spectrum(level: 0.15, groups: (0.1, 0.1, 0.1, 0.1)), viewport: viewport)
        var loudModel = idleSettled(60)
        var loudFrame = loudModel.step(dt: dt, activity: .listening, level: 1,
                                       spectrum: spectrum(level: 1, groups: (0.8, 0.8, 0.8, 0.8)), viewport: viewport)
        for _ in 0..<90 {
            softFrame = softModel.step(dt: dt, activity: .listening, level: 0.15,
                                       spectrum: spectrum(level: 0.15, groups: (0.1, 0.1, 0.1, 0.1)), viewport: viewport)
            loudFrame = loudModel.step(dt: dt, activity: .listening, level: 1,
                                       spectrum: spectrum(level: 1, groups: (0.8, 0.8, 0.8, 0.8)), viewport: viewport)
        }
        precondition(loudFrame.energy > softFrame.energy + 0.1, "\(loudFrame.energy) vs \(softFrame.energy)")
        precondition(loudFrame.uniforms.motion.w > softFrame.uniforms.motion.w, "opacity should follow loudness")
        precondition(loudFrame.uniforms.lighting.y > softFrame.uniforms.lighting.y, "rim light should follow loudness")
        precondition(loudFrame.uniforms.lens.w > softFrame.uniforms.lens.w, "accent presence should follow loudness")

        // Thinking sits in standby: little accent, but a fast-moving highlight rotation.
        var thinking = idleSettled(60)
        var t1 = thinking.step(dt: dt, activity: .thinking, level: 0, spectrum: .silence, viewport: viewport)
        for _ in 0..<90 { t1 = thinking.step(dt: dt, activity: .thinking, level: 0, spectrum: .silence, viewport: viewport) }
        precondition(t1.voice > 0.1 && t1.voice < 0.4, "thinking should keep a dim standby accent, got \(t1.voice)")
        var rotated = thinking
        let a = rotated.step(dt: dt, activity: .thinking, level: 0, spectrum: .silence, viewport: viewport)
        for _ in 0..<30 { _ = rotated.step(dt: dt, activity: .thinking, level: 0, spectrum: .silence, viewport: viewport) }
        let b = rotated.step(dt: dt, activity: .thinking, level: 0, spectrum: .silence, viewport: viewport)
        precondition(simd_length(b.uniforms.highlightX - a.uniforms.highlightX) > 0.2,
                     "thinking should rotate the highlight directions")
    }

    static func fftBandAnalysis() {
        // AudioSpectrum contract.
        precondition(AudioSpectrum.bandCount == 16)
        precondition(AudioSpectrum.silence.bands.count == 16)
        precondition(AudioSpectrum.silence.level == 0 && AudioSpectrum.silence.isSilent)
        precondition(AudioSpectrum.silence.dominantBand == nil)
        let clamped = AudioSpectrum(level: 2.5, bands: [-3, 0.4])
        precondition(clamped.level == 1 && clamped.bands.count == 16)
        precondition(clamped.bands[0] == 0 && abs(clamped.bands[1] - 0.4) < 1e-9)
        precondition(clamped.dominantBand == 1 && !clamped.isSilent)

        let rate = 48_000.0
        let analyzer = AudioSpectrumAnalyzer(sampleRate: rate, fftSize: 1024)
        precondition(analyzer.bandEdges.count == 17)
        precondition(analyzer.bandEdges.first == 80)
        precondition(analyzer.bandEdges.last == 8000)
        precondition(analyzer.bandIndex(forFrequency: 750) == 7)
        precondition(analyzer.bandIndex(forFrequency: 5200) == 14)

        func sine(_ hz: Double, amplitude: Float) -> [Float] {
            (0..<1024).map { amplitude * Float(sin(2 * Double.pi * hz * Double($0) / rate)) }
        }

        let low = sine(750, amplitude: 0.5)
        let high = sine(5200, amplitude: 0.5)

        // Attack is quick and smoothed: frame 1 is partial, after ~0.5 s it is broad.
        let first = analyzer.analyze(low)
        precondition(first.bands[7] > 0.1 && first.bands[7] < 0.9,
                     "first FFT frame should be partially attacked, got \(first.bands[7])")
        var lowSpectrum = first
        for _ in 0..<24 { lowSpectrum = analyzer.analyze(low) }
        precondition(lowSpectrum.dominantBand == 7,
                     "750 Hz sine should peak in band 7, got \(String(describing: lowSpectrum.dominantBand))")
        precondition(lowSpectrum.bands[7] > 0.8, "strong sine band should approach 1, got \(lowSpectrum.bands[7])")
        precondition(lowSpectrum.level > 0.9)
        for band in 0..<16 where band != 7 {
            precondition(lowSpectrum.bands[band] < 0.2,
                         "band \(band) should be quiet for a 750 Hz sine: \(lowSpectrum.bands[band])")
        }

        // A different frequency lands in a clearly different band.
        analyzer.reset()
        var highSpectrum = analyzer.analyze(high)
        for _ in 0..<24 { highSpectrum = analyzer.analyze(high) }
        precondition(highSpectrum.dominantBand == 14,
                     "5200 Hz sine should peak in band 14, got \(String(describing: highSpectrum.dominantBand))")
        precondition(highSpectrum.dominantBand! > lowSpectrum.dominantBand! + 4)
        precondition(highSpectrum.bands[14] > 0.8)

        // Release is damped: one silent frame after a loud frame stays high.
        analyzer.reset()
        for _ in 0..<30 { _ = analyzer.analyze(low) }
        let loud = analyzer.analyze(low)
        let silent = [Float](repeating: 0, count: 1024)
        let oneSilentFrame = analyzer.analyze(silent)
        precondition(oneSilentFrame.level > loud.level * 0.7,
                     "release should not snap level: \(loud.level) -> \(oneSilentFrame.level)")
        precondition(oneSilentFrame.bands[7] > loud.bands[7] * 0.7,
                     "release should not snap bands: \(loud.bands[7]) -> \(oneSilentFrame.bands[7])")
        var silence = oneSilentFrame
        for _ in 0..<80 { silence = analyzer.analyze(silent) }
        precondition(silence.level < 0.01, "silence should settle to zero, got \(silence.level)")
        precondition(silence.bands.max()! < 0.01)

        // Pure silence and tiny room tone are gated out.
        analyzer.reset()
        let zero = analyzer.analyze([Float](repeating: 0, count: 1024))
        precondition(zero.isSilent && zero.level == 0)
        analyzer.reset()
        var noise = [Float](repeating: 0, count: 1024)
        var state: UInt64 = 0x12345678
        for i in 0..<1024 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let unit = Float(state >> 40) / Float(1 << 24)
            noise[i] = (unit - 0.5) * 0.0002
        }
        for _ in 0..<30 { _ = analyzer.analyze(noise) }
        let roomTone = analyzer.analyze(noise)
        precondition(roomTone.level < 0.02 && roomTone.bands.max()! < 0.05,
                     "noise gate should suppress room tone: level \(roomTone.level), max band \(roomTone.bands.max()!)")
    }

    static func frameRateAndViewportRobustness() {
        // 60 Hz and 120 Hz integrations agree for the idle clock and rest state.
        var sixty = BlossomMotionModel()
        var oneTwenty = BlossomMotionModel()
        var f60 = sixty.step(dt: 1.0 / 60, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
        var f120 = oneTwenty.step(dt: 1.0 / 120, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
        for _ in 0..<59 {
            f60 = sixty.step(dt: 1.0 / 60, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
        }
        for _ in 0..<119 {
            f120 = oneTwenty.step(dt: 1.0 / 120, activity: .idle, level: 0, spectrum: .silence, viewport: viewport)
        }
        precondition(abs(f60.phase - f120.phase) < 0.0001, "\(f60.phase) vs \(f120.phase)")
        precondition(abs(f60.energy - f120.energy) < 0.002, "\(f60.energy) vs \(f120.energy)")
        precondition(abs(f60.restSize.x - f120.restSize.x) < 0.05)

        // Any capsule aspect ratio and a huge frame gap stay finite and in bounds.
        let sizes = [CGSize(width: 100, height: 30), CGSize(width: 40, height: 40),
                     CGSize(width: 300, height: 100), CGSize(width: 20, height: 8)]
        for size in sizes {
            var model = BlossomMotionModel()
            _ = model.step(dt: 4.0, activity: .thinking, level: 0, spectrum: .silence, viewport: size)
            var frame = model.step(dt: 0, activity: .listening, level: 1, spectrum: .silence, viewport: size)
            for _ in 0..<180 {
                frame = model.step(dt: 1.0 / 60, activity: .listening, level: 1, spectrum: .silence, viewport: size)
            }
            precondition(frame.restSize.x > 0 && frame.restSize.x <= Float(size.width) + 0.001,
                         "rest width \(frame.restSize.x) out of bounds for \(size.width)")
            precondition(frame.restSize.y > 0 && frame.restSize.y <= Float(size.height) + 0.001)
            precondition(frame.restCenter.x >= 0 && frame.restCenter.x <= Float(size.width))
            precondition(frame.restCenter.y >= 0 && frame.restCenter.y <= Float(size.height))
            for slot in 0..<12 {
                let v = frame.uniforms[slot]
                precondition(v.x.isFinite && v.y.isFinite && v.z.isFinite && v.w.isFinite)
            }
        }
        // Zero dt advances nothing; a huge gap is clamped rather than exploding.
        var steady = BlossomMotionModel()
        let a = steady.step(dt: 1.0 / 60, activity: .thinking, level: 0, spectrum: .silence, viewport: viewport)
        let b = steady.step(dt: 0, activity: .thinking, level: 0, spectrum: .silence, viewport: viewport)
        precondition(a.phase == b.phase && a.energy == b.energy)
        let c = steady.step(dt: 30, activity: .thinking, level: 0, spectrum: .silence, viewport: viewport)
        precondition(c.phase - b.phase < 0.5, "a huge frame gap should be clamped, got \(c.phase - b.phase)")
        precondition(c.energy.isFinite && c.restSize.x.isFinite)
    }

    static func allTwelveSlotsVary() {
        var model = BlossomMotionModel()
        var frames: [BlossomFrame] = []
        for _ in 0..<120 {
            frames.append(model.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport))
        }
        for k in 0..<180 {
            let pos = Double(k) / 180 * 15
            let bands = (0..<16).map { max(0, 1 - abs(Double($0) - pos) / 3) }
            let level = 0.25 + 0.75 * (0.5 + 0.5 * sin(Double(k) * 0.11))
            frames.append(model.step(dt: dt, activity: .listening, level: level,
                                     spectrum: AudioSpectrum(level: level, bands: bands), viewport: viewport))
        }
        for _ in 0..<120 {
            frames.append(model.step(dt: dt, activity: .thinking, level: 0, spectrum: .silence, viewport: viewport))
        }
        for _ in 0..<120 {
            frames.append(model.step(dt: dt, activity: .acting, level: 0.5,
                                     spectrum: AudioSpectrum(level: 0.5, bands: Array(repeating: 0.4, count: 16)),
                                     viewport: viewport))
        }
        for _ in 0..<120 {
            frames.append(model.step(dt: dt, activity: .idle, level: 0, spectrum: .silence, viewport: viewport))
        }

        var allFinite = true
        for frame in frames {
            for slot in 0..<12 {
                let v = frame.uniforms[slot]
                if !(v.x.isFinite && v.y.isFinite && v.z.isFinite && v.w.isFinite) { allFinite = false }
            }
            if !(frame.shutter.x.isFinite && frame.shutter.y.isFinite) { allFinite = false }
            if !(frame.restSize.x.isFinite && frame.restSize.y.isFinite) { allFinite = false }
        }
        precondition(allFinite, "a uniform slot went non-finite during the state sweep")

        let ranges = slotRanges(frames)
        for slot in 0..<12 {
            let range = ranges[slot]
            let largest = max(max(range.x, range.y), max(range.z, range.w))
            precondition(largest > 0.0001,
                         "uniform slot \(slot) did not vary during the sweep: range \(range)")
        }

        // Convenience sanity: slots are within the ranges the shader expects.
        for frame in frames {
            precondition(frame.uniforms.lens.z >= 0 && frame.uniforms.lens.z <= 1)
            precondition(frame.uniforms.lens.w >= 0 && frame.uniforms.lens.w <= 1)
            precondition(frame.uniforms.motion.w >= 0.3 && frame.uniforms.motion.w <= 1.4)
            precondition(frame.uniforms.center.z >= 0 && frame.uniforms.center.z <= 1)
            precondition(frame.uniforms.lighting.w >= 0.8 && frame.uniforms.lighting.w <= 1.6)
            precondition(frame.restScale >= 0.8 && frame.restScale <= 0.985)
            precondition(simd_length(frame.shutter) <= BlossomMotionModel.shutterLimit + 0.0001)
        }
    }
}
