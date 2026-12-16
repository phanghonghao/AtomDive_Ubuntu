import AVFoundation
import Accelerate
import Speech

// MARK: - Spectrum

/// A smoothed snapshot of the microphone spectrum.
///
/// `level` is the same 0...1 loudness that `onLevel` has always delivered.
/// `bands` is always 16 values (low → high, log-spaced from about 80 Hz to
/// 8 kHz), each normalised to 0...1 after log compression and a speech noise gate.
struct AudioSpectrum: Equatable, Sendable {
    static let bandCount = 16

    let level: Double
    let bands: [Double]

    /// The silent spectrum: level 0 and 16 zero-energy bands.
    static let silence = AudioSpectrum(level: 0, bands: Array(repeating: 0, count: bandCount))

    init(level: Double = 0, bands: [Double] = Array(repeating: 0, count: AudioSpectrum.bandCount)) {
        self.level = Self.normalized(level)
        var values = bands.prefix(Self.bandCount).map(Self.normalized)
        if values.count < Self.bandCount {
            values.append(contentsOf: Array(repeating: 0, count: Self.bandCount - values.count))
        }
        self.bands = values
    }

    /// Index of the strongest band, or nil when the spectrum is effectively silent.
    var dominantBand: Int? {
        guard let strongest = bands.max(), strongest > 0.001 else { return nil }
        return bands.firstIndex(of: strongest)
    }

    var isSilent: Bool {
        level <= 0.0001 && !bands.contains(where: { $0 > 0.0001 })
    }

    private static func normalized(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(1, max(0, value))
    }
}

/// Real FFT band analysis for Dictation's microphone tap.
///
/// One instance belongs to one audio session and is only touched from that
/// session's tap callback (serially on the audio thread). It applies a Hann
/// window, a `vDSP_fft_zrip` real FFT, 16 log-spaced band energies and a
/// speech-friendly attack/release envelope: fast attack, slower release, with
/// a soft noise gate to suppress room tone.
final class AudioSpectrumAnalyzer: @unchecked Sendable {
    static let bandCount = AudioSpectrum.bandCount

    let sampleRate: Double
    let fftSize: Int
    /// Geometric band edges (bandCount + 1 values), low → high in Hz.
    let bandEdges: [Double]

    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private let window: [Float]
    private let windowSum: Float
    private let bandBins: [[Int]]
    private var windowed: [Float]
    private var realp: [Float]
    private var imagp: [Float]
    private var smoothedBands: [Double]
    private var smoothedLevel: Double = 0

    // Envelope constants tuned for speech: quick onset, gentle decay.
    private let levelAttack = 0.028
    private let levelRelease = 0.18
    private let bandAttack = 0.025
    private let bandRelease = 0.13

    init(sampleRate: Double, fftSize: Int = 1024) {
        let rate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 48_000
        let size = Self.powerOfTwo(max(256, min(fftSize, 4096)))
        let count = Self.bandCount
        let minimumFrequency = 80.0
        let maximumFrequency = max(minimumFrequency * 2, min(8000.0, rate * 0.45))

        var edges = [Double](repeating: 0, count: count + 1)
        for index in 0...count {
            edges[index] = minimumFrequency * pow(maximumFrequency / minimumFrequency,
                                                  Double(index) / Double(count))
        }
        var bins = [[Int]](repeating: [], count: count)
        let binWidth = rate / Double(size)
        for bin in 1..<(size / 2) {
            let frequency = Double(bin) * binWidth
            guard frequency >= minimumFrequency, frequency < maximumFrequency else { continue }
            let position = log(frequency / minimumFrequency) / log(maximumFrequency / minimumFrequency)
            let band = min(count - 1, max(0, Int(position * Double(count))))
            bins[band].append(bin)
        }
        for band in 0..<count where bins[band].isEmpty {
            // Narrow low bands can miss a bin at coarse FFT sizes; use the nearest one.
            let centre = sqrt(edges[band] * edges[band + 1])
            let nearest = min(size / 2 - 1, max(1, Int((centre / binWidth).rounded())))
            bins[band] = [nearest]
        }

        var hann = [Float](repeating: 0, count: size)
        vDSP_hann_window(&hann, vDSP_Length(size), Int32(vDSP_HANN_NORM))
        var sum: Float = 0
        vDSP_sve(hann, 1, &sum, vDSP_Length(size))

        self.sampleRate = rate
        self.fftSize = size
        self.bandEdges = edges
        self.bandBins = bins
        self.log2n = vDSP_Length(log2(Double(size)))
        self.setup = vDSP_create_fftsetup(vDSP_Length(log2(Double(size))), FFTRadix(kFFTRadix2))!
        self.window = hann
        self.windowSum = sum
        self.windowed = [Float](repeating: 0, count: size)
        self.realp = [Float](repeating: 0, count: size / 2)
        self.imagp = [Float](repeating: 0, count: size / 2)
        self.smoothedBands = [Double](repeating: 0, count: count)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
    }

