import AppKit
import SwiftUI

private let ink = Color(red: 0.045, green: 0.095, blue: 0.15)
private let accent = Color(red: 0.015, green: 0.32, blue: 0.64)

private extension View {
    @ViewBuilder
    func glassSurface(in shape: some Shape, clear: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(clear ? .clear : .regular, in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
        }
    }
}

private struct SurfaceStyle: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    func body(content: Content) -> some View {
        content
            .foregroundStyle(ink)
            .background(.white.opacity(opaque ? 0.96 : 0.4))
            .clipShape(Capsule())
            .glassSurface(in: .capsule, clear: true)
            .overlay(Capsule().strokeBorder(
                LinearGradient(colors: [.white.opacity(0.9), .white.opacity(0.18), .white.opacity(0.48)],
                               startPoint: .top, endPoint: .bottom), lineWidth: 0.7))
            .environment(\.colorScheme, .light)
    }
}

private struct ReadingGlass: ViewModifier {
    var radius: CGFloat = 8
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .foregroundStyle(ink)
            .background(.white.opacity(0.56), in: shape)
            .glassSurface(in: shape)
            .environment(\.colorScheme, .light)
    }
}

private struct Symbol: View {
    let icon: String
    let label: String
    let action: () -> Void
    init(_ icon: String, _ label: String, action: @escaping () -> Void) {
        self.icon = icon
        self.label = label
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .accessibilityLabel(label).help(label)
        .buttonStyle(.plain).focusable(false)
    }
}

private struct Command: View {
    let title: String
    let action: () -> Void
    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10).frame(height: 21)
                .background(accent, in: Capsule())
        }.buttonStyle(.plain).focusable(false).fixedSize()
    }
}

