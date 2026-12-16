import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - Accessibility inspection: pure line tree values (unit-testable without AX) + AX traversal

struct InspectionNode: Equatable {
    let role: String
    let subrole: String?
    let label: String
    let value: String?
    let focused: Bool
    let frame: CGRect
    let children: [InspectionNode]

    init(role: String, subrole: String? = nil, label: String = "", value: String? = nil,
         focused: Bool = false, frame: CGRect = .null, children: [InspectionNode] = []) {
        self.role = role
        self.subrole = subrole
        self.label = label
        self.value = value
        self.focused = focused
        self.frame = frame
        self.children = children
    }
}

struct InspectionLine: Equatable {
    let role: String
    let label: String
    let cx: Int
    let cy: Int
    let focused: Bool
    let secure: Bool
    let value: String?
    let depth: Int

    /// Diff identity: short role + label + center bucket (8 px).
    var identity: String {
        "\(role)\u{1F}\(label)\u{1F}\(cx / 8),\(cy / 8)"
    }

    var text: String {
        let indent = String(repeating: "  ", count: depth)
        if secure {
            return indent + "\(role) [secure] [\(cx),\(cy)]" + (focused ? " focused" : "")
        }
        var line = indent + "\(role) \"\(Inspection.escape(label))\" [\(cx),\(cy)]"
        if focused { line += " focused" }
        if let value, !value.isEmpty { line += " value=\"\(Inspection.escape(value))\"" }
        return line
    }
}

struct InspectionResult: Equatable {
    let tree: String
    let mode: String
    let truncated: Bool
}

enum Inspection {
    static let defaultDepth = 8
    static let defaultLineBudget = 80
    static let maxDepth = 24
    static let maxLineBudget = 2000
    static let labelLimit = 120
    static let valueLimit = 80
    static let bucket = 8

    private static let roleNames: [String: String] = [
        "AXButton": "btn", "AXStaticText": "txt", "AXTextField": "field", "AXTextArea": "area",
        "AXCheckBox": "check", "AXRadioButton": "radio", "AXMenuItem": "menuitem",
        "AXMenuBarItem": "menuitem", "AXMenu": "menu", "AXMenuBar": "menu",
        "AXPopUpButton": "popup", "AXMenuButton": "popup", "AXLink": "link", "AXImage": "image",
        "AXWindow": "window", "AXGroup": "group", "AXScrollArea": "scroll", "AXRow": "row",
        "AXCell": "cell", "AXTable": "table", "AXOutline": "outline", "AXSlider": "slider",
        "AXTabGroup": "tabgroup", "AXTab": "tab", "AXToolbar": "toolbar",
        "AXDisclosureTriangle": "disclosure", "AXComboBox": "combo", "AXList": "list",
        "AXWebArea": "webarea",
    ]

    static func shortRole(_ role: String) -> String { roleNames[role] ?? role }

    static func isSecure(role: String?, subrole: String?) -> Bool {
        [role ?? "", subrole ?? ""].contains {
            $0.localizedCaseInsensitiveContains("secure") || $0.localizedCaseInsensitiveContains("password")
        }
    }

    /// Existing security gate: only non-empty, non-secure roles may be described.
    static func allowed(role: String?, subrole: String?) -> Bool {
        guard let role, !role.isEmpty else { return false }
        return !isSecure(role: role, subrole: subrole)
    }

