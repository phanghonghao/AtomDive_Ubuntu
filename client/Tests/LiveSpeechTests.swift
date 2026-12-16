import Foundation

@main
struct LiveSpeechTests {
    static func main() {
        var live = LiveSpeech()
        let open = AgentAction(type: "open_app", name: "Mail")
        let draft = AgentAction(type: "mail_draft")
        precondition(!live.allows(open))
        precondition(live.update("去邮箱", final: false)?["prepare"] as? String == "Mail")
        precondition(LiveSpeech.Intent("去邮箱里给老师").recipient == "老师")
        precondition(live.allows(open) && !live.allows(draft))
        precondition(!live.allows(AgentAction(type: "open_app", name: "/Applications/Mail.app")))
        precondition(live.update("去邮箱", final: false) == nil)
        live.completed(open)
        let fields = live.update("去邮箱里给老师写封邮件", final: false)
        precondition(fields?["draft"] as? Bool == true && !live.allows(open) && live.allows(draft))
        live.completed(draft)
        precondition(live.update("去邮箱里给老师写封邮件", final: true)?["revision"] as? Int == 3)
        precondition(!live.final && live.question != nil && live.intent.recipient == "老师")
        precondition(!live.allows(open) && !live.allows(draft))
        let clarified = live.update("李老师", final: true, address: "li@example.org")
        precondition(live.final && live.question == nil)
        let revision = live.revision
        precondition(live.permitsRoutine(revision: revision, utterance: ""))
        precondition(!live.permitsRoutine(revision: revision, utterance: "换成"))
        precondition((clarified?["text"] as? String)?.contains("写封邮件\n李老师\nSelected recipient: li@example.org") == true)
        live.endTurn()
        precondition(!live.permitsRoutine(revision: revision, utterance: ""))
        precondition(live.update("Open Mail", final: false)?["revision"] as? Int == 5)
        precondition(live.allows(open))
        live.endTurn()
        _ = live.update("去邮箱里", final: true)
        precondition(!live.permitsRoutine(revision: revision, utterance: ""))
        live.completed(open)
        live.beginUtterance()
        _ = live.update("给张", final: false)
        _ = live.update("给张老师写封邮件", final: true)
        precondition(live.text == "去邮箱里\n给张老师写封邮件")
        precondition(!live.allows(open) && live.allows(draft))
        live.completed(draft)
        live.beginUtterance()
        precondition(live.update("", final: true) == nil)
        _ = live.update("", final: true, address: "zhang@example.org")
        precondition(live.text == "去邮箱里\n给张老师写封邮件\nSelected recipient: zhang@example.org")
        precondition(!live.allows(open) && !live.allows(draft))
        live.endTurn()
        _ = live.update("去邮箱给老师写封邮件", final: true)
        live.beginUtterance()
        _ = live.update("", final: true, address: "li@example.org")
        precondition(live.text == "去邮箱给老师写封邮件\nSelected recipient: li@example.org")
        precondition(live.question == nil && live.final)
        for phrase in ["去邮箱里给老师", "去邮箱里给老师写", "去邮箱里给老师写封", "去邮箱里给老师，写封邮件"] {
            precondition(LiveSpeech.Intent(phrase).recipient == "老师", phrase)
        }
        for opening in ["去邮箱里给老师", "去邮箱里给老师，", "去邮箱里给老师。"] {
            live.endTurn()
            _ = live.update(opening, final: true)
            live.beginUtterance()
            _ = live.update("写封邮件", final: true)
            precondition(live.question != nil && !live.final && live.intent.needsName, opening)
            live.beginUtterance()
            _ = live.update("主题是考试时间", final: true)
            precondition(live.question != nil && !live.final && live.recipientQuery == nil)
            live.beginUtterance()
            _ = live.update("张老师", final: true)
            precondition(live.question == nil && live.final && live.recipientQuery == "张老师")
            precondition(live.text.contains("主题是考试时间"))
        }
        live.endTurn()
        _ = live.update("去邮箱里给老师", final: true, address: "li@example.org")
        live.beginUtterance()
        _ = live.update("写封邮件", final: true, address: "li@example.org")
        precondition(live.text == "去邮箱里给老师\n写封邮件\nSelected recipient: li@example.org")
        precondition(live.final && live.question == nil)
        live.endTurn()
        _ = live.update("改成备忘录", final: false)
        precondition(!live.allows(open) && !live.allows(draft) && !live.text.contains("@"))
        precondition(LiveSpeech.Intent("open notes").app == "Notes")
        precondition(LiveSpeech.Intent("Open Mail and draft an email").draft)
        let email = "Open Mail and write an email to my professor"
        for suffix in ["", " asking", " asking if we could meet", ", asking if we could meet", " about my project"] {
            precondition(LiveSpeech.Intent(email + suffix).recipient == "professor", suffix)
        }
        precondition(LiveSpeech.Intent(email + " Lee asking if we could meet").recipient == "professor lee")
        live.endTurn()
        _ = live.update(email + " asking if we could meet", final: true)
        precondition(live.question != nil && !live.final)
        for word in ["我的邮箱地址", "不要打开邮箱", "don't open mail", "open mailboxer", "不是邮箱", "邮箱"] {
            precondition(LiveSpeech.Intent(word).app == nil, word)
        }
        for word in ["暂停", "去邮箱里，停一下", "不要发送", "先别发", "先别点发送", "不要按", "别点击",
                     "取消发送", "别删", "先不要删除", "不要付款", "别支付", "Please stop", "Don't send",
                     "Don't click", "don't delete", "Do not delete it", "Don’t pay", "do not pay"] {
            precondition(LiveSpeech.Intent(word).stop, word)
        }
        for word in ["删除邮件", "查看付款记录", "delete the draft", "show payments", "don't delay"] {
            precondition(!LiveSpeech.Intent(word).stop, word)
        }
        for value in ["ok\r", "\n", "to\tbody", "a\u{2028}b"] {
            precondition(!LiveSpeech.singleStep(AgentAction(type: "type", text: value)))
        }
        precondition(LiveSpeech.singleStep(AgentAction(type: "type", text: "老师您好！")))
        print("PASS: Live prefixes, one-shot preparations, corrections, stop, single-step approval")
    }
}
