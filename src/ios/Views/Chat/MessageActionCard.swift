import SwiftUI
import UIKit
import Combine

// MARK: - 消息操作卡（长按气泡）
//
// [T-message-action-card 12-07 醒醒] 长按任意气泡（AI / 我的）→ 底部弹同一张
// 卡片：引用行 + 一排/两排实心图标。语音卡那只小猫站在卡片沿上。
//
// 12-07 二改（她看完真机视频）：
//   • 去掉全屏压暗——屏幕不再发灰/闪。
//   • 卡片 0.34s 收住，猫和按钮几乎同时出来，不再拖 0.7 秒。
//   • 补底部安全区，按钮不再贴着 Home 条。
//   • 按钮加轻震 + 回弹；播放/复制/重答/删除各配小动作。
//
// 颜色全走主题变量（sheet = chat 作用域），猫固定黑，只留两只白眼睛。

extension Notification.Name {
    /// 气泡长按 → 请求打开操作卡。object 是 MessageActionPayload。
    static let minisShowMessageActions = Notification.Name("minis.showMessageActions")
}

/// 一次长按请求。assistant 用播放/重答/反馈/删除，user 用编辑/重发/删除/
/// 更多（从这里删、压缩、撤回、截图）。闭包由气泡那一侧原样带过来。
final class MessageActionPayload: NSObject {
    enum Role { case assistant, user }

    let role: Role
    let messageId: UUID
    let text: String
    let createdAt: Date
    let personaName: String
    let voiceFileURL: URL?
    let isQueued: Bool

    var onSpeak: ((String) -> Void)?
    var onTogglePause: (() -> Void)?
    var onRegenerate: (() -> Void)?
    var onDeleteAssistant: (() -> Void)?
    var onFeedback: ((String) -> Void)?
    var onEdit: (() -> Void)?
    var onRetry: (() -> Void)?
    var onDeleteSingle: (() -> Void)?
    var onDeleteFrom: (() -> Void)?
    var onCompact: (() -> Void)?
    var onWithdraw: (() -> Void)?
    var onCopyScreenshot: (() -> Void)?

    init(role: Role, messageId: UUID, text: String, createdAt: Date,
         personaName: String, voiceFileURL: URL? = nil, isQueued: Bool = false) {
        self.role = role
        self.messageId = messageId
        self.text = text
        self.createdAt = createdAt
        self.personaName = personaName
        self.voiceFileURL = voiceFileURL
        self.isQueued = isQueued
    }
}

// MARK: - 遮罩 + 卡片

struct MessageActionOverlay: View {
    let request: MessageActionPayload
    var onClose: () -> Void

    @State private var shown = false
    @State private var dragY: CGFloat = 0
    @State private var playState = 0          // 0 空闲 / 1 播放中 / 2 暂停
    @State private var copyDone = false
    @State private var spinning = false
    @State private var showFeedback = false
    @State private var catLanded = false
    @State private var confirmSingle = false
    @State private var confirmFrom = false

    @ObservedObject private var output = VoiceOutputState.shared
    @ObservedObject private var player = GlobalAudioPlayer.shared

    private let scope = ThemeColorLayer.sheet
    private let catInk = Color(red: 0x1D / 255, green: 0x1B / 255, blue: 0x19 / 255)

    private var filePlaying: Bool { player.isPlaying && player.activeFileURL == request.voiceFileURL }
    private var filePaused: Bool { !player.isPlaying && player.isLoaded && player.activeFileURL == request.voiceFileURL }
    private var ttsPlaying: Bool { request.voiceFileURL == nil && output.isReadingAloud && !output.isPausedOrHeld }
    private var ttsPaused: Bool { request.voiceFileURL == nil && output.isPausedOrHeld }

    private var playTitle: String {
        if filePlaying || ttsPlaying { return "暂停" }
        if filePaused || ttsPaused { return "继续" }
        return "播放"
    }
    private var playSymbol: String {
        if filePlaying || ttsPlaying { return "pause.fill" }
        if filePaused || ttsPaused { return "play.fill" }
        return "speaker.wave.2.fill"
    }

