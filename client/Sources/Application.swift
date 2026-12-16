import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
private final class FloatingPanel: NSPanel {
    private let editable: Bool
    override var canBecomeKey: Bool { editable }
    override var canBecomeMain: Bool { false }

    init(_ name: String, editable: Bool = false) {
        self.editable = editable
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = name
        isOpaque = false
        backgroundColor = .clear
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = !editable
        animationBehavior = .none
        hasShadow = true
    }

    func place<Content: View>(_ view: Content, center: CGFloat, top: CGFloat, size: CGSize? = nil) {
        let hosting: NSHostingView<Content>
        if let existing = contentView as? NSHostingView<Content> {
            hosting = existing
            hosting.rootView = view
            // A new rootView does not refresh `intrinsicContentSize` until the next
            // layout pass. Without this the notice panel kept the previous state's
            // width and clipped longer text on the turning transition.
            hosting.invalidateIntrinsicContentSize()
            hosting.layoutSubtreeIfNeeded()
        } else {
            hosting = NSHostingView(rootView: view)
            hosting.sizingOptions = size == nil ? [.intrinsicContentSize] : []
            contentView = hosting
        }
        let bounds = size ?? hosting.intrinsicContentSize
        setFrame(CGRect(x: center - bounds.width/2, y: top - bounds.height,
                        width: bounds.width, height: bounds.height).integral, display: true)
        if size == nil { hosting.layoutSubtreeIfNeeded() }
        orderFrontRegardless()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let key = event.charactersIgnoringModifiers,
           let selector = ["a": #selector(NSText.selectAll(_:)), "x": #selector(NSText.cut(_:)),
                           "c": #selector(NSText.copy(_:)), "v": #selector(NSText.paste(_:))][key] {
            return NSApp.sendAction(selector, to: firstResponder, from: self)
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class Application: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let state = Companion()
    private let composer = FloatingPanel("Basalt Realtime", editable: true)
    private let notice = FloatingPanel("Basalt Realtime · 状态")
    private let content = FloatingPanel("Basalt Realtime · 演示")
    private let monitor = FloatingPanel("Basalt Realtime · 监视器")
    private let pointer = PointerOverlay()
    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private var shortcut: EventHotKeyRef?
    private var stopShortcut: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var escapeMonitor: Any?
    private var shortcutTitle = ""
    private var stopTitle = ""
    private var shown = false
    private var screen: NSScreen? { state.screen ?? NSScreen.main ?? NSScreen.screens.first }
    private let verify = CommandLine.arguments.contains("--verify")

    func applicationDidFinishLaunching(_ notification: Notification) {
        monitor.ignoresMouseEvents = true
        status.button?.image = Artwork.mark
        status.button?.toolTip = "Basalt Realtime"
        menu.delegate = self
        status.menu = menu
        state.updateWindows = { [weak self] in self?.layout() }
        state.mark = { [weak self] target in self?.pointer.aim(at: target) }
        state.onPointerPress = { [weak self] in self?.pointer.press() }
        state.onPointerRelease = { [weak self] in self?.pointer.release() }
        state.onPointerInterrupt = { [weak self] in self?.pointer.interrupt() }
        state.awaitPointerArrival = { [weak self] in
            _ = await self?.pointer.waitForArrival()
        }
        if verify {
            state.onResult = { [weak self] error in
                guard let self else { return }
                print("App: \(error ?? "PASS") | Metal: \(Pigment.hasShader), shutter: \(Blossom.shared?.dockPipeline != nil)")
                print("Panels: \(self.composer.windowNumber) \(self.notice.windowNumber) \(self.content.windowNumber)")
                fflush(stdout)
                Task {
                    try? await Task.sleep(for: .seconds(3))
                    self.state.stop()
                    exit(error == nil ? 0 : 1)
                }
            }
        } else {
            registerShortcut()
        }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == kVK_Escape, let self, self.shown,
                  (self.composer.firstResponder as? NSTextView)?.hasMarkedText() != true else { return event }
            self.hide()
            return nil
        }
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        shown = true
        if verify || CommandLine.arguments.contains("--demo") { state.demo() }
        else { layout() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        shown = true
        layout()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        state.stop()
        pointer.hide()
        if let shortcut { UnregisterEventHotKey(shortcut) }
        if let stopShortcut { UnregisterEventHotKey(stopShortcut) }
        if let handler { RemoveEventHandler(handler) }
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
    }

    private func registerShortcut() {
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var received = EventHotKeyID()
            guard let event, GetEventParameter(event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size,
                nil, &received) == noErr, received.signature == OSType(0x53444C43) else {
                return OSStatus(eventNotHandledErr)
            }
            let id = received.id
            Task { @MainActor in
                guard let owner = NSApplication.shared.delegate as? Application else { return }
                if id == 1 { owner.toggle() }
                if id == 2 { owner.hide() }
            }
            return noErr
        }, 1, &event, nil, &handler)
        guard status == noErr else { return }
        setShortcuts()
    }

