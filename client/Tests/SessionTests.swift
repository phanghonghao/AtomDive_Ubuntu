import AppKit

// Compile with all client sources except the application entry point.
@main
struct SessionTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        let picker = ConnectionPicker()
        picker.addItems(withTitles: ["Loopback", "Paired"])
        let form = NSGridView(views: [[picker], [NSSecureTextField()], [NSTextField()]])
        picker.bindRows(in: form)
        precondition(form.row(at: 1).isHidden && !form.row(at: 2).isHidden)
        for index in [1, 0] {
            picker.selectItem(at: index)
            precondition(picker.sendAction(picker.action, to: picker.target))
            precondition(form.row(at: 1).isHidden == (index == 0))
            precondition(form.row(at: 2).isHidden == (index == 1))
        }

        let state = Companion()
        let original = state.autoApprove
        state.setFewerPrompts(true)
        precondition(!state.fewerPrompts)
        state.startLive()
        precondition(state.live && state.mode == .confirm && !state.fewerPrompts)
        state.setFewerPrompts(true)
        precondition(state.fewerPrompts)
        state.pause()
        precondition(!state.fewerPrompts && state.mode == .paused)
        state.retry()
        precondition(state.live && state.mode == .confirm && !state.fewerPrompts)
        state.setFewerPrompts(true)
        precondition(state.fewerPrompts)
        state.stop()
        precondition(!state.fewerPrompts && !state.live && original == state.autoApprove)
        print("PASS: connection fields and per-session Live approvals")
    }
}