    private var bottomSafe: CGFloat {
        (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)?.safeAreaInsets.bottom) ?? 0
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // 只留一个透明的点击收卡层，不再压暗屏幕。
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { close() }

            card
                .frame(maxWidth: 520)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .offset(y: shown ? dragY : 480)
                .animation(.spring(response: 0.34, dampingFraction: 0.88), value: shown)

            if showFeedback {
                ZStack {
                    Color.black.opacity(0.24)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { showFeedback = false }
                    MessageFeedbackDialog(
                        onSend: { xml in
                            request.onFeedback?(xml)
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { showFeedback = false }
                        },
                        onClose: { withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { showFeedback = false } }
                    )
                    .padding(.horizontal, 34)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .transition(.opacity)
                .zIndex(5)
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) { shown = true }
        }
        .confirmationDialog("删除这条消息？", isPresented: $confirmSingle, titleVisibility: .visible) {
            Button("删除", role: .destructive) { request.onDeleteSingle?() }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("从这里往下全删？", isPresented: $confirmFrom, titleVisibility: .visible) {
            Button("全部删除", role: .destructive) { request.onDeleteFrom?() }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: 卡片本体

    private var tiles: [TileSpec] { makeTiles() }
    private var columns: Int { request.role == .user ? 4 : min(max(tiles.count, 1), 5) }

    private var card: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(CSSThemeVariables.divider(scope: scope))
                .frame(width: 38, height: 5)
                .padding(.top, 8)
                .padding(.bottom, 12)

            quoteHeader
                .padding(.horizontal, 18)
                .padding(.bottom, 12)

            Rectangle()
                .fill(CSSThemeVariables.divider(scope: scope).opacity(0.55))
                .frame(height: 0.5)
                .padding(.horizontal, 18)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: columns),
                      spacing: 4) {
                ForEach(Array(tiles.enumerated()), id: \.offset) { index, tile in
                    tileButton(tile, index: index)
                }
            }
            .padding(.horizontal, 6)
            .padding(.top, 8)
            .padding(.bottom, 12 + bottomSafe)
        }
        .background(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(CSSThemeVariables.card(scope: scope))
                .shadow(color: .black.opacity(0.22), radius: 30, x: 0, y: -12)
        )
        .overlay(alignment: .topLeading) {
            VoiceCatMascot(ink: catInk)
                .frame(width: 86, height: 60)
                .offset(x: 46, y: -58)
                .opacity(catLanded ? 1 : 0)
                .scaleEffect(catLanded ? 1 : 0.86, anchor: .bottom)
                .animation(.spring(response: 0.45, dampingFraction: 0.6).delay(0.04), value: catLanded)
                .allowsHitTesting(false)
        }
        .gesture(dragGesture)
        .onAppear { catLanded = true }
    }

    private var quoteHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(CSSThemeVariables.accent(scope: scope))
                    .frame(width: 5, height: 5)
                Text(request.personaName)
                    .font(ChatFont.font(10.5, weight: .semibold))
                    .foregroundStyle(CSSThemeVariables.textDim(scope: scope))
                Text(request.createdAt, format: .dateTime.hour().minute())
                    .font(ChatFont.font(10.5))
                    .foregroundStyle(CSSThemeVariables.textDim(scope: scope).opacity(0.8))
            }
            Text(quote)
                .font(ChatFont.font(11.5))
                .foregroundStyle(CSSThemeVariables.textDim(scope: scope))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var quote: String {
        let trimmed = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return trimmed.count > 42 ? String(trimmed.prefix(42)) + "…" : trimmed
    }

    // MARK: 动作格

    private struct TileSpec: Identifiable {
        let id = UUID()
        let title: String
        let symbol: String
        var accent = false
        var danger = false
        var spin = false
        let action: () -> Void
    }

    private func makeTiles() -> [TileSpec] {
        var list: [TileSpec] = []
        if request.role == .assistant {
            list.append(TileSpec(title: playTitle, symbol: playSymbol, accent: true) { togglePlay() })
            if let onRegenerate = request.onRegenerate {
                list.append(TileSpec(title: "重新回答", symbol: "arrow.clockwise", spin: true) {
                    spinning = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) {
                        close()
                        onRegenerate()
                    }
                })
            }
            list.append(TileSpec(title: copyDone ? "已复制" : "复制",
                                 symbol: copyDone ? "checkmark" : "doc.on.doc.fill") { copyText() })
            if request.onFeedback != nil {
                list.append(TileSpec(title: "反馈", symbol: "text.bubble.fill") { showFeedback = true })
            }
            if let onDelete = request.onDeleteAssistant {
                list.append(TileSpec(title: "删除", symbol: "trash.fill", danger: true) {
                    close()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { onDelete() }
                })
            }
            return list
        }

        // 我的消息
        list.append(TileSpec(title: copyDone ? "已复制" : "复制",
                             symbol: copyDone ? "checkmark" : "doc.on.doc.fill") { copyText() })
        if let onEdit = request.onEdit {
            list.append(TileSpec(title: "编辑", symbol: "square.and.pencil") {
                close(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onEdit() }
            })
        }
        if let onRetry = request.onRetry {
            list.append(TileSpec(title: "重发", symbol: "arrow.clockwise") {
                close(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onRetry() }
            })
        }
        if request.onDeleteSingle != nil {
            list.append(TileSpec(title: "删除", symbol: "trash.fill", danger: true) { confirmSingle = true })
        }
        if request.onDeleteFrom != nil {
            list.append(TileSpec(title: "从这里删", symbol: "trash.slash.fill", danger: true) { confirmFrom = true })
        }
        if let onCompact = request.onCompact {
            list.append(TileSpec(title: "压缩以上", symbol: "arrow.down.right.and.arrow.up.left") {
                close(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onCompact() }
            })
        }
        if request.isQueued, let onWithdraw = request.onWithdraw {
            list.append(TileSpec(title: "撤回", symbol: "arrow.uturn.backward") {
                close(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onWithdraw() }
            })
        }
        if let onCopyScreenshot = request.onCopyScreenshot {
            list.append(TileSpec(title: "复制截图", symbol: "camera.viewfinder") {
                close(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onCopyScreenshot() }
            })
        }
        return list
    }

    private func tileButton(_ tile: TileSpec, index: Int) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            tile.action()
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(tile.accent ? CSSThemeVariables.accentSoft(scope: scope)
                              : (tile.danger ? MinisTheme.color(.destructive, scope: scope).opacity(0.14)
                                 : MinisTheme.color(.iconTile, scope: scope)))
                        .frame(width: 42, height: 42)
                    Image(systemName: tile.symbol)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(tile.danger
                                         ? MinisTheme.color(.destructive, scope: scope)
                                         : (tile.accent ? CSSThemeVariables.accent(scope: scope)
                                            : CSSThemeVariables.textMain(scope: scope)))
                        .contentTransition(.symbolEffect(.replace))
                        .rotationEffect(.degrees(tile.spin && spinning ? 360 : 0))
                        .animation(.easeInOut(duration: 0.5), value: spinning)
                }
                Text(tile.title)
                    .font(ChatFont.font(10.5))
                    .foregroundStyle(tile.danger ? MinisTheme.color(.destructive, scope: scope)
                                     : CSSThemeVariables.textDim(scope: scope))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(TilePressStyle())
        .opacity(shown ? 1 : 0)
        .offset(y: shown ? 0 : 6)
        .animation(.spring(response: 0.4, dampingFraction: 0.82)
                    .delay(0.02 + Double(index) * 0.012), value: shown)
    }

    // MARK: 动作

    private func togglePlay() {
        if let url = request.voiceFileURL {
            if filePlaying || filePaused {
                player.togglePlayPause()
            } else if FileManager.default.fileExists(atPath: url.path) {
                player.play(url: url)
            } else {
                speak()
            }
            return
        }
        if ttsPlaying || ttsPaused {
            request.onTogglePause?()
        } else {
            speak()
        }
    }

    private func speak() {
        request.onSpeak?(request.text)
    }

    private func copyText() {
        UIPasteboard.general.string = request.text
        withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) { copyDone = true }
        MinisToast.show(AppLocalized("Copied", comment: "Message action card: copied toast"),
                        systemImage: "doc.on.doc")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation(.easeOut(duration: 0.2)) { copyDone = false }
        }
    }

    // MARK: 手势 / 关闭

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                guard value.translation.height > 0 else { return }
                dragY = value.translation.height
            }
            .onEnded { value in
                if value.translation.height > 90 || value.predictedEndTranslation.height > 220 {
                    close()
                } else {
                    withAnimation(.spring(response: 0.36, dampingFraction: 0.8)) { dragY = 0 }
                }
            }
    }

    private func close() {
        withAnimation(.easeIn(duration: 0.18)) { shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onClose() }
    }
}

