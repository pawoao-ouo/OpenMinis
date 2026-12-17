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
    /// 操作卡里的「反馈」→ 先收卡，再由聊天页弹反馈弹窗。
    static let minisShowMessageFeedback = Notification.Name("minis.showMessageFeedback")
}

/// [T-regen-truncate-confirm] 操作卡确认弹窗要用的截断预览。
/// `trailing`＝这条消息之后还有几条会被带走；`deleted`＝实际从会话里删掉的
/// 总条数（重新回答含这条回复本身，重发不含）。由 AIChatViewModel 现算，
/// 只读，点下按钮那一刻取值，保证和接下来真正执行的截断同一份数据。
struct MessageActionTruncationInfo {
    let trailing: Int
    let deleted: Int
}

/// 一次长按请求。assistant 用播放/重答/反馈/删除，user 用编辑/重发/删除/
/// 更多（从这里删、压缩、撤回、截图）。闭包由气泡那一侧原样带过来。
final class MessageActionPayload: NSObject, Identifiable {
    enum Role { case assistant, user }

    /// 每次长按新建一个，同一会话里连按也只弹一张。
    let id = UUID()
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

    /// [T-regen-truncate-confirm] 点「重新回答」前现算的截断预览；nil 或
    /// trailing == 0 时不弹确认，直接重跑（最后一条的老行为）。
    var regenerateTruncation: (() -> MessageActionTruncationInfo?)?
    /// 点「重发」前现算的截断预览；nil 或 trailing == 0 时不弹确认。
    var retryTruncation: (() -> MessageActionTruncationInfo?)?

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

// MARK: - 抽屉（长按气泡弹出）

/// [T-message-action-card 12-07 醒醒] iOS 26 的系统 sheet 透明底失效
/// （FB23093425，小 detent 还会套一层玻璃），所以卡片改回本页 overlay：
/// 只做一条「卡片从底部滑上来」的动画，整层不做透明度过渡——914 的图标残影
/// 就是叠加层淡入 + 卡片位移两条动画一起跑出来的。上面不放压暗，光标透明。
struct MessageActionOverlay: View {
    let request: MessageActionPayload
    var onClose: () -> Void
    /// 整页是否正在生成。生成中「重新回答」「删除」禁用（会截掉正在跑的
    /// 那一轮）；卡不关，生成结束后这两格自己恢复可用。复制/播放/反馈不受影响。
    var isTurnGenerating: Bool = false

    @State private var shown = false
    @State private var dragY: CGFloat = 0
    @State private var copyDone = false
    @State private var spinning = false
    @State private var confirmSingle = false
    @State private var confirmFrom = false
    /// [T-regen-truncate-confirm] 重新回答 / 重发前的截断确认（最后一个
    /// 回合没有后续消息时不弹，直接执行）。
    @State private var confirmRegenerate = false
    @State private var confirmRetry = false
    @State private var pendingRegenerateInfo: MessageActionTruncationInfo?
    @State private var pendingRetryInfo: MessageActionTruncationInfo?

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
            // 只留透明的点击收卡层，不压暗：避免再出现「发灰/闪」。
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { close() }

