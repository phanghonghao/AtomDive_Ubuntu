import Foundation

/// A hypothesis replaces the previous text of this utterance. Preparation
/// never accepts an app name, URL, address or keystroke from the model.
struct LiveSpeech {
    static let apps = [
        "Mail": "/System/Applications/Mail.app", "Notes": "/System/Applications/Notes.app",
        "Calendar": "/System/Applications/Calendar.app", "Contacts": "/System/Applications/Contacts.app",
        "Reminders": "/System/Applications/Reminders.app", "Safari": "/Applications/Safari.app",
        "Finder": "/System/Library/CoreServices/Finder.app",
    ]

    struct Intent: Equatable {
        var app: String?
        var draft = false
        var recipient: String?
        var needsName: Bool {
            guard let recipient else { return false }
            return ["老师", "教授", "导师", "同事", "老板", "teacher", "professor", "boss"].contains(recipient)
        }
        var stop = false
        var correction = false

        init(_ text: String) {
            let normalized = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
            let zh = normalized.filter { !$0.isWhitespace }
            func matches(_ pattern: String) -> Bool { normalized.range(of: pattern, options: .regularExpression) != nil }
            stop = ["停", "别动", "取消", "够了"].contains(normalized)
                || ["停一下", "先别动", "停止", "停下", "暂停", "算了", "取消任务", "取消发送",
                    "别发", "不要发", "不要点", "别点", "别按", "不要按", "不要提交", "别提交",
                    "别删", "不要删", "别付款", "不要付款", "别支付", "不要支付"]
                    .contains(where: zh.contains)
                || matches(#"\b(?:stop|pause|cancel|(?:don['’]?t|do not)\s+(?:send|click|press|submit|delete|pay))\b"#)
            correction = ["改成", "改为", "不对", "说错了", "不是", "instead", "actually", "scratch that"]
                .contains(where: normalized.contains)
            guard !stop, !correction else { return }
            guard !["别", "不", "取消", "无需", "先等"].contains(where: zh.contains),
                  !matches(#"\b(no|not|never|don['’]?t|cancel|avoid|stop|without)\b"#) else { return }

            let choices = [("Mail", "邮箱|邮件|收件箱|mail|inbox"), ("Notes", "备忘录|notes"),
                           ("Calendar", "日历|calendar"), ("Safari", "safari"),
                           ("Contacts", "通讯录|contacts"), ("Reminders", "提醒事项|reminders"),
                           ("Finder", "访达|finder")]
            for (name, aliases) in choices {
                let prefix = #"(?:打开|去|进入|切到|切换到|启动|调出|\b(?:open|launch|go to|switch to)\s+(?:my |the |apple )?)\s*"#
                if matches(prefix + "(?:" + aliases + ")(?![a-z])") {
                    app = name
                    break
                }
            }
            if (app == "Mail" || app == nil) &&
                (zh.contains(#/(?:写|起草|新建|草拟)(?:一?封|一份|个)?(?:邮件|电子邮件)/#)
                 || matches(#"\b(?:draft|compose|write) (?:an? |a new )?(?:e-?mail|mail)\b"#)) {
                app = "Mail"
                draft = true
            }
            if app == "Mail" {
                // Keep the same contact through "给老师", "给老师，写" and "给老师写封邮件".
                if let match = zh.firstMatch(of: #/(?:给|向)([^，。！？,、；;写]{1,16}?)(?:[，。！？,、；;]*(?:写|起草|新建|草拟)|$)/#) {
                    recipient = String(match.1)
                } else if let match = normalized.firstMatch(of: #/(?:e-?mail|mail) to (?:my |the )?([a-z'-]+(?: (?!(?:asking|about)\b)[a-z'-]+)?)/#) {
                    // Partial speech can omit the comma in "my professor, asking ...".
                    recipient = String(match.1)
                }
            }
        }
    }

    private(set) var revision = 0
    private(set) var text = ""
    private(set) var final = false
    private(set) var intent = Intent("")
    private(set) var question: String?
    private(set) var recipientQuery: String?
    private var prepared = Set<String>()
    private var prefix = ""
    private var spoken = ""
    private var clarified = false

    /// Apple Speech can end a recognition request in the middle of a task.
    /// Freeze the previous segment once, not once per partial transcript.
    mutating func beginUtterance() {
        prefix = final ? spoken : ""
    }

    func request(_ words: String) -> String {
        if words.isEmpty { return spoken }
        let base = question ?? prefix
        if base.isEmpty || words.hasPrefix(base) { return words }
        return base + "\n" + words
    }

    private func recipientReply(_ segment: String) -> String? {
        let reply = segment.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        guard !reply.isEmpty else { return nil }
        if reply.contains("@") { return reply }
        let content = #"(?:主题|标题|开头|内容|正文|落款|告诉|询问|写上|问一下|关于|subject|body|tell|ask|about)"#
        guard reply.lowercased().range(of: content, options: .regularExpression) == nil else { return nil }
        return reply
    }

    mutating func update(_ words: String, final: Bool, address: String? = nil) -> [String: Any]? {
        let segment = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !segment.isEmpty || (address != nil && !text.isEmpty) else { return nil }
        let answer = question != nil
        let spoken = request(segment)
        var words = spoken
        if let address { words += "\nSelected recipient: " + address }
        guard words.utf8.count <= 8192, words != text || final != self.final else { return nil }
        revision += 1
        self.spoken = spoken
        text = words
        intent = Intent(spoken)
        recipientQuery = answer ? recipientReply(segment) : intent.recipient
        let resolved = address != nil || (answer && recipientQuery != nil && recipientQuery != intent.recipient)
        let clarify = intent.draft && intent.needsName && !resolved && !clarified
        if final {
            question = clarify ? words : nil
            if resolved { clarified = true }
        }
        self.final = final && !clarify
        var fields: [String: Any] = ["type": "input.speech", "text": words, "revision": revision, "final": self.final]
        if let app = intent.app { fields["prepare"] = app }
        if intent.draft { fields["draft"] = true }
        return fields
    }

    func allows(_ action: AgentAction) -> Bool {
        if action.type == "mail_draft" { return intent.draft && !prepared.contains(action.type) }
        guard action.type == "open_app", let name = action.name, Self.apps[name] != nil else { return false }
        return name == intent.app && !prepared.contains(name)
    }

    func permitsRoutine(revision: Int, utterance: String) -> Bool {
        self.revision == revision && final && utterance.isEmpty
    }

    static func singleStep(_ action: AgentAction) -> Bool {
        action.type != "seq" && (action.type != "type" ||
            action.text?.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil)
    }

    mutating func completed(_ action: AgentAction) {
        if allows(action) { prepared.insert(action.name ?? action.type) }
    }

    mutating func endTurn() {
        prefix = ""
        spoken = ""
        clarified = false
        text = ""
        final = false
        intent = Intent("")
        question = nil
        recipientQuery = nil
        prepared.removeAll()
    }
}
