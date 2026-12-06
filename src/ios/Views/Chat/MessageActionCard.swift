import SwiftUI
import UIKit
import Combine

// MARK: - 消息操作卡（长按 AI 气泡）
//
// [T-message-action-card 12-07 醒醒] 第二版：长按气泡，整屏压暗、卡片从底部
// 弹上来，语音卡那只小猫站在卡片沿上。五个动作一排放：播放 / 重新回答 /
// 复制 / 反馈 / 删除。
//
// 颜色全部走 TS 主题变量（sheet = chat 作用域），猫固定黑（跟语音卡同一只，
// 只留两只白眼睛）。不新增一套色板。

extension Notification.Name {
    /// 气泡长按 → 请求打开操作卡。userInfo: messageId / text / createdAt /
    /// voiceFileURL / personaName。
    static let minisShowMessageActions = Notification.Name("minis.showMessageActions")
}

struct MessageActionPayload {
    let messageId: UUID
    let text: String
    let createdAt: Date
    let voiceFileURL: URL?
    let personaName: String
}

// MARK: - 遮罩 + 卡片

struct MessageActionOverlay: View {
    let payload: MessageActionPayload
    let vm: AIChatViewModel
    var onDelete: (UUID) -> Void
    var onClose: () -> Void

    @State private var shown = false
    @State private var dragY: CGFloat = 0
    @State private var playState = 0          // 0 空闲 / 1 播放中 / 2 暂停
    @State private var copyDone = false
    @State private var spinning = false
    @State private var showFeedback = false
    @State private var catLanded = false

    @ObservedObject private var output = VoiceOutputState.shared
    @ObservedObject private var player = GlobalAudioPlayer.shared

    private let scope = ThemeColorLayer.sheet
    private let catInk = Color(red: 0x1D / 255, green: 0x1B / 255, blue: 0x19 / 255)

    private var filePlaying: Bool { player.isPlaying && player.activeFileURL == payload.voiceFileURL }
    private var filePaused: Bool { !player.isPlaying && player.isLoaded && player.activeFileURL == payload.voiceFileURL }
    private var ttsPlaying: Bool { payload.voiceFileURL == nil && output.isReadingAloud && !output.isPausedOrHeld }
    private var ttsPaused: Bool { payload.voiceFileURL == nil && output.isPausedOrHeld }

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

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black
                .opacity(shown ? 0.34 : 0)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { close() }
                .animation(.easeOut(duration: 0.26), value: shown)

            card
                .padding(.horizontal, 12)
                .safeAreaPadding(.bottom, 10)
                .offset(y: shown ? dragY : 520)
                .animation(.spring(response: 0.52, dampingFraction: 0.86), value: shown)
        }
        .onAppear {
            withAnimation(.spring(response: 0.52, dampingFraction: 0.86)) { shown = true }
        }
        .sheet(isPresented: $showFeedback) {
            ChatFeedbackSheet { text in vm.addFeedbackDirective(text) }
        }
    }

    // MARK: 卡片本体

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

            HStack(spacing: 2) {
                tile(index: 0, title: playTitle, symbol: playSymbol, accent: true) { togglePlay() }
                tile(index: 1, title: "重新回答", symbol: "arrow.clockwise") {
                    spinning = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { close() }
                    vm.regenerateAssistantMessage(payload.messageId)
                }
                tile(index: 2, title: copyDone ? "已复制" : "复制",
                     symbol: copyDone ? "checkmark" : "doc.on.doc.fill") { copyText() }
                tile(index: 3, title: "反馈", symbol: "text.bubble.fill") { showFeedback = true }
                tile(index: 4, title: "删除", symbol: "trash.fill", danger: true) {
                    close()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { onDelete(payload.messageId) }
                }
            }
            .padding(.horizontal, 6)
            .padding(.top, 6)
            .padding(.bottom, 14)
        }
        .background(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(CSSThemeVariables.card(scope: scope))
                .shadow(color: .black.opacity(0.18), radius: 28, x: 0, y: -10)
        )
        .overlay(alignment: .topLeading) {
            VoiceCatMascot(ink: catInk)
                .frame(width: 86, height: 60)
                .offset(x: 46, y: -58)
                .opacity(catLanded ? 1 : 0)
                .scaleEffect(catLanded ? 1 : 0.86, anchor: .bottom)
                .animation(.spring(response: 0.55, dampingFraction: 0.6).delay(0.12), value: catLanded)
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
                Text(payload.personaName)
                    .font(ChatFont.font(10.5, weight: .semibold))
                    .foregroundStyle(CSSThemeVariables.textDim(scope: scope))
                Text(payload.createdAt, format: .dateTime.hour().minute())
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
        let trimmed = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return trimmed.count > 42 ? String(trimmed.prefix(42)) + "…" : trimmed
    }

    // MARK: 动作格

    private func tile(index: Int, title: String, symbol: String,
                      accent: Bool = false, danger: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(accent ? CSSThemeVariables.accentSoft(scope: scope)
                              : (danger ? MinisTheme.color(.destructive, scope: scope).opacity(0.14)
                                 : MinisTheme.color(.iconTile, scope: scope)))
                        .frame(width: 42, height: 42)
                    Image(systemName: symbol)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(danger
                                         ? MinisTheme.color(.destructive, scope: scope)
                                         : (accent ? CSSThemeVariables.accent(scope: scope)
                                            : CSSThemeVariables.textMain(scope: scope)))
                        .contentTransition(.symbolEffect(.replace))
                }
                Text(title)
                    .font(ChatFont.font(10.5))
                    .foregroundStyle(danger ? MinisTheme.color(.destructive, scope: scope)
                                     : CSSThemeVariables.textDim(scope: scope))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(TilePressStyle())
        .opacity(shown ? 1 : 0)
        .offset(y: shown ? 0 : 7)
        .animation(.spring(response: 0.5, dampingFraction: 0.82)
                    .delay(0.04 + Double(index) * 0.028), value: shown)
    }

    // MARK: 动作

    private func togglePlay() {
        if let url = payload.voiceFileURL {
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
            vm.toggleSpeechPause()
        } else {
            speak()
        }
    }

    private func speak() {
        vm.stopSpeech()
        vm.speakText(payload.text)
    }

    private func copyText() {
        UIPasteboard.general.string = payload.text
        withAnimation(.spring(response: 0.32, dampingFraction: 0.6)) { copyDone = true }
        MinisToast.show(AppLocalized("Copied", comment: "Message action card: copied toast"),
                        systemImage: "doc.on.doc")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) {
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
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { dragY = 0 }
                }
            }
    }

    private func close() {
        withAnimation(.easeIn(duration: 0.2)) { shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { onClose() }
    }
}

// MARK: - 按钮按压反馈

private struct TilePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

// MARK: - 猫（复用语音卡的矢量）

/// 语音卡那只站着的黑猫，只留两只白眼睛。路径来自 VoiceCatArt，
/// 画布按 HTML 的 crop（viewBox 0 -80 1202 835）等比缩放。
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
            // 深色主题上黑猫会贴住卡面，给一道极淡的描边留住轮廓。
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
