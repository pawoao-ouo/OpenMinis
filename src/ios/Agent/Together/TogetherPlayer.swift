//
//  TogetherPlayer.swift
//  MinisApp
//
//  一起听 · 音频引擎。
//
//  为什么不复用 GlobalAudioPlayer：那是语音气泡的引擎，逻辑绑在
//  "tts-xxx" 文件名和续听上，音乐需要的是换歌从头、长播、精确 seek。
//  两个引擎各管各的，锁屏那一层（VoiceNowPlaying）统一路由。
//
//  后台播放不靠这里：AudioSessionCoordinator 管 session，
//  Info.plist 的 audio background mode 已经在。这里只负责"声音从哪出"。
//

import Foundation
import AVFoundation
import Combine

/// [P2-C] playTrackForAI 的返回：成功必须以播放器状态确认为准，
/// 失败必须说明原因——AI 不许凭"写状态成功"就说"放上了"。
/// 工具层把 message 原样返回给模型；succeeded 只有 .playing 是真。
enum TogetherAIPlayResult {
    case playing(title: String)
    case trackNotFound(trackId: String)
    case fileMissing(title: String)
    case quietWindow(title: String)
    case itemFailed(title: String)
    case timeout(title: String)
    case superseded(title: String)

    var succeeded: Bool {
        if case .playing = self { return true }
        return false
    }

    /// 给模型读的结果文案：成功只有一种，失败各说各的原因。
    var message: String {
        switch self {
        case .playing(let title):
            return "Playing \"\(title)\" — confirmed sounding (player is playing, item ready)."
        case .trackNotFound(let trackId):
            return "Could not play: no track with id \"\(trackId)\" in the library. Do not say it is playing."
        case .fileMissing(let title):
            return "Could not play \"\(title)\": the audio file is missing. Do not say it is playing."
        case .quietWindow(let title):
            return "Did not play \"\(title)\": the user just acted (within 2s). Wait and retry later; do not say it is playing."
        case .itemFailed(let title):
            return "Could not play \"\(title)\": the file failed to start (corrupt or unsupported). Do not say it is playing."
        case .timeout(let title):
            return "Could not confirm \"\(title)\" is sounding within 10s. Do not say it is playing."
        case .superseded(let title):
            return "Another track took over before \"\(title)\" was confirmed playing. Check what is actually playing instead of claiming this one."
        }
    }
}

@MainActor
final class TogetherPlayer: ObservableObject {

    static let shared = TogetherPlayer()
    private init() {
        // 一启动就跟：面板关着的时候我换歌，她那边也该听见。
        startFollowing()
    }

    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var track: TogetherTrack?

    /// 真有一个播放器活着（暂停也算）。锁屏那一层靠这个判断该听谁的。
    var isActive: Bool { player != nil }

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endToken: NSObjectProtocol?
    private var failToken: NSObjectProtocol?
    /// item.status 的 KVO：只有到 .readyToPlay 才算真能放。跟 endToken /
    /// failToken 一样跟某一首 item 绑，换歌时在 teardown() 里作废。
    private var statusObservation: NSKeyValueObservation?
    /// .unknown 超过有界等待仍没就绪的看门狗，换歌/清理时取消。
    private var unknownWatchdog: Task<Void, Never>?
    /// 这首已经判了"播不出来"：之后的 .readyToPlay 不能再把"在放"认回来，
    /// 也不能再 toast 一次。换歌时在 teardown() 里清掉。
    private var statusFailed = false
    private var lastReportedSecond: Double = -1
    private var didSuspendSilentAudio = false
    /// 跟随：上一次处理过的事件 id。
    /// 不能用 revision——播放进度回写也会涨 revision，会把同一条 play 反复触发。
    private var seenEventId = ""
    /// Hub 订阅：状态变了才跟，不再按秒空转。
    private var hubCancellable: AnyCancellable?
    /// 递交看门狗：pending 悬着、又一直没有状态变化时，超时也要落定。
    /// 只盯当前这一笔（requestedAt 对上才动），新的一笔来了旧任务作废。
    private var handoffWatchdog: Task<Void, Never>?
    private var watchedHandoffAt: Int?
    /// 语音压音的嵌套层数：同一段语音可能前后脚来两次开始通知，
    /// 单个 Bool 会被第二次"开始"吃掉、第一次"结束"就提前恢复。
    private var duckDepth = 0
    /// 这轮压音开始前是不是在放。结束时只有它为真才敢恢复。
    private var duckedWasPlaying = false
    /// 正在被语音压住、且压音前在放：界面上的播放键这时不许画成"播放"，
    /// 她按下去是"保持安静"而不是恢复。供面板 / 微控条 / 同步页刷新图标。
    @Published private(set) var isVoiceDucked = false
    /// 控制键该画成"暂停"还是"播放"：真在放、或者正被语音压住（压音前在放），
    /// 都画暂停——按下去是停 / 保持安静，不会盖过语音去。
    var showsPauseControl: Bool { isPlaying || isVoiceDucked }
    /// 压音期间她亲手按了暂停：说完也不许自己响。
    private var userPausedDuringDuck = false
    /// 来电/耳机打断时是不是在放：打断结束只有它为真才敢恢复。
    private var interruptedWhilePlaying = false
    /// 用户最后一次亲手动作的时间（秒）。只在内存里，不进 state.json。
    /// AI 的命令要跟它比时间：比它旧的、或者落在它后面两秒内的，一律压住。
    private var lastUserIntentAt: Int = 0
    /// [一起听全修 12-20] 旧 userHeldPause 锁已删：暂停只是状态，不是权限收回。
    /// 现在只剩 lastUserIntentAt 的两秒防抢窗。
    private var pendingPause = false

    /// 给工具层读的防抢窗基准（AI 的 mode/queue 也走同一道窗）。
    var lastUserIntentSeconds: Int { lastUserIntentAt }
    /// 随机播放的固定顺序。队列不变就不重洗；落盘一份（shuffleOrder），
    /// App 重开还是同一副牌，当前这首钉在原地。
    private var shufflePlan: [String] = []
    private var shuffleCursor: Int = -1
    private var shuffleQueueKey: String = ""
    private var lastPersistedShuffleOrder: [String] = []
    private var voiceObservers: [NSObjectProtocol] = []
    /// 听写（录音）压音这一层：只记自己压进去的那一次。
    private var speechCancellable: AnyCancellable?
    private var speechDuckActive = false
    private var didStartFollow = false
    private let store = TogetherStore.shared
    private let logger = AppLogger(category: "TogetherPlayer")
    /// 用户手动动作之后，AI 的静默窗口（秒）。这两秒里 AI 不许把歌顶回去。
    static let aiQuietSeconds = 2
    /// 递交的遥控器多久没人接手就自动落定（秒）。
    static let handoffTimeoutSeconds = 10

    // MARK: 播放

