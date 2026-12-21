//
//  TogetherPolicy.swift
//  MinisApp
//
//  一起听 · 可单测的判定（纯逻辑，不碰 UIKit / SwiftUI / 全局状态）。
//
//  [一起听全修 12-20] 这里的每条都是这次定下的规矩，播放器和 CI 的
//  standalone 断言读同一份：
//    · AI 平等权：暂停只是状态，不是权限收回；AI 显式 play/resume
//      与她按播放同效，只保留 2 秒防抢窗。
//    · 遥控器归属只管显示，不拦执行；被压住的命令必须回报，不静默。
//    · 播完到头 / 队尾 / 来电打断 / 冷启动，都不生成锁，只写停。
//    · 加载窗口里按了暂停要记住，ready 时先判。
//    · 歌先进库、词后到，补登记到 lyrics/<id>.lrc。
//

import Foundation

enum TogetherPolicy {

    /// AI 命令的防抢窗：她亲手动作之后多少秒内，AI 的命令不抢。
    static let aiQuietSeconds = 2

    // MARK: AI 平等权

    /// AI 的显式命令（play / resume / pause / next / prev / seek / mode…）
    /// 现在能不能执行。只看两秒防抢窗——暂停只是状态，不是权限收回，
    /// 旧 state.json 里的 heldPause 不再拦任何人。
    static func shouldExecuteAICommand(secondsSinceUserIntent: Int,
                                       quietSeconds: Int = aiQuietSeconds) -> Bool {
        secondsSinceUserIntent > quietSeconds
    }

    /// 跟随回放里，这一条事件归不归 AI 执行。
    /// 遥控器在谁手里只决定界面怎么显示，不拦执行——她的规矩：
    /// 「拆遥控器归属门对执行的拦截（只管显示）」。
    static func shouldExecute(eventBy: String) -> Bool {
        eventBy == "ai"
    }

    /// 被防抢窗压住的 AI 命令：要回报 AI，不许静默。
    static func suppressedReason(secondsSinceUserIntent: Int,
                                 quietSeconds: Int = aiQuietSeconds) -> String? {
        shouldExecuteAICommand(secondsSinceUserIntent: secondsSinceUserIntent,
                               quietSeconds: quietSeconds) ? nil : "quiet-window"
    }

    /// 跟随回放里一条事件该怎么处理。`controller` 是遥控器显示归属——
    /// [1127 打回 7] 它只影响界面，不改变这个判定；参数留着是为了让
    /// 测试能证明「遥控器在她手里，AI 照执行」。
    enum RemoteEventDecision: Equatable {
        case execute
        case skip
        case suppress(String)
    }

    static func decideRemoteEvent(eventBy: String,
                                  controller: String?,
                                  intentAt: Int,
                                  eventTs: Int,
                                  userBusyUntil: Int) -> RemoteEventDecision {
        _ = controller
        guard eventBy == "ai" else { return .skip }
        if eventTs < intentAt { return .suppress("stale") }
        if eventTs < userBusyUntil { return .suppress("quiet-window") }
        return .execute
    }

    // MARK: 播放确认（confirmPlaying 的判定，纯函数）

    /// 这一次「已放上」确认成立吗？
    /// [1127 打回 13] 以前这里断言不到：确认逻辑写死在异步循环里。
    /// 现在确认与「被抢」都走这两个纯函数，CI 能直接测到竞态形状：
    /// 同一首歌被重载（当前 item 换过）但盘面写着在放、本机也在响，
    /// 也算确认成功，不再误报 superseded。
    static func isPlayConfirmed(trackId: String,
                                currentTrackId: String?,
                                stateTrackId: String?,
                                statePlaying: Bool,
                                isPlaying: Bool,
                                rate: Double) -> Bool {
        currentTrackId == trackId
            && stateTrackId == trackId
            && statePlaying
            && (isPlaying || rate > 0)
    }

    /// 盘面已经被别的歌占了：这才是 superseded。
    static func isSuperseded(trackId: String,
                             stateTrackId: String?,
                             statePlaying: Bool) -> Bool {
        guard let st = stateTrackId else { return false }
        return st != trackId && statePlaying
    }

    // MARK: 不生成锁

    /// 落盘的 heldPause 现在永远是 false：播完到头、队尾、来电打断、
    /// 冷启动都不再攥锁，只写停。
    static func heldPauseAfterStop() -> Bool { false }

    /// 冷启动 / 打断结束要不要自动恢复播放。
    /// 只认 state 里的 playing（她/他最后是「在放」就接着放）；
    /// 旧文件里残留的 heldPause 一律忽略，不拿它压人。
    static func autoplayAfterRestore(playing: Bool) -> Bool {
        playing
    }

    /// 语音压音结束要不要接着放：压音前在放、压音期间她没按停、落盘还写着在放。
    static func shouldResumeAfterDuck(duckedWasPlaying: Bool,
                                      userPausedDuringDuck: Bool,
                                      statePlaying: Bool) -> Bool {
        duckedWasPlaying && !userPausedDuringDuck && statePlaying
    }

    // MARK: 加载窗口

    /// item 到 .readyToPlay 时要不要把「在放」认上。
    /// 加载窗口里按了暂停（pendingPause）就不认，还要把播放器压回去。
    static func shouldMarkPlayingOnReady(autoplay: Bool,
                                         pendingPause: Bool,
                                         duckDepth: Int) -> Bool {
        autoplay && !pendingPause && duckDepth == 0
    }

    // MARK: 歌词登记

    /// 一首歌的 lyrics 字段该怎么补：已登记就不动；否则旁挂同名 .lrc 优先，
    /// 其次 lyrics/<id>.lrc 已经在了也认。返回要写进 track.lyrics 的相对路径。
    static func lyricRegistration(existing: String?,
                                  sidecarCopied: Bool,
                                  idFileExists: Bool,
                                  trackId: String) -> String? {
        if let e = existing, !e.isEmpty { return nil }
        if sidecarCopied || idFileExists { return "lyrics/\(trackId).lrc" }
        return nil
    }

    // MARK: 无时间轴歌词

    /// 歌词有没有东西可显示（有时间轴或纯文本都算，不许谎报没歌词）。
    static func hasDisplayableLyrics(_ lyrics: TogetherLyrics?) -> Bool {
        guard let l = lyrics else { return false }
        return l.hasAnyLines
    }

    /// 胶囊 / 卡片的那一行副标题：
    /// 有时间轴就取当前句；没时间轴取第一句；都没有返回 nil（调用方退回歌名/歌手）。
    static func lyricLineForDisplay(lyrics: TogetherLyrics?, position: Double) -> String? {
        guard let l = lyrics, l.hasAnyLines else { return nil }
        if l.timed {
            let line = l.line(at: position)?.text ?? ""
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            // 前奏 / 间奏 / 空行：不显示「没有歌词」，退回歌名占位由调用方处理；
            // 这里返回 nil 让调用方走歌名。
            return nil
        }
        return l.firstTextLine
    }
}