    static func editable(_ role: String, subrole: String? = nil) -> Bool {
        ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) || subrole == "AXSearchField"
    }

    /// Collapse whitespace/control characters to single spaces and truncate.
    static func clean(_ raw: String, limit: Int) -> String {
        var result = ""
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            if scalar.properties.isWhitespace || CharacterSet.controlCharacters.contains(scalar) {
                if !result.isEmpty { pendingSpace = true }
                continue
            }
            if pendingSpace { result.append(" "); pendingSpace = false }
            result.unicodeScalars.append(scalar)
            if result.count >= limit { break }
        }
        return result
    }

    static func escape(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "\\": result += "\\\\"
            case "\"": result += "\\\""
            default: result.append(character)
            }
        }
        return result
    }

    static func valueText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let text = clean(raw, limit: valueLimit)
        return text.isEmpty ? nil : text
    }

    /// Convert `inspect.bounds` (0...1000 over the active display) to a global
    /// display-point rectangle. [0,0,1000,1000] is the whole active display.
    static func filterRect(_ bounds: [Int]?, display: CGRect) -> CGRect? {
        let values = bounds ?? [0, 0, 1000, 1000]
        guard values.count == 4, values.allSatisfy({ (0...1000).contains($0) }),
              values[0] < values[2], values[1] < values[3],
              display.width > 0, display.height > 0 else { return nil }
        let x1 = display.minX + display.width * CGFloat(values[0]) / 1000
        let y1 = display.minY + display.height * CGFloat(values[1]) / 1000
        let x2 = display.minX + display.width * CGFloat(values[2]) / 1000
        let y2 = display.minY + display.height * CGFloat(values[3]) / 1000
        return CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
    }

    /// Element center in unified 0...1000 coordinates over the FULL composite
    /// image (including any thumbnail column). `display` is the active display
    /// in global desktop points and `picture` is its pixel rectangle inside the
    /// canvas `frame.layout.size`.
    static func pictureCenter(of rect: CGRect, display: CGRect, picture: CGRect,
                              canvas: CGSize) -> (x: Int, y: Int) {
        let x = min(max(rect.midX, display.minX), display.maxX - 1)
        let y = min(max(rect.midY, display.minY), display.maxY - 1)
        let px = picture.minX + (x - display.minX) * (picture.width - 1) / max(1, display.width - 1)
        let py = picture.minY + (y - display.minY) * (picture.height - 1) / max(1, display.height - 1)
        let nx = (px * 1000 / max(1, canvas.width - 1)).rounded()
        let ny = (py * 1000 / max(1, canvas.height - 1)).rounded()
        return (min(max(Int(nx), 0), 1000), min(max(Int(ny), 0), 1000))
    }

    /// Depth-first pre-order traversal with depth and line budgets. A secure
    /// element is one opaque `field [secure]` line: no label, value or children.
    static func render(root: InspectionNode?, filter: CGRect, depth: Int, lineBudget: Int,
                       display: CGRect, picture: CGRect,
                       canvas: CGSize) -> (lines: [InspectionLine], truncated: Bool) {
        guard let root, lineBudget > 0 else { return ([], false) }
        var lines = [InspectionLine]()
        var truncated = false
        var stopped = false

        func visit(_ node: InspectionNode, _ level: Int) {
            if stopped { return }
            let rect = node.frame
            let hasFrame = rect.width > 0 && rect.height > 0
                && rect.minX.isFinite && rect.minY.isFinite && rect.maxX.isFinite && rect.maxY.isFinite
            if hasFrame {
                guard rect.intersects(filter) else { return }
                if lines.count >= lineBudget {
                    truncated = true
                    stopped = true
                    return
                }
                let center = pictureCenter(of: rect, display: display, picture: picture, canvas: canvas)
                if isSecure(role: node.role, subrole: node.subrole) {
                    lines.append(InspectionLine(role: "field", label: "", cx: center.x, cy: center.y,
                                                focused: node.focused, secure: true, value: nil, depth: level))
                    return
                }
                let label = clean(node.label, limit: labelLimit)
                let value = editable(node.role, subrole: node.subrole) ? nil : valueText(node.value)
                lines.append(InspectionLine(role: shortRole(node.role), label: label, cx: center.x,
                                            cy: center.y, focused: node.focused, secure: false,
                                            value: value, depth: level))
            }
            if level >= depth {
                if !node.children.isEmpty { truncated = true }
                return
            }
            for child in node.children {
                visit(child, level + 1)
                if stopped { return }
            }
        }

        visit(root, 0)
        return (lines, truncated)
    }

    static func fullTree(_ lines: [InspectionLine]) -> String {
        lines.map(\.text).joined(separator: "\n")
    }

    static func packet(_ lines: [InspectionLine], baseline: [InspectionLine]?, truncated: Bool)
        -> (result: InspectionResult, baseline: [InspectionLine]) {
        let limit = 16 << 10
        var bytes = 0
        var included = [InspectionLine]()
        for line in lines {
            bytes += line.text.utf8.count + (included.isEmpty ? 0 : 1)
            if bytes > limit { break }
            included.append(line)
        }
        let limited = truncated || included.count != lines.count
        if let baseline, !limited {
            let delta = diff(baseline: baseline, current: included)
            if delta.utf8.count <= limit {
                return (InspectionResult(tree: delta, mode: "diff", truncated: false), included)
            }
        }
        // A partial diff could invent deletions. Replace the baseline with exactly what was sent.
        return (InspectionResult(tree: fullTree(included), mode: "full", truncated: limited), included)
    }

    /// Current lines are prefixed `+` (new) or ` ` (unchanged); baseline lines
    /// left unmatched (in baseline order) are appended with a `-` prefix.
    static func diff(baseline: [InspectionLine], current: [InspectionLine]) -> String {
        var remaining: [String: Int] = [:]
        for line in baseline { remaining[line.identity, default: 0] += 1 }
        var output = [String]()
        output.reserveCapacity(current.count + baseline.count)
        for line in current {
            if let count = remaining[line.identity], count > 0 {
                remaining[line.identity] = count - 1
                output.append(" " + line.text)
            } else {
                output.append("+" + line.text)
            }
        }
        for line in baseline {
            if let count = remaining[line.identity], count > 0 {
                remaining[line.identity] = count - 1
                output.append("-" + line.text)
            }
        }
        return output.joined(separator: "\n")
    }
}