// MARK: - 按钮按压反馈

private struct TilePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

// MARK: - 猫（复用语音卡的矢量）

struct VoiceCatMascot: View {
    var ink: Color = Color(red: 0x1D / 255, green: 0x1B / 255, blue: 0x19 / 255)
    @Environment(\.colorScheme) private var scheme
    @State private var breathing = false

    var body: some View {
        Canvas { ctx, size in
            let s = size.width / VoiceCatArt.box.width
            let t = CGAffineTransform(a: -s, b: 0, c: 0, d: s, tx: size.width, ty: 80 * s)
            let body = Path(VoiceCatArt.body().cgPath).applying(t)
            ctx.fill(body, with: .color(ink))
            if scheme == .dark {
                ctx.stroke(body, with: .color(.white.opacity(0.10)), lineWidth: 0.8)
            }
            var ticks = Path()
            ticks.addPath(Path(VoiceCatArt.tick0().cgPath).applying(t))
            ticks.addPath(Path(VoiceCatArt.tick1().cgPath).applying(t))
            ctx.fill(ticks, with: .color(ink))
            for (cx, cy, rx, ry) in VoiceCatArt.eyes {
                let rect = CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2)
                ctx.fill(Path(ellipseIn: rect).applying(t), with: .color(.white))
            }
            let tail = Path(VoiceCatArt.tail(dx: 0).cgPath).applying(t)
            ctx.stroke(tail, with: .color(ink),
                       style: StrokeStyle(lineWidth: 150 * s, lineCap: .round, lineJoin: .round))
        }
        .scaleEffect(breathing ? 1.012 : 1, anchor: .bottom)
        .animation(.easeInOut(duration: 4.8).repeatForever(autoreverses: true), value: breathing)
        .onAppear { breathing = true }
        .accessibilityHidden(true)
    }
}