    private static let modifiers = [(optionKey, "⌥"), (optionKey | controlKey, "⌃⌥"), (cmdKey | shiftKey, "⇧⌘")]

    private func setShortcuts() {
        if let shortcut { UnregisterEventHotKey(shortcut) }
        if let stopShortcut { UnregisterEventHotKey(stopShortcut) }
        shortcut = nil
        stopShortcut = nil
        func bind(_ key: Int, _ id: UInt32, _ setting: String, _ ref: inout EventHotKeyRef?) -> String {
            let preferred = UserDefaults.standard.string(forKey: setting)
            let options = Self.modifiers.filter { $0.1 == preferred } + Self.modifiers.filter { $0.1 != preferred }
            for (modifier, name) in options {
                let identifier = EventHotKeyID(signature: OSType(0x53444C43), id: id)
                if RegisterEventHotKey(UInt32(key), UInt32(modifier), identifier,
                                       GetApplicationEventTarget(), 0, &ref) == noErr { return name }
            }
            return ""
        }
        shortcutTitle = bind(kVK_Space, 1, "launcherModifier", &shortcut)
        stopTitle = bind(kVK_ANSI_Period, 2, "stopModifier", &stopShortcut)
    }

    @objc private func screenChanged() {
        if state.screen == nil {
            state.stop()
            state.displayID = CGMainDisplayID()
        }
        layout()
    }

    private func layout() {
        guard shown, let area = screen?.visibleFrame else { return }
        pointer.update(activity: state.visualActivity, countdown: state.countdown)
        let center = area.midX
        let coexist = ["com.openai.sky.dive", "io.zgdllt.basalt.skydive-local"].contains {
            !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
        }
        let top = area.maxY - (coexist ? 144 : 12)
        if !state.canEdit && composer.isKeyWindow { composer.orderOut(nil) }
        composer.place(Composer(state: state), center: center, top: top,
                       size: CGSize(width: Composer.width(for: state), height: Composer.size.height))
        notice.place(Notice(state: state), center: center, top: top - Composer.size.height - 6)
        let belowNotice = notice.frame.minY - 8
        if state.mode == .idle && !verify {
            composer.makeKey()
        }
        if state.isPractice {
            content.place(PracticeView(demo: state.practice, state: state), center: center,
                          top: min(belowNotice, area.midY + 210), size: CGSize(width: 544, height: 420))
        } else {
            var message: String?
            var proposal: String?
            switch state.mode {
            case .sharing:
                message = state.say
                proposal = state.preview
            case .approval:
                message = state.say
                proposal = state.proposal?.action.approvalPreview
            case .finished:
                message = state.receipt
            case .executing, .paused, .error, .idle:
                message = state.say
            default:
                break
            }
            if message != nil || proposal != nil {
                let width: CGFloat = message == nil ? 360 : 430
                let height: CGFloat = (message == nil ? 0 : 170)
                    + (proposal == nil ? 0 : (message == nil ? 0 : 8) + 130)
                content.place(StatusContent(message: message, preview: proposal), center: center,
                              top: belowNotice, size: CGSize(width: width, height: height))
            } else { content.orderOut(nil) }
        }
        if state.showMonitor && !state.isPractice {
            let edge = area.maxX - 216
            let lower = content.isVisible ? content.frame.minY : belowNotice
            let y = edge - 210 > center + 220 ? top : lower - 10
            guard y - 290 > area.minY else { monitor.orderOut(nil); return }
            monitor.place(MonitorView(state: state), center: edge, top: y,
                          size: CGSize(width: 400, height: 290))
        } else { monitor.orderOut(nil) }
    }