            card
                .frame(maxWidth: .infinity)
                .offset(y: shown ? dragY : 600)
                .gesture(dragGesture)
        }
        .ignoresSafeArea(edges: .bottom)
        .onAppear {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) { shown = true }
        }
        .confirmationDialog("删除这条消息？", isPresented: $confirmSingle, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                close()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { request.onDeleteSingle?() }
            }
            Button("取消", role: .cancel) { close() }
        }
        .confirmationDialog("从这里往下全删？", isPresented: $confirmFrom, titleVisibility: .visible) {
            Button("全部删除", role: .destructive) {
                close()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { request.onDeleteFrom?() }
            }
            Button("取消", role: .cancel) { close() }
        }
        // [T-regen-truncate-confirm] 中间那条 AI 回复点「重新回答」，实际会从
        // 它前面的用户消息之后整段截掉（含这条回复），后面的轮次一起没。
        // 跟卡里现有的删除确认同一套样式，先把后果和条数说清再动手。
        .confirmationDialog("重新回答？", isPresented: $confirmRegenerate, titleVisibility: .visible) {
            Button("删除并重新回答", role: .destructive) {
                close()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { request.onRegenerate?() }
            }
            Button("取消", role: .cancel) { close() }
        } message: {
            Text(regenerateConfirmText)
        }
        // [T-regen-truncate-confirm] 重发同一条路：这条用户消息之后的全部
        // 消息都会被删掉（不含它自己）。
        .confirmationDialog("重发这条消息？", isPresented: $confirmRetry, titleVisibility: .visible) {
            Button("删除并重发", role: .destructive) {
                close()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { request.onRetry?() }
            }
            Button("取消", role: .cancel) { close() }
        } message: {
            Text(retryConfirmText)
        }
    }

    /// [T-regen-truncate-confirm] 重新回答的确认文案：条数现算，重新回答的
    /// 删除范围从这条回复起到对话末尾（含这条），所以 trailing 和 deleted
    /// 分开说，避免「这条之后的 N 条」和实际删掉的条数对不上。
    private var regenerateConfirmText: String {
        guard let info = pendingRegenerateInfo else { return "这条消息之后的对话会被删除，无法撤销。" }
        return "这条回复和它后面的 \(info.trailing) 条消息会被删除，共 \(info.deleted) 条，无法撤销。"
    }

    /// [T-regen-truncate-confirm] 重发的确认文案：只删这条之后的，条数就是
    /// trailing（也等于 deleted）。
    private var retryConfirmText: String {
        guard let info = pendingRetryInfo else { return "这条消息之后的对话会被删除，无法撤销。" }
        return "这条消息之后的 \(info.trailing) 条消息会被删除，无法撤销。"
    }

    private var dragGesture: some Gesture {
        DragGesture()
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
            UnevenRoundedRectangle(topLeadingRadius: 30, bottomLeadingRadius: 0,
                                   bottomTrailingRadius: 0, topTrailingRadius: 30,
                                   style: .continuous)
                .fill(CSSThemeVariables.surface(scope: scope))
                .shadow(color: .black.opacity(0.22), radius: 26, x: 0, y: -8)
                .ignoresSafeArea(edges: .bottom)
        )
        .overlay(alignment: .topLeading) {
            VoiceCatMascot(ink: catInk)
                .frame(width: 86, height: 60)
                .offset(x: 46, y: -58)
                .allowsHitTesting(false)
        }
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
        var disabled = false
        let action: () -> Void
    }

    private func makeTiles() -> [TileSpec] {
        var list: [TileSpec] = []
        if request.role == .assistant {
            list.append(TileSpec(title: playTitle, symbol: playSymbol, accent: true) {
                togglePlay()
                close()
            })
            if let onRegenerate = request.onRegenerate {
                list.append(TileSpec(title: "重新回答", symbol: "arrow.clockwise",
                                     spin: true, disabled: isTurnGenerating) {
                    guard !isTurnGenerating else { return }
                    // [T-regen-truncate-confirm] 只有这条后面还有会被带走的
                    // 消息时才问；最后一条直接重跑，跟原来一样。点下这一刻
                    // 现算条数，确认弹窗出现前没有任何数据改动。
                    if let info = request.regenerateTruncation?(), info.trailing > 0 {
                        pendingRegenerateInfo = info
                        confirmRegenerate = true
                    } else {
                        close()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { onRegenerate() }
                    }
                })
            }
            list.append(TileSpec(title: copyDone ? "已复制" : "复制",
                                 symbol: copyDone ? "checkmark" : "doc.on.doc.fill") {
                copyText()
                close()
            })
            if request.onFeedback != nil {
                list.append(TileSpec(title: "反馈", symbol: "text.bubble.fill") {
                    // [T-message-action-card 12-07 醒醒] 卡先滑下去，反馈弹窗由
                    // 聊天页的 overlay 接着弹，不在卡里叠一张。
                    close()
                    NotificationCenter.default.post(name: .minisShowMessageFeedback, object: request)
                })
            }
            if let onDelete = request.onDeleteAssistant {
                list.append(TileSpec(title: "删除", symbol: "trash.fill", danger: true,
                                     disabled: isTurnGenerating) {
                    guard !isTurnGenerating else { return }
                    close()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { onDelete() }
                })
            }
            return list
        }

        // 我的消息
        list.append(TileSpec(title: copyDone ? "已复制" : "复制",
                             symbol: copyDone ? "checkmark" : "doc.on.doc.fill") {
            copyText()
            close()
        })
        if let onEdit = request.onEdit {
            list.append(TileSpec(title: "编辑", symbol: "square.and.pencil") { dismissThen(onEdit) })
        }
        if let onRetry = request.onRetry {
            list.append(TileSpec(title: "重发", symbol: "arrow.clockwise") {
                // [T-regen-truncate-confirm] 中间的用户消息点重发会截掉后面
                // 全部轮次；先确认。最后一条没有后续，直接发。
                if let info = request.retryTruncation?(), info.trailing > 0 {
                    pendingRetryInfo = info
                    confirmRetry = true
                } else {
                    dismissThen(onRetry)
                }
            })
        }
        if request.onDeleteSingle != nil {
            list.append(TileSpec(title: "删除", symbol: "trash.fill", danger: true) { confirmSingle = true })
        }
        if request.onDeleteFrom != nil {
            list.append(TileSpec(title: "从这里删", symbol: "trash.slash.fill", danger: true) { confirmFrom = true })
        }
        if let onCompact = request.onCompact {
            list.append(TileSpec(title: "压缩以上", symbol: "arrow.down.right.and.arrow.up.left") { dismissThen(onCompact) })
        }
        if request.isQueued, let onWithdraw = request.onWithdraw {
            list.append(TileSpec(title: "撤回", symbol: "arrow.uturn.backward") { dismissThen(onWithdraw) })
        }
        if let onCopyScreenshot = request.onCopyScreenshot {
            list.append(TileSpec(title: "复制截图", symbol: "camera.viewfinder") { dismissThen(onCopyScreenshot) })
        }
        return list
    }

    private func dismissThen(_ action: @escaping () -> Void) {
        close()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { action() }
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
            .opacity(tile.disabled ? 0.38 : 1)
        }
        .buttonStyle(TilePressStyle())
        .disabled(tile.disabled)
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

