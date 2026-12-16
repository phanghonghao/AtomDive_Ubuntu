import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - Input injection, coordinate mapping and safety gates

@MainActor
extension Desktop {
    private func appKitPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
    }

    /// Short modifier vocabulary: cmd/shift/opt/ctrl/fn (metadata and actions).
    nonisolated static func modifiers(_ flags: NSEvent.ModifierFlags) -> [String] {
        let names: [(NSEvent.ModifierFlags, String)] = [
            (.command, "cmd"), (.shift, "shift"), (.option, "opt"), (.control, "ctrl"), (.function, "fn"),
        ]
        return names.compactMap { flags.contains($0.0) ? $0.1 : nil }
    }

    nonisolated static func flags(_ modifiers: [String]) -> CGEventFlags {
        var result: CGEventFlags = []
        for modifier in modifiers {
            switch modifier {
            case "cmd": result.insert(.maskCommand)
            case "shift": result.insert(.maskShift)
            case "opt": result.insert(.maskAlternate)
            case "ctrl": result.insert(.maskControl)
            case "fn": result.insert(.maskSecondaryFn)
            default: break
            }
        }
        return result
    }

    nonisolated static let keyCodes: [String: CGKeyCode] = [
        "Enter": CGKeyCode(kVK_Return), "Tab": CGKeyCode(kVK_Tab), "Escape": CGKeyCode(kVK_Escape),
        "Backspace": CGKeyCode(kVK_Delete), "Delete": CGKeyCode(kVK_ForwardDelete),
        "Space": CGKeyCode(kVK_Space), "Up": CGKeyCode(kVK_UpArrow), "Down": CGKeyCode(kVK_DownArrow),
        "Left": CGKeyCode(kVK_LeftArrow), "Right": CGKeyCode(kVK_RightArrow),
        "Home": CGKeyCode(kVK_Home), "End": CGKeyCode(kVK_End),
        "PageUp": CGKeyCode(kVK_PageUp), "PageDown": CGKeyCode(kVK_PageDown),
        "F1": CGKeyCode(kVK_F1), "F2": CGKeyCode(kVK_F2), "F3": CGKeyCode(kVK_F3),
        "F4": CGKeyCode(kVK_F4), "F5": CGKeyCode(kVK_F5), "F6": CGKeyCode(kVK_F6),
        "F7": CGKeyCode(kVK_F7), "F8": CGKeyCode(kVK_F8), "F9": CGKeyCode(kVK_F9),
        "F10": CGKeyCode(kVK_F10), "F11": CGKeyCode(kVK_F11), "F12": CGKeyCode(kVK_F12),
        "a": CGKeyCode(kVK_ANSI_A), "b": CGKeyCode(kVK_ANSI_B), "c": CGKeyCode(kVK_ANSI_C),
        "d": CGKeyCode(kVK_ANSI_D), "e": CGKeyCode(kVK_ANSI_E), "f": CGKeyCode(kVK_ANSI_F),
        "g": CGKeyCode(kVK_ANSI_G), "h": CGKeyCode(kVK_ANSI_H), "i": CGKeyCode(kVK_ANSI_I),
        "j": CGKeyCode(kVK_ANSI_J), "k": CGKeyCode(kVK_ANSI_K), "l": CGKeyCode(kVK_ANSI_L),
        "m": CGKeyCode(kVK_ANSI_M), "n": CGKeyCode(kVK_ANSI_N), "o": CGKeyCode(kVK_ANSI_O),
        "p": CGKeyCode(kVK_ANSI_P), "q": CGKeyCode(kVK_ANSI_Q), "r": CGKeyCode(kVK_ANSI_R),
        "s": CGKeyCode(kVK_ANSI_S), "t": CGKeyCode(kVK_ANSI_T), "u": CGKeyCode(kVK_ANSI_U),
        "v": CGKeyCode(kVK_ANSI_V), "w": CGKeyCode(kVK_ANSI_W), "x": CGKeyCode(kVK_ANSI_X),
        "y": CGKeyCode(kVK_ANSI_Y), "z": CGKeyCode(kVK_ANSI_Z),
        "0": CGKeyCode(kVK_ANSI_0), "1": CGKeyCode(kVK_ANSI_1), "2": CGKeyCode(kVK_ANSI_2),
        "3": CGKeyCode(kVK_ANSI_3), "4": CGKeyCode(kVK_ANSI_4), "5": CGKeyCode(kVK_ANSI_5),
        "6": CGKeyCode(kVK_ANSI_6), "7": CGKeyCode(kVK_ANSI_7), "8": CGKeyCode(kVK_ANSI_8),
        "9": CGKeyCode(kVK_ANSI_9),
        "-": CGKeyCode(kVK_ANSI_Minus), "=": CGKeyCode(kVK_ANSI_Equal),
        "[": CGKeyCode(kVK_ANSI_LeftBracket), "]": CGKeyCode(kVK_ANSI_RightBracket),
        ";": CGKeyCode(kVK_ANSI_Semicolon), "'": CGKeyCode(kVK_ANSI_Quote),
        ",": CGKeyCode(kVK_ANSI_Comma), ".": CGKeyCode(kVK_ANSI_Period),
        "/": CGKeyCode(kVK_ANSI_Slash), "\\": CGKeyCode(kVK_ANSI_Backslash),
        "`": CGKeyCode(kVK_ANSI_Grave),
    ]

    nonisolated static func keyCode(for name: String) -> CGKeyCode? { keyCodes[name] }

    struct MouseButtonInfo {
        let down: CGEventType
        let dragged: CGEventType
        let up: CGEventType
        let button: CGMouseButton
    }

    nonisolated static func mouseButton(_ name: String) -> MouseButtonInfo? {
        switch name {
        case "left":
            return MouseButtonInfo(down: .leftMouseDown, dragged: .leftMouseDragged, up: .leftMouseUp, button: .left)
        case "right":
            return MouseButtonInfo(down: .rightMouseDown, dragged: .rightMouseDragged, up: .rightMouseUp, button: .right)
        case "middle":
            return MouseButtonInfo(down: .otherMouseDown, dragged: .otherMouseDragged, up: .otherMouseUp, button: .center)
        default:
            return nil
        }
    }

    /// Click timing: a hover/move lead-in lets AppKit and Chromium settle
    /// hover/focus state, the press is held long enough to be delivered, and
    /// the two clicks of a double click are separated. Back-to-back down/up
    /// pairs are commonly swallowed or only focus the window.
    nonisolated static let clickMoveLeadMilliseconds = 18
    nonisolated static let clickHoldMilliseconds = 32
    nonisolated static let clickGapMilliseconds = 50

    struct ClickStep: Equatable {
        enum Phase: Equatable { case move, down, up }
        let phase: Phase
        let clickState: Int
        /// Milliseconds to wait after this step before the next one.
        let pauseMilliseconds: Int
    }

    /// Pure click order for native clickState 1..count: one move lead, then
    /// down/up pairs with a held press and (for count 2) a between-click gap.
    nonisolated static func clickSchedule(count: Int) -> [ClickStep] {
        guard (1...2).contains(count) else { return [] }
        var steps = [ClickStep(phase: .move, clickState: 0, pauseMilliseconds: clickMoveLeadMilliseconds)]
        for state in 1...count {
            steps.append(ClickStep(phase: .down, clickState: state, pauseMilliseconds: clickHoldMilliseconds))
            steps.append(ClickStep(phase: .up, clickState: state,
                                   pauseMilliseconds: state < count ? clickGapMilliseconds : 0))
        }
        return steps
    }

    nonisolated static func scrollEvent(at point: CGPoint, dy: Int, dx: Int, tag: Int64) -> CGEvent? {
        let wheels: UInt32 = dx == 0 ? 1 : 2
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: wheels,
                                  wheel1: -Int32(dy), wheel2: -Int32(dx), wheel3: 0) else { return nil }
        event.location = point
        event.setIntegerValueField(.eventSourceUserData, value: tag)
        event.flags = []
        return event
    }

    nonisolated static func dragPath(from start: CGPoint, to end: CGPoint, steps: Int) -> [CGPoint] {
        let count = max(1, steps)
        return (1...count).map { index in
            let t = CGFloat(index) / CGFloat(count)
            return CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
        }
    }

    nonisolated static func dragSteps(from start: CGPoint, to end: CGPoint) -> Int {
        let distance = hypot(end.x - start.x, end.y - start.y)
        return min(30, max(3, Int(distance / 10)))
    }

    nonisolated static let dragIntervalMilliseconds = 12

    /// A held key must stay down briefly: some apps and games drop an
    /// instantaneous down/up pair. Text typing stays a fast burst, so the hold
    /// applies only to standalone keys and chords.
    nonisolated static let keyHoldMilliseconds = 20

    nonisolated static func keyHold(for action: AgentAction) -> Int {
        action.type == "type" ? 0 : keyHoldMilliseconds
    }

    /// System shortcuts (Spotlight cmd+space, the app switcher cmd+tab, Mission
    /// Control ctrl+arrows, ...) are matched by WindowServer from the HID event
    /// stream. `postToPid` injects into one app's private queue and bypasses
    /// that dispatch layer, so a chord carrying cmd or ctrl must use the HID
    /// tap. Plain keys and typed text stay process-directed: they cannot leak
    /// to another app if focus changes after the check.
    nonisolated static func usesSystemKeyboardTap(_ action: AgentAction) -> Bool {
        guard action.type == "hotkey" else { return false }
        let modifiers = Set(action.modifiers ?? [])
        return modifiers.contains("cmd") || modifiers.contains("ctrl")
    }

    nonisolated static func modifierKeyCode(_ name: String) -> CGKeyCode? {
        switch name {
        case "cmd": return CGKeyCode(kVK_Command)
        case "shift": return CGKeyCode(kVK_Shift)
        case "opt": return CGKeyCode(kVK_Option)
        case "ctrl": return CGKeyCode(kVK_Control)
        case "fn": return CGKeyCode(kVK_Function)
        default: return nil
        }
    }

    struct ChordEvent: Equatable {
        let keyCode: CGKeyCode
        let flags: CGEventFlags
    }

    /// A HID chord must be a real sequence of modifier key events: modifiers
    /// down in order, the main key down/up, then the modifiers up in reverse.
    /// Setting only `event.flags` on a cghid key pair leaves WindowServer's
    /// modifier state latched after the key-up (Cmd reports held), so every
    /// following action fails the "release modifiers" gate or acts as Cmd-click.
    nonisolated static func chordSchedule(keyCode: CGKeyCode, modifiers: [String])
        -> (down: [ChordEvent], up: [ChordEvent]) {
        var flags: CGEventFlags = []
        var down: [ChordEvent] = []
        var up: [ChordEvent] = []
        for name in modifiers {
            guard let code = modifierKeyCode(name) else { continue }
            let released = flags
            flags.formUnion(Self.flags([name]))
            down.append(ChordEvent(keyCode: code, flags: flags))
            up.insert(ChordEvent(keyCode: code, flags: released), at: 0)
        }
        down.append(ChordEvent(keyCode: keyCode, flags: flags))
        up.insert(ChordEvent(keyCode: keyCode, flags: flags), at: 0)
        return (down, up)
    }

    nonisolated static let chordStepMilliseconds = 8

    /// AppKit's modifier flags can take a few ms to drain after a synthetic
    /// key-up. Wait briefly so the next checkInput does not reject the next
    /// action with "请松开鼠标或修饰键" while the previous action settles.
    static func waitForModifierRelease() async {
        for _ in 0..<20 {
            if NSEvent.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func holdPointerModifiers(_ flags: CGEventFlags) throws -> () -> Void {
        var held = [CGEvent]()
        func release() {
            for up in held.reversed() { up.post(tap: .cghidEventTap) }
            held.removeAll()
        }
        var active: CGEventFlags = []
        for name in ["cmd", "shift", "opt", "ctrl", "fn"] where flags.contains(Self.flags([name])) {
            guard let code = Self.modifierKeyCode(name),
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
                release()
                throw DesktopFailure("无法执行修饰键")
            }
            up.flags = active
            active.formUnion(Self.flags([name]))
            down.flags = active
            for event in [down, up] { event.setIntegerValueField(.eventSourceUserData, value: eventTag) }
            down.post(tap: .cghidEventTap)
            held.append(up)
        }
        return release
    }

    func point(for action: AgentAction, in frame: DesktopFrame) -> CGPoint? {
        guard isCurrent(frame) else { return nil }
        // The virtual pointer marks the drag's starting point, then follows the
        // actual drag path during execution.
        if action.type == "drag", let points = frame.dragPositions(action) {
            return appKitPoint(points.start)
        }
        return frame.position(action).map(appKitPoint)
    }

    private func checkInput(_ frame: DesktopFrame, holding: CGEventFlags = []) throws -> DesktopFrame {
        try Task.checkCancellation()
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else { throw DesktopFailure("请在系统设置中允许辅助功能") }
        guard monitor != nil, monitoringKeys, CGPreflightListenEventAccess() else {
            throw DesktopFailure("请允许输入监控后重新开始共享")
        }
        guard CGPreflightScreenCaptureAccess() else { throw DesktopFailure("屏幕采集已中断，请重新共享") }
        guard !IsSecureEventInputEnabled() else { throw DesktopFailure("安全输入已开启") }
        guard let latest, isCurrent(frame),
              latest.frontmost == frame.frontmost, frame.frontmost != getpid(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == frame.frontmost else {
            throw DesktopFailure("画面过期或前台应用已改变")
        }
        guard NSEvent.pressedMouseButtons == 0,
              Self.flags(Self.modifiers(NSEvent.modifierFlags)).subtracting(holding)
                .intersection([.maskShift, .maskCommand, .maskAlternate, .maskControl]).isEmpty else {
            throw DesktopFailure("请松开鼠标或修饰键")
        }
        return latest
    }

    nonisolated static func conflictingIdentities(_ values: CFTypeRef?...) -> Bool {
        let known = values.compactMap { $0 }
        guard let first = known.first else { return false }
        return known.dropFirst().contains { !CFEqual(first, $0) }
    }

    private func checkKeyboard(_ frame: DesktopFrame, afterStep: Bool = false) throws {
        let latest = try checkInput(frame)
        guard NSApp.keyWindow == nil else { throw DesktopFailure("键盘焦点已改变：应用窗口在前") }

        let target = focusedTarget(frame.frontmost)
        let current = target.focus

        // Never type into a password field: check the live focus and both
        // frame snapshots (isProtected(nil) is false).
        var checkedFocus = [AXUIElement]()
        for focus in [current, frame.focus, latest.focus] {
            guard let focus, !checkedFocus.contains(where: { CFEqual($0, focus) }) else { continue }
            checkedFocus.append(focus)
            if isProtected(focus) { throw DesktopFailure("不能在密码框中输入") }
        }

        if Self.conflictingIdentities(frame.window, latest.window, target.window) {
            throw DesktopFailure("窗口已改变")
        }
        if !afterStep && Self.conflictingIdentities(frame.focus, latest.focus, current) {
            throw DesktopFailure("键盘焦点已改变")
        }
        // Some web views expose no AX control. Missing evidence is not a conflicting identity.
        let rects = [frame.focusBounds, latest.focusBounds, current.flatMap(focusBounds)].compactMap { $0 }
        guard rects.allSatisfy({ frame.includesFocus($0) }),
              target.window.flatMap(bounds)?.intersects(frame.display) != false else {
            throw DesktopFailure("前台窗口不在当前共享显示器内")
        }
    }

    private func element(at point: CGPoint) -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.08)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success,
              let element else { return nil }
        return element
    }

    // A click's effect is not described by its wire type. Grant only known native
    // editing/navigation controls, never arbitrary buttons, web links or key chords.
    nonisolated static func routineControl(_ action: AgentAction, app: String, role: String,
                                           subrole: String?, label: String) -> Bool {
        guard action.valid, Inspection.allowed(role: role, subrole: subrole),
              (action.modifiers ?? []).isEmpty, (action.button ?? "left") == "left",
              (action.count ?? 1) == 1 else { return false }
        let writer = ["com.apple.mail", "com.apple.Notes", "com.apple.TextEdit"].contains(app)
        guard writer || ["com.apple.finder", "com.apple.AddressBook", "com.apple.iCal",
                         "com.apple.reminders"].contains(app) else { return false }
        let field = (writer && ["AXTextField", "AXTextArea"].contains(role))
            || role == "AXSearchField" || (role == "AXTextField" && subrole == "AXSearchField")
        switch action.type {
        case "type":
            return field && action.text?.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        case "key":
            return app == "com.apple.mail" && role == "AXTextField" && action.key == "Tab"
        case "click", "click_ex":
            if field || ["AXRow", "AXDisclosureTriangle"].contains(role) { return true }
            guard role == "AXButton" else { return false }
            return ["Search", "搜索", "Back", "返回", "前进"].contains(label)
                || (app == "com.apple.mail" && ["New Message", "Compose", "新建邮件", "写邮件"].contains(label))
        default: return false
        }
    }

    enum LiveGrant {
        case motion
        case control(AXUIElement)
    }

    func liveGrant(_ action: AgentAction, from frame: DesktopFrame) -> LiveGrant? {
        guard action.valid else { return nil }
        if action.type == "scroll" || action.type == "move" { return .motion }
        guard ["click", "click_ex", "type", "key"].contains(action.type),
              let latest, AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == frame.frontmost, let app = front.bundleIdentifier,
              front.bundleURL?.path.hasPrefix("/System/") == true else { return nil }
        let current = focusedTarget(frame.frontmost)
        guard Self.sameElement(frame.window, latest.window, current.window) else { return nil }
        let target: AXUIElement
        if action.type == "type" || action.type == "key" {
            guard let focus = current.focus, Self.sameElement(frame.focus, latest.focus, focus) else { return nil }
            target = focus
        } else {
            guard let point = frame.position(action), let hit = element(at: point),
                  bounds(hit)?.contains(point) == true else { return nil }
            target = hit
        }
        var pid: pid_t = 0
        guard AXUIElementGetPid(target, &pid) == .success, pid == frame.frontmost,
              !isProtected(target) else { return nil }
        func attribute(_ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(target, key as CFString, &value) == .success else { return nil }
            return value
        }
        guard Self.sameElement(frame.window, latest.window, attribute(kAXWindowAttribute)),
              let role = attribute(kAXRoleAttribute) as? String else { return nil }
        let label = role == "AXButton" ? (attribute(kAXTitleAttribute) as? String
            ?? attribute(kAXDescriptionAttribute) as? String ?? "") : ""
        guard Self.routineControl(action, app: app, role: role, subrole: attribute(kAXSubroleAttribute) as? String,
                                  label: label) else { return nil }
        return .control(target)
    }

    /// Accessibility-first click: press the element under the point without moving the pointer.
    /// Returns false when the element or action is not available, so the caller falls back.
    private func axClick(_ action: AgentAction, at point: CGPoint, target: AXUIElement?) -> Bool {
        guard backgroundAX else { return false }
        let button = action.type == "click_ex" ? (action.button ?? "left") : "left"
        let count = action.type == "click_ex" ? (action.count ?? 1) : 1
        guard button == "left", count == 1, (action.modifiers ?? []).isEmpty,
              let element = target ?? element(at: point) else { return false }
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success,
              let actions = names as? [String], actions.contains(kAXPressAction as String) else { return false }
        return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    private func checkTarget(_ frame: DesktopFrame, _ latest: DesktopFrame, at point: CGPoint) throws {
        guard !NSApp.windows.contains(where: { $0.isVisible && !$0.ignoresMouseEvents && $0.frame.contains(appKitPoint(point)) }),
              frame.matches(latest, at: point) else { throw DesktopFailure("目标已改变或被客户端遮挡") }
    }

    static func sendKeys(_ action: AgentAction, check: () throws -> Void,
                         post: (CGKeyCode, String?, CGEventFlags, Bool) throws -> Void) async throws {
        let hold = keyHold(for: action)
        func send(_ code: CGKeyCode, text: String? = nil, flags: CGEventFlags = []) async throws {
            // Let the main actor process physical takeover, revocation and new frames.
            await Task.yield()
            try Task.checkCancellation()
            try check()
            try Task.checkCancellation()
            try post(code, text, flags, true)
            do {
                if hold > 0 {
                    try await Task.sleep(for: .milliseconds(hold))
                }
                try Task.checkCancellation()
                try post(code, text, flags, false)
            } catch {
                // A cancellation or failure between down and up must still release
                // the key, otherwise the target keeps it held down.
                try? post(code, text, flags, false)
                throw error
            }
        }
        switch action.type {
        case "key":
            guard let name = action.key, let code = Self.keyCode(for: name) else { throw DesktopFailure("无法执行此按键") }
            try await send(code)
        case "hotkey":
            guard let name = action.key, let code = Self.keyCode(for: name) else { throw DesktopFailure("无法执行此按键") }
            try await send(code, flags: Self.flags(action.modifiers ?? []))
        case "type":
            // A newline is how the model asks for Return (e.g. submitting a search);
            // tab asks for Tab. Split them into real key events, then type the rest.
            let normalized = (action.text ?? "")
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            guard safeText(normalized) else {
                throw DesktopFailure("输入内容包含控制字符")
            }
            for character in normalized {
                if character == "\n" {
                    try await send(CGKeyCode(kVK_Return))
                } else if character == "\t" {
                    try await send(CGKeyCode(kVK_Tab))
                } else {
                    try await send(0, text: String(character))
                }
            }
        default:
            throw DesktopFailure("无法执行此操作")
        }
    }

    /// Send a system-level chord as a physical key sequence: modifier key-down
    /// events, the main key, then the modifiers released in reverse. This both
    /// satisfies the WindowServer shortcut matcher and leaves no latched Cmd/Ctrl
    /// state behind. A cancellation or failure always posts all key-ups.
    static func sendSystemChord(_ action: AgentAction, check: () throws -> Void,
                                post: (CGKeyCode, CGEventFlags, Bool) throws -> Void) async throws {
        guard let name = action.key, let code = Self.keyCode(for: name) else {
            throw DesktopFailure("无法执行此按键")
        }
        let schedule = Self.chordSchedule(keyCode: code, modifiers: action.modifiers ?? [])
        await Task.yield()
        try Task.checkCancellation()
        try check()
        try Task.checkCancellation()
        var held = 0
        do {
            for (index, event) in schedule.down.enumerated() {
                try post(event.keyCode, event.flags, true)
                held += 1
                if index + 1 < schedule.down.count {
                    try await Task.sleep(for: .milliseconds(Self.chordStepMilliseconds))
                    try Task.checkCancellation()
                }
            }
            try await Task.sleep(for: .milliseconds(Self.keyHoldMilliseconds))
            try Task.checkCancellation()
            for (index, event) in schedule.up.enumerated() {
                try post(event.keyCode, event.flags, false)
                held -= 1
                if index + 1 < schedule.up.count {
                    try await Task.sleep(for: .milliseconds(Self.chordStepMilliseconds))
                    try Task.checkCancellation()
                }
            }
            await Self.waitForModifierRelease()
        } catch {
            for event in schedule.up.suffix(held) { try? post(event.keyCode, event.flags, false) }
            throw error
        }
    }

    // The owner invokes this only after one explicit approval, never from a network callback alone.
    func execute(_ action: AgentAction, from frame: DesktopFrame, relaxed: Bool = false,
                 grant: LiveGrant? = nil) async throws {
        let latest = try checkInput(frame)
        func checkedControl() throws -> AXUIElement? {
            guard case .control(let original) = grant else { return nil }
            guard case .control(let current) = liveGrant(action, from: frame), CFEqual(original, current)
            else { throw DesktopFailure("目标已改变，请重新确认") }
            return original
        }
        if relaxed { try checkChainedState(frame) }
        let invalid = DesktopFailure("无法执行此操作")
        func verifyState() throws {
            if relaxed { try checkChainedState(frame) } else { _ = try checkInput(frame) }
        }
        func checkPoint(_ point: CGPoint) throws {
            try checkTarget(frame, latest, at: point)
        }
        switch action.type {
        case "seq":
            try await executeSequence(action, from: frame)
        case "move":
            guard let point = frame.position(action) else { throw invalid }
            try checkPoint(point)
            guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                      mouseCursorPosition: point, mouseButton: .left) else { throw invalid }
            event.setIntegerValueField(.eventSourceUserData, value: eventTag)
            event.flags = []
            try verifyState()
            event.post(tap: .cghidEventTap)
        case "click", "click_ex":
            guard let point = frame.position(action) else { throw invalid }
            try checkPoint(point)
            if backgroundAX {
                let target = try checkedControl()
                onPointerPress?()
                let performed = axClick(action, at: point, target: target)
                onPointerRelease?()
                if performed {
                    try await Task.sleep(for: .milliseconds(60))
                    return
                }
            }
            let button = action.type == "click_ex" ? (action.button ?? "left") : "left"
            let count = action.type == "click_ex" ? (action.count ?? 1) : 1
            let modifiers = action.type == "click_ex" ? (action.modifiers ?? []) : []
            let flags = Self.flags(modifiers)
            try await performClick(at: point, button: button, count: count, flags: flags) { held in
                let current = try self.checkInput(frame, holding: held)
                try self.checkTarget(frame, current, at: point)
                _ = try checkedControl()
                if relaxed && held.isEmpty { try self.checkChainedState(frame) }
            }
            if !modifiers.isEmpty { await Self.waitForModifierRelease() }
        case "scroll":
            guard let point = frame.position(action), let dy = action.dy, let dx = action.dx else { throw invalid }
            try checkPoint(point)
            if backgroundAX, let scroll = Self.scrollEvent(at: point, dy: dy, dx: dx, tag: eventTag) {
                try verifyState()
                try Task.checkCancellation()
                scroll.post(tap: .cghidEventTap)
                try await Task.sleep(for: .milliseconds(30))
                return
            }
            guard let moved = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                      mouseCursorPosition: point, mouseButton: .left),
                  let scroll = Self.scrollEvent(at: point, dy: dy, dx: dx, tag: eventTag) else { throw invalid }
            moved.setIntegerValueField(.eventSourceUserData, value: eventTag)
            moved.flags = []
            try verifyState()
            try Task.checkCancellation()
            moved.post(tap: .cghidEventTap)
            scroll.post(tap: .cghidEventTap)
        case "drag":
            guard let points = frame.dragPositions(action), let button = action.button,
                  Self.mouseButton(button) != nil else { throw invalid }
            try checkPoint(points.start)
            try checkPoint(points.end)
            let modifiers = action.modifiers ?? []
            try await drag(from: points.start, to: points.end, button: button,
                           flags: Self.flags(modifiers), frame: frame)
            if !modifiers.isEmpty { await Self.waitForModifierRelease() }
        case "type", "key", "hotkey":
            let check: () throws -> Void = {
                if relaxed { try self.checkChainedState(frame) } else { try self.checkKeyboard(frame) }
                _ = try checkedControl()
            }
            if Self.usesSystemKeyboardTap(action) {
                try await Self.sendSystemChord(action, check: check) { code, flags, down in
                    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else {
                        throw invalid
                    }
                    event.setIntegerValueField(.eventSourceUserData, value: self.eventTag)
                    event.flags = flags
                    event.post(tap: .cghidEventTap)
                }
            } else {
                try await Self.sendKeys(action, check: check) { code, text, flags, down in
                    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else {
                        throw invalid
                    }
                    if let text {
                        let units = Array(text.utf16)
                        event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    }
                    event.setIntegerValueField(.eventSourceUserData, value: self.eventTag)
                    event.flags = flags
                    event.postToPid(frame.frontmost)
                }
            }
        default:
            throw invalid
        }
    }

    /// One approval covers a short deterministic chain: step 0 runs the full checks,
    /// later steps only re-check the basic safety state — the previous step may have
    /// changed focus, which is exactly what a chain is for. The server fences the
    /// started chain (no revocation and no re-decision until its ACK).
    func executeSequence(_ action: AgentAction, from frame: DesktopFrame) async throws {
        guard let steps = action.steps, (2...4).contains(steps.count) else { throw DesktopFailure("无法执行此操作") }
        for (index, step) in steps.enumerated() {
            try Task.checkCancellation()
            if index == 0 {
                try await execute(step, from: frame)
            } else {
                try await execute(step, from: frame, relaxed: true)
            }
            try await Task.sleep(for: .milliseconds(index == 0 ? 70 : 25))
        }
    }

    /// The reduced safety gate for steps after the first in a `seq` chain.
    private func checkChainedState(_ frame: DesktopFrame) throws {
        try checkKeyboard(frame, afterStep: true)
    }

    /// The delayed left click of a `confirm` action. Companion runs the
    /// cancellable countdown, then calls this to re-check the original target
    /// (still unchanged against the newest frame) and click.
    func confirmClick(_ action: AgentAction, from frame: DesktopFrame) async throws {
        guard action.type == "confirm" else { throw DesktopFailure("无法执行此操作") }
        let latest = try checkInput(frame)
        guard let point = frame.position(action) else { throw DesktopFailure("无法执行此操作") }
        try checkTarget(frame, latest, at: point)
        try await performClick(at: point, button: "left", count: 1, flags: []) { _ in
            try self.checkTarget(frame, self.checkInput(frame), at: point)
        }
    }

    /// Timed click path shared by click/click_ex and confirm: a mouseMoved
    /// lead-in, a held press, and a gap between double-click pairs. Every press
    /// is released on cancellation or any thrown error so the button cannot get
    /// stuck; verifyState() runs before the lead move and again before the
    /// each press.
    private func performClick(at point: CGPoint, button: String, count: Int, flags: CGEventFlags,
                              verifyState: (CGEventFlags) throws -> Void) async throws {
        let invalid = DesktopFailure("无法执行此操作")
        guard let info = Self.mouseButton(button) else { throw invalid }
        let schedule = Self.clickSchedule(count: count)
        guard !schedule.isEmpty else { throw invalid }

        func post(_ phase: ClickStep.Phase, state: Int) throws {
            let type: CGEventType
            switch phase {
            case .move: type = .mouseMoved
            case .down: type = info.down
            case .up: type = info.up
            }
            guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                      mouseCursorPosition: point, mouseButton: info.button) else {
                throw invalid
            }
            if phase != .move {
                event.setIntegerValueField(.mouseEventClickState, value: Int64(state))
            }
            event.setIntegerValueField(.eventSourceUserData, value: eventTag)
            event.flags = phase == .move ? [] : flags
            event.post(tap: .cghidEventTap)
        }

        try verifyState([])
        try Task.checkCancellation()
        var pressed: Int?
        var releaseModifiers: (() -> Void)?
        defer { releaseModifiers?() }
        do {
            for (index, step) in schedule.enumerated() {
                if step.phase == .down {
                    try verifyState(releaseModifiers == nil ? [] : flags)
                    try Task.checkCancellation()
                    if releaseModifiers == nil { releaseModifiers = try holdPointerModifiers(flags) }
                }
                try post(step.phase, state: step.clickState)
                if step.phase == .down {
                    pressed = step.clickState
                    onPointerPress?()
                }
                if step.phase == .up {
                    pressed = nil
                    onPointerRelease?()
                }
                guard index + 1 < schedule.count else { break }
                if step.pauseMilliseconds > 0 {
                    try await Task.sleep(for: .milliseconds(step.pauseMilliseconds))
                }
                try Task.checkCancellation()
            }
        } catch {
            if let pressed {
                try? post(.up, state: pressed)
                onPointerRelease?()
            }
            throw error
        }
    }

    private func drag(from start: CGPoint, to end: CGPoint, button: String,
                      flags: CGEventFlags, frame: DesktopFrame) async throws {
        let invalid = DesktopFailure("无法执行此操作")
        guard let info = Self.mouseButton(button) else { throw invalid }
        let path = Self.dragPath(from: start, to: end, steps: Self.dragSteps(from: start, to: end))
        let interval = Self.dragIntervalMilliseconds
        func stamp(_ event: CGEvent) {
            event.setIntegerValueField(.eventSourceUserData, value: eventTag)
            event.flags = flags
        }
        // Re-check immediately before the press; the press and its release are
        // always paired below, including on cancellation or any thrown error.
        _ = try checkInput(frame)
        try Task.checkCancellation()
        guard let down = CGEvent(mouseEventSource: nil, mouseType: info.down,
                                 mouseCursorPosition: start, mouseButton: info.button) else { throw invalid }
        let releaseModifiers = try holdPointerModifiers(flags)
        defer { releaseModifiers() }
        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                              mouseCursorPosition: start, mouseButton: info.button) {
            stamp(move)
            move.post(tap: .cghidEventTap)
        }
        onPointerPress?()
        stamp(down)
        down.post(tap: .cghidEventTap)
        var lastPoint = start
        var pressed = true
        func release(at point: CGPoint) {
            guard pressed else { return }
            pressed = false
            defer { onPointerRelease?() }
            guard let up = CGEvent(mouseEventSource: nil, mouseType: info.up,
                                   mouseCursorPosition: point, mouseButton: info.button) else { return }
            stamp(up)
            up.post(tap: .cghidEventTap)
        }
        do {
            for point in path {
                try await Task.sleep(for: .milliseconds(interval))
                try Task.checkCancellation()
                lastPoint = point
                guard let moved = CGEvent(mouseEventSource: nil, mouseType: info.dragged,
                                          mouseCursorPosition: point, mouseButton: info.button) else { throw invalid }
                stamp(moved)
                moved.post(tap: .cghidEventTap)
            }
            try Task.checkCancellation()
            lastPoint = end
            release(at: end)
        } catch {
            release(at: lastPoint)
            throw error
        }
    }

    nonisolated static func safeText(_ text: String) -> Bool {
        guard (1...512).contains(text.unicodeScalars.count) else { return false }
        return text.unicodeScalars.allSatisfy { scalar in
            scalar == "\n" || scalar == "\t"
                || !(CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar))
        }
    }
}
