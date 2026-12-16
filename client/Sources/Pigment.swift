import AppKit
import MetalKit
import QuartzCore
import SwiftUI

// The capsule mesh and its lighting come from BlossomMotionModel.
@MainActor
final class Blossom {
    typealias V = SIMD4<Float>

    static let shared: Blossom? = Blossom(artworkRoot: Artwork.root)

    let device: MTLDevice
    let queue: MTLCommandQueue
    let blossomPipeline: MTLRenderPipelineState
    let dockPipeline: MTLRenderPipelineState?
    let indices: MTLBuffer
    let indexCount: Int
    let sectors = BlossomMotionModel.sectors
    let rings = BlossomMotionModel.rings

    /// Number of frames submitted through `draw(_:frame:)` (diagnostics only).
    private(set) var drawnFrames = 0

    private var rim = [V](repeating: .zero, count: BlossomMotionModel.sectors)
    private var offscreen: MTLTexture?
    private let offscreenPass = MTLRenderPassDescriptor()

    init?(artworkRoot root: URL) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        let blossomURL = root.appendingPathComponent("Shaders/BlossomSurface.metal")
        let dockURL = root.appendingPathComponent("Shaders/DockMotionBlur.metal")
        guard let blossomSource = try? String(contentsOf: blossomURL, encoding: .utf8) else { return nil }

        let blossomLibrary: MTLLibrary
        do {
            blossomLibrary = try device.makeLibrary(source: blossomSource, options: nil)
        } catch {
            NSLog("BlossomSurface: %@", error.localizedDescription)
            return nil
        }
        guard let blossomVertex = blossomLibrary.makeFunction(name: "blossomVertex"),
              let blossomFragment = blossomLibrary.makeFunction(name: "blossomFragment") else {
            NSLog("BlossomSurface: missing vertex/fragment function")
            return nil
        }
        let blossomDescriptor = MTLRenderPipelineDescriptor()
        blossomDescriptor.vertexFunction = blossomVertex
        blossomDescriptor.fragmentFunction = blossomFragment
        blossomDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm

        let blossomState: MTLRenderPipelineState
        do {
            blossomState = try device.makeRenderPipelineState(descriptor: blossomDescriptor)
        } catch {
            NSLog("BlossomSurface pipeline: %@", error.localizedDescription)
            return nil
        }

        // DockMotionBlur is optional at runtime: if its source is missing or
        // fails to compile, `draw` falls back to rendering blossom directly.
        var dockState: MTLRenderPipelineState?
        if let dockSource = try? String(contentsOf: dockURL, encoding: .utf8),
           let dockLibrary = try? device.makeLibrary(source: dockSource, options: nil),
           let dockVertex = dockLibrary.makeFunction(name: "dockFullscreen"),
           let dockFragment = dockLibrary.makeFunction(name: "dockShutter") {
            let dockDescriptor = MTLRenderPipelineDescriptor()
            dockDescriptor.vertexFunction = dockVertex
            dockDescriptor.fragmentFunction = dockFragment
            dockDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            dockState = try? device.makeRenderPipelineState(descriptor: dockDescriptor)
            if dockState == nil { NSLog("DockMotionBlur: pipeline unavailable; using direct render") }
        } else {
            NSLog("DockMotionBlur: shader unavailable; using direct render")
        }

        var triangles: [UInt16] = []
        triangles.reserveCapacity(sectors * (1 + (rings - 1) * 2) * 3)
        for sector in 0..<sectors {
            let a = UInt16(1 + sector * rings), b = UInt16(1 + ((sector + 1) % sectors) * rings)
            triangles += [0, a, b]
            for ring in UInt16(1)..<UInt16(rings) {
                triangles += [a + ring - 1, a + ring, b + ring, a + ring - 1, b + ring, b + ring - 1]
            }
        }
        guard let indexBuffer = device.makeBuffer(bytes: triangles, length: triangles.count * 2,
                                                  options: [.storageModeShared]) else { return nil }

