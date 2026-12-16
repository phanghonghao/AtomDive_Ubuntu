// Standalone loopback test for the actual practice controller. No screen or input APIs.
import AppKit
import AVFoundation

@main
struct RealtimeTest {
    @MainActor
    static func main() async throws {
        let endpoint = URL(string: "http://127.0.0.1:8091/realtime/sd?model=Qwen4-35B-A3B")!
        if let file = ProcessInfo.processInfo.environment["SD_ASR_WAV"] {
            try await voice(URL(fileURLWithPath: file), endpoint: endpoint)
        }
        let practice = Practice()
        var completions = 0
        practice.onFinish = { error in
            if let error { fatalError(error) }
            completions += 1
        }
        practice.start(url: endpoint)
        practice.stop()
        practice.start(url: endpoint)
        for _ in 0..<650 where completions == 0 { try await Task.sleep(for: .milliseconds(100)) }
        precondition(completions == 1 && practice.hits == 2 && practice.scene == 3)
        precondition(practice.verdicts == ["已撤销", "已命中", "已中断", "已命中"])
        precondition(practice.pointer != nil && practice.latency != nil)

        let link = Realtime()
        var connected = 0
        var sessions = Set<String>()
        let data = NSBitmapImageRep(data: practice.image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        link.onError = { fatalError($0) }
        link.onEvent = { [weak link] event in
            guard let link else { return }
            switch event.type {
            case "session.created":
                precondition(link.sendFrame(data) == nil)
                precondition(sessions.insert(event.session!.id).inserted)
            case "session.updated":
                precondition(link.sendFrame(data, capturedAt: ProcessInfo.processInfo.systemUptime) == 1)
                precondition(link.sendFrame(data) == nil)
            case "input_video_frame.accepted":
                precondition(event.frameID == 1)
                let now = Int64((Date().timeIntervalSince1970 + 2_208_988_800) * 1000)
                precondition((0...10_000).contains(now - (event.captureNTP ?? 0)))
                connected += 1
                link.stop(takeover: connected == 1)
                if connected == 1 { link.connect(url: endpoint, goal: "Wait.") }
            default: break
            }
        }
        link.reserve(url: endpoint)
        try await Task.sleep(for: .milliseconds(800))
        precondition(sessions.isEmpty && link.sendFrame(data) == nil)
        link.connect(url: endpoint, goal: "Wait.")
        for _ in 0..<250 where connected < 2 { try await Task.sleep(for: .milliseconds(100)) }
        precondition(connected == 2 && sessions.count == 2)
        print("PASS: four-scene practice, prewarm, backpressure, stop and immediate reconnect")
    }

    @MainActor
    static func voice(_ url: URL, endpoint: URL) async throws {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        let format = file.processingFormat
        precondition(format.sampleRate == 48_000 && format.channelCount == 2)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960)!
        let link = Realtime()
        var listening = false
        var finished = false
        var text = ""
        link.onError = { fatalError($0) }
        link.onEvent = { event in
            switch event.type {
            case "session.created": listening = true
            case "input.audio.transcript": text += event.text ?? ""
            case "audio.done": finished = true
            case "session.updated", "action.created": fatalError("Dictation started a task")
            default: break
            }
        }
        link.startVoice(url: endpoint)
        defer { link.stop() }
        for _ in 0..<250 where !listening { try await Task.sleep(for: .milliseconds(100)) }
        precondition(listening && link.sendFrame(Data([1])) == nil)
        while file.framePosition < file.length {
            try file.read(into: buffer)
            let packet = buffer.audioBufferList.pointee.mBuffers
            precondition(packet.mDataByteSize > 0)
            link.audio(Data(bytes: packet.mData!, count: Int(packet.mDataByteSize)))
            try await Task.sleep(for: .milliseconds(20))
        }
        link.endAudio()
        for _ in 0..<100 where !finished { try await Task.sleep(for: .milliseconds(100)) }
        precondition(finished && text.lowercased().contains("click the red button"), text)
        print("PASS: Swift voice-only transport, Opus and synthetic transcript")
    }
}