    private func hide() {
        shown = false
        state.stop()
        pointer.hide()
        [composer, notice, content, monitor].forEach { $0.orderOut(nil) }
    }

    @objc private func toggle() {
        if shown { hide() } else { shown = true; layout() }
    }

    @objc private func demo() { shown = true; state.demo() }
    @objc private func checkConnection() { shown = true; state.checkConnection() }
    @objc private func stop() { state.stop() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func selectDisplay(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? CGDirectDisplayID else { return }
        state.stop()
        state.displayID = id
        shown = true
        layout()
    }
    @objc private func language(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        state.locale = id
    }
    @objc private func switchScope() { state.allDisplays.toggle() }
    @objc private func switchHistory() { state.remember.toggle() }
    @objc private func toggleAutoApprove() { state.setAutoApprove(!state.autoApprove) }
    @objc private func toggleMonitor() { state.setShowMonitor(!state.showMonitor) }
    @objc private func toggleBackgroundAX() { state.setBackgroundAX(!state.backgroundAX) }
    @objc private func selectEffort(_ sender: NSMenuItem) {
        if let value = sender.representedObject as? String { state.effort = value }
    }
    @objc private func settings() {
        let alert = NSAlert()
        alert.messageText = "Basalt Realtime"
        let connection = ConnectionPicker()
        connection.addItems(withTitles: ["本机端口（可用 SSH 转发）", "配对直连（局域网 / VPN）"])
        connection.selectItem(at: Pairing.address == nil ? 0 : 1)
        let pairing = NSSecureTextField()
        pairing.placeholderString = Pairing.address.map { "已配对 \($0) · 留空保留" } ?? "粘贴 GPU 端的 ad1 配对码"
        pairing.cell?.usesSingleLineMode = true
        let address = NSTextField(string: String(state.port))
        let model = NSTextField(string: state.model)
        let instructions = NSTextView()
        instructions.isRichText = false
        instructions.font = .systemFont(ofSize: 13)
        instructions.string = state.context
        instructions.isAutomaticQuoteSubstitutionEnabled = false
        instructions.textContainerInset = NSSize(width: 5, height: 5)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = instructions
        func keyPicker(_ suffix: String, _ selected: String) -> NSPopUpButton {
            let picker = NSPopUpButton()
            picker.addItems(withTitles: Self.modifiers.map { $0.1 + suffix })
            if !selected.isEmpty { picker.selectItem(withTitle: selected + suffix) }
            return picker
        }
        let launcher = keyPicker("Space", shortcutTitle)
        let stop = keyPicker(".", stopTitle)
        address.placeholderString = "8080"
        model.placeholderString = "Qwen4-35B-A3B"
        let form = NSGridView(views: [[NSTextField(labelWithString: "连接"), connection],
                                      [NSTextField(labelWithString: "配对码"), pairing],
                                      [NSTextField(labelWithString: "本机端口"), address],
                                      [NSTextField(labelWithString: "模型"), model],
                                      [NSTextField(labelWithString: "显示或隐藏"), launcher],
                                      [NSTextField(labelWithString: "停止并隐藏"), stop],
                                      [NSTextField(labelWithString: "自定义指令"), scroll]])
        form.frame.size = NSSize(width: 414, height: 312)
        form.column(at: 1).width = 314
        form.row(at: 6).height = 110
        connection.bindRows(in: form)
        instructions.frame.size = NSSize(width: 250, height: 108)
        instructions.autoresizingMask = [.width]
        instructions.textContainer?.widthTracksTextView = true
        alert.accessoryView = form
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        while alert.runModal() == .alertFirstButtonReturn {
            let name = model.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if instructions.string.utf8.count > 32 << 10 {
                alert.informativeText = "自定义指令不能超过 32 KiB。"
                continue
            }
            let direct = connection.indexOfSelectedItem == 1
            if let port = direct ? state.port : Int(address.stringValue), (1...65535).contains(port), (1...256).contains(name.utf8.count) {
                do {
                    if direct {
                        if !pairing.stringValue.isEmpty || Pairing.address == nil {
                            try Pairing(pairing.stringValue).save()
                        }
                    } else if Pairing.address != nil {
                        try Pairing.forget()
                    }
                } catch {
                    alert.informativeText = error.localizedDescription
                    continue
                }
                state.port = port
                state.model = name
                UserDefaults.standard.set(port, forKey: "serverPort")
                UserDefaults.standard.set(name, forKey: "serverModel")
                state.context = instructions.string
                UserDefaults.standard.set(Self.modifiers[launcher.indexOfSelectedItem].1, forKey: "launcherModifier")
                UserDefaults.standard.set(Self.modifiers[stop.indexOfSelectedItem].1, forKey: "stopModifier")
                setShortcuts()
                state.stop()
                break
            }
            alert.informativeText = "请检查端口和模型名称。"
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        @discardableResult
        func add(_ title: String, _ action: Selector?, enabled: Bool = true) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled && action != nil
            return item
        }
        let editable = !state.active && state.mode != .dictating && state.mode != .confirm
        add("Basalt Realtime   ·   \(state.serverLabel)", nil)
        let key = shortcutTitle.isEmpty ? "" : "   \(shortcutTitle)Space"
        add((shown ? "隐藏并停止" : "显示输入条") + key, #selector(toggle))
        if state.active || state.isPractice || !editable {
            add("结束任务", #selector(stop))
            if !stopTitle.isEmpty { add("停止并隐藏   \(stopTitle).", #selector(hideFromMenu)) }
        }
        add("红色按钮演示", #selector(demo), enabled: editable)
        menu.addItem(.separator())
        add("共享显示器", nil)
        for screen in NSScreen.screens {
            guard let id = screen.displayID else { continue }
            let item = add(screen.localizedName, #selector(selectDisplay(_:)), enabled: editable)
            item.representedObject = id
            item.state = id == state.displayID ? .on : .off
        }
        add("同时共享其他显示器", #selector(switchScope), enabled: editable)
            .state = state.allDisplays ? .on : .off
        menu.addItem(.separator())
        let gauge = add("推理强度 · \(state.effort)", nil)
        let choices = NSMenu()
        choices.autoenablesItems = false
        for value in ["none", "low", "high", "max"] {
            let item = choices.addItem(withTitle: value, action: #selector(selectEffort(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = value == state.effort ? .on : .off
        }
        gauge.submenu = choices
        gauge.isEnabled = editable
        add("保存并引用最近任务", #selector(switchHistory), enabled: editable)
            .state = state.remember ? .on : .off
        add("普通任务自动允许动作", #selector(toggleAutoApprove), enabled: !state.live)
            .state = state.autoApprove && !state.live ? .on : .off
        add("实时状态窗", #selector(toggleMonitor)).state = state.showMonitor ? .on : .off
        add("后台操作（AX，不移动光标）", #selector(toggleBackgroundAX))
            .state = state.backgroundAX ? .on : .off
        menu.addItem(.separator())
        for (tag, title) in [("zh-CN", "听写 · 普通话"), ("en-US", "听写 · English"),
                             ("sensevoice", "听写 · 本机 SenseVoice")] {
            let item = add(title, #selector(language(_:)), enabled: editable)
            item.representedObject = tag
            item.state = state.locale == tag ? .on : .off
        }
        add("连接、快捷键与指令…", #selector(settings), enabled: editable)
        add("检查引擎连接", #selector(checkConnection), enabled: editable)
        menu.addItem(.separator())
        add("退出 Basalt Realtime", #selector(quit))
    }

    @objc private func hideFromMenu() { hide() }
}

@main
enum BasaltRealtime {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--pair-stdin") {
            do {
                try Pairing(readLine() ?? "").save()
                UserDefaults.standard.synchronize()
                return
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = Application()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