// MARK: - 反馈小弹窗（居中、紧凑）

/// [T-message-action-card 12-07 醒醒] 反馈不再用整张 sheet：居中一张小卡，
/// 高度贴合内容，底部不留空白。视觉语言跟操作卡同一套（30 圆角、同色卡面、
/// 同字号），两处看起来是一家的。
struct MessageFeedbackDialog: View {
    let onSend: (String) -> Void
    let onClose: () -> Void

    @State private var text = ""
    @State private var thumbUp = false
    @State private var thumbDown = false
    @State private var selectedTag: String?
    @State private var templates: [String] = {
        let saved = UserDefaults.standard.stringArray(forKey: "openminis_feedback_templates") ?? []
        return saved.isEmpty ? ["说人话", "短一点", "不许道歉"] : saved
    }()

    private let scope = ThemeColorLayer.sheet
    private let tags = ["太长", "太客服腔", "没感觉", "戳一下", "闭嘴"]

    private var canSend: Bool {
        thumbUp || thumbDown || selectedTag != nil
            || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("反馈这条回复")
                    .font(ChatFont.font(15, weight: .semibold))
                    .foregroundStyle(CSSThemeVariables.textMain(scope: scope))
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(CSSThemeVariables.textMain(scope: scope))
                        .frame(width: 26, height: 26)
                        .background(MinisTheme.color(.iconTile, scope: scope))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 10) {
                thumbButton("hand.thumbsup.fill", title: "赞", on: thumbUp) {
                    thumbUp.toggle(); thumbDown = false
                }
                thumbButton("hand.thumbsdown.fill", title: "踩", on: thumbDown) {
                    thumbDown.toggle(); thumbUp = false
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(tags, id: \.self) { tag in
                        chip(tag, selected: selectedTag == tag) {
                            selectedTag = (selectedTag == tag) ? nil : tag
                        }
                    }
                }
            }

