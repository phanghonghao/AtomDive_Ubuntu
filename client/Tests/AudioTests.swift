import AVFoundation

// Exercise the RTC conversion path without starting an audio device or requesting permissions.
@main
struct AudioTests {
    static func check(rate: Double, channels: AVAudioChannelCount, frames: AVAudioFrameCount) {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        let encoder = RTCPCMEncoder(format: format)!
        precondition(encoder.packets(for: input) == [])
        input.frameLength = frames
        let samples = input.floatChannelData!
        samples[0].initialize(repeating: 0.5, count: Int(frames))
        if channels == 2 { samples[1].initialize(repeating: -0.25, count: Int(frames)) }

        var converted = Data()
        for _ in 0..<10 {
            let packets = encoder.packets(for: input)!
            precondition(!packets.isEmpty)
            for packet in packets {
                precondition(!packet.isEmpty && packet.count <= 19_200 && packet.count.isMultiple(of: 4))
                converted.append(packet)
            }
        }
        // A resampler can retain a few frames of filter history at the end of the stream.
        let expected = Int((Double(frames) * 10 * 48_000 / rate).rounded())
        let actual = converted.count / 4
        precondition(abs(actual - expected) <= 128, "\(rate) Hz: expected \(expected), got \(actual)")
        converted.withUnsafeBytes { data in
            for index in stride(from: 256, to: actual - 256, by: 257) {
                let left = data.loadUnaligned(fromByteOffset: index * 4, as: Int16.self)
                let right = data.loadUnaligned(fromByteOffset: index * 4 + 2, as: Int16.self)
                precondition(abs(Int(Int16(littleEndian: left)) - 16_384) < 32)
                precondition(abs(Int(Int16(littleEndian: right)) - (channels == 1 ? 16_384 : -8_192)) < 32)
            }
        }
        let other = AVAudioFormat(standardFormatWithSampleRate: 32_000, channels: 1)!
        precondition(encoder.packets(for: AVAudioPCMBuffer(pcmFormat: other, frameCapacity: 1)!) == nil)
    }

    static func main() {
        check(rate: 16_000, channels: 1, frames: 1_024)
        check(rate: 44_100, channels: 1, frames: 1_024)
        check(rate: 48_000, channels: 1, frames: 1_024)
        check(rate: 48_000, channels: 2, frames: 9_601)
        print("PASS: 16/44.1/48 kHz to 48 kHz PCM16LE, stereo mix, chunk bounds, format mismatch")
    }
}