struct Composer: View {
    static let size = CGSize(width: 240, height: 36)
    static func width(for state: Companion) -> CGFloat { state.live ? 352 : size.width }
    @ObservedObject var state: Companion
    @FocusState private var focus: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var glowOpacity: Double {
        switch state.visualActivity {
        case .idle: return 0.07
        case .listening: return 0.19
        case .thinking: return 0.12
        case .acting: return 0.17
        }
    }
    var body: some View {
        HStack(spacing: 3) {
            if state.live {
                if state.mode == .confirm || state.active {
                    Toggle("本次少确认", isOn: Binding(get: { state.fewerPrompts }, set: state.setFewerPrompts))
                        .toggleStyle(.checkbox).controlSize(.small).font(.system(size: 11)).fixedSize()
                        .help("允许移动、滚动和已识别的原生导航与编辑控件。发送、删除和未知目标仍需确认。")
                }
                Text(state.transcript.isEmpty ? (state.muted ? "麦克风已静音" :
                    (state.listening ? "Live · 正在听…" : "Live")) : state.transcript)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(1).minimumScaleFactor(0.86).truncationMode(.head).help(state.transcript)
                if state.active && state.mode != .connecting {
                    Symbol(state.muted ? "mic.slash.fill" : "mic.fill",
                           state.muted ? "取消静音" : "麦克风静音") { state.toggleMute() }
                        .foregroundStyle(state.muted ? Color.red : ink)
                }
            } else if state.canEdit && state.mode != .dictating {
                TextField("", text: $state.draft, prompt: Text("交给 Basalt…").foregroundStyle(ink.opacity(0.72)))
                    .textFieldStyle(.plain)
                    .focused($focus)
                    .onSubmit { state.submit() }
                    .onAppear { focus = state.mode == .idle }
                    .onChange(of: state.draft) { _, _ in
                        if state.mode == .confirm { state.stop() }
                    }
                    .accessibilityLabel("任务")
            } else {
                Text(state.isPractice ? "红色按钮" :
                    (state.mode == .dictating && state.draft.isEmpty ? "听写中…" : state.draft))
                    .lineLimit(1).truncationMode(state.mode == .dictating ? .head : .tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if state.canEdit {
                if !state.goal.isEmpty && state.mode != .dictating {
                    Symbol("arrow.up.circle.fill", "提交任务") { state.submit() }
                }
                Symbol(state.mode == .dictating ? "waveform" : "mic",
                       state.mode == .dictating ? "完成听写" : "本机听写") { state.speak() }
                    .opacity(0.88)
                if state.mode != .dictating && state.mode != .confirm {
                    Symbol("waveform.circle.fill", "开启 Live") { state.startLive() }
                }
            } else {
                if state.mode == .sharing || state.mode == .approval || state.mode == .executing {
                    Symbol("pause.fill", "暂停共享") { state.pause() }
                }
                Symbol(state.active ? "stop.circle.fill" : "xmark.circle.fill",
                       state.active ? "停止" : "关闭") { state.stop() }
            }
        }
        .font(.system(size: 13.5, weight: .medium))
        .padding(.leading, 14).padding(.trailing, 5)
        .frame(width: Self.width(for: state), height: Self.size.height)
        .background {
            ZStack {
                if !reduceMotion {
                    Pigment(activity: state.visualActivity, level: state.volume, spectrum: state.spectrum)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                LinearGradient(colors: [.clear, .clear, .blue.opacity(glowOpacity)],
                               startPoint: .leading, endPoint: .trailing)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: state.visualActivity)
        }
        .modifier(SurfaceStyle())
        .onChange(of: state.mode) { _, next in focus = next == .idle }
    }
}

/// Cancellable `confirm` countdown, driven by Companion's published state.
struct CountdownPill: View {
    @ObservedObject var state: Companion
    var body: some View {
        if let countdown = state.countdown {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text(String(format: "确认点击 · %.1fs", countdown.seconds)).monospacedDigit()
                Symbol("xmark", "取消确认点击") { state.cancelCountdown() }
            }
        }
    }
}

struct Notice: View {
    @ObservedObject var state: Companion
    var body: some View {
        HStack(spacing: 6) {
            switch state.mode {
            case .idle:
                if state.detail.isEmpty {
                    Image(nsImage: Artwork.mark).resizable().frame(width: 13, height: 13)
                    Text(state.model)
                    Command("演示") { state.demo() }
                } else {
                    Image(systemName: state.detail.hasSuffix("连接正常") ? "checkmark.circle" : "exclamationmark.circle")
                    Text(state.detail)
                    Symbol("xmark", "关闭") { state.stop() }
                }
            case .dictating:
                Image(systemName: "mic.fill")
                Text(state.detail)
                Symbol("xmark", "取消") { state.stop() }
            case .confirm:
                Image(systemName: "display")
                Text("\(state.allDisplays ? "全部显示器" : state.screen?.localizedName ?? "显示器")\(state.live ? " + 麦克风" : (state.remember ? " + 历史" : "")) → \(state.model)")
                Symbol("xmark", "取消") { state.stop() }
                Command(state.live ? "开始 Live" : "开始共享") { state.share() }
            case .connecting:
                ProgressView().controlSize(.mini)
                Text(state.detail)
            case .executing:
                if state.countdown != nil {
                    CountdownPill(state: state)
                } else {
                    ProgressView().controlSize(.mini)
                    Text(state.detail)
                }
            case .sharing:
                Image(systemName: "rectangle.inset.filled.and.person.filled").foregroundStyle(accent)
                Text("共享中 · \(state.detail)").help(state.detail)
                if state.live && state.recipientQuery != nil {
                    RecipientPicker(contacts: state.contacts, choose: state.chooseRecipient)
                }
            case .approval:
                if let item = state.proposal {
                    Image(systemName: "hand.raised")
                    Text(item.action.type == "type" ? "输入文本" :
                        (item.action.type == "seq" ? "\(item.action.steps?.count ?? 0) 步操作" : item.action.label))
                        .help(item.action.label)
                    if item.action.needsAccessibility {
                        Text(item.frame.frontAppName).foregroundStyle(.secondary)
                    }
                    Text("\(item.latency) ms").foregroundStyle(.secondary).monospacedDigit()
                    Symbol("xmark", "拒绝并暂停") { state.pause("已拒绝") }
                    if !state.live { Command("全部允许") { state.approveAll(item.id) }.id("all-\(item.id)") }
                    Command("允许一次") { state.approve(item.id) }.id(item.id)
                }
            case .paused, .error:
                Image(systemName: state.mode == .paused ? "pause.circle" : "exclamationmark.circle")
                Text(state.detail).help(state.detail)
                Command(state.mode == .paused ? "继续" : "重试") {
                    state.retry()
                }
            case .practicing:
                ProgressView().controlSize(.mini)
                Text(state.model)
            case .finished, .results:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(accent)
                Text(state.detail)
                if state.isPractice {
                    Command("再试一次") { state.demo() }
                } else {
                    Symbol("xmark", "关闭") { state.stop() }
                }
            }
        }
        .lineLimit(1).font(.system(size: 11.5, weight: .semibold))
        .padding(.leading, 10).padding(.trailing, 5)
        .frame(minWidth: 100, maxWidth: 400, minHeight: 28, maxHeight: 28)
        .fixedSize(horizontal: true, vertical: false)
        .modifier(SurfaceStyle())
    }
}

/// Live view of the model loop: last accepted frame, streamed raw output, recent events.
struct MonitorView: View {
    @ObservedObject var state: Companion
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(state.active ? Color.green : Color.gray).frame(width: 7, height: 7)
                Text("模型实时状态").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(state.detail).font(.system(size: 10.5)).opacity(0.7).lineLimit(1)
            }
            HStack(alignment: .top, spacing: 8) {
                Group {
                    if let shot = state.monitorShot {
                        Image(nsImage: shot).resizable().aspectRatio(contentMode: .fit)
                    } else {
                        ink.opacity(0.06).overlay(
                            Text("等待画面").font(.system(size: 10)).opacity(0.72))
                    }
                }
                .frame(width: 172, height: 105)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.white.opacity(0.15), lineWidth: 0.6))
                VStack(alignment: .leading, spacing: 2) {
                    Text("推理").font(.system(size: 10)).opacity(0.65)
                    ScrollView {
                        Text(state.monitorReasoning.isEmpty ? "暂无推理内容"
                                                            : state.monitorReasoning)
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .opacity(state.monitorReasoning.isEmpty ? 0.45 : 0.95)
                    }.frame(width: 196, height: 52)
                    Text("输出").font(.system(size: 10)).opacity(0.65)
                    ScrollView {
                        Text(state.monitorOutput.isEmpty ? "等待输出" : state.monitorOutput)
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .opacity(state.monitorOutput.isEmpty ? 0.45 : 1)
                    }.frame(width: 196, height: 52)
                }
            }
            Text(state.monitorShotLabel).font(.system(size: 9.5)).opacity(0.55)
            Divider().opacity(0.25)
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(state.monitorLines.suffix(5))) { line in
                    Text(line.text).font(.system(size: 9.5, design: .monospaced))
                        .opacity(0.78).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(width: 400, height: 290, alignment: .topLeading)
        .modifier(ReadingGlass())
    }
}