// MARK: - 反馈弹窗（页面级 overlay）

/// [T-message-action-card 12-07 醒醒] 反馈弹窗住在聊天页的 overlay 里，
/// 不经过系统 sheet：iOS 26 sheet 的透明底会失效，且这样能保持居中 + 缩放入场。
struct MessageFeedbackOverlay: View {
    let request: MessageActionPayload
    var onClose: () -> Void

    @State private var shown = false
    /// 键盘高度：居中弹窗不再是系统 sheet，要自己让键盘。
    @State private var keyboard: CGFloat = 0

    var body: some View {
        ZStack {
            Color.black.opacity(shown ? 0.24 : 0)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { close() }

            MessageFeedbackDialog(
                onSend: { xml in
                    request.onFeedback?(xml)
                    close()
                },
                onClose: { close() }
            )
            .padding(.horizontal, 34)
            .scaleEffect(shown ? 1 : 0.96)
            .opacity(shown ? 1 : 0)
            .offset(y: -keyboard / 2)
            .animation(.easeOut(duration: 0.2), value: keyboard)
        }
        .onAppear {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.9)) { shown = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
                  let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                  let window = scene.windows.first(where: \.isKeyWindow) else { return }
            keyboard = max(0, window.bounds.height - frame.minY)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboard = 0
        }
    }

    private func close() {
        withAnimation(.easeOut(duration: 0.18)) { shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onClose() }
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