    /// 换一首。position 是起始秒数。
    /// autoplay 为 false 时只装载不发声——恢复"上次是暂停"的状态要用它，
    /// 否则先播一下再暂停，杀进程重开会听到"响一下"，暂停就没粘住。
    func load(_ newTrack: TogetherTrack, from position: Double = 0, autoplay: Bool = true) {
        guard let url = store.audioURL(for: newTrack) else {
            logger.error("[Together] \(newTrack.title) 没有音频文件")
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            logger.error("[Together] 文件不存在：\(url.path)")
            return
        }

        teardown()
        pendingPause = false
        track = newTrack
        duration = newTrack.duration > 0 ? newTrack.duration : 0

        let item = AVPlayerItem(url: url)
        let p = AVPlayer(playerItem: item)
        p.actionAtItemEnd = .pause
        player = p

        // 后台被系统续命靠这条静音轨；开始播才拿，停就还回去。
        if !didSuspendSilentAudio {
            BackgroundKeepAliveManager.shared.suspendSilentAudioForMedia()
            didSuspendSilentAudio = true
        }
        // 只有真的要响才拿会话名额：冷启动装回暂停的歌、或跟随收敛到一首
        // 不响的歌时，旧歌的名额到此为止——不结束，duckOthers 档会一直占着。
        if autoplay {
            AudioSessionCoordinator.shared.begin(.togetherPlayback)
        } else {
            AudioSessionCoordinator.shared.end(.togetherPlayback)
        }

        addPeriodicObserver()
        addEndObserver()
        addStatusObserver(for: item, autoplay: autoplay)

        if position > 0 {
            p.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                   toleranceBefore: .zero, toleranceAfter: .zero)
            currentTime = position
        } else {
            currentTime = 0
        }
        if autoplay {
            p.play()
            // [P2-1] 压音期间起歌：不许盖过语音。立刻压住（pauseForDuck
            // 只停播放器、不还名额），并记下这首是该放的——语音结束时
            // duckForVoiceEnd 的四道条件才有这首歌可续。KVO ready 分支
            // 里还有同一道闸（见 addStatusObserver）：load 到 ready 之间
            // 播放器已经先响起来过，只拦一边不够。
            if duckDepth > 0 {
                duckedWasPlaying = true
                pauseForDuck()
            }
            // isPlaying 不在这里认：只有 item 到 .readyToPlay 才算真能放，
            // 认早了，坏文件/无声轨会顶着暂停键、MiniBar 挂着歌名，却一声不响。
            // 认"在放"的动作在 addStatusObserver 的 ready 分支里。
        } else {
            isPlaying = false
        }
        VoiceNowPlaying.shared.refresh()