@MainActor
extension Desktop {
    func isProtected(_ focus: AXUIElement?) -> Bool {
        guard let focus else { return false }
        var role: CFTypeRef?, subrole: CFTypeRef?
        AXUIElementSetMessagingTimeout(focus, 0.08)
        guard AXUIElementCopyAttributeValue(focus, kAXRoleAttribute as CFString, &role) == .success else { return true }
        let result = AXUIElementCopyAttributeValue(focus, kAXSubroleAttribute as CFString, &subrole)
        guard result == .success || result == .attributeUnsupported || result == .noValue else { return true }
        return !Inspection.allowed(role: role as? String, subrole: subrole as? String)
    }

    // Capture both identities in the same AX request. Reading AXWindow later on
    // an old focus can silently resolve to a new window in the same process.
    func focusedTarget(_ pid: pid_t) -> (focus: AXUIElement?, window: AXUIElement?) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        var values: CFArray?
        let keys = [kAXFocusedUIElementAttribute, kAXFocusedWindowAttribute] as CFArray
        guard AXUIElementCopyMultipleAttributeValues(app, keys, [], &values) == .success,
              let items = values as? [CFTypeRef], items.count == 2 else { return (nil, nil) }
        func element(_ value: CFTypeRef) -> AXUIElement? {
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        return (element(items[0]), element(items[1]))
    }

    nonisolated static func sameElement(_ original: CFTypeRef?, _ latest: CFTypeRef?, _ current: CFTypeRef?) -> Bool {
        guard let original, let latest, let current else { return false }
        return CFEqual(original, latest) && CFEqual(original, current)
    }

