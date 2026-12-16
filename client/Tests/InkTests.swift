// Standalone parser and offscreen rendering checks; no windows, screen capture or input events.
import AppKit
import ApplicationServices

@main
struct InkTests {
    @MainActor
    static func render(_ drawing: InkDrawing) -> NSBitmapImageRep {
        let context = CGContext(data: nil, width: 700, height: 400, bitsPerComponent: 8,
                                bytesPerRow: 700 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.translateBy(x: 0, y: 400)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        drawing.render(in: CGSize(width: 700, height: 400))
        NSGraphicsContext.restoreGraphicsState()
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        precondition(stride(from: 3, to: 700 * 400 * 4, by: 4).contains { bytes[$0] > 0 })
        return NSBitmapImageRep(cgImage: context.makeImage()!)
    }

    /// Same offscreen render as `render(_:)`, but at an explicit growth progress
    /// and with a count of painted pixels so tests can see the stroke grow.
    @MainActor
    static func renderProgress(_ drawing: InkDrawing, progress: Double) -> (image: NSBitmapImageRep, visible: Int) {
        let width = 700, height = 400
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        drawing.render(in: CGSize(width: width, height: height), progress: progress)
        NSGraphicsContext.restoreGraphicsState()
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        var visible = 0
        for index in stride(from: 3, to: width * height * 4, by: 4) where bytes[index] > 0 { visible += 1 }
        return (NSBitmapImageRep(cgImage: context.makeImage()!), visible)
    }

    /// Pumps the main run loop from synchronous code (not an async context), so
    /// the real ink Timer has a chance to fire without blocking concurrency.
    @MainActor
    static func pumpRunLoop(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            _ = CFRunLoopRunInMode(.defaultMode, 0.02, false)
        }
        return condition()
    }

