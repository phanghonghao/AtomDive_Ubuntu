import Foundation

/// The v2 action vocabulary shared by the model schema and the Swift client.
///
/// Coordinates are normalized 0...1000 over the active display. The server
/// normalizes every point action before it emits `action.created`, so the client
/// only ever sees `click`/`click_ex`/`move`/`drag`/`scroll`/`confirm` without a
/// `space` field. `inspect` additionally carries the server-added depth,
/// line_budget and mode fields.
struct AgentAction: Codable, Equatable {
    let type: String
    let x: Int?
    let y: Int?
    let dy: Int?
    let text: String?
    let key: String?
    let dx: Int?
    let x1: Int?
    let y1: Int?
    let x2: Int?
    let y2: Int?
    let button: String?
    let count: Int?
    let modifiers: [String]?
    let ms: Int?
    let bounds: [Int]?
    let depth: Int?
    let lineBudget: Int?
    let mode: String?
    let target: String?
    let steps: [AgentAction]?
    let name: String?

    init(type: String, x: Int? = nil, y: Int? = nil, dy: Int? = nil, text: String? = nil,
         key: String? = nil, dx: Int? = nil, x1: Int? = nil, y1: Int? = nil, x2: Int? = nil,
         y2: Int? = nil, button: String? = nil, count: Int? = nil, modifiers: [String]? = nil,
         ms: Int? = nil, bounds: [Int]? = nil, depth: Int? = nil, lineBudget: Int? = nil,
         mode: String? = nil, target: String? = nil, steps: [AgentAction]? = nil,
         name: String? = nil) {
        self.type = type
        self.x = x
        self.y = y
        self.dy = dy
        self.text = text
        self.key = key
        self.dx = dx
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
        self.button = button
        self.count = count
        self.modifiers = modifiers
        self.ms = ms
        self.bounds = bounds
        self.depth = depth
        self.lineBudget = lineBudget
        self.mode = mode
        self.target = target
        self.steps = steps
        self.name = name
    }

    enum CodingKeys: String, CodingKey {
        case type, x, y, dy, dx, x1, y1, x2, y2, text, key, button, count, modifiers, ms, bounds
        case depth, mode, target, steps, name
        case lineBudget = "line_budget"
    }

    static let shortModifiers: Set<String> = ["cmd", "shift", "opt", "ctrl", "fn"]
    static let buttons: Set<String> = ["left", "right", "middle"]
    static let namedKeys: [String] = [
        "Enter", "Tab", "Escape", "Backspace", "Delete", "Space", "Up", "Down", "Left", "Right",
        "Home", "End", "PageUp", "PageDown",
        "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12",
    ]
    static let keys: Set<String> = Set(namedKeys)
        .union(Set("abcdefghijklmnopqrstuvwxyz0123456789".map { String($0) }))
        .union(Set(["-", "=", "[", "]", ";", "'", ",", ".", "/", "\\", "`"]))

    var needsAccessibility: Bool {
        !["screenshot", "peek", "ink", "wait", "done", "open_app", "mail_draft"].contains(type)
    }

    /// The deterministic chain vocabulary allowed inside a `seq` action.
    static let sequenceTypes: Set<String> = ["click", "click_ex", "move", "scroll", "type", "key", "hotkey"]

    private var pointInRange: Bool {
        guard let x, let y else { return false }
        return (0...1000).contains(x) && (0...1000).contains(y)
    }

    private var buttonValid: Bool {
        button.map { Self.buttons.contains($0) } ?? false
    }

    private var modifiersValid: Bool {
        guard let modifiers else { return false }
        return modifiers.count <= 4 && modifiers.allSatisfy { Self.shortModifiers.contains($0) }
            && Set(modifiers).count == modifiers.count
    }

    var valid: Bool {
        switch type {
        case "click", "move":
            return pointInRange
        case "click_ex":
            return pointInRange && buttonValid && (count == 1 || count == 2) && modifiersValid
        case "drag":
            guard let x1, let y1, let x2, let y2 else { return false }
            let start = (0...1000).contains(x1) && (0...1000).contains(y1)
            let end = (0...1000).contains(x2) && (0...1000).contains(y2)
            return start && end && buttonValid && modifiersValid
        case "scroll":
            guard let dy, let dx else { return false }
            return pointInRange && (-1000...1000).contains(dy) && (-1000...1000).contains(dx)
        case "confirm":
            guard let ms else { return false }
            return pointInRange && (200...10000).contains(ms)
        case "hotkey":
            return Self.keys.contains(key ?? "") && modifiersValid && !(modifiers ?? []).isEmpty
        case "open_app":
            guard let name else { return false }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && name.unicodeScalars.count <= 128
        case "key":
            return Self.keys.contains(key ?? "")
        case "type", "ink":
            return text.map { !$0.isEmpty && $0.unicodeScalars.count <= 512 } ?? false
        case "wait":
            return ms.map { (0...5000).contains($0) } ?? false
        case "done":
            return text.map { !$0.isEmpty && $0.unicodeScalars.count <= 1000 } ?? false
        case "seq":
            guard let steps else { return false }
            return (2...4).contains(steps.count) && steps.allSatisfy {
                Self.sequenceTypes.contains($0.type) && $0.valid
            }
        case "screenshot", "mail_draft":
            return true
        case "peek":
            return target.flatMap(UInt32.init) != nil
        case "inspect":
            guard let bounds, bounds.count == 4,
                  bounds.allSatisfy({ (0...1000).contains($0) }),
                  bounds[0] < bounds[2], bounds[1] < bounds[3] else { return false }
            if let depth, depth < 0 { return false }
            if let lineBudget, lineBudget < 1 { return false }
            if let mode, !["full", "diff"].contains(mode) { return false }
            return true
        default:
            return false
        }
    }