    func bounds(_ element: AXUIElement) -> CGRect? {
        AXUIElementSetMessagingTimeout(element, 0.08)
        var values: CFArray?
        let attributes = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, .stopOnError, &values) == .success,
              let items = values as? [CFTypeRef], items.count == 2,
              items.allSatisfy({ CFGetTypeID($0) == AXValueGetTypeID() }) else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(items[0] as! AXValue, .cgPoint, &origin),
              AXValueGetValue(items[1] as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    func focusBounds(_ focus: AXUIElement) -> CGRect? {
        if let rect = bounds(focus) { return rect }
        // Some controls expose no geometry. Only use their own AXWindow as fallback.
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focus, kAXWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return bounds(window as! AXUIElement)
    }

    // MARK: - v2 inspection

    // Only invoked for the approved inspect command. Read roles, labels and (for
    // non-editable, non-secure nodes) values; secure elements stay opaque.
    func inspect(_ frame: DesktopFrame, action: AgentAction) throws -> InspectionResult {
        try Task.checkCancellation()
        guard action.type == "inspect" else { throw DesktopFailure("无法执行此操作") }
        guard let window = frame.window, frame.focus != nil else {
            throw DesktopFailure("采集画面时无法确认前台窗口")
        }
        func check() throws {
            guard AXIsProcessTrusted(), isCurrent(frame), CGPreflightScreenCaptureAccess(),
                  latest?.frontmost == frame.frontmost, frame.frontmost != getpid(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == frame.frontmost,
                  !IsSecureEventInputEnabled() else {
                throw DesktopFailure("无法确认当前共享窗口或安全输入状态")
            }
            let target = focusedTarget(frame.frontmost)
            guard Self.sameElement(window, latest?.window, target.window),
                  Self.sameElement(frame.focus, latest?.focus, target.focus) else {
                throw DesktopFailure("前台窗口或安全输入状态已改变")
            }
        }
        func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, name as CFString, &result) == .success else { return nil }
            return result
        }
        try check()
        guard let windowBounds = bounds(window), frame.includesFocus(windowBounds),
              attribute(window, kAXMinimizedAttribute) as? Bool != true else {
            throw DesktopFailure("前台窗口不在当前共享显示器内")
        }
        guard let filter = Inspection.filterRect(action.bounds, display: frame.display) else {
            throw DesktopFailure("检查范围无效")
        }
        let display = frame.display
        let picture = frame.layout.active.picture
        let maxDepth = min(max(0, action.depth ?? Inspection.defaultDepth), Inspection.maxDepth)
        let lineBudget = min(max(1, action.lineBudget ?? Inspection.defaultLineBudget), Inspection.maxLineBudget)
        let buildDepth = min(maxDepth + 1, Inspection.maxDepth)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.25
        var nodeCount = 0
        let nodeCap = 512
        var limited = false

        func snapshot(_ node: AXUIElement, depth: Int) -> InspectionNode? {
            if nodeCount >= nodeCap || ProcessInfo.processInfo.systemUptime >= deadline {
                limited = true
                return nil
            }
            nodeCount += 1
            AXUIElementSetMessagingTimeout(node, 0.05)
            var pid: pid_t = 0
            guard AXUIElementGetPid(node, &pid) == .success, pid == frame.frontmost,
                  attribute(node, kAXHiddenAttribute) as? Bool != true,
                  let role = attribute(node, kAXRoleAttribute) as? String else { return nil }
            let subrole = attribute(node, kAXSubroleAttribute) as? String
            let secure = Inspection.isSecure(role: role, subrole: subrole)
            if !secure && !Inspection.allowed(role: role, subrole: subrole) { return nil }
            let rect = bounds(node)
            if let rect {
                guard rect.width > 0, rect.height > 0,
                      rect.intersects(filter), rect.intersects(windowBounds) else { return nil }
            } else if depth == 0 {
                return nil
            }
            let label: String
            let value: String?
            if secure {
                // Never read a label, value or descendant of a secure element.
                label = ""
                value = nil
            } else {
                label = (attribute(node, kAXTitleAttribute) as? String)
                    ?? (attribute(node, kAXDescriptionAttribute) as? String) ?? ""
                value = Inspection.editable(role, subrole: subrole) ? nil : Self.stringValue(
                    attribute(node, kAXValueAttribute))
            }
            var children = [InspectionNode]()
            if !secure, depth < buildDepth {
                for key in [kAXVisibleChildrenAttribute, kAXChildrenAttribute] {
                    var values: CFArray?
                    guard AXUIElementCopyAttributeValues(node, key as CFString, 0, 256, &values) == .success,
                          let items = values as? [CFTypeRef] else { continue }
                    for item in items where CFGetTypeID(item) == AXUIElementGetTypeID() {
                        if let child = snapshot(item as! AXUIElement, depth: depth + 1) {
                            children.append(child)
                        }
                    }
                    break
                }
            }
            return InspectionNode(role: role, subrole: subrole, label: label, value: value,
                                  focused: attribute(node, kAXFocusedAttribute) as? Bool == true,
                                  frame: rect ?? .null, children: children)
        }

        let root = snapshot(window, depth: 0)
        guard bounds(window) == windowBounds else { throw DesktopFailure("窗口已改变") }
        try check()

        let rendered = Inspection.render(root: root, filter: filter, depth: maxDepth,
                                         lineBudget: lineBudget, display: display, picture: picture,
                                         canvas: frame.layout.size)
        let truncated = rendered.truncated || limited
        let requested = action.mode ?? "full"
        let baseline = inspectionBaselineGeneration == frame.generation ? inspectionBaseline : nil
        let packet = Inspection.packet(rendered.lines, baseline: requested == "diff" ? baseline : nil,
                                       truncated: truncated)
        inspectionBaseline = packet.baseline
        inspectionBaselineGeneration = frame.generation
        return packet.result
    }

    nonisolated static func stringValue(_ value: CFTypeRef?) -> String? {
        guard let value else { return nil }
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        if let attributed = value as? NSAttributedString { return attributed.string }
        return nil
    }
}