        // 扫目录进来的歌没有时长，读一次回填，列表就不会一直显示 0:00。
        let trackId = newTrack.id
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let d = try? await item.asset.load(.duration) {
                let secs = d.seconds
                if secs.isFinite, secs > 0 {
                    if self.duration < secs { self.duration = secs }
                    self.store.updateDuration(trackId: trackId, duration: secs)
                }
            }
        }
    }

    /// 唯一的换歌口子：所有点歌、切歌、播完接歌都走这里。
    /// 先看音频文件在不在——不在就一个字都不改、不打断当前这首，只报一声错。
    @discardableResult
    func start(_ newTrack: TogetherTrack, from position: Double = 0,
               by actor: TogetherActor, queue: [String]? = nil, queueSource: String? = nil) -> Bool {
        guard let url = store.audioURL(for: newTrack),
              FileManager.default.fileExists(atPath: url.path) else {
            logger.error("[Together] \(newTrack.title) 的音频文件不在，没换歌")
            MinisToast.show(TogetherCopy.trackFileMissing(newTrack.title), systemImage: "exclamationmark.triangle.fill")
            return false
        }
        load(newTrack, from: position)
        store.play(trackId: newTrack.id, at: position, by: actor, queue: queue, queueSource: queueSource)
        return true
    }

    /// [P2-C] AI 放歌的原生入口：唯一一条"AI 说放歌"该走的路。
    /// 和 shell 写 state.json 再等跟随回放不同，这条路当场给结论：
    /// start() 调播放器、再回读播放器状态确认真出声，成功才算成功。
    /// 门和跟随回放同一套（held-pause / quiet-window；直接调用没有事件，
    /// stale 不适用）；攥住的暂停直接拒掉，绝不替她清锁。
    /// 失败一个字都不写进 state——playing=true 只在真开始放时出现。
    /// 工具层把结果原样返回给模型：只有 .playing 才可以说"放上了"。
    /// （工具定义与分发不在本次白名单，见报告：需在 makeAgentTools 里
    /// 注册 together_play、并在 executeSingleToolUse 里调这里。）
    @discardableResult
    func playTrackForAI(trackId: String, from position: Double = 0,
                        queue: [String]? = nil, queueSource: String? = nil) async -> TogetherAIPlayResult {
        // 跟随器必须活着：它是 MiniBar/锁屏的信号源；没它，播放器响了
        // 面板也不知道。startFollowing 幂等，调多次也只装一次。
        startFollowing()
        guard let track = store.library().track(id: trackId) else {
            return .trackNotFound(trackId: trackId)
        }
        let title = track.title
        // [一起听全修 12-20 · AI 平等权] 暂停只是状态，不是权限收回：
        // 旧 heldPause 锁不再拦 AI；只保留两秒防抢窗（她刚亲手动作过）。
        if !TogetherPolicy.shouldExecuteAICommand(
            secondsSinceUserIntent: TogetherStore.now() - lastUserIntentAt,
            quietSeconds: Self.aiQuietSeconds) {
            recordAISuppressed(trackId: trackId, reason: "quiet-window")
            return .quietWindow(title: title)
        }
        guard start(track, from: position, by: .ai, queue: queue, queueSource: queueSource) else {
            return .fileMissing(title: title)
        }
        return await confirmPlaying(trackTitle: title, trackId: track.id, timeoutSeconds: 12)
    }

    /// [一起听全修 12-20] AI 的暂停 / 继续 / 切歌 / 拖进度 / 模式：与她按 UI
    /// 同等效力，只过两秒防抢窗。返回一句给模型读的结果。
    @discardableResult
    func pauseForAI() -> String {
        guard TogetherPolicy.shouldExecuteAICommand(
            secondsSinceUserIntent: TogetherStore.now() - lastUserIntentAt,
            quietSeconds: Self.aiQuietSeconds) else {
            return "Not paused: the user just acted (within 2s). Wait and retry; do not say it is paused."
        }
        startFollowing()
        // [1127 打回 2] 加载中也必须真暂停：pause() 在 player 已装但还没 ready
        // 时会记 pendingPause，ready 时先判它，不许自己响起来。
        let hadSomething = isPlaying || player != nil || store.load().track != nil
        if isPlaying || duckDepth > 0 || player != nil {
            pause()
        }
        store.setPlaying(false, by: .ai, heldPause: TogetherPolicy.heldPauseAfterStop())
        if isPlaying { return "Could not pause." }
        // [1131 打回 7] 没装歌时和 resume 同一口径：说清是「没有东西可暂停」。
        guard hadSomething else { return "Nothing is playing, so there is nothing to pause." }
        return "Paused."
    }

    @discardableResult
    func resumeForAI() -> String {
        guard TogetherPolicy.shouldExecuteAICommand(
            secondsSinceUserIntent: TogetherStore.now() - lastUserIntentAt,
            quietSeconds: Self.aiQuietSeconds) else {
            return "Not resumed: the user just acted (within 2s). Wait and retry; do not say it is playing."
        }
        startFollowing()
        if player == nil {
            // 冷启动还没装回这首：按 state 里的歌装回来再放。
            let st = store.load()
            if let t = st.track { load(t, from: st.playback.position, autoplay: true) }
        }
        // [1137] 没歌可放就如实说，不许回报排队/在放。
        if player == nil, store.load().track == nil {
            return "Could not resume — no track loaded. Use together_play first."
        }
        // [审计二轮] state 里有歌但文件不见了：load() 早退、player 仍是
        // nil，压音期也不能回报 Queued——根本没东西可续。
        if player == nil {
            return "Could not resume — the track file is missing. Use together_play first."
        }
        if let t = store.load().track,
           let url = store.audioURL(for: t),
           !FileManager.default.fileExists(atPath: url.path) {
            return "Could not resume — the track file is missing. Use together_play first."
        }
        if !isPlaying { play() }
        if isActive, !store.load().playback.playing {
            store.setPlaying(true, by: .ai, heldPause: false)
        }
        // [1131 打回 7] 压音期 resume 不谎报「在放」：说清是排队，语音结束续播。
        if duckDepth > 0, duckedWasPlaying || !isPlaying {
            return "Queued: voice is playing. It will resume as soon as the voice stops. Do not say it is playing yet."
        }
        return isPlaying || showsPauseControl ? "Playing." : "Could not resume — no track loaded. Use together_play first."
    }

    @discardableResult
    func nextForAI() -> String {
        guard TogetherPolicy.shouldExecuteAICommand(
            secondsSinceUserIntent: TogetherStore.now() - lastUserIntentAt,
            quietSeconds: Self.aiQuietSeconds) else {
            return "Not skipped: the user just acted (within 2s). Wait and retry."
        }
        startFollowing()
        let wasPlaying = isPlaying || store.load().playback.playing
        skipTrack(+1, by: .ai, keepPaused: !wasPlaying)
        return track.map { "Now on \"\($0.title)\"." } ?? "No track to skip to."
    }

    @discardableResult
    func prevForAI() -> String {
        guard TogetherPolicy.shouldExecuteAICommand(
            secondsSinceUserIntent: TogetherStore.now() - lastUserIntentAt,
            quietSeconds: Self.aiQuietSeconds) else {
            return "Not skipped: the user just acted (within 2s). Wait and retry."
        }
        startFollowing()
        let wasPlaying = isPlaying || store.load().playback.playing
        skipTrack(-1, by: .ai, keepPaused: !wasPlaying)
        return track.map { "Now on \"\($0.title)\"." } ?? "No track to skip to."
    }

    @discardableResult
    func seekForAI(to position: Double) -> String {
        guard TogetherPolicy.shouldExecuteAICommand(
            secondsSinceUserIntent: TogetherStore.now() - lastUserIntentAt,
            quietSeconds: Self.aiQuietSeconds) else {
            return "Not seeked: the user just acted (within 2s). Wait and retry."
        }
        startFollowing()
        guard isActive || store.load().track != nil else { return "Nothing is loaded to seek in." }
        let clamped = max(0, position)
        if isActive { seek(to: clamped) }
        store.seek(to: clamped, by: .ai)
        return "Seeked to \(Int(clamped))s."
    }

    @discardableResult
    func setShuffleForAI(_ on: Bool) -> String {
        store.setShuffle(on)
        return on ? "Shuffle on." : "Shuffle off."
    }

    @discardableResult
    func setRepeatForAI(_ mode: String) -> String {
        switch mode {
        case "one": store.setModes(repeatOne: true, repeatAll: false, by: .ai)
        case "all": store.setModes(repeatOne: false, repeatAll: true, by: .ai)
        default: store.setModes(repeatOne: false, repeatAll: false, by: .ai)
        }
        return "Repeat: \(mode)."
    }

    /// 直接入口被门拦住时，和跟随回放一样在 state 里留一条 suppressed 记录，
    /// 免得"AI 推了歌、什么都没发生"在 state.json 里查不到原因。
    private func recordAISuppressed(trackId: String, reason: String) {
        let ev = TogetherEvent(
            id: "e_\(TogetherStore.now())_direct-ai",
            type: "play", by: TogetherActor.ai.rawValue, ts: TogetherStore.now(),
            detail: TogetherEventDetail(trackId: trackId)
        )
        store.reportSuppressed(original: ev, reason: reason)
    }

    /// 等 item 落到 .readyToPlay 且真在放（isPlaying 或 rate > 0），有界 10 秒——
    /// 和 P2-B 的 .unknown 看门狗同一边界，两个口子在同一秒判失败。
    /// item 中途被换（她切了歌）算 superseded，不替旧歌认成功；
    /// 10 秒还没就绪算 timeout：看门狗会走失败处理报一声，这里不重复 toast。
    /// 压音期间 isPlaying 是 false、rate 是 0：那段时间不算进 10 秒期限
    /// （每轮压住的 0.2 秒把截止点往后顺延），等到语音结束歌续上了再认——
    /// 长朗读再也不会把一首好好的歌误判成 timeout。
    private func confirmPlaying(trackTitle: String, trackId: String, timeoutSeconds: Int) async -> TogetherAIPlayResult {
        var deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        while Date() < deadline {
            if Task.isCancelled { return .timeout(title: trackTitle) }
            // [一起听全修 12-20] 确认不再拿「item 被换过」当失败：state 写盘与
            // followState 回放有时机差，同一首会被重载一次，旧 item 被换掉
            // 但歌其实放上了（12-02 / 12-19 / 12-20 三次误报）。现在只认
            // 事实：当前这首还是不是它、有没有在响、state 是不是写着在放。
            let currentId = track?.id
            let st = store.load()
            if currentId != trackId {
                if TogetherPolicy.isSuperseded(trackId: trackId,
                                               stateTrackId: st.track?.id,
                                               statePlaying: st.playback.playing) {
                    return .superseded(title: trackTitle)
                }
            } else if let item = player?.currentItem {
                switch item.status {
                case .failed:
                    return .itemFailed(title: trackTitle)
                case .readyToPlay:
                    if isPlaying || (player?.rate ?? 0) > 0 {
                        return .playing(title: trackTitle)
                    }
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
            // 再核对一次盘面：歌已经放上了（state 写着在放且本机就是这首），
            // 不等 item 状态也能认成功——别让一次重载把成功误报成失败。
            if TogetherPolicy.isPlayConfirmed(
                trackId: trackId,
                currentTrackId: track?.id,
                stateTrackId: st.track?.id,
                statePlaying: st.playback.playing,
                isPlaying: isPlaying,
                rate: Double(player?.rate ?? 0)) {
                return .playing(title: trackTitle)
            }
            // 压音期间不算进确认期限：歌没坏，只是被语音压着在等着。
            if duckDepth > 0 {
                deadline = deadline.addingTimeInterval(0.2)
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        // 最后再读一次盘面：歌真的在放就认成功，不再误报被抢。
        let finalState = store.load()
        if TogetherPolicy.isPlayConfirmed(
            trackId: trackId,
            currentTrackId: track?.id,
            stateTrackId: finalState.track?.id,
            statePlaying: finalState.playback.playing,
            isPlaying: isPlaying,
            rate: Double(player?.rate ?? 0)) {
            return .playing(title: trackTitle)
        }
        if TogetherPolicy.isSuperseded(trackId: trackId,
                                       stateTrackId: finalState.track?.id,
                                       statePlaying: finalState.playback.playing) {
            return .superseded(title: trackTitle)
        }
        return .timeout(title: trackTitle)
    }

    func play() {
        guard let p = player else { return }
        // 坏文件：item 已是终态 .failed，p.play() 是空操作，再认“在放”就是假装。
        // 先走统一的失败处理（toast + 落盘 false），再把死播放器卸掉——
        // 不卸，userPlay() 随后看 isActive（player 还在）为真，
        // 会把刚落盘的 false 又写回 true，假“在放”照样进 state.json。
        if p.currentItem?.status == .failed {
            handleUnplayableItem()
            teardown()
            return
        }
        // [P2-1] 压音期间不许起声：load() 之外唯一能让播放器出声的
        // 口子——跟随 resume、同首换位置再播、播完单曲循环、来电打断
        // 恢复都走这里，不走 load()，只拦 load() 和 KVO 的话这几条
        // 还是会盖过语音。压住，等语音结束 duckForVoiceEnd 再续；
        // 记下 duckedWasPlaying，恢复的四道条件才有这首可续。
        // duckForVoiceEnd 恢复时调 play()，那时层数已经是 0，不受影响。
        if duckDepth > 0 {
            duckedWasPlaying = true
            pauseForDuck()
            return
        }
        pendingPause = false
        if let d = p.currentItem?.duration.seconds, !d.isNaN, d > 0 {
            duration = d
        }
        // 播完了再点播放，从头开始。回写到 0，不然文件里还记着"播完了"的位置。
        if duration > 0, currentTime >= duration - 0.2 {
            p.seek(to: .zero)
            currentTime = 0
            reportProgress(force: true)
        }
        // 开始响才拿名额：load() 只在 autoplay 时拿，冷启动装回暂停的歌
        // 和压音暂停后恢复都要经过这里。Set 插入幂等，已持有时是空操作。
        AudioSessionCoordinator.shared.begin(.togetherPlayback)
        p.play()
        isPlaying = true
        VoiceNowPlaying.shared.refresh()
    }

    func pause() {
        // [一起听全修 12-20] 加载窗口里按了暂停：还没到 ready，先记住，
        // ready 时先判它，别自己响起来。
        if player != nil, !isPlaying {
            pendingPause = true
        }
        player?.pause()
        // 停下就还名额：用户亲手停、来电打断、耳机拔掉时，这里就是释放点。
        AudioSessionCoordinator.shared.end(.togetherPlayback)
        isPlaying = false
        reportProgress(force: true)
        VoiceNowPlaying.shared.refresh()
    }

    /// 压音专用的暂停：只停播放器、不还名额。压音期间 .replyTTS 还攥着
    /// 会话，名额还了，TTS 一说完 apply() 看到空集就会先关一次会话、
    /// 恢复时再开一次——正是 [AUD8-11] 禁止的那种先关后开。
    /// 名额留到她压音期间按停（recordSilenceDuringDuck）或恢复的 play() 再说。
    private func pauseForDuck() {
        player?.pause()
        isPlaying = false
        reportProgress(force: true)
        VoiceNowPlaying.shared.refresh()
    }

    func toggle() {
        if isPlaying { pause() } else { play() }
    }

    /// 用户亲手按的播放/暂停：本地状态和 state.json 一起改，重启后还是她按的那一下。
    /// AI 派来的 pause / resume 也走 stop 或 followState，不经过这里，免得把控制权记成用户。
    /// 面板、微控条、同步页、锁屏、控制中心、耳机都走这一个入口，暂停才会真的粘住。
    func userToggle() {
        if isPlaying { userPause() } else { userPlay() }
    }

    /// 用户亲手按的播放（锁屏 play / 耳机播放键）。
    /// 只要播放器活着就落盘：文件里记着"AI 在放"时她按播放，是她接过了遥控器，
    /// by 也得跟着回来，不能只看文件是不是已经写着 playing。
    func userPlay() {
        // 压音期间、且压音前在放：她按"播放"是让它保持安静，绝不盖过语音。
        // 以前这里直接 play()，音乐盖过语音、TTS 结束时还在响，她的暂停意图就丢了。
        if duckDepth > 0, duckedWasPlaying { recordSilenceDuringDuck(); return }
        markUserIntent()
        userPausedDuringDuck = false
        play()
        if isActive {
            store.setPlaying(true, by: .user, heldPause: false)
        }
    }

    /// 压音展示态：只有"压音前在放"才算被语音压住；压音前本来就停着，
    /// 播放键照常画"播放"，按下去是她真的想恢复，不走保持安静那条路。
    private func syncVoiceDucked() {
        isVoiceDucked = duckDepth > 0 && duckedWasPlaying
    }

    /// 压音期间记下"她要安静"：内存 latch + 落盘 latch 一起写，TTS 结束的    /// 恢复条件（userPausedDuringDuck / userHeldPause / 文件 playing）三道全关上，
    /// 说完必须保持停住；绝不调用 play()。面板、锁屏、耳机都走 userToggle /
    /// userPlay / userPause，所以三处入口都被这一道拦住。
    private func recordSilenceDuringDuck() {
        markUserIntent()
        userPausedDuringDuck = true
        // 她在压音期间按了停/播-保持安静：恢复的条件关上了（userPausedDuringDuck），
        // 不会有人调 play()；名额在这里还——压音专用的暂停故意没还。
        AudioSessionCoordinator.shared.end(.togetherPlayback)
        store.setPlaying(false, by: .user, heldPause: false)
    }

    /// 用户亲手按的暂停（锁屏 pause / 耳机暂停键）。没在放就不写，免得平白把 by 改成 user。
    /// 攥住的暂停落盘：冷启动、语音压音、来电打断都得先过它这一关。
    func userPause() {
        // 压音期间 isPlaying 已经是 false，guard 会把她的暂停直接吞掉，
        // 于是 userPausedDuringDuck 永远记不上——这条分支必须先于 guard。
        if duckDepth > 0, duckedWasPlaying { recordSilenceDuringDuck(); return }
        // 加载窗口（player 装着但还没 ready、isPlaying 还是 false）也认这一下暂停。
        guard isPlaying || player != nil else { return }
        markUserIntent()
        if duckDepth > 0 { userPausedDuringDuck = true }
        pause()
        store.setPlaying(false, by: .user, heldPause: false)
    }

    /// 记下"用户亲手动过"，AI 的命令要拿时间跟它比。
    private func markUserIntent() {
        lastUserIntentAt = Int(Date().timeIntervalSince1970)
    }

    func seek(to seconds: Double) {
        guard let p = player else { return }
        let maxTime = duration > 0 ? min(seconds, duration) : seconds
        let clamped = max(0, maxTime)
        p.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
               toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = clamped
        reportProgress(force: true)
        VoiceNowPlaying.shared.refresh()
    }

    /// 锁屏 / 控制中心切歌。和面板、微控条用同一套队列规则。
    func nextTrack() { skipTrack(+1) }
    func previousTrack() { skipTrack(-1) }

    /// 手动切歌。手里的遥控器这一下是她的，所以 by 记 user、时间也记下来——
    /// AI 在接下来两秒里想顶回去，会被时间戳压住。
    private func skipTrack(_ delta: Int, by actor: TogetherActor = .user, keepPaused: Bool = false) {
        let lib = store.library()
        guard !lib.tracks.isEmpty else { return }

        if actor == .user { markUserIntent() }

        let state = store.load()
        let currentId = track?.id ?? ""
        // [一起听全修 12-20] 暂停时点上下首保持暂停（不自动播起来）。
        let paused = keepPaused || !(isPlaying || state.playback.playing)

        func go(_ t: TogetherTrack) {
            if paused {
                load(t, from: 0, autoplay: false)
                store.play(trackId: t.id, at: 0, by: actor)
                store.setPlaying(false, by: actor, heldPause: false)
            } else {
                _ = start(t, from: 0, by: actor)
            }
        }

        // 上一首的规矩：播了 3 秒以上，先从头重放这首（一起写回状态）；
        // 3 秒之内才真的换上一首。
        if delta < 0, currentTime >= 3, let cur = lib.track(id: currentId) {
            go(cur)
            return
        }

        if let next = pickNext(in: state, lib: lib, delta: delta, currentId: currentId) {
            go(next)
            return
        }

        // 队列里只剩当前这一首有效歌：手动下一首和播完同一条规矩——重放这首。
        let live = liveQueueIds(state, lib)
        if live.count <= 1, let only = lib.track(id: live.first ?? currentId) ?? lib.track(id: currentId) {
            go(only)
            return
        }

        // 上一首走到队列开头：歌不换，从头重放（和音乐 App 一样）。
        if delta < 0, let cur = lib.track(id: currentId) {
            go(cur)
            return
        }

        // 下一首走到队列末尾、又没开全部循环：停下，不绕回第一首。
        // [一起听全修 12-20] 不生成锁，只写停（heldPause 永远 false）。
        if isPlaying {
            pause()
        } else {
            MinisToast.show(TogetherCopy.endOfQueue, systemImage: "exclamationmark.circle")
        }
        store.setPlaying(false, by: actor, heldPause: TogetherPolicy.heldPauseAfterStop())
    }

    /// 队列来源只有一处：`playback.queue` 非空就用它，空才按曲库顺序。
    /// 手动切歌和一首播完共用这一个口子，两边不会各长一套规则。
    private func queueIds(_ state: TogetherState, _ lib: TogetherLibrary) -> [String] {
        state.playback.queue.isEmpty ? lib.tracks.map { $0.id } : state.playback.queue
    }

    /// 队列里真的还在的（跳过已删歌留下的孤儿 ID）。
    private func liveQueueIds(_ state: TogetherState, _ lib: TogetherLibrary) -> [String] {
        queueIds(state, lib).filter { lib.track(id: $0) != nil }
    }

    /// 按队列、按方向找下一首有效歌，跳过已删的孤儿 ID。
    /// 顺序走不绕圈：走到头且没开全部循环就返回 nil（停住），
    /// 队列里除了当前这首没别的有效歌也返回 nil，由调用方决定重放当前这首。
    private func pickNext(in state: TogetherState, lib: TogetherLibrary,
                          delta: Int, currentId: String) -> TogetherTrack? {
        let ids = liveQueueIds(state, lib)
        guard !ids.isEmpty else { return nil }

        if state.playback.shuffle {
            return delta >= 0
                ? shuffleForward(ids, currentId: currentId, lib: lib,
                                 repeatAll: state.playback.repeatAll,
                                 savedOrder: state.playback.shuffleOrder)
                : shuffleBackward(ids, currentId: currentId, lib: lib,
                                  repeatAll: state.playback.repeatAll,
                                  savedOrder: state.playback.shuffleOrder)
        }

        guard let start = ids.firstIndex(of: currentId) else {
            // 当前歌不在队列里（比如队列刚被清过）：往后取第一首，往前取最后一首。
            return delta >= 0 ? lib.track(id: ids[0]) : lib.track(id: ids[ids.count - 1])
        }

        var pos = start + delta
        while pos >= 0, pos < ids.count {
            if let t = lib.track(id: ids[pos]), t.id != currentId { return t }
            pos += delta
        }

        // 只有开了全部循环，走到头才绕回另一头；关着就停在最后一首。
        guard state.playback.repeatAll else { return nil }

        var wrap = delta >= 0 ? 0 : ids.count - 1
        for _ in 0..<ids.count {
            if let t = lib.track(id: ids[wrap]), t.id != currentId { return t }
            wrap += delta
            if wrap < 0 { wrap = ids.count - 1 }
            if wrap >= ids.count { wrap = 0 }
        }
        return nil
    }

    // MARK: 随机播放的固定顺序
    //
    // 随机也得有"上一首"：抽出来就按抽到的顺序记着，往回走是上一首播过的，
    // 往前只在没播过的里面抽，一轮播完再播同一轮，不重洗。
    // 顺序落盘（playback.shuffleOrder）：队列不变就不重洗，App 重开还是同一副牌。

    /// 队列变了、或者当前歌不在计划里，就重排一次。
    /// 先认盘上那副牌：它盖住了整个队列就接着用，盖不住就把旧顺序放前面、
    /// 新歌洗在后面，当前这首永远钉在第一位。
    private func syncShufflePlan(_ ids: [String], currentId: String,
                                 savedOrder: [String] = []) {
        let key = ids.joined(separator: ",")
        if key != shuffleQueueKey {
            shuffleQueueKey = key
            let saved = savedOrder.filter { ids.contains($0) }
            let missing = ids.filter { !saved.contains($0) }.shuffled()
            var plan = saved + missing
            if !currentId.isEmpty {
                plan.removeAll { $0 == currentId }
                plan.insert(currentId, at: 0)
                shuffleCursor = 0
            } else {
                shuffleCursor = -1
            }
            shufflePlan = plan
            persistShufflePlanIfNeeded()
            return
        }
        if shuffleCursor < 0 || shuffleCursor >= shufflePlan.count
            || shufflePlan[shuffleCursor] != currentId,
           let i = shufflePlan.firstIndex(of: currentId) {
            // 她直接点了别的歌：游标跟过去，已经播过的顺序还留着
            shuffleCursor = i
        }
    }

    /// 顺序变了才落盘：每首歌最多写一次，不给进度回写添乱。
    private func persistShufflePlanIfNeeded() {
        guard shufflePlan != lastPersistedShuffleOrder else { return }
        lastPersistedShuffleOrder = shufflePlan
        store.setShuffleOrder(shufflePlan)
    }

    private func shuffleForward(_ ids: [String], currentId: String,
                                lib: TogetherLibrary, repeatAll: Bool,
                                savedOrder: [String] = []) -> TogetherTrack? {
        syncShufflePlan(ids, currentId: currentId, savedOrder: savedOrder)

        if shuffleCursor + 1 < shufflePlan.count {
            shuffleCursor += 1
            return lib.track(id: shufflePlan[shuffleCursor])
        }

        // 这一轮还没播过的，接在后面，不重抽已经播过的
        let unplayed = ids.filter { !shufflePlan.contains($0) }
        if !unplayed.isEmpty {
            shufflePlan.append(contentsOf: unplayed.shuffled())
            persistShufflePlanIfNeeded()
            shuffleCursor += 1
            return lib.track(id: shufflePlan[shuffleCursor])
        }

        guard repeatAll else { return nil }
        // 全部循环：同一副牌再播一轮，不重洗。顺序就是落过盘的那副，
        // 这一轮播完、下一轮还是它——每轮重洗会让她觉得"刚才那首怎么又来了"。
        // 计划没变，落盘那份不用重写。plan[0] 就是当前这首时（计划和游标
        // 脱节的退化情形）不原地重播，交给调用方按"到头"处理。
        shuffleCursor = 0
        guard let id = shufflePlan.first, id != currentId else { return nil }
        return lib.track(id: id)
    }

    private func shuffleBackward(_ ids: [String], currentId: String,
                                 lib: TogetherLibrary, repeatAll: Bool,
                                 savedOrder: [String] = []) -> TogetherTrack? {
        syncShufflePlan(ids, currentId: currentId, savedOrder: savedOrder)

        if shuffleCursor > 0 {
            shuffleCursor -= 1
            let id = shufflePlan[shuffleCursor]
            return id == currentId ? nil : lib.track(id: id)
        }

        guard repeatAll, shufflePlan.count > 1 else { return nil }
        shuffleCursor = shufflePlan.count - 1
        let id = shufflePlan[shuffleCursor]
        return id == currentId ? nil : lib.track(id: id)
    }

    func stop() {
        teardown()
        // 停就还名额：teardown() 本身不碰会话（换歌时它在 load() 开头跑，
        // 那里还了又拿是多余的 deactivate→activate），停的路在这里还。
        AudioSessionCoordinator.shared.end(.togetherPlayback)
        track = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        VoiceNowPlaying.shared.refresh()
    }

    /// App 重开时把上次那首装回来。
    /// 只有 state 记着"在放"、且她没有攥着暂停，才真的响——
    /// 记着暂停就装好不响，别自己冒出来。文件没了就别装，面板会说实话。
    func restoreIfNeeded() {
        guard !isActive else { return }
        let state = store.load()
        // [1127 打回 11] 恢复时查曲库：库里没有这首（文件被删/被清退）就不装，
        // 别把幽灵歌装回播放器。
        guard let t = state.track,
              store.library().track(id: t.id) != nil,
              let url = store.audioURL(for: t),
              FileManager.default.fileExists(atPath: url.path) else { return }
        // [一起听全修 12-20] 冷启动不推导锁：只认 state 里的 playing，
        // 旧文件里残留的 heldPause 不再压人。
        let autoplay = TogetherPolicy.autoplayAfterRestore(playing: state.playback.playing)
        load(t, from: state.playback.position, autoplay: autoplay)
    }

    // MARK: 跟随 AI
    //
    // 我把遥控器递过去之后，她那边得真的换歌——面板关着也要跟。
    // 不轮询进度（进度是本机播出来的事实，反过来写会把播放器拽回去），
    // 只跟三个动作：换歌 / 播停 / 拖动。这三个的 by == "ai" 才动。

    /// 跟随跟 App 同寿命：面板关着也要跟（她在聊天里、AI 推歌要响），
    /// 所以没有"面板关闭时 teardown"这回事；stopFollowing 只留给将来
    /// 需要彻底停掉跟随的调用方。成本：Hub 是全 App 唯一的一只 2 秒
    /// timer，跟随本身不另起 timer、不轮询，闲时只有 Hub 的 tick 在跑。
    func startFollowing() {
        observeVoice()
        guard !didStartFollow else { return }
        didStartFollow = true
        let initial = store.load()
        seenEventId = initial.events.last?.id ?? ""
        // 状态变了才跟：Hub 是唯一的观察点，不再按秒空转。
        hubCancellable = TogetherStateHub.shared.$state
            .dropFirst()
            .sink { [weak self] state in
                Task { @MainActor in self?.followState(state) }
            }
        // 上一轮就悬着的递交：没有状态变化它永远等不到 followState，
        // 先给它上看门狗，超时照样落定。
        if let pending = initial.pendingHandoff, !pending.to.isEmpty {
            scheduleHandoffWatchdog(pending)
        }
    }

    func stopFollowing() {
        cancelHandoffWatchdog()
        hubCancellable?.cancel()
        hubCancellable = nil
        didStartFollow = false
    }

    /// 递交超时看门狗：睡到 deadline，醒来再核一遍"还是同一笔、真的超时了"
    /// 才落定。递给他的超时替他接手；递给她的超时作废——绝不替她接。
    private func scheduleHandoffWatchdog(_ pending: TogetherPendingHandoff) {
        guard watchedHandoffAt != pending.requestedAt else { return }
        handoffWatchdog?.cancel()
        watchedHandoffAt = pending.requestedAt
        let requestedAt = pending.requestedAt
        let to = pending.to
        handoffWatchdog = Task { @MainActor [weak self] in
            let remaining = max(0, requestedAt + Self.handoffTimeoutSeconds - TogetherStore.now())
            try? await Task.sleep(nanoseconds: UInt64(remaining) * 1_000_000_000)
            guard let self, !Task.isCancelled else { return }
            let current = self.store.load()
            guard let still = current.pendingHandoff,
                  still.requestedAt == requestedAt,
                  TogetherStore.now() - requestedAt >= Self.handoffTimeoutSeconds else { return }
            // [1127 打回 7] 双向同规矩：超时都作废，不替任何一方接手。
            if !to.isEmpty { _ = self.store.expireHandoff(requestedAt: requestedAt) }
        }
    }

    private func cancelHandoffWatchdog() {
        handoffWatchdog?.cancel()
        handoffWatchdog = nil
        watchedHandoffAt = nil
    }

    /// Hub 推来的新状态：先落定递交，再逐条回放事件，最后收敛"当前这首"。
    private func followState(_ state: TogetherState) {
        // 递交落定：递给他的等 10 秒，他有时间从 shell 那边接手，
        // 超时 App 替他落定。递给她的绝不自动接手——她没按"接过遥控器"，
        // 遥控器就还在原来那个人手里；她不理，超时这笔递交作废。
        // 没有状态变化时看门狗也会落定（见 scheduleHandoffWatchdog）。
        // 落定后不 return：这一轮的事件回放照常走，递交事件本身也要在
        // 回放里把控制权翻过去，跳过回放会丢掉同一轮里别的命令。
        if let pending = state.pendingHandoff, !pending.to.isEmpty {
            scheduleHandoffWatchdog(pending)
            if TogetherStore.now() - pending.requestedAt >= Self.handoffTimeoutSeconds {
                // [1127 打回 7] 双向同规矩：超时一律作废；控制权只在对方
                // 显式接手（acceptHandoff / claimControl）时才翻。
                _ = store.expireHandoff(requestedAt: pending.requestedAt)
            }
        } else {
            cancelHandoffWatchdog()
        }

        // [一起听全修 12-20] 不再从盘面推导锁：暂停只是状态。

        if let last = state.events.last, last.id != seenEventId {
            // AI 连着推几条（换歌、拖动、暂停）时，只吃最后一条会把
            // 中间那次拖动吞掉。从上次吃到的那条往后按顺序逐条应用，
            // 游标每条都挪——被护栏压住的先上报再挪，绝不先挪后判。
            let pending: [TogetherEvent]
            if let i = state.events.firstIndex(where: { $0.id == seenEventId }) {
                pending = Array(state.events[(i + 1)...])
            } else {
                // 游标那条被事件上限挤掉了：只补最近一条，不把历史整串重放。
                pending = [last]
            }

            // 用户刚亲手动过（按暂停 / 切歌）：这一刻起两秒内到的 AI 命令一律压住。
            // 她暂停期间 AI 推的歌也压住，等她恢复再说。
            let userBusyUntil = lastUserIntentAt + TogetherPlayer.aiQuietSeconds

            for ev in pending {
                // 游标每条都挪——但被护栏压住的要先上报再挪：
                // 绝不能在护栏前面就把 id 记掉（以前这里先记 id 再判，
                // 被压住的命令就静默消失了，AI 那边永远不知道）。
                // 递遥控器本身就是一条事件：谁接手本机就归谁，不单独触发播停。
                // 递过来的人当场拿到控制权，那一条之后的命令按新控制权判。
                // 但递交已经在 pending 里走流程时，旧的 handoff 事件不许再翻一次盘。
                if ev.type == "handoff" {
                    // 递交事件只挪游标：控制权在对方显式接手时才翻，
                    // 归属也不再拦执行（[1127 打回 7]）。
                    seenEventId = ev.id
                    continue
                }
                // 上报过的压住记录：只挪游标，不执行、不再上报。
                if ev.type == "suppressed" {
                    seenEventId = ev.id
                    continue
                }
                // [一起听全修 12-20] 遥控器归属只管显示，不拦执行：只认
                // 「这条是不是 AI 的命令」，不再看 controller 在谁手里。
                // 她自己的命令（by == user）不归这里管，游标照挪。
                switch TogetherPolicy.decideRemoteEvent(
                    eventBy: ev.by,
                    controller: state.playback.by,
                    intentAt: lastUserIntentAt,
                    eventTs: ev.ts,
                    userBusyUntil: userBusyUntil) {
                case .skip:
                    seenEventId = ev.id
                    continue
                case .suppress(let reason):
                    // 压住的先记游标、再上报：上报写盘会触发新一轮回放，
                    // 游标没先挪，那条命令会在下一轮里被重复上报。
                    seenEventId = ev.id
                    store.reportSuppressed(original: ev, reason: reason)
                    continue
                case .execute:
                    break
                }

                seenEventId = ev.id
                applyRemote(ev, state: state)
            }
        }

        // 收敛"当前这首"：shell 直接写了 state.track、没走事件流时，
        // 面板不能还停在另一首歌上。只在她没攥着暂停、最近两秒没亲手动过时跟过去，
        // 刚点的歌、刚拖的进度绝不被顶回去。
        if let shared = state.track, shared.id != track?.id,
           store.library().track(id: shared.id) != nil {
            let recentUser = TogetherStore.now() - lastUserIntentAt <= TogetherPlayer.aiQuietSeconds
            if !recentUser {
                load(shared, from: state.playback.position,
                     autoplay: TogetherPolicy.autoplayAfterRestore(playing: state.playback.playing))
            }
        }
    }

    /// AI 遥控器的四种动作，按事件自己带的信息落地。
    /// 落地之后再跟文件对一遍：shell 那边只记了事件、没写 state 时，
    /// 这里把 state 补齐（队列原样保留，绝不清），不然面板和锁屏还停在旧歌上。
    private func applyRemote(_ ev: TogetherEvent, state: TogetherState) {
        switch ev.type {
        case "play", "radio":
            // 逐条回放时不能拿 state.track 当目标——那是最后一条事件的歌，
            // 中间那次换歌会被顶掉。事件里带了 id 就按 id 取。
            let target: TogetherTrack?
            if let tid = ev.detail?.trackId, !tid.isEmpty {
                target = store.library().track(id: tid)
            } else {
                target = state.track
            }
            guard let t = target else { return }
            let pos = ev.detail?.position ?? state.playback.position
            if track?.id != t.id {
                load(t, from: pos)
            } else if abs(currentTime - pos) > 2 {
                seek(to: pos)
            }
            if !isPlaying { play() }
            if isActive, track?.id == t.id {
                let fresh = store.load()
                if fresh.track?.id != t.id || !fresh.playback.playing {
                    store.play(trackId: t.id, at: pos, by: .ai, queue: fresh.playback.queue)
                } else if abs(fresh.playback.position - pos) > 1.5 {
                    store.seek(to: pos, by: .ai)
                }
            }

        case "pause":
            if isPlaying { pause() }
            else if duckDepth > 0 {
                // 压音期间 isPlaying 已经是 false，上面那行跳过；但 AI 这
                // 一下 pause 会把落盘的 playing 写成 false，TTS 结束的恢复
                // 条件就关上了——没人再调 play()，名额要在这里还。
                // 不能只裸还名额：isPlaying 未认上的窗口里（load 后、
                // KVO ready 到达前），若有 pause 事件走到这里，裸 end()
                // 会摘掉还在响的播放器的名额，顶着"在放"静默播。走
                // pause()：真压音停着的老歌，player?.pause() 是空操作，
                // 和原来一样；有歌在响时，播放器也停了，播放器和名额
                // 不再脱节。
                pause()
            }
            if store.load().playback.playing {
                store.setPlaying(false, by: .ai)
            }

        case "resume":
            if !isPlaying { play() }
            if isActive, !store.load().playback.playing {
                store.setPlaying(true, by: .ai)
            }

        case "seek":
            if let pos = ev.detail?.position, abs(currentTime - pos) > 1.5 {
                seek(to: pos)
                store.seek(to: pos, by: .ai)
            }

        default:
            break
        }
    }

    // MARK: 内部

    private func addPeriodicObserver() {
        guard let p = player else { return }
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                let seconds = time.seconds
                guard !seconds.isNaN else { return }
                self.currentTime = seconds
                if let d = p.currentItem?.duration.seconds, !d.isNaN, d > 0 {
                    self.duration = d
                }
                // 每跨过一整秒才往盘上写一次：面板要的是"歌还在放、进度还在"，
                // 不是每秒一条。
                if abs(seconds - self.lastReportedSecond) >= 3 {
                    self.lastReportedSecond = seconds
                    self.reportProgress()
                }
            }
        }
    }

    // MARK: 语音让路 + 打断
    //
    // 语音播报、语音/视频附件和音乐抢同一个 AVAudioSession：不处理就是语音一响音乐乱跳，
    // 说完了也回不来。规矩是——语音开始我暂停，语音结束我接着放，
    // 只在我本来是"在放"的时候才恢复，她手动停的不要自己响。
    // 压音按层数记：两次开始通知嵌套时，第一次结束不许提前恢复。
    // 朗读和附件共用一个计数：附件抢掉朗读时，朗读的结束嵌在附件的
    // 压音里（2→1），音乐不会在附件还响着的时候回来。
    // 来电/Siri 打断和耳机拔掉走同一套"停下并记住"：打断结束且系统说
    // 应该恢复、她又没攥着暂停，才接着放；耳机插回去从不自动恢复。

    /// state.json 里现在记的持有人。打断写盘时用它，不许把遥控器顺手改成别人。
    private func preservedActor() -> TogetherActor {
        TogetherActor(rawValue: store.load().playback.by ?? "") ?? .user
    }

    /// 语音压音的开始（朗读和附件共用）：层数 +1；只有 0→1 那一下才
    /// 记下压音前是不是在放、把音乐暂停住（pauseForDuck 只停播放器，
    /// 不还 togetherPlayback 名额——恢复的 play() 再拿）。
    private func duckForVoiceStart() {
        duckDepth += 1
        guard duckDepth == 1 else { return }
        duckedWasPlaying = isPlaying
        userPausedDuringDuck = false
        syncVoiceDucked()
        if isPlaying { pauseForDuck() }
    }

    /// 语音压音的结束（朗读和附件共用）：层数 −1；只有 1→0 那一下才
    /// 考虑恢复——压音前在放、压音期间她没按停、没攥着暂停、落盘还
    /// 写着在放，四道全过才接着放。
    private func duckForVoiceEnd() {
        guard duckDepth > 0 else { return }
        duckDepth -= 1
        guard duckDepth == 0 else { return }
        let shouldResume = TogetherPolicy.shouldResumeAfterDuck(
            duckedWasPlaying: duckedWasPlaying,
            userPausedDuringDuck: userPausedDuringDuck,
            statePlaying: store.load().playback.playing)
        duckedWasPlaying = false
        userPausedDuringDuck = false
        syncVoiceDucked()
        if shouldResume { play() }
    }

    private func observeVoice() {
        guard voiceObservers.isEmpty else { return }
        let center = NotificationCenter.default
        voiceObservers.append(center.addObserver(
            forName: AudioSessionCoordinator.replyTTSStartedNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.duckForVoiceStart()
            }
        })
        voiceObservers.append(center.addObserver(
            forName: AudioSessionCoordinator.replyTTSEndedNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.duckForVoiceEnd()
            }
        })
        // [media-duck] 语音/视频附件跟朗读走同一套压音：开始压住音乐，
        // 停了再恢复。共用 duckDepth，所以附件抢掉朗读时，朗读的结束
        // 嵌在附件的压音里（2→1），音乐不会在附件还响着的时候回来。
        voiceObservers.append(center.addObserver(
            forName: AudioSessionCoordinator.mediaAttachmentStartedNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.duckForVoiceStart()
            }
        })
        voiceObservers.append(center.addObserver(
            forName: AudioSessionCoordinator.mediaAttachmentEndedNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.duckForVoiceEnd()
            }
        })
        // [一起听全修 12-20] 录音（听写）时也压音乐：听写走另一个管理器、
        // 不发 TTS 通知。这里跟它的 state：进 .recording 压一层，退出就还这一层。
        speechCancellable = SpeechRecognitionManager.shared.$state
            .removeDuplicates()
            .sink { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    let recording = (state == .recording)
                    if recording, !self.speechDuckActive {
                        self.speechDuckActive = true
                        self.duckForVoiceStart()
                    } else if !recording, self.speechDuckActive {
                        self.speechDuckActive = false
                        self.duckForVoiceEnd()
                    }
                }
            }
        voiceObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                switch type {
                case .began:
                    // [1127 打回 3] 压音期间 isPlaying 已经是 false，但歌确实
                    // 准备续播：按 duckedWasPlaying 认这次打断，真停、真还名额、
                    // 真落盘，别等通话结束又自己响起来。
                    let wasAudible = self.isPlaying || (self.duckDepth > 0 && self.duckedWasPlaying)
                    self.interruptedWhilePlaying = wasAudible
                    if wasAudible {
                        self.duckedWasPlaying = false
                        self.pause()
                        self.store.setPlaying(false, by: self.preservedActor(),
                                              heldPause: TogetherPolicy.heldPauseAfterStop())
                    }
                case .ended:
                    let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
                        .map { AVAudioSession.InterruptionOptions(rawValue: $0) } ?? []
                    let wasPlaying = self.interruptedWhilePlaying
                    self.interruptedWhilePlaying = false
                    if wasPlaying, options.contains(.shouldResume) {
                        self.play()
                        self.store.setPlaying(true, by: self.preservedActor(), heldPause: false)
                    } else if wasPlaying {
                        self.store.setPlaying(false, by: self.preservedActor(), heldPause: TogetherPolicy.heldPauseAfterStop())
                    }
                @unknown default:
                    break
                }
            }
        })
        voiceObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
                // 耳机拔掉：停下并落盘。插回去不自动恢复，等她自己按。
                // [1127 打回 3] 压音期间也认（duckedWasPlaying），并且清掉
                // 续播意图，不然语音一结束歌又出来。
                if reason == .oldDeviceUnavailable,
                   self.isPlaying || (self.duckDepth > 0 && self.duckedWasPlaying) {
                    self.duckedWasPlaying = false
                    self.pause()
                    self.store.setPlaying(false, by: self.preservedActor(),
                                          heldPause: TogetherPolicy.heldPauseAfterStop())
                }
            }
        })
    }

    private func addEndObserver() {
        guard let item = player?.currentItem else { return }
        endToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleTrackEnd()
            }
        }
        // 播不出来的文件（损坏/格式不支持）：别静默卡住。停在原地、落盘、说一声。
        failToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let failed = note.object as? AVPlayerItem,
                      failed === self.player?.currentItem else { return }
                self.handleUnplayableItem()
            }
        }
    }

    /// 验"真出声"：item 只有到 .readyToPlay 才算能放。坏文件/无声轨走
    /// .failed、或一直卡 .unknown——两种都按播不出来处理。
    /// 观察跟某一首 item 绑，换歌时在 teardown() 里作废，不会打到下一首。
    private func addStatusObserver(for item: AVPlayerItem, autoplay: Bool) {
        // [.initial]：注册时若已是终态（比如秒失败），立刻就能处理，
        // 不用等第二次变化。KVO 回调不保证在主线程，用 Task 跳回主 actor——
        // 这里不许用 MainActor.assumeIsolated，线程不对会直接崩。
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      observed === self.player?.currentItem,
                      !self.statusFailed else { return }
                switch observed.status {
                case .readyToPlay:
                    // 好文件到这一步才算真能放：认"在放"，锁屏也跟着刷新。
                    // 没点播放装回来的那首（autoplay 为 false）不认，
                    // 等她自己按播放时 play() 再认。
                    // [P2-1] 压音期间起的歌不认"在放"：压住，等语音结束
                    // 再续。load() 里 p.play() 后那一下是同一道闸——
                    // KVO 到达前播放器已经先响起来过，只拦一边不够；
                    // 两边都不认"在放"，confirmPlaying 才不会对着一首
                    // 静默的歌报 playing（P2-B 的谎话）。
                    if TogetherPolicy.shouldMarkPlayingOnReady(
                        autoplay: autoplay,
                        pendingPause: self.pendingPause,
                        duckDepth: self.duckDepth) {
                        self.isPlaying = true
                        VoiceNowPlaying.shared.refresh()
                    } else if autoplay {
                        if self.pendingPause {
                            // 加载窗口里她按了暂停：ready 先判，压住，不认在放。
                            self.player?.pause()
                            AudioSessionCoordinator.shared.end(.togetherPlayback)
                            self.isPlaying = false
                            VoiceNowPlaying.shared.refresh()
                        } else if self.duckDepth > 0 {
                            self.duckedWasPlaying = true
                            self.pauseForDuck()
                        }
                    }
                    self.unknownWatchdog?.cancel()
                    self.unknownWatchdog = nil
                case .failed:
                    // 没人要点它响（没 autoplay、也没在放），就不报——
                    // 比如冷启动装回上一首暂停的歌，文件坏了也不该一开 App 就弹错。
                    guard autoplay || self.isPlaying else { return }
                    self.handleUnplayableItem()
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }
        // .unknown 超过有界等待（10 秒）仍没就绪：按播不出来处理。
        // 只盯当前这一首，换歌/清理时在 teardown() 里取消，不会打到下一首。
        // autoplay 为 false 时不盯——没人要点它响，没有"假装在放"要纠。
        guard autoplay else { return }
        unknownWatchdog = Task { [weak self, weak item] in
            try? await Task.sleep(nanoseconds: 10 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            guard let self,
                  let item,
                  item === self.player?.currentItem,
                  !self.statusFailed,
                  item.status == .unknown else { return }
            self.handleUnplayableItem()
        }
    }

    /// 播不出来的统一处理：停在原地、落盘、说一声。
    /// AVPlayerItemFailedToPlayToEndTime 通知和 item.status 的 .failed /
    /// .unknown 超时都走这里，不另造第二种失败样子。幂等：同一首最多 toast 一次。
    private func handleUnplayableItem() {
        guard !statusFailed else { return }
        statusFailed = true
        unknownWatchdog?.cancel()
        unknownWatchdog = nil
        isPlaying = false
        // 坏文件永远不会响：名额到此为止，不能让死播放器继续占着会话。
        AudioSessionCoordinator.shared.end(.togetherPlayback)
        store.setPlaying(false, by: preservedActor(), heldPause: TogetherPolicy.heldPauseAfterStop())
        reportProgress(force: true)
        // [一起听全修 12-20] 卸掉播放器：留一个坏 item 在，锁屏/控制中心
        // 还会挂着这首歌，按播放也永远不会响。
        teardown()
        VoiceNowPlaying.shared.refresh()
        MinisToast.show(TogetherCopy.unplayableTrack,
                        systemImage: "exclamationmark.triangle.fill")
    }

    /// 一首放完：单曲循环就重放；否则按队列接下一首（全部循环才绕回开头）。
    /// 自动接歌不抢遥控器：原来是 AI 在放，接完还是 AI；原来是用户在放，还是用户。
    private func handleTrackEnd() {
        let state = store.load()
        // 保留原控制权，不许硬写成 user。
        let actor = TogetherActor(rawValue: state.playback.by ?? "") ?? .user

        if state.playback.repeatOne {
            seek(to: 0)
            play()
            store.reportProgress(position: 0)
            return
        }

        let lib = store.library()
        let currentId = track?.id ?? ""
        let live = liveQueueIds(state, lib)

        // 播完走哪首和手动点下一首是同一套规则，两边不会各长一套。
        if let next = pickNext(in: state, lib: lib, delta: 1, currentId: currentId) {
            start(next, from: 0, by: actor)
            return
        }

        // [一起听全修 12-20] 队列里只剩一首：播完就停（单曲循环在上面已经处理，
        // 全部循环把这一首当一轮再放）。不再无脑重放。
        if live.count <= 1 {
            if state.playback.repeatAll, let cur = lib.track(id: currentId) {
                start(cur, from: 0, by: actor)
                return
            }
            pause()
            currentTime = duration
            store.setPlaying(false, by: actor, heldPause: TogetherPolicy.heldPauseAfterStop())
            reportProgress(force: true)
            VoiceNowPlaying.shared.refresh()
            return
        }

        // 队列到头、没开全部循环：停在这儿，不自己绕回第一首。
        // [一起听全修 12-20] 不生成锁，只写停。
        pause()
        currentTime = duration
        store.setPlaying(false, by: actor, heldPause: TogetherPolicy.heldPauseAfterStop())
        reportProgress(force: true)
        VoiceNowPlaying.shared.refresh()
    }

    private func reportProgress(force: Bool = false) {
        // 面板关着、App 在后台的时候也要把进度落盘，冷启动才能接着放
        guard force || lastReportedSecond >= 0 else { return }
        store.reportProgress(position: currentTime)
    }

    private func teardown() {
        // 换歌不能把语音让路的监听一起摘掉：这两个通知只认"播放器还在不在放"，
        // 和具体某一首歌无关。以前每 load 一次就清空，第一首之后监听就永久没了，
        // 语音一响音乐不暂停、说完也不续播。观察者跟 App 同寿命,由 startFollowing()
        // 幂等装一次(observeVoice 里有 isEmpty 守卫),不再随换歌清理。
        // 播完/播坏的监听是跟某一首 item 绑的，换歌必须摘，不然旧 item 的通知
        // 会打到新歌上。
        if let token = endToken {
            NotificationCenter.default.removeObserver(token)
            endToken = nil
        }
        if let token = failToken {
            NotificationCenter.default.removeObserver(token)
            failToken = nil
        }
        // 状态观察和 .unknown 看门狗也是跟某一首 item 绑的，换歌必须作废，
        // 不然旧 item 的状态变化会打到新歌上；失败标记也随新歌清掉。
        statusObservation?.invalidate()
        statusObservation = nil
        unknownWatchdog?.cancel()
        unknownWatchdog = nil
        statusFailed = false
        if let observer = timeObserver {
            player?.removeTimeObserver(observer)
            timeObserver = nil
        }
        player?.pause()
        player = nil
        if didSuspendSilentAudio {
            BackgroundKeepAliveManager.shared.resumeSilentAudioForMedia()
            didSuspendSilentAudio = false
        }
    }
}

// MARK: - 锁屏用的标题

extension TogetherPlayer {
    var nowPlayingTitle: String {
        let t = track?.title ?? ""
        return t.isEmpty ? TogetherCopy.title : t
    }

    var nowPlayingArtist: String {
        let a = track?.artist ?? ""
        return a.isEmpty ? TogetherCopy.title : a
    }
}