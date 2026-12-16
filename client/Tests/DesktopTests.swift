import AppKit

// No capture, permission prompts, AX queries or input events. Build with:
//   Swift sources: Action.swift Displays.swift Desktop.swift Capture.swift Accessibility.swift InputExecutor.swift
//   Swift test:    client/Tests/DesktopTests.swift
@main
struct DesktopTests {
    static let mainBounds = CGRect(x: -1024, y: -90, width: 1024, height: 640)
    static let single = DisplayLayout(active: 20, bounds: [20: mainBounds])!
    static let bounds: [CGDirectDisplayID: CGRect] = [
        20: mainBounds, 31: CGRect(x: 0, y: 0, width: 1920, height: 1080),
        45: CGRect(x: 1920, y: -200, width: 1080, height: 1920),
    ]

    static func image(_ rect: CGRect = .zero, color: CGColor = CGColor(gray: 1, alpha: 1)) -> CGImage {
        let context = CGContext(data: nil, width: 512, height: 320, bitsPerComponent: 8, bytesPerRow: 512 * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: 512, height: 320))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(rect)
        return context.makeImage()!
    }

    static func frame(_ rect: CGRect, generation: Int = 1, pid: pid_t = 10,
                      layout: DisplayLayout = single, secondary: CGImage = image()) -> DesktopFrame {
        let composite = layout.composite([20: image(rect), 31: secondary, 45: image()])!
        let jpeg = NSBitmapImageRep(cgImage: composite).representation(using: .jpeg, properties: [:])!
        return DesktopFrame(data: jpeg, capturedAt: 0, generation: generation,
                            layout: layout, frontmost: pid, focus: nil, window: nil)
    }

    static func click(_ coordinate: Int) -> AgentAction {
        AgentAction(type: "click", x: coordinate, y: coordinate)
    }

    static func decode(_ json: String) -> AgentAction {
        do { return try JSONDecoder().decode(AgentAction.self, from: Data(json.utf8)) }
        catch { preconditionFailure("decode failed: \(json) \(error)") }
    }

    static func line(_ role: String, _ label: String, _ cx: Int, _ cy: Int, depth: Int = 0,
                     focused: Bool = false, secure: Bool = false, value: String? = nil) -> InspectionLine {
        InspectionLine(role: role, label: label, cx: cx, cy: cy, focused: focused,
                       secure: secure, value: value, depth: depth)
    }

    static func displays() {
        let layout = DisplayLayout(active: 20, bounds: bounds)!
        let portrait = DisplayLayout(active: 45, bounds: bounds)!
        precondition(DisplayLayout(active: 99, bounds: bounds) == nil)
        precondition(single.tiles.count == 1 && single.active.picture.origin == .zero)
        for view in [single, layout, portrait] {
            for n in [view.size.width, view.size.height] {
                precondition(n <= 1024 && Int(n).isMultiple(of: 2))
            }
            for tile in view.tiles.dropFirst() {
                precondition(tile.picture.minX > view.active.picture.maxX)
                precondition(CGRect(origin: .zero, size: view.size).contains(tile.picture))
            }
        }
        let odd = DisplayLayout.streamSize(CGRect(x: 0, y: 0, width: 861, height: 801))
        precondition(odd == CGSize(width: 860, height: 800))
        let blue = image(color: CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        let green = image(color: CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        let images: [CGDirectDisplayID: CGImage] = [20: image(), 31: blue, 45: green]
        let composite = layout.composite(images)!
        func sample(_ x: CGFloat, _ y: CGFloat, in image: CGImage = composite) -> NSColor {
            let patch = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))!
            return NSBitmapImageRep(cgImage: patch).colorAt(x: 0, y: 0)!.usingColorSpace(.deviceRGB)!
        }
        precondition(sample(1, 1).redComponent > 0.8 && sample(1, 1).greenComponent < 0.3)
        let top = layout.tiles[1].picture, bottom = layout.tiles[2].picture
        precondition(sample(top.midX, top.midY).blueComponent > 0.9)
        precondition(sample(bottom.midX, bottom.midY).greenComponent > 0.9)
        let stale = layout.composite(images, stale: [31])!
        let muted = sample(top.midX, top.midY, in: stale)
        precondition(abs(muted.blueComponent - muted.redComponent) < 0.01)
        precondition(layout.composite(images, stale: [20]) == nil)
        var blank = frame(.zero, layout: layout)
        blank.modifiers = Desktop.modifiers([.command, .shift, .numericPad])
        blank.cursor = CGPoint(x: -0.25, y: -89.9)
        let metadata = blank.metadata
        precondition(JSONSerialization.isValidJSONObject(metadata))
        precondition(metadata["active_display"] as? String == "20")
        precondition(metadata["generation"] as? Int == 1)
        precondition(metadata["image_size"] as? [Int] == [composite.width, composite.height])
        precondition(metadata["monotonic_s"] as? Double == 0)
        // v2: metadata modifiers use the SHORT vocabulary (cmd/shift/opt/ctrl/fn).
        precondition(metadata["modifiers"] as? [String] == ["cmd", "shift"])
        precondition(metadata["cursor"] as? [Int] == [-1, -90])
        let tiles = metadata["displays"] as! [[String: Any]]
        precondition(tiles[0]["bounds"] as? [Int] == [-1024, -90, 0, 550])
        precondition(tiles[0]["picture"] as? [Int] == [4, 4, 820, 514])
        blank.cursor = CGPoint(x: 3000, y: 100)
        precondition(blank.metadata["cursor"] == nil)
        blank.cursor = CGPoint(x: 2999, y: 100)
        precondition(blank.metadata["cursor"] as? [Int] == [2999, 100])
        var mainOnly = frame(.zero)
        mainOnly.cursor = blank.cursor
        precondition(mainOnly.metadata["cursor"] == nil)
        let target = blank.position(click(1000))!
        precondition(target == CGPoint(x: -1, y: 549))
        let changed = frame(CGRect(x: 480, y: 0, width: 32, height: 32), layout: layout)
        precondition(!blank.matches(changed, at: target))
        precondition(blank.matches(frame(.zero, layout: layout, secondary: blue), at: target))
        precondition(!blank.matches(frame(.zero, layout: portrait), at: target))
        precondition(!blank.matches(frame(.zero, generation: 3, layout: layout), at: target))
        precondition(!blank.includesFocus(bounds[31]))

        // v2 short modifier mapping and CGEventFlags round trip.
        precondition(Desktop.modifiers([.command, .shift, .numericPad]) == ["cmd", "shift"])
        precondition(Desktop.modifiers([.option, .control, .function]) == ["opt", "ctrl", "fn"])
        precondition(Desktop.modifiers([.capsLock]) == [])
        let cmdShift = Desktop.flags(["cmd", "shift"])
        precondition(cmdShift.contains(.maskCommand) && cmdShift.contains(.maskShift))
        precondition(!cmdShift.contains(.maskAlternate))
        precondition(Desktop.flags(["opt"]).contains(.maskAlternate))
        precondition(Desktop.flags(["ctrl"]).contains(.maskControl))
        precondition(Desktop.flags(["fn"]).contains(.maskSecondaryFn))
        precondition(Desktop.flags([]).isEmpty)
    }

    static func actions() {
        // click_ex decode + valid + point.
        let clickEx = decode(#"{"type":"click_ex","x":250,"y":500,"button":"right","count":2,"modifiers":["cmd","shift"]}"#)
        precondition(clickEx.valid && clickEx.button == "right" && clickEx.count == 2)
        precondition(clickEx.modifiers == ["cmd", "shift"])
        precondition(clickEx.point(width: 1001, height: 1001) == CGPoint(x: 250, y: 500))
        precondition(clickEx.needsAccessibility)
        precondition(clickEx.label == "右键双击标记处 · cmd+shift")
        for bad in [
            #"{"type":"click_ex","x":1,"y":2,"button":"center","count":1,"modifiers":[]}"#,
            #"{"type":"click_ex","x":1,"y":2,"button":"left","count":3,"modifiers":[]}"#,
            #"{"type":"click_ex","x":1,"y":2,"button":"left","count":1,"modifiers":["command"]}"#,
            #"{"type":"click_ex","x":1,"y":2,"button":"left","count":1,"modifiers":["cmd","shift","opt","ctrl","fn"]}"#,
            #"{"type":"click_ex","x":1,"y":2,"button":"left","count":1,"modifiers":["cmd","cmd"]}"#,
            #"{"type":"click_ex","x":1,"y":2,"button":"left","count":1}"#,
        ] { precondition(!decode(bad).valid, bad) }

        // drag decode + both endpoints.
        let drag = decode(#"{"type":"drag","x1":0,"y1":0,"x2":1000,"y2":1000,"button":"left","modifiers":["opt"]}"#)
        precondition(drag.valid)
        let path = drag.dragPoints(width: 1001, height: 1001)!
        precondition(path.start == .zero && path.end == CGPoint(x: 1000, y: 1000))
        precondition(drag.point(width: 1001, height: 1001) == nil)
        precondition(drag.label == "拖动到目标位置 · opt")
        precondition(!decode(#"{"type":"drag","x1":0,"y1":0,"x2":1,"y2":1,"button":"left"}"#).valid)
        precondition(!decode(#"{"type":"drag","x1":0,"y1":0,"x2":1001,"y2":1,"button":"left","modifiers":[]}"#).valid)
        precondition(!decode(#"{"type":"drag","x1":0,"y1":0,"x2":1,"y2":1,"button":"left","modifiers":["command"]}"#).valid)

        // scroll: x,y anchor + dy/dx (positive down/right).
        let scroll = decode(#"{"type":"scroll","x":500,"y":500,"dy":120,"dx":-40}"#)
        precondition(scroll.valid && scroll.dy == 120 && scroll.dx == -40)
        precondition(scroll.point(width: 1001, height: 1001) == CGPoint(x: 500, y: 500))
        precondition(scroll.label == "滚动 dy=120 dx=-40")
        precondition(!decode(#"{"type":"scroll","x":500,"y":500,"dy":1}"#).valid)
        precondition(!decode(#"{"type":"scroll","x":500,"y":500,"dy":1001,"dx":0}"#).valid)
        precondition(!decode(#"{"type":"scroll","x":-1,"y":500,"dy":1,"dx":0}"#).valid)

        // confirm: ms 200...10000, point = x,y.
        let confirm = decode(#"{"type":"confirm","x":100,"y":200,"ms":3000}"#)
        precondition(confirm.valid && confirm.ms == 3000)
        precondition(confirm.point(width: 1001, height: 1001) == CGPoint(x: 100, y: 200))
        precondition(confirm.needsAccessibility)
        precondition(confirm.label == "确认点击 · 3000 ms")
        precondition(!decode(#"{"type":"confirm","x":100,"y":200,"ms":199}"#).valid)
        precondition(!decode(#"{"type":"confirm","x":100,"y":200,"ms":10001}"#).valid)
        precondition(!decode(#"{"type":"confirm","x":100,"y":200}"#).valid)

        // hotkey/key (expanded key enum) and the short modifier vocabulary.
        let hotkey = decode(#"{"type":"hotkey","key":"c","modifiers":["cmd"]}"#)
        precondition(hotkey.valid && hotkey.label == "按下 cmd+c")
        precondition(!decode(#"{"type":"hotkey","key":"C","modifiers":["cmd"]}"#).valid)
        precondition(!decode(#"{"type":"hotkey","key":"c"}"#).valid)
        precondition(!decode(#"{"type":"hotkey","key":"c","modifiers":[]}"#).valid)
        precondition(!decode(#"{"type":"hotkey","key":"c","modifiers":["cmd","cmd"]}"#).valid)
        precondition(!decode(#"{"type":"hotkey","key":"c","modifiers":["command"]}"#).valid)
        for key in ["Enter", "Tab", "Escape", "Backspace", "Delete", "Space", "Up", "Down", "Left", "Right",
                    "Home", "End", "PageUp", "PageDown", "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8",
                    "F9", "F10", "F11", "F12", "a", "z", "0", "9", "-", "=", "[", "]", ";", "'",
                    ",", ".", "/", "\\", "`"] {
            let action = decode("{\"type\":\"key\",\"key\":\"\(key == "\\" ? "\\\\" : key)\"}")
            precondition(action.valid, key)
        }
        precondition(!decode(#"{"type":"key","key":"A"}"#).valid)
        precondition(!decode(#"{"type":"key","key":"F13"}"#).valid)
        precondition(decode(#"{"type":"hotkey","key":"F1","modifiers":["cmd"]}"#).valid)

        // wait / done are valid v2 shapes but do not need accessibility.
        precondition(decode(#"{"type":"wait","ms":0}"#).valid)
        precondition(decode(#"{"type":"wait","ms":5000}"#).valid)
        precondition(!decode(#"{"type":"wait","ms":5001}"#).valid)
        precondition(!decode(#"{"type":"wait","ms":-1}"#).valid)
        precondition(!decode(#"{"type":"wait"}"#).valid)
        let done = decode(#"{"type":"done","text":"已打开备忘录并保存"}"#)
        precondition(done.valid && !done.needsAccessibility && done.label == "完成任务")
        precondition(!decode(#"{"type":"done"}"#).valid)

        // open_app: one atomic NSWorkspace launch/activate, no accessibility needed.
        let openApp = decode(#"{"type":"open_app","name":"Safari"}"#)
        precondition(openApp.valid && openApp.name == "Safari" && openApp.label == "打开应用 Safari")
        precondition(!openApp.needsAccessibility)
        precondition(!decode(#"{"type":"open_app"}"#).valid)
        precondition(!decode(#"{"type":"open_app","name":""}"#).valid)
        precondition(!decode(#"{"type":"open_app","name":"   "}"#).valid)
        precondition(!decode("{\"type\":\"open_app\",\"name\":\"\(String(repeating: "x", count: 129))\"}").valid)
        let openAppJSON = try! JSONEncoder().encode(openApp)
        precondition(try! JSONDecoder().decode(AgentAction.self, from: openAppJSON) == openApp)

        // v2: seq is a short deterministic chain (2..4 whitelisted steps) run on one approval.
        let chain = decode(#"{"type":"seq","steps":[{"type":"click","x":1,"y":2},{"type":"type","text":"hi"},{"type":"key","key":"Enter"}]}"#)
        precondition(chain.valid && chain.needsAccessibility && chain.steps?.count == 3)
        precondition(chain.label.hasPrefix("连招: "))
        precondition(chain.point(width: 1001, height: 1001) == CGPoint(x: 1, y: 2))
        precondition(chain.approvalPreview == "1. 点击标记处  (1, 2)\n2. 输入 \"hi\"\n3. 按下 Enter")
        precondition(!decode(#"{"type":"seq","steps":[{"type":"click","x":1,"y":2}]}"#).valid)
        precondition(!decode(#"{"type":"seq","steps":[{"type":"click","x":1,"y":2},{"type":"confirm","x":1,"y":2,"ms":500}]}"#).valid)
        precondition(!decode(#"{"type":"seq","steps":[{"type":"click","x":1,"y":2},{"type":"click","x":1,"y":2},{"type":"click","x":1,"y":2},{"type":"click","x":1,"y":2},{"type":"click","x":1,"y":2}]}"#).valid)
        let chainJSON = try! JSONEncoder().encode(chain)
        precondition(try! JSONDecoder().decode(AgentAction.self, from: chainJSON) == chain)
        precondition(decode(#"{"type":"wait","ms":0}"#).label == "等待画面变化")
        precondition(decode(#"{"type":"wait","ms":100}"#).label == "等待 100 ms")

        // inspect: server-added depth, line_budget, mode are decoded.
        let inspect = decode(#"{"type":"inspect","bounds":[0,0,1000,1000],"depth":8,"line_budget":80,"mode":"diff"}"#)
        precondition(inspect.valid && inspect.depth == 8 && inspect.lineBudget == 80 && inspect.mode == "diff")
        precondition(decode(#"{"type":"inspect","bounds":[100,100,900,900]}"#).valid)
        precondition(!decode(#"{"type":"inspect","bounds":[0,0,0,1000]}"#).valid)
        precondition(!decode(#"{"type":"inspect","bounds":[0,0,1000]}"#).valid)
        precondition(!decode(#"{"type":"inspect","bounds":[-1,0,1000,1000]}"#).valid)
        precondition(!decode(#"{"type":"inspect","bounds":[0,0,1000,1000],"mode":"partial"}"#).valid)
        precondition(!decode(#"{"type":"inspect","bounds":[0,0,1000,1000],"line_budget":0}"#).valid)

        // peek / screenshot / ink / type / move / click stay intact.
        precondition(decode(#"{"type":"peek","target":"42"}"#).valid)
        precondition(!decode(#"{"type":"peek","target":"x"}"#).valid)
        precondition(decode(#"{"type":"screenshot"}"#).valid)
        precondition(decode(#"{"type":"ink","text":"circle 1,2,3"}"#).valid)
        precondition(decode(#"{"type":"move","x":1,"y":1}"#).point(width: 1001, height: 1001) == CGPoint(x: 1, y: 1))
        precondition(!decode(#"{"type":"bogus"}"#).valid)

        // Codable round trip keeps the new fields (including line_budget).
        let encoded = try! JSONEncoder().encode(inspect)
        let roundTrip = try! JSONDecoder().decode(AgentAction.self, from: encoded)
        precondition(roundTrip == inspect)

        // Desktop.keyCodes covers exactly the AgentAction key enum.
        precondition(Set(Desktop.keyCodes.keys) == AgentAction.keys)
        precondition(Desktop.keyCode(for: "Enter") == 36)
        precondition(Desktop.keyCode(for: "Tab") == 48)
        precondition(Desktop.keyCode(for: "Escape") == 53)
        precondition(Desktop.keyCode(for: "Backspace") == 51)
        precondition(Desktop.keyCode(for: "Delete") == 117)
        precondition(Desktop.keyCode(for: "Space") == 49)
        precondition(Desktop.keyCode(for: "Home") == 115)
        precondition(Desktop.keyCode(for: "End") == 119)
        precondition(Desktop.keyCode(for: "PageUp") == 116)
        precondition(Desktop.keyCode(for: "PageDown") == 121)
        precondition(Desktop.keyCode(for: "F1") == 122)
        precondition(Desktop.keyCode(for: "F2") == 120)
        precondition(Desktop.keyCode(for: "F5") == 96)
        precondition(Desktop.keyCode(for: "F12") == 111)
        precondition(Desktop.keyCode(for: "a") == 0)
        precondition(Desktop.keyCode(for: "0") == 29)
        precondition(Desktop.keyCode(for: "-") == 27)
        precondition(Desktop.keyCode(for: "A") == nil)

        // Mouse button event types and drag path interpolation.
        precondition(Desktop.mouseButton("left")?.down == .leftMouseDown)
        precondition(Desktop.mouseButton("right")?.dragged == .rightMouseDragged)
        precondition(Desktop.mouseButton("middle")?.up == .otherMouseUp)
        precondition(Desktop.mouseButton("center") == nil)
        let points = Desktop.dragPath(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 50), steps: 4)
        precondition(points == [CGPoint(x: 25, y: 12.5), CGPoint(x: 50, y: 25),
                                CGPoint(x: 75, y: 37.5), CGPoint(x: 100, y: 50)])
        precondition(Desktop.dragSteps(from: .zero, to: CGPoint(x: 0, y: 0)) == 3)
        precondition(Desktop.dragSteps(from: .zero, to: CGPoint(x: 500, y: 0)) == 30)

        // Timed click schedule: move lead -> down/up pairs. Single has clickState 1.
        let oneClick = Desktop.clickSchedule(count: 1)
        precondition(oneClick.map(\.phase) == [.move, .down, .up])
        precondition(oneClick.map(\.clickState) == [0, 1, 1])
        precondition(oneClick.map(\.pauseMilliseconds) == [Desktop.clickMoveLeadMilliseconds,
                                                           Desktop.clickHoldMilliseconds, 0])
        let twoClicks = Desktop.clickSchedule(count: 2)
        precondition(twoClicks.map(\.phase) == [.move, .down, .up, .down, .up])
        precondition(twoClicks.map(\.clickState) == [0, 1, 1, 2, 2])
        precondition(twoClicks.map(\.pauseMilliseconds) == [Desktop.clickMoveLeadMilliseconds,
                                                           Desktop.clickHoldMilliseconds,
                                                           Desktop.clickGapMilliseconds,
                                                           Desktop.clickHoldMilliseconds, 0])
        precondition(Desktop.clickSchedule(count: 0).isEmpty && Desktop.clickSchedule(count: 3).isEmpty)
        precondition((15...20).contains(Desktop.clickMoveLeadMilliseconds))
        precondition((25...40).contains(Desktop.clickHoldMilliseconds))
        precondition((40...60).contains(Desktop.clickGapMilliseconds))

        let a = "field A" as NSString, b = "field B" as NSString
        precondition(!Desktop.conflictingIdentities(nil, nil, nil))
        precondition(!Desktop.conflictingIdentities(nil, a, a))
        precondition(Desktop.conflictingIdentities(a, nil, b))
        precondition(Desktop.conflictingIdentities(a, b, a))
    }

    static func inspection() {
        let chinese = (0..<80).map {
            InspectionLine(role: "btn", label: String(repeating: "界", count: 70), cx: $0, cy: 10,
                           focused: false, secure: false, value: nil, depth: 1)
        }
        let packet = Inspection.packet(chinese, baseline: nil, truncated: false)
        precondition(packet.result.tree.utf8.count <= 16384 && packet.result.truncated)
        precondition(packet.result.tree == Inspection.fullTree(packet.baseline))
        let replacement = Inspection.packet(Array(chinese.suffix(40)), baseline: Array(chinese.prefix(40)),
                                            truncated: false)
        precondition(replacement.result.mode == "full" && !replacement.result.truncated)
        precondition(replacement.result.tree.utf8.count <= 16384)
        precondition(!Inspection.allowed(role: "AXTextField", subrole: "AXSecureTextField"))
        precondition(!Inspection.allowed(role: "AXPasswordField", subrole: nil))
        precondition(!Inspection.allowed(role: nil, subrole: nil))
        precondition(Inspection.allowed(role: "AXButton", subrole: nil))
        precondition(Inspection.isSecure(role: "AXTextField", subrole: "AXSecureTextField"))
        precondition(!Inspection.isSecure(role: "AXTextField", subrole: nil))
        precondition(Inspection.shortRole("AXButton") == "btn")
        precondition(Inspection.shortRole("AXStaticText") == "txt")
        precondition(Inspection.shortRole("AXTextField") == "field")
        precondition(Inspection.shortRole("AXWebArea") == "webarea")
        precondition(Inspection.shortRole("AXHeading") == "AXHeading") // fallback role
        precondition(Inspection.clean("  A\n\tB   C ", limit: 40) == "A B C")
        precondition(Inspection.escape(#"a"b\c"#) == #"a\"b\\c"#)

        // bounds -> global display-point filter rect.
        let display = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let picture = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        precondition(Inspection.filterRect([0, 0, 1000, 1000], display: display) == display)
        precondition(Inspection.filterRect([250, 500, 750, 1000], display: display)
            == CGRect(x: 250, y: 500, width: 500, height: 500))
        precondition(Inspection.filterRect([0, 0, 0, 1000], display: display) == nil)
        precondition(Inspection.filterRect([0, 0, 1001, 1000], display: display) == nil)
        precondition(Inspection.filterRect(nil, display: display) == display)
        let offset = CGRect(x: -100, y: 20, width: 200, height: 100)
        precondition(Inspection.filterRect([500, 500, 1000, 1000], display: offset)
            == CGRect(x: 0, y: 70, width: 100, height: 50))

        // center maps global display points into unified 0...1000 over the FULL canvas.
        let d = CGRect(x: -1024, y: -90, width: 1024, height: 640)
        let p = CGRect(x: 4, y: 4, width: 512, height: 320)
        let smallCanvas = CGSize(width: 512, height: 320)
        precondition(Inspection.pictureCenter(of: CGRect(x: -1024, y: -90, width: 20, height: 20),
                                             display: d, picture: p, canvas: smallCanvas) == (18, 28))
        precondition(Inspection.pictureCenter(of: CGRect(x: -1024, y: -90, width: 1024, height: 640),
                                             display: d, picture: p, canvas: smallCanvas) == (508, 513))

        // The full canvas can be wider than the active picture (thumbnail column):
        // include the picture's canvas offset and scale by the canvas size.
        let multi = DisplayLayout(active: 20, bounds: bounds)!
        precondition(multi.size == CGSize(width: 1024, height: 518))
        precondition(multi.active.picture == CGRect(x: 4, y: 4, width: 816, height: 510))
        precondition(Inspection.pictureCenter(of: CGRect(x: -1024, y: -90, width: 2, height: 2),
                                             display: mainBounds, picture: multi.active.picture,
                                             canvas: multi.size) == (5, 9))
        precondition(Inspection.pictureCenter(of: mainBounds, display: mainBounds,
                                             picture: multi.active.picture,
                                             canvas: multi.size) == (403, 501))
        let canvas = CGSize(width: 1000, height: 1000)

        let rect: (CGFloat, CGFloat, CGFloat, CGFloat) -> CGRect = { x, y, w, h in
            CGRect(x: x, y: y, width: w, height: h)
        }
        let save = InspectionNode(role: "AXButton", label: "Save", frame: rect(900, 100, 100, 60))
        let greeting = InspectionNode(role: "AXStaticText", label: "Hi\nThere", value: "Hello World",
                                      focused: true, frame: rect(0, 0, 200, 20))
        let search = InspectionNode(role: "AXTextField", label: "Search", value: "typed secret",
                                    frame: rect(300, 300, 200, 40))
        let secure = InspectionNode(role: "AXTextField", subrole: "AXSecureTextField", label: "Password",
                                    value: "hunter2", frame: rect(300, 400, 200, 40),
                                    children: [InspectionNode(role: "AXButton", label: "Reveal",
                                                              frame: rect(300, 400, 100, 30))])
        let group = InspectionNode(role: "AXGroup", frame: rect(0, 0, 1000, 1000),
                                   children: [save, greeting, search, secure])
        let window = InspectionNode(role: "AXWindow", label: "Main", frame: rect(0, 0, 1000, 1000),
                                    children: [group])

        let result = Inspection.render(root: window, filter: display, depth: 8, lineBudget: 80,
                                       display: display, picture: picture, canvas: canvas)
        precondition(!result.truncated)
        precondition(result.lines.map(\.text) == [
            #"window "Main" [501,501]"#,
            #"  group "" [501,501]"#,
            #"    btn "Save" [951,130]"#,
            #"    txt "Hi There" [100,10] focused value="Hello World""#,
            #"    field "Search" [400,320]"#,
            #"    field [secure] [400,420]"#,
        ])
        // Secure: no label/value/descendants leak.
        precondition(result.lines[5].secure && result.lines[5].label.isEmpty && result.lines[5].value == nil)
        let fullTree = Inspection.fullTree(result.lines)
        precondition(!fullTree.contains("Password") && !fullTree.contains("hunter2") && !fullTree.contains("Reveal"))
        // Editable fields never expose their value; non-editable ones do.
        precondition(result.lines[4].value == nil)
        precondition(result.lines[3].value == "Hello World")

        // Bounds filter: only intersecting subtree.
        let filtered = Inspection.render(root: window, filter: Inspection.filterRect([0, 0, 400, 250], display: display)!,
                                         depth: 8, lineBudget: 80, display: display, picture: picture, canvas: canvas)
        precondition(filtered.lines.map(\.text) == [
            #"window "Main" [501,501]"#,
            #"  group "" [501,501]"#,
            #"    txt "Hi There" [100,10] focused value="Hello World""#,
        ])

        // Depth budget: a node at max depth with children sets truncated.
        let chain = InspectionNode(role: "AXWindow", label: "W", frame: display, children: [
            InspectionNode(role: "AXGroup", frame: display, children: [
                InspectionNode(role: "AXButton", label: "Leaf", frame: rect(0, 0, 100, 100)),
            ]),
        ])
        let depthOne = Inspection.render(root: chain, filter: display, depth: 1, lineBudget: 80,
                                         display: display, picture: picture, canvas: canvas)
        precondition(depthOne.lines.count == 2 && depthOne.truncated)
        let depthTwo = Inspection.render(root: chain, filter: display, depth: 2, lineBudget: 80,
                                         display: display, picture: picture, canvas: canvas)
        precondition(depthTwo.lines.count == 3 && !depthTwo.truncated)
        precondition(depthTwo.lines[2].text == #"    btn "Leaf" [50,50]"#)

        // Line budget: stop exactly at the budget and flag truncation.
        let buttons = (0..<3).map { i in
            InspectionNode(role: "AXButton", label: "B\(i)", frame: rect(CGFloat(i * 10), 0, 5, 5))
        }
        let wide = InspectionNode(role: "AXWindow", label: "W", frame: display, children: buttons)
        let budgetTwo = Inspection.render(root: wide, filter: display, depth: 8, lineBudget: 2,
                                          display: display, picture: picture, canvas: canvas)
        precondition(budgetTwo.lines.count == 2 && budgetTwo.truncated)
        let budgetFour = Inspection.render(root: wide, filter: display, depth: 8, lineBudget: 4,
                                           display: display, picture: picture, canvas: canvas)
        precondition(budgetFour.lines.count == 4 && !budgetFour.truncated)
        let budgetThree = Inspection.render(root: wide, filter: display, depth: 8, lineBudget: 3,
                                            display: display, picture: picture, canvas: canvas)
        precondition(budgetThree.lines.count == 3 && budgetThree.truncated)

        // Values are single-line and truncated to 80 chars; labels collapse whitespace.
        let longValue = String(repeating: "v", count: 100)
        let longLabel = String(repeating: "L", count: 200)
        let longNode = InspectionNode(role: "AXStaticText", label: "A\nB\tC", value: longValue,
                                      frame: rect(10, 10, 10, 10))
        let longTree = InspectionNode(role: "AXWindow", label: longLabel, frame: display, children: [longNode])
        let longResult = Inspection.render(root: longTree, filter: display, depth: 4, lineBudget: 20,
                                           display: display, picture: picture, canvas: canvas)
        precondition(longResult.lines[0].label.count == Inspection.labelLimit)
        precondition(longResult.lines[1].label == "A B C")
        precondition(longResult.lines[1].value?.count == Inspection.valueLimit)
        precondition(!longResult.lines[1].text.contains("\n"))
    }

    static func diff() {
        let baseline = [
            line("window", "Main", 500, 500),
            line("btn", "Save", 80, 80, depth: 1),
            line("txt", "Hello", 240, 120, depth: 1),
        ]
        let current = [
            line("window", "Main", 500, 500),
            // 80 -> 84 is still center bucket 10; focus is not part of identity.
            line("btn", "Save", 84, 80, depth: 1, focused: true),
            line("link", "New", 500, 500, depth: 1),
        ]
        let output = Inspection.diff(baseline: baseline, current: current)
        precondition(output == [
            #" window "Main" [500,500]"#,
            #"   btn "Save" [84,80] focused"#,
            #"+  link "New" [500,500]"#,
            #"-  txt "Hello" [240,120]"#,
        ].joined(separator: "\n"))

        // Center bucket is 8 px: 80 and 87 match, 88 does not.
        precondition(line("btn", "X", 80, 80).identity == line("btn", "X", 87, 80).identity)
        precondition(line("btn", "X", 80, 80).identity != line("btn", "X", 88, 80).identity)
        precondition(line("btn", "X", 80, 80).identity != line("btn", "Y", 80, 80).identity)
        precondition(line("btn", "X", 80, 80).identity != line("txt", "X", 80, 80).identity)

        // Value-only change keeps identity (unchanged prefix), showing new text.
        let valued = Inspection.diff(baseline: [line("txt", "A", 10, 10, value: "old")],
                                     current: [line("txt", "A", 10, 10, value: "new")])
        precondition(valued == " txt \"A\" [10,10] value=\"new\"")

        // Duplicate identities are consumed as a multiset.
        let dupBaseline = [line("btn", "X", 80, 80), line("btn", "X", 80, 80)]
        let dupCurrent = [line("btn", "X", 80, 80), line("btn", "X", 80, 80), line("btn", "X", 80, 80)]
        let dupOutput = Inspection.diff(baseline: dupBaseline, current: dupCurrent)
        let dupLines = dupOutput.components(separatedBy: "\n")
        precondition(dupLines.count == 3)
        precondition(dupLines[0].hasPrefix(" ") && dupLines[1].hasPrefix(" ") && dupLines[2].hasPrefix("+"))
        let removed = Inspection.diff(baseline: dupBaseline, current: [line("btn", "X", 80, 80)])
        let removedLines = removed.components(separatedBy: "\n")
        precondition(removedLines.count == 2 && removedLines[0].hasPrefix(" ") && removedLines[1].hasPrefix("-"))

        // Removed baseline lines are appended in baseline order after current lines.
        let order = Inspection.diff(baseline: [line("a", "1", 0, 0), line("b", "2", 0, 0)],
                                     current: [line("c", "3", 0, 0)])
        precondition(order == "+c \"3\" [0,0]\n-a \"1\" [0,0]\n-b \"2\" [0,0]")
    }

    static func ntp() {
        precondition(NTPClock.milliseconds(since1970: 0) == 2_208_988_800_000)
        precondition(NTPClock.now(Date(timeIntervalSince1970: 1.5)) == 2_208_988_801_500)
        precondition(NTPClock.now(Date(timeIntervalSince1970: 0.001)) == 2_208_988_800_001)
    }

    @MainActor static func keyboard() async throws {
        func type(_ text: String) -> AgentAction {
            AgentAction(type: "type", text: text)
        }
        let text = "A中e\u{301}"
        var checks = 0
        var sent = [String]()
        try await Desktop.sendKeys(type(text), check: { checks += 1 }) { code, value, flags, down in
            precondition(code == 0 && flags.isEmpty)
            if down {
                precondition(checks == sent.count + 1)
                sent.append(value!)
            }
        }
        precondition(checks == 3 && sent == ["A", "中", "e\u{301}"])

        // v2: newline/tab inside `type` become Return/Tab key events (search submission).
        let multiline = type("freefall\nmore\tz")
        var keys: [(CGKeyCode, String?)] = []
        try await Desktop.sendKeys(multiline, check: {}) { code, value, _, down in
            if down { keys.append((code, value)) }
        }
        precondition(keys.count == 15)
        precondition(keys[8].0 == 36 && keys[8].1 == nil)
        precondition(keys[13].0 == 48 && keys[13].1 == nil)
        precondition(keys[14].1 == "z")
        let crlf = type("a\r\nb")
        var crlfKeys: [CGKeyCode] = []
        try await Desktop.sendKeys(crlf, check: {}) { code, _, _, down in
            if down { crlfKeys.append(code) }
        }
        precondition(crlfKeys == [0, 36, 0])

        let enter = AgentAction(type: "key", key: "Enter")
        try await Desktop.sendKeys(enter, check: { checks += 1 }) { code, value, flags, _ in
            precondition(code == 36 && value == nil && checks == 4 && flags.isEmpty)
        }
        // v2: expanded key names use the native virtual keycodes.
        let delete = AgentAction(type: "key", key: "Delete")
        try await Desktop.sendKeys(delete, check: { checks += 1 }) { code, value, flags, _ in
            precondition(code == 117 && value == nil && flags.isEmpty)
        }
        let pageDown = AgentAction(type: "key", key: "PageDown")
        try await Desktop.sendKeys(pageDown, check: {}) { code, value, _, _ in
            precondition(code == 121 && value == nil)
        }
        // v2: hotkey carries CGEventFlags for the chord.
        let hotkey = AgentAction(type: "hotkey", key: "c", modifiers: ["cmd", "shift"])
        try await Desktop.sendKeys(hotkey, check: {}) { code, value, flags, _ in
            precondition(code == 8 && value == nil)
            precondition(flags.contains(.maskCommand) && flags.contains(.maskShift))
            precondition(!flags.contains(.maskAlternate) && !flags.contains(.maskControl))
        }
        // System chords (cmd/ctrl) use the HID tap so WindowServer sees them;
        // plain keys, opt/shift chords and text stay process-directed.
        precondition(Desktop.usesSystemKeyboardTap(hotkey))
        precondition(Desktop.usesSystemKeyboardTap(AgentAction(type: "hotkey", key: "space", modifiers: ["cmd"])))
        precondition(Desktop.usesSystemKeyboardTap(AgentAction(type: "hotkey", key: "Tab", modifiers: ["cmd"])))
        precondition(Desktop.usesSystemKeyboardTap(AgentAction(type: "hotkey", key: "Left", modifiers: ["ctrl"])))
        precondition(!Desktop.usesSystemKeyboardTap(AgentAction(type: "hotkey", key: "space", modifiers: ["opt"])))
        precondition(!Desktop.usesSystemKeyboardTap(enter))
        precondition(!Desktop.usesSystemKeyboardTap(type("x")))
        // key/hotkey hold down for 20 ms; text typing keeps its fast burst.
        precondition(Desktop.keyHoldMilliseconds == 20)
        precondition(Desktop.keyHold(for: enter) == Desktop.keyHoldMilliseconds)
        precondition(Desktop.keyHold(for: hotkey) == Desktop.keyHoldMilliseconds)
        precondition(Desktop.keyHold(for: type("x")) == 0)
        // System chords send real modifier key events and release them in
        // reverse: flags-only cghid chords leave WindowServer's Cmd latched.
        precondition(Desktop.modifierKeyCode("cmd") == 55 && Desktop.modifierKeyCode("shift") == 56)
        precondition(Desktop.modifierKeyCode("opt") == 58 && Desktop.modifierKeyCode("ctrl") == 59)
        precondition(Desktop.modifierKeyCode("fn") == 63)
        let spotlight = Desktop.chordSchedule(keyCode: Desktop.keyCode(for: "Space")!, modifiers: ["cmd"])
        precondition(spotlight.down.map { $0.keyCode } == [55, 49])
        precondition(spotlight.down.map { $0.flags.rawValue } == [CGEventFlags.maskCommand.rawValue,
                                                                  CGEventFlags.maskCommand.rawValue])
        precondition(spotlight.up.map { $0.keyCode } == [49, 55])
        precondition(spotlight.up.map { $0.flags.rawValue } == [CGEventFlags.maskCommand.rawValue, 0])
        let ctrlShift = CGEventFlags.maskControl.union(.maskShift)
        let mission = Desktop.chordSchedule(keyCode: Desktop.keyCode(for: "Left")!,
                                            modifiers: ["ctrl", "shift"])
        precondition(mission.down.map { $0.keyCode } == [59, 56, 123])
        precondition(mission.down.map { $0.flags.rawValue } == [CGEventFlags.maskControl.rawValue,
                                                                  ctrlShift.rawValue, ctrlShift.rawValue])
        precondition(mission.up.map { $0.keyCode } == [123, 56, 59])
        precondition(mission.up.map { $0.flags.rawValue } == [ctrlShift.rawValue,
                                                               CGEventFlags.maskControl.rawValue, 0])

        // The full system-chord sequence: modifier down, key down/up, modifier up.
        var chordSent: [(CGKeyCode, CGEventFlags, Bool)] = []
        try await Desktop.sendSystemChord(AgentAction(type: "hotkey", key: "Space", modifiers: ["cmd"]),
                                          check: {}) { code, flags, down in
            chordSent.append((code, flags, down))
        }
        precondition(chordSent.map { $0.0 } == [55, 49, 49, 55])
        precondition(chordSent.map { $0.2 } == [true, true, false, false])
        precondition(chordSent.map { $0.1.rawValue } == [CGEventFlags.maskCommand.rawValue,
                                                          CGEventFlags.maskCommand.rawValue,
                                                          CGEventFlags.maskCommand.rawValue, 0])
        // A failure mid-chord still releases the key(s) in reverse.
        enum ChordInterrupt: Error { case failed }
        var chordFailed: [(CGKeyCode, Bool)] = []
        do {
            try await Desktop.sendSystemChord(AgentAction(type: "hotkey", key: "Space", modifiers: ["cmd"]),
                                              check: {}) { code, _, down in
                chordFailed.append((code, down))
                if code == 49 && down { throw ChordInterrupt.failed }
            }
            preconditionFailure("kept the chord held after an error")
        } catch ChordInterrupt.failed {
            precondition(chordFailed.map { $0.0 } == [55, 49, 55])
            precondition(chordFailed.map { $0.1 } == [true, true, false])
        }
        for interruptAfter in [1, 3] {
            let task = Task { @MainActor in
                var codes = [CGKeyCode]()
                do {
                    try await Desktop.sendSystemChord(AgentAction(type: "hotkey", key: "Space", modifiers: ["cmd"]),
                                                      check: {}) { code, _, _ in
                        codes.append(code)
                        if codes.count == interruptAfter { withUnsafeCurrentTask { $0?.cancel() } }
                    }
                    preconditionFailure("ignored cancellation")
                } catch is CancellationError {
                    precondition(codes == (interruptAfter == 1 ? [55, 55] : [55, 49, 49, 55]))
                }
            }
            try await task.value
        }
        // Cancellation during the chord hold also releases every key.
        let chordCancelled = Task { @MainActor in
            var events: [(CGKeyCode, Bool)] = []
            do {
                try await Desktop.sendSystemChord(AgentAction(type: "hotkey", key: "Space",
                                                              modifiers: ["cmd"]),
                                                  check: {}) { code, _, down in
                    events.append((code, down))
                    if code == 49 && down { withUnsafeCurrentTask { $0?.cancel() } }
                }
                preconditionFailure("left the chord held after cancellation")
            } catch is CancellationError {
                precondition(events.map { $0.0 } == [55, 49, 49, 55])
                precondition(events.last?.1 == false)
            }
        }
        try await chordCancelled.value
        enum Interrupt: Error { case changed }
        let long = type(String(repeating: "x", count: 512))
        var pairs = 0
        do {
            try await Desktop.sendKeys(long, check: {
                if pairs == 2 { throw Interrupt.changed }
            }) { _, _, _, down in
                if down { pairs += 1 }
            }
            preconditionFailure("Kept typing after target changed")
        } catch Interrupt.changed {
            precondition(pairs == 2)
        }
        let cancelled = Task { @MainActor in
            var count = 0
            do {
                try await Desktop.sendKeys(long, check: {}) { _, _, _, down in
                    if down { count += 1 }
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                preconditionFailure("Kept typing after cancellation")
            } catch is CancellationError {
                precondition(count == 1)
            }
        }
        try await cancelled.value
        pairs = 0
        try await Desktop.sendKeys(long, check: {}) { _, _, _, down in
            if down { pairs += 1 }
        }
        precondition(pairs == 512)

        // A chord holds down for the configured interval.
        let started = Date()
        try await Desktop.sendKeys(hotkey, check: {}) { _, _, _, _ in }
        precondition(Date().timeIntervalSince(started) >= 0.015)

        // A failed event creation cannot own a key.
        var phases: [Bool] = []
        do {
            try await Desktop.sendKeys(enter, check: {}) { _, _, _, down in
                phases.append(down)
                if down { throw Interrupt.changed }
            }
            preconditionFailure("left the key held after an error")
        } catch Interrupt.changed {
            precondition(phases == [true])
        }

        // Cancellation during the hold also releases the key.
        let heldCancelled = Task { @MainActor in
            var phases: [Bool] = []
            do {
                try await Desktop.sendKeys(enter, check: {}) { _, _, _, down in
                    phases.append(down)
                    if down { withUnsafeCurrentTask { $0?.cancel() } }
                }
                preconditionFailure("left the key held after cancellation")
            } catch is CancellationError {
                precondition(phases == [true, false])
            }
        }
        try await heldCancelled.value

        // Unknown keys never post anything.
        var posted = false
        do {
            try await Desktop.sendKeys(AgentAction(type: "key", key: "F13"), check: {}) { _, _, _, _ in posted = true }
            preconditionFailure("posted an unknown key")
        } catch {}
        precondition(!posted)

        // open_app name resolution is a read-only LaunchServices lookup (nothing is launched).
        precondition(Desktop.applicationURL(named: "Safari")?.lastPathComponent == "Safari.app")
        precondition(Desktop.applicationURL(named: "safari")?.lastPathComponent == "Safari.app")
        precondition(Desktop.applicationURL(named: "Calculator")?.lastPathComponent == "Calculator.app")
        precondition(Desktop.applicationURL(named: "com.apple.Calculator")?.lastPathComponent == "Calculator.app")
        precondition(Desktop.applicationURL(named: "/System/Applications/Calculator.app") != nil)
        precondition(Desktop.applicationURL(named: "/no/such/app.app") == nil)
        precondition(Desktop.applicationURL(named: "") == nil)
        precondition(Desktop.applicationURL(named: "   ") == nil)
        precondition(Desktop.applicationURL(named: String(repeating: "x", count: 129)) == nil)
        precondition(Desktop.applicationURL(named: "no-such-app-xyz-42") == nil)
    }

    @MainActor static func countdown() async throws {
        var updates = [ConfirmCountdown]()
        let completed = await ConfirmCountdownRunner.run(id: "a", ms: 120) { updates.append($0) }
        precondition(completed)
        precondition(updates.first?.id == "a" && updates.first?.totalMS == 120)
        precondition(updates.last?.remainingMS == 0 && updates.last?.seconds == 0)
        let remaining = updates.map(\.remainingMS)
        precondition(remaining == remaining.sorted(by: >))
        precondition(remaining.contains { $0 > 0 && $0 < 120 })

        // ms = 0 completes immediately.
        var zero = [ConfirmCountdown]()
        let immediate = await ConfirmCountdownRunner.run(id: "zero", ms: 0) { zero.append($0) }
        precondition(immediate && zero.count == 1 && zero[0].remainingMS == 0)

        // Cancellation stops the countdown before it ever reaches zero: timeout
        // after approval starts the click, but an unapproved confirm can never
        // be approved by any timer here.
        var cancelled = [ConfirmCountdown]()
        let task = Task { @MainActor in
            await ConfirmCountdownRunner.run(id: "b", ms: 1000) { cancelled.append($0) }
        }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        let finished = await task.value
        precondition(!finished)
        precondition(!cancelled.isEmpty)
        precondition(cancelled.allSatisfy { $0.remainingMS > 0 })
        precondition(ConfirmCountdown(id: "b", totalMS: 1000, remainingMS: 2400).seconds == 2.4)
    }

    @MainActor static func main() async throws {
        func routine(_ action: AgentAction, role: String = "AXTextField", subrole: String? = nil,
                     label: String = "", app: String = "com.apple.mail") -> Bool {
            Desktop.routineControl(action, app: app, role: role, subrole: subrole, label: label)
        }
        let simpleClick = AgentAction(type: "click", x: 50, y: 50)
        let write = AgentAction(type: "type", text: "Draft")
        precondition(routine(write) && routine(write, role: "AXTextArea", app: "com.apple.Notes"))
        precondition(routine(simpleClick, role: "AXButton", label: "新建邮件"))
        precondition(routine(AgentAction(type: "key", key: "Tab")))
        for label in ["发送", "Delete", "Search and send", "确认", "Submit", ""] {
            precondition(!routine(simpleClick, role: "AXButton", label: label))
        }
        precondition(!routine(write, subrole: "AXSecureTextField") && !routine(write, app: "com.apple.Terminal"))
        precondition(!routine(AgentAction(type: "type", text: "Draft\n")))
        precondition(!routine(AgentAction(type: "key", key: "Enter")))
        precondition(!routine(AgentAction(type: "hotkey", key: "d", modifiers: ["cmd", "shift"])))
        precondition(!routine(AgentAction(type: "click_ex", x: 50, y: 50, button: "right", count: 1, modifiers: [])))
        precondition(!routine(AgentAction(type: "confirm", x: 50, y: 50, ms: 500)))
        precondition(!routine(simpleClick, role: "AXLink"))
        displays()
        actions()
        inspection()
        diff()
        ntp()
        try await keyboard()
        try await countdown()
        let blank = frame(.zero)
        let topLeft = CGPoint(x: -1024, y: -90)
        let bottomRight = CGPoint(x: -1, y: 549)
        precondition(blank.position(click(0)) == topLeft)
        precondition(blank.position(click(1000)) == bottomRight)
        precondition(blank.position(click(-1)) == nil)
        precondition(blank.position(click(1001)) == nil)
        // v2 point helpers: click_ex, confirm, scroll and drag in the same normalized space.
        precondition(blank.position(AgentAction(type: "click_ex", x: 1000, y: 1000, button: "left",
                                                count: 1, modifiers: [])) == bottomRight)
        precondition(blank.position(AgentAction(type: "confirm", x: 0, y: 0, ms: 200)) == topLeft)
        precondition(blank.position(AgentAction(type: "scroll", x: 0, y: 1000, dy: 1, dx: 1)) == CGPoint(x: -1024, y: 549))
        let drag = AgentAction(type: "drag", x1: 0, y1: 0, x2: 1000, y2: 1000, button: "left", modifiers: [])
        precondition(blank.dragPositions(drag)?.start == topLeft && blank.dragPositions(drag)?.end == bottomRight)
        precondition(blank.position(AgentAction(type: "drag", x1: 0, y1: 0, x2: 1, y2: 1,
                                                button: "left", modifiers: [])) == nil)
        let changed = frame(CGRect(x: 0, y: 288, width: 32, height: 32))
        precondition(!blank.matches(changed, at: topLeft))
        precondition(blank.matches(changed, at: bottomRight))
        // Small dynamic noise near the target is tolerated (a 2x2 rect in the
        // 512px test image is 4x4 in the 1024px frame: ~12 changed samples),
        // while an 8x8 px block (48 samples) and a real 32x32 target change
        // (hundreds of samples) are still rejected.
        precondition(DesktopFrame.matchChannelDelta == 24)
        precondition(DesktopFrame.matchMaxChangedSamples == 24)
        let center = blank.position(click(500))!
        let tinyNoise = frame(CGRect(x: 255, y: 159, width: 2, height: 2))
        precondition(tinyNoise.data != blank.data)
        precondition(blank.matches(tinyNoise, at: center))
        let noise = frame(CGRect(x: 254, y: 158, width: 4, height: 4))
        precondition(!blank.matches(noise, at: center))
        let targetChange = frame(CGRect(x: 240, y: 144, width: 32, height: 32))
        precondition(!blank.matches(targetChange, at: center))
        precondition(!blank.matches(frame(.zero, generation: 2), at: topLeft))
        precondition(!blank.matches(frame(.zero, pid: 11), at: topLeft))
        precondition(!blank.matches(blank, at: .zero))
        precondition(blank.includesFocus(CGRect(x: -800, y: -10, width: 150, height: 30)))
        precondition(blank.includesFocus(blank.display))
        precondition(!blank.includesFocus(nil))
        precondition(!blank.includesFocus(CGRect(x: -50, y: 10, width: 0, height: 8)))
        precondition(!blank.includesFocus(CGRect(x: -50, y: 10, width: -1, height: 8)))
        precondition(!blank.includesFocus(CGRect(x: -12, y: 10, width: 24, height: 24)))
        precondition(!blank.includesFocus(CGRect(x: 1, y: 10, width: 100, height: 24)))
        precondition(Desktop.healthy(1.5, at: 1.75))
        precondition(!Desktop.healthy(1.5, at: 2.5))
        precondition(!Desktop.healthy(1.5, at: 1.0))
        precondition(!Desktop.healthy(nil, at: 1.0))
        precondition(Desktop.safeText("在这里输入文字"))
        precondition(Desktop.safeText("abc\ndef\tghi"))
        for value in ["", "x\r", "\u{0}", "\u{1b}", "\u{7f}", "\u{2028}", String(repeating: "x", count: 513)] {
            precondition(!Desktop.safeText(value))
        }
        print("PASS: composite, metadata, short modifiers, v2 actions, inspect 0..1000 centers/diff, click timing schedule, keyboard focus gate, noise tolerance, countdown, NTP, target crops, display/AX fences, heartbeat, secure roles, cancellable key pairs")
    }
}
