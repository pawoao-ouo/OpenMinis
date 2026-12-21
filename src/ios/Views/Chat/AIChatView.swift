import AVFoundation
import AVKit
import ImageIO
import Combine
import GameController
import PhotosUI
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

private let minisLogger = AppLogger(category: "MinisURL")

/// Wrapper that resolves an AIChatViewModel from the cache.
/// Used as @StateObject so SwiftUI creates it once per AIChatView lifetime,
/// but the underlying `vm` is the cached (possibly still-running) instance.
@MainActor
private final class CachedViewModel: ObservableObject {
    let vm: AIChatViewModel
    /// True if this ViewModel was freshly created (not found in cache).
    let isNew: Bool
    /// Forwards the VM's objectWillChange to this wrapper so SwiftUI
    /// observes all @Published changes through the @StateObject.
    private var cancellable: AnyCancellable?

    init(sessionId: String?) {
        if let sessionId {
            let (cached, isNew) = ViewModelCache.shared.getOrCreate(for: sessionId)
            self.vm = cached
            self.isNew = isNew
            minisLogger.info("🔑DRAFT CachedViewModel.init sessionId=\(sessionId) vm=\(cached.vmInstanceId) isNew=\(isNew)")
        } else {
            let draft = ViewModelCache.shared.createDraft()
            self.vm = draft
            self.isNew = true
            minisLogger.info("🔑DRAFT CachedViewModel.init DRAFT vm=\(draft.vmInstanceId)")
        }
        // Forward VM's objectWillChange → this wrapper's objectWillChange
        // so that SwiftUI re-renders when any @Published property on `vm` changes.
        cancellable = vm.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }

        // iOS 16 fix: When NavigationStack recreates the @StateObject, the new
        // CachedViewModel may wrap a VM that already has messages loaded. Force
        // a re-render so SwiftUI picks up the current state, since objectWillChange
        // events between the old and new subscription may have been lost.
        if !isNew {
            DispatchQueue.main.async { [weak self] in
                self?.objectWillChange.send()
            }
        }
    }
}

// MARK: - Error Banner (extracted)

/// [redo-948 #3 / stack-overflow] 顶部错误横幅，整块从 `AIChatView.body` 里搬出来。
///
/// 为什么非搬不可：991 的崩溃是 `Thread stack size exceeded`，297 帧里 110 帧在
/// 解码泛型类型名。`AIChatView.body` 本就是个巨型泛型表达式，横幅内联在里面时
/// （按钮 + 闭包 + 图像 + 修饰符链）把嵌套深度顶过了线程栈。独立成 struct 后，
/// body 里只剩 `AIChatErrorBanner(vm:error:)` 一行，深度回到 948 原样还留余量。
///
/// 行为与搬出前完全一致：只在该行真能重试时出 Retry、生成中不出、接手失败横幅
/// 留着给一句 toast、长按复制、关闭按钮都不变。
struct AIChatErrorBanner: View {
    @ObservedObject var vm: AIChatViewModel
    let error: String

    /// retry() 真正会接手的那一行：最后一条非 QABubble 消息，而且必须是挂错的
    /// assistant。横幅只按这条出 Retry，才不会「点了只关横幅什么都不跑」或
    /// 「重跑一条无关回复」。
    ///
    /// [redo-948 #4-fix] 还要确认**这条横幅说的就是那一行的错误**。
    /// `vm.errorMessage` 与「哪条回复挂了错」之前没有绑定：删消息失败、找不到
    /// 历史这类非回合错误也会设 errorMessage，而只要记录末尾恰有一条挂错的
    /// assistant，横幅就冒出 Retry，点了重跑的是那条无关回复。
    /// 用文案相等把两者对上：回合失败的横幅文字与那一行的 `error` 是同一份
    /// 字符串（reportTurnFailure 两边写同一个 displayDesc），非回合错误对不上。
    /// 改动只在横幅内部，不碰 AIChatView.body。
    private var bannerRetryTarget: ChatMessage? {
        guard let idx = vm.messages.lastIndex(where: { !$0.isQABubble }) else { return nil }
        let msg = vm.messages[idx]
        guard msg.role == .assistant, let rowError = msg.error else { return nil }
        guard rowError == error else { return nil }
        return msg
    }

    var body: some View {
        // [T-error-detail-visible issue #368] 和气泡同一条：8 行、顶部对齐。
        // 群组失败把上游原因放在最后一行的位置，2 行永远看不到它。
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(ChatColors.destructive)
            Text(error)
                .font(.caption)
                .foregroundStyle(ChatColors.destructive)
                .lineLimit(8)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer()
            // 两个按钮各自独立成 struct：横幅自己的 body 也必须保持浅，
            // 否则只是把爆栈从 AIChatView.body 挪到横幅的 body 上。
            AIChatBannerRetryButton(vm: vm, target: bannerRetryTarget)
            AIChatBannerDismissButton(vm: vm)
        }
        .contentShape(Rectangle())
        .onLongPressGesture {
            // [P-26] 长按复制原来只有触觉反馈，没有视觉提示，旁白也不知道。
            copyError()
        }
        .accessibilityHint(Text("Long press to copy this error", comment: "VoiceOver hint for the error banner"))
        .accessibilityAction(named: Text("Copy error", comment: "VoiceOver action to copy the error text")) {
            copyError()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(ChatColors.destructive.opacity(0.12))
    }

    private func copyError() {
        UIPasteboard.general.string = error
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
        MinisToast.show(AppLocalized("Copied"), systemImage: "doc.on.doc.fill")
    }
}

/// 横幅上的 Retry：只在 `target` 非空、且当前没有在生成时出现。
/// 独立 struct，避免按钮的 label 闭包把外层 body 的泛型深度顶上去。
private struct AIChatBannerRetryButton: View {
    @ObservedObject var vm: AIChatViewModel
    let target: ChatMessage?

    var body: some View {
        if target != nil, !vm.isProcessing {
            Button(action: retry) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                    Text("Retry")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(ChatColors.primaryText)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(ChatColors.primaryText.opacity(0.12))
                .clipShape(Capsule())
            }
            .accessibilityLabel(Text("Retry"))
        }
    }

    private func retry() {
        if vm.retry() {
            vm.errorMessage = nil
            vm.forceScrollToBottom.send()
        } else {
            // 判定和点击之间状态变了：横幅留着，给一句反馈。
            MinisToast.show(
                AppLocalized("这条错误现在没法重试"),
                systemImage: "exclamationmark.triangle"
            )
        }
    }
}

/// 横幅右侧的关闭键。同样独立，保持横幅 body 浅。
private struct AIChatBannerDismissButton: View {
    @ObservedObject var vm: AIChatViewModel

    var body: some View {
        Button { vm.errorMessage = nil } label: {
            Image(systemName: "xmark")
                .font(.caption)
                .foregroundStyle(ChatColors.secondaryText)
        }
        // [T-ios-voiceover-labels] Otherwise announced as "xmark".
        .accessibilityLabel(Text("Dismiss error", comment: "VoiceOver label for the button that dismisses the error banner"))
    }
}

// MARK: - Color Palette (clean light theme)

@MainActor
enum ChatColors {
    private static var studio: AppearanceStudio { .shared }
    static var background: Color {
        studio.hasWallpaper(ThemeColorLayer.chat) ? .clear : studio.color(.canvas, scope: ThemeColorLayer.chat)
    }
    static var secondaryBg: Color {
        studio.color(.surface, scope: ThemeColorLayer.chat).opacity(studio.surfaceOpacity)
    }
    /// 小方块图标底。原先输入栏走 mutedSurface、消息操作栏走 surface，
    /// 两处同一种控件挂两个角色，怎么调都只能对一半。现在统一走 iconTile。
    static var inputIconBg: Color {
        studio.color(.iconTile, scope: ThemeColorLayer.chat).opacity(studio.surfaceOpacity)
    }
    /// 胶囊/徽章底。
    static var chipBg: Color {
        studio.color(.chip, scope: ThemeColorLayer.chat).opacity(studio.surfaceOpacity)
    }
    static var inputIconBorder: Color { studio.color(.border, scope: ThemeColorLayer.chat) }
    static var inputBg: Color {
        studio.color(.field, scope: ThemeColorLayer.chat).opacity(studio.surfaceOpacity)
    }
    /// [T-composer-glass 11-10] 玻璃路的底色：field 色 × surfaceOpacity × 玻璃系数 0.35。
    ///
    /// 默认 0.88 × 0.35 ≈ 0.31：奶粉壁纸底框能透出来，16% 暗膜 + 玻璃模糊
    /// 兜着占位字。装扮页那颗全局滑杆还管着它（单调：滑杆 0.35→0.12，
    /// 1.0→0.35），但玻璃永远不回实底——要实底走无障碍回落的 inputBarSolid。
    /// inputBg 本身不动：它是主题 field 色的直读值；surfaceOpacity 默认
    /// 0.88 也不动，别的面都靠它。压透只走玻璃这一处。
    static var inputGlassBg: Color {
        studio.color(.field, scope: ThemeColorLayer.chat)
            .opacity(studio.surfaceOpacity * 0.35)
    }
    /// [T-composer-glass 11-10] 输入栏实底——现在只是无障碍回落。
    ///
    /// 2026-11-10 之前它是真栏的底：输入栏是唯一一块「永远压着内容」的皮，
    /// 以前它跟别的卡面一样吃 `surfaceOpacity`，她调低之后这层就变半透，底下
    /// 的图和字直接透出来，整条栏看着脏，键也像飘在内容上，所以当时钉死最低
    /// 0.94。她现在亲口改成液态玻璃、盖过 378 号那条，平时走玻璃；这层只在
    /// 减弱透明度 / 增强对比度开着时用，保证字一定读得清。0.94 下限留着，
    /// 是还看得出一丝层次、又不透字的极限。
    static var inputBarSolid: Color {
        studio.color(.field, scope: ThemeColorLayer.chat)
            .opacity(max(studio.surfaceOpacity, 0.94))
    }
    /// ChatInputBar 的输入框色片还在读这两个,别照着 378 号审计当死代码删。
    static var sendButton: Color { studio.color(.accent, scope: ThemeColorLayer.chat) }
    static var sendButtonDisabled: Color { studio.color(.secondaryText, scope: ThemeColorLayer.chat).opacity(0.4) }
    static var inputBorder: Color { studio.color(.border, scope: ThemeColorLayer.chat) }
    static var primaryText: Color { studio.color(.primaryText, scope: ThemeColorLayer.chat) }
    /// 主键实心圆上的图标色。不能用 background：有壁纸时它是 .clear，
    /// 黑圆上的箭头/暂停/波形直接隐形——她截图里「黑乎乎一个圆」就是这个。
    /// 系统背景色跟 primaryText 的明暗正好相反（浅色主题黑圆白图标，
    /// 深色主题白圆黑图标）。
    static var onPrimaryText: Color { Color(uiColor: .systemBackground) }
    /// [bubble-grouping] My-bubble text only. Unset, it follows
    /// primaryText; set on the bubble page, it no longer moves global text.
    /// [bubble-foundation] A pack's own text colour wins when the
    /// applied pack carries one (its background may be an image, on
    /// which the theme slot could be unreadable); otherwise the
    /// theme slot, as before. Shop and detail resolve the same way
    /// from the pack record, so text colour cannot disagree
    /// between sample and live.
    static var bubbleText: Color { MinisThemeShape.packTextColor(user: true) ?? studio.color(.bubbleText, scope: ThemeColorLayer.chat) }
    /// [fixer-F1] AI-bubble text only, mirror of bubbleText. Unset, it
    /// follows primaryText; set on the bubble page, it drives the AI
    /// message body (markdown label colour) and nothing else.
    static var assistantBubbleText: Color { MinisThemeShape.packTextColor(user: false) ?? studio.color(.assistantBubbleText, scope: ThemeColorLayer.chat) }
    static var secondaryText: Color { studio.color(.secondaryText, scope: ThemeColorLayer.chat) }
    /// [T-04] 以前是「次文字 × 0.72」，`tertiaryText` 这个角色全仓没人读，
    /// 面板上那一行的色样和还原箭头只是装饰。现在真读角色。
    static var tertiaryText: Color { studio.color(.tertiaryText, scope: ThemeColorLayer.chat) }
    /// [T-42] 不可用态。以前没有这个角色，按钮变灰只能借用次文字或者
    /// 硬压透明度——把次文字调亮，不能点的按钮看着就跟能点一样。
    static var disabled: Color { studio.color(.disabled, scope: ThemeColorLayer.chat) }
    static var userBubble: Color {
        studio.color(.userBubble, scope: ThemeColorLayer.chat).opacity(bubbleAlpha)
    }
    static var assistantBubble: Color {
        studio.color(.assistantBubble, scope: ThemeColorLayer.chat).opacity(bubbleAlpha)
    }
    /// [T-bubble-opacity-slider][v3 09-10] Was `min(bubbleOpacity,
    /// surfaceOpacity)` — the card-opacity cap silently clamped the top of
    /// the bubble slider (anything above surfaceOpacity, default 0.88, did
    /// nothing: the "调不动" bug). The slider now drives the bubble alpha
    /// DIRECTLY: 0.15 = very see-through, 1.0 = solid. Cards keep their own
    /// surfaceOpacity knob; the two no longer fight.
    private static var bubbleAlpha: Double {
        studio.bubbleOpacity
    }
    static var toolBg: Color {
        // [10-15 1-4 醒醒] 工具卡归入卡片体系：消费点改走卡片角色（surface），旧 toolCard 键仍保留兼容读取
        studio.color(.surface, scope: ThemeColorLayer.chat).opacity(studio.surfaceOpacity)
    }
    static var toolBorder: Color { studio.color(.border, scope: ThemeColorLayer.chat).opacity(0.75) }
    static var accent: Color { studio.color(.accent, scope: ThemeColorLayer.chat) }
    static var shellText: Color { studio.color(.shellText, scope: ThemeColorLayer.chat) }
    static var success: Color { studio.color(.success, scope: ThemeColorLayer.chat) }
    static var warning: Color { studio.color(.warning, scope: ThemeColorLayer.chat) }
    static var destructive: Color { studio.color(.destructive, scope: ThemeColorLayer.chat) }
}

// MARK: - Main View

/// 输入栏点击区形状：在原控件四周按像素外扩（正值 = 往外长）。
/// 这版 SwiftUI 的 `inset(by:)` 只有 CGFloat 重载，负 EdgeInsets 编不过，
/// 所以自己画一个圆角矩形。
private struct ComposerHitShape: Shape {
    var top: CGFloat = 0
    var leading: CGFloat = 0
    var bottom: CGFloat = 0
    var trailing: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let r = CGRect(x: rect.minX - leading,
                       y: rect.minY - top,
                       width: rect.width + leading + trailing,
                       height: rect.height + top + bottom)
        return Path(roundedRect: r, cornerRadius: 22, style: .continuous)
    }
}

struct AIChatView: View {
    var sessionId: String? = nil
    /// The draft ID from the parent (e.g. "__new__<UUID>") for notification correlation.
    var draftId: String? = nil
    /// Model group to bind when creating a new session (from long-press FAB).
    var initialGroupId: String? = nil
    @EnvironmentObject var shareCoordinator: ShareCoordinator
    @StateObject private var cached: CachedViewModel

    /// The actual ViewModel — always derived from the @StateObject to avoid
    /// the @ObservedObject re-init-on-body-recompute problem.
    /// CachedViewModel is ObservableObject and forwards objectWillChange from its vm,
    /// so SwiftUI observes changes through `cached`.
    private var vm: AIChatViewModel { cached.vm }

    /// Binding to vm.inputText, routed through the stable @StateObject.
    private var inputTextBinding: Binding<String> {
        Binding(
            get: { cached.vm.inputText },
            set: { cached.vm.inputText = $0 }
        )
    }

    init(sessionId: String? = nil, draftId: String? = nil, initialGroupId: String? = nil) {
        self.sessionId = sessionId
        self.draftId = draftId
        self.initialGroupId = initialGroupId
        // [T-ios-aichatview-eager-cachedvm] Build the CachedViewModel INSIDE the
        // StateObject autoclosure so SwiftUI only constructs it the first time
        // this view's StateObject is created — NOT on every struct re-init.
        // ContentView re-evaluates its body (and thus re-inits AIChatView)
        // whenever ANYTHING it observes changes — a sync recentFetchTimer fire,
        // a scenePhase.active transition, an unrelated @Published — none of
        // which should rebuild the view model. The previous `let c =
        // CachedViewModel(...)` ran eagerly before the autoclosure, so every
        // such re-init did a ViewModelCache lookup + Combine sink + an
        // objectWillChange.send (which itself re-triggered updateUIViewController
        // / applySubViewportCompensation). The MLTRACE idle-window capture showed
        // AIChatView.init firing 8× with no user navigation, each tracking a
        // recentFetchTimer / scenePhase event. Deferring construction makes the
        // re-init a no-op when the StateObject already exists. CachedViewModel.init
        // logs its own creation (🔑DRAFT), so the redundant per-init [SessionLoad]
        // line is dropped.
        _cached = StateObject(wrappedValue: CachedViewModel(sessionId: sessionId))
        AIChatViewModel.onAppearTimestamp = CFAbsoluteTimeGetCurrent()
    }
    @StateObject private var oauth = ClaudeOAuthManager.shared
    @StateObject private var geminiOAuth = GeminiOAuthManager.shared
    // Face ID lock state moved into `SessionLockGateOverlay` (separate
    // struct) — keeping the @State / @ObservedObject here pushed the
    // body's generic-type depth past iOS 26's runtime metadata budget
    // and triggered an EXC_BAD_ACCESS stack-overflow during
    // `__swift_instantiateConcreteTypeFromMangledNameV2`.
    @StateObject private var speechManager = SpeechRecognitionManager.shared
    @ObservedObject private var mentionIndex = FileMentionIndex.shared
    @ObservedObject private var configStore = ProviderConfigStore.shared
    @ObservedObject private var fontSettings = FontSettings.shared
    @ObservedObject private var deepLink = DeepLinkCoordinator.shared
    @Environment(\.dismiss) private var dismiss
    /// [liquid-collapsed 11-23] 收起态：没输入、没附件、没在编辑、没开语音时，
    /// 输入栏只占一行（[+][占位][表情][主键]），照 HTML 的 .is-collapsed。
    /// 默认收起——HTML 首屏展开，但我们的会话页一进来就该是干净的。
    @State private var composerCollapsed: Bool = true

    /// [voice-tap-collapse 11-23] 「视觉上到底是不是收起态」的唯一判定。
    ///
    /// 为什么需要一个统一入口：收起外观（圆角 28、底部内边距 10）
    /// 原来直接读 `composerCollapsed`，但渲染层要多挡一个条件
    /// （语音态不画单行）。两处读的不是同一个东西，只要
    /// `composerCollapsed == true` 而 `voiceInputActive == true`，
    /// 就会「画两行、用收起态圆角」——跨会话重建时就是这样：
    /// `composerCollapsed` 回到初值 true，而 voiceInputActive 是单例、一直是
    /// true，onChange 因为值没变也不会触发，错位会一直停在那儿。
    ///
    /// 所以外观和渲染都必须读这一个，不许再直接读 composerCollapsed。
    /// 它是 Bool，不进泛型类型名，不碰 599 那条符号长度红线。
    private var isComposerCollapsed: Bool {
        // [fixed-key 12-06 醒醒] 不再有「收起态」。上游的输入栏始终是两行骨架，
        // 发送/暂停键钉在底行右端，只有图标换、位置不动。我们原来一收一展会
        // 换整行、换另一颗键，看着就是键在跳。收起码先留着不用。
        false
    }
    @State private var inputFocused: Bool = false
    @State private var inputHasSelection: Bool = false
    @State private var inputIsScrollable: Bool = false
    /// [T-ios-composer-swipe-send-at-bottom] True when the composer's text is
    /// scrolled to its end (or is short enough not to scroll). Combined with
    /// `inputIsScrollable` to decide whether a vertical drag belongs to the
    /// text's inner scroll or to swipe-to-send. Starts `true` because an empty
    /// composer has nothing to scroll.
    @State private var inputAtScrollBottom: Bool = true
    /// 键盘这一次动画的时长曲线。面板开合跟着它走,不收自己的弹簧。
    @State private var keyboardAnim: Animation = .easeOut(duration: 0.25)
    /// 同一次的时长数字版:动画用 Animation,延迟要用秒。
    @State private var keyboardAnimDuration: Double = 0.25
    /// [send-instant 12-05] 发送/入队那一帧不再冻结主键字形。895 打回：空输入框上
    /// 挂着 0.5 秒黑色箭头，中断时键又慢界面半拍。现在键只认 vm.isProcessing，
    /// 和上游、AICat 同一条：发送那次赋值同帧切态，不等动画。
    @State private var sendHousekeepingTask: Task<Void, Never>?
    /// [send-collapse-guard 12-05] 发送之后不许再自动收起，直到她下一次把
    /// 焦点放回输入框。贴纸那条路文字是空的，收起判断会在发送后放行，
    /// 一收就换掉整棵栏（两颗不同的 Button），键就跑到栏外面。
    @State private var collapseBlockedAfterSend = false
    /// [sticker-row-preclear 12-05] 点发送那一刻先把贴纸条收掉（不带动画），
    /// 让行高变化发生在任何过渡动画开始之前。以前它是在 vm.send() 里被
    /// 清掉的，正好落在按键回弹和抽屉收起中间，行高一变键就跟着挪。
    @State private var hidePendingStickerRow = false
    @State private var inputBarHeight: CGFloat = 0
    /// [input-bar-fallback-pulse] Opacity for the fallback ring around the
    /// input-bar capsule (animated 3× pulse on model fallback — same color,
    /// strength and timing as the old title pulse). Rests at 0: the signal
    /// is brief, never a permanent badge.
    @State private var fallbackPulseOpacity: Double = 0
    /// [T-composer-single-anchor] 输入栏那一摞（浮窗键 + 一起听胶囊 + 输入栏）的实测高度。
    /// 斜杠/提及弹窗只认这一个数字，不再三段相加。
    @State private var composerStackHeight: CGFloat = 0

    /// 一起听胶囊占的高度：只一处定义，见 TogetherMiniBar.stackHeight（48 胶囊 + 2 间距）。
    private var showTogetherBar: Bool {
        // [T-together-capsule-only 11-10] 常驻小胶囊开关由 TogetherState.showMiniBar 控制。
        // [一起听全修 12-20] 暂停常驻不消失（借 Spotify mini player）：只要
        // 有歌（播放器装着或 state 里记着）就挂着，播放键常驻。关闭时永远不显示。
        guard togetherHub.state.showMiniBar else { return false }
        return togetherPlayer.isPlaying || togetherPlayer.isActive || togetherHub.state.track != nil
    }

    private var togetherBarInset: CGFloat {
        showTogetherBar ? TogetherMiniBar.stackHeight : 0
    }
    @State private var inputBarHeightDebounce: Task<Void, Never>?
    /// [T-send-composer-shrink-absorb] The composer's undebounced height. The
    /// list reads it to take a just-released shrink out of its bottom inset
    /// before the debounced `inputBarHeight` lands, so a sent message fills the
    /// space the composer gives up instead of pushing the conversation up and
    /// then dropping it back.
    @State private var composerLiveHeight = ComposerLiveHeight()
    /// [T-inputbar-stretch] Delay before the plus drawer opens after a keyboard
    /// dismissal. Long enough for the keyboard's own animation to finish
    /// driving the bottom inset, short enough to still read as one gesture.
    static let keyboardDismissLead: TimeInterval = 0.24
    /// [K-2] Delay before a drawer tile may present anything. The drawer's own
    /// exit animation is 250ms; presenting while it is still in the tree makes
    /// SwiftUI drop the presentation. Deliberately longer than the animation
    /// and longer than `keyboardDismissLead` — this is about the drawer, not
    /// the keyboard.
    static let drawerExitLead: TimeInterval = 0.3
    /// [T-voice-inputbar-anim-tail] The most recent ON-SCREEN composer height
    /// reported by onGeometryChange. The debounced commit reads THIS instead of
    /// the height captured when its 300ms timer was armed: the panel's
    /// expand/collapse + transcript-band animations are 280ms, so the value that
    /// arms the timer is routinely a mid-animation sample, and committing it
    /// froze the bottom inset at a transitional height (log 07-14 15:34:
    /// settled=312.67 / 363 while the panel was really 232 → 210). Writing every
    /// callback here and committing the freshest one makes the debounce a
    /// genuine trailing edge.
    @State private var latestInputBarFrameH: CGFloat = 0
    /// [T-voice-inputbar-collapse-selfheal] Liveness signal for the composer's
    /// geometry reporting: bumped on EVERY onGeometryChange callback (including
    /// off-screen ones, which still prove the host is laying out), plus the wall
    /// clock of the last one. The foreground health probe compares the tick
    /// across a 900ms window to tell "the composer woke up" apart from "the host
    /// is silent and the bottom of the screen is blank" — the 2026-08-18 01:29
    /// failure, where the last callback preceded the blank bar by minutes.
    @State private var inputBarGeometryTick: Int = 0
    @State private var inputBarLastGeometryAt: CFAbsoluteTime?
    @State private var inputBarHealthProbe: Task<Void, Never>?
    /// [T-voice-inputbar-stale-height] False until the FIRST non-zero
    /// inputBarHeight lands. The first write (session open / initial composer
    /// layout) is applied IMMEDIATELY (leading edge) so the message list computes
    /// the correct bottom inset on its very first pass and snaps straight to the
    /// bottom — no visible "scroll, pause, scroll" from a late debounced correction
    /// (regression from pure trailing-edge debounce). Only SUBSEQUENT height
    /// changes (voice compact↔expanded transitions that sample mid-animation
    /// frames) go through the 300ms trailing debounce that fixes the stuck
    /// stale-height voice-panel-blank bug.
    @State private var didSeedInputBarHeight = false
    /// Swipe-up-to-send drag progress in 0...1. Drives the floating send-arrow
    /// hint opacity / scale and acts as the threshold check on gesture end.
    /// Only updated while the input field has non-empty text.
    @State private var sendSwipeProgress: CGFloat = 0
    /// Live finger location within the input-bar coordinate space while a
    /// swipe-up-to-send drag is in progress. Drives the floating send-arrow
    /// hint position so it visually follows the user's finger.
    @State private var sendSwipeLocation: CGPoint = .zero
    /// [T-ios-composer-swipe-send-at-bottom] Drag translation at the moment
    /// swipe-to-send took over from the composer's inner scroll, so send
    /// progress is measured from THERE rather than from the drag's origin.
    ///
    /// Without this, one continuous drag that scrolls a long value to its end
    /// would hand off to send with the whole scroll distance already banked in
    /// `value.translation.height` — instantly past the 120pt threshold, sending
    /// a message the user never asked to send. Reset to nil whenever the gesture
    /// ends or the send branch is not active, so each hand-off re-anchors.
    @State private var sendSwipeAnchor: CGFloat?
    /// Vertical drag distance (points) above which a swipe-up release fires
    /// `performSend()`. Below this, the hint animates away with no action.
    private static let kSendSwipeThreshold: CGFloat = 120
    /// Progress fraction (0...1) at which the release-to-send threshold
    /// engages: haptic tick fires, capsule is fully opaque, and lifting the
    /// finger sends. Set below 1.0 so users get earlier confirmation that
    /// they've reached the trigger zone.
    private static let kSendSwipeArmFraction: CGFloat = 0.8

    /// [T-ios-composer-swipe-send-at-bottom] Whether a vertical drag on the
    /// input bar belongs to swipe-to-send rather than the composer text's own
    /// inner scroll.
    ///
    /// Previously this was just `!inputIsScrollable`: the moment the text
    /// overflowed, swipe-to-send was disabled outright and every vertical drag
    /// went to the scroll view — even once the user had already read to the end
    /// and further dragging could not move the content. Now the scroll gets
    /// first claim only while it still has somewhere to go: the user scrolls the
    /// long text through to the bottom, and from there another upward drag
    /// arms the send, matching how a short (non-overflowing) value behaves.
    ///
    /// `inputAtScrollBottom` is trivially true when the text does not overflow,
    /// so the short-text path is unchanged by construction.
    private var swipeToSendAllowed: Bool {
        !inputIsScrollable || inputAtScrollBottom
    }

    @State private var floatingBarHeight: CGFloat = 0
    /// 装扮中心 → 聊天 →「工具预览」。开了才挂悬浮工具条，拨动立刻生效。
    @AppStorage("toolPreviewEnabled") private var toolPreviewEnabled: Bool = true
    /// 悬浮工具条当前高度，给消息列表底部留白用（不挡最后一条消息）。
    @State private var toolPreviewBarHeight: CGFloat = 0
    @State private var showFileBrowser = false
    // [T-browser-download-ux-v2] Downloads panel + "Show in Files" locate target.
    @State private var showDownloadsPanel = false
    @State private var locateDownloadTarget: DownloadLocateTarget?
    /// Total session count snapshot (persisted in DB) — used to decide
    /// whether to show the New-Chat onboarding directory grid. Only the
    /// "first-time, no sessions yet" case shows it; returning users with
    /// any prior chat skip the grid even when starting a new draft.
    /// Populated lazily on first appearance.
    @State private var totalSessionCount: Int? = nil
    @State private var showBrowserSheet = false
    @State private var showTerminal = false
    @State private var terminalInitCommand: String?
    @State private var showAttachmentMenu = false
    @ObservedObject private var togetherPlayer = TogetherPlayer.shared
    /// 小胶囊开关跟着 state 走，不然在抽屉里关掉了主界面不知道。
    @ObservedObject private var togetherHub = TogetherStateHub.shared
    /// 加号的原生小抽屉（[T-composer-oneshot]）。
    @State private var showPlusSheet = false
    @State private var showStickerPanel = false
    /// [K-2] The tile the user tapped, while the drawer is still animating out
    /// and the sheet has not been asked for yet. Non-nil = a tap is in flight,
    /// so another tap must not arm a second presentation for the same runloop.
    @State private var pendingPanelAction: PlusPanelItemType?
    @State private var showVoiceSettingsSheet = false
    @State private var isDropTargeted = false
    @State private var showCamera = false
    @State private var showPhotoPicker = false
    @State private var showDocumentPicker = false
    @State private var showMoveToSheet = false
    /// [audit-C1] 回调卡点开详情的投递口：卡片原样发 openAgentCallback 通知，
    /// 本会话的宿主在这里接住，用与工具卡同一张 ToolLiveSheet 呈现。
    @State private var callbackDetailTarget: AgentCallbackDetailTarget?
    // [batch7][T-agent-transcript-navbar] Sub agent transcript opened from a
    // notification tap / intent / debug RPC. Opening from the block card or
    // the tool sheet stacks its own presentation instead.
    @State private var helperSheetTarget: HelperSheetTarget?
    @State private var showClearChatConfirm = false
    /// [T-regen-truncate-confirm] 编辑旧消息再发送会截掉这条之后的全部对话，
    /// 跟重发/重新回答一样先确认；取消时不动草稿、不动编辑态。
    @State private var showEditTruncateConfirm = false
    @State private var editTruncateCount = 0
    /// [T-send-gate] 确认过后要接着做哪种发送。上滑/排队/语音/回车原来各走各的
    /// 分支，编辑态只有「保存编辑」这一条会问截断；现在所有入口先落到 routeSend，
    /// 确认通过后再按这里记下的意图继续，意图本身不会变。
    @State private var pendingSendIntent: SendIntent = .send
    /// [T-action-bar 09-12] Assistant action bar delete needs an explicit
    /// confirmation because the safe data-consistent operation removes the
    /// whole turn (its preceding user prompt + every following message).
    @State private var pendingAssistantDeleteId: UUID?

    /// [T-message-action-card 12-07 醒醒] 长按卡片和反馈弹窗都是本页的 overlay：
    /// iOS 26 的系统 sheet 透明底失效（FB23093425，小 detent 还会套玻璃），
    /// 自己画才能保持小抽屉的样子。
    @State private var actionCardPayload: MessageActionPayload?
    @State private var feedbackPayload: MessageActionPayload?
    /// [T-new-chat-menu-entry] Confirmation gate for "New Chat" from the "…"
    /// menu while the current session is still streaming: stopping the task is
    /// destructive enough to warrant an explicit confirm.
    @State private var showNewChatStopConfirm = false
    // [inline-voice] Inline voice input mode: the composer's text area becomes a
    // VAD waveform + live transcript when active. Backed by a shared in-memory
    // preference so the voice/text choice carries across sessions (reset on cold
    // start), like an input method's current state.
    @ObservedObject private var voiceMode = VoiceModePreference.shared
    private var voiceInputActive: Bool {
        get { voiceMode.isVoiceActive }
        nonmutating set { voiceMode.isVoiceActive = newValue }
    }
    @StateObject private var voiceVM = VoiceInputViewModel()
    /// 听写条里手动 AI 纠错：跑的过程中防重复点；
    /// 首次使用先弹一次同意（数据只留在本机）。
    @State private var dictationCorrecting = false
    @State private var showDictationCorrectionConsent = false
    // Observe the in-app language so the view's body re-runs the moment
    // the user switches it. Without this, parts of the chat surface that
    // hold UIKit-bridged strings (PastableTextView placeholder, etc.)
    // keep their captured-at-makeUIView text until the next unrelated
    // state change forces a re-evaluate. The body re-eval propagates the
    // new `String(localized:)` result through to `updateUIView`, which
    // already syncs the placeholder UILabel via its viewWithTag(999) path.
    @AppStorage("appLanguage") private var observedAppLanguage: String = ""
    @State private var compactConfirmMessageId: UUID?
    @State private var showModelPicker = false
    /// [T-together-room-entry 11-11] 加号抽屉里「一起听」的整页入口。
    /// 小胶囊只在有歌在放时出现,她不点歌就找不到地方进,所以这里留一个常驻入口。
    @State private var showTogetherRoom = false
    @State private var showThinkingLevelSheet = false
    @State private var showSessionSkills = false
    @State private var showSessionMCPs = false
    @State private var showSessionMemory = false
    /// [P-05] 内核启动失败页的「看日志」开关。
    @State private var showKernelLogs = false
    @State private var showTokenUsage = false
    // [T-ios-json-open-provider-import-prompt] A shared/opened JSON file that
    // looks like a Provider export (providerType + credentialType + models)
    // prompts the user to choose: import as a provider, or add as a chat
    // attachment. Captured here while the confirmationDialog is up — the JSON
    // string for import + a temp-copied file URL for the attachment path
    // (the original shared file is cleaned up right after ingestion).
    @State private var pendingProviderImport: PendingProviderImport?
    @State private var providerImportResult: String?
    @State private var screenshotPreview: ChatScreenshotPreview?
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var attachmentGridHeight: CGFloat = 0
    // [voice-inline 11-23] `transcriptHeight` 删掉了：它只喂旧的录音分支里
    // 那个转写滚动区的高度夹取，那个分支已经下掉。
    /// Tracks how much of recognizedText has already been appended to inputText.
    @State private var lastRecognizedLength: Int = 0
    /// Intent-based auto-scroll: stays true until the user actively scrolls up
    @State private var topSafeAreaInset: CGFloat = 59
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.scenePhase) private var scenePhase
    /// [input-bar-liquid-glass] Reduce Motion: when the system setting is on,
    /// the breathing beads/glow show statically with no looping animation
    /// (mirrors the HTML's prefers-reduced-motion block) and no mount/unmount
    /// transition — same @Environment key the rest of the app uses
    /// (PressableStyle, TogetherMiniBar).
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // MARK: - [T-ipad-composer-resize] Draggable composer height (iPad only)

    /// Persisted composer height as a FRACTION of screen height (e.g. 0.5).
    /// 0 = never resized, so the composer keeps its natural content-driven
    /// height. Stored as a fraction rather than points so the preference
    /// survives rotation, Split View resizes and a move to another iPad.
    @AppStorage("chat.composer.heightFraction") private var composerHeightFraction: Double = 0
    /// Live delta while a drag is in flight, in POINTS. Kept separate from the
    /// persisted fraction so an in-progress drag never writes to defaults and a
    /// cancelled gesture leaves no trace.
    @State private var composerDragOffset: CGFloat = 0

    /// The drag handle is iPad-only: on iPhone the composer is already close to
    /// the keyboard and a 50%-height composer would leave no readable
    /// transcript, so the affordance is not offered there.
    private var composerResizeEnabled: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// Upper bound for the composer: half the screen. Beyond this the chat
    /// transcript stops being usable, which is the point of the feature's cap.
    private var composerMaxHeight: CGFloat { UIScreen.main.bounds.height * 0.5 }

    /// The resolved text-view height, or nil to let the composer size itself.
    ///
    /// nil is the untouched default — the composer grows with its content up to
    /// the built-in ~120pt cap, exactly as before this feature. Once the user
    /// drags, the stored fraction becomes a FLOOR that the text view is pinned
    /// to, clamped to [default, 50% of screen].
    private var composerTextHeight: CGFloat? {
        guard composerResizeEnabled else { return nil }
        let base = composerHeightFraction > 0
            ? UIScreen.main.bounds.height * composerHeightFraction
            : 0
        // A drag in flight applies even before anything is persisted, so the
        // very first drag has something to move away from.
        guard base > 0 || composerDragOffset != 0 else { return nil }
        let start = base > 0 ? base : Self.composerDefaultHeight
        return min(max(start + composerDragOffset, Self.composerDefaultHeight), composerMaxHeight)
    }

    /// The composer's natural cap when it has never been resized. Also the
    /// LOWER bound for a drag, per the requirement that the default height is
    /// the minimum.
    static var composerDefaultHeight: CGFloat { PastableUITextView.defaultMaxHeight }
    @ObservedObject private var appearanceStudio = AppearanceStudio.shared

    /// Composer placeholder name for sessions without a generated title. Sourced
    /// from SOUL.md (`name`), falls back to "Minis". Refreshed on .soulMdChanged.
    @State private var soulName: String = SoulStore.cachedMetadata.name.isEmpty
        ? "嘟嘟" : SoulStore.cachedMetadata.name

    /// True when any sheet or fullScreenCover is presented (suppress auto-focus to avoid keyboard bugs).
    private var hasOverlayPresented: Bool {
        showFileBrowser || showBrowserSheet || showTerminal || showCamera
            || showPhotoPicker || showDocumentPicker || showModelPicker
            || showTokenUsage || showSessionSkills
            || showSessionMCPs || showSessionMemory || showMoveToSheet
            || showThinkingLevelSheet || showDownloadsPanel
            || locateDownloadTarget != nil
            || screenshotPreview != nil || previewImageFile != nil
            || imageGallery != nil || previewVideoFile != nil
            || previewAudioFile != nil || previewTextFile != nil
            || previewMarkdownFile != nil || previewHTMLFile != nil
            || previewDocumentFile != nil || shareFile != nil
            || safariURL != nil || fullBrowserURL != nil
            || pendingProviderImport != nil
            // [P-13] 漏了这 4 个弹窗，开着它们时回复结束仍会弹键盘。
            || callbackDetailTarget != nil || helperSheetTarget != nil
            || showVoiceSettingsSheet
            || showKernelLogs
            || actionCardPayload != nil || feedbackPayload != nil
    }

    /// Tracks whether this ChatView is the currently visible screen.
    /// Set to false in onDisappear (e.g. when another page is pushed),
    /// used to suppress auto-focus so the keyboard doesn't pop up behind other pages.
    @State private var isChatViewVisible: Bool = false


    // minis-clone:// link preview sheet state — hoisted from MinisOpenURLHandler so
    // sheet presentation originates from a stable window-hierarchy root and
    // plays its slide-up transition correctly. See MinisOpenURLHandler for rationale.
    @State private var previewImageFile: URL?
    @State private var imageGallery: GalleryPresentation?
    @State private var previewVideoFile: URL?
    /// [B28 R10] 待全屏展示的放大代码块（由卡片上的放大按钮经路由送过来）。
    @State private var codeBlockCover: ChatCodeBlockCover?
    @State private var previewAudioFile: URL?
    @State private var previewTextFile: URL?
    @State private var previewMarkdownFile: URL?
    @State private var previewHTMLFile: URL?
    @State private var previewDocumentFile: URL?
    @State private var shareFile: URL?
    @State private var safariURL: URL?
    @State private var fullBrowserURL: URL?
    @State private var fullBrowserIsLocal = false
    /// Filename to show in the "file missing" alert. Set by `handleMinisURLTap`
    /// when `resolveMinisFileURL` returns nil for a tapped `minis-clone://` link
    /// (file was deleted, the session was pruned, or iCloud hasn't synced yet).
    @State private var missingMinisFileName: String?

    /// The main browser sheet content, extracted from the body's giant
    /// modifier chain so the type checker stays under its time budget
    /// (inline BrowserSheetView + two takeover closures timed out the
    /// whole chat-root expression).
    @MainActor
    private var browserSheet: some View {
        BrowserSheetView(pool: vm.browserTabPool,
                         isAgentBusy: vm.browserTabPool.isAgentBrowsing,
                         onTakeover: { vm.browserTakeoverActive = true },
                         isTakeoverActive: vm.browserTakeoverActive,
                         onTakeoverDone: { vm.resumeFromBrowserTakeover() })
    }

    /// [10-19 醒醒] 视觉小说模式。读主题包，改设置立刻生效。
    private var novelMode: AppearanceNovelMode {
        AppearanceNovelMode.parse(AppearanceStudio.shared.currentThemePack().novelMode)
    }

    var body: some View {
        chatStageLifecycle
    }

    /// body 拆成七段：原来整条修饰链（1200 行、近百个 modifier）挤在同一个
    /// 表达式里，慢一点的机器上编译器类型检查会超时。每段一个 `some View`
    /// 属性，类型树和原来一模一样，只是分成几个表达式分别检查。
    private var chatStageBase: some View {
        ZStack {
            // [10-19 醒醒] 视觉小说模式。立绘铺在最底下，不改消息数据。
            if novelMode == .stage || novelMode == .galgame {
                NovelStageBackdrop(personaID: vm.sessionPersonaId ?? PersonaStore.currentID())
            }
            // Messages — floating tool preview overlaid at bottom
            messagesArea
                .safeAreaInset(edge: .top, spacing: 0) {
                    // Error banner
                    if let error = vm.errorMessage {
                        // [redo-948 #3 / stack-overflow] 整块横幅抽成独立 View：
                        // AIChatView.body 只留这一行。内联在 body 里时，泛型类型
                        // 嵌套过深，Swift 运行时解码类型名递归爆栈（991 ips 崩点）。
                        AIChatErrorBanner(vm: vm, error: error)
                    }
                    // Transient notice (e.g. request-level image budget
                    // elision). Auto-dismisses after ~4s.
                    if let notice = vm.transientNotice {
                        Text(notice)
                            .font(ChatFont.font(12))
                            .foregroundStyle(ChatColors.primaryText)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(ChatColors.secondaryBg)
                            .onAppear {
                                let captured = notice
                                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                                    if vm.transientNotice == captured {
                                        vm.transientNotice = nil
                                    }
                                }
                            }
                    }
                }
                .overlay(alignment: .bottom) {
                    // Tool preview + input bar stacked at the bottom.
                    // Both overlay on top of the message list for immersive scrolling.
                    //
                    // The slash / mention popup is attached to THIS stack as
                    // a `.overlay(alignment: .bottom)` on a placeholder
                    // sitting just above the input bar — that way SwiftUI's
                    // own layout pins the popup's bottom edge to the input
                    // bar's top edge directly, with no `inputBarHeight`
                    // @State round-trip and no screen-bottom math. The
                    // popup follows the input bar automatically when
                    // attachments / waveform expand it, when the keyboard
                    // animates, or when safe-area insets change.
                    //
                    // Popup uses the EXACT same constraint toolbar uses
                    // with inputBar: bottom edge of popup = top edge of
                    // inputBar, with the SAME gap (i.e. whatever VStack
                    // spacing produces between toolbar and inputBar —
                    // which is 0 here, the visual gap toolbar exhibits
                    // comes from its own internal padding).
                    //
                    // To achieve this without re-implementing layout
                    // math: popup is an `.overlay(alignment: .top)` on
                    // the inputBar with `alignmentGuide(.top){$0[.bottom]}`
                    // — this anchors popup's BOTTOM to inputBar's TOP.
                    // The popup card carries its OWN bottom padding
                    // equal to what the toolbar's own internal bottom
                    // spacing produces, so the visual gap is identical
                    // whether toolbar is visible or not. Popup ALWAYS
                    // sits flush with inputBar top, covering the toolbar
                    // when it's also there.
                    // Wrap input stack in a ZStack so the popup can have a
                    // sibling-level frame (full ZStack size) with proper hit
                    // testing — `.overlay(alignment: .top)` on inputBar was
                    // failing to receive touches for the popup card because
                    // SwiftUI doesn't hit-test overlay content drawn outside
                    // the host's own frame.
                    //
                    // Layout structure (z-order bottom→top inside ZStack):
                    //   1. VStack { toolbar; inputBar } — anchored .bottom
                    //   2. Popup with alignmentGuide pinning its BOTTOM
                    //      edge to inputBar's TOP edge — also anchored
                    //      .bottom, but `alignmentGuide(.bottom) { d in
                    //      d[.bottom] + inputBarHeight }` would require
                    //      reading inputBar height again. Instead we use
                    //      `.padding(.bottom, inputBarHeight)` so the
                    //      popup's bottom edge sits exactly at inputBar's
                    //      top edge. inputBarHeight here is just the input
                    //      bar (NOT including toolbar) so popup covers
                    //      toolbar when both visible.
                    ZStack(alignment: .bottom) {
                        // Tap-outside catcher placed UNDER the popup (declared
                        // first → lower z-order). When the popup is visible,
                        // the catcher fills the ZStack and absorbs taps that
                        // land outside the popup card. Taps on the popup
                        // itself naturally fall through to the popup view
                        // because it sits on top in z-order.
                        if vm.showSlashMenu || vm.showMentionMenu {
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if vm.showSlashMenu { vm.dismissSlashMenu() }
                                    else if vm.showMentionMenu { vm.dismissMentionMenu() }
                                }
                        }
                        if showStickerPanel {
                            Color.clear
                                .contentShape(Rectangle())
                                .padding(.bottom, inputBarHeight)
                                .onTapGesture {
                                    // [T-tray-one-path] 从列表关也走同一条路,
                                    // 不再自带一条 0.28 秒的弹簧。
                                    closeComposerTray(focusKeyboard: false)
                                }
                        }
                        // 一起听微控条：跟输入栏同一个 VStack，
                        // 谁也别想让它跟着气泡飘走。
                        VStack(spacing: 2) {
                            // [T-floatbtn-follows-composer] 悬浮键（回顶/到底/下载）
                            // 也住进这一摞：以前它们挂在消息区上、靠"输入栏高度"这个
                            // 数字算位置，键盘收起时高度不变位置变了，按钮就留在原地
                            // 没跟下去。放进同一个容器，布局自己保证它贴着输入栏，
                            // 键盘、托盘、胶囊怎么动都跟得住，不需要任何坐标。
                            floatingComposerButtons
                            // [工具预览 12-18] 真把悬浮工具条挂上：
                            // 装扮中心 → 聊天 →「工具预览」开，且最后一条
                            // 助手消息里有正在跑的工具块时才出现。高度记进
                            // floatingBarHeight，消息列表底部留白跟着让位，
                            // 不挡输入栏也不挡最后一条消息。
                            toolPreviewBar
                            if showTogetherBar {
                                // [T-together-capsule-only 11-10] onOpen 原本通向那块
                                // 全屏「一起听」页,页面整块删了,这一跳也撤掉。
                                // 会话人设改为直接带进去:以前是打开全屏页时才注进环境,
                                // 现在胶囊自己就是唯一入口,少这一句 deck 里的人和头像
                                // 会回落全局人设,和这个会话对不上。
                                TogetherMiniBar(sessionPersonaId: vm.sessionPersonaId)
                                    // [T-capsule-retract-to-side] 收起时往侧边缩走再淡出，
                                    // 不是从底部整条掉下去：她说"日常乖乖呆在侧边藏着，
                                    // 收回侧边的动画要丝滑柔和"。进来时也从侧边滑出来，
                                    // 两段都用同一支柔弹簧。
                                    .transition(.asymmetric(
                                        insertion: .move(edge: .trailing).combined(with: .opacity),
                                        removal: .move(edge: .trailing).combined(with: .opacity)
                                    ))
                            }
                            // [T-composer-rebuild 11-10] 新的两行输入栏回到这一摞里。
                            inputBar
                        }
                        // [T-composer-single-anchor] 整摞只量一个高度。
                        //
                        // 原先弹窗底边是「输入栏 + 胶囊 + 悬浮键」三段 @State 加
                        // 起来算出来的，三段各自测量、各自去抖，还各有自己的
                        // 瞬态 0 —— 键盘一收、胶囊一收，三个数字不同步的那几帧，
                        // 弹窗就落在中间悬着（她截到的「按钮飞出去」）。
                        //
                        // 现在只认这一摞的实际高度：一个数字、一次测量，任何
                        // 成员变高变矮它自己就跟着变，不存在对不齐。
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.height
                        } action: { h in
                            guard h > 1 else { return }
                            if abs(composerStackHeight - h) > 0.5 {
                                composerStackHeight = h
                            }
                        }
                        // 胶囊出现/消失是滑入滑出，不是瞬移：斜杠弹窗跟着它一起平移，不跳变。
                        .animation(.spring(response: 0.44, dampingFraction: 0.88, blendDuration: 0.1), value: showTogetherBar)
                        inputPopupOverlay
                            .padding(.bottom, composerStackHeight)
                    }
                }
                .overlay {
                    // Session-loading indicator, two flavors by scenario:
                    //  • ENTERING the session (first load, nothing rendered yet)
                    //    → centered soft loading card with a gentle fade+scale
                    //    exit, replacing the abrupt bare system spinner.
                    //  • Any LATER reload (restore, compaction, stale-cache
                    //    refresh) while content is on screen → keep the small
                    //    unobtrusive spinner; the big card must never cover
                    //    content the user is already reading.
                    ZStack {
                        // Pre-load window: isLoadingSession only flips once
                        // loadSession() actually begins (onAppear → Task →
                        // repairSessionIfNeeded → loadSession), so gating the
                        // card on it alone left a blank screen for that gap.
                        // Treat "real session, nothing loaded yet" as loading
                        // from the very first frame of the push.
                        let enteringUnloaded = sessionId != nil
                            && vm.messages.isEmpty
                            && !vm.hasCompletedInitialLoad
                        if (vm.isLoadingSession || enteringUnloaded) && vm.messages.isEmpty {
                            // Entering: nothing rendered yet — show the dots.
                            // In-place reloads with content on screen (iCloud
                            // sync fetch → reloadMessagesFromDB → loadSession
                            // right after entry is the common case) show NO
                            // overlay at all: the content stays visible and
                            // interactive, and a centered gray "…" right after
                            // the blue entry dots read as a glitch, not
                            // feedback (user report 2026-07-06).
                            SessionLoadingCard()
                                .transition(.opacity.combined(with: .scale(scale: 0.92)))
                                .accessibilityIdentifier("sessionLoadingCard")
                        }
                    }
                    .animation(.easeOut(duration: 0.28), value: vm.isLoadingSession)
                    .allowsHitTesting(false)
                }
                .onReceive(NotificationCenter.default.publisher(for: .minisShowMessageActions)) { note in
                    guard let req = note.object as? MessageActionPayload else { return }
                    // 键盘还开着就先收：卡片贴底，不能被键盘挡在后面。
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                    to: nil, from: nil, for: nil)
                    actionCardPayload = req
                }
                .onReceive(NotificationCenter.default.publisher(for: .minisShowMessageFeedback)) { note in
                    guard let req = note.object as? MessageActionPayload else { return }
                    // 卡片正在滑下去，反馈弹窗直接盖上来；两者都是本页 overlay。
                    feedbackPayload = req
                }
                .onChange(of: vm.isLoadingSession) { newValue in
                    // [SpinnerTrace] Every transition of the
                    // session-loading overlay logged, so we can confirm
                    // whether a center-spinner report corresponds to
                    // this overlay or some other ProgressView in the
                    // chat.
                    minisLogger.warning("[SpinnerTrace] isLoadingSession → \(newValue) sid=\(vm.sessionId?.prefix(8) ?? "nil") msgs=\(vm.messages.count)")
                }

            // [10-19 醒醒] Galgame 对话框。浮在消息区上方、输入栏上方。
            // 只在「对话框」模式下出现；立绘模式不挡消息。
            if novelMode == .galgame {
                VStack {
                    Spacer()
                    NovelDialogueBox(
                        messages: vm.messages,
                        personaID: vm.sessionPersonaId ?? PersonaStore.currentID()
                    )
                    // 让开输入栏 + 一起听胶囊的高度，不然对话框压在胶囊上
                    .padding(.bottom, inputBarHeight + togetherBarInset + 8)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(.easeInOut(duration: 0.2), value: novelMode)
            }

            // [P-12] 会话锁遮罩盖整页（消息区 + 输入栏）。原来挂在 messagesArea
            // 上，锁着的时候输入栏露在外面还能打字、还能发送。
            // 放在 kernelBootOverlay 之前，内核遮罩仍然盖在锁之上（启动失败时
            // 重试/看日志要能点）。
            SessionLockGateOverlay(sessionId: vm.sessionId)

            // Full-screen kernel boot overlay
            kernelBootOverlay
        }
        .appearancePage(.chat)
        .onDrop(of: [.image, .movie, .fileURL, .data], isTargeted: $isDropTargeted) { providers in
            handleDropProviders(providers)
            return true
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(ChatColors.accent, style: StrokeStyle(lineWidth: 2, dash: [8]))
                    .background(ChatColors.accent.opacity(0.08).clipShape(RoundedRectangle(cornerRadius: 16)))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .environment(\.chatSessionId, vm.sessionId)
        .modifier(NavBarStyleModifier(topSafeAreaInset: $topSafeAreaInset))
        .navigationBarTitleDisplayMode(.inline)
        // [T-ios-json-open-provider-import-prompt] Shared/opened Provider-export
        // JSON: let the user choose import-as-provider vs add-as-attachment.
        // Extracted into a single modifier so the body's type-check stays cheap.
        .modifier(ProviderImportPromptModifier(
            pending: $pendingProviderImport,
            result: $providerImportResult,
            onImport: { json in configStore.importInstanceJSON(json) },
            onAttach: { url in vm.addFileAttachment(from: url) }
        ))
    }

    private var chatStageAlerts: some View {
        chatStageBase
        // [T-browser-download-ux-v2] Downloads panel opened from the floating
        // download button (mounted next to the scroll buttons, see
        // downloadFloatingButton). Completed rows jump to the file browser
        // located at the downloaded file in the session workspace.
        .sheet(isPresented: $showDownloadsPanel) {
            BrowserDownloadPanelSheet(sessionId: vm.sessionId ?? "") { filename in
                showDownloadsPanel = false
                locateDownloadTarget = DownloadLocateTarget(filename: filename)
            }
        }
        .sheet(item: $locateDownloadTarget) { target in
            if let sid = vm.sessionId {
                NavigationStack {
                    FileBrowserView(
                        rootPath: AIChatViewModel.minisWorkspacePersistentDir(for: sid),
                        rootLabel: "/var/minis/workspace",
                        highlightFileName: target.filename
                    )
                }
            }
        }
        .alert(AppLocalized("Context Near Capacity"), isPresented: Binding(get: { vm.showCompactBeforeSendPrompt }, set: { vm.showCompactBeforeSendPrompt = $0 })) {
            Button(AppLocalized("Compact & Send")) {
                vm.compactAndSend()
            }
            // [T-chat-auto-compact-opt-in] One-tap opt-in: compact now AND
            // remember (globally, UserDefaults "autoCompactOnThreshold") to
            // auto-compact without prompting whenever the threshold fires in
            // future conversations.
            Button(AppLocalized("Compact & Enable Auto-Compact")) {
                vm.autoCompactEnabled = true
                vm.compactAndSend()
            }
            Button(AppLocalized("Cancel"), role: .cancel) {
                vm.cancelCompactBeforeSend()
            }
        } message: {
            Text(AppLocalized("Conversation context is nearly full. Compact the history to free up space before sending. Enabling auto-compact will do this automatically from now on."))
        }
        .alert(AppLocalized("Context Full"), isPresented: Binding(get: { vm.showContextExhaustedPrompt }, set: { vm.showContextExhaustedPrompt = $0 })) {
            Button(AppLocalized("New Session")) {
                vm.showContextExhaustedPrompt = false
                vm.cancelCompactBeforeSend()
                NotificationCenter.default.post(name: .newChatRequested, object: nil)
            }
            Button(AppLocalized("Clear Chat"), role: .destructive) {
                vm.showContextExhaustedPrompt = false
                vm.cancelCompactBeforeSend()
                vm.clearChat()
            }
            Button(AppLocalized("Cancel"), role: .cancel) {
                vm.cancelCompactBeforeSend()
            }
        } message: {
            Text(AppLocalized("The conversation context has reached its limit. Start a new session or clear the chat to continue."))
        }
        // [T-new-chat-menu-entry] Streaming guard for the "…" menu's New Chat:
        // confirm → stop the running task, then create; cancel → stay put.
        .alert(AppLocalized("Task Running"), isPresented: $showNewChatStopConfirm) {
            Button(AppLocalized("Stop & New Chat"), role: .destructive) {
                vm.cancel()
                NotificationCenter.default.post(name: .newChatRequested, object: nil)
            }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        } message: {
            Text(AppLocalized("A task is running in this chat. Starting a new chat will stop it."))
        }
        .alert(AppLocalized("Clear Chat"), isPresented: $showClearChatConfirm) {
            Button(AppLocalized("Clear"), role: .destructive) { vm.clearChat() }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        } message: {
            Text(AppLocalized("All messages in this session will be permanently deleted, along with this session's workspace, attachments, offloads and browser files."))
        }
        // [T-action-bar 09-12] A message turn is not safely deletable as a
        // single row: its model history can contain tool-use/result rows and
        // continuation rows. The safe operation is delete-from-its-user-prompt,
        // which necessarily deletes the later suffix too; say that before it runs.
        // [T-chat-single-delete 10-20] Deleting an AI reply removes that reply
        // only. It used to route through the preceding user prompt
        // (`deleteFromMessage(precedingUser)`), which took her own message with
        // it. "Delete From Here" is still available on the user bubble for the
        // suffix case.
        .alert(AppLocalized("Delete Message?"), isPresented: Binding(
            get: { pendingAssistantDeleteId != nil },
            set: { if !$0 { pendingAssistantDeleteId = nil } }
        )) {
            Button(AppLocalized("Delete"), role: .destructive) {
                guard let assistantId = pendingAssistantDeleteId else { return }
                vm.deleteSingleMessage(assistantId)
                pendingAssistantDeleteId = nil
            }
            Button(AppLocalized("Cancel"), role: .cancel) {
                pendingAssistantDeleteId = nil
            }
        } message: {
            Text(AppLocalized("This reply will be deleted. Your message before it stays."))
        }
        // Bridge VM's slash-command "/clear" request into the local @State that
        // drives the confirmation alert above, so the menu and slash-command
        // entry points share one alert instance.
        .onChange(of: vm.clearChatConfirmRequested) { requested in
            if requested {
                showClearChatConfirm = true
                vm.clearChatConfirmRequested = false
            }
        }
        // [slash-move] /move 走和磁贴同一条路：输入框空着就说清原因，
        // 有内容就开选择器。搬完之后内容会落在目标会话的输入框里。
        .onChange(of: vm.moveToRequested) { requested in
            guard requested else { return }
            vm.moveToRequested = false
            guard hasMovableShareContent else {
                MinisToast.show(AppLocalized("先输入内容或添加附件，再移动到别的会话"),
                                systemImage: "arrow.right.circle")
                return
            }
            showMoveToSheet = true
        }
        // [liquid-collapsed 11-23] 一有字就展开（照 HTML 的 input 事件）。
        // 只展开不收起：删光字之后要不要收，归失焦那条路管，
        // 不然打字时删一个字就被收回去，胶囊会跳。
        .onChange(of: vm.inputText) { text in
            if !text.isEmpty { expandComposer() }
        }
        .onChange(of: inputFocused) { focused in
            // [liquid-collapsed 11-23] 聚焦就展开；失焦后如果什么都没有，
            // 就收回一行（照 HTML：点聊天区空白 -> isCollapsed = true）。
            if focused {
                // 她主动点回来，发送那一下的免收令解除。
                collapseBlockedAfterSend = false
                expandComposer()
            } else {
                collapseComposerIfResting()
            }
            if focused && showStickerPanel {
                // [T-inputbar-stretch] Drawer down while the keyboard rises.
                // Collapse without animation first so only the keyboard is
                // moving the bottom inset; the two-driver race is what made
                // the composer stretch on the way in.
                showStickerPanel = false
            }
        }
        // [voice-tap-collapse 11-23] 这里原打算加一条
        // .onChange(of: voiceInputActive) { expandComposer() }，
        // 后来去掉了：
        //   1. 功能上是多余的 —— isComposerCollapsed 已经在渲染层挡住收起态，
        //      语音态下永远画两行，不需要再动 composerCollapsed。
        //   2. 它在 body 的修饰链上，每加一个修饰器都在加深
        //      AIChatView.body 的类型推导路径。599 那次进程级闪退
        //      （decodeMangledType 递归爆栈）就是这条链太深。
        //      能省一层就省一层，状态层的门已经够了。
        // [T-inputbar-stretch] Drawer open/close changes the composer's own
        // height, and the debounce can commit a mid-transition sample. Re-arm
        // the seed on every toggle so the next geometry callback re-measures
        // immediately instead of waiting for a foreground round trip — the
        // previous self-heal only ran on `scenePhase == .active`, which is why
        // a stretched bar survived until the user left the app.
        .onChange(of: showPlusSheet) { _ in reseedInputBarHeight() }
        .onChange(of: showStickerPanel) { _ in reseedInputBarHeight() }
        .alert(AppLocalized("Compact Above"), isPresented: Binding(
            get: { compactConfirmMessageId != nil },
            set: { if !$0 { compactConfirmMessageId = nil } }
        )) {
            Button(AppLocalized("Compact"), role: .destructive) {
                if let id = compactConfirmMessageId {
                    Task { await vm.compactBefore(id) }
                }
            }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        } message: {
            Text(AppLocalized("Messages above this point will be compacted into a summary. This cannot be undone."))
        }
        .offloadPermissionDialog()
        .toolApprovalDialog()
        .askUserDialog(vm: vm)
        .environment(\.openMinisURL, OpenMinisURLAction { url in
            handleMinisURLTap(url)
        })
        .environment(\.openImageGallery, OpenImageGalleryAction { presentation in
            imageGallery = presentation
        })
        .fullScreenCover(item: $previewImageFile) { fileURL in
            MinisImageFilePreviewView(fileURL: fileURL)
        }
        .alert(
            AppLocalized("File Not Found"),
            isPresented: Binding(
                get: { missingMinisFileName != nil },
                set: { if !$0 { missingMinisFileName = nil } }
            ),
            presenting: missingMinisFileName
        ) { _ in
            Button(AppLocalized("OK"), role: .cancel) { missingMinisFileName = nil }
        } message: { name in
            Text(AppLocalized("\(name) is unavailable. It may have been deleted."))
        }
        .fullScreenCover(item: $imageGallery) { presentation in
            MessageImageGallery(items: presentation.items, startIndex: presentation.startIndex)
        }
    }

    private var chatStageSheets: some View {
        chatStageAlerts
        // [T-one-clock] 记下键盘这一次动画的时长和曲线。
        //
        // 面板开合要用它,不要再自己起一条弹簧:键盘 0.25 秒、面板弹簧 0.34 秒、
        // 列表 380 毫秒去抖,三套节拍错开跑,体感就是「点了没什么反应,一秒后
        // 才定下来」。曲线用 easeInOut 近似系统的键盘曲线(0x7 是私有值,
        // 没有公开映射,时长才是体感里最要紧的那一半)。
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            let raw = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue
            let d = max(0.1, min(raw ?? 0.25, 0.6))
            keyboardAnimDuration = d
            keyboardAnim = .easeInOut(duration: d)
            // [composer-one-line 12-15] 键盘收起后焦点必须同步回未聚焦，输入栏
            // 才能回到一行。以前只靠 textViewDidEndEditing 那条路，某些收起
            // 方式（外接键盘断开、系统手势）收不到，inputFocused 停在 true，
            // 输入栏就一直两行顶着最后一条气泡。
            if GCKeyboard.coalesced == nil,
               let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue,
               end.minY >= UIScreen.main.bounds.height - 1,
               inputFocused {
                inputFocused = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: MarkdownImageTapRouter.tappedNotification)) { note in
            handleMarkdownImageTap(note)
        }
        // [B28 R10] 代码块放大 → 顶层全屏（见 ChatCodeBlockExpandRouter）
        .onReceive(NotificationCenter.default.publisher(for: ChatCodeBlockExpandRouter.expandedNotification)) { note in
            if let request = note.object as? ChatCodeBlockEditRequest {
                codeBlockCover = ChatCodeBlockCover(request: request)
            }
        }
        .modifier(DismissImmersiveCoversListener(onDismiss: dismissAllOwnedImmersiveCovers))
        .onReceive(vm.requestComposerFocusSignal) {
            // VM fires this after filling the composer programmatically
            // (e.g. /skill tap) so the keyboard pops up immediately and
            // the user can keep typing without an extra tap on the field.
            inputFocused = true
        }
        .modifier(ChatInputAppendListener(vm: vm, inputFocused: $inputFocused))
        .modifier(RerunFromToolBlockListener(vm: vm))
        .fullScreenCover(item: $previewVideoFile) { fileURL in
            MinisVideoFullscreenPlayer(fileURL: fileURL)
        }
        // [B28 R10] 代码块放大全屏。挂在这里而不是卡片自己身上：卡片住在
        // UIHostingConfiguration 的 cell 里，会被复用/销毁，cover 状态说丢就丢，
        // 而且 iOS 每个 host 只允许一只 fullScreenCover——和图片、视频同一套走法。
        .fullScreenCover(item: $codeBlockCover) { cover in
            ChatCodeBlockDetailView(request: cover.request)
        }
        .sheet(item: $previewAudioFile) { fileURL in
            MinisAudioPreviewView(fileURL: fileURL)
                .presentationDetents([.large])
                .presentationDragIndicator(.hidden)
        }
        .sheet(item: $previewTextFile) { fileURL in
            MinisTextPreviewView(fileURL: fileURL)
        }
        .sheet(item: $previewMarkdownFile) { fileURL in
            MinisMarkdownPreviewView(fileURL: fileURL)
        }
        .sheet(item: $previewDocumentFile) { fileURL in
            MinisDocumentPreviewView(fileURL: fileURL)
        }
        .sheet(item: $shareFile) { fileURL in
            MinisShareSheet(url: fileURL)
        }
        .sheet(item: $safariURL) { url in
            MinisLinkPreviewView(url: url, browserPool: vm.browserTabPool, onExpand: { _ in
                fullBrowserIsLocal = false
                let targetURL = url
                safariURL = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    fullBrowserURL = targetURL
                }
            })
        }
        // Auto-present the in-app preview when a shell tool's stdout emits
        // an OSC MinisOpenURL marker (via /usr/local/bin/minis-open).
        //
        // Dispatch by scheme:
        //  - http/https/about: in-chat WKWebView preview. ToolLiveSheet
        //    observes the same broker and takes priority for web URLs when
        //    it is on top (broker.toolSheetVisible).
        //  - minis-clone://...: chat-resource file preview (image/markdown/html/
        //    pdf/...). Routed through handleMinisURLTap which already
        //    picks the right sheet by extension. Always dispatched here
        //    because ToolLiveSheet cannot host fullscreen file previews.
        //
        // `.dropFirst()` skips the current value that `@Published` delivers
        // to new subscribers on first attach — without it, a chat view
        // created after a previous OSC capture would re-present a stale URL.
        .onReceive(MinisOpenURLBroker.shared.$pendingURL.dropFirst().compactMap { $0 }) { url in
            if MinisOpenURLBroker.isWebScheme(url.scheme) {
                // Skip when a topmost host wants to present the web preview
                // itself: ToolLiveSheet (`toolSheetVisible`) or the
                // full-screen iSH terminal (`terminalVisible`). Otherwise
                // our sheet fights their presentation and the terminal's
                // fullScreenCover gets dismissed mid-animation.
                guard !MinisOpenURLBroker.shared.toolSheetVisible,
                      !MinisOpenURLBroker.shared.terminalVisible else { return }
                withAnimation { safariURL = url }
            } else {
                _ = handleMinisURLTap(url)
            }
            MinisOpenURLBroker.shared.consume()
        }
        .sheet(item: $previewHTMLFile) { fileURL in
            MinisHTMLPreviewView(fileURL: fileURL, onExpand: { _ in
                fullBrowserIsLocal = true
                let targetURL = fileURL
                previewHTMLFile = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    fullBrowserURL = targetURL
                }
            })
        }
        .fullScreenCover(item: $fullBrowserURL) { url in
            let wasLocal = fullBrowserIsLocal
            MinisSafariView(url: url, localFile: wasLocal, onCollapse: {
                fullBrowserURL = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    if wasLocal {
                        previewHTMLFile = url
                    } else {
                        safariURL = url
                    }
                }
            })
        }
    }

    private var chatStageCovers: some View {
        chatStageSheets
        .sheet(isPresented: $showFileBrowser) {
            NavigationStack {
                let base = RootfsManager.shared.dataPath
                FileBrowserView(rootPath: base, initialPath: base.appendingPathComponent("var/minis"), rootLabel: "/")
            }
        }
        .sheet(isPresented: $showBrowserSheet, onDismiss: {
            // Safety net: a takeover that ends by closing the sheet (Done
            // button or swipe-down) must resume the parked agent loop —
            // without this the takeover continuation parks forever and the
            // session stalls (continuation has no timeout by design).
            if vm.browserTakeoverActive {
                vm.resumeFromBrowserTakeover()
            }
        }) {
            browserSheet
        }
        .sheet(isPresented: $showModelPicker) {
            NavigationStack {
                SessionModelPicker(sessionId: vm.sessionId) {
                    await vm.ensureSessionReturningId()
                }
            }
            .presentationDetents([.large])
        }
        .sheet(isPresented: $showTokenUsage) {
            TokenUsageSheet(vm: cached.vm)
                .presentationDetents([.fraction(0.8), .large])
        }
        .sheet(item: $screenshotPreview) { preview in
            ChatScreenshotPreviewSheet(image: preview.image)
        }
        .sheet(isPresented: $showSessionSkills) {
            // Pass the real id (nil for a draft) plus an ensure-session closure
            // so a pre-first-message toggle binds its override to the session
            // the chat will actually persist under, instead of the "" phantom
            // key (T-ios-session-skill-override-init-timing).
            SessionSkillsView(sessionId: vm.sessionId) {
                await vm.ensureSessionReturningId()
            }
        }
        .sheet(isPresented: $showSessionMCPs) {
            SessionMCPsView(sessionId: vm.sessionId) {
                await vm.ensureSessionReturningId()
            }
        }
        // [audit-C1] 回调卡箭头终于有去处：只让来源会话的宿主弹（分屏/多标签
        // 下可能有多个 AIChatView 活着）；通知没带 sessionId 时按兜底放行。
        .onReceive(NotificationCenter.default.publisher(for: .openAgentCallback)) { note in
            let info = note.userInfo ?? [:]
            if let sid = info["sessionId"] as? String, sid != vm.sessionId { return }
            guard let cb = info["callback"] as? AgentCallback else { return }
            callbackDetailTarget = AgentCallbackDetailTarget(callback: cb)
        }
        .sheet(item: $callbackDetailTarget) { target in
            ToolLiveSheet(toolBlocks: [target.block],
                          initialIdx: 0,
                          toolSnapshots: vm.toolSnapshots,
                          browserPool: vm.browserTabPool,
                          onBrowserTakeover: { vm.browserTakeoverActive = true },
                          onTakeoverDone: { vm.resumeFromBrowserTakeover() })
        }
        // [batch7] Sub agent transcript route: notification / intent / debug
        // post `.openHelperSheet` with the child + parent session ids; only
        // the matching host presents (multi-window safe), no id passes through.
        .onReceive(NotificationCenter.default.publisher(for: .openHelperSheet)) { note in
            let info = note.userInfo ?? [:]
            guard let childId = info["childSessionId"] as? String, !childId.isEmpty else { return }
            if let parent = info["parentSessionId"] as? String, !parent.isEmpty,
               let mine = vm.sessionId, parent != mine { return }
            let title = (info["title"] as? String) ?? ""
            helperSheetTarget = HelperSheetTarget(id: childId, title: title)
        }
        .sheet(item: $helperSheetTarget) { target in
            HelperTranscriptPage(target: target)
                .helperTranscriptSheetStyle()
        }
        .sheet(isPresented: $showSessionMemory) {
            SessionMemoryView(vm: cached.vm)
        }
        .sheet(isPresented: $showVoiceSettingsSheet) {
            ChatVoiceSettingsSheet(vm: vm)
        }
        // [T-composer-oneshot] 加号的原生小抽屉：系统 sheet + medium 档，
        // 跟 thinking 档位那张一模一样的手感（grabber、圆角、下拉关闭、压暗背景）。
        .sheet(isPresented: $showPlusSheet) { plusSheet }
        // [input-bar-typing-dots] The thinking sheet used to hang off the
        // nav-bar badge; the badge is gone with the header, so the sheet
        // lives here now. Opened from the [+] menu's 思考强度 row.
        .sheet(isPresented: $showThinkingLevelSheet) {
            ThinkingLevelSheetView(
                currentLevel: vm.currentThinkingLevel,
                availableLevels: vm.availableThinkingLevels,
                onSelect: { newLevel in
                    vm.setThinkingLevel(newLevel)
                    showThinkingLevelSheet = false
                }
            )
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $showKernelLogs) {
            // [P-05] 内核启动失败时用户要能看到真实报错，不是只有一行红字。
            NavigationStack {
                LogManagementView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(AppLocalized("Done")) { showKernelLogs = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showMoveToSheet) {
            MoveToSessionSheet(currentSessionId: vm.sessionId) { targetId in
                // [T-ios-moveto-transfer-race] Stash bound to the target, so
                // only that session can consume it.
                let movedText = vm.inputText
                let movedAttachments = vm.attachments
                let stash = ViewModelCache.PendingTransfer(
                    targetId: targetId,
                    inputText: movedText,
                    attachments: movedAttachments
                )
                ViewModelCache.pendingTransfer = stash
                // Clear the source composer optimistically so the move reads as
                // instant, but keep a copy: if the target never consumes the
                // stash (navigation swallowed, wrong session opened), restore it
                // here rather than letting the user's content vanish. Attachment
                // files are NOT deleted on this path — both the stash and this
                // restore reference the same cacheURLs.
                vm.inputText = ""
                vm.attachments.removeAll()
                DispatchQueue.main.asyncAfter(deadline: .now() + ViewModelCache.PendingTransfer.staleAfter) {
                    // Match the exact stash we staged, not just its target: a
                    // second move to the same target within the stale window
                    // replaces the slot, and this timer must not restore that
                    // newer content out from under it.
                    guard let stranded = ViewModelCache.pendingTransfer,
                          stranded.targetId == targetId,
                          stranded.createdAt == stash.createdAt else { return }
                    // Still sitting in the slot → nobody consumed it.
                    ViewModelCache.pendingTransfer = nil
                    minisLogger.info("[MoveTo] Transfer to \(targetId) was never consumed — restoring content to source session")
                    if vm.inputText.isEmpty {
                        vm.inputText = movedText
                    } else if !movedText.isEmpty {
                        vm.inputText += "\n" + movedText
                    }
                    vm.attachments.append(contentsOf: movedAttachments)
                }
                // Dismiss keyboard first so it doesn't linger during transition
                inputFocused = false
                // Post navigation after sheet dismiss animation completes
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    NotificationCenter.default.post(
                        name: .moveInputToSession,
                        object: nil,
                        userInfo: ["targetId": targetId]
                    )
                }
            }
        }
    }

    private var chatStagePickers: some View {
        chatStageCovers

        // [T-together-room-entry 11-11] 从加号抽屉进来。人设照会话传,和胶囊同一份。
        .fullScreenCover(isPresented: $showTogetherRoom) {
            // 它的收起键调 onClose,不给闭包就按下去没反应。
            TogetherRoomView(sessionPersonaId: vm.sessionPersonaId) {
                showTogetherRoom = false
            }
        }

        .fullScreenCover(isPresented: $showTerminal) {
            terminalInitCommand = nil
        } content: {
            NavigationStack {
                ISHTerminalView(sessionId: vm.sessionId, showCloseButton: true, initCommand: terminalInitCommand)
                    .onAppear {
                        if let sid = vm.sessionId {
                            minisLogger.info("🔍MOUNT Terminal onAppear — re-mounting minis for session \(sid)")
                            vm.mountMinis(for: sid)
                        } else {
                            minisLogger.info("🔍MOUNT Terminal onAppear — no sessionId, skipping mount")
                        }
                    }
            }
        }
        .fullScreenCover(isPresented: $showCamera, onDismiss: {
            minisLogger.info("[QuickAction] fullScreenCover(camera) onDismiss showCamera=\(showCamera)")
        }) {
            // AnyView erases the camera sheet's view tree from the
            // outer body's generic chain. Without it, AIChatView.body's
            // mangled type pushes Swift's runtime type decoder past its
            // recursion limit on cold launch via the share/quick-action
            // path — SIGSEGV in __swift_instantiateConcreteTypeFromMangledNameV2
            // with `attachmentMenuButton.getter` at the stack top (a
            // bystander; whichever leaf the decoder reached when the
            // stack ran out gets named). Same class of crash as the
            // 2026-04-17 `inputBar.getter` blow-up — the
            // `.observingQuickActions(modifier:)` modifier added by
            // T-quick-action-workflow tipped a chain that was already
            // sitting at the threshold. AnyView here is the minimal,
            // surgical cut: it sinks the largest closure in this
            // modifier (CameraPicker + .ignoresSafeArea + .onAppear)
            // into an erased subtree so the outer body type stays
            // demangle-able. Keep until the body is structurally split
            // into separate View structs (v1.10 follow-up).
            AnyView(
                CameraPicker { image in
                    minisLogger.info("[QuickAction] CameraPicker onCapture size=\(Int(image.size.width))x\(Int(image.size.height))")
                    vm.addImageAttachment(image)
                }
                .ignoresSafeArea()
                .onAppear {
                    minisLogger.info("[QuickAction] fullScreenCover(camera) content onAppear — notifying workflow")
                    QuickActionWorkflow.shared.markCoverPresented()
                }
            )
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $selectedPhotoItems,
                      maxSelectionCount: 50, matching: .any(of: [.images, .videos]))
        .onChange(of: selectedPhotoItems) { items in
            guard !items.isEmpty else { return }
            // [T-ios-photo-pick-placeholder] 1) Insert a loading placeholder chip
            // for every picked item RIGHT NOW (one main-actor batch update), so the
            // user immediately sees how many they picked instead of watching photos
            // trickle in one-by-one. 2) Load all of them CONCURRENTLY via a
            // TaskGroup. 3) Resolve each placeholder in place as its bytes arrive
            // (success → real thumbnail, failure → error chip). The send button is
            // gated on `hasLoadingAttachments` until every item settles.
            let kinds = items.map { item -> InputAttachment.Kind in
                item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) ? .video : .image
            }
            let placeholderIDs = vm.addLoadingPlaceholders(kinds: kinds)

            // Snapshot per-item metadata synchronously (PHAsset fetch + UTI) so the
            // concurrent loaders don't touch SwiftUI state or PhotosUI mid-flight.
            struct PickJob { let id: UUID; let item: PhotosPickerItem; let isVideo: Bool; let ext: String?; let date: Date? }
            let jobs: [PickJob] = zip(placeholderIDs, items).map { pid, item in
                let isVideo = item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) })
                var assetDate: Date?
                if let aid = item.itemIdentifier,
                   let asset = PHAsset.fetchAssets(withLocalIdentifiers: [aid], options: nil).firstObject {
                    assetDate = asset.creationDate
                }
                let ext = item.supportedContentTypes
                    .first(where: { $0.conforms(to: .image) })?
                    .preferredFilenameExtension
                return PickJob(id: pid, item: item, isVideo: isVideo, ext: ext, date: assetDate)
            }
            selectedPhotoItems = []

            Task {
                await withTaskGroup(of: Void.self) { group in
                    for job in jobs {
                        group.addTask {
                            if job.isVideo {
                                if let videoURL = try? await job.item.loadTransferable(type: VideoFileTransferable.self) {
                                    await MainActor.run {
                                        vm.finalizeVideoPlaceholder(id: job.id, from: videoURL.url, originalDate: job.date)
                                    }
                                } else {
                                    await MainActor.run { vm.markPlaceholderFailed(id: job.id) }
                                }
                            } else if let data = try? await job.item.loadTransferable(type: Data.self) {
                                // Preserve original encoded bytes (PNG transparency,
                                // HEIC, animated GIFs, EXIF) — written verbatim.
                                await MainActor.run {
                                    vm.finalizeImagePlaceholder(id: job.id, data: data, fileExtension: job.ext, originalDate: job.date)
                                }
                            } else {
                                await MainActor.run { vm.markPlaceholderFailed(id: job.id) }
                            }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showDocumentPicker) {
            // [T-sideload-fileimport] SwiftUI .fileImporter / open-in-place
            // pickers need a FileProvider security-scoped grant that iOS
            // silently denies on resigned (sideloaded) builds — the user picks
            // a file, Open does nothing, no error. asCopy: true makes the
            // picker hand us a copy in our tmp dir instead, no security scope
            // involved. (Known fix pattern in other sideloaded apps, e.g.
            // Empo/ios-local-llm.) We copy to our own cache immediately in
            // addFileAttachment, so the temp URL's short lifetime is fine.
            DocumentCopyPicker(
                contentTypes: [.image, .pdf, .plainText, .json, .sourceCode, .presentation, .spreadsheet, .data],
                allowsMultipleSelection: true
            ) { urls in
                for url in urls {
                    vm.addFileAttachment(from: url)
                }
            } onDone: {
                showDocumentPicker = false
            }
            .ignoresSafeArea(edges: .bottom)
        }
    }

    private var chatStageSessionEvents: some View {
        chatStagePickers
        .onAppear {
            handleChatAppear()
        }
        .observingQuickActions(modifier: quickActionObserver)
        .onChange(of: vm.sessionId) { _ in
            refreshSoulName()
        }
        // Re-homed from the deleted principal titleView (99a663a9): these
        // subscriptions belong to the view lifetime, not the title.
        .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
            refreshSoulName()
        }
        .onReceive(NotificationCenter.default.publisher(for: .personaDidChange)) { _ in
            // [S26] A draft has no persisted session yet, so it
            // follows the current persona until first send — the
            // persona that answers is the one the UI shows.
            // A persisted session keeps its own locked persona
            // (loadSession re-reads it from SQLite), and a draft
            // mid-generation keeps the persona that started the
            // turn. Everything persona-bound (system prompt,
            // memory, skills, tool whitelist) is derived live
            // from sessionPersonaId at send time, so re-pointing
            // it is the whole fix — no other draft state is
            // snapshotted at creation.
            if vm.sessionId == nil, !vm.isProcessing {
                vm.sessionPersonaId = PersonaStore.currentID()
            }
            refreshSoulName()
        }
        .onReceive(NotificationCenter.default.publisher(for: .sessionDidUpdate)) { note in
            guard let sid = vm.sessionId,
                  let updatedId = note.object as? String,
                  updatedId == sid else { return }
            // R2-001: ChatStore.appendMessage posts .sessionDidUpdate. Previously only
            // the title pill refreshed, so an open transcript missed the new
            // bubble until leave/re-enter. Mirror onAppear-reuse: reload from
            // DB when the live VM is idle. reloadMessagesFromDB also self-
            // guards / rearms pendingSyncReloadOnIdle if mid-stream.
            if !vm.isProcessing && !vm.isCompacting {
                Task { @MainActor in
                    await vm.reloadMessagesFromDB(reason: "sessionDidUpdate")
                }
            }
        }
        .onChange(of: shareCoordinator.bufferVersion) { newVersion in
            // Warm start: user is already in a session when share arrives
            minisLogger.info("[Share] AIChatView.onChange(bufferVersion)=\(newVersion) sessionId=\(sessionId ?? "nil") draftId=\(draftId ?? "nil") hasBuffer=\(shareCoordinator.pendingShareBuffer != nil)")
            injectPendingShareIfNeeded()
        }
        .onDisappear {
            isChatViewVisible = false
            // [T-voice-inputbar-collapse-selfheal] The health probe must not
            // outlive the view — its report would describe a composer that no
            // longer exists.
            inputBarHealthProbe?.cancel()
            inputBarHealthProbe = nil
            if speechManager.state == .recording {
                speechManager.stopRecording()
            }
            // [T-inputbar-keyboard-leaks-to-home] Cut the ONLY channel by which
            // chat composer geometry can reach the HOME screen.
            //
            // `inputBarHeight` is per-view @State and only feeds the message
            // list's bottom inset — it cannot touch home. What CAN is a stranded
            // first responder: leaving the chat while the composer (or the voice
            // transcript editor) still holds focus leaves the keyboard's inset
            // reserved on the WINDOW, and SwiftUI's automatic keyboard avoidance
            // applies that window-wide. The home screen's 新建/搜索 FAB row is a
            // `.safeAreaInset(edge: .bottom)` (ContentView 1213/1326) with no
            // `.ignoresSafeArea(.keyboard)` opt-out, so it reads that inflated
            // bottom safe area and floats upward — the reported symptom. Same
            // failure class as the offscreen-WebView phantom keyboard (8232308a)
            // and the voice-editor stranded responder (4c530bf4); this closes the
            // remaining door, the chat→home transition itself.
            //
            // Blanket-disabling keyboard avoidance on the home FAB row would be
            // the wrong fix — its inline search field legitimately needs to rise
            // with the keyboard. Releasing the responder at the source is correct
            // and is a no-op when nothing is focused.
            inputFocused = false
            let keyWindow = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)
            if let keyWindow, keyWindow.endEditing(true) {
                AppLogger(category: "InputBarLayout").info("chat onDisappear — released a lingering first responder (would have left a phantom keyboard inset on the window)")
            }
            // Capsule auto-shows whenever audio is loaded — no manual activation needed.
            minisLogger.info("🔑DRAFT AIChatView.onDisappear vm=\(vm.vmInstanceId) sessionId=\(sessionId ?? "nil") draftId=\(draftId ?? "nil") vm.sessionId=\(vm.sessionId ?? "nil") vm.isProcessing=\(vm.isProcessing)")
        }
        // [T-voice-bg-fg-gap] Structural immunity: while the voice panel is up
        // and the transcript editor is NOT open, there is no legitimate keyboard
        // in this subtree — so ignore the keyboard safe-area entirely in that
        // state. Device log 2026-07-17 12:12 showed the panel shifting from
        // y=686…778 to y=638…730 (exactly 48pt, the keyboard-accessory height)
        // during the didEnterBackground layout pass: iOS re-asserted a keyboard
        // inset while snapshotting, the app suspended before the matching hide
        // was processed, and no keyboard event fires on foreground return — the
        // zombie inset persisted and the panel floated (the reported bottom
        // gap). Ignoring the keyboard edge in this state makes ANY such stale
        // inset harmless; edit mode (edges: []) keeps normal avoidance so the
        // panel still lifts above the keyboard while editing, and text mode is
        // untouched.
        .ignoresSafeArea(
            .keyboard,
            edges: (voiceInputActive && !voiceVM.isEditingTranscript) ? .bottom : []
        )
    }

    private var chatStageLifecycle: some View {
        chatStageSessionEvents
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                // [T-voice-inputbar-fg-stale-debounce] iOS changes safe area
                // insets while backgrounded, causing onGeometryChange to fire
                // with shifted geometry. That measurement spawns a debounce
                // Task carrying stale height. Cancel it so the stale value
                // never lands. The post-foreground onGeometryChange re-fires
                // with the correct geometry and enters a fresh debounce.
                // NOTE: do NOT reset didSeedInputBarHeight here. The seed path
                // is synchronous (no debounce) so it would capture a mid-
                // animation frame if the panel is expanding/collapsing when the
                // app returns to foreground — the debounce path is the correct
                // one for an already-visible view.
                inputBarHeightDebounce?.cancel()
                inputBarHeightDebounce = nil
                // [T-voice-inputbar-collapse-selfheal] …EXCEPT when the composer
                // has stopped reporting geometry altogether, which is the one
                // state the note above cannot cover.
                //
                // Device 2026-08-18 01:29 (iPhone 17 Pro, no lock, no manual app
                // switch): a transcript landed and collapsed the panel band in a
                // single frame (transcriptContentHeight 262→42, an intermediate
                // panel frame reaching y=1119 on an 874pt window). The system
                // then drove six inactive↔active cycles in 20s on its own
                // (snapshot / audio-session interruption right after
                // `end(.capture)`), each logging `hadResponder=true`. After
                // `inputBarHeight settled=282.0` at 01:29:15.597 the composer's
                // onGeometryChange NEVER fired again: its SwiftUI host survived
                // with alpha=1 and zero subviews (confirmed live via
                // debug.viewTree — FloatingBarHostingView nkids=0), so the whole
                // bottom of the screen was empty black with no input bar.
                //
                // Nothing could wake it: this subtree deliberately ignores the
                // keyboard safe area while the voice panel is up
                // ([T-voice-bg-fg-gap], see the .ignoresSafeArea above), so the
                // inset churn that would normally force a re-layout is filtered
                // out by design, and onGeometryChange is the ONLY writer of
                // inputBarHeight. The user's own workaround — leave the session
                // and re-enter — worked precisely because `.onAppear` re-arms
                // the seed ([T-inputbar-stale-across-reentry]); this is that
                // same recovery, applied without making the user find it.
                //
                // Re-arm only when the composer is provably not reporting: the
                // last on-screen sample disagrees with the committed height, or
                // no sample was ever recorded. In the healthy case both values
                // match and this is a no-op, so the mid-animation hazard the
                // note above warns about is not reintroduced — a re-seed can
                // only happen where the alternative is a permanently wrong (or
                // missing) bar.
                let committedH = inputBarHeight
                let latestH = latestInputBarFrameH
                let sinceReport = inputBarLastGeometryAt.map { CFAbsoluteTimeGetCurrent() - $0 } ?? -1
                if didSeedInputBarHeight,
                   latestH <= 0 || abs(latestH - committedH) > 0.5 {
                    didSeedInputBarHeight = false
                    AppLogger(category: "InputBarLayout").info("[voice-bgfg] scene active — composer geometry stale (committed=\(committedH) latest=\(latestH) lastReport=\(String(format: "%.1f", sinceReport))s ago); re-arming seed so the next callback re-measures")
                }

                // [T-voice-inputbar-collapse-selfheal] Re-arming only makes the
                // seed ELIGIBLE to fire; it cannot make a host that has stopped
                // reporting geometry start again. In the observed failure that
                // host had zero subviews and emitted nothing for minutes, so
                // verify the wake-up actually happened and say so loudly when it
                // did not — this is the line that tells the next investigation
                // "the self-heal ran and was not enough" instead of leaving them
                // to re-derive it from a silent log.
                inputBarHealthProbe?.cancel()
                let probeBaseline = inputBarGeometryTick
                inputBarHealthProbe = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(900))
                    guard !Task.isCancelled else { return }
                    let ticked = inputBarGeometryTick != probeBaseline
                    let age = inputBarLastGeometryAt.map { CFAbsoluteTimeGetCurrent() - $0 } ?? -1
                    if ticked {
                        AppLogger(category: "InputBarLayout").info("[InputBarHealth] OK after foreground — composer re-reported geometry (h=\(latestInputBarFrameH) committed=\(inputBarHeight))")
                    } else {
                        AppLogger(category: "InputBarLayout").error("[InputBarHealth] STALLED — no geometry callback 900ms after foreground. committed=\(inputBarHeight) latest=\(latestInputBarFrameH) lastReport=\(String(format: "%.1f", age))s ago voice=\(voiceInputActive) editing=\(voiceVM.isEditingTranscript) seeded=\(didSeedInputBarHeight). The composer host is not laying out; expect a blank bottom area. Leaving and re-entering the session rebuilds it.")
                    }
                }
                // [T-voice-bg-fg-gap] Foreground reseal: if we return to a
                // voice-mode-not-editing state, no responder should be armed.
                // Releasing here is a no-op when nothing is focused and clears
                // any responder UIKit resurrected during the background pass.
                if voiceInputActive && !voiceVM.isEditingTranscript {
                    let keyWindow = UIApplication.shared.connectedScenes
                        .compactMap { $0 as? UIWindowScene }
                        .flatMap(\.windows)
                        .first(where: \.isKeyWindow)
                    if let keyWindow, keyWindow.endEditing(true) {
                        AppLogger(category: "InputBarLayout").info("[voice-bgfg] scene active — released a resurrected responder (voice mode, not editing)")
                    }
                }
            }
            if phase != .active, voiceInputActive, !voiceVM.isEditingTranscript {
                // [T-voice-bg-fg-gap] Complete any in-flight keyboard dismissal
                // BEFORE the snapshot/suspend layout pass — but ONLY in the
                // voice-mode-not-editing state, where no responder is ever
                // legitimate (text mode keeps its focused composer across app
                // switches; edit mode keeps its editor keyboard — resigning
                // those would be a visible regression). If the edit→send
                // teardown's dismiss animation is still running when the app
                // backgrounds, iOS can freeze the window mid-dismissal with a
                // partial keyboard inset that survives into the next foreground.
                // Synchronous resign + no-animation layout guarantees the window
                // geometry is final before UIKit snapshots it.
                let keyWindow = UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .flatMap(\.windows)
                    .first(where: \.isKeyWindow)
                if let keyWindow {
                    let hadResponder = keyWindow.endEditing(true)
                    UIView.performWithoutAnimation { keyWindow.layoutIfNeeded() }
                    AppLogger(category: "InputBarLayout").info("[voice-bgfg] scene \(phase == .inactive ? "inactive" : "background") — forced keyboard-dismiss completion (hadResponder=\(hadResponder)) voice=\(voiceInputActive) editing=\(voiceVM.isEditingTranscript)")
                }
            }
            if phase != .active, speechManager.state == .recording {
                speechManager.stopRecording()
            }
        }
        .onChange(of: deepLink.showTerminal) { show in
            if show {
                terminalInitCommand = deepLink.terminalInitCommand
                showTerminal = true
                deepLink.showTerminal = false
                deepLink.terminalInitCommand = nil
            }
        }
        // [T-ios-voiceover-announce] Announce the end of a turn to VoiceOver.
        // Deliberately a SEPARATE observer from the auto-focus handler below:
        // that one returns early when the auto-focus setting is off, and a
        // blind user must still hear that the reply ended regardless of an
        // unrelated keyboard preference. The outcome closure is evaluated at
        // the end edge so it sees the final cancel/error state.
        .announceChatTurnEnd(isProcessing: vm.isProcessing) {
            if vm.userDidCancel { return .stopped }
            if vm.errorMessage != nil { return .failed }
            return .finished
        }
        .onChange(of: vm.isProcessing) { processing in
            if !processing {
                // Reply reading is handled INCREMENTALLY during streaming (the
                // SSE loop splits into sentences/titles + tool announcements and
                // queues them as they arrive — see speakQueued/extractNewSentences).
                // No whole-reply speak here; that would double-read everything.
                // [T-keyboard-auto-pop default flip] Gate behind a Settings
                // toggle. Default OFF — 她没碰输入栏就不许自己涨成两行。
                // `object(forKey:)` lets us distinguish "never toggled"
                // (nil → OFF) from "explicitly set ON" (respect her choice).
                // Existing length-based skip is still applied so very long
                // replies still don't trigger the auto-focus.
                let autoFocusEnabled = (UserDefaults.standard.object(forKey: "chat.autoFocusAfterReply") as? Bool) ?? false
                // [T-ios-retry-keyboard] Don't treat the end of a RETRIED turn
                // as "a reply arrived".
                //
                // Trigger chain being cut: the user taps Retry on a failure from
                // a while back -> retry() sets isProcessing=true -> the re-sent
                // request fails fast (kernel down, no concurrency slot, or an
                // immediate provider error) -> isProcessing flips back to false
                // -> this observer fires. The edge is indistinguishable from a
                // successful reply, and the delayed block's guards now all pass
                // (the user IS looking at the chat, nothing is queued, and the
                // errored message is short so the <600 length check succeeds) —
                // so the keyboard rises seconds after a tap that only meant
                // "try that again".
                //
                // Scoped to the turn's ORIGIN, not its outcome: auto-focus when
                // a fresh send fails is existing, accepted behaviour and is
                // deliberately left alone. Consumed (not just read) so it
                // governs exactly one turn.
                // [标记先消费 12-17] 先读并清掉「这轮是重试」的标记，再判断
                // 设置。以前设置关着时提前 return，标记留到下一轮，下一轮
                // 该聚焦时被这颗旧标记误跳过。
                let wasRetry = vm.turnStartedByRetry
                vm.turnStartedByRetry = false
                guard autoFocusEnabled else { return }
                guard !wasRetry else { return }
                if GCKeyboard.coalesced != nil {
                    inputFocused = true
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        guard !hasOverlayPresented, isChatViewVisible else { return }
                        guard !vm.isProcessing, vm.promptQueue.isEmpty else { return }
                        // Re-check: a retry started during the 1.5s window would
                        // otherwise be focused by this older timer.
                        guard !vm.turnStartedByRetry else { return }
                        let lastAssistantLength = vm.messages.last.flatMap {
                            $0.role == .assistant ? $0.blocks.reduce(0) { $0 + $1.content.count } : nil
                        } ?? 0
                        if lastAssistantLength < 600 {
                            inputFocused = true
                        }
                    }
                }
            }
        }
        // [T-ios-retry-hide-when-processing] Inject the view model so deep
        // descendants (e.g. ToolCapsuleView's long-press menu) can react to
        // `vm.isProcessing` without threading the vm through every level.
        .environmentObject(vm)
        // [T-message-action-card 12-07 醒醒] iOS 26 系统 sheet 的透明底失效
        // （FB23093425），卡片和反馈都改成本页 overlay 自己画。
        .overlay {
            // 抽成独立属性：body 那条修饰链已经很长，内联卡片参数会把
            // 类型检查顶到超时（这个文件的老毛病）。
            actionOverlayStack
                .ignoresSafeArea()
        }
    }

    /// 长按操作卡 + 反馈弹窗，叠在聊天页最上层。
    @ViewBuilder
    private var actionOverlayStack: some View {
        ZStack {
            if let payload = actionCardPayload {
                MessageActionOverlay(request: payload,
                                     onClose: {
                    // 收尾动画回调可能晚到；别把新弹的那张一起清掉。
                    if actionCardPayload?.id == payload.id { actionCardPayload = nil }
                },
                                     isTurnGenerating: vm.isProcessing)
                .zIndex(600)
            }
            if let feedback = feedbackPayload {
                MessageFeedbackOverlay(request: feedback, onClose: {
                    if feedbackPayload?.id == feedback.id { feedbackPayload = nil }
                })
                .zIndex(700)
            }
        }
    }

    // MARK: - Home Screen Quick Actions

    /// Stable id this view represents in the navigation stack. For
    /// draft sessions (`__new__…`) this is the draftId; for opened
    /// sessions it's the real sessionId. `vm.sessionId` cannot be used
    /// because it stays nil for drafts until the first message is sent,
    /// which is too late for the workflow handoff.
    private var quickActionMatchId: String? { sessionId ?? draftId }

    private var quickActionObserver: QuickActionObserverModifier {
        QuickActionObserverModifier(
            sessionId: quickActionMatchId,
            isVisible: isChatViewVisible,
            onWaitingMatch: { tryMarkWorkflowChatReady(reason: "modifier-waiting") },
            onChatReady: { action in applyQuickAction(action) }
        )
    }

    /// Tell the workflow this view is alive + showing the right
    /// session, so it can promote `waitingForChatMount → chatReady`.
    /// Idempotent: workflow ignores the call unless its target id
    /// matches and the state is `waitingForChatMount`.
    private func tryMarkWorkflowChatReady(reason: String) {
        guard let sid = quickActionMatchId, isChatViewVisible else { return }
        if case .waitingForChatMount(_, let target) = QuickActionWorkflow.shared.state, target == sid {
            minisLogger.info("[QuickAction] tryMarkWorkflowChatReady reason=\(reason) sid=\(sid)")
            QuickActionWorkflow.shared.markChatReady(sessionId: sid)
        }
    }

    /// Apply a one-shot launch action delivered by the workflow's
    /// `chatReady` state. Flips the relevant @State so SwiftUI mounts
    /// the camera sheet / starts speech recognition.
    private func applyQuickAction(_ action: ChatLaunchAction) {
        minisLogger.info("[QuickAction] applyQuickAction action=\(String(describing: action)) showCamera=\(showCamera) hasOverlay=\(hasOverlayPresented) chatVisible=\(isChatViewVisible)")
        // Guard against late deliveries to a view that already
        // disappeared — workflow re-publishes chatReady on retry and
        // the modifier's onReceive can fire after our onDisappear set
        // isChatViewVisible=false. In that case let the workflow's
        // retry timer re-publish so the next live view picks it up.
        guard isChatViewVisible else {
            minisLogger.info("[QuickAction] applyQuickAction skipped — view not visible")
            return
        }
        switch action {
        case .startVoice:
            // Mirror the mic button's action: ask for speech +
            // microphone permission, then start recording. Drop
            // input-focus so the keyboard doesn't fight the speech
            // session for focus.
            Task { @MainActor in
                guard speechManager.state == .idle else { return }
                let granted = await speechManager.requestPermissions()
                guard granted else { return }
                inputFocused = false
                lastRecognizedLength = 0
                try? speechManager.startRecording()
                // [T-voice-input-mode-preference-ios] Mark the composition as
                // voice-assisted so the send doesn't flip the preference to
                // "text". (No preference write here — the quick action is its
                // own explicit intent, not a mic tap.)
                vm.voiceUsedInComposition = true
            }
            // No cover for voice — close the workflow loop immediately
            // so the retry timer doesn't fire and re-trigger the mic.
            QuickActionWorkflow.shared.markCoverPresented()
        case .openCamera:
            // Drop the keyboard so the system camera UI animates in
            // without fighting the input bar for the screen. The
            // workflow guarantees we're only invoked when the view is
            // visible + the cover binding is attached, so no runloop
            // hop is needed.
            inputFocused = false
            showCamera = true
            minisLogger.info("[QuickAction] openCamera — showCamera=true")
        }
    }

    // MARK: - Share Injection

    /// A shared/opened JSON file detected as a Provider export, pending the
    /// user's import-vs-attach choice. [T-ios-json-open-provider-import-prompt]
    struct PendingProviderImport: Identifiable {
        let id = UUID()
        /// The raw JSON string, fed directly to `importInstanceJSON`.
        let json: String
        /// A temp copy of the file for the "add as attachment" branch (the
        /// shared original is cleaned up right after ingestion).
        let fileURL: URL
    }

    /// Returns the file's JSON string iff it is a Provider export — i.e. its
    /// top-level object carries `providerType` (a valid `ProviderType`),
    /// `credentialType` (String), and `models` (array). Same required fields
    /// `ProviderConfigStore.importInstanceJSON` keys on, so a hit reliably
    /// imports. Returns nil for non-JSON or ordinary JSON. [T-ios-json-open-provider-import-prompt]
    static func providerExportJSON(at url: URL) -> String? {
        guard url.pathExtension.lowercased() == "json",
              let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let providerTypeRaw = dict["providerType"] as? String,
              ProviderType(rawValue: providerTypeRaw) != nil,
              dict["credentialType"] is String,
              dict["models"] is [Any] else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func injectPendingShareIfNeeded() {
        // [T-share-routes-to-background-session] Only the session the share was
        // ROUTED TO may consume it. Both entry points (onAppear and the
        // bufferVersion observer) funnel through here, so the check sits at the
        // single place that actually takes the buffer.
        //
        // Previously any mounted chat consumed the buffer on a version bump.
        // Device log 2026-08-18 23:55:42: a share arriving while the user was
        // looking at session 87B79110 — a conversation running an agent loop in
        // the BACKGROUND — was injected straight into its composer, because
        // that view simply happened to be on screen. ContentView now stamps the
        // destination on the buffer before navigating; a nil stamp (cold
        // launch, where the launch flow owns the choice) still passes.
        guard shareCoordinator.bufferTargets(sessionId, draftId: draftId) else {
            minisLogger.info("[Share] injectPendingShareIfNeeded — buffer is addressed to another session (mine: sessionId=\(sessionId ?? "nil") draftId=\(draftId ?? "nil")); leaving it")
            return
        }
        guard let pending = shareCoordinator.consumeBuffer() else {
            minisLogger.info("[Share] injectPendingShareIfNeeded — no buffer or expired")
            return
        }
        minisLogger.info("[Share] Injecting \(pending.items.count) items into chat")

        for (i, item) in pending.items.enumerated() {
            switch item.kind {
            case .inlineText:
                minisLogger.info("[Share] item[\(i)] inlineText: \(String(item.value.prefix(100)))")
                if !vm.inputText.isEmpty { vm.inputText += "\n" }
                let text = item.value
                // Append a trailing space to URLs so the cursor doesn't stick to the link
                if text.hasPrefix("http://") || text.hasPrefix("https://") {
                    vm.inputText += text + " "
                } else {
                    vm.inputText += text
                }
            case .attachment:
                guard let dir = SharedContainerStore.sharedFileDirectory else {
                    minisLogger.error("[Share] item[\(i)] sharedFileDirectory is nil!")
                    continue
                }
                let fileURL = dir.appendingPathComponent(item.value)
                let exists = FileManager.default.fileExists(atPath: fileURL.path)
                minisLogger.info("[Share] item[\(i)] attachment: \(item.value) exists=\(exists) path=\(fileURL.path)")
                guard exists else { continue }
                // [T-ios-json-open-provider-import-prompt] If this is a JSON
                // Provider export, don't silently attach it — ask the user
                // whether to import it as a provider or add it as an attachment.
                // We only intercept the FIRST such file (the prompt is modal);
                // capture the JSON string (for import) + a temp copy of the file
                // (for the attachment path, since cleanSharedFiles() below will
                // delete the shared original) and defer to the dialog.
                if pendingProviderImport == nil, let json = Self.providerExportJSON(at: fileURL) {
                    let tempURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("provider-share-\(UUID().uuidString).json")
                    try? FileManager.default.copyItem(at: fileURL, to: tempURL)
                    pendingProviderImport = PendingProviderImport(json: json, fileURL: tempURL)
                    minisLogger.info("[Share] item[\(i)] detected Provider export JSON — prompting import vs attachment")
                    continue
                }
                vm.addFileAttachment(from: fileURL)
                minisLogger.info("[Share] item[\(i)] addFileAttachment done, attachments count=\(self.vm.attachments.count)")
            }
        }

        // Clean up shared files after ingestion
        SharedContainerStore.cleanSharedFiles()

        minisLogger.info("[Share] Injection complete. inputText='\(String(self.vm.inputText.prefix(100)))' attachments=\(self.vm.attachments.count)")

        // Focus input if we injected text
        if !vm.inputText.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard self.isChatViewVisible else { return }
                inputFocused = true
            }
        }
    }

    // MARK: - Pending Transfer Injection

    private func injectPendingTransferIfNeeded() {
        guard let transfer = ViewModelCache.pendingTransfer else { return }

        // [T-ios-moveto-transfer-race] Only the intended target may consume the
        // stash. Previously ANY session that appeared first took it, so a
        // swallowed push meant the content surfaced in whatever session the
        // user opened next. A mismatch is not an error — it just means we are
        // not the target — so leave the stash alone and let the real target
        // claim it. Time-based cleanup is what stops it lingering forever.
        //
        // [T-ios-moveto-new-session] The target may be a NOT-YET-CREATED
        // session. "Move to… → New Chat" stages the synthetic `__new__<UUID>`
        // draft id that ContentView is about to push, but that view is built as
        // `AIChatView(sessionId: nil, draftId: "__new__…")` — the real session
        // row only exists once the user sends. Matching `vm.sessionId` alone
        // therefore NEVER matched for a new-chat target: the stash sat
        // unclaimed until it went stale and was deleted, so the moved text and
        // images vanished with no restore (the source view that owns the
        // restore timer has already been popped by then). Match `draftId` too.
        let isTarget = transfer.targetId == vm.sessionId || transfer.targetId == draftId
        guard isTarget else {
            if transfer.isStale {
                ViewModelCache.discardPendingTransfer(reason: "stale, target \(transfer.targetId) never appeared")
            }
            return
        }
        guard !transfer.isStale else {
            ViewModelCache.discardPendingTransfer(reason: "target \(transfer.targetId) appeared too late")
            return
        }

        ViewModelCache.pendingTransfer = nil
        minisLogger.info("[MoveTo] Injecting transfer: text='\(String(transfer.inputText.prefix(50)))' attachments=\(transfer.attachments.count) existing=\(vm.attachments.count)")
        // Clean up any stale unsent attachments on the target VM before injecting
        if !vm.attachments.isEmpty {
            minisLogger.info("[MoveTo] Clearing \(vm.attachments.count) stale attachments from target session")
            for a in vm.attachments { try? FileManager.default.removeItem(at: a.cacheURL) }
            vm.attachments.removeAll()
        }
        if !transfer.inputText.isEmpty {
            if !vm.inputText.isEmpty { vm.inputText += "\n" }
            vm.inputText += transfer.inputText
        }
        vm.attachments = transfer.attachments
        // Focus input after the view is fully settled and keyboard from
        // the source session has dismissed
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard self.isChatViewVisible else { return }
            inputFocused = true
        }
    }

    // MARK: - Toolbar Trailing Menu

    @ViewBuilder
    // MARK: - New Chat (menu entry)

    /// [T-new-chat-menu-entry] "New Chat" from the "…" menu. Streaming sessions
    /// get a confirm first (stopping the task is destructive); idle sessions go
    // MARK: - 加号功能面板动作分发

    private func handlePlusPanelAction(_ item: PlusPanelItemType) {
        // [K-2] A second tap while the first one is still in flight used to arm
        // a SECOND presentation for the same runloop, and SwiftUI keeps only
        // one of them — often the wrong one, so the drawer closed and nothing
        // ever appeared. One pending action at a time.
        //
        // [K-2b] …but the first cut just dropped the second tap, and by then
        // the drawer was already closing, so the user saw the drawer vanish and
        // nothing happen. Replace the pending target instead: the last tile the
        // user tapped wins, which is what tapping twice in a row means.
        if pendingPanelAction != nil {
            pendingPanelAction = item
            return
        }
        pendingPanelAction = item

        closeComposerTray(focusKeyboard: false)
        // [batch7-fix] The drawer is conditionally rendered, so removing it and
        // presenting a sheet in the SAME update transaction made SwiftUI drop
        // the presentation: every tile that opened a sheet went dead.
        //
        // [K-2] One runloop turn (~16ms) was not enough: the drawer's own
        // exit animation is 250ms, so the presentation request still landed
        // while the drawer was in the tree. Wait for the drawer to leave.
        //
        // [T-plus-model 11-11] 抽屉里表情包那颗方卡换成「切换模型」之后,
        // 已经没有「保持抽屉挂着」的分支了,原来那两处 `!= .sticker` 判断一起收掉。
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.drawerExitLead) {
            // Read the CURRENT value, not the captured `item`: a second tap
            // during the lead window replaces it, and firing the stale one
            // would open the tile the user already changed their mind about.
            guard let target = pendingPanelAction else { return }
            pendingPanelAction = nil
            performPlusPanelAction(target)
        }
    }

    private func performPlusPanelAction(_ item: PlusPanelItemType) {
        switch item {
        case .photo:
            showPhotoPicker = true
        case .camera:
            showCamera = true
        case .doc:
            showDocumentPicker = true
        case .voice:
            showVoiceSettingsSheet = true
        case .sparkles:
            showModelPicker = true
        case .newChat:
            requestNewChatFromMenu()
        case .slash:
            vm.showSlashMenuOverInput()
            inputFocused = true
        case .skills:
            showSessionSkills = true
        case .mcps:
            showSessionMCPs = true
        case .memory:
            showSessionMemory = true
        case .terminal:
            showTerminal = true
        case .browser:
            showBrowserSheet = true
        case .files:
            showFileBrowser = true
        case .gauge:
            showTokenUsage = true
        case .share:
            exportCurrentConversation()
        case .compactHistory:
            vm.compactAll()
        case .clearChat:
            vm.clearChatConfirmRequested = true
        case .voiceInput:
            // [T-composer-nomic 11-10] 话筒搬进加号后,这里是唯一的语音入口。
            // [liquid-collapsed 11-23] 收起态那颗主键现在也要进语音，逻辑
            // 抽成 enterVoiceMode() 给两处共用，不另写一套。
            enterVoiceMode()
        case .thinking:
            // [input-bar-typing-dots] Same sheet the nav-bar badge used to open.
            showThinkingLevelSheet = true
        }
    }

    /// [liquid-collapsed 11-23] 进语音面板。原来写在加号抽屉的 .voiceInput
    /// 分支里；收起态那颗主键也要做同一件事，抽出来两处共用。
    /// 不另写一套——两处行为必须一模一样。
    /// [liquid-collapsed 11-23] 展开成两行。聚焦、加附件、进编辑、开语音
    /// 都该走这里（照 HTML 的 isCollapsed=false 那几处）。
    private func expandComposer() {
        guard composerCollapsed else { return }
        withAnimation(Self.composerMorph) { composerCollapsed = false }
    }

    /// [liquid-cat 11-23] 收起/展开专用曲线，对应 HTML 的
    /// `--spring-smooth: cubic-bezier(0.22, 1, 0.36, 1)`：起步快、收尾长，
    /// 视觉上"唰一下到位"而不是慢慢爬。
    ///
    /// 原来用 keyboardAnim（easeInOut 0.25）收回去拖沓，就是因为那条曲线
    /// 前后对称、尾巴还在慢慢挪。这里换成响应 0.26 / 阻尼 0.92 的弹簧：
    /// 过冲几乎没有（0.92 接近临界阻尼），尾巴收得干净，
    /// 36pt 的高度差上看着是"唰"一下而不是爬过去。
    static let composerMorph = Animation.spring(response: 0.26, dampingFraction: 0.92)

    /// [liquid-collapsed 11-23] 回到一行。只有「什么都没有」时才收：
    /// 没字、没附件、没在编辑、没开语音、没在录音、托盘也关着。
    /// 任何一条不满足就保持展开——宁可多占一行，也不能把她的字藏起来。
    private func collapseComposerIfResting() {
        // [fixed-key 12-06 醒醒] 不再收成单行：键要固定在上游那条底排里，
        // 一收一展就是两次跳。留着空实现，调用方不用改。

    }

    /// [send-instant 12-05] 发送后只做收尾：把贴纸预览行的临时隐藏放回来。
    /// 不再冻结主键、也不再拦着输入栏收起——收起由 collapseBlockedAfterSend
    /// 管到她下一次把焦点放回输入框。
    private func finishSendHousekeeping() {
        sendHousekeepingTask?.cancel()
        let delay = keyboardAnimDuration + 0.02
        sendHousekeepingTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            hidePendingStickerRow = false
        }
    }

    private func enterVoiceMode() {
        if showStickerPanel {
            closeComposerTray(focusKeyboard: false)
        }
        vm.voiceUsedInComposition = true
        VoiceModePreference.shared.enteredFromText = true
        // [voice-tap-collapse 11-23] 进语音必须同时把输入栏展开。
        // 原来只改 voiceInputActive，收起态把整个下排挡住了，
        // 所以点语音键"没反应"、点一下输入栏才变成语音。
        withAnimation(Self.composerMorph) {
            composerCollapsed = false
            voiceInputActive = true
        }
        // [voice-inline 11-23] 收起大面板之后，进语音要真的开始录音。
        //
        // 以前是 InlineVoiceInputView 里那颗大麦克风按钮负责 startRecording，
        // 现在那块面板不出场了，录音必须由这里发起，否则点了语音键
        // 只是换了个工具栏、声波一条都不动 —— 比"没反应"更让人困惑。
        startDictationRecording()
    }

    /// [voice-inline 11-23] 真正开始录音（权限 → 起录音）。
    ///
    /// 单独拎出来，因为入口有三个：收起态主键、展开态主键、加号抽屉。
    /// 三处调用同一个函数，不会有一条路忘了请求权限。
    private func startDictationRecording() {
        guard speechManager.state == .idle else { return }
        // 键盘必须先放下：语音会话和键盘抢第一响应者，争起来两边都不稳。
        inputFocused = false
        lastRecognizedLength = 0
        Task { @MainActor in
            let granted = await speechManager.requestPermissions()
            guard granted else {
                // 没权限就别假装在录音：退回打字态，让人知道是权限问题。
                withAnimation(Self.composerMorph) { voiceInputActive = false }
                return
            }
            guard voiceInputActive else { return }   // 期间她退出了就别起
            try? speechManager.startRecording()
        }
    }

    private func exportCurrentConversation() {
        guard !vm.messages.isEmpty else {
            MinisToast.show(AppLocalized("当前还没有会话记录可导出"), systemImage: "info.circle.fill")
            return
        }
        var text = "# OpenMinis 对话记录导出\n\n"
        for msg in vm.messages {
            // [AUD-16] The export says who spoke, so it uses the persona's
            // own name from SOUL rather than a literal.
            let personaName = SoulStore.cachedMetadata.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let roleName = (msg.role == .user) ? "我" : (personaName.isEmpty ? "助手" : personaName)
            // [P-04] 助手回复的正文本体在 `blocks`，`content` 流式期间从不写入
            // （SSEStream 只写 block.content），只读 content 会让本次会话新
            // 回复导出成空。用户消息仍在 content 里，两个都兜住。
            var messageText = msg.content
            if msg.role == .assistant {
                let blockText = msg.blocks
                    .filter { $0.kind == .text }
                    .map(\.content)
                    .joined(separator: "\n\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !blockText.isEmpty { messageText = blockText }
            }
            text += "### \(roleName):\n\(messageText)\n\n"
        }
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("OpenMinis-Chat-\(Int(Date().timeIntervalSince1970)).md")
        do {
            try text.write(to: tempURL, atomically: true, encoding: .utf8)
            shareFile = tempURL
        } catch {
            MinisToast.show("导出失败: \(error.localizedDescription)", systemImage: "exclamationmark.triangle")
        }
    }

    /// straight to the shared `.newChatRequested` path, which replaces the
    /// current chat with a fresh draft. Drafts aren't persisted until the first
    /// message, so leaving an empty/draft session this way leaves no residue,
    /// and a double-tap just re-mints the draft instead of creating two rows.
    private func requestNewChatFromMenu() {
        if vm.isProcessing {
            showNewChatStopConfirm = true
        } else {
            NotificationCenter.default.post(name: .newChatRequested, object: nil)
        }
    }

    // [T-body-typecheck-timeout] The body chain grew past what the
    // type-checker can solve in reasonable time: the timeout error
    // kept moving with each local edit, which proves the problem is
    // the TOTAL chain complexity, not any one line. The .onAppear
    // closure was the largest inline closure in the chain, so its
    // whole body lives here now; the chain keeps a one-line call.
    // Behavior is byte-identical: same order, same conditions,
    // same log text.
    private func handleChatAppear() {
        refreshSoulName()
        // [R33] 冷启动把上次那首歌装回来：暂停的就装好不响，不自己冒出来。
        // 稍微延后，别和首屏加载抢主线程。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            TogetherPlayer.shared.restoreIfNeeded()
        }
        let sinceInit = (CFAbsoluteTimeGetCurrent() - AIChatViewModel.onAppearTimestamp) * 1000
        minisLogger.info("[SessionLoad] onAppear T+\(String(format: "%.0f", sinceInit))ms isNew=\(cached.isNew) msgs=\(vm.messages.count)")
        // [T-inputbar-stale-across-reentry] Re-arm the leading-edge seed on
        // EVERY appear. AIChatView is keyed `.id(sessionId)` in ContentView,
        // so re-entering the SAME session reuses the same SwiftUI identity
        // and its @State survives — `inputBarHeight` keeps whatever (possibly
        // wrong) value it last held, and because `didSeedInputBarHeight` is
        // still true the synchronous seed never re-fires. If the composer's
        // geometry doesn't change on re-entry, onGeometryChange emits no new
        // callback either, so nothing ever reconciles it: a too-tall height
        // survives indefinitely across re-renders. Clearing the flag makes
        // the next (guaranteed) geometry callback re-seed authoritatively.
        didSeedInputBarHeight = false
        inputBarHeightDebounce?.cancel()
        inputBarHeightDebounce = nil
        AppLogger(category: "InputBarLayout").info("inputBarHeight re-arm seed on appear (was \(inputBarHeight))")
        vm.sessionId = sessionId
        vm.draftId = draftId
        vm.initialGroupId = initialGroupId
        // [S19] A draft VM never runs loadSession(), so a draft's saved
        // composer text is restored here instead (loadSession restores
        // the live-session key). Only fills an empty composer.
        vm.restoreComposerDraft()
        // Snapshot total session count once so the New-Chat onboarding
        // grid only appears for first-time users (no prior sessions).
        // [T-ios-session-coldload-listsessions-block] Use the bare
        // COUNT(*) query, NOT listSessions().count — the latter ran 4
        // un-indexable parts_json LIKE subqueries per session (~0.5s cold
        // on a 100k-message DB) and, on the serialized ChatStore actor,
        // head-of-line-blocked the loadSession() dispatched below, which
        // was the reported ~3s cold-open stall. The comment used to claim
        // "single SQLite COUNT" — now the code actually does one.
        if totalSessionCount == nil {
            Task.detached(priority: .utility) {
                let count = await ChatStore.shared.sessionCount()
                await MainActor.run { totalSessionCount = count }
            }
        }
        if let sessionId { AIChatViewModel.activeSessionId = sessionId }
        vm.ensureKernelBooted()
        if let sessionId {
            if cached.isNew || (vm.messages.isEmpty && !vm.isLoadingSession) {
                // Load session if: (a) VM is freshly created, or (b) cache hit but messages
                // are empty — this can happen on iOS 16 where NavigationStack may recreate
                // @StateObject unexpectedly, causing isNew=false but an empty VM.
                minisLogger.info("🔄SESSION AIChatView.onAppear loading session \(sessionId) isNew=\(cached.isNew) msgs=\(vm.messages.count)")
                // [T-ios-session-coldload-listsessions-block] .userInitiated
                // so the actual session-open work wins the serialized
                // ChatStore actor queue over background sidebar-refresh
                // listSessions() scans that would otherwise starve it.
                Task(priority: .userInitiated) {
                    // Phase A: auto-repair any sortOrder / legacy marker anomalies
                    // before loading. Cheap no-op if the session is healthy.
                    _ = await ChatStore.shared.repairSessionIfNeeded(sessionId: sessionId)
                    await vm.loadSession()
                }
            } else if vm.messages.isEmpty && vm.isLoadingSession {
                // iOS 16 edge case: a previous view instance started loadSession()
                // but this view appeared before it completed. Wait for it to finish,
                // then reload if messages are still empty (objectWillChange may have
                // fired between old and new CachedViewModel subscriptions).
                minisLogger.info("🔄SESSION AIChatView.onAppear WAITING for in-flight load session=\(sessionId)")
                Task {
                    // Wait for the in-flight load to complete (poll at short intervals)
                    for _ in 0..<20 {
                        try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
                        if !vm.isLoadingSession { break }
                    }
                    // If messages are still empty after the load completed, retry
                    if vm.messages.isEmpty && !vm.isLoadingSession {
                        minisLogger.warning("🔄SESSION AIChatView.onAppear RETRY load — messages still empty after in-flight load for \(sessionId)")
                        await vm.loadSession()
                    }
                }
            } else {
                let reuseStart = CFAbsoluteTimeGetCurrent()
                minisLogger.info("🔄SESSION AIChatView.onAppear REUSING cached vm for \(sessionId) isProcessing=\(vm.isProcessing) msgs=\(vm.messages.count)")
                // Remount minis for this session (in case another session took over)
                vm.mountMinis(for: sessionId)
                // While the user was off this view, an iCloud / LAN
                // sync may have landed new messages (or applied a
                // tombstone). reloadMessagesFromDB internally compares
                // SQLite count + max(sort_order) + (id, sort_order)
                // hash against the VM's last-known baseline and only
                // re-renders on diff. Skip when isProcessing — the
                // active stream owns messages right now and a reload
                // would clobber the in-flight assistant turn.
                if !vm.isProcessing && !vm.isCompacting {
                    Task { @MainActor in await vm.reloadMessagesFromDB(reason: "AIChatView.onAppear-reuse") }
                }
                vm.consumeDeferredSnapshotIfNeeded()
                let mountElapsed = (CFAbsoluteTimeGetCurrent() - reuseStart) * 1000
                // Cached VM already has messages — trigger scroll-to-bottom
                // since isLoadingSession won't transition and its onChange won't fire.
                if !vm.messages.isEmpty {
                    vm.forceScrollToBottom.send()
                }
                let totalElapsed = (CFAbsoluteTimeGetCurrent() - reuseStart) * 1000
                let totalElapsedText = String(format: "%.1f", totalElapsed)
                let mountElapsedText = String(format: "%.1f", mountElapsed)
                minisLogger.info("[SessionLoad] \(sessionId) — REUSE: \(totalElapsedText)ms [mount: \(mountElapsedText) | msgs: \(vm.messages.count)]")
            }
        } else {
            minisLogger.info("🔄SESSION AIChatView.onAppear nil sessionId — draft mode")
            // Draft session — auto-focus input for immediate typing
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard !hasOverlayPresented, isChatViewVisible else { return }
                inputFocused = true
            }
        }
        minisLogger.info("[Share] AIChatView.onAppear: sessionId=\(sessionId ?? "nil") bufferVersion=\(shareCoordinator.bufferVersion) hasBuffer=\(shareCoordinator.pendingShareBuffer != nil)")
        injectPendingShareIfNeeded()
        injectPendingTransferIfNeeded()
        isChatViewVisible = true
        // Notify workflow that THIS view is mounted + visible. If
        // the workflow is waiting for our session id, it will
        // transition to chatReady — our state observer below picks
        // that up and flips `showCamera`. Transient draft views
        // (sessionId=nil) won't match the workflow's target and
        // are correctly skipped.
        tryMarkWorkflowChatReady(reason: "onAppear")
    }
    // MARK: - Session Title Snapshot

    /// [batch9d / W1C-08] 会话显示身份：占位符取"会话绑定人设"的名
    ///（草稿态回退全局当前人设）。会话切换（vm.sessionId onChange）/
    /// SOUL 变更 / 人设切换 / 首进页面 都会刷新。
    private func refreshSoulName() {
        soulName = SoulStore.displayName(for: SoulStore.displayPersonaId(vm.sessionPersonaId))
    }

    // MARK: - Kernel Boot Overlay

    @ViewBuilder
    private var kernelBootOverlay: some View {
        switch vm.kernelStatus {
        case .booting:
            ZStack {
                ChatColors.background
                    .ignoresSafeArea()
                VStack(spacing: 16) {
                    // Same three-dot language as SessionLoadingCard — this
                    // overlay can appear right after the loading card on a
                    // cold entry, so a system spinner here read as "the old
                    // 菊花 came back".
                    // [P-25] 注释说和 SessionLoadingCard 是「同一套三点语言」，
                    // 实际一个 9pt 一个 8pt、框高 20/24。统一成同一组常量。
                    LoadingDotsView(dotSize: LoadingDotsView.unifiedDotSize,
                                    color: ChatColors.secondaryText)
                        .frame(height: LoadingDotsView.unifiedFrameHeight)
                    Text("Booting Kernel")
                        .font(.subheadline)
                        .foregroundStyle(ChatColors.secondaryText)
                }
            }
            .transition(.opacity)
        case .failed(let msg):
            ZStack {
                ChatColors.background
                    .ignoresSafeArea()
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(ChatColors.destructive)
                    Text(msg)
                        .font(.subheadline)
                        .foregroundStyle(ChatColors.destructive)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                    // [P-05] 失败页原来零按钮，只能退出 App 重进。给重试和看日志。
                    HStack(spacing: 12) {
                        Button {
                            vm.retryKernelBoot()
                        } label: {
                            Label(AppLocalized("Retry"), systemImage: "arrow.clockwise")
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button {
                            showKernelLogs = true
                        } label: {
                            Label(AppLocalized("View Logs"), systemImage: "doc.text.magnifyingglass")
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.top, 4)
                }
            }
            .transition(.opacity)
        default:
            EmptyView()
        }
    }


    #if DEBUG
    /// Build a JSON representation of the full agent conversation history and copy it.
    private func copySessionDataToClipboard() {
        Task {
            guard let sid = vm.sessionId else {
                UIPasteboard.general.string = "(no session)"
                return
            }
            let rawMessages = await ChatStore.shared.loadMessages(sessionId: sid)
            var entries: [[String: Any]] = []
            for msg in rawMessages {
                var partsJson: [[String: Any]] = []
                for part in msg.parts {
                    switch part {
                    case .text(let text):
                        partsJson.append(["type": "text", "text": text])
                    case .toolUse(let tu):
                        // Parse input JSON string back to dict for clean output
                        let inputObj = (try? JSONSerialization.jsonObject(
                            with: Data(tu.input.utf8))) ?? tu.input
                        partsJson.append(["type": "tool_use", "id": tu.toolUseId,
                                          "name": tu.name, "input": inputObj])
                    case .toolResult(let tr):
                        partsJson.append(["type": "tool_result", "tool_use_id": tr.toolUseId,
                                          "output": tr.output, "is_error": !tr.success])
                    case .mediaRef(let ref):
                        partsJson.append(["type": "media", "mime": ref.mimeType,
                                          "file": ref.originalFileName ?? ref.relativePath])
                    }
                }
                var entry: [String: Any] = [
                    "role": msg.role.rawValue,
                    "parts": partsJson,
                    "created": ISO8601DateFormatter().string(from: msg.createdAt)
                ]
                if let usage = msg.tokenUsage {
                    entry["usage"] = [
                        "input_tokens": usage.inputTokens,
                        "output_tokens": usage.outputTokens,
                        "cache_creation_tokens": usage.cacheCreationTokens,
                        "cache_read_tokens": usage.cacheReadTokens
                    ]
                }
                entries.append(entry)
            }
            if let data = try? JSONSerialization.data(withJSONObject: entries,
                                                      options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                UIPasteboard.general.string = str
            }
        }
    }
    #endif

    // MARK: - Messages

    private var messagesArea: some View {
        ZStack {
            CollectionViewMessageListV3(
                vm: vm,
                inputFocused: inputFocused,
                onRetryMessage: { vm.retryFromMessage($0); vm.forceScrollToBottom.send() },
                onRetryLast: { vm.retry(); vm.forceScrollToBottom.send() },
                // [T-ios-assistant-header-open-soul] Routed through the same
                // handler every `minis-clone://` link in the transcript uses, so the
                // identity row and an agent-authored
                // `[Soul](minis-clone://settings/soul)` link land identically —
                // no second navigation path to keep in sync.
                onOpenSoulSettings: {
                    guard let url = URL(string: "minis-clone://settings/soul") else { return }
                    _ = handleMinisURLTap(url)
                },
                onEdit: { [self] msgId in
                    vm.editMessage(msgId)
                    inputFocused = true
                },
                onDeleteFrom: { vm.deleteFromMessage($0) },
                onDeleteSingle: { vm.deleteSingleMessage($0) },
                onWithdraw: { vm.withdrawQueuedMessage($0) },
                onResume: { vm.resume(); vm.forceScrollToBottom.send() },
                // [tool-stop-whole-turn 12-03] 胶囊上的红方块以前只杀当前
                // shell：非 shell 工具直接空操作，杀完模型还会接着跑下一轮，
                // 主键的暂停还亮着。她要的「停止」是整轮停，跟主键同义。
                onStop: { vm.cancel() },
                onCompact: { msgId in compactConfirmMessageId = msgId },
                onRequestDeleteAssistant: { msgId in pendingAssistantDeleteId = msgId },
                onRevertCompact: { Task { await vm.revertCompact() } },
                onScreenshotImage: { image in
                    screenshotPreview = ChatScreenshotPreview(image: image)
                },
                onExpandBrowser: { url in
                    fullBrowserIsLocal = false
                    fullBrowserURL = url
                },
                maxContentWidth: maxContentWidth ?? 0,
                // 胶囊/工具条的高度也要给消息列表留出来：不留，最后一条气泡就盖在下面。
                floatingBarHeight: floatingBarHeight + togetherBarInset + (toolPreviewVisible ? toolPreviewBarHeight : 0),
                inputBarHeight: inputBarHeight,
                composerLiveHeight: composerLiveHeight
            )
            // Empty/loading overlay for tap-to-dismiss-keyboard.
            // Placed BEFORE the directory timeline in the ZStack so the
            // timeline can sit on top and receive its own taps (folder-card
            // arrow buttons). Taps that miss the timeline content fall
            // through to this background overlay.
            if vm.messages.isEmpty || vm.isLoadingSession {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { inputFocused = false }
            }
            // Empty-chat onboarding tip: a single card explaining the
            // per-session vs cross-session /var/minis/ layout. Only shown
            // on a true draft (vm.sessionId == nil) — opening an existing
            // session would otherwise flash the card during the brief
            // window before its messages load. Returning users with any
            // prior chat skip the tip even on a fresh draft (so it's a
            // genuine first-launch hint).
            if vm.sessionId == nil
                && vm.messages.isEmpty
                && !vm.isLoadingSession
                && (totalSessionCount ?? Int.max) == 0 {
                EmptyChatDirectoryTimeline(onBrowse: { showFileBrowser = true })
                    .padding(.horizontal, 24)
            }
        }
    }

    /// [T-floatbtn-follows-composer] 悬浮键（回顶 / 到底 / 下载）。
    /// 它就住在输入栏那一摞里，位置由布局决定，不需要任何高度/坐标计算——
    /// 键盘收放、托盘展开、胶囊出现，整摞一起动，不存在"没跟住"。
    /// 最后一条助手消息里正在跑的工具块。没有在跑的就返回空。
    /// 开关关了直接空——拨动开关立刻出现/消失。
    private var toolPreviewBlocks: [AssistantBlock] {
        guard toolPreviewEnabled else { return [] }
        guard let msg = vm.messages.last(where: { $0.role == .assistant && !$0.isInternalBridge }) else {
            return []
        }
        let all = msg.blocks.filter { $0.toolStatus != nil }
        let live = all.contains { block in
            switch block.toolStatus {
            case .streaming, .running: return true
            default: return false
            }
        }
        return live ? all : []
    }

    private var toolPreviewVisible: Bool { !toolPreviewBlocks.isEmpty }

    private var toolPreviewBar: some View {
        Group {
        if toolPreviewVisible {
            FloatingToolBar(
                toolBlocks: toolPreviewBlocks,
                toolSnapshots: vm.toolSnapshots,
                browserPool: vm.browserTabPool,
                onBrowserTakeover: { vm.browserTakeoverActive = true },
                onTakeoverDone: { vm.resumeFromBrowserTakeover() }
            )
            .frame(maxWidth: maxContentWidth)
            .padding(.horizontal, 12)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { h in
                guard h > 1 else { return }
                if abs(toolPreviewBarHeight - h) > 0.5 { toolPreviewBarHeight = h }
            }
        }
        }
    }

    @ViewBuilder
    private var floatingComposerButtons: some View {
        // [T-composer-rebuild] 抽屉/语音面板打开时收起这两颗：成熟产品的
        // 输入栏一旦被下面的托盘顶上来，浮在半空的滚动键只会挡视线。
        let trayOpen = showStickerPanel
        let showScroll = !vm.messages.isEmpty && !vm.isNearBottom
            && !trayOpen && !voiceInputActive
        // 没有任何键要画时，这一行必须是零高度——否则它会在胶囊和输入栏
        // 之间凭空垫出一段空白。有内容时才留那 6pt 呼吸。
        VStack(spacing: 10) {
            // 下载键自己知道有没有记录（没有就什么都不画），跟滚动键同住一列。
            if !trayOpen && !voiceInputActive {
                BrowserDownloadFloatingButton(sessionId: vm.sessionId ?? "") {
                    showDownloadsPanel = true
                }
            }
            if showScroll {
                if !vm.isAtFirstTurn {
                    Button {
                        vm.forceScrollToTop.send()
                    } label: {
                        scrollFloatingButtonLabel("arrow.up.to.line")
                    }
                    .transition(.opacity)
                }
                Button {
                    vm.forceScrollToBottom.send()
                } label: {
                    scrollFloatingButtonLabel("chevron.down")
                }
                .transition(.opacity)
            }
        }
        // [T-floatbtn-align] 悬浮键的右缘要跟输入栏胶囊的右缘对齐：胶囊是
        // padding(.horizontal, 8)（左右各 8），这里原来是 4+12=16，差出 8pt，
        // 键往中间缩了一截。现在是 0+8，正好压在同一条线上。
        .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .trailing)
        .padding(.horizontal, 8)
        // [T-composer-rebuild] 底距固定 6，跟着「有没有键」变会让整摞高度
        // 跳一下，输入栏跟着上下弹 6pt。有键没键都留这 6pt。
        .padding(.bottom, 6)
        .animation(.easeInOut(duration: 0.18), value: vm.isNearBottom)
        .animation(.easeInOut(duration: 0.18), value: vm.isAtFirstTurn)
    }

    /// Shared label style for the floating scroll buttons (up / down), matching
    /// the original scroll-to-bottom button look.
    private func scrollFloatingButtonLabel(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(ChatFont.font(14, weight: .semibold))
            .foregroundStyle(MinisTheme.secondaryText)
            .frame(width: 36, height: 36)
            .background { ScrollToBottomBackground().clipShape(Circle()) }
            // Border + shadow give the near-opaque disc its edge on a white
            // page — at 0.25/0.12 the button had no readable outline over
            // plain reply text. [T-ios-scrollbtn-invisible-lightmode]
            .overlay(Circle().stroke(ChatColors.inputBorder, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
    }

    /// Background color for the scroll-to-bottom button.
    /// [T-ios-scrollbtn-invisible-lightmode] Light mode was
    /// systemBackground.opacity(0.5) — a half-transparent WHITE disc over the
    /// white reply background, leaving only the hairline border + secondary
    /// glyph: effectively invisible whenever the content behind the button is
    /// plain text (the top of a conversation especially). Device screenshots
    /// confirmed the buttons were mounted and tappable while unreadable.
    /// Use a near-opaque disc in light mode (dark was already fine at 0.8).
    private struct ScrollToBottomBackground: View {
        @Environment(\.colorScheme) private var colorScheme
        var body: some View {
            AppearanceStudio.shared.color(.canvas, scope: ThemeColorLayer.chat).opacity(colorScheme == .dark ? 0.8 : 0.92)
        }
    }


    // MARK: - Input Bar

    // MARK: - Drag & Drop Import

    /// Handle items dropped onto the chat from outside the app (Files, Photos, Safari, etc.).
    /// Handle a minis-clone:// or http(s):// URL tap forwarded from a cell-level
    /// view. Routes deep links and opens the appropriate file preview sheet
    /// (state lives on AIChatView so sheet animations play correctly).
    /// Route a tap on a markdown-embedded image into a paged gallery covering
    /// **every** inline image in every assistant message in the current
    /// session, in chronological order. The tapped image determines only
    /// the starting page — the user can swipe freely across the whole
    /// conversation's image history. The `messageId` carried by the tap
    /// notification narrows the starting-index lookup so that duplicate
    /// `src` values in different messages still resolve to the right page.
    /// Clears every fullScreenCover state this view owns. Called when
    /// a more important presentation (incoming share, WebApp deep link)
    /// is about to take over the screen — iOS only allows one
    /// fullScreenCover per host at a time, so without this the
    /// new content would silently fail to present.
    private func dismissAllOwnedImmersiveCovers() {
        if previewImageFile != nil { previewImageFile = nil }
        if imageGallery != nil { imageGallery = nil }
        if previewVideoFile != nil { previewVideoFile = nil }
        if codeBlockCover != nil { codeBlockCover = nil }
        if fullBrowserURL != nil { fullBrowserURL = nil }
        if showTerminal { showTerminal = false }
        if showCamera { showCamera = false }
        if showTogetherRoom { showTogetherRoom = false }
    }

    private func handleMarkdownImageTap(_ note: Notification) {
        guard let info = note.userInfo,
              let tappedMessageId = info[MarkdownImageTapRouter.messageIdKey] as? UUID,
              let tappedSource = info[MarkdownImageTapRouter.sourceURLKey] as? String
        else { return }

        // Collect every `![alt](src)` occurrence from every assistant
        // message's text blocks, in chronological order. Tool-call blocks
        // are skipped. Video/audio extensions are filtered out so the
        // gallery only contains still images.
        let imagePattern = try? NSRegularExpression(pattern: #"!\[([^\]]*)\]\(([^)\s]+)\)"#)
        struct MarkdownImageRef {
            let messageId: UUID
            let source: String
            let title: String
        }
        var refs: [MarkdownImageRef] = []
        for message in vm.messages {
            guard message.role == .assistant else { continue }
            for block in message.blocks {
                guard case .text = block.kind else { continue }
                let content = block.content as NSString
                let range = NSRange(location: 0, length: content.length)
                imagePattern?.enumerateMatches(in: block.content, options: [], range: range) { match, _, _ in
                    guard let match, match.numberOfRanges >= 3 else { return }
                    let src = content.substring(with: match.range(at: 2))
                    let alt = content.substring(with: match.range(at: 1))
                    let ext = (URL(string: src)?.pathExtension ?? (src as NSString).pathExtension).lowercased()
                    if minisVideoExtensions.contains(ext) || minisAudioExtensions.contains(ext) { return }
                    let title = alt.isEmpty ? ((src as NSString).lastPathComponent) : alt
                    refs.append(MarkdownImageRef(messageId: message.id, source: src, title: title))
                }
            }
        }
        guard !refs.isEmpty else { return }

        // Prefer an exact `(messageId, source)` match so duplicate src values
        // across different messages resolve correctly. Fall back to the first
        // source match, then to 0.
        let startIndex: Int = {
            if let i = refs.firstIndex(where: { $0.messageId == tappedMessageId && $0.source == tappedSource }) {
                return i
            }
            if let i = refs.firstIndex(where: { $0.source == tappedSource }) {
                return i
            }
            return 0
        }()

        let items: [GalleryItem] = refs.enumerated().map { (index, ref) in
            // Include index + messageId + fingerprinted canonical source
            // in the id so:
            //   - duplicate sources across messages stay distinct pages in
            //     TabView's ForEach identity, and
            //   - a rewrite of the underlying file (size/mtime change)
            //     produces a new id and invalidates the cached TabView page.
            // Canonicalize here so relative-path `src` values from the
            // regex scan are resolved the same way the inline markdown
            // renderer resolves them.
            let canonical = ImageAttachment.canonicalizeMarkdownImageSource(ref.source)
            let fpKey = minisMediaCacheKey(for: canonical)
            return GalleryItem(
                id: "\(index)|\(ref.messageId)|\(fpKey)",
                title: ref.title,
                load: { await Self.loadMarkdownImage(source: canonical, fingerprintKey: fpKey) }
            )
        }
        imageGallery = GalleryPresentation(items: items, startIndex: startIndex)
    }

    /// Load a markdown image source (already canonicalized to minis-clone:// or
    /// http(s)://) off the main thread. Caches in the shared
    /// `NativeMediaImageCache` using a fingerprint-derived key so
    /// in-place rewrites of local files are picked up on the next render.
    private static func loadMarkdownImage(source: String, fingerprintKey: String) async -> UIImage? {
        let cacheKey = "gallery:\(fingerprintKey)"
        if let cached = NativeMediaImageCache.shared.image(for: cacheKey) {
            return cached
        }
        guard let url = URL(string: source) else { return nil }
        let img: UIImage?
        if url.scheme == "minis-clone" {
            guard let fileURL = resolveMinisFileURLCached(url: url),
                  let data = try? Data(contentsOf: fileURL) else { return nil }
            img = downsampleImageData(data, maxPixelSize: 2048)
        } else {
            guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
            img = downsampleImageData(data, maxPixelSize: 2048)
        }
        if let img { NativeMediaImageCache.shared.set(img, for: cacheKey) }
        return img
    }

    private func handleMinisURLTap(_ url: URL) -> OpenURLAction.Result {
        if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            withAnimation { safariURL = url }
            return .handled
        }
        guard url.scheme == "minis-clone" else { return .systemAction }

        // Terminal deep link: minis-clone://open_terminal?init_command=...
        if url.host == "open_terminal" {
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let initCmd = comps?.queryItems?.first(where: { $0.name == "init_command" })?.value
            let dl = DeepLinkCoordinator.shared
            dl.terminalInitCommand = initCmd
            dl.showTerminal = true
            return .handled
        }
        // View deep links: minis-clone://views/alarm
        if url.host == "views" && url.path == "/alarm" {
            DeepLinkCoordinator.shared.showAlarmList = true
            return .handled
        }
        // Any minis-clone://settings/<path> goes through DeepLinkRouter so all
        // supported settings sub-paths (logs, providers, model-groups,
        // usage, skills, memory, storage, shared-folders,
        // appearance, background, about, permissions, environments,
        // rootfs, …) reach Settings instead of falling through to the
        // file-resource resolver below — which would treat e.g. `logs`
        // as a missing chat file and surface the "file not found" alert.
        if url.host == "settings" {
            DeepLinkRouter.handle(url: url, shareCoordinator: shareCoordinator)
            return .handled
        }
        if let fileURL = resolveMinisFileURL(url: url) {
            let ext = url.pathExtension.lowercased()
            withAnimation {
                if minisImageExtensions.contains(ext) {
                    previewImageFile = fileURL
                } else if minisVideoExtensions.contains(ext) {
                    previewVideoFile = fileURL
                } else if minisAudioExtensions.contains(ext) {
                    previewAudioFile = fileURL
                } else if minisMarkdownExtensions.contains(ext) {
                    previewMarkdownFile = fileURL
                } else if minisTextExtensions.contains(ext) {
                    previewTextFile = fileURL
                } else if minisHTMLExtensions.contains(ext) {
                    previewHTMLFile = fileURL
                } else if minisDocumentExtensions.contains(ext) {
                    previewDocumentFile = fileURL
                } else {
                    shareFile = fileURL
                }
            }
        } else {
            // File doesn't exist on disk — likely deleted, from a pruned
            // session, or never restored. Surface
            // a dismissable alert so the tap isn't silently ignored.
            let name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
            missingMinisFileName = name.isEmpty ? url.absoluteString : name
        }
        return .handled
    }

    private func handleDropProviders(_ providers: [NSItemProvider]) {
        minisLogger.info("[Drop] handleDropProviders called with \(providers.count) provider(s)")
        for (index, provider) in providers.enumerated() {
            let types = provider.registeredTypeIdentifiers
            minisLogger.info("[Drop] provider[\(index)] types=\(types) suggestedName=\(provider.suggestedName ?? "nil")")

            // Determine if this provider represents a file (vs. inline text).
            let hasFileType = types.contains { id in
                guard let ut = UTType(id) else { return false }
                return ut.conforms(to: .fileURL) || ut.conforms(to: .image)
                    || ut.conforms(to: .movie) || ut.conforms(to: .pdf)
                    || (ut.conforms(to: .data) && !ut.conforms(to: .plainText))
            }
            let hasFileName = provider.suggestedName.map {
                !($0 as NSString).pathExtension.isEmpty
            } ?? false

            minisLogger.info("[Drop] provider[\(index)] hasFileType=\(hasFileType) hasFileName=\(hasFileName)")

            guard hasFileType || hasFileName else {
                minisLogger.info("[Drop] provider[\(index)] SKIPPED — no file type or filename")
                continue
            }

            // 1. File URL (most common on iPad — files, images, videos, documents)
            let hasFileURL = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            let canLoadImage = provider.canLoadObject(ofClass: UIImage.self)
            minisLogger.info("[Drop] provider[\(index)] hasFileURL=\(hasFileURL) canLoadImage=\(canLoadImage)")

            if hasFileURL {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, error in
                    if let error {
                        minisLogger.error("[Drop] provider[\(index)] loadItem fileURL error: \(error.localizedDescription)")
                        return
                    }
                    guard let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) else {
                        minisLogger.error("[Drop] provider[\(index)] loadItem fileURL failed to parse — item type: \(type(of: item))")
                        return
                    }
                    minisLogger.info("[Drop] provider[\(index)] fileURL loaded: \(url.path)")
                    DispatchQueue.main.async { vm.addFileAttachment(from: url) }
                }
                continue
            }
            // 2. Image not delivered as file URL (e.g. dragged from Photos)
            if canLoadImage {
                provider.loadObject(ofClass: UIImage.self) { item, error in
                    if let error {
                        minisLogger.error("[Drop] provider[\(index)] loadObject UIImage error: \(error.localizedDescription)")
                        return
                    }
                    guard let image = item as? UIImage else {
                        minisLogger.error("[Drop] provider[\(index)] loadObject UIImage returned nil")
                        return
                    }
                    minisLogger.info("[Drop] provider[\(index)] UIImage loaded: \(image.size)")
                    DispatchQueue.main.async { vm.addImageAttachment(image) }
                }
                continue
            }
            // 3. Any other file content — load via file representation
            if let contentType = types.first(where: { id in
                guard let ut = UTType(id) else { return false }
                return ut.conforms(to: .data)
            }) {
                minisLogger.info("[Drop] provider[\(index)] fallback loadFileRepresentation contentType=\(contentType)")
                provider.loadFileRepresentation(forTypeIdentifier: contentType) { url, error in
                    if let error {
                        minisLogger.error("[Drop] provider[\(index)] loadFileRepresentation error: \(error.localizedDescription)")
                        return
                    }
                    guard let url else {
                        minisLogger.error("[Drop] provider[\(index)] loadFileRepresentation returned nil URL")
                        return
                    }
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString.prefix(8) + "_" + url.lastPathComponent)
                    do {
                        try FileManager.default.copyItem(at: url, to: tmp)
                        minisLogger.info("[Drop] provider[\(index)] file copied to: \(tmp.path)")
                        DispatchQueue.main.async { vm.addFileAttachment(from: tmp) }
                    } catch {
                        minisLogger.error("[Drop] provider[\(index)] copyItem failed: \(error.localizedDescription)")
                    }
                }
                continue
            }
            minisLogger.info("[Drop] provider[\(index)] NO handler matched — dropped")
        }
    }

    /// 底部托盘：只剩表情宫格。加号已改走原生 sheet（[T-composer-oneshot]）。
    private var bottomDrawerSection: AnyView {
        if showStickerPanel {
            let panel = ChatStickerPanel(
                vm: vm,
                onClose: { closeComposerTray(focusKeyboard: true) },
                onSelectSticker: { sticker in
                    // [T-composer-sticker-direct] 点一下就直接发，面板留着
                    // 接着点下一张；关面板只走表情键 / onClose 那条路。
                    // 以前这里是挂预览卡 + 收面板 + 叫回键盘，21 秒里开了
                    // 四次面板，一张都没发出去。
                    vm.sendSticker(sticker)
                }
            )
            return AnyView(panel)
        } else {
            return AnyView(EmptyView())
        }
    }

    /// 发送意图：只有「发一条新的」和「排队」两种。编辑态两种都要先过截断确认，
    /// 确认后编辑一律走 send 的截断重跑语义，不会把改过的字当成新消息排队。
    enum SendIntent { case send, enqueue }

    /// [T-send-gate] 唯一的发送关口。以前截断确认只挂在编辑提交上，上滑、
    /// 排队、语音发送绕过它，编辑旧消息上滑就把编辑点之后整段无警告删掉。
    /// 现在所有发送入口都先落到这里：
    /// - 编辑旧消息且后面还有消息：先问一句，记下意图，确认后再执行；
    /// - 编辑最后一条（没有后续）：没有东西可截断，照旧直接发；
    /// - 不在编辑：按意图发或排队。
    /// 取消确认时这里什么都没动过：生成不停、编辑态不退、草稿还在。
    private func routeSend(_ intent: SendIntent) {
        if let idx = vm.editingMessageIndex, idx >= 0, idx < vm.messages.count,
           vm.messages.count - idx - 1 > 0 {
            editTruncateCount = vm.messages.count - idx - 1
            pendingSendIntent = intent
            showEditTruncateConfirm = true
            return
        }
        executeSend(intent)
    }

    /// 确认之后（或没有可截断内容时）真正执行。
    private func executeSend(_ intent: SendIntent) {
        if vm.editingMessageIndex != nil {
            // 编辑提交是「先停再发」：send() 自己会截断到编辑点重跑。
            if vm.isProcessing { vm.cancel() }
            commitSend()
            return
        }
        switch intent {
        case .send: commitSend()
        case .enqueue: commitEnqueue()
        }
    }

    /// 编辑态统一走发送，不排队：只有 send() 带截断+重跑语义。
    private func performSaveEdit() { routeSend(.send) }

    /// [T-voice-exit] 从语音模式回到文字输入。
    ///
    /// 顺序有讲究：先停录音（不然麦克风还开着、说话继续进转写），再卸掉语音层，
    /// 焦点等文字框重新挂载之后再给 —— 立刻 request focus 会打在还没挂载的
    /// 输入框上，键盘不弹。
    ///
    /// 转写**不清**：她刚说出来的字得留在输入框里，让她能接着改再发。转写
    /// 本来就在逐字镜像进 inputText（InlineVoiceInputView 的 onChange），所以
    /// 只要不清空，退出来时输入框里就是那些字。
    private func exitVoiceToKeyboard() {
        if speechManager.state == .recording {
            speechManager.stopRecording()
        }
        speechManager.recognizedText = ""
        lastRecognizedLength = 0
        if voiceVM.isEditingTranscript {
            voiceVM.endEditing(resume: false)
        }
        // [voice-tap-collapse 11-23] 退出语音的动画跟收起共用同一条曲线，
        // 同时把 composerCollapsed 明确置 false 钉住展开。
        //
        // 为什么必须置 false：isComposerCollapsed = composerCollapsed && !voiceInputActive。
        // voiceInputActive 变 false 那一刻，若 composerCollapsed 仍是 true
        // 就会立刻收成单行，可 0.12 秒后还要聚焦输入框、一聚焦又展开 ——
        // 收一下再展开就是"闪一下"。
        // 这里先钉成展开，真正的收起交给失焦后的 collapseComposerIfResting
        // （它带全套 guard：没字、没附件、不在编辑、不在生成）。
        withAnimation(Self.composerMorph) {
            voiceInputActive = false
            composerCollapsed = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard !voiceInputActive, !showStickerPanel else { return }
            inputFocused = true
        }
    }

    /// 打开底部托盘：唯一的入口。
    ///
    /// [T-tray-one-path] 以前开合散在八九处，各带各的弹簧（0.28 / 0.25 / 0.30 /
    /// 0.2 秒），还有两处根本不动画。同一个面板，从表情键关、从输入框关、从
    /// 消息列表关，速度和键盘衔接都不一样 —— 这就是「怎么关都别扭」。
    /// 现在全部走这里：时钟取键盘那一次的，高度当帧重新量，缩略图先喂前两行。
    private func openComposerTray() {
        guard !voiceInputActive, speechManager.state != .recording else { return }
        inputFocused = false
        reseedInputBarHeight()
        StickerStore.shared.prefetchThumbnails(StickerStore.shared.stickers, maxPixelSize: 216)
        withAnimation(keyboardAnim) { showStickerPanel = true }
    }

    private func closeComposerTray(focusKeyboard: Bool, animated: Bool = true) {
        reseedInputBarHeight()
        if animated {
            withAnimation(keyboardAnim) {
                showStickerPanel = false
            }
        } else {
            // [sticker-send-same-as-text 12-05] 发送/排队那一帧不收动画：
            // 抽屉 .move + 输入栏 attached 内边距 + 字形切换三套曲线同拍，
            // 键就会离开栏。发送时先把布局一把落定，后面跟正常发消息同路。
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                showStickerPanel = false
            }
        }
        guard focusKeyboard else { return }
        // [T-tray-focus-voice] 语音面板开着的时候，文字输入框根本没挂载：
        // 这时把 inputFocused 置真只是对着空气发一次请求，焦点不会回来，
        // 键盘也不会弹。语音态该回到的是语音面板自己的状态，不是文字焦点。
        guard !voiceInputActive, speechManager.state != .recording else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + keyboardAnimDuration) {
            inputFocused = true
        }
    }

    /// Double-tap: jump between the 50% cap and the default height. Anything
    /// short of the cap counts as "not expanded" and expands, so a partially
    /// dragged composer grows rather than collapsing unexpectedly.
    private func toggleComposerHeight() {
        let isExpanded = currentComposerHeight >= composerMaxHeight - 0.5
        withAnimation(.easeOut(duration: 0.2)) {
            persistComposerHeight(isExpanded ? Self.composerDefaultHeight : composerMaxHeight)
        }
    }

    /// Store a resolved composer height as a screen fraction. Collapsing to the
    /// default clears the preference entirely, so the composer returns to
    /// content-driven sizing rather than being pinned at the default.
    private func persistComposerHeight(_ height: CGFloat) {
        composerHeightFraction = height <= Self.composerDefaultHeight + 0.5
            ? 0
            : height / UIScreen.main.bounds.height
    }

    /// The composer's height right now, used as the drag's starting point.
    private var currentComposerHeight: CGFloat {
        composerHeightFraction > 0
            ? min(max(UIScreen.main.bounds.height * composerHeightFraction,
                      Self.composerDefaultHeight), composerMaxHeight)
            : Self.composerDefaultHeight
    }

    // MARK: - Input keyboard handlers (extracted to avoid inflating the
    // generic type of `inputBar` past what Swift can demangle at runtime).

    private func handleReturnKey() {
        if vm.showMentionMenu && vm.executeSelectedMention() { return }
        if vm.showSlashMenu && vm.executeSelectedSlashCommand() { return }
        // [T-edit-return] 编辑中的回车只干编辑的事:有字提交这条编辑,
        // 没字不动。以前它和普通草稿共用一套优先级,编辑时会掉进排队。
        // 生成中也一样走 performSaveEdit（先停再提交），别让 send() 的
        // !isProcessing 守卫把回车静默吃掉。
        if vm.editingMessageIndex != nil {
            if hasDraftContent { performSaveEdit() }
            return
        }
        if canEnqueue { performEnqueue() }
        else if canSend { performSend() }
        // [T-no-provider-mute] 有内容、没模型：回车也要给同一句提示。
        // 以前这里两条分支都假，回车就这么无声无息地什么也没发生。
        else if hasDraftContent { notifyNoUsableModel() }
    }

    private func handleArrowUp() -> Bool {
        if vm.showMentionMenu { vm.mentionMenuUp(); return true }
        guard vm.showSlashMenu else { return false }
        vm.slashMenuUp()
        return true
    }

    private func handleArrowDown() -> Bool {
        if vm.showMentionMenu { vm.mentionMenuDown(); return true }
        guard vm.showSlashMenu else { return false }
        vm.slashMenuDown()
        return true
    }

    private func handleTabKey() -> Bool {
        if vm.showMentionMenu { return vm.executeSelectedMention() }
        guard vm.showSlashMenu else { return false }
        vm.slashMenuAutocomplete()
        return true
    }

    private func handleCaretChange(_ caret: Int) {
        vm.inputCaret = caret
    }

    /// 加号那张原生小抽屉的内容。[T-composer-oneshot]
    /// 单独拎出来，不让 `body` 那条已经很长的手势/修饰链再长一截——
    /// 上一版把它内联在里面，编译器直接判「类型检查超时」。
    @ViewBuilder
    // MARK: - 输入栏(上游皮)· 11-10 重做

    /// [T-composer-rebuild 11-10] 两行骨架,照上游:输入框独占上排,键在下排。
    /// 她要的「输入栏 UI 做成上游那样一模一样」——尺寸、间距、圆角全按上游抄。
    private var composerRows: AnyView {
        // [liquid-collapsed 11-23] 收起态只占一行，照 HTML 的 .is-collapsed：
        // 999px 胶囊、7/8 内边距、占位行固定 36 高、四颗键。
        // 展开态还是原来的两行骨架。
        //
        // 分支包在 AnyView 里是必须的：composerRows 本来就是 AnyView，
        // 这是 589 自己就在用的护栏。换成 some View 会让类型名跟着分支
        // 一起长，2026-11-23 那次启动崩溃就是这么来的。
        // 有附件或正在编辑时不收：那两块内容长在 composerRows 外面，
        // 收起态只画一行的话，上面会剩一堆附件/编辑条飘着，
        // 下面是颗单行胶囊——看着像两块东西。宁可展开。
        // [voice-tap-collapse 11-23] 语音态绝不收成单行。
        //
        // voiceInputActive 存在 VoiceModePreference 单例里，跨会话保留；
        // 切个会话回来 AIChatView 重建、composerCollapsed 回到初值 true，
        // 要是这里不挡住，语音面板又被藏起来 —— 症状和"点语音键没反应"
        // 一模一样。判定收敛进 isComposerCollapsed，外观和渲染读同一个值。
        //
        // 注意这里**不能**加 !vm.isProcessing：生成中靠下面
        // collapseComposerIfResting 的 guard 从源头拦住，不在这里兜底。
        // 两条路都拦会让 composerCollapsed 停在 true 而实际渲染两行，
        // 收起态的圆角/内边距就全错位了 —— 状态和显示必须一致。
        // [composer-one-line 12-15 醒醒] 没使用输入栏时一行，输入文字/使用时
        // 两行。两行骨架（输入框独占上排、键在下排）原样保留，只在空闲时把
        // 键行和占位合成一行。
        //
        // 切换不许按键跳动：单行和两行的键行用同一套内边距（水平 12、底部
        // 10 / 顶部 10），输入栏贴底生长，所以 [+][表情][主键] 的屏幕位置一格都不动，
        // 只有中间那行占位/文字让出上方一条给输入框。
        if isComposerIdle {
            return AnyView(idleComposerRow)
        }
        let rows = VStack(spacing: 5) {
            inputFieldOrWaveform
            // [voice-inline 11-23] 语音态整条换掉下排键行，上排不动。
            // 两条工具栏都是 36 高，所以输入栏总高度不变 —— 这是气泡
            // 不再被弹的关键（见 dictationToolbar 的注释）。
            if voiceInputActive {
                dictationToolbar
            } else {
                inputBottomRow
            }
        }
        return AnyView(rows)
    }

    /// [composer-one-line 12-15 醒醒] 空闲：一行 `[+][占位/思考小点][表情][主键]`。
    ///
    /// 判定只看「用没用输入栏」：没焦点、没字、没附件、没贴纸、没在编辑、
    /// 没开语音、托盘关着。生成中也是空闲（她在看，不占栏），中间显示
    /// 三个轮流亮的小点，生成结束恢复占位人设名。
    private var isComposerIdle: Bool {
        !inputFocused
            && !hasComposerText
            && vm.attachments.isEmpty
            && vm.loadingVideoCount == 0
            && !(vm.pendingSticker != nil && !hidePendingStickerRow)
            && vm.editingMessageIndex == nil
            && !voiceInputActive
            && !showStickerPanel
            && speechManager.state != .recording
    }

    /// 输入栏占位文案：单行两行共用这一句、同一字号、同一颜色。
    /// 人设名为空时两边都用「发消息…」，不许出现英文或双空格。
    private var composerPlaceholder: String {
        let name = soulName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? AppLocalized("发消息…") : AppLocalized("发消息给 \(name)…")
    }

    /// 托盘打开时 ComposerChrome 的外左右/底部留白收成 0；内层补回同样的量，
    /// 键在屏幕上原地不动（不往外跳 12、不往下掉）。
    private var composerKeyRowHorizontalPadding: CGFloat { showStickerPanel ? 24 : 12 }
    private var composerKeyRowBottomPadding: CGFloat { showStickerPanel ? 18 : 10 }
    /// 托盘打开时外层左右留白收成 0；文字/头部内容补回 12，别横移。
    private var composerAttachedCompensation: CGFloat { showStickerPanel ? 12 : 0 }

    /// 输入栏小键的点击区：高 44；横向只吃到自己那一半间距（3.5），
    /// 相邻键在边界正好接上、谁也不覆盖谁。视觉 35 和间距 7 都不动。
    private enum ComposerKeyEdge {
        case leading, middle, trailing
    }

    private func composerKeyHitShape(_ edge: ComposerKeyEdge) -> ComposerHitShape {
        let lead: CGFloat
        let trail: CGFloat
        switch edge {
        case .leading: lead = -4.5; trail = -3.5
        case .middle: lead = -3.5; trail = -3.5
        case .trailing: lead = -3.5; trail = -4.5
        }
        return ComposerHitShape(top: 4.5, leading: -lead,
                                bottom: 4.5, trailing: -trail)
    }

    private var idleComposerRow: some View {
        HStack(spacing: 7) {
            plusKey
            Button {
                // 点占位区 = 展开两行并聚焦，跟点整条胶囊一样。
                inputFocused = true
            } label: {
                // 占位字不塞进中间按钮的宽高逻辑：左边一个键、右边两个键，
                // 塞在按钮里整组会往左偏。思考小点走整行居中的 overlay。
                HStack(spacing: 6) {
                    Text(composerPlaceholder)
                        .font(ChatFont.font(15))
                        .foregroundStyle(ChatColors.tertiaryText)
                        .lineLimit(1)
                        .opacity(showsComposerThinkingDots ? 0 : 1)
                        .accessibilityHidden(showsComposerThinkingDots)
                    Spacer(minLength: 0)
                }
                .frame(height: 35)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // 只藏占位文字，按钮本身保留无障碍焦点（生成中读屏还能点进
            // 输入区）；此时用「输入框」当标签，不和上方「Thinking…」抢读。
            .accessibilityLabel(Text(showsComposerThinkingDots
                ? AppLocalized("输入框")
                : composerPlaceholder))
            stickerKey
            sendPauseKey
        }
        .padding(.horizontal, composerKeyRowHorizontalPadding)
        // 10 + 35 + 10 = 55：键落在胶囊正中间（以前只有底部 10，键中心
        // 比胶囊中心高 5pt）。底边距和两行态一样是 10，切两行时键不跳。
        .padding(.top, 10)
        .padding(.bottom, composerKeyRowBottomPadding)
        // 三个小点挂在整行上居中，不吃点击（点哪儿都能聚焦）。
        .overlay(alignment: .center) {
            if showsComposerThinkingDots {
                ComposerThinkingDots()
                    .allowsHitTesting(false)
            }
        }
    }

    /// [liquid-collapsed 11-23] 收起态那一行：`[+][占位][猫头][主键]`。
    ///
    /// 照 HTML 实测抄（不是估的）：
    ///   - 卡片 999px 胶囊，内边距 7 上下 / 8 左右 → 总高约 50.7
    ///   - 占位行固定 36pt 高
    ///   - **没有模型胶囊**（HTML 收起态只有四颗键）
    ///   - 主键空输入时是语音波形，点了进语音面板
    ///
    /// 占位文案用她的人设名，不用 HTML 那句「或长按说话」——她定的。
    // [fixed-key 12-06 醒醒] 收起态整行连同它那颗副键一起删了：输入栏永远两行，
    // 主键只有一颗，钉在底排右端。上游没有第二个位置。

    /// 输入框里有没有非空白文字。收起/展开、主键图标都看它。
    private var hasComposerText: Bool {
        !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 下排键。上游那排是 [+ 退出编辑 话筒 发送];我们要的是 [+ 表情 …… 发送/暂停]。
    /// 话筒、语音转文字全搬进加号抽屉([T-composer-nomic]),这是她点的名。
    private var inputBottomRow: some View {
        // [voice-inline 11-23] 顺序照 HTML 的 .toolbar-normal 抄：
        //   [+][模型胶囊][弹性空白][语音][猫头][主键]
        // 原来猫头排在加号后面，她会看到猫头"跑到另一边"——
        // 因为它和发送键之间隔了模型胶囊和一段 Spacer。
        // HTML 里猫头永远贴着主键，中间只隔一个 gap（7）。
        // [voice-key-restore 11-24] 语音键插在猫头左侧，仍保持"猫头贴主键"。
        HStack(spacing: 7) {
            plusKey
            modelPill
            Spacer(minLength: 0)
            // [one-key 11-24 醒醒] 不要单独那颗语音键了。
            // 她原话：「三个按钮不好看，没输入文字的时候发送键是语音状态，
            // 点一下就语音，输入文字自动变成发送按钮。」
            //
            // 所以右侧只留 [猫头][主键] 两颗，语音与发送合并到主键里，
            // 由 sendPauseKey 自己按状态换字形——跟收起态同一套四态。
            // 刚加的 voiceQuickKey 一并撤掉，不留在代码里当死码。
            stickerKey
            sendPauseKey
        }
        .padding(.horizontal, composerKeyRowHorizontalPadding)
        .padding(.bottom, composerKeyRowBottomPadding)
    }

    // MARK: - [voice-inline 11-23] 内联听写条

    /// 照 HTML 的 `.toolbar-dictation`：`[×][声波][■][↑]`，36 高。
    ///
    /// 为什么必须内联、不能留大面板：
    ///   1. 大面板（状态行 + 72 麦克风 + 模型胶囊）约 212pt，收起态 59pt，
    ///      差 153pt。`CollectionViewMessageListV3` 的 `baseBottomInset`
    ///      直接吃这个高度，一变就重设 contentInset 并重新 pin 到底，
    ///      最后一条气泡跟着上下弹 —— 她说的"被弹来弹去"。
    ///   2. 语音态原来上下叠着**两个模型**：`InlineVoiceInputView.modelChip`
    ///      是 ASR 模型，`inputBottomRow.modelPill` 是对话模型。
    /// HTML 让常态和听写两条工具栏同高、整条替换，两个问题一起消失。
    private var dictationToolbar: some View {
        HStack(spacing: 7) {
            composerRoundKey("xmark", hitEdge: .leading) {
                VoiceLog.log("dictation cancel")
                cancelDictation()
            }
            .accessibilityLabel(Text("取消听写"))

            DictationWave(levels: speechManager.audioLevels)
                .frame(maxWidth: .infinity)

            // [纠错入口 12-18] 手动 AI 纠错键：旧 InlineVoiceInputView 不再
            // 出场后它跟着没了，补回听写条——有转写内容才出现，点了才跑，
            // 不自动纠。文案/同意弹窗沿用旧面板那套 key。
            if !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                dictationCorrectionKey
            }

            composerRoundKey("stop.fill", hitEdge: .middle) {
                VoiceLog.log("dictation stop → transcribe")
                stopDictationAndTranscribe(send: false)
            }
            .accessibilityLabel(Text("停止并转文字"))

            // [voice-inline 11-23] 听写条自己一颗发送键，不复用 sendPauseKey。
            //
            // sendPauseKey 的状态机很重（箭头/暂停/关闭/空闲 四态 + 生成中
            // 入队分支 + .disabled 门），而听写条这里只有一件事：把已经说出来的
            // 字发出去。复用会带进一堆和听写无关的分支，而且语音态下
            // hasText 常为假 → .disabled 会把这颗键变灰点不动。
            dictationSendKey
        }
        // 和正常键行同一套留白：进语音时键不往外跳 12、不往下掉；
        // 高度由 35 的键自己撑开，不再写死 36（那会让整栏缩 9pt）。
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .alert(AppLocalized("Improve voice corrections?",
                            comment: "One-time prompt: enable correction data collection"),
               isPresented: $showDictationCorrectionConsent) {
            Button(AppLocalized("Enable", comment: "Enable correction data collection")) {
                VoiceCorrectionCollectionConsent.shared.isEnabled = true
                VoiceCorrectionCollectionConsent.shared.hasPrompted = true
                runDictationCorrection()
            }
            Button(AppLocalized("Not Now", comment: "Decline correction data collection"),
                   role: .cancel) {
                VoiceCorrectionCollectionConsent.shared.hasPrompted = true
                runDictationCorrection()
            }
        } message: {
            Text("嘟嘟 can store your transcript fixes (original → corrected pairs) and accepted AI corrections in a local on-device database to make future voice corrections smarter. Nothing is uploaded. You can change this or clear the data anytime in Settings → Permissions.",
                 comment: "One-time prompt body: correction data collection")
        }
    }

    /// 听写条上的手动 AI 纠错键：和取消/停止/发送同一颗 35 圆，
    /// 纠错中显示转圈。不自动跑，点一下才纠。
    private var dictationCorrectionKey: some View {
        Button {
            if !VoiceCorrectionCollectionConsent.shared.hasPrompted {
                showDictationCorrectionConsent = true
            } else {
                runDictationCorrection()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(ChatColors.inputIconBg)
                    .overlay(Circle().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))
                if dictationCorrecting {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(ChatColors.secondaryText)
                }
            }
            .frame(width: 35, height: 35)
            .contentShape(composerKeyHitShape(.middle))
        }
        .buttonStyle(MorphPressStyle())
        .contentShape(composerKeyHitShape(.middle))
        .disabled(dictationCorrecting)
        .accessibilityLabel(Text("Correct transcript with AI",
                                 comment: "Voice manual-correction button"))
    }

    /// 对现在输入框里的转写跑一次手动 AI 纠错（用户点了才跑）。
    private func runDictationCorrection() {
        let original = vm.inputText
        let trimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !dictationCorrecting else { return }
        dictationCorrecting = true
        let localeKey = PhoneticNormalizerRegistry.normalizedLocaleKey(speechManager.locale.identifier)
        let context = voiceCorrectionContext(from: vm.messages)
        VoiceLog.log("[VoiceCorrection] manual correction requested transcript=\"\(trimmed.prefix(40))\" len=\(trimmed.count)")
        Task { @MainActor in
            let suggestion = await VoiceCorrectionEngine.shared.correct(
                transcript: original,
                locale: localeKey,
                context: context,
                trigger: "manual")
            dictationCorrecting = false
            // 期间她改了字（又说了、打字、发了）就丢掉结果，别盖回去。
            guard vm.inputText == original else {
                VoiceLog.log("[VoiceCorrection] manual result discarded — transcript changed during run")
                return
            }
            if suggestion.hasChange {
                VoiceLog.log("[VoiceCorrection] manual applied: \(suggestion.diffSummary)")
                withAnimation(.easeInOut(duration: 0.2)) {
                    vm.inputText = suggestion.corrected
                }
                Task.detached(priority: .utility) {
                    await VoiceCorrectionRecorder.shared.recordSuggestionAccepted(
                        original: suggestion.original,
                        corrected: suggestion.corrected,
                        summary: suggestion.diffSummary)
                }
            } else {
                let reason = suggestion.rejectedReason ?? "none"
                VoiceLog.log("[VoiceCorrection] manual: no change (reason=\(reason))")
                if reason == "llm_timeout" || reason.hasPrefix("llm_error") {
                    MinisToast.show(AppLocalized("Correction failed, original kept",
                                                 comment: "Voice: AI correction call failed (timeout/error); transcript left unchanged"),
                                    systemImage: "exclamationmark.triangle.fill")
                } else {
                    MinisToast.show(AppLocalized("No corrections needed",
                                                 comment: "Voice: AI found nothing to fix"),
                                    systemImage: "sparkles")
                }
            }
        }
    }

    /// [voice-inline 11-23] 听写条的发送键：深底浅箭头，和 HTML
    /// `.primary-action-btn.is-send` 一致。
    ///
    /// 不用 .disabled：空的时候也不该灰扑扑的（她要的就是"白底黑箭头"那种
    /// 干净对比），点下去由 action 自己 guard，没内容就什么都不做。
    private var dictationSendKey: some View {
        Button {
            guard !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || vm.attachments.contains(where: { $0.loadState == .ready }) else { return }
            VoiceLog.log("dictation send")
            stopDictationAndTranscribe(send: true)
        } label: {
            Image(systemName: "arrow.up")
                .font(ChatFont.font(17, weight: .semibold))
                .foregroundStyle(CSSThemeVariables.bg(scope: ThemeColorLayer.chat))
                .frame(width: 35, height: 35)
                .background(Circle().fill(CSSThemeVariables.textMain(scope: ThemeColorLayer.chat)))
                .contentShape(composerKeyHitShape(.trailing))
        }
        .buttonStyle(PrimaryPressStyle())
        .contentShape(composerKeyHitShape(.trailing))
        .accessibilityLabel(Text("转文字并发送"))
    }

    /// 取消听写：停录音、清转写、回键盘。
    private func cancelDictation() {
        if speechManager.state == .recording {
            speechManager.stopRecording()
        }
        speechManager.recognizedText = ""
        lastRecognizedLength = 0
        if voiceVM.isEditingTranscript {
            voiceVM.endEditing(resume: false)
        }
        voiceVM.reset(clearTranscript: true)
        withAnimation(Self.composerMorph) { voiceInputActive = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard !voiceInputActive, !showStickerPanel else { return }
            inputFocused = true
        }
    }

    /// 停止听写，把转写落进输入框；`send` 为真时直接发。
    ///
    /// 和 `exitVoiceToKeyboard` 的区别：那个是"回去打字"（保留转写并聚焦），
    /// 这个是"这句说完了"——停录音、收掉听写条、必要时直接发。
    ///
    /// **不要在这里再把 `recognizedText` 并进 `vm.inputText`**：
    /// `speechManager.$recognizedText` 那条 onReceive 已经在逐字增量追加了，
    /// 这里再并一次就是重复一整句。
    private func stopDictationAndTranscribe(send: Bool) {
        if speechManager.state == .recording {
            speechManager.stopRecording()
        }
        if !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            vm.voiceUsedInComposition = true
        }
        speechManager.recognizedText = ""
        lastRecognizedLength = 0
        if voiceVM.isEditingTranscript {
            voiceVM.endEditing(resume: false)
        }
        voiceVM.reset(clearTranscript: true)
        withAnimation(Self.composerMorph) {
            voiceInputActive = false
            composerCollapsed = false
        }
        guard send else { return }
        // 发送要等状态落定：voiceInputActive 刚翻转，输入框还没回来。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard hasDraftContent else { return }
            if vm.isProcessing { performEnqueue() } else { performSend() }
        }
    }

    /// 35 的圆、18 的字形。
    /// [T-composer-rebuild 11-10] 配色走主题变量(CSSThemeVariables / ChatColors),
    /// 不写死色值,换皮肤时它跟着走。
    private func composerRoundKey(_ symbol: String, active: Bool = false,
                                  hitEdge: ComposerKeyEdge = .middle,
                                  action: @escaping () -> Void) -> some View {
        // 按边挑点击区：左键吃左半格间距，右键吃右半格，中间键两边各半格。
        let hitShape: ComposerHitShape
        switch hitEdge {
        case .leading: hitShape = composerKeyHitShape(.leading)
        case .middle: hitShape = composerKeyHitShape(.middle)
        case .trailing: hitShape = composerKeyHitShape(.trailing)
        }
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                // [input-bar-liquid-glass] Active key reads in the theme
                // accent (HTML .cat-sticker-btn.is-active), not primary text.
                // Only the sticker key ever passes active=true.
                .foregroundStyle(active ? ChatColors.accent : ChatColors.secondaryText)
                // [liquid-cat 11-23] 34 -> 35，照 HTML .tool-icon-btn 的
                // width/height: 35px。四颗键（加号/猫头/主键）原来都小 1pt。
                .frame(width: 35, height: 35)
                .background(ChatColors.inputIconBg)
                .clipShape(Circle())
                .overlay(Circle().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))
                // 视觉 35，点击区 44 高；横向不越界抢邻居。
                .contentShape(hitShape)
        }
        // [input-bar-liquid-glass] Press scale on the round keys (HTML
        // .tool-icon-btn:active), reusing the send key's press style.
        .buttonStyle(MorphPressStyle())
        .contentShape(hitShape)
    }

    /// 图片版圆键：和 composerRoundKey 同一套外壳（35 的键位、主题底、描边），
    /// 里面那张主题包图内缩到 26，和默认表情猫字形同一光学尺寸。
    private func composerRoundImage(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            // 主题包图片内缩到 26，和默认表情猫字形同一光学尺寸；
            // 35 的键位和圆底不动，换主题包不再突然大一圈。
            Image(name)
                .resizable()
                .scaledToFit()
                .frame(width: 26, height: 26)
                .frame(width: 35, height: 35)
                .background(ChatColors.inputIconBg)
                .clipShape(Circle())
                .overlay(Circle().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))
                .contentShape(composerKeyHitShape(.middle))
        }
        // [input-bar-liquid-glass] Same press scale as the symbol keys.
        .buttonStyle(MorphPressStyle())
        .contentShape(composerKeyHitShape(.middle))
    }

    /// 加号:开小抽屉卡片(照片/文件/表情包/语音输入/记忆/技能/连接器…)。
    /// 功能一个不少,搬的是原来那颗加号键的整套动作,只是外壳换成上游的圆。
    private var plusKey: some View {
        composerRoundKey("plus", hitEdge: .leading) {
            // 键盘和抽屉不同时站着,否则卡片会被顶上去。
            if inputFocused { inputFocused = false }
            if showStickerPanel { closeComposerTray(focusKeyboard: false) }
            showPlusSheet = true
        }
        .accessibilityLabel(Text(AppLocalized("更多")))
    }

    /// 表情包键:吸出托盘,托盘里是她自己的表情包。卡片选了金色按键就
    /// 显示皇冠猫那张图,没选就走原来的系统符号(默认干净界面)。
    private var stickerKey: some View {
        Group {
            if let icon = appearanceStudio.currentThemePack().composerEmojiImage {
                composerRoundImage(icon) { toggleStickerTray() }
            } else {
                // [liquid-cat 11-23] 换成 HTML 那个猫头 SVG，不再用系统笑脸。
                // 背景透明、不换色——HTML 的 .cat-sticker-btn 就是这样，
                // 只有按下才缩 + 逆时针转 8°（--spring-bouncy）。
                //
                // 字形 26：23 时实际墨迹只有约 16×18，比旁边 35 的圆键小一圈。
                CatStickerKey(action: toggleStickerTray, glyphSize: 26)
            }
        }
        .accessibilityLabel(Text(showStickerPanel ? AppLocalized("收起表情") : AppLocalized("表情包")))
    }

    /// 表情键的动作:开/关托盘。抽出来是免得图片/符号两支各写一遍。
    private func toggleStickerTray() {
        if showStickerPanel { closeComposerTray(focusKeyboard: true) }
        else { openComposerTray() }
    }

    /// [input-bar-liquid-glass] 当前生效的模型名:会话绑定的入口优先,
    /// 否则回落到已选模型。入口解析带缓存(键含配置版本号),模型一换
    /// 缓存即失效;selectedModel 是 @Published,换模型会重绘这里。
    private var currentModelName: String {
        vm.resolveCurrentEntry()?.model.displayName ?? vm.selectedModel.displayName
    }

    /// [input-bar-liquid-glass] 模型胶囊:当前模型名 + 思考档位标签,
    /// 复刻 HTML .model-pill-btn。名字点开模型选择,档位标签点开思考强度 —
    /// 同一张表,和加号抽屉里那两项开的是同一个 sheet
    /// (PlusPanelItemType.sparkles / .thinking)。外壳复用圆键那套
    /// (35 高、主题底、0.5 描边);名字超长就截断,不撑宽整条栏。
    private var modelPill: some View {
        HStack(spacing: 6) {
            Button {
                showModelPicker = true
            } label: {
                Text(currentModelName)
                    .font(ChatFont.font(12.5, weight: .medium))
                    .foregroundStyle(ChatColors.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .buttonStyle(.plain)
            // 44 高点击区：向上/下各探 14，向左吃掉胶囊左留白、向右吃到
            // 6pt 间隔的一半；跟右边档位键在间隔中线接上，不互相覆盖。
            .contentShape(ComposerHitShape(top: 14, leading: 11, bottom: 14, trailing: 3))
            .accessibilityLabel(Text(AppLocalized("切换模型")))
            if let level = thinkingLevelDisplayName {
                Button {
                    showThinkingLevelSheet = true
                } label: {
                    Text(level)
                        .font(ChatFont.font(10.5, weight: .semibold))
                        .foregroundStyle(ChatColors.secondaryText)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 1.5)
                        .background(ChatColors.inputIconBg)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                // 同上：44 高；左边让 3（间隔中线），右边吃胶囊右留白。
                .contentShape(ComposerHitShape(top: 14, leading: 3, bottom: 14, trailing: 10))
                .accessibilityLabel(Text(AppLocalized("思考强度")))
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, 10)
        // 35：跟加号/表情/主键的圆同高，一排键的上沿和下沿齐平。
        .frame(height: 35)
        .frame(maxWidth: 192)
        .background(ChatColors.inputIconBg)
        .clipShape(Capsule())
        .overlay(Capsule().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))
    }

    /// 主键的实心圆：35 明着画，里面放 15–17 的字形。
    /// 四态（发送/暂停/关闭/空闲灰）直径都一样，不再靠符号字号猜大小。
    private func composerFilledCircle(_ fill: Color, glyph: String, glyphSize: CGFloat) -> some View {
        ZStack {
            Circle().fill(fill)
            Image(systemName: glyph)
                .font(.system(size: glyphSize, weight: .semibold))
                .foregroundStyle(CSSThemeVariables.bg(scope: ThemeColorLayer.chat))
        }
        .frame(width: 35, height: 35)
    }

    /// 发送 / 暂停:同一颗键,按状态换字形,不占两个位置(她要的「一颗键切换」)。
    ///   · 生成中 → 有内容排队(同回车),没内容才暂停(点下去停整队,见 AIChatViewModel.cancel()) [S23]
    ///   · 编辑中 → 有字提交 / 没字退出编辑
    ///   · 有字   → 箭头发送(排得上队就排队)
    ///   · 空输入 → 灰箭头,看得见点不动;语音入口在加号抽屉里
    ///
    /// [T-key-no-detach] 字形不增删视图,几个字形同时挂着只切透明度:
    /// 增删视图会让黑圆那层在键盘动画期间重新挂载,表现层停在旧坐标,
    /// 看着就是「黑圆片飞出去又落回来」。
    private var sendPauseKey: some View {
        let editing = vm.editingMessageIndex != nil
        let generating = vm.isProcessing
        let hasText = hasDraftText
        // [sticker-send 12-03] 挂了贴纸也算「有东西可发」，主键变发送箭头，
        // 不再显示成语音。纯贴纸也能直接发。
        let hasBody = hasText || vm.pendingSticker != nil
        let showArrow = (hasBody && !generating) || (generating && canEnqueue)
        let showPause = generating && !canEnqueue
        let showClose = editing && !hasText && !generating
        // [one-key 11-24 醒醒] 原来的 showIdle（空输入时那颗 45% 灰箭头，
        // 而且 disabled 点不动）换成语音态：空输入时这颗键就是语音入口，
        // 点一下进语音，有字自动变发送。她要的「一颗键」就是这条。
        //
        // 编辑中且没字时仍然是关闭（showClose），不进语音——那时她正在改
        // 一条已发消息，点进语音会把编辑态丢掉。
        // [voice-removed 12-05] 主键只留发送/暂停，跟上游对齐：空输入是一颗
        // 45% 灰箭头，看得见点不动。语音不再从这颗键进（加号抽屉里还有）。
        let showIdle = !editing && !hasBody && !generating

        // 卡片选的四张图。没选就是 nil,四颗键全走系统符号(默认干净界面)。
        let sendIcon = appearanceStudio.currentThemePack().composerSendImage
        let pauseIcon = appearanceStudio.currentThemePack().composerPauseImage

        return Button {
            if generating {
                // [S23] While generating, a tap with something in the composer
                // queues it (same as Return) instead of stopping the turn;
                // the Stop affordance is the tap on an empty composer. (The
                // canEnqueue gate is text-or-ready-attachment, matching
                // handleReturnKey — an attachments-only composer queues too.)
                //
                // [pause-loading 12-03] 图片还在加载时 canEnqueue 为假，主键
                // 显示的是暂停；以前点下去直接 cancel，把整轮杀掉。她刚选了
                // 图，想的是发出去不是停——和回车一样只提示，不杀轮。
                if vm.hasLoadingAttachments {
                    notifyNoUsableModel()
                    return
                }
                if canEnqueue {
                    performEnqueue()
                } else {
                    vm.cancel()
                }
                return
            }
            if editing {
                if hasText { performSaveEdit() } else { vm.cancelEdit() }
            } else if hasBody && canEnqueue {
                performEnqueue()
            } else if hasBody && canSend {
                performSend()
            } else if hasBody {
                notifyNoUsableModel()
            }
        } label: {
            // 四态都是同一个 35 的实心圆：底和字形分开画。
            // 以前拿 34 号系统符号冒充圆——直径不准，实心又显得比旁边大。
            // 卡片选了图就沿用图片支路，仍是 35，换主题包不会突然大一圈。
            Group {
                if showPause, let pauseIcon {
                    Image(pauseIcon)
                        .resizable().scaledToFill()
                        .frame(width: 35, height: 35).clipShape(Circle())
                } else if showArrow, let sendIcon {
                    Image(sendIcon)
                        .resizable().scaledToFill()
                        .frame(width: 35, height: 35).clipShape(Circle())
                } else if showPause {
                    composerFilledCircle(ChatColors.destructive, glyph: "stop.fill", glyphSize: 15)
                } else if showClose {
                    composerFilledCircle(ChatColors.secondaryText, glyph: "xmark", glyphSize: 15)
                } else {
                    composerFilledCircle(showIdle ? ChatColors.sendButtonDisabled : ChatColors.sendButton,
                                         glyph: "arrow.up", glyphSize: 17)
                }
            }
            .frame(width: 35, height: 35)
            .contentShape(composerKeyHitShape(.trailing))
        }
        .buttonStyle(InstantPressStyle())
        .contentShape(composerKeyHitShape(.trailing))
        // [voice-removed 12-05] 空输入整颗键点不动（跟上游的灰箭头一致）。
        .disabled(!generating && !editing && !hasBody)
        .accessibilityLabel(Text(generating
            ? (canEnqueue ? AppLocalized("发送") : AppLocalized("停止生成"))
            : (editing ? (hasText ? AppLocalized("提交编辑") : AppLocalized("退出编辑"))
                       : AppLocalized("发送"))))
    }

    /// [Edit Header] 编辑模式提示栏（贴在输入框右上方，AnyView-erased 不增加泛型深度，不挤占单行输入条宽度）
    private var editingModeHeader: AnyView {
        let view = HStack {
            HStack(spacing: 4) {
                Image(systemName: "pencil.line")
                    .font(ChatFont.font(11, weight: .semibold))
                Text("正在编辑已有消息")
                    .font(ChatFont.font(11, weight: .medium))
            }
            .foregroundStyle(CSSThemeVariables.accent())
            Spacer()
            editExitButton
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 2)
        // [T-regen-truncate-confirm] 编辑提交前的截断确认挂在编辑提示条上：
        // 它只在编辑时挂载，且不往主 body 的巨型修饰链再加一层 .alert
        // （编译器会在主链上 type-check 超时）。
        .alert("提交编辑并发送？", isPresented: $showEditTruncateConfirm) {
            Button("删除并发送", role: .destructive) { executeSend(pendingSendIntent) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这条消息之后的 \(editTruncateCount) 条消息会被删除，无法撤销。")
        }
        return AnyView(view)
    }

    /// "Exit Edit Mode" capsule shown while editing a past message.
    private var editExitButton: some View {
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            vm.cancelEdit()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "xmark")
                    .font(ChatFont.font(10, weight: .bold))
                Text("退出编辑")
                    .font(ChatFont.font(11, weight: .medium))
            }
            .foregroundStyle(CSSThemeVariables.textDim())
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(CSSThemeVariables.optionBg())
            .clipShape(Capsule())
            .overlay(
                Capsule().strokeBorder(CSSThemeVariables.optionBorder(), lineWidth: 1.0)
            )
            // 视觉和右边距不动，只把点击区撑到 44 高左右。
            .contentShape(ComposerHitShape(top: 10, leading: 6, bottom: 10, trailing: 6))
        }
        .contentShape(ComposerHitShape(top: 10, leading: 6, bottom: 10, trailing: 6))
    }

    /// Speech language badge, mounted on the recording waveform.
    ///
    /// [K-5] This button existed but nothing ever mounted it, and
    /// `showLanguagePicker` had no sheet attached — so the language was
    /// effectively unchangeable. A `Menu` rather than a sheet on purpose:
    /// AIChatView already carries 39 presentation modifiers, and a menu needs
    /// none, so this adds no presentation pressure to an 8400-line body.
    ///
    /// [K-5b] Two things were wrong with the first cut, both fixed here.
    ///
    /// 1. It listed `speechManager.availableLocales` — a SECOND language list
    ///    (own order, own labels) next to `VoiceLanguages.options`, which is
    ///    what the inline voice panel's globe menu uses. Same underlying
    ///    recognizer locales, different presentation, so the two entry points
    ///    disagreed. Both now read `VoiceLanguages.options`.
    // [voice-inline 11-23] `languageBadgeButton` 删掉了。
    // 它只挂在旧的 speechManager 录音分支里，那个分支已经整块下掉
    // （声波统一由下排的 dictationToolbar 出，转写统一进 inputText）。
    // 留着就是一段永远不会被调用的死代码，还带着 VoiceLanguages 的依赖。
    // 识别语言将来要做，进设置页，不放输入栏。

    /// Either the multi-line text field or the audio waveform, depending on
    /// whether speech recording is active. Returning `AnyView` erases the
    /// nested `PastableTextView` generic so SwiftUI's runtime type metadata
    /// decoder doesn't recurse past its stack limit (see crash 2026-04-17
    /// where `AIChatView.inputBar.getter` blew the stack via
    /// `__swift_instantiateConcreteTypeFromMangledNameV2`).
    private var inputFieldOrWaveform: AnyView {
        // 没有头部内容时文字上方留 16 呼吸量；挂了附件/贴纸/编辑条时
        // 收到 7，别让头和文字之间堆成一块。以前附件是 11、编辑条另算，
        // 第一张附件一挂文字就上移 5——现在所有头部状态走同一个值。
        let topPadding: CGFloat = hasComposerHeaderContent ? 7 : 16
        // [voice-inline 11-23] 语音态**不动上排**，只把下排换成听写条。
        //
        // 原来语音态是整个把上排替换成 InlineVoiceInputView 那块大面板
        // （状态行 + 72 麦克风 + 模型胶囊，约 212pt），收起态 59pt，差 153pt。
        // `CollectionViewMessageListV3` 的 baseBottomInset 直接吃这个高度，
        // 一变就重设 contentInset 并重新 pin 到底，最后一条气泡跟着上下弹。
        //
        // 现在上排还是同一个文字框（转写实时镜像进 vm.inputText，
        // 她能看到话一个字一个字长出来），下排还是 36 高，
        // 所以 inputBarHeight 基本不动，气泡不被弹。
        // 两个模型叠一屏的问题也一起没了 —— InlineVoiceInputView 不再出场。
        //
        // [voice-inline 11-23] 这里原来的 `if speechManager.state == .recording`
        // 分支整块删掉了。它画的是「语言键 + 五根声波 + 转写滚动区」，
        // 而这套东西现在已经在下排的 dictationToolbar 里（声波），
        // 转写本身又一直镜像进 inputText、由下面这个文字框显示。
        // 两处同时在 = 截图里那一屏两条声波。
        //
        // 语言切换按键也一并下线：她确认听写条只留四件，语言去设置里设。
        let field = PastableTextView(
            text: inputTextBinding,
            isFocused: $inputFocused,
            hasSelection: $inputHasSelection,
            isScrollable: $inputIsScrollable,
            isAtScrollBottom: $inputAtScrollBottom,
            // 和单行占位同一个人、同一句（人设名为空时两边都是「发消息…」），
            // 展开时占位不换句、不换字号、不换色。
            placeholder: composerPlaceholder,
            // 思考小点占着槽位时藏掉占位字，两个不许叠。
            hidePlaceholder: showsComposerThinkingDots,
            onPasteImage: { image in vm.addImageAttachment(image) },
            onPasteFile: { url in vm.addFileAttachment(from: url) },
            onReturnKey: handleReturnKey,
            onArrowUp: handleArrowUp,
            onArrowDown: handleArrowDown,
            onTab: handleTabKey,
            onCaretChange: handleCaretChange,
            onSelectionReplace: { before, after in
                // [T-text-input-correction-source] Feed composer select-and-
                // replace edits into the SAME correction learner as voice
                // transcript fixes, tagged source=text_input. Fire-and-forget
                // off the keystroke path (design §12.2). The recorder applies
                // the phonetic-admission + consent gate, so a plain reword is
                // dropped and nothing is stored without opt-in. locale "zh" is
                // the only phonetic normalizer currently active; the composer
                // has no ASR language context, and a non-normalizable locale
                // would just be discarded downstream.
                Task.detached(priority: .utility) {
                    await VoiceCorrectionRecorder.shared.recordEdit(
                        before: before, after: after,
                        locale: "zh", source: "text_input")
                }
            },
            desiredCaret: vm.pendingCaret,
            // [T-ipad-composer-resize] Raise the text view's growth cap in
            // lockstep with the dragged frame, otherwise text would scroll at
            // 120pt inside a taller box and the extra space would be dead.
            maxHeightOverride: composerTextHeight
        )
        return AnyView(composerBody(field: field, topPadding: topPadding))
    }

    /// [input-bar-fallback-pulse] The fallback ring traces the bar's own
    /// capsule — same radii as GlassComposerSurface's shape (20 floating,
    /// top-20 / bottom-0 when the sticker tray is attached).
    private var fallbackPulseShape: AnyShape {
        if showStickerPanel {
            return AnyShape(UnevenRoundedRectangle(
                topLeadingRadius: 20, bottomLeadingRadius: 0,
                bottomTrailingRadius: 0, topTrailingRadius: 20,
                style: .continuous))
        }
        // [liquid-cat 11-23] 圆角跟 GlassComposerSurface 保持一致：
        // 收起态 28、展开态 20，否则回落脉冲环会和卡片边缘对不齐。
        // [voice-tap-collapse 11-23] 读 isComposerCollapsed，不读 composerCollapsed
        // —— 语音态下画的是两行，圆角也得是展开态那个。
        return AnyShape(RoundedRectangle(cornerRadius: isComposerCollapsed ? 28 : 20,
                                         style: .continuous))
    }

    /// [input-bar-fallback-pulse] 3× pulse of the fallback ring around the
    /// input-bar capsule. A separate method (not an inline .onChange
    /// closure) so the body modifier chain stays light enough for the
    /// type checker.
    private func runFallbackPulse() {
        // 3× pulse: fade in then out, repeated 3 times
        fallbackPulseOpacity = 0
        withAnimation(.easeInOut(duration: 0.35)) {
            fallbackPulseOpacity = 1
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 0 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 1 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) {
            withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 0 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 1 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.75) {
            withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 0 }
        }
    }

    /// [T-ipad-composer-resize] Wraps the text field with its (optional) fixed
    /// height and the iPad drag handle.
    ///
    /// `.fixedSize(vertical:)` and an explicit `.frame(height:)` are mutually
    /// exclusive: fixedSize asks the view for its intrinsic height, which is
    /// exactly what we're overriding once the user has resized. So the two
    /// modes are separate branches rather than modifiers stacked on one view.
    /// [thinking-dots 12-17 醒醒] 三个小点陪完整轮生成：等第一个字、
    /// 出字、跑工具都在；生成结束 / 报错 / 暂停（`isProcessing` 落回 false）
    /// 立刻消失。她开始打字（输入框有字）就收起，把占位和光标让给输入框。
    private var showsComposerThinkingDots: Bool {
        vm.isProcessing && vm.inputText.isEmpty && vm.editingMessageIndex == nil
    }

    /// 输入框上方有没有挂头部内容（附件/贴纸/编辑条）。
    private var hasComposerHeaderContent: Bool {
        !vm.attachments.isEmpty
            || vm.loadingVideoCount > 0
            || (vm.pendingSticker != nil && !hidePendingStickerRow)
            || vm.editingMessageIndex != nil
    }

    private func composerBody(field: PastableTextView, topPadding: CGFloat) -> some View {
        Group {
            if let height = composerTextHeight {
                field.frame(height: height)
            } else {
                field.fixedSize(horizontal: false, vertical: true)
            }
        }
        // 指示挂在**文字行自己**的中轴上，不挂含上下留白的整块——
        // 以前 overlay 中心比文字中轴低约 3pt。
        // An overlay, not a layout sibling: it never moves the text or the keys,
        // and never eats taps (allowsHitTesting false — 点一下照样聚焦)。
        .overlay(alignment: .center) {
            if showsComposerThinkingDots {
                ComposerThinkingDots()
                    .allowsHitTesting(false)
            }
        }
        // [T-composer-upstream 11-10] 内边距照上游:左右 16、上 topPadding、
        // 下 10。单行胶囊时代那套 4/4 是给外层 6pt 让位用的,两行骨架下
        // 那颗外层 padding 已经没了,再留 4 文字会贴着栏边。
        .padding(.horizontal, 16 + composerAttachedCompensation)
        .padding(.top, topPadding)
        .padding(.bottom, 10)
        // [T-composer-rebuild] 输入框本体不再嵌第二颗胶囊。以前外面是输入条、
        // 里面再套一颗 18 圆角的小胶囊，两层半透明叠在一起：底色加深一道，
        // 消息内容从两层里各透一次，看着又脏又挤，像「方框套方框」。
        // 成熟产品的输入栏只有一层皮——整条就是那颗胶囊，文字直接坐在上面。
        .overlay(alignment: .top) {
            if composerResizeEnabled { composerResizeHandle }
        }
    }

    /// The grab affordance. Dragging UP makes the composer taller, so the drag
    /// translation is negated. Double-tapping toggles between the two extremes.
    private var composerResizeHandle: some View {
        Capsule()
            .fill(ChatColors.secondaryText.opacity(0.35))
            .frame(width: 36, height: 5)
            .padding(.top, 4)
            .contentShape(Rectangle().inset(by: -12))  // enlarge the hit area
            // Order matters: the double-tap must be registered BEFORE the drag,
            // otherwise the drag (minimumDistance 2) claims the touch sequence
            // first and the second tap never forms.
            .onTapGesture(count: 2) { toggleComposerHeight() }
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in composerDragOffset = -value.translation.height }
                    .onEnded { value in
                        let resolved = min(
                            max(currentComposerHeight - value.translation.height,
                                Self.composerDefaultHeight),
                            composerMaxHeight)
                        composerDragOffset = 0
                        persistComposerHeight(resolved)
                    }
            )
            .accessibilityLabel(AppLocalized("Resize input box"))
            .accessibilityHint(AppLocalized("Drag to resize, double tap to toggle"))
    }


    private var inputBar: some View {
        VStack(spacing: 0) {
            if vm.isSuspended {
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(ChatColors.warning)
                    Text("Waiting for other tasks to complete...")
                        .font(ChatFont.font(13))
                        .foregroundStyle(MinisTheme.secondaryText)
                }
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(ChatColors.warning.opacity(0.08))
            }

            VStack(spacing: 0) {
                // 输入区域 (单行紧凑微信风格)
                VStack(spacing: 2) {
                    // Attachment preview chips — 3 per row
                    if !vm.attachments.isEmpty || vm.loadingVideoCount > 0 {
                        ScrollView(.vertical, showsIndicators: true) {
                            inputAttachmentGrid
                                .background(GeometryReader { geo in
                                    Color.clear.preference(key: AttachmentGridHeightKey.self, value: geo.size.height)
                                })
                        }
                        .frame(height: min(attachmentGridHeight, 160))
                        .onPreferenceChange(AttachmentGridHeightKey.self) { attachmentGridHeight = $0 }
                        .padding(.top, 4)
                        .padding(.horizontal, composerAttachedCompensation)
                    }

                    // [sticker-inline 12-03] 贴纸像图片一样先挂在输入栏，
                    // 可以继续打字，发送时一起出去。
                    if vm.pendingSticker != nil, !hidePendingStickerRow {
                        pendingStickerRow
                            .padding(.horizontal, composerAttachedCompensation)
                    }

                    // 编辑已有消息模式提示与右上退出按钮 (不挤占单行输入条宽度)
                    if vm.editingMessageIndex != nil {
                        editingModeHeader
                            .padding(.horizontal, composerAttachedCompensation)
                    }

                    // [T-ios-moveto-overlaps-send] 「移动到…」不挂在输入区上。
                    // 它原来是 overlay，打字时胶囊正好压在发送键上把发送键盖掉。
                    // 现在入口是斜杠命令 /move（见 AIChatViewModel+SlashCommands），
                    // 输入条上不再有任何浮层。

                    // 微信式单行聊天输入条 (AnyView 类型擦除，杜绝深层泛型栈溢出)
                    composerRows
                }
                // [T-composer-tap-to-focus] 整条都能点着聚焦。这是**底层**的
                // 点击接收器，不是祖先手势：祖先手势会在子按钮被点时也触发，
                // 那正好会在发送后重新聚焦、或者在抽屉打开时把键盘拉上来。
                // 它必须声明在 ComposerSurface 之前 —— 后加的 background 排在
                // 更底下，于是它压在底色上面、内容下面，只有没打中按钮和输入框
                // 的点击才落到它这里。
                .background {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard !voiceInputActive, speechManager.state != .recording else { return }
                            if showStickerPanel { return }
                            inputFocused = true
                        }
                }
                // 输入条本身是一颗胖胶囊：四角全圆，左右留 8、离底留 6，
                // 浮在消息上面。托盘出现时它还是浮着，托盘从它下面滑出来。
                .modifier(ComposerChrome(
                    attached: showStickerPanel,
                    pulseOpacity: fallbackPulseOpacity,
                    pulseShape: fallbackPulseShape,
                    collapsed: isComposerCollapsed
                ))
                // 模型回落脉冲的触发器留在这里：它改的是 AIChatView 自己的
                // fallbackPulseOpacity，搬进 ComposerChrome 只会多一层闭包。
                .onChange(of: vm.fallbackTrigger) { _ in
                    runFallbackPulse()
                }
                // 底部抽屉：加号清单 / 表情宫格。贴底满宽，底边一路铺到
                // 屏幕物理底（ComposerSurface 的 .tray 只圆上两角），
                // 所以不管开哪一个，下面都不会漏出一条壁纸。
                if showStickerPanel {
                    bottomDrawerSection
                        .modifier(GlassComposerSurface(topOnly: true))
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .onReceive(speechManager.$recognizedText) { text in
                // [voice-inline 11-23] 这条是语音态唯一的转写→输入框通路。
                //
                // 原来有两份同时在跑：
                //   - 这里：recognizedText 增量追加进 vm.inputText
                //   - InlineVoiceInputView：voiceVM.transcript 全量赋给 inputText
                // 现在 InlineVoiceInputView 不出场了，只剩这一条，不会重复。
                //
                // 增量追加的坑：停止录音时 recognizedText 会被清成 ""，
                // 但 lastRecognizedLength 没跟着归零 —— 下一句开头会从
                // 上一句的长度处开始 dropFirst，前几个字直接被吞掉。
                // 所以这里一旦看到空串就把游标归零。
                if text.isEmpty { lastRecognizedLength = 0; return }
                guard speechManager.state == .recording else { return }
                // Append only the new delta to preserve existing input text
                let newLength = text.count
                if newLength > lastRecognizedLength {
                    let delta = String(text.dropFirst(lastRecognizedLength))
                    vm.inputText += delta
                }
                lastRecognizedLength = newLength
            }
            // [T-composer-tap-to-focus] The whole pill focuses on tap.
            //
            // The only hit target used to be the one-line UITextView itself, so
            // tapping the pill's padding (or anywhere around the text) did
            // nothing. This is a BACKGROUND tap-catcher, not an ancestor
            // .onTapGesture on the container: an ancestor gesture also fires
            // when a child Button is tapped, which here would re-focus right
            // after Send dismisses the keyboard, and would summon the keyboard
            // over the plus/sticker drawer (whose taps must stay independent —
            // see the bottomDrawerSection note below). A catcher behind the
            // content only receives taps that miss everything above it, so the
            // send / mic / + buttons and the drawer keep winning hit-testing —
            // the same pattern the empty-chat tap-to-dismiss overlay (:2955)
            // and the popup tap-outside catcher (:635) already rely on.
            //
            // Gated to plain text mode only: in voice / recording mode the
            // composer is a voice panel, not a text field — focusing there
            // would pop the keyboard over it.
            .frame(maxWidth: maxContentWidth)
            // [T-ios-geometry-observer-crash] onGeometryChange replaces the
            // GeometryReader scaffold (async-renderer SIGTRAP — see the
            // floating-bar site). Fires with the initial value too, so the
            // old onAppear seeding AND its diagnostic log are preserved as
            // a single unified line.
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                let newH = frame.size.height
                // [voice-inputbar-padding-zero] Guard against transient 0.
                guard newH > 0 else { return }

                // [T-voice-inputbar-cross-session-bleed] During session
                // transition animations, SwiftUI fires onGeometryChange for
                // BOTH the outgoing and incoming AIChatView. The outgoing
                // view's frame slides offscreen. Discard measurements from
                // offscreen views to prevent a stale cross-session height from
                // overwriting the correct one.
                //
                // [T-ipad-inputbar-height-zero] The test is "is this frame
                // horizontally inside the WINDOW", not "is its minX near zero".
                // The original form compared minX against ±25% of
                // UIScreen.main.bounds.width, which silently assumed the chat
                // pane starts at global x≈0 — true only on iPhone. In a split
                // view (iPad / Mac Catalyst with the sidebar open) the pane is
                // inset by the sidebar width, so minX is legitimately large,
                // EVERY measurement failed the guard, the leading-edge seed
                // never fired, and inputBarHeight stayed 0 forever. Since it is
                // the message list's bottom inset, the list reserved no space
                // and the last message was permanently stuck under the composer
                // — unable to scroll into view. Compare against the host
                // window's bounds (falling back to the screen) and accept any
                // frame that overlaps it horizontally: an outgoing view mid-
                // slide is pushed a full pane-width out and still fails, which
                // is the behaviour the guard was actually written for.
                // Measure the slide RELATIVE TO THE PANE, not to the screen. The
                // outgoing view is pushed by ~a full pane width, so its offset
                // from the settled x is huge; a genuine mid-animation frame of
                // the incoming view is only tens of points off. Keeping the same
                // ±25% ratio the original used reproduces the iPhone behaviour
                // exactly (there, pane == screen), while a sidebar-inset pane on
                // iPad / Mac now compares against its OWN left edge instead of
                // global x≈0 — which is what made every frame look "offscreen".
                let hostWindow = inputBarWindowBounds()
                let paneW = frame.width > 1 ? frame.width : hostWindow.width
                let tolerance = paneW * 0.25
                let onscreen = frame.minX >= hostWindow.minX - tolerance
                    && frame.maxX <= hostWindow.maxX + tolerance

                // [T-voice-inputbar-stale-height] Leading-edge first write,
                // trailing-edge thereafter. The FIRST non-zero height (session
                // open / initial composer layout) is applied synchronously so the
                // message list's bottom inset is correct on its first pass and it
                // snaps straight to the bottom — the pure-trailing debounce made
                // the list scroll once to a "fake bottom" (small/old height), then
                // again 300ms later when the real height landed ("scroll, pause,
                // scroll" on session open).
                // [T-voice-inputbar-anim-tail] Record the freshest ON-SCREEN
                // height BEFORE either commit path runs — both the seed's and the
                // debounce's settle-confirm read this, so it must already reflect
                // the current callback (writing it after the seed's `return`
                // would leave the confirm reading a stale/zero value).
                if onscreen {
                    latestInputBarFrameH = newH
                    composerLiveHeight.report(newH)
                }
                // [T-voice-inputbar-collapse-selfheal] Liveness, recorded for
                // EVERY callback — an off-screen sample is still proof the host
                // is laying out, which is exactly what the health probe asks.
                inputBarGeometryTick &+= 1
                inputBarLastGeometryAt = CFAbsoluteTimeGetCurrent()

                if !didSeedInputBarHeight, onscreen {
                    didSeedInputBarHeight = true
                    inputBarHeightDebounce?.cancel()
                    inputBarHeight = newH
                    AppLogger(category: "InputBarLayout").info("inputBarHeight seeded=\(newH) x=\(Int(frame.minX))")
                    // [T-inputbar-stale-across-reentry] The seed is applied
                    // SYNCHRONOUSLY (the message list needs a bottom inset on its
                    // very first pass, else it scrolls to a fake bottom). That
                    // means it can capture a mid-animation frame — the exact
                    // hazard the old code avoided by never re-arming the seed,
                    // at the cost of letting a stale height live forever. Keep
                    // the synchronous seed AND make it self-correcting: confirm
                    // against the freshest reported geometry once the panel's
                    // 280ms animation has provably finished. No new measurement
                    // is taken; we only re-read what onGeometryChange reported.
                    let voiceAtSeed = voiceInputActive
                    inputBarHeightDebounce = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(380))
                        guard !Task.isCancelled, voiceAtSeed == voiceInputActive else { return }
                        let settled = latestInputBarFrameH
                        if settled > 0, abs(settled - newH) > 0.5 {
                            inputBarHeight = settled
                            AppLogger(category: "InputBarLayout").info("inputBarHeight SEED-CORRECTED \(newH)→\(settled) — seed had caught an animation frame")
                        }
                    }
                    return
                }
                // Subsequent changes debounce: onGeometryChange fires during
                // SwiftUI layout animation frames, sampling mid-transition
                // heights. If the height then stabilizes (e.g. compact voice
                // mode = fixed size), no further callback fires to correct it —
                // inputBarHeight gets stuck at the animation mid-frame value.
                // Wait 300ms (> animation duration 200ms) to capture the settled
                // post-animation value.
                guard onscreen else {
                    AppLogger(category: "InputBarLayout").info("inputBarHeight discarded=\(newH) offscreen x=\(Int(frame.minX))…\(Int(frame.maxX)) win=\(Int(hostWindow.minX))…\(Int(hostWindow.maxX))")
                    return
                }
                inputBarHeightDebounce?.cancel()
                let voiceAtCapture = voiceInputActive
                // [T-inputbar-follow-now] 纯文字模式下输入栏的高度变化不是动画
                // 出来的：打一行字换行了、挂上附件了，布局已经落定才回调。以前
                // 这里也统一压 380ms 去抖，结果是「输入栏已经长高了，列表还停在
                // 老位置」——她说的「列表要过半天才跟上」。
                //
                // 文字模式就当场提交，下面那段去抖任务留着当校正（值不一致才写），
                // 所以就算哪一帧采到了过渡值也不会留错。语音/托盘那两条路照旧去抖：
                // 它们的高度是真动画。
                // 只对「长高」即时提交。变矮（发完消息清空输入框）不能走这条路：
                // 那条路归下面的收缩吸收管（她说的「发完先猛跳一下再滑回来」），
                // 提前提交会把吸收垫掉、反而多跳一次。
                let plainTextMode = !voiceInputActive && !showStickerPanel
                if plainTextMode, newH > inputBarHeight + 0.5 {
                    inputBarHeight = newH
                    AppLogger(category: "InputBarLayout").info("inputBarHeight immediate=\(newH) (text mode)")
                }
                inputBarHeightDebounce = Task { @MainActor in
                    // [T-voice-inputbar-anim-tail] 380ms, not 300ms. The panel's
                    // expand/collapse and transcript-band animations are
                    // .easeInOut(duration: 0.28) — the old 300ms window left only
                    // 20ms of margin (its comment claimed the animation was
                    // 200ms, which is stale), so the timer routinely expired
                    // while the panel was still moving and SwiftUI's final
                    // geometry callback had not landed yet.
                    try? await Task.sleep(for: .milliseconds(380))
                    guard !Task.isCancelled else { return }
                    // [T-voice-inputbar-branch-swap] During rapid streaming
                    // re-renders, voiceInputActive can glitch for one frame,
                    // swapping the AnyView branch from InlineVoiceInputView
                    // to PastableTextView. The text view's height (~115pt)
                    // is wrong for the voice panel (~161pt compact). Discard
                    // if the branch flipped back by the time debounce fires.
                    if voiceAtCapture != voiceInputActive {
                        AppLogger(category: "InputBarLayout").info("inputBarHeight discarded=\(newH) branchSwap voice=\(voiceAtCapture)→\(voiceInputActive)")
                        return
                    }
                    // Commit the LATEST height, not the one that armed the timer.
                    let committed = latestInputBarFrameH > 0 ? latestInputBarFrameH : newH
                    inputBarHeight = committed
                    let armed = newH
                    AppLogger(category: "InputBarLayout").info("inputBarHeight settled=\(committed) x=\(Int(frame.minX))\(abs(committed - armed) > 0.5 ? " (armedWith=\(armed), used latest)" : "")")

                    // [T-voice-inputbar-anim-tail] Settle-confirm. Even the
                    // latest recorded frame can be a tail sample if the final
                    // callback lands after this task wakes. Re-check once more
                    // after another animation-length beat and correct if the
                    // panel moved — this is the backstop that guarantees the
                    // bottom inset can never stay frozen on a transitional
                    // height, which is the bottom-gap symptom. No new
                    // measurement is taken: we only re-read what
                    // onGeometryChange already reported.
                    try? await Task.sleep(for: .milliseconds(320))
                    guard !Task.isCancelled else { return }
                    guard voiceAtCapture == voiceInputActive else { return }
                    let settled = latestInputBarFrameH
                    if settled > 0, abs(settled - committed) > 0.5 {
                        inputBarHeight = settled
                        AppLogger(category: "InputBarLayout").info("inputBarHeight CORRECTED \(committed)→\(settled) — commit had caught an animation-tail frame")
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                // Extracted into a named struct + AnyView-erased so the
                // overlay does not deepen `inputBar`'s already-fragile
                // generic chain. See crash 2026-04-17 (line ~1981): SwiftUI's
                // runtime type-metadata decoder recurses into every nested
                // modifier, and an inline `.overlay { HStack { Image...; Text
                // .padding.frame.background(Capsule).shadow.opacity } ...}`
                // blew the stack on `inputBottomRow.getter` during a swipe.
                SwipeToSendHint(progress: sendSwipeProgress,
                                armFraction: Self.kSendSwipeArmFraction,
                                location: sendSwipeLocation,
                                // While the agent is mid-stream the gesture
                                // queues the prompt instead of sending it,
                                // so the capsule advertises that — matches
                                // the send-button's send/enqueue toggle.
                                isEnqueue: vm.isProcessing && !canSend)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 20, coordinateSpace: .local)
                    .onChanged { value in
                        guard !showStickerPanel else {
                            sendSwipeAnchor = nil
                            return
                        }
                        // [T-ios-composer-swipe-send-at-bottom] While the inner
                        // scroll still owns the drag, keep the anchor cleared so
                        // that the instant it hands off (user reaches the bottom
                        // mid-drag) progress re-anchors HERE instead of counting
                        // the scrolling that came before.
                        guard !inputHasSelection, swipeToSendAllowed else {
                            sendSwipeAnchor = nil
                            return
                        }
                        // Priority in voice mode: component gestures > collapse/
                        // expand > swipe-to-send. The panel's own drags (collapse/
                        // expand, delete control) are handled inside the panel; the
                        // swipe-to-send only engages once the finger has been
                        // dragged ABOVE the input container (location.y < 0), i.e.
                        // out toward the message area — making it the lowest
                        // priority and never colliding with in-panel drags.
                        if voiceInputActive && value.location.y >= 0 {
                            if sendSwipeProgress != 0 { sendSwipeProgress = 0 }
                            return
                        }
                        let isVertical = abs(value.translation.height) > abs(value.translation.width)
                        guard isVertical, value.translation.height < 0 else {
                            if sendSwipeProgress != 0 { sendSwipeProgress = 0 }
                            return
                        }
                        // Empty input: no swipe-to-send hint. Keyboard
                        // activation (if collapsed) is handled in onEnded so
                        // we don't pop the keyboard during scroll-like drags.
                        let hasText = !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        guard hasText else {
                            if sendSwipeProgress != 0 { sendSwipeProgress = 0 }
                            return
                        }
                        // [T-ios-composer-swipe-send-at-bottom] Anchor progress
                        // at the hand-off point. For a plain short-text drag
                        // this is the drag origin (0) and behaves exactly as
                        // before; for a drag that first scrolled a long value to
                        // its end, it discards the scrolling part so only the
                        // EXTRA pull past the bottom counts toward sending.
                        if sendSwipeAnchor == nil { sendSwipeAnchor = value.translation.height }
                        let dragUp = -(value.translation.height - (sendSwipeAnchor ?? 0))
                        guard dragUp > 0 else {
                            if sendSwipeProgress != 0 { sendSwipeProgress = 0 }
                            return
                        }
                        let newProgress = max(0, min(1, dragUp / Self.kSendSwipeThreshold))
                        // Haptic tick the first time we cross the arming
                        // fraction (0.8) — matches the capsule's full-opacity
                        // point so the cue and the release zone agree.
                        let arm = Self.kSendSwipeArmFraction
                        if newProgress >= arm && sendSwipeProgress < arm {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        }
                        sendSwipeProgress = newProgress
                        sendSwipeLocation = value.location
                    }
                    .onEnded { value in
                        guard !showStickerPanel else {
                            sendSwipeProgress = 0
                            return
                        }
                        // [T-ios-composer-swipe-send-at-bottom] Consume the
                        // hand-off anchor: whatever happens below, the next
                        // gesture must re-anchor from scratch.
                        let anchor = sendSwipeAnchor ?? 0
                        sendSwipeAnchor = nil
                        guard !inputHasSelection, swipeToSendAllowed else {
                            sendSwipeProgress = 0
                            return
                        }
                        // Voice mode: only a release dragged OUT of the input
                        // container (toward the message area) sends — in-panel
                        // drags belong to collapse/expand and the delete control.
                        //
                        // [T-voice-scroll-gesture-priority] This location test is
                        // also what already satisfies "scroll must win over
                        // swipe-to-send" inside the voice panel's transcript, in
                        // BOTH the editing and read-only modes: any drag whose
                        // release lands inside the input container (y >= 0) —
                        // which is every drag that stays within the transcript
                        // ScrollView — is rejected here before it can send. So a
                        // scroll gesture can never be reinterpreted as a send,
                        // and no separate isScrollable/at-bottom channel needs to
                        // be plumbed from the panel to this gesture. Send only
                        // engages once the finger has genuinely left the panel and
                        // moved up toward the message list, which is exactly the
                        // required behaviour.
                        if voiceInputActive && value.location.y >= 0 {
                            if sendSwipeProgress != 0 { sendSwipeProgress = 0 }
                            return
                        }
                        let isVertical = abs(value.translation.height) > abs(value.translation.width)
                        let endY = value.location.y
                        let hasText = !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        // Measure the send-relevant travel from the hand-off
                        // anchor, not the drag origin, so the scrolling portion
                        // of a scroll-then-pull drag doesn't read as a swipe-up.
                        let anchoredHeight = value.translation.height - anchor
                        let swipedUp = isVertical && anchoredHeight < 0
                        if swipedUp && hasText {
                            // Swipe-up release with text: send if past
                            // arming fraction (0.8). When the agent is
                            // mid-stream the request is queued instead —
                            // mirrors the send-button which falls back to
                            // performEnqueue while `vm.isProcessing` makes
                            // `canSend` false. Without this branch a long
                            // run blocked the swipe gesture entirely.
                            if sendSwipeProgress >= Self.kSendSwipeArmFraction {
                                // Match the tap/return-key precedence:
                                // when the agent is busy AND a queue slot
                                // is available, ENQUEUE first. Previously
                                // this branch checked `canSend` first —
                                // and `canSend = vm.isReady && hasText`
                                // doesn't consult `isProcessing`, so a
                                // busy run with text in the composer
                                // bypassed enqueue and started a fresh
                                // send that got dropped (T-drag-send-queue).
                                if canEnqueue {
                                    performEnqueue()
                                } else if canSend {
                                    performSend()
                                } else if hasDraftContent {
                                    // [T-no-provider-mute] 上滑发送同样不能静默。
                                    notifyNoUsableModel()
                                }
                            }
                            withAnimation(.easeOut(duration: 0.18)) {
                                sendSwipeProgress = 0
                            }
                        } else if swipedUp && !hasText && !inputFocused {
                            // Swipe-up release with empty input + collapsed
                            // keyboard -> activate the keyboard (enter input
                            // mode). If the keyboard is already up, do
                            // nothing so the gesture isn't misinterpreted.
                            inputFocused = true
                            sendSwipeProgress = 0
                        } else if isVertical && inputFocused && (endY > inputBarHeight || endY < 0) {
                            // Swipe-down (or out of bounds) while focused
                            // still dismisses the keyboard — unchanged.
                            inputFocused = false
                            sendSwipeProgress = 0
                        } else {
                            sendSwipeProgress = 0
                        }
                    }
            )
        }
        // [T-composer-glass 11-10] 底下那层「上透明下实底」的渐变撤了。
        // 她要的是真透明:消息从玻璃下面过两道没问题,别自己垫一层实底。
    }


    /// Attachment grid extracted to help the Swift type-checker.
    @ViewBuilder
    private var inputAttachmentGrid: some View {
        InputAttachmentGridView(
            attachments: vm.attachments,
            loadingVideoCount: vm.loadingVideoCount,
            onRemove: { attachment in vm.removeAttachment(attachment) },
            onMove: { fromID, toID in
                withAnimation(.easeInOut(duration: 0.2)) {
                    vm.moveAttachment(fromID: fromID, toID: toID)
                }
            }
        )
    }

    /// [sticker-inline 12-03] 挂起贴纸的预览条。点贴纸能放大，右边那颗叉
    /// 摘掉，跟图片 chip 同一套操作习惯。
    @ViewBuilder
    private var pendingStickerRow: some View {
        HStack(spacing: 8) {
            if let sticker = vm.pendingSticker {
                StickerThumbnailView(sticker: sticker, maxSide: 56)
                Button {
                    vm.pendingSticker = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(Color.secondary)
                        // 视觉还是 18，点击区撑到 44；不占布局、不推间距。
                        .contentShape(ComposerHitShape(top: 13, leading: 13,
                                                       bottom: 13, trailing: 13))
                }
                .buttonStyle(.plain)
                .contentShape(ComposerHitShape(top: 13, leading: 13,
                                               bottom: 13, trailing: 13))
                .accessibilityLabel(Text(AppLocalized("移除")))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
    }

    /// [input-bar-typing-dots] Current thinking-level display name for the [+]
    /// menu's 思考强度 row. Same gate the old nav-bar badge used: hidden when
    /// there is nothing to adjust.
    private var thinkingLevelDisplayName: String? {
        guard !vm.availableThinkingLevels.isEmpty,
              vm.currentThinkingLevel.isEnabled || vm.currentModelSupportsReasoning else { return nil }
        return vm.currentThinkingLevel.displayName
    }

    /// [batch6-ui 11-27 醒醒] 加号抽屉里记忆行下面那行字，直接说出规模：
    /// 「近三天 47 行 · 全量注入」，关着时说「已关，本轮不注入」。
    /// 用户不用点开面板就知道模型这轮吃进去多少。
    private var sessionMemoryStatLine: String {
        guard vm.memoryEnabled else {
            return AppLocalized("已关，本轮不注入任何记忆")
        }
        let personaID = vm.sessionPersonaId ?? PersonaStore.currentID()
        let dir = PersonaStore.memoryDir(for: personaID)
        let fm = FileManager.default
        var total = 0
        var days = 0
        // 和 loadRecentDailyMemoryFragment 同一套取法：最近三天有内容的 daily，
        // 每天最多 200 行。
        for dateStr in MemoryLogDates.recentDays(count: 30) where days < 3 {
            let url = dir.appendingPathComponent("\(dateStr).md")
            guard fm.fileExists(atPath: url.path),
                  let content = try? String(contentsOf: url, encoding: .utf8),
                  !content.isEmpty else { continue }
            total += min(content.components(separatedBy: "\n").count, 200)
            days += 1
        }
        guard days > 0 else {
            return AppLocalized("近三天还没有记忆")
        }
        return String(format: AppLocalized("近三天 %d 行 · 每轮注入"), total)
    }

    private var plusSheet: some View {

        ComposerActionSheet(
            memoryEnabled: vm.memoryEnabled,
            sessionId: vm.sessionId,
            thinkingLevelName: thinkingLevelDisplayName,
            onItemTap: { item in
                showPlusSheet = false
                // 等 sheet 收完再动作，否则同帧弹另一个 sheet 会被系统丢掉。
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.drawerExitLead) {
                    performPlusPanelAction(item)
                }
            },
            onSetMemory: { enabled in vm.setMemoryWrites(enabled) },
            // [batch6-ui 11-27 醒醒] 会话记忆入口。抽屉正在收，同帧弹 sheet
            // 会被系统吞掉，走同一个 drawerExitLead。
            onOpenSessionMemory: {
                // 先显式收抽屉并归位状态（和 onItemTap 同一套），
                // 等收干净再弹面板，否则同帧两个 sheet 系统会吞掉第二个。
                showPlusSheet = false
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.drawerExitLead) {
                    showSessionMemory = true
                }
            },
            memoryStatLine: sessionMemoryStatLine,
            // [batch5-selfcheck 11-27 醒醒] 「让ai先想一下」开关
            selfCheckEnabled: vm.selfCheckEnabled,
            onSetSelfCheck: { on in
                vm.selfCheckEnabled = on
                if let sid = vm.sessionId {
                    SelfCheckPrefs.set(on, sessionId: sid)
                }
            },
            miniBarOn: togetherHub.state.showMiniBar,
            onSetMiniBar: { enabled in
                // [T-together-capsule-only 11-10] 常驻小胶囊开关从「一起听」面板搬
                // 到加号抽屉。写入路径和原来那颗键一模一样,状态仍然只存一处。
                TogetherStore.shared.mutate(by: .user, event: "setMiniBar") { state in
                    state.showMiniBar = enabled
                }
                // 图标从实心到空心太不明显,她点完看不出发生过什么,补一句话。
                MinisToast.show(
                    enabled ? AppLocalized("小胶囊已开:放歌时会出现")
                            : AppLocalized("小胶囊已关:不再出现"),
                    systemImage: enabled ? "capsule.fill" : "capsule"
                )
            },
            onOpenTogetherRoom: {
                // 抽屉正在收,同帧弹全屏会被系统吞掉,等它收干净再上。
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.drawerExitLead) {
                    showTogetherRoom = true
                }
            },
            onToggleSkill: { skillId, enabled in
                if let sid = vm.sessionId {
                    SkillStore.shared.setSessionOverride(skillId: skillId, sessionId: sid, enabled: enabled)
                } else {
                    Task {
                        let sid = await vm.ensureSessionReturningId()
                        await MainActor.run {
                            SkillStore.shared.setSessionOverride(skillId: skillId, sessionId: sid, enabled: enabled)
                        }
                    }
                }
            },
            onToggleConnector: { serverId, enabled in
                if let sid = vm.sessionId {
                    MCPStore.shared.setSessionOverride(serverId: serverId, sessionId: sid, enabled: enabled)
                } else {
                    Task {
                        let sid = await vm.ensureSessionReturningId()
                        await MainActor.run {
                            MCPStore.shared.setSessionOverride(serverId: serverId, sessionId: sid, enabled: enabled)
                        }
                    }
                }
            }
        )
        // [T-plus-sheet-detents] 跟 thinking 那张卡同一套档位：默认 2/3，能拖到全屏。
        // 只给 medium 一档的话，卡里两个二级页（技能 / 连接器）列表长了也拖不大，
        // 只能在半张卡里滚，看着就是「跟 thinking 不是一套东西」。
        .presentationDetents([.fraction(2.0 / 3.0), .large])
        .presentationDragIndicator(.visible)
    }

    /// Single overlay containing whichever input popup is active (slash or
    /// `@`-mention). Kept in one overlay slot to avoid compounding SwiftUI
    /// generic types on the body, which previously caused a runtime
    /// type-metadata recursion crash.
    /// [T-slash-picker-constant-band] Fixed top reserve for the slash /
    /// mention popup. Dynamic Island + navbar + a comfortable visual
    /// gap below the title block. Using a constant beats reading
    /// `topSafeAreaInset` because that value reports the bare safe-area
    /// inset (status bar + Dynamic Island, ~59pt) and skips the
    /// principal-toolbar title — so any computation off it leaves the
    /// popup overlapping the title row. 260pt covers the worst case
    /// (iOS 18, transparent top with only the back button — the old
    /// 3-line custom titleView is gone, so this is now a safe margin).
    private static let slashPickerTopReserve: CGFloat = 260
    private static let slashPickerBottomMargin: CGFloat = 16
    /// [T-slash-picker-fixed-height] Locked popup height: shows up to
    /// 4 rows, then scrolls. Row visual height ≈ 46pt (13pt title +
    /// 11pt subtitle + per-row vertical padding); +8pt accounts for
    /// the inner VStack's first/last cap. The popup is now strictly
    /// `slashPickerRowHeight * 4 + 8 = 192pt` regardless of how many
    /// commands match, so the band is predictable and rows beyond the
    /// 4th are reachable via the visible scrollbar.
    // 54pt covers the tallest standard slash row including the `/thinking`
    // entry — its inline ThinkingLevel picker pushes the row above the
    // 44pt minHeight baseline. Earlier 46pt + visible=4 → 192pt clipped
    // the 4th row's tail. ×4 + 8pt bottom breathing = 224pt.
    private static let slashPickerRowHeight: CGFloat = 54
    private static let slashPickerVisibleRows: Int = 4
    private static let slashPickerFixedHeight: CGFloat =
        slashPickerRowHeight * CGFloat(slashPickerVisibleRows) + 8

    @ViewBuilder
    private var inputPopupOverlay: some View {
        ZStack {
            if vm.showSlashMenu && !vm.filteredSlashCommands.isEmpty {
                popupOverlayContainer {
                    slashCommandMenu
                }
            } else if vm.showMentionMenu {
                popupOverlayContainer {
                    mentionMenu
                }
            }
        }
        // Single spring drives both popups' show/hide transitions. Short
        // snappy curve (~0.22s) — instant on `/` / `@` keypress with a
        // touch of overshoot to read as iOS 26-native.
        .animation(.spring(response: 0.18, dampingFraction: 0.82), value: vm.showSlashMenu)
        .animation(.spring(response: 0.18, dampingFraction: 0.82), value: vm.showMentionMenu)
    }

    /// [T-ipad-inputbar-height-zero] Bounds of the window hosting the chat, in
    /// the same GLOBAL space `onGeometryChange(.global)` reports.
    ///
    /// `UIScreen.main.bounds` is NOT a valid stand-in: under Mac Catalyst and in
    /// iPad multitasking the app's window is a sub-rect of the screen, and the
    /// chat pane is further inset by the sidebar — so screen-relative math
    /// misjudges a perfectly on-screen composer as offscreen. Falls back to the
    /// screen when no key window is available (early layout / previews).
    private func inputBarWindowBounds() -> CGRect {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        guard let window else { return UIScreen.main.bounds }
        // SwiftUI's .global space is the window's own coordinate space, so the
        // window's bounds (origin .zero) — not its frame — is the right rect.
        return window.bounds
    }

    /// Makes the next composer geometry callback re-measure authoritatively.
    ///
    /// The leading-edge seed only fires while `didSeedInputBarHeight` is
    /// false. Clearing it on a drawer toggle means the height is recomputed
    /// against the drawer's real frame instead of surviving on whatever the
    /// debounce committed mid-transition.
    private func reseedInputBarHeight() {
        didSeedInputBarHeight = false
        inputBarHeightDebounce?.cancel()
        inputBarHeightDebounce = nil
        AppLogger(category: "InputBarLayout").info("inputBarHeight reseed after drawer toggle (was \(inputBarHeight))")
    }

    /// Shared transition modifier for the `/` and `@` popups. Layout (popup
    /// position relative to input bar top) is now driven by SwiftUI itself
    /// — popup sits as `.overlay(alignment: .bottom)` on a catcher view
    /// directly above the input bar, so the bottom edge of the popup is
    /// pinned to the input bar's top edge. No more `inputBarHeight` @State
    /// math, no more screen-bottom relative padding.
    ///
    /// What this container does:
    /// - Wraps `content()` with the slide-from-bottom + fade transition
    ///   so the popup shows / hides smoothly.
    /// - Sets `.frame(maxHeight: .infinity, alignment: .bottom)` so when
    ///   the catcher's frame is larger than the popup card, the card
    ///   stays bottom-aligned (matches input bar top).
    @ViewBuilder
    private func popupOverlayContainer<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            // .compositingGroup() flattens the popup card (chrome + ScrollView
            // + rows) into a single rendering layer BEFORE the transition
            // applies. Without this, SwiftUI animates each child view
            // independently — the text rows often appear instantly at their
            // final position while the chrome background slides up behind
            // them ("text shows first, card catches up"). Forcing a single
            // compositing pass makes the whole card move/fade as one unit.
            .compositingGroup()
            .transition(.asymmetric(
                insertion: .move(edge: .bottom).combined(with: .opacity),
                removal: .opacity
            ))
    }

    /// Slash command popup — matches FloatingToolBar width/radius/shadow, overlays on top of it.
    /// [T-slash-picker-scroll] Wrapped in ScrollView with a half-screen height
    /// cap so long command lists (skills + builtin actions) stay reachable
    /// even when their natural height would push the bottom rows behind the
    /// input bar / keyboard. Tap-outside dismiss lives in `inputPopupOverlay`.
    private var slashCommandMenu: some View {
        InputBarPopupChrome(maxContentWidth: maxContentWidth) {
            ScrollView {
                VStack(spacing: 0) {
                    let commands = vm.filteredSlashCommands
                    ForEach(Array(commands.enumerated()), id: \.element.id) { index, cmd in
                        let isSelected = index == vm.slashMenuSelectedIndex
                        // [T-slash-picker-section-divider] Hairline between
                        // builtin commands and user-installed Skills so the
                        // two groups are visually distinct. Fires when this
                        // row is the first skill row in the list.
                        if cmd.isSkill && index > 0 && !commands[index - 1].isSkill {
                            Divider()
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                        }
                        if cmd.id == "thinking" {
                            let supported = vm.currentModelSupportsReasoning
                            SlashCommandRow(
                                cmd: cmd,
                                isSelected: isSelected,
                                memoryEnabled: vm.memoryEnabled,
                                thinkingLevel: vm.currentThinkingLevel,
                                thinkingSupported: supported,
                                availableLevels: vm.availableThinkingLevels,
                                onSetThinkingLevel: supported ? { level in
                                    vm.setThinkingLevel(level)
                                } : nil,
                                onToggleThinking: supported ? {
                                    let newLevel: ThinkingLevel = vm.currentThinkingLevel.isEnabled ? .off : .medium
                                    vm.setThinkingLevel(newLevel)
                                    vm.dismissSlashMenu()
                                } : nil
                            )
                        } else {
                            Button {
                                vm.executeSlashCommand(cmd)
                            } label: {
                                SlashCommandRow(
                                    cmd: cmd,
                                    isSelected: isSelected,
                                    memoryEnabled: vm.memoryEnabled
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(SlashMenuButtonStyle(isSelected: isSelected))
                        }
                    }
                }
            }
            .scrollIndicators(.visible)
            .frame(height: Self.slashPickerFixedHeight)
        }
    }

    /// `@` file-mention popup — mirrors slashCommandMenu styling.
    private var mentionMenu: some View {
        let rows = vm.filteredMentionEntries
        #if DEBUG
        let preview = rows.prefix(6).map { $0.basename }.joined(separator: ",")
        print("[MentionRender] mentionMenu body filter=\"\(vm.mentionFilter)\" rows.count=\(rows.count) first6=[\(preview)]")
        #endif
        return InputBarPopupChrome(maxContentWidth: maxContentWidth) {
            VStack(spacing: 0) {
                if rows.isEmpty {
                    // Lock empty-state height to slashPickerFixedHeight so
                    // the popup card stays the same size whether matches
                    // are present or not — otherwise it collapses to a
                    // single-line height and the visual top edge jumps
                    // toward the input bar, breaking position parity with
                    // the slash popup (which is always 4-rows tall).
                    VStack {
                        HStack(spacing: 8) {
                            if FileMentionIndex.shared.isScanning {
                                ProgressView().scaleEffect(0.7)
                            }
                            Text(FileMentionIndex.shared.isScanning
                                 ? AppLocalized("Scanning files…")
                                 : AppLocalized("No matching files"))
                                .font(ChatFont.font(13))
                                .foregroundStyle(ChatColors.secondaryText)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        Spacer(minLength: 0)
                    }
                    .frame(height: Self.slashPickerFixedHeight)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                // The LazyVStack outer `.id(vm.mentionFilter)`
                                // forces a full re-create on every query change,
                                // which dodges any stale-row reuse pathology;
                                // inside, the per-row id can stay simple
                                // (positional index).
                                ForEach(Array(rows.enumerated()), id: \.offset) { index, entry in
                                    let isSelected = index == vm.mentionSelectedIndex
                                    Button {
                                        vm.selectMention(entry)
                                    } label: {
                                        MentionRow(entry: entry, isSelected: isSelected, query: vm.mentionFilter)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(SlashMenuButtonStyle(isSelected: isSelected))
                                    .id(index)
                                }
                            }
                            // Tag the LazyVStack with the current filter so
                            // SwiftUI throws away its layout state when the
                            // search query changes. Without this, the lazy
                            // stack sometimes reused stale body content keyed
                            // off the previous query (the `@codex showing
                            // mteam-hub` symptom).
                            .id(vm.mentionFilter)
                        }
                        // [T-slash-picker-fixed-height] Match slash popup:
                        // exactly 4 rows tall, scrolls on overflow with the
                        // visible indicator above.
                        .scrollIndicators(.visible)
                        .frame(height: Self.slashPickerFixedHeight)
                        .onChange(of: vm.mentionSelectedIndex) { newIndex in
                            guard newIndex >= 0, newIndex < rows.count else { return }
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(newIndex, anchor: .center)
                            }
                        }
                    }
                    if FileMentionIndex.shared.isScanning {
                        HStack(spacing: 6) {
                            ProgressView().scaleEffect(0.6)
                            Text("Scanning more locations…")
                                .font(ChatFont.font(11))
                                .foregroundStyle(ChatColors.secondaryText)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                    }
                }
            }
        }
    }

    /// Shared chrome wrapper for the `/` and `@` input-bar popups — locks
    /// the visual styling (dark/light background, 10pt rounded corners,
    /// 0.5pt border, soft shadow, width clamp via `maxWidth`, 12pt
    /// horizontal inset) so the two pickers stay pixel-identical. The
    /// caller supplies the content (ScrollView, LazyVStack, etc.) and
    /// owns its own height. We deliberately do NOT wrap the content in
    /// a ScrollView here because the two pickers want different scroll
    /// reader / lazy semantics — chrome only.
    ///
    /// Putting both popups behind the same chrome means matchedGeometryEffect
    /// in `inputPopupOverlay` interpolates the same outer frame regardless
    /// of which popup is firing, so the pop-from-`/`-button animation
    /// reads identically across the two.
    private struct InputBarPopupChrome<Content: View>: View {
        let maxContentWidth: CGFloat?
        @ViewBuilder let content: () -> Content

        var body: some View {
            content()
                .frame(maxWidth: .infinity)
                .background(ChatColors.secondaryBg)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(ChatColors.inputBorder, lineWidth: 0.5)
                )
                .shadow(color: Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.08, alpha: 0.75) : UIColor(white: 0, alpha: 0.12) }), radius: 8, x: 0, y: 4)
                .frame(maxWidth: maxContentWidth)
                .padding(.horizontal, 12)
        }
    }

    /// A single row in the file-mention menu.
    private struct MentionRow: View {
        let entry: FileMentionEntry
        let isSelected: Bool
        let query: String

        /// [六定-6] 选中行的底是 `ChatColors.accent`，字必须跟着反色。
        private var onSelectedFill: Color {
            FontSettings.contrastForeground(on: AppearanceStudio.shared.hex(.accent, scope: ThemeColorLayer.chat, variant: AppearanceStudio.shared.activeVariant))
        }

        var body: some View {
            HStack(spacing: 10) {
                Image(systemName: iconName)
                    .font(ChatFont.font(14, weight: .medium))
                    .foregroundStyle(isSelected ? onSelectedFill : ChatColors.secondaryText)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.basename)
                        .font(ChatFont.font(13, weight: .medium))
                        .foregroundStyle(isSelected ? onSelectedFill : ChatColors.primaryText)
                        .lineLimit(1)
                    Text(entry.displayPath)
                        .font(ChatFont.font(11))
                        .foregroundStyle(isSelected ? onSelectedFill.opacity(0.75) : ChatColors.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Text(entry.scope.displayLabel)
                    .font(ChatFont.font(10, weight: .medium))
                    .foregroundStyle(isSelected ? onSelectedFill.opacity(0.9) : ChatColors.secondaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(
                            isSelected
                            ? ChatColors.accent.opacity(0.2)
                            : AppearanceStudio.shared.color(.mutedSurface, scope: ThemeColorLayer.chat)
                        )
                    )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }

        private var iconName: String {
            if entry.isDirectory { return "folder.fill" }
            switch entry.scope {
            case .workspace:   return "doc.text"
            case .attachments: return "paperclip"
            case .shared:      return "folder.badge.person.crop"
            case .skills:      return "sparkles"
            case .memory:      return "brain.head.profile"
            }
        }
    }

    /// Button style for slash menu items — shows highlight on press.
    private struct SlashMenuButtonStyle: ButtonStyle {
        let isSelected: Bool
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .background((isSelected || configuration.isPressed) ? ChatColors.accent : Color.clear)
        }
    }

    /// Single row in the slash command menu.
    private struct SlashCommandRow: View {
        let cmd: AIChatViewModel.SlashCommand
        let isSelected: Bool
        let memoryEnabled: Bool
        var thinkingLevel: ThinkingLevel = .off
        var thinkingSupported: Bool = true
        var availableLevels: [ThinkingLevel] = ThinkingLevel.allCases
        var onSetThinkingLevel: ((ThinkingLevel) -> Void)?
        var onToggleThinking: (() -> Void)?

        var body: some View {
            HStack(spacing: 8) {
                // Label area — tap to toggle thinking on/off and dismiss
                HStack(spacing: 8) {
                    Group {
                        if cmd.id == "thinking" {
                            Image("ThinkingIcon")
                                .resizable()
                                .frame(width: 16, height: 16)
                        } else {
                            Image(systemName: cmd.icon)
                                .font(ChatFont.font(14, weight: .medium))
                        }
                    }
                    .foregroundStyle(thinkingIconColor)
                    .frame(width: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        let isThinkingActive = cmd.id == "thinking" && thinkingLevel.isEnabled && thinkingSupported
                        let titleColor: Color = isThinkingActive
                        ? ChatColors.accent : (isSelected ? onSelectedFill : ChatColors.primaryText)
                        let subtitleText = (cmd.id == "thinking" && !thinkingSupported)
                            ? AppLocalized("Not supported by current model")
                            : cmd.subtitle
                        let subtitleColor: Color = (cmd.id == "thinking" && !thinkingSupported)
                            ? ChatColors.secondaryText
                            : (isThinkingActive ? ChatColors.accent.opacity(0.7) : (isSelected ? onSelectedFill.opacity(0.7) : ChatColors.secondaryText))
                        // [T-slash-picker-product-rules] Title + subtitle
                        // each clamped to a single line. Long skill names
                        // and descriptions used to wrap and pump the row
                        // height past 60pt, which then snowballed into a
                        // multi-screen picker.
                        Text("/\(cmd.title.lowercased())")
                            .font(ChatFont.font(13, weight: .medium))
                            .foregroundStyle(titleColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(subtitleText)
                            .font(ChatFont.font(11))
                            .foregroundStyle(subtitleColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
                .allowsHitTesting(cmd.id == "thinking")
                .onTapGesture { onToggleThinking?() }
                if cmd.id == "memory" {
                    // [T-ios-voiceover-labels] Status glyph, not a control:
                    // give it the on/off meaning in words instead of letting
                    // VoiceOver read "checkmark circle fill" / "slash circle".
                    Image(systemName: memoryEnabled ? "checkmark.circle.fill" : "slash.circle")
                        .font(ChatFont.font(16))
                        .foregroundStyle(memoryEnabled ? (isSelected ? onSelectedFill : ChatColors.success) : (isSelected ? onSelectedFill.opacity(0.6) : ChatColors.secondaryText))
                        .accessibilityLabel(Text(
                            memoryEnabled
                                ? AppLocalized("Memory on", comment: "VoiceOver label for the memory status icon when enabled")
                                : AppLocalized("Memory off", comment: "VoiceOver label for the memory status icon when disabled")
                        ))
                }
                if cmd.id == "thinking" && thinkingSupported {
                    thinkingLevelPicker
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
        }

        /// [六定-6][T-42] 选中行的底是 `ChatColors.accent`（`SlashMenuButtonStyle`），
        /// 所以里面的字必须按**那个底**反色，不能仍用 `primaryText`。
        /// 默认配色下 accent 与 primaryText 都是 #111113 —— 原来选中就是
        /// 黑底黑字，整行读不出来。
        ///
        /// 未选中时按普通层次走（主文字 / 次文字）。
        private var onSelectedFill: Color {
            FontSettings.contrastForeground(on: AppearanceStudio.shared.hex(.accent, scope: ThemeColorLayer.chat, variant: AppearanceStudio.shared.activeVariant))
        }

        private var thinkingIconColor: Color {
            guard cmd.id == "thinking" else {
                return isSelected ? onSelectedFill : ChatColors.secondaryText
            }
            if !thinkingSupported { return .secondary }
            return thinkingLevel.isEnabled ? ChatColors.accent : (isSelected ? onSelectedFill : ChatColors.secondaryText)
        }

        private var thinkingLevelPicker: some View {
            let maxAvailable = availableLevels.last
            let isClamped = thinkingLevel.isEnabled && maxAvailable != nil && thinkingLevel > (maxAvailable ?? thinkingLevel)

            return HStack(spacing: 0) {
                ForEach(availableLevels, id: \.self) { level in
                    let isExactMatch = thinkingLevel == level
                    let isClampedHighlight = isClamped && level == maxAvailable
                    let isHighlighted = isExactMatch || isClampedHighlight

                    HStack(spacing: 1) {
                        Text(LocalizedStringKey(level.displayName))
                            .font(ChatFont.font(11, weight: isHighlighted ? .bold : .regular))
                        if isClampedHighlight {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 8, weight: .bold))
                        }
                    }
                    .foregroundStyle(isHighlighted ? ChatColors.primaryText : ChatColors.secondaryText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .background(
                        isHighlighted
                            ? (isClampedHighlight
                                ? ChatColors.destructive.opacity(0.75)
                                : ChatColors.accent)
                            : Color.clear
                    )
                    .contentShape(Rectangle())
                    .onTapGesture { onSetThinkingLevel?(isHighlighted ? .off : level) }
                    .id(level)
                }
            }
            .background(Color.secondary.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private var canSend: Bool {
        vm.isReady && !vm.hasLoadingAttachments && hasDraftContent
    }

    /// [T-no-provider-mute] 输入栏里有没有「值得发出去的东西」，**不看**模型
    /// 配没配。以前这个判断塞在 `canSend` 里，没启用任何 provider 时它恒为
    /// 假：输入框里明明写着字，形态键还是话筒、还灰着点不动，回车和上滑
    /// 发送两条路也全静默——新装第一次就撞这堵墙，而且一句提示都没有。
    /// 现在内容判断独立出来，能不能发由 `canSend` 叠加 readiness，点下去
    /// 没模型时走提示，不再是死键。
    private var hasDraftContent: Bool {
        let hasText = !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasReadyAttachment = vm.attachments.contains { $0.loadState == .ready }
        // [sticker-inline 12-03] 挂着的贴纸也算内容：回车/上滑能发纯贴纸。
        return hasText || hasReadyAttachment || vm.pendingSticker != nil
    }

    /// [T-composer-edit-clear] 语音/发送形态只看文字空不空，不看附件。
    /// 她定的准表：没字就是语音键，有字才变发送键；编辑时把字删空退回语音键
    /// 后，附件还挂着，键也还是语音键。附件能不能发由 canSend/canEnqueue
    /// 另算（回车、上滑照样能发纯附件），形态键不管。
    private var hasDraftText: Bool {
        !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canEnqueue: Bool {
        // [T-ios-photo-pick-placeholder] Same attachment gate as canSend: while
        // any picked photo/video is still loading, enqueueing would snapshot
        // its /dev/null placeholder and silently drop the real bytes.
        //
        // [10-20] Content test must match canSend exactly. It used to require
        // non-empty TEXT, so with only a photo attached during a running reply
        // the button stayed in Stop mode — tapping it killed the reply instead
        // of queueing the photo. enqueuePrompt() has always accepted
        // attachments, so the gate was the only thing blocking it.
        guard vm.isProcessing, !vm.hasLoadingAttachments else { return false }
        let hasText = !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasReadyAttachment = vm.attachments.contains { $0.loadState == .ready }
        return hasText || hasReadyAttachment
    }

    /// Whether the composer actually holds something worth moving to another
    /// session — non-blank text or at least one attachment. Gates the
    /// "移动到…" tile in the plus panel, so an empty composer gets a toast
    /// instead of opening a picker that would move nothing.
    private var hasMovableShareContent: Bool {
        !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !vm.attachments.isEmpty
    }


    /// [T-send-gate] 排队入口。所有调用点都经 routeSend，编辑态先问截断。
    private func performEnqueue() { routeSend(.enqueue) }

    private func commitEnqueue() {
        // [sticker-row-preclear 12-05] 跟 performSend 同款：先把贴纸条收掉。
        if vm.pendingSticker != nil {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { hidePendingStickerRow = true }
        }
        // [send-instant 12-05] 排队也是发：键只认 isProcessing，不再冻结字形。
        collapseBlockedAfterSend = true
        finishSendHousekeeping()
        // 托盘开着就一起收：入队之后键盘要降，抽屉挂在上面只会挡住刚出现的那条。
        if showStickerPanel {
            closeComposerTray(focusKeyboard: false, animated: false)
        }
        // Dismiss the software keyboard on enqueue. With a hardware keyboard,
        // keep focus so the user can continue typing the next candidate.
        if GCKeyboard.coalesced == nil {
            inputFocused = false
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        // [用户发送必跳底] 这里原来在 enqueuePrompt() 之前发 force 信号：
        // 那时新行还没 append，算出来的底是旧的，跳过去再被新行顶一次。
        // 现在改到 append 之后，由 enqueuePrompt 统一发 userSentScrollSignal
        // （不看浏览态、必跳底），这条不再重复发。
        if speechManager.state == .recording {
            speechManager.stopRecording()
        }
        speechManager.recognizedText = ""
        lastRecognizedLength = 0
        vm.enqueuePrompt()
        // [T-voice-send-exit] 入队也是发：转写清掉、麦克风停掉，回打字。
        // 不然入队完还留在语音里，下一句又得自己点键盘键才能回来。
        if voiceInputActive {
            voiceVM.clearAndRearm()
            exitVoiceToKeyboard()
        }
    }

    /// [T-no-provider-mute] 发不出去时说一句人话，别静默。
    /// 两种原因分开讲：图片还在处理 / 压根没有可用的模型。后者顺手把设置递过去。
    private func notifyNoUsableModel() {
        if vm.hasLoadingAttachments {
            MinisToast.show(
                AppLocalized("图片还在处理中，稍等一下"),
                systemImage: "hourglass"
            )
            return
        }
        guard !vm.isReady else { return }
        MinisToast.show(
            AppLocalized("还没有可用的模型，先去设置里配一个"),
            systemImage: "exclamationmark.triangle.fill"
        )
        DeepLinkCoordinator.shared.pendingSettingsTarget = .providers
    }

    /// Dismiss keyboard (commit dictation/marked text) before sending.
    /// [T-send-gate] 发送入口。所有调用点都经 routeSend，编辑态先问截断。
    private func performSend() { routeSend(.send) }

    private func commitSend() {
        // Intercept slash commands — execute instead of sending to LLM.
        // [AUD8-33] NEVER for text that came from voice dictation: ASR output
        // that happens to read "/clear" (or any command name) is the user's
        // WORDS, not an instruction — executing it silently was a real hazard.
        // In voice mode the composer mirrors the transcript verbatim, so an
        // equality check reliably identifies voice-origin text; user-typed
        // commands in text mode are unaffected (the panel replaces the
        // composer, so there is no mixed state to arbitrate).
        let isVoiceOrigin = voiceInputActive && vm.inputText == voiceVM.transcript
        // [sticker-row-preclear 12-05] 先把贴纸条收掉，让这一下布局变化
        // 落在所有过渡动画开始之前。
        if vm.pendingSticker != nil {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { hidePendingStickerRow = true }
        }
        // [send-instant 12-05] 先记下发送后不许自动收起，再动布局。
        collapseBlockedAfterSend = true
        finishSendHousekeeping()
        // 托盘开着时先收，再走原来的发/入队判定。收的时候不带动画：
        // 发送只允许落定这一下，见 closeComposerTray 的注释。
        if showStickerPanel {
            closeComposerTray(focusKeyboard: false, animated: false)
        }
        // [redo-948 #2-fix] 编辑态一律当普通消息发，不拦斜杠命令。编辑旧消息
        // 把内容改成 /clear 这类命令名时，过完截断确认却执行了命令、编辑没发
        // 出去 —— 用户以为在改这条消息，实际把整段截断后什么也没发。
        // 非编辑态行为不变；语音听写那条 isVoiceOrigin 保护照旧在它前面。
        let isEditing = vm.editingMessageIndex != nil
        if !isVoiceOrigin, !isEditing, vm.tryExecuteInputAsSlashCommand() { return }

        minisLogger.info("🔑DRAFT performSend vm=\(vm.vmInstanceId) vm.sessionId=\(vm.sessionId ?? "nil") draftId=\(draftId ?? "nil") inputText='\(String(vm.inputText.prefix(50)))' isProcessing=\(vm.isProcessing)")
        // Keep SwiftUI focus when a hardware keyboard is connected — dropping
        // it would force the user to tap the field again before typing the
        // next message. With only the software keyboard, clear focus and
        // dismiss it so the @FocusState binding stays in sync.
        let hasHardwareKeyboard = GCKeyboard.coalesced != nil
        if !hasHardwareKeyboard {
            inputFocused = false
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        // [T-composer-send-glide] NO pre-send force scroll. It used to fire here,
        // animating to the OLD bottom before the message even existed — then the
        // post-append scroll (scrollToBottomSignal, fired by vm.send()) teleported
        // to the new bottom, then the focus-change handler scrolled again 0.3s
        // later. Three competing motions per tap was the send hitch. Now there is
        // exactly one: vm.send() appends, its signal scrolls once, gliding with
        // the keyboard's own animation (see the signal sink in
        // CollectionViewMessageListV3). The enqueue path keeps its own force
        // scroll — it appends through a different route.
        // Stop recording and clear recognized text so it doesn't linger after send
        if speechManager.state == .recording {
            speechManager.stopRecording()
        }
        speechManager.recognizedText = ""
        lastRecognizedLength = 0
        // Send FIRST while inputText still holds the recognized text. Clearing the
        // voice transcript here (clearAndRearm) mirrors "" into inputText via the
        // onChange binding, so doing it before send() left send() with empty text
        // → "send() GUARD FAILED" and nothing was sent. send() consumes and clears
        // inputText itself; we re-arm voice listening only AFTER it has run.
        vm.send()
        // [T-voice-send-exit] 发完回打字，不赖在语音里：清掉转写、停掉麦克风，
        // 卸掉语音层，焦点回文字框。以前这里故意留在语音里等下一句，
        // 她每次发完都得自己点键盘键才能回来。
        if voiceInputActive {
            voiceVM.clearAndRearm()
            exitVoiceToKeyboard()
        }
    }

    /// Max content width — unconstrained in compact (portrait iPhone),
    /// capped in regular (landscape / iPad) for readability.
    private var maxContentWidth: CGFloat? {
        hSizeClass == .regular ? 900 : nil
    }

}

/// 形态键的按压反馈：缩一下就好，不要系统按钮那一层灰底。
/// [send-press-instant 12-05] 发送键专用的按压反馈：只缩放，不加任何
/// 隐式动画。`.animation(value:)` 挂在整颗键上时，发送那一帧的布局变化
/// （贴纸行消失、抽屉收起）会被它一起接管，键的位移走 spring，栏走别的
/// 曲线，看起来就是圆掉出输入栏。缩放在手指底下，瞬间就够。
private struct InstantPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
    }
}

private struct MorphPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// Soft and organic, not neon: low alphas, slow cycle, tint from
/// MinisThemeShape.thinkingAccent (theme accent role), never a hardcoded
/// rose. Mounted on the bar's own capsule (same shape as the fallback
/// ring) so the sticker-tray seam radii are untouched.
/// [input-bar-liquid-glass] Breathing glow while the AI waits — opacity
/// ONLY. Mirrors the HTML's sheenBreathe (opacity 0.55→1 over 2.8s): the
/// layer never moves and never re-blurs, so it costs one opacity property
/// per frame instead of a shadow re-render on top of 36px glass. The ring
/// and the sheen band are static; only the whole layer's opacity breathes.
/// No shadow (the HTML's ::after has none), no offset sweep.
/// Reduce Motion: no loop — the layer shows statically at full opacity.
/// [liquid-split 11-23] 输入栏的"外皮"：玻璃底、回落脉冲环、呼吸光晕、内边距。
///
/// 为什么单独成一个 struct：`AIChatView.inputBar` 是 computed property，
/// 它的类型名**写在 AIChatView 的元数据里**，链子一长就整体膨胀。
/// 2026-11-23 那次启动崩溃（EXC_BAD_ACCESS / Stack Guard，
/// decodeMangledType 递归 77 层）就是这条链撑爆的：dSYM 里
/// inputBar 的符号从 2156 字符涨到 2582，body 却没变。
///
/// 把这六十多行修饰器搬进独立类型之后，inputBar 里只剩一句
/// `.modifier(ComposerChrome(...))`，泛型深度一刀切下来。
/// 以后调这儿的外观，也不会再拖累 AIChatView 那一整坨。
/// [liquid-cat 11-23] 猫头表情键。照她给的那份 SVG 一比一画：
/// 外轮廓一条路径，两只眼睛用奇偶填充从轮廓里挖掉（SVG 里是 mask，
/// SwiftUI 里 fill(eoFill: true) 等价——眼睛的椭圆要反向绕，这里
/// 靠 even-odd 规则自动处理，不用管绕向）。
///
/// 尺寸和 HTML 的 .cat-sticker-btn 一致：按钮 35×35，图形 22×22。
/// 背景透明——HTML 那颗键没有底也没有描边，只有按下时的缩放 + 旋转。
/// 按下：scale(0.84) + rotate(-8°)，曲线 0.32s 回弹（--spring-bouncy）。
/// HTML 收起态主键的那五根柱子（`M4.5 10v4M8.25 7.5v9M12 5v14M15.75 7.5v9M19.5 10v4`）。
/// 系统 waveform 是圆润的连续曲线，跟这个"五根竖条"差得很远。
private struct VoiceWaveGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width / 24
        let h = rect.height / 24
        func x(_ v: CGFloat) -> CGFloat { rect.minX + v * w }
        func y(_ v: CGFloat) -> CGFloat { rect.minY + v * h }

        var p = Path()
        // 五根竖线，中间的从 5 到 19，两边依次收短
        let bars: [(CGFloat, CGFloat, CGFloat)] = [
            (4.5, 10, 14), (8.25, 7.5, 16.5), (12, 5, 19),
            (15.75, 7.5, 16.5), (19.5, 10, 14),
        ]
        for (cx, top, bottom) in bars {
            p.move(to: CGPoint(x: x(cx), y: y(top)))
            p.addLine(to: CGPoint(x: x(cx), y: y(bottom)))
        }
        return p
    }
}

/// [voice-inline 11-23] 听写条的实时声波，照 HTML 的 `.dictation-wave`。
///
/// 22 根 2.8pt 宽的竖条，间隔 4，高度 4~22，靠 recogniser 的音量驱动：
///   - `.wave-dot` 高 4、opacity 0.38（静音时的底子）
///   - `.wave-dot.live` 高到 10 以上时 opacity 0.96（正在响的那几根）
///
/// 每根条子的目标高度从 `levels` 取，取不到就平均分 —— recogniser 给的
/// 是 40 个采样点，这里要 22 根，直接等距抽样比插值省事，视觉上也够顺。
///
/// 颜色走 `ChatColors.accent`（主题强调色），不是硬编码。
private struct DictationWave: View {
    let levels: [Float]

    /// 22 根，和 HTML 一致。
    private let barCount = 22
    /// [voice-inline 11-23] 加粗加宽。
    ///
    /// 原来是 2.8 / 4（照 HTML 的 px），但 HTML 是在浏览器里按 375pt 宽算的，
    /// 我们的听写条塞进 iPhone 后是 300+pt，声波又 `maxWidth:.infinity` 拉满，
    /// 22 根 2.8pt 的条子撒在 300pt 里，看起来就是一串虚线点（她截图里的样子）。
    /// 改成 3.2 / 5 并限制最大宽 168，居中——条子挤在一起才有"声波"的密度。
    private let barWidth: CGFloat = 3.2
    private let barSpacing: CGFloat = 5
    private let maxTotalWidth: CGFloat = 168
    private let minHeight: CGFloat = 4
    private let maxHeight: CGFloat = 22

    /// 某一根当前该多高。
    private func height(at index: Int) -> CGFloat {
        guard !levels.isEmpty else { return minHeight }
        // 等距抽样：22 根从 40 个采样里取。
        let src = Double(index) / Double(max(barCount - 1, 1)) * Double(levels.count - 1)
        let lo = Int(src.rounded(.down))
        let hi = min(lo + 1, levels.count - 1)
        let t = Float(src - Double(lo))
        let v = levels[lo] * (1 - t) + levels[hi] * t
        // levels 是 0…1 的归一化音量，钳一下防止越界把条子拉爆。
        let clamped = Swift.max(0, Swift.min(1, v))
        return minHeight + CGFloat(clamped) * (maxHeight - minHeight)
    }

    var body: some View {
        HStack(spacing: barSpacing) {
            ForEach(0..<barCount, id: \.self) { i in
                let h = height(at: i)
                Capsule()
                    .fill(ChatColors.accent)
                    // HTML: 高度超过 10 才算"正在响"，透明度从 0.38 跳到 0.96。
                    .opacity(h > 10 ? 0.96 : 0.38)
                    .frame(width: barWidth, height: h)
            }
        }
        // 不给 maxWidth:.infinity —— 让它按内容宽度收着，再居中。
        // 拉满会把条子撒开，就没有"一串在跳"的感觉了。
        .frame(maxWidth: maxTotalWidth)
        .frame(height: maxHeight)
        .frame(maxWidth: .infinity, alignment: .center)
        // 高度变化用线性小步，照 HTML 的 `transition: height 0.11s ease`。
        .animation(.linear(duration: 0.11), value: levels)
        .accessibilityHidden(true)
    }
}

/// HTML `.primary-action-btn:active { transform: scale(0.86) }`，
/// 曲线 0.26s --spring-bouncy。
private struct PrimaryPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.86 : 1)
            .animation(.spring(response: 0.26, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

/// [thinking-dots 12-17 醒醒] 输入栏等待态：三个 7pt 小点轮流亮。
///
/// 只动透明度（暗 0.25、最亮 1），不缩放、不上下沉。节奏沿用她 12-15
/// 确认过的那组：完整循环 1.35 秒、第二个延迟 0.18、第三个 0.36、
/// 最亮在循环 45% 处、ease-in-out。参数原样从
/// `ChatRowMetricsCore.ThinkingDots` 取，渲染和 CI 断言读同一份。
struct ComposerThinkingDots: View {
    var size: CGFloat = ChatRowMetricsCore.ThinkingDots.dotSize
    var spacing: CGFloat = ChatRowMetricsCore.ThinkingDots.spacing
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 计时起点：相位从它算起，三个点按各自的延迟错开。
    @State private var startedAt = Date()

    private typealias Dots = ChatRowMetricsCore.ThinkingDots

    var body: some View {
        Group {
            if reduceMotion {
                dots(elapsed: nil)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
                    dots(elapsed: context.date.timeIntervalSince(startedAt))
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(AppLocalized("Thinking…")))
    }

    @ViewBuilder
    private func dots(elapsed: Double?) -> some View {
        HStack(spacing: spacing) {
            ForEach(0..<3, id: \.self) { i in
                let v: Double = elapsed.map {
                    Dots.value(at: Dots.phase(elapsed: $0, index: i))
                } ?? 0
                Circle()
                    .fill(ChatColors.secondaryText)
                    .frame(width: size, height: size)
                    .opacity(elapsed == nil ? Dots.staticOpacity : Dots.opacity(v))
            }
        }
    }
}

private struct CatStickerKey: View {
    var action: () -> Void
    /// 透明底猫头，字形 26（实际墨迹约 19×21），外围仍是 35 的键位。
    var glyphSize: CGFloat = 26
    @State private var pressed = false

    var body: some View {
        Button(action: action) {
            CatHeadShape()
                .fill(ChatColors.primaryText, style: FillStyle(eoFill: true))
                .frame(width: glyphSize, height: glyphSize)
                .frame(width: 35, height: 35)
                .contentShape(ComposerHitShape(top: 4.5, leading: 3.5,
                                               bottom: 4.5, trailing: 3.5))
        }
        .buttonStyle(CatPressStyle())
        .contentShape(ComposerHitShape(top: 4.5, leading: 3.5,
                                       bottom: 4.5, trailing: 3.5))
        .accessibilityLabel(Text(AppLocalized("表情包")))
    }
}

/// 猫头轮廓 + 两只眼睛（奇偶填充挖洞）。
/// 路径数据直接抄她给的那份 SVG 的 viewBox 0 0 100 100。
private struct CatHeadShape: Shape {
    func path(in rect: CGRect) -> Path {
        // SVG 是 100×100 坐标系，这里缩放到实际 rect。
        let w = rect.width / 100
        let h = rect.height / 100
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * w, y: rect.minY + y * h)
        }

        var p = Path()
        // 外轮廓（SVG 的 <path d="M20 41C17 30.5 ...">）
        p.move(to: pt(20, 41))
        p.addCurve(to: pt(26.2, 10.8), control1: pt(17, 30.5), control2: pt(20, 16.5))
        p.addCurve(to: pt(34.6, 12.7), control1: pt(28.6, 8.6), control2: pt(31.8, 9.4))
        p.addCurve(to: pt(44.5, 29.3), control1: pt(39.0, 17.9), control2: pt(42.5, 23.9))
        p.addCurve(to: pt(55.5, 29.3), control1: pt(48.1, 28.3), control2: pt(51.9, 28.3))
        p.addCurve(to: pt(65.4, 12.7), control1: pt(57.5, 23.9), control2: pt(61.0, 17.9))
        p.addCurve(to: pt(73.8, 10.8), control1: pt(68.2, 9.4), control2: pt(71.4, 8.6))
        p.addCurve(to: pt(80, 41), control1: pt(80, 16.5), control2: pt(83, 30.5))
        p.addCurve(to: pt(84.4, 58.5), control1: pt(82.9, 46.3), control2: pt(84.4, 52.2))
        p.addCurve(to: pt(50, 89), control1: pt(84.4, 75.5), control2: pt(69.5, 89))
        p.addCurve(to: pt(15.6, 58.5), control1: pt(30.5, 89), control2: pt(15.6, 75.5))
        p.addCurve(to: pt(20, 41), control1: pt(15.6, 52.2), control2: pt(17.1, 46.3))
        p.closeSubpath()

        // 左眼（椭圆 cx=37.5 cy=57 rx=3.6 ry=5.4），反向绕一圈
        p.addEllipse(in: CGRect(x: rect.minX + (37.5 - 3.6) * w,
                                y: rect.minY + (57 - 5.4) * h,
                                width: 7.2 * w, height: 10.8 * h))
        // 右眼（cx=62.5）
        p.addEllipse(in: CGRect(x: rect.minX + (62.5 - 3.6) * w,
                                y: rect.minY + (57 - 5.4) * h,
                                width: 7.2 * w, height: 10.8 * h))
        return p
    }
}

/// 猫头键的按下反馈：缩放 0.84 + 逆时针 8°，跟 HTML 的
/// `.cat-sticker-btn:active { transform: scale(0.84) rotate(-8deg) }` 一致。
/// 曲线用 spring(0.32, 回弹)，对应 CSS 的 cubic-bezier(0.34,1.38,0.64,1)。
private struct CatPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.84 : 1)
            .rotationEffect(.degrees(configuration.isPressed ? -8 : 0))
            .animation(.spring(response: 0.32, dampingFraction: 0.62), value: configuration.isPressed)
    }
}

private struct ComposerChrome: ViewModifier {
    /// 表情抽屉开着时，左右和底部的内边距都收成 0。
    /// 不收的话托盘和胶囊之间会留一道台阶，看着像两块东西摞着。
    var attached: Bool
    /// 模型回落脉冲环的透明度。0 时整圈不可见。
    var pulseOpacity: Double
    /// 脉冲环的形状（收起态胶囊 / 展开态圆角矩形）。
    var pulseShape: AnyShape
    /// 只有展开态（isComposerCollapsed 恒 false）；圆角 20、底 8。
    var collapsed: Bool = false

    func body(content: Content) -> some View {
        content
            .modifier(GlassComposerSurface(attached: attached, collapsed: collapsed))
            // 回落脉冲环：模型切换失败时闪三下。描边永远盖不住文字。
            .overlay {
                pulseShape
                    .stroke(ChatColors.destructive.opacity(0.35 * pulseOpacity), lineWidth: 2)
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, attached ? 0 : 12)
            // 展开态底 8（收起态已经没了，collapsed 恒 false）。
            // 单行空闲那排自己还有 10，合起来键离底 18。
            .padding(.bottom, attached ? 0 : 8)
    }
}

// MARK: - Composer Surface

/// Background + shadow for the composer's outer rounded container.
///
/// **[T-popup-white-patch 7a0e3d62] — the invariant both branches must keep.**
/// The fill is painted INSIDE a rounded shape, never as a rectangular
/// `.background(color)` + `.clipShape(...)` pair. With that older pairing the
/// host CALayer carried a rectangular backing colour which the system
/// text-selection / edit-menu pop animation snapshotted *before* SwiftUI's mask
/// applied, flashing a square of colour around the rounded corners mid-animation.
/// Filling the shape directly leaves the host layer's `backgroundColor` at
/// `.clear`, so the snapshot is already rounded. `clipShape` is still applied so
/// child views (text view, attachment grid) are clipped to the same rect.
///
/// [T-composer-glass 11-10] 输入栏改成液态玻璃了（她 2026-11-10 亲口定，
/// 盖过 378 号「输入栏必须实底 0.94」）：旧的实底只剩无障碍回落。
/// 做法跟气泡那边验过的同一套——主题 field 色 × surfaceOpacity 全局变量
/// 当底（滑杆真管透多少，玻璃 tint 的 alpha 只改亮度不改覆盖），上面一层
/// 无 tint 的 `.regular` 玻璃，浅色档再加 16% 黑膜（2026-10-29 老规矩，
/// 只加在浮动 chrome 上）。样张图只在非玻璃那两条路画，玻璃路上不叠。
/// 阴影只留在回落那两条路：玻璃自带边和高光，再叠手写阴影是晕 + 双边
/// （ToolStatusBar 同款教训）。
/// [B28 R7 醒醒分类] 输入栏样张要用真皮肤，不能复刻一份假的。
/// 从 private 放开到 internal：装扮页的气泡页样张直接复用这一份。
struct ComposerSurface: ViewModifier {
    /// 同一个贴面，两处用：
    ///   `.bar`  —— 输入条本身。四角都圆（跟着主题的输入栏圆角），左右留一点点，
    ///              像一颗胖胶囊浮在消息上面；
    ///   `.barAttached` —— 同上，但下两角取直。抽屉从它底下吸出来的那一帧用它：
    ///              胶囊的下圆角会把消息区那圈背景从角里漏出来，跟托盘之间
    ///              看起来就是「有两道缺口」。取直之后胶囊直接坐进托盘，
    ///              两块同色接成一整片（[T-tray-seam]）。
    ///   `.tray` —— 加号抽屉 / 表情宫格。四角取直，底边一路铺到屏幕物理底
    ///              （home indicator 那条也铺），所以托盘永远不会「底部悬空」。
    ///              上两角也必须是直的：托盘永远紧贴在输入条下面，输入条那边
    ///              的下圆角已经取直，这边再圆一次就会在接缝两侧各漏出一小块
    ///              消息区背景——像素模拟验证过，两个圆角叠在一起是一道月牙缺口
    ///              （[T-tray-seam]）。
    enum Style: Equatable { case bar, barAttached, tray }

    var style: Style = .bar
    /// 主题输入栏样张图：只在非玻璃那两条路（旧工具链回落、无障碍实底）画。
    /// 玻璃路上不画——那是旧实底皮肤机制，盖在玻璃上只会糊掉折射、跟真栏
    /// 对不上。聊天页的真输入条本来就不画（395 号 P2-7：28% 叠在实底上
    /// 占位字糊掉）；装扮页复用这份时保持默认 true。
    var showsSampleImage: Bool = true
    @ObservedObject private var appearanceStudio = AppearanceStudio.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    /// 连续圆角还是直角圆角，跟着主题包那三项走；半径沿用设置页对 pill 的既有规矩。
    private var continuousCorners: Bool {
        switch MinisThemeShape.inputBarStyle {
        case .pill, .squircle, .tail: return true
        case .rounded, .sharp: return false
        }
    }

    private var cornerRadius: CGFloat {
        switch MinisThemeShape.inputBarStyle {
        case .pill:
            // 单行高度约 48，24 就是一颗正胶囊——「椭圆的那种」，不是方盒子。
            return 24
        case .sharp:
            return min(6, MinisThemeShape.inputRadius)
        case .rounded, .squircle, .tail:
            // 这类形状由设置里的「输入栏圆角」管，但至少 16：低于这个数
            // 一条满宽的横条就又像方框了。
            return max(16, MinisThemeShape.inputRadius)
        }
    }

    private var shape: MinisBubbleShape {
        let r = cornerRadius
        let corners: RectangleCornerRadii
        switch style {
        case .bar:
            corners = RectangleCornerRadii(topLeading: r, bottomLeading: r, bottomTrailing: r, topTrailing: r)
        case .barAttached:
            // 坐在托盘上：下两角取直，跟托盘的顶边严丝合缝。
            corners = RectangleCornerRadii(topLeading: r, bottomLeading: 0, bottomTrailing: 0, topTrailing: r)
        case .tray:
            corners = RectangleCornerRadii(topLeading: 0, bottomLeading: 0, bottomTrailing: 0, topTrailing: 0)
        }
        return MinisBubbleShape(
            style: continuousCorners ? .squircle : .rounded,
            radius: r,
            tailOnTrailing: false,
            cornerRadii: corners
        )
    }

    func body(content: Content) -> some View {
        let _ = appearanceStudio.themePackRevision
        content
            .background {
                glassBackground
            }
            // 接缝处不再画发丝线：托盘跟输入条现在是同一块面（同色、接缝两
            // 侧都取直），一条线只会在胶囊两侧各露一小截，看着像脏点。
    }

    /// 浅色档才压暗膜：亮壁纸上玻璃会把字顶糊，16% 黑膜只加在浮动 chrome
    /// 上（2026-10-29 那条老规矩），不是全屏罩。深色档不用——深玻璃 +
    /// 浅字本身够。判的是主题明暗（跟字色走同一信号）；壁纸本身在 App 里
    /// 没有明暗信号可读。
    private var needsScrim: Bool { colorScheme != .dark }

    /// 栏从消息区浮起来的那道软阴影：只留在回落那两条路。玻璃自带边和高光。
    private var liftShadowColor: Color {
        Color(UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(white: 0, alpha: 0.34)
            : UIColor(white: 0, alpha: 0.05) })
    }

    /// 三条路，只有一条是玻璃：
    ///  - 无障碍（减弱透明度 / 增强对比度）→ 回实底，字一定读得清；
    ///  - 新工具链（compiler ≥ 6.2，即 Xcode 26）→ 一层无 tint 的 `.regular`
    ///    玻璃盖在主题底色上；
    ///  - 旧工具链 → 同一套底色 + ultraThinMaterial，看着像玻璃、能编译。
    @ViewBuilder
    private var glassBackground: some View {
        if reduceTransparency || colorSchemeContrast == .increased {
            solidBackground
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                ZStack {
                    // 底色是主题 field 色 × surfaceOpacity × 玻璃系数 0.35
                    //（inputGlassBg，默认 ≈0.31）：装扮页那颗全局滑杆还管
                    // 着它，壁纸底框能透出来；玻璃 tint 的 alpha 只改亮度
                    // 不改覆盖（气泡那边的教训），透多少必须由这层底色的
                    // alpha 定。没为玻璃新加全局变量。
                    shape.fill(ChatColors.inputGlassBg)
                    if needsScrim {
                        shape.fill(.black.opacity(0.16))
                    }
                    // 玻璃这条路不叠样张图：那是旧实底皮肤机制；真栏本来
                    // 就不画，预览画它只会把玻璃糊掉、撒谎。
                }
                .glassEffect(.regular, in: shape)
                // 玻璃自带边和高光，手写阴影不叠（ToolStatusBar 同款教训）。
                // ignoresSafeArea 仍落背景层最后一步，不然托盘底边和屏幕
                // 之间露壁纸（「底部悬空」）。
                .ignoresSafeArea(.container, edges: style == .tray ? .bottom : [])
            } else {
                materialBackground
            }
            #else
            materialBackground
            #endif
        }
    }

    /// 旧工具链回落：同一套压过 alpha 的玻璃底色（inputGlassBg，默认 ≈0.31）
    /// + 暗膜，ultraThinMaterial 当玻璃替身。
    /// 阴影留着（材质本身没影，栏得从消息区浮起来）。样张图照旧。
    private var materialBackground: some View {
        ZStack {
            shape.fill(.ultraThinMaterial)
            shape.fill(ChatColors.inputGlassBg)
            if needsScrim {
                shape.fill(.black.opacity(0.16))
            }
            sampleOverlay.clipShape(shape)
        }
        .shadow(color: liftShadowColor, radius: 10, x: 0, y: -2)
        // 关键：ignoresSafeArea 必须落在背景这一层**最后**一步。
        // 之前它后面还跟了 clipShape，裁剪把「铺到物理底」那一段又收回了
        // 安全区里，于是托盘的底边和屏幕之间露出一条壁纸——就是那个
        // 「底部悬空」。形状自己带圆角，用不着再裁一次。
        .ignoresSafeArea(.container, edges: style == .tray ? .bottom : [])
    }

    /// 实底回落（无障碍）：旧栏原样，0.94 下限保字。样张图照旧。
    private var solidBackground: some View {
        ZStack {
            shape.fill(ChatColors.inputBarSolid)
            sampleOverlay.clipShape(shape)
        }
        .shadow(color: liftShadowColor, radius: 10, x: 0, y: -2)
        .ignoresSafeArea(.container, edges: style == .tray ? .bottom : [])
    }

    /// 主题输入栏样张图：只在非玻璃那两条路画，玻璃路上不画（见上）。
    private var sampleOverlay: some View {
        Group {
            if showsSampleImage, let image = appearanceStudio.inputBarImage() {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .opacity(MinisThemeShape.inputBarImageOpacity)
            }
        }
    }
}

// MARK: - Provider Import Prompt

/// Presents the import-vs-attach choice for a shared/opened Provider-export
/// JSON, plus a result alert. Extracted from AIChatView.body so the (already
/// large) body's type-checker stays cheap. [T-ios-json-open-provider-import-prompt]
private struct ProviderImportPromptModifier: ViewModifier {
    @Binding var pending: AIChatView.PendingProviderImport?
    @Binding var result: String?
    /// Import the provider from JSON; returns the new instance label on success.
    let onImport: (String) -> String?
    /// Add the (temp-copied) file to the chat as an attachment.
    let onAttach: (URL) -> Void

    func body(content: Content) -> some View {
        content
            // [T-ios-provider-import-prompt-bottom-sheet] Use a real bottom
            // sheet, not .confirmationDialog. On iPad / regular width SwiftUI
            // renders .confirmationDialog (and a UIAlertController .actionSheet)
            // as a SOURCE-ANCHORED POPOVER; with no anchor it floats a centered
            // rounded card over the messages — the "not a system dialog" look
            // the user reported. A `.sheet` with detents is a genuine
            // bottom-pinned sheet on BOTH iPhone and iPad.
            .sheet(item: $pending) { item in
                ProviderImportSheet(
                    onImport: {
                        pending = nil
                        if let label = onImport(item.json) {
                            result = AppLocalized("Imported provider \"\(label)\".")
                        } else {
                            result = AppLocalized("Could not import this provider configuration.")
                        }
                        try? FileManager.default.removeItem(at: item.fileURL)
                    },
                    onAttach: {
                        pending = nil
                        onAttach(item.fileURL)
                    },
                    onCancel: {
                        try? FileManager.default.removeItem(at: item.fileURL)
                        pending = nil
                    }
                )
            }
            .alert(
                AppLocalized("Provider Import"),
                isPresented: Binding(
                    get: { result != nil },
                    set: { if !$0 { result = nil } }
                )
            ) {
                Button(AppLocalized("OK"), role: .cancel) { result = nil }
            } message: {
                Text(result ?? "")
            }
    }
}

// MARK: - Provider Import Bottom Sheet

/// Bottom sheet offering "Import as Provider" vs "Add as Chat Attachment" for a
/// shared/opened Provider-export JSON. A real sheet (not .confirmationDialog)
/// so it pins to the bottom on iPad too, instead of floating a centered popover
/// card. [T-ios-provider-import-prompt-bottom-sheet]
private struct ProviderImportSheet: View {
    let onImport: () -> Void
    let onAttach: () -> Void
    let onCancel: () -> Void

    /// Set once the user taps any explicit button, so the `.onDisappear`
    /// safety-cleanup only fires for a genuine swipe-to-dismiss (no choice).
    @State private var chose = false

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Image(systemName: "doc.badge.gearshape")
                    .font(.system(size: 40))
                    .foregroundStyle(.tint)
                    .padding(.top, 8)
                Text(AppLocalized("Provider Configuration Detected"))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text(AppLocalized("This JSON file looks like an exported provider configuration. Import it as a new provider, or add it to the chat as a file attachment?"))
                    .font(.subheadline)
                    .foregroundStyle(MinisTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 10) {
                Button(action: { chose = true; onImport() }) {
                    Text(AppLocalized("Import as Provider"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button(action: { chose = true; onAttach() }) {
                    Text(AppLocalized("Add as Chat Attachment"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button(role: .cancel, action: { chose = true; onCancel() }) {
                    Text(AppLocalized("Cancel"))
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
            }
        }
        .padding(24)
        .presentationDetents([.height(360), .medium])
        .presentationDragIndicator(.visible)
        // Swipe-to-dismiss without tapping a button still needs cleanup.
        .onDisappear { if !chose { onCancel() } }
    }
}

// MARK: - Swipe-to-Send Hint

/// Floating "send arrow + Release to send" hint shown while the user is
/// dragging the input bar upward. Extracted out of `inputBar` because
/// inlining `.overlay { HStack { … } .offset(…).animation(…) }` deepens
/// SwiftUI's already-fragile generic chain on `inputBar.body` and crashes
/// the runtime type-metadata decoder via deep recursion
/// (`swift_getTypeByMangledName...`). Keeping the overlay as a single named
/// struct lets the parent's generic signature collapse to one slot.
///
/// - `progress` 0...1: drag distance as a fraction of the send threshold.
///   Arrow opacity = `min(1, progress * 1.4)`. Capsule opacity ramps in
///   over `[0.4, 0.8]` so it reaches full opacity exactly at the arming
///   fraction (`kSendSwipeArmFraction = 0.8`), where the haptic tick
///   fires and lifting the finger sends.
/// - `armFraction`: the threshold at which release fires send. Drives the
///   spring "pop" animation so the visual confirmation matches behavior.
/// - `location`: live fingertip position in the input bar's coordinate
///   space. The hint sits ~60pt above the finger (about one thumb-tip).

// MARK: - Nav Bar Modifiers

struct NavTitleFrameModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            // [NavTitleTopClip 2026-07-23] The principal titleView aligns to the
            // liquid-glass navbar's ~44pt band. Give it 46pt centered so tall
            // title glyphs (semibold 16pt + CJK/caps ascenders) render in full.
            //
            // [NavTitleTransitionClip 2026-07-23] Do NOT `.clipped()`. During a
            // push/pop transition the system interpolates the principal item's
            // frame/scale/alpha; a hard clip rectangle cuts the mid-transition
            // frames along the 46pt box far more aggressively than the steady
            // state (users saw the title sliced to half a line during the
            // animation). The 46pt frame only *sizes* the item for band
            // alignment — the single-row stack's natural height fits within
            // it at steady state, so there is nothing to clip away, and letting
            // transition frames render uncropped restores the
            // standard system title transition.
            content
                .frame(height: 46, alignment: .center)
        } else {
            content
        }
    }
}

struct NavBarStyleModifier: ViewModifier {
    @Binding var topSafeAreaInset: CGFloat

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            // [transparent-top] No white card on top: the bar is transparent
            // on iOS 26 too, so the wallpaper shows through and only the
            // back button floats over it. Content still extends behind the
            // bar; the collection view's contentInsetAdjustmentBehavior =
            // .automatic keeps messages starting below the bar.
            content
                .ignoresSafeArea(.container, edges: .top)
                .toolbarBackground(.hidden, for: .navigationBar)
        } else {
            // iOS 16–18: transparent navbar so the chat wallpaper runs
            // fullscreen under the title (the old opaque band hid it).
            content
                .toolbarBackground(.hidden, for: .navigationBar)
                .overlay(alignment: .top) {
                    // [T-ios-geometry-observer-crash] onGeometryChange replaces
                    // the GeometryReader scaffold (async-renderer SIGTRAP — see
                    // the floating-bar site). The proxy measures the same
                    // Color.clear the reader wrapped; ignoresSafeArea/frame
                    // stay outside it exactly as before, and the action's
                    // initial fire covers the old onAppear seed.
                    Color.clear
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.safeAreaInsets.top
                        } action: { topSafeAreaInset = $0 }
                        .ignoresSafeArea()
                        .frame(height: 0)
                }
        }
    }
}


// MARK: - Move To Session Sheet

private struct MoveToSessionSheet: View {
    // [P-06] 观察字号/主题字体，设置里一改这里立刻重绘。
    // 不能加 private：private 存储属性会把成员逐一初始化器一起压成 private，
    // 而这个结构体是在同文件的 AIChatView 里构造的。
    @ObservedObject var fontSettings = FontSettings.shared
    @ObservedObject var appearanceStudio = AppearanceStudio.shared
    let currentSessionId: String?
    let onSelect: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sessions: [ChatSession] = []
    /// [P-15] 默认只列当前人设的会话；打开这个才列全部人设（每条标注归属）。
    /// 一打开就把别人角色的会话全铺出来会让人慌，所以默认关。
    @State private var showAllPersonas = false
    @State private var searchText = ""
    @State private var searchMatchedIds: Set<String>?
    @State private var searchTask: Task<Void, Never>?

    /// Prefix used by ContentView for draft session IDs.
    private static let newSessionPrefix = "__new__"

    private var isSearching: Bool { !searchText.isEmpty }

    private var displayedSessions: [ChatSession] {
        let filtered = sessions.filter { $0.id != currentSessionId }
        guard let matchedIds = searchMatchedIds else { return filtered }
        return filtered.filter { matchedIds.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                if !isSearching {
                    Button {
                        let newId = "\(Self.newSessionPrefix)\(UUID().uuidString)"
                        dismiss()
                        onSelect(newId)
                    } label: {
                        Label(AppLocalized("New Chat"), systemImage: "plus.bubble")
                    }

                    // [P-15] 默认只看本角色。展开后每条会话会标出归属角色，
                    // 避免「我的会话怎么没了」。
                    Toggle(isOn: $showAllPersonas) {
                        Label(AppLocalized("Show chats from all personas"), systemImage: "person.2")
                    }
                    .onChange(of: showAllPersonas) { on in
                        reloadSessions(allPersonas: on)
                    }
                }

                Section(isSearching ? AppLocalized("Results") : AppLocalized("Recent")) {
                    ForEach(displayedSessions) { session in
                        Button {
                            dismiss()
                            onSelect(session.id)
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    highlightedText(
                                        session.title ?? AppLocalized("New Chat"),
                                        font: ChatFont.font(16, weight: .semibold),
                                        color: AppearanceStudio.shared.color(.primaryText, scope: ThemeColorLayer.chat)
                                    )
                                    .lineLimit(1)
                                    highlightedText(
                                        session.lastMessage ?? AppLocalized("No messages yet"),
                                        font: ChatFont.font(14),
                                        color: AppearanceStudio.shared.color(.secondaryText, scope: ThemeColorLayer.chat)
                                    )
                                    .lineLimit(1)
                                }
                                Spacer(minLength: 1)
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(relativeDate(session.updatedAt))
                                        .font(ChatFont.font(13))
                                        .foregroundStyle(AppearanceStudio.shared.color(.secondaryText, scope: ThemeColorLayer.chat).opacity(0.7))
                                    if showAllPersonas, let owner = personaName(for: session) {
                                        Text(owner)
                                            .font(ChatFont.font(11))
                                            .foregroundStyle(AppearanceStudio.shared.color(.secondaryText, scope: ThemeColorLayer.chat).opacity(0.6))
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: AppLocalized("Search chats..."))
            .onChange(of: searchText) { _ in scheduleSearch() }
            .navigationTitle(AppLocalized("Move to…"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Cancel")) { dismiss() }
                }
            }
        }
        .task {
            reloadSessions(allPersonas: showAllPersonas)
        }
    }

    /// 当前人设的会话；showAllPersonas 时按人设逐个拉取再合并。
    private func reloadSessions(allPersonas: Bool) {
        if allPersonas {
            var merged: [ChatSession] = []
            for persona in PersonaStore.shared.personas {
                merged += ChatStore.shared.listSessions(personaId: persona.id)
            }
            sessions = merged.filter { !$0.isChild }
        } else {
            sessions = ChatStore.shared.listSessions().filter { !$0.isChild }
        }
    }

    /// 会话归属的角色名；本角色返回 nil（不用标）。
    private func personaName(for session: ChatSession) -> String? {
        let ownerId = session.personaId ?? PersonaStore.defaultPersonaID
        guard ownerId != PersonaStore.currentID() else { return nil }
        return PersonaStore.shared.personas.first(where: { $0.id == ownerId })?.name
    }

    // MARK: - Search

    private func scheduleSearch() {
        searchTask?.cancel()
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            searchMatchedIds = nil
            return
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            let results = await ChatStore.shared.searchSessions(query: query)
            if !Task.isCancelled {
                // [P-15] 搜索本来就跨所有人设（SQL 不按 persona 过滤）。
                // 列表只看本角色时，搜索结果也必须收在同一范围内，
                // 否则会出现「搜到一条点进去却不在列表里」的会话。
                let visible = Set(sessions.map(\.id))
                let ids = showAllPersonas ? results.map(\.session.id) : results.map(\.session.id).filter { visible.contains($0) }
                searchMatchedIds = Set(ids)
            }
        }
    }

    // MARK: - Highlight

    @ViewBuilder
    private func highlightedText(_ text: String, font: Font, color: Color) -> some View {
        if isSearching, let query = Optional(searchText.trimmingCharacters(in: .whitespaces)),
           !query.isEmpty, text.range(of: query, options: .caseInsensitive) != nil {
            buildHighlighted(text, query: query, font: font, color: color)
        } else {
            Text(text).font(font).foregroundStyle(color)
        }
    }

    private func buildHighlighted(_ text: String, query: String, font: Font, color: Color) -> Text {
        let lower = text.lowercased()
        let lowerQ = query.lowercased()
        var result = Text("")
        var current = text.startIndex

        while current < text.endIndex,
              let range = lower.range(of: lowerQ, range: current..<lower.endIndex) {
            if current < range.lowerBound {
                result = result + Text(text[current..<range.lowerBound])
                    .font(font).foregroundColor(color)
            }
            result = result + Text(text[range])
                .font(font).foregroundColor(ChatColors.accent).bold()
            current = range.upperBound
        }
        if current < text.endIndex {
            result = result + Text(text[current..<text.endIndex])
                .font(font).foregroundColor(color)
        }
        return result
    }

    // MARK: - Relative Date

    private func relativeDate(_ date: Date) -> String {
        let now = Date()
        let calendar = Calendar.current
        let seconds = Int(now.timeIntervalSince(date))
        if calendar.isDateInToday(date) {
            if seconds < 60 {
                return AppLocalized("Just now")
            } else if seconds < 3600 {
                let mins = seconds / 60
                return "\(mins) min ago"
            } else {
                let hrs = seconds / 3600
                return "\(hrs) hr ago"
            }
        } else if calendar.isDateInYesterday(date) {
            return AppLocalized("Yesterday")
        } else {
            let diff = calendar.dateComponents([.day], from: date, to: now)
            if let days = diff.day, days < 7 {
                let formatter = DateFormatter()
                formatter.dateFormat = "EEEE"
                return formatter.string(from: date)
            }
            let formatter = DateFormatter()
            formatter.dateFormat = "M/d"
            return formatter.string(from: date)
        }
    }
}

// MARK: - UIView helpers

private extension UIView {
    /// Walk the responder chain to find the nearest UIViewController.
    var nearestViewController: UIViewController? {
        var responder: UIResponder? = self
        while let r = responder {
            if let vc = r as? UIViewController { return vc }
            responder = r.next
        }
        return nil
    }
}

// MARK: - Face ID Session Lock Overlay
//
// Encapsulates the entire Face ID gate (state + overlay UI + lifecycle
// observers) into a self-contained `View` so that AIChatView's body
// only references it as a single opaque type. This keeps the chat
// body's generic-type depth bounded — earlier inlined attempts pushed
// `__swift_instantiateConcreteTypeFromMangledNameV2` into runtime
// metadata recursion and crashed with EXC_BAD_ACCESS at the stack
// guard region on iOS 26.
private struct SessionLockGateOverlay: View {
    // [P-06] 观察字号/主题字体，设置里一改这里立刻重绘。
    // 不能加 private：private 存储属性会把成员逐一初始化器一起压成 private，
    // 而这个结构体是在同文件的 AIChatView 里构造的。
    @ObservedObject var fontSettings = FontSettings.shared
    @ObservedObject var appearanceStudio = AppearanceStudio.shared
    let sessionId: String?

    @ObservedObject private var store = SessionLockStore.shared
    @Environment(\.scenePhase) private var scenePhase
    /// True while an LAContext prompt is in flight — suppresses repeated
    /// auto-prompts when the system overlay itself transiently resigns
    /// the chat view.
    @State private var promptInFlight = false
    /// Set after a failed / cancelled prompt so the overlay renders a
    /// tap-to-retry affordance instead of immediately re-prompting.
    @State private var attemptFailed = false

    var body: some View {
        Group {
            if shouldShow {
                gateView
            }
        }
        .onAppear { evaluate(reason: "onAppear") }
        .onDisappear {
            // [T-faceid-lock-on-exit 2026-05-21] "Lock on exit" mode
            // (idleTimeoutSeconds < 0): clear this session's unlock as
            // soon as the chat view leaves the screen (user popped back
            // to the sidebar / pushed a settings page / navigated to
            // another session). Without this, the unlock stamp survives
            // until the app backgrounds, which doesn't match the user's
            // intent of "locking the moment I leave this chat".
            //
            // Positive idle windows are NOT cleared here — they keep
            // the stamp so navigating away and back within the window
            // doesn't re-prompt for Face ID.
            if let sid = sessionId, store.isLocked(sid), store.idleTimeoutSeconds < 0 {
                store.clearUnlock(sid)
                attemptFailed = false
            }
        }
        .onChange(of: scenePhase) { newPhase in
            handleScene(newPhase)
        }
        .onChange(of: sessionId) { _ in
            attemptFailed = false
            promptInFlight = false
            evaluate(reason: "sessionIdChanged")
        }
    }

    private var shouldShow: Bool {
        guard let sid = sessionId, !sid.isEmpty else { return false }
        return store.isVisuallyLocked(sid)
    }

    private var gateView: some View {
        ZStack {
            Rectangle()
                .fill(appearanceStudio.glassEnabled
                      ? AnyShapeStyle(.regularMaterial)
                      : AnyShapeStyle(AppearanceStudio.shared.color(.canvas, scope: ThemeColorLayer.chat)))
                .ignoresSafeArea()
                .overlay {
                    AppearanceStudio.shared.color(.canvas, scope: ThemeColorLayer.chat).opacity(0.4)
                        .ignoresSafeArea()
                }

            VStack(spacing: 18) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 56, weight: .light))
                    .foregroundStyle(MinisTheme.secondaryText)

                Text("This session is locked")
                    .font(ChatFont.font(18, weight: .semibold))

                Text(attemptFailed
                     ? "Authentication failed. Tap to try again."
                     : "Tap to unlock with \(BiometricAuth.biometryDisplayName)")
                    .font(ChatFont.font(14))
                    .foregroundStyle(MinisTheme.secondaryText)
                    .multilineTextAlignment(.center)

                Button {
                    promptForBiometricUnlock()
                } label: {
                    Label(attemptFailed
                          ? AppLocalized("Try again")
                          : AppLocalized("Unlock"),
                          systemImage: "faceid")
                        .font(ChatFont.font(16, weight: .semibold))
                        .padding(.horizontal, 22).padding(.vertical, 10)
                        .background(ChatColors.accent, in: Capsule())
                        .foregroundStyle(ChatColors.primaryText)
                }
            }
            .padding(.horizontal, 32)
        }
        .contentShape(Rectangle())
        .onTapGesture { promptForBiometricUnlock() }
        .transition(.opacity)
    }

    private func evaluate(reason: String) {
        guard let sid = sessionId, !sid.isEmpty else { return }
        guard store.globalEnabled, BiometricAuth.isAvailable else { return }
        guard store.isLocked(sid) else { return }
        store.relockIfIdleExpired(sid)
        guard !store.isCurrentlyUnlocked(sid) else { return }
        guard !promptInFlight, !attemptFailed else { return }
        promptForBiometricUnlock()
    }

    private func promptForBiometricUnlock() {
        guard let sid = sessionId, !sid.isEmpty else { return }
        guard !promptInFlight else { return }
        promptInFlight = true
        Task { @MainActor in
            let reason = AppLocalized("Unlock this chat session")
            let ok = await BiometricAuth.authenticate(reason: reason)
            promptInFlight = false
            if ok {
                store.noteUnlock(sid)
                attemptFailed = false
            } else {
                attemptFailed = true
            }
        }
    }

    private func handleScene(_ phase: ScenePhase) {
        switch phase {
        case .background, .inactive:
            // [T-faceid-lock-background-timeout 2026-05-21] Previously
            // cleared the per-session unlock stamp unconditionally on
            // background/inactive, which made the idle timeout setting
            // (e.g. "10 minutes") behave as if it were "Lock on exit":
            // any backgrounding instantly re-locked the chat. Honor the
            // user's chosen idle window now — only clear the unlock if
            // they explicitly chose "Lock on exit" (idle < 0). For
            // positive idle values the stamp is kept and re-evaluated
            // on .active via evictIdleExpired() + evaluate().
            if let sid = sessionId, store.isLocked(sid) {
                if store.idleTimeoutSeconds < 0 {
                    store.clearUnlock(sid)
                }
                attemptFailed = false
            }
        case .active:
            store.evictIdleExpired()
            evaluate(reason: "scenePhase.active")
        @unknown default:
            break
        }
    }
}

// MARK: - Speech Language Picker Sheet

// MARK: - Compact Summary Sheet

struct CompactSummarySheet: View {
    // [P-06] 观察字号/主题字体，设置里一改这里立刻重绘。
    @ObservedObject var fontSettings = FontSettings.shared
    @ObservedObject var appearanceStudio = AppearanceStudio.shared
    let summary: String
    /// Optional revert action. When provided, a "Revert Compact" button is shown
    /// below the summary; tapping it invokes the closure (typically wired to
    /// AIChatViewModel.revertCompact()) and dismisses the sheet.
    var onRevert: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var showRevertConfirm = false

    /// [P-06] 上面多了 private 的 @ObservedObject，成员逐一初始化器会跟着变 private，
    /// 而这个结构体在 ChatMessageViews / CollectionViewMessageListV3 里跨文件构造，
    /// 所以显式写一个 internal 的初始化器。
    init(summary: String, onRevert: (() -> Void)? = nil) {
        self.summary = summary
        self.onRevert = onRevert
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                SelectableTextView(text: summary)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                if onRevert != nil {
                    Divider()
                    Button(role: .destructive) {
                        showRevertConfirm = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.uturn.backward")
                            Text("Revert Compact")
                        }
                        .font(ChatFont.font(15, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ChatColors.destructive)
                }
            }
            .navigationTitle("Compact Summary")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(MinisTheme.secondaryText)
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        UIPasteboard.general.string = summary
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    } label: {
                        Image(systemName: copied ? "checkmark.circle.fill" : "doc.on.doc.fill")
                            .foregroundStyle(copied ? ChatColors.success : .secondary)
                    }
                }
            }
            .alert("Revert this compact?", isPresented: $showRevertConfirm) {
                Button("Cancel", role: .cancel) {}
                Button("Revert", role: .destructive) {
                    let action = onRevert
                    dismiss()
                    action?()
                }
            } message: {
                Text("The summary will be discarded and the messages it covered will become active again. This may push the conversation past the model's context window — if that happens, long-press a message to re-compact from that point.")
            }
        }
        .presentationDetents([.large])
    }
}

/// UITextView wrapper for efficient rendering of long selectable text.
private struct SelectableTextView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.font = .systemFont(ofSize: 14)
        tv.textColor = .label
        tv.backgroundColor = .clear
        tv.textContainerInset = UIEdgeInsets(top: 0, left: 0, bottom: 20, right: 0)
        tv.textContainer.lineFragmentPadding = 0
        tv.showsVerticalScrollIndicator = true
        tv.alwaysBounceVertical = true
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        if tv.text != text {
            tv.text = text
        }
    }
}

// MARK: - Token Usage Sheet

private struct TokenUsageSheet: View {
    @ObservedObject var vm: AIChatViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                let s = vm.sessionTokenStats

                Section("Context") {
                    StatRow(label: "Context Used", value: formatted(s.context), icon: "text.alignleft")
                    if let window = vm.currentModelContextWindow {
                        StatRow(label: "Context Window", value: formatted(window), icon: "arrow.left.and.right")
                    }
                    if let maxOut = vm.currentModelMaxOutputTokens {
                        StatRow(label: "Max Output", value: formatted(maxOut), icon: "arrow.up.to.line")
                    }
                }

                if let thinkingInfo = vm.currentModelThinkingInfo {
                    Section("Thinking") {
                        StatRow(label: "Thinking", value: thinkingInfo.enabled ? "On" : "Off", icon: "lightbulb", customIcon: Image("ThinkingIcon"))
                        if thinkingInfo.enabled {
                            StatRow(label: "Level", value: thinkingInfo.level, icon: "slider.horizontal.3")
                        }
                        StatRow(label: "Supported", value: thinkingInfo.supported ? "Yes" : "No", icon: "checkmark.circle")
                        // [Phase 0] Thinking tokens, session total — a subset
                        // of Output (completion_tokens already includes
                        // reasoning), shown on its own row so the invisible
                        // spend is visible. 0 when the provider does not
                        // report reasoning separately (Anthropic).
                        StatRow(label: "Thinking Tokens", value: formatted(s.thinking), icon: "brain")
                    }
                }

                // [T-thinking-diag] 这次请求实际发出去什么。Release 版没有调试口，
                // 这是手机上唯一能看到"到底要不要了思考"的地方。
                if let last = LastThinkingResolve.shared.current() {
                    Section("Thinking (Last Request)") {
                        StatRow(label: "Rule", value: last.rule, icon: "doc.text")
                        StatRow(label: "Level Sent", value: last.level, icon: "slider.horizontal.3")
                        StatRow(label: "Fields Sent",
                                value: last.keys.isEmpty ? "无" : last.keys.joined(separator: ", "),
                                icon: "arrow.up.doc")
                        StatRow(label: "Catalog Flag", value: last.supportsReasoning, icon: "tag")
                        StatRow(label: "Mistral Endpoint", value: last.isMistral ? "Yes" : "No", icon: "network")
                        if !last.gates.isEmpty {
                            StatRow(label: "Gates", value: last.gates.joined(separator: " "), icon: "exclamationmark.triangle")
                        }
                        if let heal = LastThinkingResolve.shared.currentSelfHeal() {
                            StatRow(label: "Auto-heal", value: heal, icon: "bandage")
                        }
                    }
                }

                Section("Tokens (Session Total)") {
                    let inputTotal = s.input + s.cacheRead + s.cacheWrite
                    StatRow(label: "Input (incl. cache)", value: formatted(inputTotal), icon: "arrow.down.circle")
                    StatRow(label: "Output", value: formatted(s.output), icon: "arrow.up.circle")
                }

                Section("Cache (Session Total)") {
                    StatRow(label: "Cache Read", value: formatted(s.cacheRead), icon: "arrow.triangle.2.circlepath")
                    StatRow(label: "Cache Write", value: formatted(s.cacheWrite), icon: "square.and.arrow.down")
                    // [T-ios-token-usage-cache-hit-rate] Cache hit rate = cache read
                    // over total input (incl. cache) — the same denominator as the
                    // "Input (incl. cache)" row above (input + cacheRead + cacheWrite).
                    // Shows how much of this session's input was served from cache.
                    let totalInput = s.input + s.cacheRead + s.cacheWrite
                    if totalInput > 0 && s.cacheRead > 0 {
                        let hitRate = Double(s.cacheRead) / Double(totalInput) * 100
                        StatRow(label: "Cache Hit Rate", value: String(format: "%.1f%%", hitRate), icon: "percent")
                    }
                }

                // [Phase 0] Per-section breakdown of the last request. The
                // rows are BPE counts of what was actually sent; Interface
                // Total is the provider's own prompt_tokens for the same
                // request. Protocol & Environment = ambient block +
                // Unattributed, so the rows sum to the interface total.
                // Unattributed is the gap the plan's 8.5K hunt is after:
                // framing, role markers, tool-call wrappers, and tokenizer
                // drift. Thinking is output-side and excluded from the
                // input closure math.
                if let ledger = vm.lastRequestLedger {
                    Section("Breakdown (Last Request)") {
                        StatRow(label: "System", value: formatted(ledger.systemTokens), icon: "text.alignleft")
                        StatRow(label: "Tools", value: formatted(ledger.toolsTokens), icon: "wrench")
                        StatRow(label: "Skills", value: formatted(ledger.skillsTokens), icon: "square.stack")
                        StatRow(label: "Memory", value: formatted(ledger.memoryTokens), icon: "brain")
                        StatRow(label: "History", value: formatted(ledger.historyTokens), icon: "clock.arrow.circlepath")
                        StatRow(label: "Thinking (output)", value: formatted(ledger.thinkingTokens), icon: "lightbulb")
                        StatRow(label: "Protocol & Environment", value: formatted(ledger.protocolTokens ?? ledger.ambientTokens), icon: "network")
                        if let total = ledger.interfacePromptTokens {
                            StatRow(label: "Interface Total", value: formatted(total), icon: "checkmark.circle")
                            if let unattributed = ledger.unattributedTokens {
                                let pct = total > 0 ? Double(unattributed) / Double(total) * 100 : 0
                                StatRow(label: "Unattributed", value: "\(formatted(unattributed)) (\(String(format: "%.1f%%", pct)))", icon: "questionmark.circle")
                            }
                        } else {
                            StatRow(label: "Interface Total", value: "—", icon: "checkmark.circle")
                        }
                    }
                }

                Section("Speed") {
                    let speed = vm.sessionOutputTokensPerSecond
                    StatRow(label: "Output Speed", value: speed > 0 ? String(format: "%.1f tok/s", speed) : "—", icon: "speedometer")
                }

                Section("Agent Loop") {
                    StatRow(label: "Total Loops", value: "\(s.loopCount)", icon: "repeat")
                }
            }
            .navigationTitle("Session Token Usage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func formatted(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }
}

private struct StatRow: View {
    let label: LocalizedStringKey
    let value: String
    let icon: String
    var customIcon: Image?

    var body: some View {
        HStack {
            if let customIcon {
                Label {
                    Text(label)
                } icon: {
                    customIcon
                        .resizable()
                        .frame(width: 14, height: 14)
                }
            } else {
                Label(label, systemImage: icon)
            }
            Spacer()
            Text(value)
                .foregroundStyle(MinisTheme.secondaryText)
                .monospacedDigit()
        }
    }
}

// MARK: - Empty Chat Directory Timeline

/// Onboarding view rendered in the center of a New Chat (no messages yet).
/// Shows the per-session vs cross-session directory layout under
/// `/var/minis/` as a 2-column folder grid so the user understands what's
/// available before typing.
///
/// Source-of-truth for the descriptions: AIChatViewModel.swift system-prompt
/// directory listing (`Shared directory /var/minis/ ...`). Keep them aligned
/// when either side changes.
private struct EmptyChatDirectoryTimeline: View {
    // [P-06] 观察字号/主题字体，设置里一改这里立刻重绘。
    // 不能加 private：private 存储属性会把成员逐一初始化器一起压成 private，
    // 而这个结构体是在同文件的 AIChatView 里构造的。
    @ObservedObject var fontSettings = FontSettings.shared
    @ObservedObject var appearanceStudio = AppearanceStudio.shared
    var onBrowse: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "lightbulb")
                    .font(ChatFont.font(11, weight: .semibold))
                    .foregroundStyle(ChatColors.secondaryText)
                Text("Workspace layout")
                    .font(ChatFont.font(12, weight: .semibold))
                    .foregroundStyle(ChatColors.secondaryText)
            }
            Text("Each chat gets its own **workspace**, **attachments**, **offloads**, and **browser** folders — wiped when the session ends.")
                .font(ChatFont.font(12))
                .foregroundStyle(ChatColors.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            Text("All chats share **shared**, **skills**, and **memory** — persistent across sessions.")
                .font(ChatFont.font(12))
                .foregroundStyle(ChatColors.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(action: onBrowse) {
                    HStack(spacing: 4) {
                        Image(systemName: "folder.fill")
                            .font(ChatFont.font(10, weight: .semibold))
                        Text("Browse Chat Files")
                            .font(ChatFont.font(11, weight: .semibold))
                    }
                    .foregroundStyle(ChatColors.primaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule().fill(ChatColors.secondaryBg)
                    )
                    .overlay(
                        Capsule().stroke(ChatColors.toolBorder, lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 460, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(ChatColors.secondaryBg.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(ChatColors.toolBorder, lineWidth: 0.5)
        )
        .fixedSize(horizontal: false, vertical: true)
    }
}


// MARK: - Session Loading Card

/// Three-dot carousel indicator: dots pulse in a staggered wave. The single
/// loading language for the session-entry path (loading card, in-place reload,
/// kernel boot) — replaces every system ProgressView spinner there, so the
/// old "菊花" never appears after / alongside the new loading UI.
struct LoadingDotsView: View {
    /// [P-25] 会话加载卡和内核启动遮罩共用这一组尺寸，别再各写各的。
    static let unifiedDotSize: CGFloat = 9
    static let unifiedFrameHeight: CGFloat = 22

    var dotSize: CGFloat = 10
    // [T-tokenize-all-colors] accent→ ChatColors.accent was hard-coded blue;
    // follow the theme's accent so a warm palette doesn't leave a stray blue dot.
    // [batch8b] `ChatColors` is @MainActor; a member default value is
    // evaluated in a nonisolated context, so the snapshot (nonisolated) path
    // is used here instead — the resolved hex is identical.
    var color: Color = Color(AppearanceStudio.uiColorSnapshot(.accent, scope: ThemeColorLayer.chat))
    @State private var animating = false

    var body: some View {
        HStack(spacing: dotSize * 0.7) {
            ForEach(0..<3, id: \.self) { i in
                Circle()
                    .fill(color)
                    .frame(width: dotSize, height: dotSize)
                    .scaleEffect(animating ? 1.0 : 0.55)
                    .opacity(animating ? 0.95 : 0.3)
                    .animation(
                        .easeInOut(duration: 0.5)
                            .repeatForever(autoreverses: true)
                            .delay(Double(i) * 0.16),
                        value: animating
                    )
            }
        }
        .onAppear { animating = true }
    }
}

/// Loading placeholder shown while ENTERING a session whose messages haven't
/// loaded yet — replaces the bare system spinner for that first-open moment
/// (black screen → lone spinner → content snap). Just the bare three-dot
/// carousel, centered — no card container or label (visual-simplification
/// feedback: the rounded material box + "Loading conversation…" text read as
/// too heavy). The container's transition fades/scales it out when loading
/// completes. Reload paths with content on screen never show this — see the
/// isLoadingSession overlay in AIChatView.
private struct SessionLoadingCard: View {
    var body: some View {
        LoadingDotsView(dotSize: LoadingDotsView.unifiedDotSize)
            .frame(height: 24)
    }
}

/// [voice-correction §6] Build the conversation context for a correction: the last user
/// message and the agent reply that followed it.
///
/// Reads the in-memory `messages` the chat is already rendering — §12.1 explicitly forbids
/// a DB query here, since this runs on the correction path. Both halves are truncated by
/// `ConversationContextTruncator` (500-char soft cap, extended to the next sentence
/// terminator so a quoted fragment never ends mid-sentence).
///
/// This is what lets correction work on a FRESH INSTALL. With both learned tables empty and
/// no context, the prompt has no evidence at all and the model correctly refuses to change
/// anything — which is exactly why the suggestion icon never appeared on a new device.
func voiceCorrectionContext(from messages: [ChatMessage]) -> ConversationContext {
    // Budgeted builder (2026-07-16): sentence-split + segment + rarity-rank the
    // recent turns, expanding the message count under a 5k-char budget, instead
    // of the original "last user + reply, first 500 chars each". §12.1 still
    // holds — this reads only the in-memory messages the chat is rendering.
    // Only real conversation turns feed the context. compactDivider and
    // systemInfo rows would otherwise be classified as "assistant" and leak
    // UI copy into the rare-terms digest.
    let source = messages
        .filter { $0.role == .user || $0.role == .assistant }
        .map { msg -> CorrectionSourceMessage in
            // Assistant turns keep their prose in `blocks` (text blocks), not
            // in `content` — reading only `content` silently dropped every AI
            // reply from the correction context. `content` can also hold a
            // stale FRAGMENT alongside full blocks (observed: a 34-char title
            // while the reply lived in blocks), so for assistant turns the
            // text blocks are the source of truth and `content` is only the
            // fallback. Tool/thinking/info blocks stay out — their payloads
            // are commands and traces, not conversational vocabulary.
            var text = msg.content
            if msg.role == .assistant, !msg.blocks.isEmpty {
                let blockText = msg.blocks
                    .filter { $0.kind == .text }
                    .map(\.content)
                    .joined(separator: "\n")
                if !blockText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    text = blockText
                }
            }
            return CorrectionSourceMessage(role: msg.role == .user ? .user : .assistant,
                                           text: TypedVocabularyBuilder.stripAttachmentMarkup(text))
        }
    return CorrectionContextBuilder.build(messages: source)
}

/// [T-browser-download-ux-v2] Sheet item for "Show in Files" from the
/// downloads panel: opens the file browser rooted at the session workspace
/// and highlights this filename.
struct DownloadLocateTarget: Identifiable {
    let filename: String
    var id: String { filename }
}

// MARK: - 加号面板功能项类型定义

public enum PlusPanelItemType: String, CaseIterable, Identifiable {
    // Page 1: 常用互动与创作 (8项)
    case photo = "photo"         // 照片与视频
    case camera = "camera"       // 拍照
    case doc = "doc"             // 发送文件
    case voice = "voice"         // 语音设置 (醒醒专属)
    case sparkles = "sparkles"   // 模型切换
    case newChat = "newChat"     // 新建对话
    case slash = "slash"         // 斜杠指令

    // Page 2: 扩展工具与环境能力 (8项)
    case skills = "skills"       // 会话技能
    case mcps = "mcps"           // MCP工具
    case memory = "memory"       // 会话记忆
    case terminal = "terminal"   // 终端
    case browser = "browser"     // 浏览器
    case files = "files"         // 会话文件
    case gauge = "gauge"         // Token用量
    case share = "share"         // 导出对话

    // Page 3: 会话空间整理 (2项)
    case compactHistory = "compactHistory" // 压缩上下文
    case clearChat = "clearChat"           // 清空当前对话

    // [T-composer-nomic 11-10] 语音输入:从输入栏那颗话筒搬进加号抽屉。
    case voiceInput = "voiceInput"

    // [input-bar-typing-dots] 思考强度:原来挂在对话框顶上的 thinking
    // badge,顶栏拿掉之后搬进加号抽屉,同一张 ThinkingLevelSheetView。
    case thinking = "thinking"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .photo: return "照片与视频"
        case .camera: return "拍照"
        case .doc: return "发送文件"
        case .voice: return "语音设置"
        case .sparkles: return "模型切换"
        case .newChat: return "新建会话"
        case .slash: return "斜杠指令"
        case .skills: return "会话技能"
        case .mcps: return "MCP工具"
        case .memory: return "会话记忆"
        case .terminal: return "终端"
        case .browser: return "浏览器"
        case .files: return "会话文件"
        case .gauge: return "Token用量"
        case .share: return "导出会话"
        case .compactHistory: return "压缩上下文"
        case .clearChat: return "清空当前对话"
        case .voiceInput: return "语音输入"
        case .thinking: return "思考强度"
        }
    }

    /// 精致可爱的实体矢量图标（原生系统符号，零编译负担，质感饱满）
    public var systemImageName: String {
        switch self {
        case .photo: return "photo.fill"
        case .camera: return "camera.fill"
        case .doc: return "doc.fill"
        case .voice: return "waveform.circle.fill"
        case .sparkles: return "sparkles"
        case .newChat: return "square.and.pencil"
        case .slash: return "slash.circle.fill"
        case .skills: return "puzzlepiece.extension.fill"
        case .mcps: return "wrench.and.screwdriver.fill"
        case .memory: return "brain.head.profile"
        case .terminal: return "terminal.fill"
        case .browser: return "globe"
        case .files: return "folder.fill"
        case .gauge: return "gauge.with.needle.fill"
        case .share: return "square.and.arrow.up.fill"
        case .compactHistory: return "arrow.down.right.and.arrow.up.left"
        case .clearChat: return "trash"
        case .voiceInput: return "mic.fill"
        case .thinking: return "brain"
        }
    }
}

// MARK: - 微信式表情包底栏抽屉面板 (ChatStickerPanel)

struct ChatStickerPanel: View {
    // [P-06] 观察字号/主题字体，设置里一改这里立刻重绘。
    @ObservedObject var fontSettings = FontSettings.shared
    @ObservedObject var appearanceStudio = AppearanceStudio.shared
    enum ActivePanelSheet: Identifiable {
        case add(initialData: Data?)
        case edit(StickerItem)
        case preview(StickerItem)
        /// [04b-2 §3] The batch file import used to be a second `.sheet` on this
        /// same view. One presentation per level — folding it in here keeps the
        /// panel at exactly one sheet.
        case importFiles

        var id: String {
            switch self {
            case .add(let d):
                return "add_\(d?.count ?? 0)"
            case .edit(let item):
                return "edit_\(item.id)"
            case .preview(let item):
                return "preview_\(item.id)"
            case .importFiles:
                return "importFiles"
            }
        }
    }

    @ObservedObject var vm: AIChatViewModel
    /// 收起整个表情宫格（输入栏上的表情键也走同一条路）。
    var onClose: () -> Void = {}
    @ObservedObject private var store = StickerStore.shared

    @State private var selectedCategory: String = "全部"
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showPhotosPicker: Bool = false
    @State private var activeSheet: ActivePanelSheet?
    @State private var isManageMode: Bool = false
    @State private var selectedStickerIds: Set<String> = []
    /// [T-sticker-measure] 一格的真实高度,当场量出来的。
    ///
    /// 以前写死 89(图 72 + 间隔 4 + 标题一行 13),字号一调、字体一换就对不上,
    /// 面板定下来之后第三行被底边切掉一截。现在量第一格再乘行数。
    @State private var measuredCellHeight: CGFloat = 89
    /// [P-07-cache] `currentStickers` 以前是现算的:面板盯着整个 vm,AI 流式
    /// 每跳一帧 body 就重跑一次筛选排序,格子再重比一次。缓存下来,只在真变了
    /// (曲库 / 分类)才重算。
    @State private var cachedStickers: [StickerItem] = []


    /// [T-composer-four] 宫格像输入法一样从输入栏下面吸出来：高度固定一档，
    /// 内容超出就在格子里滚，抽屉本身不跟着长高，避免把消息区挤没。
    /// 这里只定义内容高度——输入栏那条底下那截安全区由 ComposerSurface 的
    /// ignoresSafeArea 铺满，宫格自身的底色也用 clear，两段之间不留缝。
    ///
    /// [T-sticker-rows] 高度按整行算，不按「差不多」算：一格的实测高度是
    /// 图 72 + 间隔 4 + 标题一行约 13 ≈ 89，格间距 12，格子上下留白 8 / 16，
    /// 两整行就是 8 + 89 + 12 + 89 + 16 = 214。以前写死 274 减掉顶栏 52 只剩
    /// 222，比两行多 8 —— 多出来的这 8 刚好把第三行切掉一截，看着像「被面板
    /// 吃掉了半个贴纸」。现在按整行给，行永远完整，超出靠滚动（开了指示条）。
    private static let stickerRowHeight: CGFloat = 89
    private static let stickerGridSpacing: CGFloat = 12
    private static let stickerGridPadding: CGFloat = 8 + 16
    private static let visibleStickerRows: CGFloat = 2

    /// 顶部选项卡 + 标签栏那一条占的高度。
    private var chromeHeight: CGFloat { 52 }

    /// 宫格自身可滚的那块高度：整行 + 上下留白。
    private var gridHeight: CGFloat {
        Self.visibleStickerRows * measuredCellHeight
            + (Self.visibleStickerRows - 1) * Self.stickerGridSpacing
            + Self.stickerGridPadding
    }

    /// 面板总高 = 顶栏 + 整行宫格。
    private var panelHeight: CGFloat { chromeHeight + gridHeight }

    private var displayCategories: [String] {
        // [P-08] 分类标签要跟 store.categories 走。原来写死 ["全部","常用"]，
        // 登记时却能选 10 个分类，选完回抽屉找不到那个标签。
        ["全部", "常用"] + store.categories
    }

    private var currentStickers: [StickerItem] { cachedStickers }

    /// 重算缓存。只在分类变了、曲库变了、面板刚打开时调。
    private func rebuildStickerCache() {
        if selectedCategory == "常用" {
            let used = store.stickers.filter { $0.useCount > 0 }.sorted(by: { $0.useCount > $1.useCount })
            cachedStickers = used.isEmpty ? store.stickers : used
        } else if selectedCategory == "全部" {
            cachedStickers = store.stickers
        } else {
            cachedStickers = store.stickers.filter { $0.category == selectedCategory }
        }
    }

    /// [04b-2 §3/§6] Batch import from `DocumentCopyPicker` (copy mode, so the
    /// URLs are plain file: URLs in tmp and need no security scope). Extracted
    /// from the old `.fileImporter` closure unchanged apart from the optional
    /// grant and the category pick.
    private func importStickerFiles(_ urls: [URL]) {
        let targetCategory = (selectedCategory != "常用" && selectedCategory != "全部") ? selectedCategory : "日常"
        Task {
            var addedCount = 0
            for url in urls {
                // Optional grant, not a gate: a copy-mode URL has no scope to
                // enter, so a `guard … else continue` would skip every file.
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
                if data.count > 15 * 1024 * 1024 { continue }
                let name = url.deletingPathExtension().lastPathComponent
                let title = name.isEmpty ? "表情包" : name
                let added = await MainActor.run {
                    store.addSticker(
                        imageData: data,
                        title: title,
                        content: "",
                        scenario: "",
                        shortDesc: title,
                        category: targetCategory
                    )
                }
                if added != nil { addedCount += 1 }
            }
            if addedCount > 0 {
                await MainActor.run {
                    MinisToast.show(AppLocalized("成功导入 \(addedCount) 个表情"), systemImage: "checkmark.circle.fill")
                }
            }
        }
    }

    /// [T-composer-four] 5 列：一屏能扫完一整包，单格小一点更精致（稿子里的样子）。
    private let columns = Array(
        repeating: GridItem(.flexible(), spacing: 8),
        count: 5
    )

    init(
        vm: AIChatViewModel,
        onClose: @escaping () -> Void = {},
        onSelectSticker: ((StickerItem) -> Void)? = nil
    ) {
        self.vm = vm
        self.onClose = onClose
        self.onSelectSticker = onSelectSticker
    }

    var onSelectSticker: ((StickerItem) -> Void)?

    public var body: some View {
        VStack(spacing: 0) {
            // 顶部分类与功能操作栏
            if isManageMode {
                // 管理模式操作栏
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                            isManageMode = false
                            selectedStickerIds.removeAll()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark")
                                .font(ChatFont.font(11, weight: .bold))
                            Text("完成")
                                .font(ChatFont.font(12, weight: .semibold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(CSSThemeVariables.accent())
                        .foregroundStyle(CSSThemeVariables.accentFg())
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Text("已选 \(selectedStickerIds.count) 项")
                        .font(ChatFont.font(12, weight: .medium))
                        .foregroundStyle(CSSThemeVariables.textMain())

                    Spacer()

                    // 全选 / 取消全选
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        let allIds = Set(currentStickers.map(\.id))
                        if selectedStickerIds.count == allIds.count && !allIds.isEmpty {
                            selectedStickerIds.removeAll()
                        } else {
                            selectedStickerIds = allIds
                        }
                    } label: {
                        Text(selectedStickerIds.count == currentStickers.count && !currentStickers.isEmpty ? AppLocalized("取消全选") : AppLocalized("全选"))
                            .font(ChatFont.font(12, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(CSSThemeVariables.optionBg())
                            .foregroundStyle(CSSThemeVariables.textMain())
                            .overlay(
                                Capsule().strokeBorder(CSSThemeVariables.optionBorder(), lineWidth: 1.0)
                            )
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    // 批量移动分类菜单
                    Menu {
                        ForEach(store.categories, id: \.self) { cat in
                            Button {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                let moved = store.batchMoveCategory(ids: selectedStickerIds, newCategory: cat)
                                MinisToast.show(AppLocalized("已将 \(moved) 个表情移动至「\(cat)」"))
                                selectedStickerIds.removeAll()
                            } label: {
                                Text(cat)
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder.fill")
                                .font(ChatFont.font(11))
                            Text("移至抽屉")
                                .font(ChatFont.font(12, weight: .medium))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(CSSThemeVariables.optionBg())
                        .foregroundStyle(selectedStickerIds.isEmpty ? CSSThemeVariables.textDim() : CSSThemeVariables.textMain())
                        .overlay(
                            Capsule().strokeBorder(CSSThemeVariables.optionBorder(), lineWidth: 1.0)
                        )
                        .clipShape(Capsule())
                    }
                    .disabled(selectedStickerIds.isEmpty)

                    // 批量删除按钮
                    Button(role: .destructive) {
                        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                        let count = selectedStickerIds.count
                        store.deleteStickers(ids: selectedStickerIds)
                        MinisToast.show(AppLocalized("已批量删除 \(count) 个表情包"))
                        selectedStickerIds.removeAll()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "trash.fill")
                                .font(ChatFont.font(11))
                            Text("删除")
                                .font(ChatFont.font(12, weight: .medium))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(selectedStickerIds.isEmpty ? Color.clear : CSSThemeVariables.dangerSoft())
                        .foregroundStyle(selectedStickerIds.isEmpty ? CSSThemeVariables.textDim() : CSSThemeVariables.danger())
                        .overlay(
                            Capsule().strokeBorder(selectedStickerIds.isEmpty ? CSSThemeVariables.optionBorder() : CSSThemeVariables.danger().opacity(0.35), lineWidth: 1.0)
                        )
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(selectedStickerIds.isEmpty)
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 6)
            } else {
                // 普通模式操作栏
                HStack(spacing: 8) {
                    // 核心「功能」操作菜单 (实至名归：批量管理、批量导入、手动登记)
                    Menu {
                        Button {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                                isManageMode = true
                                selectedStickerIds.removeAll()
                            }
                        } label: {
                            Label("批量管理表情包", systemImage: "checklist")
                        }

                        Button {
                            // [K-1] Menu dismissal and the presentation used to
                            // land in the same update transaction, and SwiftUI
                            // dropped the presentation — first tap did nothing.
                            DispatchQueue.main.async { showPhotosPicker = true }
                        } label: {
                            Label("批量导入相册表情", systemImage: "square.and.arrow.down.on.square.fill")
                        }

                        Button {
                            activeSheet = .add(initialData: nil)
                        } label: {
                            Label("手动登记单个表情", systemImage: "pencil.and.list.clipboard")
                        }

                        if store.hasRebuildBackup {
                            Divider()
                            Button {
                                let restored = store.restoreLatestBackup()
                                if restored > 0 {
                                    MinisToast.show(AppLocalized("已从备份恢复 \(restored) 个表情"), systemImage: "checkmark.circle.fill")
                                } else {
                                    MinisToast.show(AppLocalized("备份文件已损坏，恢复失败"), systemImage: "exclamationmark.triangle")
                                }
                            } label: {
                                Label("从备份恢复表情档案", systemImage: "arrow.counterclockwise.circle")
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "sparkles")
                                .font(ChatFont.font(12, weight: .semibold))
                            Text("功能")
                                .font(ChatFont.font(12, weight: .medium))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(CSSThemeVariables.accentSoft())
                        .foregroundStyle(CSSThemeVariables.accent())
                        .overlay(
                            Capsule().strokeBorder(CSSThemeVariables.accent().opacity(0.35), lineWidth: 1.0)
                        )
                        .clipShape(Capsule())
                    }

                    // 横向分类滚动胶囊
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(displayCategories, id: \.self) { cat in
                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    selectedCategory = cat
                                } label: {
                                    Text(cat)
                                        .font(ChatFont.font(13, weight: selectedCategory == cat ? .semibold : .regular))
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 5)
                                        .background(
                                            selectedCategory == cat
                                                ? CSSThemeVariables.accent()
                                                : CSSThemeVariables.optionBg()
                                        )
                                        .foregroundStyle(
                                            selectedCategory == cat
                                                ? CSSThemeVariables.accentFg()
                                                : CSSThemeVariables.textMain()
                                        )
                                        .overlay(
                                            Capsule().strokeBorder(
                                                selectedCategory == cat
                                                    ? Color.clear
                                                    : CSSThemeVariables.optionBorder(),
                                                lineWidth: 1.0
                                            )
                                        )
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    // 添加表情包按钮 (多选或单选选图)
                    Button {
                        // [K-1] The panel is conditionally rendered; the picker
                        // needs one runloop turn to get a live host.
                        DispatchQueue.main.async { showPhotosPicker = true }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(CSSThemeVariables.accent())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 6)
            }

            // 中间上下滑动表情包宫格区 (与加号面板总高度严格一致)
            // [T-sticker-rows] 指示条开着：行是按整行给的，超出的那部分得让
            // 她看见「还能往下滚」，不然切边没了、她又不知道该往下滑。
            ScrollView(.vertical, showsIndicators: true) {
                LazyVGrid(columns: columns, spacing: 12) {
                    // 第一个格子：微信式「+ 添加/批量」卡片 (非管理模式时显示)
                    if !isManageMode {
                        Button {
                            DispatchQueue.main.async { showPhotosPicker = true }
                        } label: {
                            VStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        style: StrokeStyle(lineWidth: 1.2, dash: [4, 4])
                                    )
                                    .foregroundStyle(CSSThemeVariables.accent().opacity(0.45))
                                    .frame(height: 52)
                                    .overlay(
                                        Image(systemName: "plus")
                                            .font(.system(size: 18, weight: .semibold))
                                            .foregroundStyle(CSSThemeVariables.accent())
                                    )
                                Text(AppLocalized("添加"))
                                    .font(ChatFont.font(10.5))
                                    .foregroundStyle(CSSThemeVariables.textDim())
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                activeSheet = .add(initialData: nil)
                            } label: {
                                Label("手动登记表情包", systemImage: "pencil.and.list.clipboard")
                            }
                            Button {
                                // [K-1] Same menu-transaction swallow as the
                                // "功能" menu: a contextMenu button that sets a
                                // presentation flag needs one runloop turn.
                                DispatchQueue.main.async { activeSheet = .importFiles }
                            } label: {
                                Label("从文件导入动图/表情", systemImage: "folder.fill")
                            }
                        }
                    }

                    // 已入库表情包列表
                    ForEach(currentStickers) { sticker in
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            if isManageMode {
                                if selectedStickerIds.contains(sticker.id) {
                                    selectedStickerIds.remove(sticker.id)
                                } else {
                                    selectedStickerIds.insert(sticker.id)
                                }
                            } else {
                                // 点一下就直接发，面板留着接着点下一张。
                                if let onSelectSticker {
                                    onSelectSticker(sticker)
                                } else {
                                    vm.sendSticker(sticker)
                                }
                            }
                        } label: {
                            VStack(spacing: 4) {
                                ZStack(alignment: .topTrailing) {
                                    if let img = store.thumbnail(for: sticker, maxPixelSize: 216) {
                                        StickerAnimatedImageView(image: img)
                                            .frame(height: 72)
                                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                    .stroke(
                                                        isManageMode && selectedStickerIds.contains(sticker.id)
                                                            ? CSSThemeVariables.accent()
                                                            : CSSThemeVariables.optionBorder(),
                                                        lineWidth: isManageMode && selectedStickerIds.contains(sticker.id) ? 2.0 : 0.5
                                                    )
                                            )
                                    } else {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(CSSThemeVariables.optionBg())
                                            .frame(height: 72)
                                    }

                                    // 管理模式下的选中状态小圆圈
                                    if isManageMode {
                                        ZStack {
                                            Circle()
                                                .fill(selectedStickerIds.contains(sticker.id) ? CSSThemeVariables.accent() : CSSThemeVariables.scrim())
                                                .frame(width: 22, height: 22)
                                            if selectedStickerIds.contains(sticker.id) {
                                                Image(systemName: "checkmark")
                                                    .font(ChatFont.font(11, weight: .bold))
                                                    .foregroundColor(CSSThemeVariables.accentFg())
                                            } else {
                                                Circle()
                                                    .strokeBorder(CSSThemeVariables.accentFg(), lineWidth: 1.5)
                                                    .frame(width: 18, height: 18)
                                            }
                                        }
                                        .padding(4)
                                    }
                                }

                                Text(sticker.title)
                                    .font(ChatFont.font(10.5))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .foregroundStyle(CSSThemeVariables.textDim())
                            }
                            // [T-sticker-measure] 量自己,再乘行数。写死 89 碰上
                            // 字号/字体变化就偏,偏出来的那点正好切第三行。
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                                if h > 40, abs(h - measuredCellHeight) > 0.5 {
                                    measuredCellHeight = h
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if !isManageMode {
                                Button {
                                    activeSheet = .preview(sticker)
                                } label: {
                                    Label("查看大图与详情", systemImage: "eye")
                                }
                                Button {
                                    activeSheet = .edit(sticker)
                                } label: {
                                    Label("编辑信息", systemImage: "pencil")
                                }
                                Button {
                                    withAnimation {
                                        isManageMode = true
                                        selectedStickerIds = [sticker.id]
                                    }
                                } label: {
                                    Label("进入批量管理", systemImage: "checklist")
                                }
                                Button(role: .destructive) {
                                    store.deleteSticker(id: sticker.id)
                                } label: {
                                    Label("删除表情包", systemImage: "trash.fill")
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }
            .frame(height: gridHeight)
        }
        // 高度只算到内容为止；底下 home indicator 那条由外层 .tray 的
        // ignoresSafeArea 铺满，所以宫格本身不需要垫一条假的底边。
        .frame(height: panelHeight)
        .background(Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            // 阻断内部点击穿透到底层收起手势
        }
        // [K-1b] The panel is conditionally rendered (`bottomDrawerSection`),
        // and the composer closes it when the keyboard takes focus. If that
        // happens while a picker is up, the picker's host is torn out of the
        // tree and SwiftUI never writes the flag back to false — after which
        // the picker refuses to open again for the rest of the session. Clear
        // both flags whenever this panel leaves the screen.
        .onDisappear {
            showPhotosPicker = false
            activeSheet = nil
            selectedPhotoItems = []
        }
        .onAppear { rebuildStickerCache() }
        .onChange(of: selectedCategory) { _ in rebuildStickerCache() }
        // 曲库真变了才重算;AI 回话不会碰这里。
        .onChange(of: store.stickers) { _ in rebuildStickerCache() }
        .photosPicker(isPresented: $showPhotosPicker, selection: $selectedPhotoItems, maxSelectionCount: 50, matching: .images)
        .onChange(of: selectedPhotoItems) { items in
            guard !items.isEmpty else { return }
            let count = items.count
            if count == 1, let singleItem = items.first {
                selectedPhotoItems = []
                Task {
                    let data = await StickerEditSheet.loadData(from: singleItem)
                    await MainActor.run {
                        self.activeSheet = .add(initialData: data)
                    }
                }
            } else {
                let currentItems = items
                selectedPhotoItems = []
                Task {
                    let targetCategory = (selectedCategory != "常用" && selectedCategory != "全部") ? selectedCategory : "日常"
                    var addedCount = 0
                    for item in currentItems {
                        if let data = await StickerEditSheet.loadData(from: item) {
                            // [A17] A sticker whose image could not be stored
                            // is not counted and gets no recognition pass:
                            // there is nothing to recognise.
                            let newItem = await MainActor.run {
                                store.addSticker(
                                    imageData: data,
                                    title: "表情包",
                                    content: "",
                                    scenario: "",
                                    shortDesc: nil,
                                    category: targetCategory
                                )
                            }
                            guard let newItem else { continue }
                            addedCount += 1
                            if VisionGroupResolver.isConfigured {
                                Task.detached(priority: .utility) {
                                    if let res = try? await store.recognizeSticker(imageData: data) {
                                        await MainActor.run {
                                            // [T-sticker-category] The model picks a
                                            // drawer from the fixed list; honour it.
                                            // This used to pass `targetCategory`, so
                                            // every batch-imported sticker landed in
                                            // whatever drawer was open and the whole
                                            // recognition result for `category` was
                                            // thrown away — 16 drawers collapsed into
                                            // one. Fall back to the open drawer only
                                            // when the model returned nothing usable.
                                            let resolved = res.category.trimmingCharacters(in: .whitespacesAndNewlines)
                                            store.updateSticker(
                                                id: newItem.id,
                                                title: res.title,
                                                content: res.content,
                                                scenario: res.scenario,
                                                shortDesc: res.shortDesc,
                                                category: resolved.isEmpty ? targetCategory : resolved
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                    await MainActor.run {
                        if addedCount > 0 {
                            MinisToast.show(AppLocalized("成功批量添加 \(addedCount) 个表情包！"), systemImage: "checkmark.circle.fill")
                        } else {
                            // [P-11] 全部失败（太大 / 权限被拒 / 读不出来）时不报成功。
                            MinisToast.show(AppLocalized("没有添加任何表情包，请检查图片是否可读"), systemImage: "exclamationmark.triangle")
                        }
                    }
                }
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .add(let initialData):
                StickerEditSheet(editingItem: nil, initialImageData: initialData)
            case .edit(let item):
                StickerEditSheet(editingItem: item)
            case .preview(let item):
                StickerZoomPreviewSheet(sticker: item)
            case .importFiles:
                DocumentCopyPicker(contentTypes: [.image, .gif, .data],
                                   allowsMultipleSelection: true) { urls in
                    importStickerFiles(urls)
                } onDone: {
                    activeSheet = nil
                }
            }
        }
        .onAppear {
            // [P-01] 档案被按图片重建过时，在这里提示一次（store 构造时还没有 window）。
            if store.consumeRebuildNotice() {
                MinisToast.show(AppLocalized("表情档案读取失败，已按图片重建（标题用文件名，分类落「其他」）。可在「功能」菜单里从备份恢复。"), systemImage: "exclamationmark.triangle")
            }
        }
    }
}

// MARK: - AI 语音设置弹窗组件 (ChatVoiceSettingsSheet)
// [10-15 5-1 醒醒] 彻底收口悬浮播放器所有调节与状态展示，无悬浮遮挡

struct ChatVoiceSettingsSheet: View {
    // [P-06] 观察字号/主题字体，设置里一改这里立刻重绘。
    @ObservedObject var fontSettings = FontSettings.shared
    @ObservedObject var appearanceStudio = AppearanceStudio.shared
    @ObservedObject var vm: AIChatViewModel
    @Environment(\.dismiss) private var dismiss

    @ObservedObject private var state = VoiceOutputState.shared
    @ObservedObject private var voicePlayer = VoiceOutputPlayer.shared
    /// [batch9-voice/3 · VT-F3] 本弹窗会话内发生过"无可用语音"（队列无候选而
    /// 排出）——状态行给出失败态，而不是静默回"就绪"。
    @State private var noVoiceWarning = false
    /// [B09-R1] Last failure counter this sheet already reacted to.
    @State private var lastSeenFailureTick = 0
    /// [batch9-voice/3 · VT-F2] 系统语音闸门回显（权威在 设置 › 语音服务）。
    @AppStorage("voice.output.systemVoiceAllowed") private var systemVoiceAllowed = false
    @State private var showModelSelector: Bool = false
    @State private var modelLabel: String = ""

    init(vm: AIChatViewModel) {
        self.vm = vm
    }

    private var isSpeaking: Bool {
        state.isReadingAloud || voicePlayer.isPlaying || voicePlayer.isSynthesizing
    }

    private var isPaused: Bool {
        state.isPausedOrHeld
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle(isOn: Binding(
                        get: {
                            vm.sessionId.map { AIVoiceMessageComposer.voiceRepliesEnabled(sessionId: $0) } ?? false
                        },
                        set: { v in
                            guard let sid = vm.sessionId else {
                                MinisToast.show(AppLocalized("Send a message first to activate this session."), systemImage: "exclamationmark.triangle.fill")
                                return
                            }
                            AIVoiceMessageComposer.setVoiceReplies(enabled: v, sessionId: sid)
                            if v {
                                if vm.isProcessing {
                                    MinisToast.show(AppLocalized("AI voice replies on — the AI sends a voice bubble when it wants to."))
                                }
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(AppLocalized("AI Voice Replies"))
                                .font(.body.weight(.medium))
                            Text(AppLocalized("Send voice messages as voice bubbles"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                } header: {
                    Text(AppLocalized("AI voice replies"))
                }

                // 朗读状态与控制（收口悬浮播放器全部调节）
                Section {
                    HStack {
                        HStack(spacing: 8) {
                            Image(systemName: isSpeaking && !isPaused ? "waveform" : (isPaused ? "pause.circle.fill" : (noVoiceWarning ? "speaker.slash.fill" : "speaker.wave.2.fill")))
                                .font(ChatFont.font(16))
                                .foregroundStyle(isSpeaking ? MinisTheme.accent : MinisTheme.secondaryText)
                            Text(isSpeaking && !isPaused
                             ? AppLocalized("Reading aloud…")
                             : (isPaused
                                ? AppLocalized("Playback paused")
                                : (noVoiceWarning
                                   ? AppLocalized("No voice available")
                                   : AppLocalized("Ready to speak"))))
                                .font(.body.weight(.medium))
                        }
                        Spacer()
                        // [B09-S02 2026-10-22] "No voice available" used to be a
                        // dead end that told you to go check a page and find the
                        // problem yourself. Put the fix one tap away.
                        if noVoiceWarning && !isSpeaking {
                            Button {
                                dismiss()
                                DeepLinkCoordinator.shared.pendingSettingsTarget = .voiceServices
                            } label: {
                                Text(AppLocalized("Fix it"))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(MinisTheme.accent, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        if isSpeaking || isPaused {
                            Button {
                                state.togglePause()
                            } label: {
                                Text(isPaused ? AppLocalized("Resume") : AppLocalized("Pause"))
                                    .font(.subheadline.weight(.medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(MinisTheme.mutedSurface, in: Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                state.stop()
                            } label: {
                                Text(AppLocalized("Stop"))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(Color.red.opacity(0.85), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } header: {
                    // [audit-批0] 复看更名：自动朗读已删，此处实为手动点读的
                    // 实时状态 + 遥控（继续/暂停/停止），"实时播报"易读成自动
                    // 播报类功能名——按现状命名。
                    Text(AppLocalized("Read-aloud status and controls"))
                }

                Section {
                    // 1. 播放倍速调节
                    // [B09-N05 2026-10-22] One ladder for both players — the
                    // steps and the labels are derived, never retyped.
                    Picker(AppLocalized("Playback speed"), selection: Binding(
                        get: {
                            let cur = VoiceOutputPreferences.speedMultiplier
                            return VoiceOutputPreferences.speedSteps
                                .min(by: { abs($0 - cur) < abs($1 - cur) }) ?? 1.0
                        },
                        set: { speed in
                            VoiceOutputPreferences.speedMultiplier = speed
                            state.speechSpeed = speed
                            VoiceOutputPlayer.shared.setRate(speed)
                            vm.setSpeechSpeed(speed)
                        }
                    )) {
                        ForEach(VoiceOutputPreferences.speedSteps, id: \.self) { step in
                            Text(String(format: "%.2g×", step)).tag(step)
                        }
                    }
                    .pickerStyle(.segmented)

                    // 2. 声音模型入口
                    Button {
                        showModelSelector = true
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(AppLocalized("Reading voice"))
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(Color.primary)
                                Text(AppLocalized("Pick the System voice or one of your TTS services"))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Text(modelLabel.isEmpty ? AppLocalized("Default voice") : modelLabel)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(ChatFont.font(13, weight: .semibold))
                                .foregroundColor(.secondary.opacity(0.6))
                        }
                    }
                } header: {
                    Text(AppLocalized("Read-aloud settings"))
                }

                // [batch9-voice/3 · VT-F2] 系统语音闸门回显——设置页是权威，
                // 这里只读；避免"为什么没声音"在弹窗内零线索。
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(AppLocalized("Allow System voice"))
                                .font(.body.weight(.medium))
                            Text(AppLocalized("Off: only the voices you configured are used"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Text(systemVoiceAllowed ? AppLocalized("Allowed") : AppLocalized("Not allowed"))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }

                // [B09 2026-10-22] The sheet is where users land when a reply
                // won't speak, so it has to say WHAT will speak and give a
                // one-tap way to go fix it. Reads the same chain the player
                // uses (group first), so the answer is never a guess.
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(AppLocalized("Voice that will be used"))
                                .font(.body.weight(.medium))
                            Text(voiceSummary)
                                .font(.caption)
                                .foregroundColor(voiceSummaryIsBroken ? MinisTheme.destructive : .secondary)
                        }
                        Spacer()
                    }
                    Button {
                        dismiss()
                        DeepLinkCoordinator.shared.pendingSettingsTarget = .voiceServices
                    } label: {
                        HStack {
                            Text(AppLocalized("Open voice settings"))
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(ChatFont.font(13, weight: .semibold))
                                .foregroundColor(.secondary.opacity(0.6))
                        }
                    }
                } header: {
                    Text(AppLocalized("Voice setup"))
                }
            }
            .navigationTitle(AppLocalized("Voice settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalized("Done")) { dismiss() }
                }
            }
            .onAppear {
                refreshModelLabel()
                // [B09-R1 2026-10-22] `$synthFailureTick` is a CurrentValueSubject:
                // it replays its CURRENT value on subscribe, and that counter only
                // ever grows for the life of the process. So "tick > 0" meant one
                // failure this launch painted EVERY later visit to this sheet red,
                // forever, even after the voice was configured properly. Seed the
                // baseline on appear and only react to NEW failures.
                lastSeenFailureTick = voicePlayer.synthFailureTick
                noVoiceWarning = voiceSummaryIsBroken
            }
            // [B09-N07 2026-10-22] Consume the failure signal the player publishes
            // (it was incremented in three places and read nowhere) — but only
            // when it actually advances past what this sheet has already seen.
            .onReceive(voicePlayer.$synthFailureTick) { tick in
                guard tick != lastSeenFailureTick else { return }
                lastSeenFailureTick = tick
                noVoiceWarning = true
            }
            // Configuration changed while the sheet is open (came back from
            // Settings) → re-evaluate instead of leaving a stale red line.
            .onReceive(NotificationCenter.default.publisher(for: .ttsServicesChanged)) { _ in
                refreshModelLabel()
                if !voiceSummaryIsBroken { noVoiceWarning = false }
            }
            .onReceive(NotificationCenter.default.publisher(for: .ttsQueueDrainedSilently)) { _ in
                // [batch9-voice/3 · VT-F3] 候选全空/合成全败 → 失败态（不再静默回"就绪"）。
                noVoiceWarning = true
            }
            .sheet(isPresented: $showModelSelector, onDismiss: { refreshModelLabel() }) {
                NavigationStack {
                    UnifiedModelPicker(config: .voiceOutput())
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// [B09 2026-10-22] One line answering "what will actually speak", read
    /// from the same sources the player resolves (default group → selected
    /// service → model group → System), so it can't drift from reality.
    /// [B09-R6 2026-10-22] Every branch goes through AppLocalized so the line
    /// follows the in-app language. These were Chinese interpolated Strings fed
    /// to `Text(String)`, which bypasses the String Catalog entirely.
    ///
    /// [B09-V1 2026-10-22] The "first enabled service" branch is GONE. The
    /// player never had it, so it could only ever produce a label for a service
    /// that would not speak — the summary said "Service: X", the sheet said not
    /// broken, and tapping read-aloud drained the queue in silence. The chain
    /// now has exactly one definition (VoiceChain) and this reads it.
    private var voiceSummary: String {
        if let s = VoiceChain.selectedService() { return AppLocalized("Service: \(s.name)") }
        let group = TTSGroupStore.shared
        if let gid = group.defaultGroupId, let g = group.group(id: gid) {
            let usable = group.usableCandidates(for: g)
            if !usable.isEmpty {
                // Interpolation is split out: a nested closure inside a
                // localized literal makes the key unextractable.
                let names = usable.map { $0.name }.joined(separator: " → ")
                return AppLocalized("Group \(g.name): \(names)")
            }
            let members = group.candidates(for: g)
            if !members.isEmpty {
                return AppLocalized("Group \(g.name): all \(members.count) services are missing an API key")
            }
        }
        if let reason = VoiceChain.silenceReason() { return reason }
        if VoiceOutputPreferences.systemVoiceAllowed { return AppLocalized("System voice (Apple)") }
        // 走到这里说明服务层没有目标、但 Voice Output 模型分组里有能出声的条目
        // ——播放器会用它，所以这里要报它的名字，而不是"没配"。
        let modelLabel = VoiceProviderResolver.outputModelLabel()
        return modelLabel.isEmpty ? AppLocalized("No voice configured yet") : modelLabel
    }

    /// True when nothing can actually speak — the sheet shows this in red and
    /// surfaces the "go configure" action instead of a dead-end sentence.
    ///
    /// [B09-V1 2026-10-22] Was a third hand-written copy of the chain (and the
    /// widest one: it accepted ANY enabled+keyed service, including one the
    /// player would skip). Now it is the negation of the single chain.
    private var voiceSummaryIsBroken: Bool {
        VoiceChain.silenceReason() != nil
    }

    private func refreshModelLabel() {
        // [audit-D2/A6] 标签改用与语音服务页共用的解析链
        // (VoiceProviderResolver.effectiveVoiceLabel)：选中服务 → 播放器运行时
        // （上次真正发声的模型）→ 默认 TTS 分组 → 模型组。标签即"会自动发声的
        // 那档"，与点进去能改的层级对齐（服务/分组/模型/系统音色都在 picker 里）。
        modelLabel = VoiceProviderResolver.effectiveVoiceLabel()
    }
}


// MARK: - 表情包系统 (Sticker System)

public struct StickerItem: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var title: String
    public var content: String
    public var scenario: String
    public var shortDesc: String
    public var category: String
    public var useCount: Int
    public var imageFilename: String
    public var createdAt: Date

    public init(
        id: String,
        title: String,
        content: String = "",
        scenario: String = "",
        shortDesc: String = "",
        category: String = "其他",
        useCount: Int = 0,
        imageFilename: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.content = content
        self.scenario = scenario
        self.shortDesc = shortDesc.isEmpty ? (title + (content.isEmpty ? "" : " " + String(content.prefix(10)))) : shortDesc
        self.category = category.isEmpty ? "其他" : category
        self.useCount = useCount
        self.imageFilename = imageFilename
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, title, content, scenario, shortDesc, category, useCount, imageFilename, createdAt
    }

    // [sticker-fix] 宽容解码：任一字段缺失/为空/类型不符时退回默认值，
    // 不再让单条脏数据把整份表情档案解码失败（进而被占位重建清空）。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawId = (try? c.decode(String.self, forKey: .id)) ?? ""
        let rawTitle = (try? c.decode(String.self, forKey: .title)) ?? "表情包"
        let rawContent = (try? c.decode(String.self, forKey: .content)) ?? ""
        let rawShort = (try? c.decode(String.self, forKey: .shortDesc)) ?? ""
        let rawCategory = (try? c.decode(String.self, forKey: .category)) ?? ""
        id = rawId
        title = rawTitle
        content = rawContent
        scenario = (try? c.decode(String.self, forKey: .scenario)) ?? ""
        shortDesc = rawShort.isEmpty ? (rawTitle + (rawContent.isEmpty ? "" : " " + String(rawContent.prefix(10)))) : rawShort
        category = rawCategory.isEmpty ? "其他" : rawCategory
        useCount = (try? c.decode(Int.self, forKey: .useCount)) ?? 0
        imageFilename = (try? c.decode(String.self, forKey: .imageFilename)) ?? (rawId.isEmpty ? "" : "\(rawId).png")
        createdAt = (try? c.decode(Date.self, forKey: .createdAt)) ?? Date()
    }
}

struct StickerCatalogData: Codable {
    var stickers: [StickerItem]
    var categories: [String]
    var deletedIds: [String]
    var nextNumericId: Int
}

public struct StickerRecognitionResult: Sendable {
    public var title: String
    public var content: String
    public var scenario: String
    public var shortDesc: String
    public var category: String
}

// MARK: - [3-B 醒醒] GIF 动图解码与格式识别扩展

public extension UIImage {
    /// 从 GIF 数据解析多帧并生成带时长的动画 UIImage；若非动图或单帧则退回普通 UIImage
    static func animatedImageWithGIF(data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else {
            return UIImage(data: data)
        }
        // [保护] 限制最多解析 120 帧，防止超长动图占用过多内存与电量
        let maxFrames = min(count, 120)
        var images: [UIImage] = []
        var totalDuration: Double = 0

        for i in 0..<maxFrames {
            guard let cgImage = CGImageSourceCreateImageAtIndex(source, i, nil) else { continue }
            var frameDuration: Double = 0.1
            if let properties = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any],
               let gifInfo = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
                if let unclamped = gifInfo[kCGImagePropertyGIFUnclampedDelayTime] as? Double, unclamped > 0 {
                    frameDuration = unclamped
                } else if let delay = gifInfo[kCGImagePropertyGIFDelayTime] as? Double, delay > 0 {
                    frameDuration = delay
                }
            }
            if frameDuration < 0.02 { frameDuration = 0.1 }
            totalDuration += frameDuration
            images.append(UIImage(cgImage: cgImage))
        }

        if images.isEmpty { return UIImage(data: data) }
        return UIImage.animatedImage(with: images, duration: totalDuration > 0 ? totalDuration : Double(images.count) * 0.1)
    }
}

@MainActor
public final class StickerStore: ObservableObject {
    public static let shared = StickerStore()

    /// 检测数据魔数是否为 GIF 动图
    public static func isGIF(data: Data) -> Bool {
        guard data.count >= 6 else { return false }
        let prefix = data.prefix(6)
        return prefix.starts(with: [0x47, 0x49, 0x46, 0x38, 0x37, 0x61]) // GIF87a
            || prefix.starts(with: [0x47, 0x49, 0x46, 0x38, 0x39, 0x61]) // GIF89a
    }

    /// 根据文件真实二进制魔数返回扩展名
    public static func imageExtension(for data: Data) -> String {
        if isGIF(data: data) { return "gif" }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if data.starts(with: [0xFF, 0xD8]) { return "jpg" }
        if data.count >= 12, let s = String(data: data[4..<12], encoding: .ascii), s.hasPrefix("ftyp") {
            return "heic"
        }
        return "png"
    }

    /// 统一图片解码器：自动检测 GIF 动图多帧与常规静态图
    public static func decodeImage(from data: Data) -> UIImage? {
        if isGIF(data: data) {
            return UIImage.animatedImageWithGIF(data: data) ?? UIImage(data: data)
        }
        return UIImage(data: data)
    }

    @Published public var stickers: [StickerItem] = []
    /// 缩略图解好一张就加一,宫格靠它重画(不靠 @Published 图片本身)。
    @Published public var thumbRevision: Int = 0
    private let thumbCache = NSCache<NSString, UIImage>()
    private var thumbInFlight: Set<String> = []
    @Published public var categories: [String] = [
        "开心", "难过", "生气", "撒娇", "无语", "委屈", "问号", "嘲讽", "日常", "其他"
    ]
    private var deletedIds: Set<String> = []
    private var nextNumericId: Int = 1
    /// [P-01] 本次启动是否发生过「按图片重建档案」。抽屉打开时提示一次。
    private(set) var didRebuildFromImages = false
    func consumeRebuildNotice() -> Bool {
        guard didRebuildFromImages else { return false }
        didRebuildFromImages = false
        return true
    }
    private let imageCache = NSCache<NSString, UIImage>()
    /// 图片像素尺寸（只读文件头，不解码整图）。表情包渲染和高度估算都读这一份，
    /// 估算路径不能为了量个尺寸去解一张大 GIF。
    private var pixelSizeCache: [String: CGSize] = [:]

    public func pixelSize(for sticker: StickerItem) -> CGSize? {
        if let hit = pixelSizeCache[sticker.id] { return hit }
        guard let url = imagePath(for: sticker),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let h = props[kCGImagePropertyPixelHeight] as? CGFloat,
              w > 0, h > 0 else { return nil }
        let size = CGSize(width: w, height: h)
        pixelSizeCache[sticker.id] = size
        return size
    }

    private var stickersDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("stickers", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private var catalogURL: URL {
        stickersDir.appendingPathComponent("stickers_catalog.json")
    }

    private init() {
        loadFromDisk()
    }

    public func reloadFromDisk() {
        loadFromDisk()
    }

    private func loadFromDisk() {
        let fm = FileManager.default
        let appSupportStickers = catalogURL
        let docStickers = fm.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("stickers/stickers_catalog.json")
        let libStickers = fm.urls(for: .libraryDirectory, in: .userDomainMask).first?.appendingPathComponent("stickers/stickers_catalog.json")
        let docRootStickers = fm.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("stickers_catalog.json")

        let candidateCatalogs = [appSupportStickers, docStickers, libStickers, docRootStickers].compactMap { $0 }

        // [sticker-fix] saveToDisk encodes dates with .iso8601, but this load
        // used a default JSONDecoder (deferredToDate): `createdAt` never
        // decoded, so the catalog was silently discarded on every reload and
        // the stub-rebuild below overwrote descriptions, categories and use
        // counts. Keep the decode strategy in lockstep with the encoder.
        let catalogDecoder = JSONDecoder()
        catalogDecoder.dateDecodingStrategy = .iso8601

        for catURL in candidateCatalogs {
            if fm.fileExists(atPath: catURL.path),
               let data = try? Data(contentsOf: catURL),
               let catalog = try? catalogDecoder.decode(StickerCatalogData.self, from: data),
               !catalog.stickers.isEmpty {
                self.stickers = catalog.stickers
                if !catalog.categories.isEmpty { self.categories = catalog.categories }
                self.deletedIds = Set(catalog.deletedIds)
                self.nextNumericId = max(catalog.nextNumericId, 1)
                
                // 如果是从其他候选目录读取到的，同步将图片迁移到主目录
                let sourceDir = catURL.deletingLastPathComponent()
                let imgExts: Set<String> = ["png", "gif", "jpg", "jpeg", "webp", "heic"]
                if sourceDir.path != stickersDir.path {
                    if let files = try? fm.contentsOfDirectory(atPath: sourceDir.path) {
                        for file in files where imgExts.contains((file as NSString).pathExtension.lowercased()) {
                            let src = sourceDir.appendingPathComponent(file)
                            let dst = stickersDir.appendingPathComponent(file)
                            if !fm.fileExists(atPath: dst.path) {
                                try? fm.copyItem(at: src, to: dst)
                            }
                        }
                    }
                    saveToDisk()
                }

                // [3-B 醒醒] 自动检测已入库文件的真实格式（让醒醒之前存的 GIF 表情包无需重新上传即可直接动起来）
                var catalogNeedsSave = false
                for i in 0..<self.stickers.count {
                    let filename = self.stickers[i].imageFilename
                    let fileURL = stickersDir.appendingPathComponent(filename)
                    if let data = try? Data(contentsOf: fileURL), Self.isGIF(data: data) {
                        if filename.hasSuffix(".png") {
                            let gifFilename = self.stickers[i].id + ".gif"
                            let gifURL = stickersDir.appendingPathComponent(gifFilename)
                            if !fm.fileExists(atPath: gifURL.path) {
                                try? fm.moveItem(at: fileURL, to: gifURL)
                            }
                            self.stickers[i].imageFilename = gifFilename
                            catalogNeedsSave = true
                        }
                    }
                }
                if catalogNeedsSave {
                    saveToDisk()
                }
                break
            }
        }

        // 兜底容错恢复：若依然为空，扫描所有可能存过表情的目录自动恢复
        if stickers.isEmpty {
            // [sticker-fix] 重建前先留现场：磁盘上若本来就有档案文件（只是这次没能读出来），
            // 先另存一份副本，避免占位重建把描述/分类静默覆盖后无从追溯。
            if fm.fileExists(atPath: catalogURL.path) {
                let preserved = stickersDir.appendingPathComponent("stickers_catalog.before-rebuild-\(Int(Date().timeIntervalSince1970)).json")
                if !fm.fileExists(atPath: preserved.path) {
                    try? fm.copyItem(at: catalogURL, to: preserved)
                }
            }
            let candidateDirs = [
                stickersDir,
                fm.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("stickers"),
                fm.urls(for: .libraryDirectory, in: .userDomainMask).first?.appendingPathComponent("stickers")
            ].compactMap { $0 }

            let imgExts: Set<String> = ["png", "gif", "jpg", "jpeg", "webp", "heic"]
            // [P-01] 重建时不再写死 "表情包"/"全部"/"表情"：
            //  · 标题用文件名（去掉扩展名），至少能认出来是哪张；
            //  · 分类用图片所在子目录名，目录名不在分类表里就落「其他」。
            //    "全部" 不在 store.categories 里，写进去等于把表情从抽屉栏和
            //    AI 提示词里同时摘掉（8243 会过滤掉「全部」）。
            let validCategories = Set(categories)
            let fallbackCategory = validCategories.contains("其他") ? "其他" : (categories.first ?? "其他")

            func absorb(dir: URL, forcedCategory: String?) {
                guard let files = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
                let imgFiles = files.filter { imgExts.contains(($0 as NSString).pathExtension.lowercased()) }.sorted()
                for imgFile in imgFiles {
                    let id = (imgFile as NSString).deletingPathExtension
                    let dst = stickersDir.appendingPathComponent(imgFile)
                    if dir.path != stickersDir.path && !fm.fileExists(atPath: dst.path) {
                        try? fm.copyItem(at: dir.appendingPathComponent(imgFile), to: dst)
                    }
                    if !stickers.contains(where: { $0.id == id }) {
                        let rawTitle = id.trimmingCharacters(in: .whitespacesAndNewlines)
                        let item = StickerItem(
                            id: id,
                            title: rawTitle.isEmpty ? "表情包" : rawTitle,
                            content: "",
                            scenario: "",
                            shortDesc: "表情",
                            category: forcedCategory ?? fallbackCategory,
                            useCount: 0,
                            imageFilename: imgFile,
                            createdAt: Date()
                        )
                        stickers.append(item)
                    }
                }
            }

            for dir in candidateDirs {
                absorb(dir: dir, forcedCategory: nil)
                // 一层子目录：目录名当分类（历史版本按分类建过子目录）
                if let subs = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                    for sub in subs {
                        let isDir = (try? sub.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                        guard isDir else { continue }
                        let name = sub.lastPathComponent
                        absorb(dir: sub, forcedCategory: validCategories.contains(name) ? name : nil)
                    }
                }
            }
            if !stickers.isEmpty {
                nextNumericId = (stickers.compactMap { Int($0.id) }.max() ?? 0) + 1
                saveToDisk()
                // 重建过的档案要让用户知道，否则他们只会觉得「我的表情全乱了」。
                // 不在 loadFromDisk 里直接弹 toast：StickerStore 可能在启动早期
                // 就被构造，那时还没有 window。置个标记，抽屉打开时再提示一次。
                didRebuildFromImages = true
            }
        }

        // 备份存在性（抽屉菜单用它决定是否显示「从备份恢复」）。
        refreshRebuildBackupFlag()
    }

    /// [P-01] 从 `.before-rebuild-<时间戳>.json` 备份恢复档案。
    /// 返回恢复的条目数，0 表示没有可用备份或备份同样解不开。
    /// 成功恢复后会把该备份标记成 `.restored`，避免下次误点重复恢复同一份。
    @discardableResult
    public func restoreLatestBackup() -> Int {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: stickersDir.path) else { return 0 }
        let backups = files
            .filter { $0.hasPrefix("stickers_catalog.before-rebuild-") && $0.hasSuffix(".json") }
            .sorted(by: >)   // 时间戳在文件名里，字典序倒排即最新在前
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for name in backups {
            let url = stickersDir.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let catalog = try? decoder.decode(StickerCatalogData.self, from: data),
                  !catalog.stickers.isEmpty else { continue }
            stickers = catalog.stickers
            if !catalog.categories.isEmpty { categories = catalog.categories }
            deletedIds = Set(catalog.deletedIds)
            nextNumericId = max(catalog.nextNumericId, 1)
            imageCache.removeAllObjects()
            saveToDisk()
            // 恢复过的备份改名，菜单入口随之消失，不会再点第二次覆盖现场。
            try? fm.moveItem(at: url, to: stickersDir.appendingPathComponent(name + ".restored"))
            refreshRebuildBackupFlag()
            didRebuildFromImages = false
            return stickers.count
        }
        return 0
    }

    /// 是否存在可恢复的备份。缓存成属性 —— 它要在抽屉菜单的 body 里读，
    /// 每次渲染都列一遍目录是不可接受的。
    /// 用普通属性而非 @Published：它在 init → loadFromDisk 里被赋值，
    /// @Published 的 didSet 会走 objectWillChange，此时 self 还没完全初始化。
    private(set) var hasRebuildBackup: Bool = false

    private func refreshRebuildBackupFlag() {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: stickersDir.path) else {
            hasRebuildBackup = false
            return
        }
        hasRebuildBackup = files.contains {
            $0.hasPrefix("stickers_catalog.before-rebuild-") && $0.hasSuffix(".json")
        }
    }

    private func saveToDisk() {
        let catalog = StickerCatalogData(
            stickers: stickers,
            categories: categories,
            deletedIds: Array(deletedIds),
            nextNumericId: nextNumericId
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(catalog) {
            try? data.write(to: catalogURL, options: .atomic)
        }
    }

    /// Add a sticker, returning it, or nil when the image could not be
    /// stored.
    ///
    /// [A17] A sticker whose image failed to write or decode must not enter
    /// the catalog: the model would be told it exists while nothing can
    /// render it, and the picker would show a permanent spinner. The write
    /// and the decode are both checked before anything is appended or
    /// saved; a half-written file is removed again.
    public func addSticker(
        imageData: Data,
        title: String,
        content: String,
        scenario: String,
        shortDesc: String?,
        category: String
    ) -> StickerItem? {
        var assignedId = String(format: "%03d", nextNumericId)
        while deletedIds.contains(assignedId) || stickers.contains(where: { $0.id == assignedId }) {
            nextNumericId += 1
            assignedId = String(format: "%03d", nextNumericId)
        }
        nextNumericId += 1

        let ext = Self.imageExtension(for: imageData)
        let filename = "\(assignedId).\(ext)"
        let fileURL = stickersDir.appendingPathComponent(filename)
        guard (try? imageData.write(to: fileURL, options: .atomic)) != nil,
              let uiImg = Self.decodeImage(from: imageData) else {
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
        imageCache.setObject(uiImg, forKey: assignedId as NSString)

        let sDesc = (shortDesc?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
            ? (title + (content.isEmpty ? "" : " " + String(content.prefix(10))))
            : shortDesc!

        let item = StickerItem(
            id: assignedId,
            title: title,
            content: content,
            scenario: scenario,
            shortDesc: sDesc,
            category: category,
            useCount: 0,
            imageFilename: filename,
            createdAt: Date()
        )
        stickers.append(item)
        saveToDisk()
        return item
    }

    public func updateSticker(
        id: String,
        title: String,
        content: String,
        scenario: String,
        shortDesc: String,
        category: String,
        newImageData: Data? = nil
    ) {
        guard let idx = stickers.firstIndex(where: { $0.id == id }) else { return }
        stickers[idx].title = title
        stickers[idx].content = content
        stickers[idx].scenario = scenario
        stickers[idx].shortDesc = shortDesc.isEmpty ? title : shortDesc
        stickers[idx].category = category

        if let data = newImageData {
            let ext = Self.imageExtension(for: data)
            let baseId = stickers[idx].id
            let newFilename = "\(baseId).\(ext)"
            if stickers[idx].imageFilename != newFilename {
                let oldURL = stickersDir.appendingPathComponent(stickers[idx].imageFilename)
                try? FileManager.default.removeItem(at: oldURL)
                stickers[idx].imageFilename = newFilename
            }
            let fileURL = stickersDir.appendingPathComponent(stickers[idx].imageFilename)
            try? data.write(to: fileURL, options: .atomic)
            if let img = Self.decodeImage(from: data) {
                imageCache.setObject(img, forKey: id as NSString)
            }
        }
        saveToDisk()
    }

    public func deleteSticker(id: String) {
        guard let idx = stickers.firstIndex(where: { $0.id == id }) else { return }
        let filename = stickers[idx].imageFilename
        stickers.remove(at: idx)
        deletedIds.insert(id)
        imageCache.removeObject(forKey: id as NSString)
        // [BUG-07] 物理清理沙盒中的原图文件，杜绝磁盘存储泄漏
        let fileURL = stickersDir.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: fileURL)
        saveToDisk()
    }

    public func deleteStickers(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for item in stickers where ids.contains(item.id) {
            let fileURL = stickersDir.appendingPathComponent(item.imageFilename)
            try? FileManager.default.removeItem(at: fileURL)
        }
        stickers.removeAll { ids.contains($0.id) }
        for id in ids {
            deletedIds.insert(id)
            imageCache.removeObject(forKey: id as NSString)
        }
        saveToDisk()
    }

    @discardableResult
    public func batchMoveCategory(ids: Set<String>, newCategory: String) -> Int {
        guard !ids.isEmpty else { return 0 }
        var moved = 0
        for i in 0..<stickers.count {
            if ids.contains(stickers[i].id) {
                stickers[i].category = newCategory
                moved += 1
            }
        }
        if moved > 0 { saveToDisk() }
        return moved
    }

    public func recordUse(id: String) {
        if let idx = stickers.firstIndex(where: { $0.id == id }) {
            stickers[idx].useCount += 1
            saveToDisk()
        }
    }

    public func sticker(for id: String) -> StickerItem? {
        stickers.first(where: { $0.id == id })
    }

    public func isDeleted(id: String) -> Bool {
        deletedIds.contains(id)
    }

    /// 文件路径(不读盘)。后台预取要用它,免得在主线程做 Data(contentsOf:)。
    public func imagePath(for sticker: StickerItem) -> URL? {
        let primary = stickersDir.appendingPathComponent(sticker.imageFilename)
        if FileManager.default.fileExists(atPath: primary.path) { return primary }
        let fm = FileManager.default
        let backups = [
            fm.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("stickers/\(sticker.imageFilename)"),
            fm.urls(for: .libraryDirectory, in: .userDomainMask).first?.appendingPathComponent("stickers/\(sticker.imageFilename)")
        ].compactMap { $0 }
        for b in backups where FileManager.default.fileExists(atPath: b.path) { return b }
        return nil
    }

    /// [A17] The catalog as it should be archived: entries whose image file
    /// is missing from every location `imagePath` checks are left out, so a
    /// restore never resurrects a sticker that cannot render. Returns the
    /// encoded catalog plus the excluded entries, or nil when nothing is
    /// missing (the on-disk catalog is then archived as-is). Encoded the
    /// same way `saveToDisk` encodes it. Must be called on the main actor.
    public func exportableCatalog() -> (data: Data, excluded: [StickerItem])? {
        let excluded = stickers.filter { imagePath(for: $0) == nil }
        guard !excluded.isEmpty else { return nil }
        let kept = stickers.filter { imagePath(for: $0) != nil }
        let catalog = StickerCatalogData(
            stickers: kept,
            categories: categories,
            deletedIds: Array(deletedIds),
            nextNumericId: nextNumericId
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(catalog) else { return nil }
        return (data, excluded)
    }

    public func imageData(for sticker: StickerItem) -> Data? {
        let fileURL = stickersDir.appendingPathComponent(sticker.imageFilename)
        if let data = try? Data(contentsOf: fileURL) {
            return data
        }
        let fm = FileManager.default
        let backups = [
            fm.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("stickers/\(sticker.imageFilename)"),
            fm.urls(for: .libraryDirectory, in: .userDomainMask).first?.appendingPathComponent("stickers/\(sticker.imageFilename)")
        ].compactMap { $0 }
        for b in backups {
            if let data = try? Data(contentsOf: b) {
                return data
            }
        }
        return nil
    }

    public func image(for sticker: StickerItem) -> UIImage? {
        if let cached = imageCache.object(forKey: sticker.id as NSString) {
            return cached
        }
        if let data = imageData(for: sticker), let img = Self.decodeImage(from: data) {
            imageCache.setObject(img, forKey: sticker.id as NSString)
            return img
        }
        return nil
    }

    /// 宫格用的缩略图。还没解好时返回 nil。
    ///
    /// [T-sticker-thumb] 以前格子里直接调 image(for:):读全尺寸、全帧解码,而且
    /// 就在主线程上。第一次打开面板时十来张图同时现读现解,正好和面板那条弹簧
    /// 抢主线程 —— 她体感最沉的就是这一下;第二次有缓存才轻,内存一紧缓存被
    /// 清掉又沉回去。
    ///
    /// 现在只解到格子需要的像素(72pt @3x = 216),放后台队列,取静态首帧;
    /// 解好之后 bump thumbRevision,宫格自己重画。动图留给发出去的那条气泡。
    public func thumbnail(for sticker: StickerItem, maxPixelSize: CGFloat) -> UIImage? {
        let px = Int(max(48, maxPixelSize))
        let key = "\(sticker.id)@\(px)"
        if let hit = thumbCache.object(forKey: key as NSString) { return hit }
        guard !thumbInFlight.contains(key) else { return nil }
        thumbInFlight.insert(key)
        let url = imagePath(for: sticker)
        Task.detached(priority: .userInitiated) { [weak self] in
            // 读盘和解码都放后台:以前 Data(contentsOf:) 在主线程做,面板一开
            // 就是十几个文件现读,GIF 还要再解一遍,和弹簧动画抢主线程。
            let data = url.flatMap { try? Data(contentsOf: $0) }
            let img = data.flatMap { StickerStore.makeThumbnail(from: $0, maxPixelSize: px) }
            await MainActor.run {
                guard let self else { return }
                self.thumbInFlight.remove(key)
                if let img { self.thumbCache.setObject(img, forKey: key as NSString) }
                self.thumbRevision &+= 1
            }
        }
        return nil
    }

    /// 面板一开先把前两行喂进去,滚到那儿不需要等。
    public func prefetchThumbnails(_ items: [StickerItem], maxPixelSize: CGFloat, limit: Int = 24) {
        for item in items.prefix(limit) {
            _ = thumbnail(for: item, maxPixelSize: maxPixelSize)
        }
    }

    /// 只解第一帧、只解到指定像素。必须 nonisolated:跑在后台队列上。
    nonisolated static func makeThumbnail(from data: Data, maxPixelSize: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    public func image(forId id: String) -> UIImage? {
        if let item = sticker(for: id) {
            return image(for: item)
        }
        let fm = FileManager.default
        let exts = ["gif", "png", "jpg", "jpeg", "heic"]
        for ext in exts {
            let fileURL = stickersDir.appendingPathComponent("\(id).\(ext)")
            if let data = try? Data(contentsOf: fileURL), let img = Self.decodeImage(from: data) {
                return img
            }
        }
        for ext in exts {
            let backups = [
                fm.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("stickers/\(id).\(ext)"),
                fm.urls(for: .libraryDirectory, in: .userDomainMask).first?.appendingPathComponent("stickers/\(id).\(ext)")
            ].compactMap { $0 }
            for b in backups {
                if let data = try? Data(contentsOf: b), let img = Self.decodeImage(from: data) {
                    let fileURL = stickersDir.appendingPathComponent("\(id).\(ext)")
                    try? data.write(to: fileURL, options: .atomic)
                    return img
                }
            }
        }
        return nil
    }

    // MARK: - AI 提示词与目录

    public func promptCatalogSummary() -> String {
        // [A17] Only stickers whose image file is actually on disk: the
        // model cannot see the pictures, so a catalogued sticker with no
        // file would be offered as sendable and then fail to render.
        let available = stickers.filter { imagePath(for: $0) != nil }
        let allCategories = categories.filter { $0 != "常用" && $0 != "全部" }
        var lines: [String] = []
        lines.append("当前表情包抽屉列表：\(allCategories.joined(separator: "、"))")
        lines.append("各抽屉常用表情包：")
        for cat in allCategories {
            let items = available.filter { $0.category == cat }
                .sorted(by: { $0.useCount > $1.useCount })
                .prefix(3)
            if !items.isEmpty {
                let descList = items.map { "[\($0.id): \($0.shortDesc)]" }.joined(separator: ", ")
                lines.append("- \(cat): \(descList)")
            }
        }
        let topUsed = available.sorted(by: { $0.useCount > $1.useCount }).prefix(5)
        if !topUsed.isEmpty {
            let topList = topUsed.map { "[\($0.id): \($0.shortDesc)]" }.joined(separator: ", ")
            lines.append("- 最常用推荐: \(topList)")
        }
        return lines.joined(separator: "\n")
    }

    public func promptDrawerContent(drawer: String) -> String {
        let cleanDrawer = drawer.trimmingCharacters(in: .whitespacesAndNewlines)
        // [A17] Same rule as the catalog summary: the browse_stickers tool
        // must not offer a sticker whose image file is missing.
        let items = stickers.filter { $0.category == cleanDrawer && imagePath(for: $0) != nil }
        if items.isEmpty {
            return "抽屉【\(cleanDrawer)】目前暂无表情包。当前可用抽屉有：\(categories.joined(separator: "、"))"
        }
        let list = items.map { "- [\($0.id)] \($0.shortDesc)（场景：\($0.scenario)）" }.joined(separator: "\n")
        return "抽屉【\(cleanDrawer)】的全部表情包目录如下：\n\(list)"
    }

    public func systemPromptFragment() -> String {
        guard !stickers.isEmpty else { return "" }
        return """
        ## 表情包
        表情包按编号和短描述挑——图本身看不到，挑的时候看情绪和场景，不只看画面。
        发一张就是在回复里写标签 [贴:001]，编号照目录来（目录里冒号后是描述，不用带）。一条回复只认第一个标签，
        多写的会原样留在文字里。
        编号不存在时界面会忽略，不会报错。没有合情绪的就别发，硬凑更怪。
        \(promptCatalogSummary())
        想看某个抽屉的完整目录，调 browse_stickers，或在回复里写 [翻:委屈]。
        """
    }

    // MARK: - 识图集成 (使用系统配置的视觉模型组，不写死模型)

    public func recognizeSticker(imageData: Data) async throws -> StickerRecognitionResult {
        guard VisionGroupResolver.isConfigured else {
            throw VisionGroupResolver.VisionError.notConfigured
        }
        let prompt = """
        分析这张表情包图片，提取表情包信息。请严格返回如下 JSON 格式，不要包含任何其他文字：
        {
          "title": "情绪标题（2至4个字，如委屈、得意、嘲讽、撒娇）",
          "content": "完整画面与图片上的文字描述",
          "scenario": "适用场景（如撒娇求原谅、表达无语）",
          "shortDesc": "给AI看的短描述（约10个字，如委屈抱枕头）",
          "category": "分类抽屉（请从以下选项中挑选最贴切的一个：开心、难过、生气、撒娇、无语、委屈、问号、嘲讽、日常、其他）"
        }
        """
        let outcome = try await VisionGroupResolver.describe(
            imageData: imageData,
            mimeType: "image/png",
            customPrompt: prompt
        )
        return parseRecognitionJSON(outcome.description)
    }

    private func parseRecognitionJSON(_ raw: String) -> StickerRecognitionResult {
        var jsonString = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = jsonString.range(of: "{"), let end = jsonString.range(of: "}", options: .backwards) {
            if start.lowerBound < end.upperBound {
                jsonString = String(jsonString[start.lowerBound..<end.upperBound])
            }
        }
        if let data = jsonString.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let title = (obj["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let content = (obj["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let scenario = (obj["scenario"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let shortDesc = (obj["shortDesc"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var category = (obj["category"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !categories.contains(category) {
                category = categories.first(where: { category.contains($0) }) ?? "日常"
            }
            return StickerRecognitionResult(
                title: title.isEmpty ? "表情包" : title,
                content: content,
                scenario: scenario,
                shortDesc: shortDesc.isEmpty ? title : shortDesc,
                category: category
            )
        }
        let clean = raw.prefix(20).trimmingCharacters(in: .whitespacesAndNewlines)
        return StickerRecognitionResult(
            title: clean.isEmpty ? "表情包" : String(clean),
            content: raw,
            scenario: "日常聊天",
            shortDesc: clean.isEmpty ? "可爱表情包" : String(clean),
            category: "日常"
        )
    }
}

// MARK: - 表情包标签解析器

public struct StickerTagMatch {
    public let rawTag: String
    public let id: String
    public let desc: String?
}

public enum StickerParser {
    private static let regex = try! NSRegularExpression(pattern: #"\[贴:([A-Za-z0-9_-]+)(?:\s+([^\]]*))?\]"#)
    private static let flipRegex = try! NSRegularExpression(pattern: #"\[翻:([^\]]+)\]"#)

    public static func parseFirst(in text: String) -> (cleanText: String, match: StickerTagMatch?) {
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            let stripped = flipRegex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
            return (stripped.trimmingCharacters(in: .whitespacesAndNewlines), nil)
        }
        let rawTag = ns.substring(with: m.range)
        let id = ns.substring(with: m.range(at: 1))
        var desc: String? = nil
        if m.numberOfRanges > 2 && m.range(at: 2).location != NSNotFound {
            desc = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces)
        }
        var clean = text.replacingOccurrences(of: rawTag, with: "")
        clean = flipRegex.stringByReplacingMatches(in: clean, range: NSRange(location: 0, length: (clean as NSString).length), withTemplate: "")
        return (clean.trimmingCharacters(in: .whitespacesAndNewlines), StickerTagMatch(rawTag: rawTag, id: id, desc: desc))
    }
}

/// [P-09] `[翻:抽屉名]` 的取用与清除。解析放在这里，让 Agent 层也能拿到，
/// 不依赖 UI 文件里的 StickerParser 内部正则。
public enum StickerFlipParser {
    private static let flipRegex = try! NSRegularExpression(pattern: #"\[翻:([^\]]+)\]"#)

    /// 回复里第一个要翻的抽屉名（去掉空白）。没有就返回 nil。
    public static func firstDrawer(in text: String) -> String? {
        let ns = text as NSString
        guard let m = flipRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1 else { return nil }
        let name = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// 抹掉所有 `[翻:...]` 标签。
    public static func strippingDrawerTags(_ text: String) -> String {
        let ns = text as NSString
        return flipRegex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 表情包展示组件与全屏预览

// MARK: - [3-B 醒醒] 表情包动图渲染组件 (StickerAnimatedImageView)
// 动图（uiImage.images != nil）走 UIImageView 自动循环播放动画；静态图走 SwiftUI Image

public struct StickerAnimatedImageView: View {
    public let image: UIImage
    public var contentMode: ContentMode = .fit

    public init(image: UIImage, contentMode: ContentMode = .fit) {
        self.image = image
        self.contentMode = contentMode
    }

    public var body: some View {
        if let images = image.images, !images.isEmpty {
            StickerRepresentable(image: image)
                .aspectRatio(image.size.width / max(1, image.size.height), contentMode: contentMode)
        } else {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: contentMode)
        }
    }
}

private struct StickerRepresentable: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleAspectFit
        view.clipsToBounds = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.image = image
        view.startAnimating()
        return view
    }

    func updateUIView(_ uiView: UIImageView, context: Context) {
        if uiView.image !== image {
            uiView.image = image
            if let images = image.images, !images.isEmpty {
                uiView.startAnimating()
            } else {
                uiView.stopAnimating()
            }
        }
    }
}

public struct StickerThumbnailView: View {
    /// 贴纸在消息里的最大边长。量高那边也用这个常量，两边不许各写一个数。
    public static var maxSide: CGFloat { ChatRowMetricsCore.stickerMaxSide }
    public let sticker: StickerItem
    /// 这一处显示用的长边。消息里是 130；输入栏预览条那种小位置传自己的尺寸。
    ///
    /// 以前只给 `.frame(maxWidth:maxHeight:)` 上限：小图源和极端宽高比的图
    /// 渲染出来只有几十 pt（截图里思考表情包才 37pt 宽），而种子永远按 130
    /// 算——下面一大块空白，收缩推迟时空白还赖着。现在显式给宽高，
    /// 「长边固定、短边按宽高比」，不会因为源图小而缩成一团。
    public var maxSide: CGFloat
    private var displaySize: CGSize {
        // 读文件头拿像素尺寸，不解整图——和估算层读同一个来源。
        ChatRowMetricsCore.stickerDisplaySize(
            pixelSize: StickerStore.shared.pixelSize(for: sticker)
                .map { (width: $0.width, height: $0.height) },
            maxSide: maxSide)
    }
    @State private var showZoomSheet = false

    public init(sticker: StickerItem, maxSide: CGFloat? = nil) {
        self.sticker = sticker
        self.maxSide = maxSide ?? ChatRowMetricsCore.stickerMaxSide
    }

    public var body: some View {
        Button {
            showZoomSheet = true
        } label: {
            if let uiImage = StickerStore.shared.image(for: sticker) {
                let size = displaySize
                StickerAnimatedImageView(image: uiImage)
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                    .shadow(color: Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0, alpha: 0.4) : UIColor(white: 0, alpha: 0.06) }), radius: 3, x: 0, y: 1)
            } else {
                // [A17] Terminal state, not a spinner: `image(for:)` decodes
                // synchronously, so nil here means the file is gone or
                // undecodable — it will never arrive, and a spinner would
                // spin forever in the bubble and the picker alike.
                // [占位高度和种子对齐] 尺寸走同一个常量，估算那边按 80×80 算。
                VStack(spacing: 4) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                    Text(AppLocalized("Image unavailable"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(width: ChatRowMetricsCore.stickerPlaceholderSide,
                       height: ChatRowMetricsCore.stickerPlaceholderSide)
            }
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showZoomSheet) {
            StickerZoomPreviewSheet(sticker: sticker)
        }
    }
}

public struct StickerDeletedPlaceholderView: View {
    // [P-06] 观察字号/主题字体，设置里一改这里立刻重绘。
    @ObservedObject var fontSettings = FontSettings.shared
    @ObservedObject var appearanceStudio = AppearanceStudio.shared
    public init() {}

    public var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(ChatFont.font(13))
                .foregroundColor(.secondary)
            Text("已删除表情包")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        // [占位高度和种子对齐] 估算层按这个常量算，实际渲染也定死这个高度。
        .frame(height: ChatRowMetricsCore.stickerDeletedPlaceholderHeight)
    }
}

public struct StickerZoomPreviewSheet: View {
    public let sticker: StickerItem
    @Environment(\.dismiss) private var dismiss

    public init(sticker: StickerItem) {
        self.sticker = sticker
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    if let uiImage = StickerStore.shared.image(for: sticker) {
                        StickerAnimatedImageView(image: uiImage)
                            .frame(maxWidth: 240, maxHeight: 240)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .shadow(color: Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0, alpha: 0.45) : UIColor(white: 0, alpha: 0.1) }), radius: 8, x: 0, y: 3)
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(sticker.title)
                                .font(.title3.bold())
                            Spacer()
                            Text("编号: \(sticker.id)")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }

                        if !sticker.shortDesc.isEmpty {
                            Label("短描述: \(sticker.shortDesc)", systemImage: "sparkles")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }

                        if !sticker.category.isEmpty {
                            Label("抽屉分类: \(sticker.category)", systemImage: "tray.full")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }

                        if !sticker.scenario.isEmpty {
                            Label("使用场景: \(sticker.scenario)", systemImage: "clock")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }

                        if !sticker.content.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("画面内容")
                                    .font(.caption.bold())
                                    .foregroundColor(.secondary)
                                Text(sticker.content)
                                    .font(.body)
                            }
                            .padding(.top, 4)
                        }
                    }
                    .padding(16)
                    .background(AppearanceStudio.shared.color(.surface, scope: ThemeColorLayer.chat))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .padding()
            }
            .navigationTitle("表情包详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}


enum StickerPickerActiveSheet: Identifiable {
    case add
    case edit(StickerItem)

    var id: String {
        switch self {
        case .add: return "add"
        case .edit(let item): return "edit_\(item.id)"
        }
    }
}

// MARK: - 表情包登记与编辑弹窗 (StickerEditSheet)

struct StickerEditSheet: View {
    var editingItem: StickerItem?
    var initialImageData: Data? = nil
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = StickerStore.shared

    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var showFilePicker: Bool = false
    @State private var imageData: Data?
    @State private var autoAiRecognize: Bool = VisionGroupResolver.isConfigured
    @State private var isRecognizing: Bool = false

    static func loadData(from item: PhotosPickerItem) async -> Data? {
        do {
            if let data = try await item.loadTransferable(type: Data.self), !data.isEmpty {
                return data
            }
        } catch {
            print("[StickerEditSheet] loadTransferable Data error: \(error)")
        }
        return nil
    }

    @State private var title: String = ""
    @State private var content: String = ""
    @State private var scenario: String = ""
    @State private var shortDesc: String = ""
    @State private var category: String = "日常"

    var isEditMode: Bool { editingItem != nil }

    var body: some View {
        NavigationStack {
            Form {
                // Section 1: 图片选择与预览
                Section("表情包图片") {
                    HStack(spacing: 16) {
                        if let data = imageData, let uiImage = StickerStore.decodeImage(from: data) {
                            StickerAnimatedImageView(image: uiImage)
                                .frame(width: 84, height: 84)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .stroke(Color.primary.opacity(0.1), lineWidth: 0.5)
                                )
                        } else {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(AppearanceStudio.shared.color(.mutedSurface, scope: ThemeColorLayer.chat))
                                .frame(width: 84, height: 84)
                                .overlay(
                                    Image(systemName: "photo.badge.plus")
                                        .font(.system(size: 28))
                                        .foregroundColor(.secondary)
                                )
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                                    Text(imageData == nil ? "相册选择" : "更换图片")
                                        .font(.subheadline.weight(.medium))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(ChatColors.accent)
                                        .foregroundColor(.white)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.borderless)

                                Button {
                                    showFilePicker = true
                                } label: {
                                    Text("从文件选择")
                                        .font(.subheadline.weight(.medium))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(Color.secondary.opacity(0.15))
                                        .foregroundColor(.primary)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.borderless)
                            }

                            if isRecognizing {
                                HStack(spacing: 6) {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                    Text("AI 识别情绪中…")
                                        .font(.caption)
                                        .foregroundColor(ChatColors.accent)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }

                // Section 2: 登记方式切换
                if !isEditMode {
                    Section {
                        if VisionGroupResolver.isConfigured {
                            Toggle("AI 自动识图预填", isOn: $autoAiRecognize)
                        } else {
                            HStack {
                                Text("识图模型")
                                Spacer()
                                Text("未配置（当前为手动登记）")
                                    .foregroundColor(.secondary)
                                    .font(.subheadline)
                            }
                        }
                    }
                }

                // Section 3: 详细信息字段
                Section("表情包信息") {
                    HStack {
                        Text("情绪标题*")
                            .font(.body.weight(.medium))
                            .frame(width: 80, alignment: .leading)
                        TextField("如：委屈、嘲讽、撒娇", text: $title)
                    }

                    HStack {
                        Text("抽屉分类")
                            .font(.body.weight(.medium))
                            .frame(width: 80, alignment: .leading)
                        Picker("", selection: $category) {
                            ForEach(store.categories, id: \.self) { cat in
                                Text(cat).tag(cat)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                    HStack {
                        Text("短描述")
                            .font(.body.weight(.medium))
                            .frame(width: 80, alignment: .leading)
                        TextField("约10字，如：委屈抱枕头", text: $shortDesc)
                    }

                    HStack {
                        Text("使用场景")
                            .font(.body.weight(.medium))
                            .frame(width: 80, alignment: .leading)
                        TextField("如：撒娇求原谅", text: $scenario)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("完整内容")
                            .font(.body.weight(.medium))
                        TextField("画面是什么，图上有什么字", text: $content, axis: .vertical)
                            .lineLimit(2...4)
                    }
                }
            }
            .navigationTitle(isEditMode ? "编辑表情包" : "登记表情包")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isEditMode ? "保存" : "确认入库") {
                        save()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || imageData == nil)
                }
            }
            // [04b-2 §6] `.fileImporter` (open-in-place) plus a hard
            // `startAccessingSecurityScopedResource()` gate: on a resigned
            // build the grant is never given, so the guard returned early and
            // picking a file did nothing, silently. Copy mode instead.
            .sheet(isPresented: $showFilePicker) {
                DocumentCopyPicker(contentTypes: [.image, .gif, .data],
                                   allowsMultipleSelection: false) { urls in
                    guard let url = urls.first else { return }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    guard let data = try? Data(contentsOf: url), !data.isEmpty else { return }
                    if data.count <= 15 * 1024 * 1024 {
                        self.imageData = data
                        let name = url.deletingPathExtension().lastPathComponent
                        if self.title.isEmpty { self.title = name }
                        if self.shortDesc.isEmpty { self.shortDesc = name }
                    } else {
                        MinisToast.show(AppLocalized("图片超过15MB上限"), systemImage: "exclamationmark.triangle.fill")
                    }
                } onDone: {
                    showFilePicker = false
                }
            }
        .onChange(of: selectedPhotoItem) { newItem in
                guard let newItem else { return }
                Task {
                    if let loaded = await Self.loadData(from: newItem) {
                        await MainActor.run {
                            self.imageData = loaded
                            if !isEditMode && autoAiRecognize && VisionGroupResolver.isConfigured {
                                runAiRecognition(data: loaded)
                            }
                        }
                    }
                }
            }
            .onAppear {
                if let item = editingItem {
                    title = item.title
                    content = item.content
                    scenario = item.scenario
                    shortDesc = item.shortDesc
                    category = item.category
                    if let rawData = store.imageData(for: item) {
                        imageData = rawData
                    } else if let img = store.image(for: item) {
                        imageData = img.pngData()
                    }
                } else {
                    category = store.categories.first ?? "日常"
                    if let initial = initialImageData {
                        imageData = initial
                        if autoAiRecognize && VisionGroupResolver.isConfigured {
                            runAiRecognition(data: initial)
                        }
                    }
                }
            }
        }
    }

    private func runAiRecognition(data: Data) {
        isRecognizing = true
        Task {
            do {
                let res = try await store.recognizeSticker(imageData: data)
                await MainActor.run {
                    isRecognizing = false
                    if self.title.isEmpty { self.title = res.title }
                    if self.content.isEmpty { self.content = res.content }
                    if self.scenario.isEmpty { self.scenario = res.scenario }
                    if self.shortDesc.isEmpty { self.shortDesc = res.shortDesc }
                    if self.category == "日常" || self.category.isEmpty {
                        self.category = res.category
                    }
                }
            } catch {
                await MainActor.run {
                    isRecognizing = false
                }
            }
        }
    }

    private func save() {
        guard let data = imageData, !title.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if let editingItem {
            store.updateSticker(
                id: editingItem.id,
                title: title,
                content: content,
                scenario: scenario,
                shortDesc: shortDesc,
                category: category,
                newImageData: data
            )
        } else {
            // [A17] If the image could not be stored, say so and stay on
            // the sheet: dismissing would pretend the sticker was added.
            guard store.addSticker(
                imageData: data,
                title: title,
                content: content,
                scenario: scenario,
                shortDesc: shortDesc.isEmpty ? nil : shortDesc,
                category: category
            ) != nil else {
                MinisToast.show(AppLocalized("Could not save this sticker — its image could not be written."), systemImage: "exclamationmark.triangle.fill")
                return
            }
        }
        dismiss()
    }
}

/// [T-composer-glass 11-10] 上游那块皮:iOS 26 真玻璃,老系统退回薄材质。
/// 她原话「输入栏 UI 做成上游那样一模一样的。透明的」——所以不再用实底 inputBarSolid。
private struct GlassComposerSurface: ViewModifier {
    var attached: Bool = false
    var topOnly: Bool = false
    /// 展开态圆角 20。收起态已经没了（isComposerCollapsed 恒 false），
    /// 28 那条路只为兼容旧参数保留。
    var collapsed: Bool = false

    @ObservedObject private var appearanceStudio = AppearanceStudio.shared
    @Environment(\.colorScheme) private var colorScheme

    /// 浅色档才压暗膜：亮壁纸上玻璃会把字顶糊，16% 黑膜只加在浮动 chrome
    /// 上（2026-10-29 那条老规矩），不是全屏罩。深色档不用——深玻璃 +
    /// 浅字本身够。判的是主题明暗（跟字色走同一信号）；壁纸本身在 App 里
    /// 没有明暗信号可读。（ComposerSurface.sampleOverlay 同款规矩。）
    private var needsScrim: Bool { colorScheme != .dark }

    private var shape: AnyShape {
        if topOnly {
            // 和输入栏 attached 态同一对圆角（20），接缝才是一条线；
            // 以前托盘 22、栏 20，差 2pt。
            return AnyShape(UnevenRoundedRectangle(
                topLeadingRadius: 20, bottomLeadingRadius: 0,
                bottomTrailingRadius: 0, topTrailingRadius: 20,
                style: .continuous))
        }
        if attached {
            return AnyShape(UnevenRoundedRectangle(
                topLeadingRadius: 20, bottomLeadingRadius: 0,
                bottomTrailingRadius: 0, topTrailingRadius: 20,
                style: .continuous))
        }
        // 展开态 20（收起态已经没了，collapsed 恒 false）。
        return AnyShape(RoundedRectangle(cornerRadius: collapsed ? 28 : 20,
                                         style: .continuous))
    }

    func body(content: Content) -> some View {
        // 读一次：图换了、删了、透明度滑了都要重画（persistPack 会 bump 它）。
        let _ = appearanceStudio.themePackRevision
        if !appearanceStudio.glassEnabled {
            // [glass-switch] 玻璃关了：实底 inputBarSolid（旧栏/无障碍回落
            // 同款，0.94 下限保字）+ 图照旧 + 浅色档暗膜；托盘照样铺到物理底。
            if topOnly {
                content
                    .background { shape.fill(ChatColors.inputBarSolid) }
                    .overlay(shape.stroke(ChatColors.inputIconBorder.opacity(0.6), lineWidth: 0.5))
                    .ignoresSafeArea(.container, edges: .bottom)
            } else if let image = appearanceStudio.inputBarImage() {
                content
                    .background { solidBackdrop(image) }
                    .overlay(shape.stroke(ChatColors.inputIconBorder.opacity(0.6), lineWidth: 0.5))
            } else {
                content
                    .background { shape.fill(ChatColors.inputBarSolid) }
                    .overlay(shape.stroke(ChatColors.inputIconBorder.opacity(0.6), lineWidth: 0.5))
            }
        } else if #available(iOS 26.0, *) {
            if topOnly {
                // 托盘要一路铺到屏幕物理底,不然底边和屏幕之间漏一条壁纸
                //(「底部悬空」那个老毛病,ComposerSurface 的 .tray 也这么处理)。
                // 托盘不画栏的图：那是抽屉，不是输入条。
                content
                    .glassEffect(.regular, in: shape)
                    .ignoresSafeArea(.container, edges: .bottom)
            } else if let image = appearanceStudio.inputBarImage() {
                // 有图：图 + 暗膜都进玻璃的底衬（backdrop），玻璃盖在上面
                // 折射它，字浮在玻璃上。没图走下面那条原样。
                content
                    .glassEffect(.regular, in: shape)
                    .background { glassBackdrop(image) }
            } else {
                content.glassEffect(.regular, in: shape)
            }
        } else if let image = appearanceStudio.inputBarImage() {
            content
                .background { materialBackdrop(image) }
                .overlay(shape.stroke(ChatColors.inputIconBorder.opacity(0.6), lineWidth: 0.5))
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(ChatColors.inputIconBorder.opacity(0.6), lineWidth: 0.5))
        }
    }

    /// 玻璃底衬（只在有图时挂在玻璃后面）：图在最底 → 玻璃底色 →
    /// 浅色档一层 16% 黑膜。图的不透明度走装扮页滑杆
    /// （MinisThemeShape.inputBarImageOpacity，默认 0.28，夹在 0.05–1），
    /// 这处不写死任何透明度。图裁成跟玻璃同一个 shape，不会从圆角外面露出来。
    private func glassBackdrop(_ image: UIImage) -> some View {
        ZStack {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .opacity(MinisThemeShape.inputBarImageOpacity)
                .clipShape(shape)
            shape.fill(ChatColors.inputGlassBg)
            if needsScrim {
                shape.fill(.black.opacity(0.16))
            }
        }
    }

    /// 实底衬（只在玻璃关了、有图时挂）：实底 → 图 → 浅色档暗膜。
    /// 前两层跟玻璃底衬 glassBackdrop 是反的：那份是图在底、玻璃底色在图上；
    /// 这份必须实底在底、图在上——实底 inputBarSolid 不透明度最低 0.94，图放
    /// 底下会被全盖住。只有暗膜压在最上保字这一点两边一样。图的不透明度走同一条滑杆。
    private func solidBackdrop(_ image: UIImage) -> some View {
        ZStack {
            shape.fill(ChatColors.inputBarSolid)
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .opacity(MinisThemeShape.inputBarImageOpacity)
                .clipShape(shape)
            if needsScrim {
                shape.fill(.black.opacity(0.16))
            }
        }
    }

    /// 回落底衬（只在有图时挂）：图 → 底色 → 暗膜 → ultraThinMaterial
    /// 压在最上，材质把底下那层糊掉，字浮在材质上。顺序跟死的
    /// ComposerSurface.materialBackground 不一样：那份是样张预览，
    /// 图叠在最上面；真栏要保字，暗膜必须压在图上面（395 P2-7 的教训）。
    private func materialBackdrop(_ image: UIImage) -> some View {
        ZStack {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .opacity(MinisThemeShape.inputBarImageOpacity)
                .clipShape(shape)
            shape.fill(ChatColors.inputGlassBg)
            if needsScrim {
                shape.fill(.black.opacity(0.16))
            }
            shape.fill(.ultraThinMaterial)
        }
    }
}