    @MainActor
    static func main() async throws {
        _ = NSApplication.shared
        let metadata: [String: Any] = [
            "image_size": [800, 450], "active_display": "42",
            "displays": [
                ["id": "42", "picture": [2, 3, 702, 403], "bounds": [-1400, -140, 0, 660]],
                ["id": "19", "picture": [704, 2, 800, 67], "bounds": [0, 0, 800, 600]]
            ]
        ]
        let surface = try InkSurface(display: 42, metadata: metadata)
        precondition(surface.picture == CGRect(x: 2, y: 3, width: 700, height: 400))
        precondition(surface.bounds == CGRect(x: -1400, y: -140, width: 1400, height: 800))
        for id: CGDirectDisplayID in [19, 20] {
            precondition((try? InkSurface(display: id, metadata: metadata)) == nil)
        }
        for key in ["active_display", "displays", "image_size"] {
            var missing = metadata
            missing.removeValue(forKey: key)
            precondition((try? InkSurface(display: 42, metadata: missing)) == nil)
        }
        func draw(_ command: String) throws -> InkDrawing {
            try InkDrawing(command, picture: surface.picture)
        }
        let circle = try draw("circle 102,53,20 #22AA44 fill #0000ff80 width 3.5 id focus")
        guard case let .circle(center, radius) = circle.shape else { fatalError() }
        precondition(center == CGPoint(x: 100, y: 50) && radius == 20)
        precondition(circle.name == "focus" && circle.width == 3.5)
        precondition(abs(circle.fill!.alphaComponent - 128.0 / 255) < 0.001)
        let line = try draw("line 2,3, 701,402 stroke blue width 1")
        guard case let .line(points) = line.shape else { fatalError() }
        precondition(points == [.zero, CGPoint(x: 699, y: 399)])
        let path = try draw("polyline 2,3 80,100 701,400 orange stroke cyan width 5 id path")
        guard case let .line(polyline) = path.shape else { fatalError() }
        precondition(polyline.count == 3 && path.name == "path")
        let rect = try draw("rect 100,100,200,150 red fill yellow stroke white width 2")
        guard case let .rect(box) = rect.shape else { fatalError() }
        precondition(box == CGRect(x: 98, y: 97, width: 100, height: 50))
        let arc = try draw("arc 102,103,55,-90,120 #ffffff")
        guard case let .arc(_, r, start, end) = arc.shape else { fatalError() }
        precondition(r == 55 && start == -90 && end == 120)
        let platter = try draw("platter 52,63,252,103 tint #11111188 radius 7 id background")
        precondition(platter.radius == 7 && platter.fill != nil)
        let label = try draw("label 102,53 white font \"Helvetica Neue\" style title emphasized id note : 注意: 这里")
        guard case let .label(origin, text) = label.shape else { fatalError() }
        precondition(origin == center && text == "注意: 这里" && label.fontName == "Helvetica Neue")
        precondition(label.emphasized && label.name == "note" && label.fontSize == 28)
        let postScript = try draw("label 8,8 font \"HelveticaNeue-Bold\" : Test")
        precondition(postScript.fontName == "HelveticaNeue-Bold")

        // MARK: deterministic progressive-growth math
        // 0 -> start, 0.5 -> half the arc length, 1 -> end.
        let growthPath = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 100)]
        precondition(InkGeometry.length(of: growthPath) == 200)
        let trim0 = InkGeometry.trim(growthPath, progress: 0)
        precondition(trim0.points == [.zero] && trim0.tip == .zero && trim0.totalLength == 200)
        let trimQuarter = InkGeometry.trim(growthPath, progress: 0.25)
        precondition(trimQuarter.tip == CGPoint(x: 50, y: 0) && trimQuarter.fraction == 0.25)
        let trimHalf = InkGeometry.trim(growthPath, progress: 0.5)
        precondition(trimHalf.tip == CGPoint(x: 100, y: 0) && trimHalf.points.last == trimHalf.tip)
        let trimThreeQuarters = InkGeometry.trim(growthPath, progress: 0.75)
        precondition(trimThreeQuarters.tip == CGPoint(x: 100, y: 50))
        let trimFull = InkGeometry.trim(growthPath, progress: 1)
        precondition(trimFull.tip == CGPoint(x: 100, y: 100) && trimFull.points == growthPath)
        precondition(InkGeometry.trim(growthPath, progress: -3).fraction == 0)
        precondition(InkGeometry.trim(growthPath, progress: 7).fraction == 1)
        // A bent path trims by real arc length, not by vertex count.
        let bend = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 300)]
        precondition(InkGeometry.trim(bend, progress: 0.5).tip == CGPoint(x: 100, y: 100))

        // Eased timing uses an absolute clock and reaches 0 / 0.5 / 1 on time.
        let timing = InkAnimationTiming(start: 10, duration: 0.4)
        precondition(timing.progress(at: 9) == 0)
        precondition(timing.progress(at: 10) == 0)
        precondition(abs(timing.progress(at: 10.2) - 0.5) < 1e-9)
        precondition(timing.progress(at: 10.4) == 1 && timing.isFinished(at: 10.4))
        precondition(!timing.isFinished(at: 10.39) && timing.progress(at: 12) == 1)
        precondition(InkMotion.strokeDuration(forLength: 10) < InkMotion.strokeDuration(forLength: 500))
        precondition(InkMotion.duration(for: circle) > 0.2 && InkMotion.duration(for: label) > 0.2)

        // Pressure envelope: light touch-down, full pressure mid-stroke, light lift.
        let pressureStart = InkPressure.value(at: 0)
        let pressureMid = InkPressure.value(at: 0.5)
        let pressureEnd = InkPressure.value(at: 1)
        precondition(pressureStart < pressureMid && pressureEnd < pressureMid)
        precondition(abs(pressureStart - InkPressure.minimum) < 1e-9 && abs(pressureMid - 1) < 1e-9)
        precondition(abs(InkPressure.width(base: 4, at: 0.5) - 4) < 1e-9)
        precondition(InkPressure.width(base: 4, at: 0) < InkPressure.width(base: 4, at: 0.3))
        precondition(InkPressure.width(base: 4, at: 0.3) < InkPressure.width(base: 4, at: 0.5))

        // Rendered strokes use per-segment tapered widths.
        let taperLine = try draw("line 50,200, 650,200 red width 10")
        let taperCenter = InkGeometry.centerline(for: taperLine.shape)!
        let taper = InkGeometry.pressureSegments(for: InkGeometry.trim(taperCenter, progress: 1), baseWidth: 10)
        precondition(taper.count > 8)
        precondition(taper.first!.width < taper[taper.count / 2].width)
        precondition(Set(taper.map(\.width)).count > 3)

        // Circles and arcs map to closed/swept centerlines of the right length.
        let circleCenter = InkGeometry.centerline(for: circle.shape)!
        precondition(circleCenter.first == circleCenter.last)
        precondition(abs(InkGeometry.length(of: circleCenter) - CGFloat(2 * Double.pi * 20)) < 1)
        precondition(InkGeometry.trim(circleCenter, progress: 0.5).points.count > 2)
        let arcCenter = InkGeometry.centerline(for: arc.shape)!
        precondition(abs(arcCenter.first!.x - 100) < 0.001 && abs(arcCenter.first!.y - 45) < 0.001)
        precondition(abs(InkGeometry.arcSweep(startAngle: -90, endAngle: 120) - 210) < 1e-9)

        // Window anchor translation converts screen points to picture pixels.
        let anchorDisplay = CGRect(x: -1400, y: -140, width: 1400, height: 800)
        let anchorPicture = CGRect(x: 2, y: 3, width: 700, height: 400)
        let initialWindow = CGRect(x: -1000, y: 40, width: 500, height: 300)
        let movedWindow = initialWindow.offsetBy(dx: 30, dy: -40)
        let translation = InkAnchorMath.translation(initial: initialWindow, current: movedWindow,
                                                    display: anchorDisplay, picture: anchorPicture)
        precondition(translation == CGPoint(x: 15, y: -20))
        let anchor = InkWindowAnchor(window: AXUIElementCreateApplication(getpid()),
                                     windowFrame: initialWindow, display: anchorDisplay, picture: anchorPicture)
        precondition(anchor.translation(for: movedWindow) == CGPoint(x: 15, y: -20))
        precondition(CGPoint(x: 10, y: 10).applying(anchor.transform(for: movedWindow)) == CGPoint(x: 25, y: -10))
        let scaledTransform = InkAnchorMath.transform(initial: initialWindow,
                                                      current: CGRect(x: -1000, y: 40, width: 1000, height: 600),
                                                      display: anchorDisplay, picture: anchorPicture,
                                                      scales: true)
        precondition(CGPoint(x: 100, y: 100).applying(scaledTransform) == CGPoint(x: 0, y: 110))
        // Resizing does not scale unless explicitly requested.
        let translatedOnly = InkAnchorMath.transform(initial: initialWindow,
                                                      current: CGRect(x: -1000, y: 40, width: 1000, height: 600),
                                                      display: anchorDisplay, picture: anchorPicture,
                                                      scales: false)
        precondition(CGPoint(x: 100, y: 100).applying(translatedOnly) == CGPoint(x: 100, y: 100))

        let pixels = render(circle)
        let middle = pixels.colorAt(x: 100, y: 50)!
        precondition(middle.blueComponent > 0.99 && abs(middle.alphaComponent - 0.5) < 0.01)
        precondition(pixels.colorAt(x: 100, y: 350)!.alphaComponent == 0)
        for drawing in [line, path, rect, arc, label] { _ = render(drawing) }

        // Progressive rendering: blank at progress 0, partial at 0.5, complete at 1.
        let growth = try draw("line 50,200, 650,200 #22AA44 width 10")
        let atZero = renderProgress(growth, progress: 0)
        let atHalf = renderProgress(growth, progress: 0.5)
        let atOne = renderProgress(growth, progress: 1)
        precondition(atZero.visible == 0)
        precondition(atHalf.visible > 0 && atHalf.visible < atOne.visible)
        precondition(atHalf.image.colorAt(x: 100, y: 200)!.alphaComponent > 0)
        precondition(atHalf.image.colorAt(x: 620, y: 200)!.alphaComponent == 0)
        precondition(atOne.image.colorAt(x: 620, y: 200)!.alphaComponent > 0)
        let labelAtZero = renderProgress(label, progress: 0)
        let labelAtHalf = renderProgress(label, progress: 0.5)
        let labelAtOne = renderProgress(label, progress: 1)
        precondition(labelAtZero.visible == 0 && labelAtHalf.visible > 0 && labelAtHalf.visible < labelAtOne.visible)
        let circleAtHalf = renderProgress(circle, progress: 0.5)
        precondition(circleAtHalf.image.colorAt(x: 100, y: 50)!.alphaComponent < 0.49)
        precondition(pixels.colorAt(x: 100, y: 50)!.alphaComponent > 0.49)

        let canvas = InkCanvas(frame: CGRect(origin: .zero, size: surface.bounds.size))
        canvas.bounds = CGRect(origin: .zero, size: surface.picture.size)
        for drawing in [circle, line, platter, label] { canvas.append(drawing) }
        precondition(canvas.subviews.count == 3 && canvas.isFlipped)
        let glass = canvas.subviews[1]
        precondition(glass.frame == CGRect(x: 50, y: 60, width: 200, height: 40))
        if #available(macOS 26.0, *) {
            let native = glass as! NSGlassEffectView
            precondition(native.tintColor == platter.fill && native.cornerRadius == 7)
        } else {
            precondition(glass is InkMaterialPlatter && glass.layer?.cornerRadius == 7)
        }
        precondition(glass.alphaValue == 0)
        canvas.advanceAnimations(to: ProcessInfo.processInfo.systemUptime + 10)
        precondition(glass.alphaValue == 1)
        precondition(canvas.convert(glass.frame, to: nil).size == CGSize(width: 400, height: 80))

        // Exercise the fallback even on systems with native Liquid Glass.
        let material = InkMaterialPlatter(frame: glass.frame, tint: platter.fill)
        precondition(material.material == .popover && material.blendingMode == .behindWindow)
        precondition(material.state == .active && material.layer?.masksToBounds == true)
        precondition(material.subviews.last?.layer?.backgroundColor == platter.fill?.cgColor)
        material.setFrameSize(CGSize(width: 300, height: 60))
        precondition(material.subviews.last?.frame == material.bounds)

        // Each append starts its own timed animation; a deterministic step and
        // the real run-loop timer both finish it and stop the timer.
        let timerCanvas = InkCanvas(frame: CGRect(origin: .zero, size: surface.bounds.size))
        timerCanvas.bounds = CGRect(origin: .zero, size: surface.picture.size)
        var timerFinished: [UInt64] = []
        timerCanvas.onPlaybackFinished = { timerFinished.append($0) }
        let quick = try draw("line 20,20, 60,20 red width 2")
        timerCanvas.append(quick, playbackID: 7)
        precondition(timerCanvas.isAnimating && timerCanvas.animationTimerScheduled && timerCanvas.subviews.count == 1)
        timerCanvas.advanceAnimations(to: ProcessInfo.processInfo.systemUptime + 0.01)
        precondition(timerCanvas.isAnimating && timerFinished.isEmpty)
        timerCanvas.advanceAnimations(to: ProcessInfo.processInfo.systemUptime + 10)
        precondition(!timerCanvas.isAnimating && timerFinished == [7])
        precondition(!timerCanvas.animationTimerScheduled)

        let live = InkCanvas(frame: CGRect(origin: .zero, size: surface.bounds.size))
        live.bounds = CGRect(origin: .zero, size: surface.picture.size)
        var liveFinished: [UInt64] = []
        live.onPlaybackFinished = { liveFinished.append($0) }
        live.append(quick, playbackID: 9)
        precondition(live.isAnimating)
        precondition(pumpRunLoop(until: { !live.isAnimating }, timeout: 3), "timer did not finish the ink animation")
        precondition(liveFinished == [9])
        precondition(!live.animationTimerScheduled, "timer must stop once all ink settles")

        // Applying a moved AX frame translates anchored ink and glass in picture space.
        let anchored = InkCanvas(frame: CGRect(origin: .zero, size: surface.bounds.size))
        anchored.bounds = CGRect(origin: .zero, size: surface.picture.size)
        anchored.append(try draw("circle 150,115,20 blue width 3"), anchor: anchor, playbackID: 3)
        anchored.append(try draw("platter 100,100,300,140 tint #11111188 radius 7"), anchor: anchor, playbackID: 4)
        precondition(anchored.applyAnchorFrame(movedWindow, for: anchor))
        precondition(anchored.vectorAnchorTransforms == [CGAffineTransform(translationX: 15, y: -20)])
        let anchoredGlass = anchored.subviews[1]
        precondition(anchoredGlass.frame == CGRect(x: 113, y: 77, width: 200, height: 40))
        anchored.cancelAll()
        precondition(!anchored.isAnimating && !anchored.animationTimerScheduled)

        for invalid in ["", "label 100,100", "label 100,100 : ", "label 100,100 size 0 : bad",
                        "label 100,100 style caption size 10 : bad", "label 100,100 font \"bad : bad",
                        "label 100,100 font \"NoSuchFont-SkydiveLocal-Test\" : bad",
                        "circle 702,50,20", "circle 2,403,20", "circle 1,80,20", "circle 2,2,20",
                        "circle nan,50,2", "circle 100,53,0", "line 0,0,500,500", "line 2,3,8,7 width -1",
                        "rect 2,3,2,5", "rect 2,40,5,36", "platter 2,3,6,7 tint #123",
                        "polyline 2,3", "polyline 2,3 3,4 800,10", "arc 4,5,0,1,90",
                        "click 100,100", "rect 2,3,4,5\nline 6,7,8,9", "circle 30,40,1 id a id b"] {
            precondition((try? draw(invalid)) == nil, invalid)
        }
        // Awaitable playback: completion path and task-cancellation path.
        let playback = InkPlayback(id: 1)
        let waiter = Task { await playback.wait() }
        try? await Task.sleep(nanoseconds: 30_000_000)
        precondition(!playback.isFinished)
        playback.completeOne()
        let completed = await waiter.value
        precondition(completed && playback.isFinished && !playback.wasCancelled)
        let alreadyFinished = await playback.wait()
        precondition(alreadyFinished)

        let cancelledPlayback = InkPlayback(id: 2)
        let cancelledWaiter = Task { await cancelledPlayback.wait() }
        try? await Task.sleep(nanoseconds: 30_000_000)
        cancelledWaiter.cancel()
        let cancelledResult = await cancelledWaiter.value
        precondition(!cancelledResult && cancelledPlayback.isFinished && cancelledPlayback.wasCancelled)

        print("PASS: seven ink primitives, pixel projection, progressive pressure trim, timing, anchor offset, glass and material layering, display fences, awaitable playback and malformed commands")
    }
}
