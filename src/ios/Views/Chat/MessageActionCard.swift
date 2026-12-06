import SwiftUI
import UIKit

// MARK: - 消息操作卡
//
// [T-message-action-card 12-06 醒醒] 长按 AI 气泡弹出的操作卡。
//
// 以前这一排图标（播放 / 重新回答 / 复制 / 删除 / 反馈）常驻在气泡下面，
// 平时很吵。现在收进一张按需弹出的卡：功能一个不少，气泡下面干干净净；
// 以后要加功能，往这张卡里再加一行就行。
//
// 视觉语言和输入栏「+」那张原生小抽屉同一套：系统 sheet 自己画 grabber、
// 圆角和背景，内容全部走 CSS 全局变量（sheet 作用域），不另起一套皮。

struct MessageActionCard: View {

    let speakText: String
    /// 这条回复自带语音气泡时的音频文件：在就播它，不在就退回文字 TTS。
    var voiceFileURL: URL?
    /// 文字 TTS 入口。nil 时「播放」这一行不出现。
    var onSpeak: ((String) -> Void)?
    /// 暂停 / 继续。nil 时「播放」这一行不出现。
    var controller: (any SpeechControlling)?
    var onRegenerate: (() -> Void)?
    var onDelete: (() -> Void)?
    var onFeedback: ((String) -> Void)?

    @ObservedObject private var outputState = VoiceOutputState.shared
    @ObservedObject private var player = GlobalAudioPlayer.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showFeedback = false

    // MARK: 播放状态（跟旧操作条同一套判定）

    private var filePlaying: Bool { player.isPlaying && player.activeFileURL == voiceFileURL }
    private var filePaused: Bool { !player.isPlaying && player.isLoaded && player.activeFileURL == voiceFileURL }
    private var ttsPlaying: Bool { voiceFileURL == nil && outputState.isReadingAloud && !outputState.isPausedOrHeld }
    private var ttsPaused: Bool { voiceFileURL == nil && outputState.isPausedOrHeld }

    private var canPlay: Bool { voiceFileURL != nil || (onSpeak != nil && controller != nil) }

    private var playTitle: String {
        if filePlaying || ttsPlaying { return "暂停播放" }
        if filePaused || ttsPaused { return "继续播放" }
        return "播放语音"
    }

    private var playIcon: String {
        if filePlaying || ttsPlaying { return "pause.fill" }
        if filePaused || ttsPaused { return "play.fill" }
        return "speaker.wave.2.fill"
    }

    private var rowCount: Int {
        var n = 1 // 复制
        if canPlay { n += 1 }
        if onRegenerate != nil { n += 1 }
        if onFeedback != nil { n += 1 }
        if onDelete != nil { n += 1 }
        return n
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("这条回复")
                .font(ChatFont.font(12, weight: .medium))
                .foregroundStyle(CSSThemeVariables.textDim(scope: ThemeColorLayer.sheet))
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                if canPlay {
                    row(icon: playIcon, title: playTitle) { playAction() }
                    divider
                }
                if let onRegenerate = onRegenerate {
                    row(icon: "arrow.clockwise", title: "重新回答") {
                        dismiss()
                        onRegenerate()
                    }
                    divider
                }
                row(icon: "doc.on.doc", title: "复制") {
                    UIPasteboard.general.string = speakText
                    MinisToast.show(AppLocalized("Copied", comment: "Message action card: copied toast"),
                                    systemImage: "doc.on.doc")
                    dismiss()
                }
                if onFeedback != nil {
                    divider
                    row(icon: "text.bubble", title: "反馈") {
                        showFeedback = true
                    }
                }
                if let onDelete = onDelete {
                    divider
                    row(icon: "trash", title: "删除这条", destructive: true) {
                        dismiss()
                        onDelete()
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(CSSThemeVariables.card(scope: ThemeColorLayer.sheet))
            )
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(CSSThemeVariables.bg(scope: ThemeColorLayer.sheet))
        .presentationDetents([.height(CGFloat(rowCount) * 48 + 70)])
        .presentationDragIndicator(.visible)
        .sheet(isPresented: $showFeedback) {
            ChatFeedbackSheet { text in onFeedback?(text) }
        }
    }

    // MARK: 动作

    private func playAction() {
        if let url = voiceFileURL {
            if filePlaying || filePaused {
                player.togglePlayPause()
            } else if FileManager.default.fileExists(atPath: url.path) {
                player.play(url: url)
            } else {
                // 气泡文件被清理掉了：退回文字 TTS，总比哑了强。
                onSpeak?(speakText)
            }
            return
        }
        if ttsPlaying || ttsPaused {
            controller?.toggleSpeechPause()
        } else {
            onSpeak?(speakText)
        }
    }

    // MARK: 组件

    private func row(icon: String, title: String, destructive: Bool = false,
                     action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(ChatFont.font(16))
                    .foregroundStyle(destructive
                                     ? ChatColors.destructive
                                     : CSSThemeVariables.textMain(scope: ThemeColorLayer.sheet))
                    .frame(width: 24)
                Text(title)
                    .font(ChatFont.font(15))
                    .foregroundStyle(destructive
                                     ? ChatColors.destructive
                                     : CSSThemeVariables.textMain(scope: ThemeColorLayer.sheet))
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 15)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var divider: some View {
        Rectangle()
            .fill(CSSThemeVariables.divider())
            .frame(height: 0.5)
            .padding(.leading, 50)
    }
}