    private static func scaled(_ x: Int, _ y: Int, width: Int, height: Int) -> CGPoint {
        CGPoint(x: (Double(width - 1) * Double(x) / 1000).rounded(),
                y: (Double(height - 1) * Double(y) / 1000).rounded())
    }

    /// The action's single normalized anchor. `confirm` and `scroll` carry x/y too.
    func point(width: Int, height: Int) -> CGPoint? {
        if type == "seq", valid {
            return steps?.lazy.compactMap { $0.point(width: width, height: height) }.first
        }
        guard valid, ["click", "click_ex", "move", "confirm", "scroll"].contains(type),
              let x, let y else { return nil }
        return Self.scaled(x, y, width: width, height: height)
    }

    var approvalPreview: String? {
        if type == "type" || type == "ink" { return text?.debugDescription }
        guard type == "seq", let steps else { return nil }
        return steps.enumerated().map { index, step in
            let position = step.x.flatMap { x in step.y.map { "  (\(x), \($0))" } } ?? ""
            return "\(index + 1). " + (step.approvalPreview.map { "输入 \($0)" } ?? step.label) + position
        }.joined(separator: "\n")
    }

    /// Start/end points of a drag, scaled from normalized coordinates.
    func dragPoints(width: Int, height: Int) -> (start: CGPoint, end: CGPoint)? {
        guard valid, type == "drag", let x1, let y1, let x2, let y2 else { return nil }
        return (Self.scaled(x1, y1, width: width, height: height),
                Self.scaled(x2, y2, width: width, height: height))
    }

    var label: String {
        switch type {
        case "click":
            return "点击标记处"
        case "click_ex":
            var name = "点击标记处"
            if count == 2 { name = "双击标记处" }
            if button == "right" { name = count == 2 ? "右键双击标记处" : "右键点击标记处" }
            if button == "middle" { name = count == 2 ? "中键双击标记处" : "中键点击标记处" }
            let mods = modifiers ?? []
            return mods.isEmpty ? name : "\(name) · \(mods.joined(separator: "+"))"
        case "move":
            return "移动到标记处"
        case "drag":
            let base = button == "right" ? "右键拖动" : (button == "middle" ? "中键拖动" : "拖动")
            let mods = modifiers ?? []
            return mods.isEmpty ? "\(base)到目标位置" : "\(base)到目标位置 · \(mods.joined(separator: "+"))"
        case "scroll":
            return "滚动 dy=\(dy ?? 0) dx=\(dx ?? 0)"
        case "confirm":
            return "确认点击 · \(ms ?? 0) ms"
        case "type":
            return "输入「\(text ?? "")」"
        case "key":
            return "按下 \(key ?? "")"
        case "hotkey":
            return "按下 " + ((modifiers ?? []) + [key ?? ""]).joined(separator: "+")
        case "open_app":
            return "打开应用 \(name ?? "")"
        case "mail_draft":
            return "邮件 · 新建空白草稿"
        case "wait":
            return (ms ?? 0) == 0 ? "等待画面变化" : "等待 \(ms ?? 0) ms"
        case "done":
            return "完成任务"
        case "peek":
            return "切换到显示器 \(target ?? "")"
        case "inspect":
            return "读取前台窗口控件"
        case "screenshot":
            return "刷新共享画面"
        case "ink":
            return "在屏幕上标注"
        case "seq":
            return "连招: " + (steps ?? []).map { $0.label }.joined(separator: " → ")
        default:
            return "未知操作"
        }
    }
}

/// NTP-scale milliseconds: the same clock as `input_video_capture_ntp_ms`.
enum NTPClock {
    static let epochOffset: TimeInterval = 2_208_988_800

    static func milliseconds(since1970 seconds: TimeInterval) -> Int64 {
        Int64(((seconds + epochOffset) * 1000).rounded(.down))
    }

    static func now(_ date: Date = Date()) -> Int64 {
        milliseconds(since1970: date.timeIntervalSince1970)
    }
}

/// Published confirm-countdown state. `confirm` is a click that only runs after
/// explicit approval and then a cancellable countdown; the countdown timing out
/// is never an approval by itself.
struct ConfirmCountdown: Equatable {
    let id: String
    let totalMS: Int
    let remainingMS: Int

    var seconds: Double { Double(remainingMS) / 1000 }
}

@MainActor
enum ConfirmCountdownRunner {
    /// Counts down from `ms`, invoking `update` with the remaining budget.
    /// Returns `false` when the task was cancelled before the countdown ended.
    @discardableResult
    static func run(id: String, ms: Int, update: @escaping @MainActor (ConfirmCountdown) -> Void) async -> Bool {
        let total = max(0, ms)
        let deadline = ProcessInfo.processInfo.systemUptime + Double(total) / 1000
        while true {
            if Task.isCancelled { return false }
            let remaining = max(0, Int(((deadline - ProcessInfo.processInfo.systemUptime) * 1000).rounded(.up)))
            update(ConfirmCountdown(id: id, totalMS: total, remainingMS: remaining))
            if remaining == 0 { return !Task.isCancelled }
            do {
                try await Task.sleep(for: .milliseconds(min(remaining, 50)))
            } catch {
                return false
            }
        }
    }
}