            TextField("还想补一句…", text: $text, axis: .vertical)
                .font(ChatFont.font(13))
                .foregroundStyle(CSSThemeVariables.textMain(scope: scope))
                .lineLimit(2...4)
                .padding(.horizontal, 13)
                .padding(.vertical, 11)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(MinisTheme.color(.field, scope: scope))
                )

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(templates, id: \.self) { tpl in
                        chip(tpl, selected: false) { text = tpl }
                    }
                    Button {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty, !templates.contains(trimmed) else { return }
                        templates.append(trimmed)
                        UserDefaults.standard.set(templates, forKey: "openminis_feedback_templates")
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                            Text("存为模板")
                        }
                        .font(ChatFont.font(11.5))
                        .foregroundStyle(CSSThemeVariables.textDim(scope: scope))
                        .padding(.horizontal, 11)
                        .frame(height: 30)
                        .overlay(
                            Capsule().stroke(CSSThemeVariables.divider(scope: scope),
                                             style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            Button(action: send) {
                Text("发送指令")
                    .font(ChatFont.font(13.5, weight: .semibold))
                    .foregroundStyle(CSSThemeVariables.bg(scope: scope))
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(CSSThemeVariables.textMain(scope: scope))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .opacity(canSend ? 1 : 0.4)
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
        }
        .padding(18)
        .frame(maxWidth: 360)
        .background(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(CSSThemeVariables.card(scope: scope))
                .shadow(color: .black.opacity(0.22), radius: 30, x: 0, y: 6)
        )
    }

    private func thumbButton(_ symbol: String, title: String, on: Bool,
                             action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.spring(response: 0.24, dampingFraction: 0.7)) { action() }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
                Text(title).font(ChatFont.font(13, weight: .medium))
            }
            .foregroundStyle(on ? CSSThemeVariables.accent(scope: scope)
                             : CSSThemeVariables.textMain(scope: scope))
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(on ? CSSThemeVariables.accentSoft(scope: scope)
                          : MinisTheme.color(.iconTile, scope: scope))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func chip(_ title: String, selected: Bool,
                      action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.spring(response: 0.24, dampingFraction: 0.75)) { action() }
        } label: {
            Text(title)
                .font(ChatFont.font(11.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? CSSThemeVariables.accent(scope: scope)
                                 : CSSThemeVariables.textDim(scope: scope))
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(
                    Capsule().fill(selected ? CSSThemeVariables.accentSoft(scope: scope)
                                    : MinisTheme.color(.iconTile, scope: scope))
                )
                .overlay(
                    Capsule().stroke(selected ? CSSThemeVariables.accent(scope: scope).opacity(0.35)
                                      : Color.clear, lineWidth: 0.8)
                )
        }
        .buttonStyle(.plain)
    }

    private func send() {
        var parts: [String] = []
        if thumbUp {
            parts.append("<system_runtime_feedback tag=\"quality_positive\">\n  <notice>User marked this response as helpful.</notice>\n</system_runtime_feedback>")
        }
        if thumbDown {
            parts.append("<system_runtime_feedback tag=\"quality_negative\">\n  <notice>User marked this response as unhelpful.</notice>\n</system_runtime_feedback>")
        }
        if let selectedTag {
            parts.append("<system_runtime_feedback tag=\"quick_tag\">\n  <directive>User tapped the feedback chip \"\(selectedTag)\" for the previous reply; adjust the next reply accordingly.</directive>\n</system_runtime_feedback>")
        }
        let comment = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !comment.isEmpty {
            parts.append("<system_runtime_feedback tag=\"custom_directive\">\n  <user_comment>\(comment)</user_comment>\n</system_runtime_feedback>")
        }
        onSend(parts.joined(separator: "\n"))
    }
}