    /// Clear the attack/release envelope and start from silence.
    func reset() {
        for index in smoothedBands.indices { smoothedBands[index] = 0 }
        smoothedLevel = 0
    }

    /// Which log-spaced band a frequency belongs to. Useful for tests and debug.
    func bandIndex(forFrequency frequency: Double) -> Int {
        guard frequency.isFinite, frequency > 0,
              let first = bandEdges.first, let last = bandEdges.last, last > first else { return 0 }
        if frequency <= first { return 0 }
        if frequency >= last { return Self.bandCount - 1 }
        let position = log(frequency / first) / log(last / first)
        return min(Self.bandCount - 1, max(0, Int(position * Double(Self.bandCount))))
    }

    /// Analyse one buffer of mono float samples. `stride` is the distance between
    /// consecutive samples in the buffer (usually 1 for `floatChannelData`).
    @discardableResult
    func analyze(_ samples: UnsafePointer<Float>, count: Int, stride: Int = 1) -> AudioSpectrum {
        let size = fftSize
        let take = min(max(count, 0), size)
        let start = max(count, 0) - take
        let step = max(stride, 1)

        var rms: Float = 0
        if take > 0 {
            vDSP_rmsqv(samples, vDSP_Stride(step), &rms, vDSP_Length(take))
        }
        let rmsDB = 20 * log10(max(Double(rms), 0.00001))
        let rawLevel = min(1, max(0, (rmsDB + 55) / 45))
        let gate = Self.smoothstep(0.04, 0.16, rawLevel)

        // Window the most recent `take` samples (zero-padded when short).
        for index in 0..<size {
            if index < take {
                let sample = samples[(start + index) * step]
                windowed[index] = (sample.isFinite ? sample : 0) * window[index]
            } else {
                windowed[index] = 0
            }
        }

        realp.withUnsafeMutableBufferPointer { real in
            imagp.withUnsafeMutableBufferPointer { imag in
                windowed.withUnsafeMutableBufferPointer { frame in
                    frame.withMemoryRebound(to: DSPComplex.self) { complex in
                        var split = DSPSplitComplex(realp: real.baseAddress!, imagp: imag.baseAddress!)
                        vDSP_ctoz(complex.baseAddress!, 2, &split, 1, vDSP_Length(size / 2))
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    }
                }
            }
        }

        let dt = max(Double(take) / sampleRate, 0.0001)
        let levelAlpha = 1 - exp(-dt / (rawLevel >= smoothedLevel ? levelAttack : levelRelease))
        smoothedLevel += (rawLevel - smoothedLevel) * levelAlpha

        let invWindow = 1 / Double(windowSum)
        let inverseSqrt2 = 0.7071067811865476
        for band in 0..<Self.bandCount {
            var magnitudeSquared = 0.0
            for bin in bandBins[band] {
                let re = Double(realp[bin])
                let im = Double(imagp[bin])
                magnitudeSquared += re * re + im * im
            }
            // vDSP_fft_zrip returns 2x the DFT; summing the band's bins gives a
            // stable amplitude estimate for that band regardless of leak width.
            let bandRMS = sqrt(magnitudeSquared) * invWindow * inverseSqrt2
            let bandDB = 20 * log10(max(bandRMS, 0.000001))
            let target = min(1, max(0, (bandDB + 48) / 42)) * gate
            let tau = target >= smoothedBands[band] ? bandAttack : bandRelease
            let alpha = 1 - exp(-dt / tau)
            smoothedBands[band] += (target - smoothedBands[band]) * alpha
            if abs(target - smoothedBands[band]) < 0.0001 { smoothedBands[band] = target }
        }

        return AudioSpectrum(level: smoothedLevel, bands: smoothedBands)
    }

