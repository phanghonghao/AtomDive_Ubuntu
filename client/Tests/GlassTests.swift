import Foundation

@main
struct GlassTests {
    @MainActor static func main() {
        guard let renderer = Blossom.shared, renderer.dockPipeline != nil else {
            fatalError("Both bundled Metal passes must compile")
        }
        let size = CGSize(width: 240, height: 36)
        var motion = BlossomMotionModel()
        func pixels(_ activity: VisualActivity) -> [UInt8] {
            let spectrum = AudioSpectrum(level: 0.8, bands: (0..<16).map { Double($0) / 16 })
            var frame = motion.step(dt: 1 / 60, activity: activity, level: 0, viewport: size)
            for _ in 0..<40 {
                frame = motion.step(dt: 1 / 60, activity: activity, level: 0, spectrum: spectrum, viewport: size)
            }
            return renderer.renderOffline(frame, width: 480, height: 72)!
        }
        let idle = pixels(.idle)
        let listening = pixels(.listening)
        let next = pixels(.listening)
        let alpha = stride(from: 3, to: listening.count, by: 4).map { listening[$0] }
        precondition(alpha[0] == 0 && alpha[36 * 480 + 240] > 0)
        precondition(alpha[36 * 480 + 240] < 96, "Keep the middle translucent")
        precondition(alpha.filter { $0 > 0 }.count > alpha.count * 8 / 10)
        precondition(idle != listening && next != listening)
        print("PASS: Metal material, transparent corners, lit capsule and moving voice highlights")
    }
}