        self.device = device
        self.queue = queue
        self.blossomPipeline = blossomState
        self.dockPipeline = dockState
        self.indices = indexBuffer
        self.indexCount = triangles.count
        let offscreenAttachment = self.offscreenPass.colorAttachments[0]!
        offscreenAttachment.loadAction = .clear
        offscreenAttachment.storeAction = .store
        offscreenAttachment.clearColor = MTLClearColorMake(0, 0, 0, 0)
    }

    // MARK: - Geometry

    /// Build the closed capsule rim for the model's animated rest size and
    /// resting centre. `rim[i].xy` is the vertex position (top-left points);
    /// `rim[i].zw` is the pigment's resting coordinate (same as xy here).
    private func updateRim(center: SIMD2<Float>, size: SIMD2<Float>) {
        let w = max(1.0, Double(size.x)), h = max(1.0, Double(size.y))
        let radius = h * 0.5
        let halfLine = max(0.0, w * 0.5 - radius)
        let arc = Double.pi * radius
        let line = halfLine * 2
        let total = 2 * (arc + line)
        let originX = Double(center.x) - w * 0.5
        let originY = Double(center.y) - h * 0.5
        for index in 0..<sectors {
            let t = Double(index) / Double(sectors) * total
            let x: Double, y: Double
            if t < line {
                x = radius + t
                y = 0
            } else if t < line + arc {
                let a = (t - line) / radius
                x = w - radius + sin(a) * radius
                y = radius - cos(a) * radius
            } else if t < 2 * line + arc {
                x = w - radius - (t - line - arc)
                y = h
            } else {
                let a = (t - 2 * line - arc) / radius
                x = radius - sin(a) * radius
                y = radius + cos(a) * radius
            }
            let px = Float(originX + x), py = Float(originY + y)
            rim[index] = V(px, py, px, py)
        }
    }

    // MARK: - Rendering

    private func configureTransparent(_ pass: MTLRenderPassDescriptor) {
        guard let attachment = pass.colorAttachments[0] else { return }
        attachment.loadAction = .clear
        attachment.storeAction = .store
        attachment.clearColor = MTLClearColorMake(0, 0, 0, 0)
    }

    private func ensureOffscreen(width: Int, height: Int, format: MTLPixelFormat) -> MTLTexture? {
        if let texture = offscreen, texture.width == width, texture.height == height,
           texture.pixelFormat == format { return texture }
        guard width > 0, height > 0 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                   height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        offscreen = device.makeTexture(descriptor: descriptor)
        return offscreen
    }

    /// Drop the intermediate texture (called when the drawable size changes).
    func discardOffscreen() {
        offscreen = nil
    }

    private func setViewport(_ encoder: MTLRenderCommandEncoder, width: Int, height: Int) {
        encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(width),
                                        height: Double(height), znear: 0, zfar: 1))
    }

    private func encodeBlossom(_ encoder: MTLRenderCommandEncoder, uniforms: inout BlossomUniformSlots) {
        encoder.setRenderPipelineState(blossomPipeline)
        rim.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                encoder.setVertexBytes(base, length: raw.count, index: 0)
            }
        }
        withUnsafeBytes(of: &uniforms) { raw in
            if let base = raw.baseAddress {
                encoder.setVertexBytes(base, length: raw.count, index: 1)
                encoder.setFragmentBytes(base, length: raw.count, index: 1)
            }
        }
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: indexCount, indexType: .uint16,
                                      indexBuffer: indices, indexBufferOffset: 0)
    }

    /// Encode the full frame into `destination`: blossom → intermediate texture,
    /// then the dockShutter full-screen pass → destination. If the dock
    /// pipeline or the intermediate texture is unavailable, blossom is rendered
    /// directly into the destination instead. Returns false when nothing was
    /// encoded (for example the destination has no color texture).
    @discardableResult
    private func encodeFrame(_ command: MTLCommandBuffer, destination: MTLRenderPassDescriptor,
                             width: Int, height: Int, uniforms: inout BlossomUniformSlots,
                             shutter: inout SIMD2<Float>) -> Bool {
        guard let destinationAttachment = destination.colorAttachments[0],
              let destinationTexture = destinationAttachment.texture else { return false }
        if let dock = dockPipeline,
           let intermediate = ensureOffscreen(width: width, height: height,
                                              format: destinationTexture.pixelFormat) {
            offscreenPass.colorAttachments[0]?.texture = intermediate
            if let offEnc = command.makeRenderCommandEncoder(descriptor: offscreenPass) {
                setViewport(offEnc, width: width, height: height)
                encodeBlossom(offEnc, uniforms: &uniforms)
                offEnc.endEncoding()
                configureTransparent(destination)
                if let dockEnc = command.makeRenderCommandEncoder(descriptor: destination) {
                    setViewport(dockEnc, width: width, height: height)
                    dockEnc.setRenderPipelineState(dock)
                    dockEnc.setFragmentTexture(intermediate, index: 0)
                    withUnsafeBytes(of: &shutter) { raw in
                        if let base = raw.baseAddress {
                            dockEnc.setFragmentBytes(base, length: raw.count, index: 0)
                        }
                    }
                    dockEnc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    dockEnc.endEncoding()
                    return true
                }
            }
        }
        // Direct-render fallback (no DockMotionBlur pipeline or no texture).
        configureTransparent(destination)
        guard let enc = command.makeRenderCommandEncoder(descriptor: destination) else { return false }
        setViewport(enc, width: width, height: height)
        encodeBlossom(enc, uniforms: &uniforms)
        enc.endEncoding()
        return true
    }

    func draw(_ view: MTKView, frame: BlossomFrame) {
        guard let drawable = view.currentDrawable, let pass = view.currentRenderPassDescriptor,
              let command = queue.makeCommandBuffer() else { return }
        var frame = frame
        // Vertex rim in points, matching the shader's point-based viewport uniform.
        updateRim(center: frame.restCenter, size: frame.restSize)
        let width = max(1, Int(view.drawableSize.width.rounded()))
        let height = max(1, Int(view.drawableSize.height.rounded()))
        guard encodeFrame(command, destination: pass, width: width, height: height,
                          uniforms: &frame.uniforms, shutter: &frame.shutter) else { return }
        command.present(drawable)
        command.commit()
        drawnFrames += 1
    }

    /// Offscreen render used by the headless artwork check. Returns premultiplied
    /// BGRA8 pixels (row-major, top-left origin) so tests can prove the blossom
    /// and the dock shutter actually reach a drawable-shaped texture.
    func renderOffline(_ frame: BlossomFrame, width: Int, height: Int) -> [UInt8]? {
        guard width > 0, height > 0 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                                   height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let target = device.makeTexture(descriptor: descriptor),
              let command = queue.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        let targetAttachment = pass.colorAttachments[0]!
        targetAttachment.texture = target
        targetAttachment.loadAction = .clear
        targetAttachment.storeAction = .store
        targetAttachment.clearColor = MTLClearColorMake(0, 0, 0, 0)
        var copy = frame
        updateRim(center: copy.restCenter, size: copy.restSize)
        guard encodeFrame(command, destination: pass, width: width, height: height,
                          uniforms: &copy.uniforms, shutter: &copy.shutter) else { return nil }
        command.commit()
        command.waitUntilCompleted()
        if let error = command.error { NSLog("Blossom offline render: %@", error.localizedDescription) }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        target.getBytes(&bytes, bytesPerRow: width * 4,
                        from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return bytes
    }
}