    /// Convenience for offline analysis/tests.
    @discardableResult
    func analyze(_ samples: [Float]) -> AudioSpectrum {
        guard !samples.isEmpty else { return .silence }
        return samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return .silence }
            return analyze(base, count: buffer.count)
        }
    }

    private static func powerOfTwo(_ value: Int) -> Int {
        var result = 1
        while result < value { result <<= 1 }
        return result
    }

    private static func smoothstep(_ edge0: Double, _ edge1: Double, _ value: Double) -> Double {
        guard edge1 > edge0 else { return value >= edge1 ? 1 : 0 }
        let t = min(1, max(0, (value - edge0) / (edge1 - edge0)))
        return t * t * (3 - 2 * t)
    }
}

// One converter per tap preserves resampling state across consecutive microphone buffers.
final class RTCPCMEncoder {
    private let converter: AVAudioConverter

    init?(format: AVAudioFormat) {
        guard let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                         channels: 2, interleaved: true),
              let converter = AVAudioConverter(from: format, to: output) else { return nil }
        converter.channelMap = format.channelCount == 1 ? [0, 0] : [0, 1]
        self.converter = converter
    }

    func packets(for input: AVAudioPCMBuffer) -> [Data]? {
        guard input.format == converter.inputFormat else { return nil }
        guard input.frameLength > 0 else { return [] }
        // Drain complete 100 ms packets first; converters may retain input across calls.
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 4_800) else { return nil }
        var consumed = false
        var error: NSError?
        var packets: [Data] = []
        while true {
            let status = converter.convert(to: output, error: &error) { _, status in
                guard !consumed else {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return input
            }
            guard status != .error, let bytes = output.audioBufferList.pointee.mBuffers.mData else { return nil }
            if output.frameLength == 0 { return packets }
            packets.append(Data(bytes: bytes, count: Int(output.frameLength) * 4))
            if status != .haveData { return packets }
        }
    }
}

@MainActor
final class Dictation {
    var onText: ((String) -> Void)?
    var onLevel: ((Double) -> Void)?
    /// Smoothed 16-band FFT spectrum for the listening indicator.
    /// Fires for both the local Speech path and the RTC voice path.
    var onSpectrum: ((AudioSpectrum) -> Void)?
    var onFinish: ((String?) -> Void)?
    var onListening: (() -> Void)?
    var onPCM: ((Data) -> Void)?

    private var session: UUID?
    private var recognizer: SFSpeechRecognizer?
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var lastSpectrum: AudioSpectrum = .silence
    private var fadeTask: Task<Void, Never>?