/// The model's message card, shown live for `say` and after "任务结束" for `done`.
struct ReceiptView: View {
    let text: String
    var body: some View {
        ScrollView {
            Text(text)
                .font(.system(size: 13))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }.frame(width: 430, height: 170).modifier(ReadingGlass())
    }
}

/// Reuses the receipt card for the live `say` bubble and the final `done` receipt.
/// A proposed type/ink preview can sit underneath without hiding the model's message.
struct StatusContent: View {
    let message: String?
    let preview: String?
    var body: some View {
        VStack(spacing: 8) {
            if let message { ReceiptView(text: message) }
            if let preview { ProposedText(text: preview) }
        }
    }
}

struct ProposedText: View {
    let text: String
    var body: some View {
        ScrollView {
            Text(text)
                .font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }.frame(width: 360, height: 130).modifier(ReadingGlass())
    }
}

struct Pointer: View {
    var body: some View {
        ZStack {
            Circle().stroke(Color.white, lineWidth: 1.8).frame(width: 22, height: 22)
            Circle().stroke(Color.blue, lineWidth: 1.5).frame(width: 25, height: 25)
            Image(nsImage: Artwork.cursor).resizable().scaledToFit()
                .frame(width: 20, height: 20).offset(x: 8, y: 8)
        }.frame(width: 44, height: 44)
            .shadow(color: .black.opacity(0.4), radius: 1.5, y: 1)
    }
}

struct PracticeView: View {
    @ObservedObject var demo: Practice
    @ObservedObject var state: Companion
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(nsImage: Artwork.mark)
                Text("Basalt Realtime").font(.system(size: 14, weight: .semibold))
                Text("演示").foregroundStyle(.secondary)
                Spacer()
                Text(demo.caption).lineLimit(1).help(demo.caption)
                if let ms = demo.latency { Text("\(ms) ms").monospacedDigit().foregroundStyle(.secondary) }
                if !state.active { Symbol("arrow.clockwise", "重新演示") { state.demo() } }
                Symbol("xmark", "关闭演示") { state.stop() }
            }.font(.system(size: 12)).frame(height: 48)
            ZStack(alignment: .topLeading) {
                Image(nsImage: demo.image).frame(width: 512, height: 320)
                if let point = demo.pointer {
                    Pointer().position(point).transition(.scale.combined(with: .opacity))
                }
            }.frame(width: 512, height: 320)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .animation(.easeOut(duration: 0.13), value: demo.pointer)
            HStack(spacing: 0) {
                ForEach(0..<4, id: \.self) { index in
                    HStack(spacing: 7) {
                        Text("0\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                        Text(demo.verdicts[index]).fontWeight(.medium)
                    }.frame(maxWidth: .infinity)
                        .foregroundStyle(demo.verdicts[index] == "已命中" ? accent : ink)
                    if index != 3 { Divider().frame(height: 16) }
                }
            }.frame(height: 52).font(.system(size: 12))
        }.padding(.horizontal, 16).frame(width: 544, height: 420)
            .modifier(ReadingGlass(radius: 18))
    }
}