// MARK: - MTKView

@MainActor
private final class Surface: MTKView, MTKViewDelegate {
    var activity: VisualActivity = .idle
    var level: Double = 0
    var spectrum: AudioSpectrum = .silence

    private var model = BlossomMotionModel()
    private var lastDrawTime: CFTimeInterval = 0
    private var visibility: NSKeyValueObservation?

    override var isOpaque: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        isPaused = true
        visibility = window?.observe(\.isVisible, options: [.initial, .new]) { [weak self] window, _ in
            MainActor.assumeIsolated {
                self?.isPaused = !window.isVisible
                self?.lastDrawTime = 0
            }
        }
        refreshPreferredFrameRate()
    }

    /// 60 fps on a 60 Hz display, 120 fps on ProMotion; never below 60.
    private func refreshPreferredFrameRate() {
        let maximum = window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 60
        let rate = max(60, min(120, maximum))
        if preferredFramesPerSecond != rate { preferredFramesPerSecond = rate }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        Blossom.shared?.discardOffscreen()
    }

    func draw(in view: MTKView) {
        guard !isPaused, window?.isVisible == true else { return }
        let now = CACurrentMediaTime()
        let dt: Double
        if lastDrawTime == 0 {
            dt = 1.0 / 60.0
        } else {
            dt = min(max(now - lastDrawTime, 1.0 / 240.0), 0.05)
        }
        lastDrawTime = now

        // Follow the display we are actually on if the window moved.
        let maximum = window?.screen?.maximumFramesPerSecond ?? 60
        let rate = max(60, min(120, maximum))
        if preferredFramesPerSecond != rate { preferredFramesPerSecond = rate }

        let size = bounds.size
        guard size.width > 1, size.height > 1, let blossom = Blossom.shared else { return }
        let frame = model.step(dt: dt, activity: activity, level: level, spectrum: spectrum,
                               viewport: size)
        blossom.draw(view, frame: frame)
    }
}

struct Pigment: NSViewRepresentable {
    let activity: VisualActivity
    let level: Double
    let spectrum: AudioSpectrum

    static var hasShader: Bool { Blossom.shared != nil }

    /// State-rich initializer used by Companion: VisualActivity + FFT spectrum.
    init(activity: VisualActivity, level: Double = 0, spectrum: AudioSpectrum = .silence) {
        self.activity = activity
        self.level = level
        self.spectrum = spectrum
    }

    func makeNSView(context: Context) -> MTKView {
        let view = Surface(frame: .zero, device: Blossom.shared?.device)
        view.delegate = view
        view.layer?.isOpaque = false
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        view.colorPixelFormat = .bgra8Unorm
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.autoResizeDrawable = true
        let maximum = NSScreen.main?.maximumFramesPerSecond ?? 60
        view.preferredFramesPerSecond = max(60, min(120, maximum))
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        guard let view = view as? Surface else { return }
        view.activity = activity
        view.level = level
        view.spectrum = spectrum
        // No needsDisplay: the MTKView redraws at the display's refresh rate.
        let maximum = view.window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 60
        let rate = max(60, min(120, maximum))
        if view.preferredFramesPerSecond != rate { view.preferredFramesPerSecond = rate }
    }
}