    func start(locale: Locale, rtc: Bool = false, continuous: Bool = false) {
        cancel()
        fadeTask?.cancel()
        fadeTask = nil
        lastSpectrum = .silence
        let id = UUID()
        session = id
        Task { [weak self] in
            guard self?.session == id else { return }
            var recognizer: SFSpeechRecognizer?
            if !rtc {
                let permission = await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
                }
                guard self?.session == id else { return }
                guard permission == .authorized else {
                    self?.finish("请在「隐私与安全性」中允许语音识别")
                    return
                }
                recognizer = SFSpeechRecognizer(locale: locale)
                guard recognizer?.supportsOnDeviceRecognition == true else {
                    self?.finish("此语言的本地听写不可用，请检查系统听写语言")
                    return
                }
            }
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard let self, self.session == id else { return }
            guard granted else {
                self.finish("请在「隐私与安全性」中允许使用麦克风")
                return
            }
            self.listen(id, with: recognizer, continuous: continuous)
        }
    }

    func stop() {
        guard session != nil else { return }
        guard recognition != nil else {
            finish(nil)
            return
        }
        // Keep the recognition task alive to receive the final transcript.
        endAudio()
    }

    func cancel() {
        guard session != nil else { return }
        session = nil
        endAudio()
        recognition?.cancel()
        recognition = nil
        recognizer = nil
    }

    private func listen(_ id: UUID, with recognizer: SFSpeechRecognizer?, continuous: Bool) {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            finish("未找到可用的麦克风")
            return
        }
        var encoder: RTCPCMEncoder?
        if let recognizer {
            guard recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
                finish("本地语音识别暂不可用")
                return
            }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            self.recognizer = recognizer
            self.request = request
            recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let final = result?.isFinal == true
                let failed = error != nil
                let silence = (error as NSError?)?.code == 1110
                DispatchQueue.main.async {
                    guard let self, self.session == id else { return }
                    if let text, !text.isEmpty { self.onText?(text) }
                    guard self.session == id else { return }
                    if final || (continuous && silence) { self.finish(nil) }
                    else if failed { self.finish("听写未完成，请检查麦克风和本地听写语言") }
                }
            }
        } else {
            encoder = RTCPCMEncoder(format: format)
            guard encoder != nil else {
                finish("无法转换麦克风音频格式")
                return
            }
        }
        self.engine = engine
        let analyzer = AudioSpectrumAnalyzer(sampleRate: format.sampleRate)
        Self.installTap(input, request: request, encoder: encoder, analyzer: analyzer) { [weak self] spectrum, packets in
            guard let self, self.session == id, self.engine != nil else { return }
            guard let packets else { self.finish("麦克风音频转换失败"); return }
            self.emit(spectrum)
            for packet in packets where self.session == id { self.onPCM?(packet) }
        }
        do {
            engine.prepare()
            try engine.start()
            onListening?()
        } catch {
            finish("无法启动麦克风，请检查音频输入设备")
        }
    }

    private func emit(_ spectrum: AudioSpectrum) {
        fadeTask?.cancel()
        fadeTask = nil
        lastSpectrum = spectrum
        onLevel?(spectrum.level)
        onSpectrum?(spectrum)
    }

    // AVAudioEngine delivers buffers on its own audio thread, not the main actor.
    private nonisolated static func installTap(
        _ input: AVAudioInputNode, request: SFSpeechAudioBufferRecognitionRequest?, encoder: RTCPCMEncoder?,
        analyzer: AudioSpectrumAnalyzer,
        deliver: @escaping @MainActor @Sendable (AudioSpectrum, [Data]?) -> Void
    ) {
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            request?.append(buffer)
            guard buffer.frameLength > 0 else { return }
            var spectrum = AudioSpectrum.silence
            if let samples = buffer.floatChannelData?[0] {
                spectrum = analyzer.analyze(samples, count: Int(buffer.frameLength), stride: Int(buffer.stride))
            }
            let packets: [Data]? = if let encoder { encoder.packets(for: buffer) } else { [] }
            DispatchQueue.main.async { deliver(spectrum, packets) }
        }
    }

    private func endAudio() {
        guard let engine else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        self.engine = nil
        request?.endAudio()
        request = nil
        fadeOutGently()
    }

    /// Decay the spectrum to silence over ~0.3 s.
    private func fadeOutGently() {
        fadeTask?.cancel()
        fadeTask = nil
        let start = lastSpectrum
        guard start.level > 0.0005 || start.bands.contains(where: { $0 > 0.0005 }) else {
            lastSpectrum = .silence
            onLevel?(0)
            onSpectrum?(.silence)
            return
        }
        fadeTask = Task { @MainActor [weak self] in
            let steps = 16
            for step in 1...steps {
                try? await Task.sleep(nanoseconds: 18_000_000)
                if Task.isCancelled { return }
                guard let self, self.fadeTask != nil else { return }
                let t = Double(step) / Double(steps)
                let remaining = (1 - t) * (1 - t)
                let spectrum = AudioSpectrum(level: start.level * remaining,
                                             bands: start.bands.map { $0 * remaining })
                self.lastSpectrum = spectrum
                self.onLevel?(spectrum.level)
                self.onSpectrum?(spectrum)
            }
            self?.fadeTask = nil
        }
    }

    private func finish(_ error: String?) {
        cancel()
        onFinish?(error)
    }
}
