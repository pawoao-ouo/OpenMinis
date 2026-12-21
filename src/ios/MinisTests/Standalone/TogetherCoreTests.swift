import Foundation

// MARK: - 一起听：六条必测（CI 里真跑）
//
// 编译：swiftc -O -o /tmp/together-tests \
//         ../../Agent/Together/TogetherPolicy.swift \
//         ../../Agent/Together/TogetherLyricsCore.swift \
//         TogetherCoreTests.swift
//
// 覆盖（对应 2026-12-20 任务单）：
//   1. 歌后到词补登记：已入库、lyrics 空，旁挂/lyrics/<id>.lrc 到位后能挂上。
//   2. 暂停后 AI 放：暂停不再拦 AI，只留 2 秒防抢窗；窗口外放行。
//   3. 遥控器在她手里 AI 暂停：归属只管显示，不拦执行。
//   4. 加载中暂停：pendingPause 让 ready 不认「在放」。
//   5. 打断重开不锁：落盘永不写 heldPause，冷启动只认 playing。
//   6. 无时间轴词显示：纯文本 LRC 保留行、timed=false、胶囊取第一句；
//      有轴但当前在空档时返回 nil（调用方退回歌名，不谎报「没歌词」）。

@main
struct TogetherCoreTests {

    nonisolated(unsafe) static var failures = 0

    static func check(_ name: String, _ cond: Bool) {
        if cond { print("  OK \(name)") }
        else { print("  FAIL \(name)"); failures += 1 }
    }

    static func checkEq<T: Equatable>(_ name: String, _ a: T, _ b: T) {
        if a == b { print("  OK \(name)") }
        else { print("  FAIL \(name) — expected \(b), got \(a)"); failures += 1 }
    }

    static func main() {
        print("[1] 歌后到词：补登记")
        checkEq("旁挂 .lrc 到位 → 登记 lyrics/<id>.lrc",
                TogetherPolicy.lyricRegistration(existing: nil, sidecarCopied: true,
                                                idFileExists: false, trackId: "t_abc"),
                "lyrics/t_abc.lrc")
        checkEq("lyrics/<id>.lrc 已在 → 登记",
                TogetherPolicy.lyricRegistration(existing: nil, sidecarCopied: false,
                                                idFileExists: true, trackId: "t_abc"),
                "lyrics/t_abc.lrc")
        checkEq("已登记就不动",
                TogetherPolicy.lyricRegistration(existing: "lyrics/t_abc.lrc", sidecarCopied: true,
                                                idFileExists: true, trackId: "t_abc"), nil)
        checkEq("都没词 → 不登记",
                TogetherPolicy.lyricRegistration(existing: nil, sidecarCopied: false,
                                                idFileExists: false, trackId: "t_abc"), nil)
        checkEq("空字符串算没登记",
                TogetherPolicy.lyricRegistration(existing: "", sidecarCopied: true,
                                                idFileExists: false, trackId: "t_x"),
                "lyrics/t_x.lrc")

        print("\n[2] 暂停后 AI 放：暂停不是锁")
        check("2 秒防抢窗外，AI 显式 play 放行",
              TogetherPolicy.shouldExecuteAICommand(secondsSinceUserIntent: 3))
        check("她刚按过（1 秒内），这一次不抢",
              !TogetherPolicy.shouldExecuteAICommand(secondsSinceUserIntent: 1))
        checkEq("被窗口压住要回报 quiet-window",
                TogetherPolicy.suppressedReason(secondsSinceUserIntent: 1), "quiet-window")
        checkEq("窗口外没有压制理由",
                TogetherPolicy.suppressedReason(secondsSinceUserIntent: 9), nil)
        check("暂停不再拦人（拆永久锁）：3 秒后 resume 有效",
              TogetherPolicy.shouldExecuteAICommand(secondsSinceUserIntent: 3))
        checkEq("旧 heldPause 落盘一律 false", TogetherPolicy.heldPauseAfterStop(), false)

        // [1127 打回 13] 真扫描路径：TogetherStore.reconcile 用的就是这个函数，
        // 这里补一条「她真机上那种」的组合：老条目 lyrics 空、旁挂 .lrc 后到。
        checkEq("真扫描：老条目 + 旁挂后到 → 补登记",
                TogetherPolicy.lyricRegistration(existing: nil, sidecarCopied: true,
                                                idFileExists: false, trackId: "t_old"),
                "lyrics/t_old.lrc")
        checkEq("真扫描：已经登记的不会被改写",
                TogetherPolicy.lyricRegistration(existing: "lyrics/t_old.lrc", sidecarCopied: true,
                                                idFileExists: true, trackId: "t_old"), nil)

        print("\n[2b] 播放确认：别把已经放上的歌报成被抢")
        check("盘面写着在放 + 本机在响 + 同一首 → 确认",
              TogetherPolicy.isPlayConfirmed(trackId: "t1", currentTrackId: "t1",
                                             stateTrackId: "t1", statePlaying: true,
                                             isPlaying: true, rate: 1))
        check("item 刚重载（isPlaying=false 但 rate>0）也算确认",
              TogetherPolicy.isPlayConfirmed(trackId: "t1", currentTrackId: "t1",
                                             stateTrackId: "t1", statePlaying: true,
                                             isPlaying: false, rate: 1))
        check("盘面已经被别的歌占了 → 才是 superseded",
              TogetherPolicy.isSuperseded(trackId: "t1", stateTrackId: "t2", statePlaying: true))
        check("盘面就是这首 → 不是 superseded",
              !TogetherPolicy.isSuperseded(trackId: "t1", stateTrackId: "t1", statePlaying: true))
        check("盘面停着 → 不是 superseded",
              !TogetherPolicy.isSuperseded(trackId: "t1", stateTrackId: "t2", statePlaying: false))

        print("\n[3] 遥控器在她手里，AI 仍然能暂停")
        check("AI 事件照执行（归属只管显示）", TogetherPolicy.shouldExecute(eventBy: "ai"))
        check("她的命令不算 AI 命令", !TogetherPolicy.shouldExecute(eventBy: "user"))
        check("AI 暂停只过 2 秒窗",
              TogetherPolicy.shouldExecuteAICommand(secondsSinceUserIntent: 5))
        // [1127 打回 13] 遥控器在她手里，跟随回放照执行 AI 事件（真门口径）
        checkEq("遥控器在她手里，AI pause 照执行",
                TogetherPolicy.decideRemoteEvent(eventBy: "ai", controller: "user",
                                                 intentAt: 0, eventTs: 100, userBusyUntil: 0),
                .execute)
        checkEq("她刚动过 1 秒内，AI 命令被 quiet-window 压住并回报",
                TogetherPolicy.decideRemoteEvent(eventBy: "ai", controller: "user",
                                                 intentAt: 50, eventTs: 51, userBusyUntil: 52),
                .suppress("quiet-window"))
        checkEq("比她最后一次手动还旧 → stale",
                TogetherPolicy.decideRemoteEvent(eventBy: "ai", controller: "user",
                                                 intentAt: 50, eventTs: 40, userBusyUntil: 52),
                .suppress("stale"))
        checkEq("她自己的事件不重放",
                TogetherPolicy.decideRemoteEvent(eventBy: "user", controller: "user",
                                                 intentAt: 0, eventTs: 100, userBusyUntil: 0),
                .skip)

        print("\n[4] 加载窗口里暂停")
        check("ready 时不认在放（pendingPause）",
              !TogetherPolicy.shouldMarkPlayingOnReady(autoplay: true, pendingPause: true, duckDepth: 0))
        check("正常加载到 ready 认在放",
              TogetherPolicy.shouldMarkPlayingOnReady(autoplay: true, pendingPause: false, duckDepth: 0))
        check("压音期间不认在放",
              !TogetherPolicy.shouldMarkPlayingOnReady(autoplay: true, pendingPause: false, duckDepth: 1))

        print("\n[5] 打断/到头/冷启动都不锁")
        check("打断结束：state 写着在放就接着放",
              TogetherPolicy.autoplayAfterRestore(playing: true))
        check("冷启动：写着停在就停", !TogetherPolicy.autoplayAfterRestore(playing: false))
        check("压音结束：她在压音里按停过就别自动响",
              !TogetherPolicy.shouldResumeAfterDuck(duckedWasPlaying: true,
                                                    userPausedDuringDuck: true,
                                                    statePlaying: true))
        check("压音结束：没按停就续上",
              TogetherPolicy.shouldResumeAfterDuck(duckedWasPlaying: true,
                                                   userPausedDuringDuck: false,
                                                   statePlaying: true))

        print("\n[6] 无时间轴歌词照常显示")
        let plain = """
        第一行
        第二行

        第四行
        """
        let lyric = TogetherLyrics.parseLRC(plain, trackId: "t1")
        check("纯文本词保留行", lyric.displayableLines.count == 3)
        check("纯文本不算带时间轴", lyric.timed == false)
        checkEq("胶囊显示第一句", lyric.displayLine(at: 30), "第一行")
        checkEq("没有下一句就 nil", lyric.nextLine(at: 30), nil)
        check("hasAnyLines 为真（不谎报没歌词）", lyric.hasAnyLines)

        let lrc = """
        [ti:test]
        [offset: 500]
        [00:05.00]第一句
        [00:10.00]<00:10.00>第二句<00:11.00>
        [00:20.00]
        """
        let timed = TogetherLyrics.parseLRC(lrc, trackId: "t2")
        check("带时间轴", timed.timed)
        checkEq("offset 解析容空格", timed.offset, -0.5)
        checkEq("逐字标签剥掉", timed.lines.first(where: { $0.at == 10 })?.text ?? "", "第二句")
        checkEq("放到第 6 秒显示第一句", timed.displayLine(at: 6), "第一句")
        checkEq("前奏里（第 1 秒）不显词", timed.displayLine(at: 1), nil)
        check("前奏里 hasAnyLines 仍为真", timed.hasAnyLines)
        checkEq("空行不产出词句", timed.lines.first(where: { $0.at == 20 })?.text ?? "", "")
        checkEq("有当前句时下一句可用", timed.nextLine(at: 6), "第二句")

        print("\n[bonus] 编码回退")
        let utf8BOM = Data([0xEF, 0xBB, 0xBF]) + Data("[00:01.00]你".utf8)
        if let s = TogetherLyrics.decodeLyricData(utf8BOM) {
            check("UTF-8 BOM 被剥掉", !s.hasPrefix("\u{FEFF}") && s.contains("你"))
        } else { check("UTF-8 BOM 能读", false) }
        var utf16 = Data([0xFF, 0xFE])
        utf16.append("[00:02.00]他".data(using: .utf16LittleEndian)!)
        if let s = TogetherLyrics.decodeLyricData(utf16) {
            check("UTF-16(BOM,LE) 能读", s.contains("他"))
        } else { check("UTF-16(BOM,LE) 能读", false) }

        print("\n[接线] 政策函数就是生产路径")
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let agentDir = here.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Agent/Together")
        func src(_ name: String) -> String {
            (try? String(contentsOf: agentDir.appendingPathComponent(name), encoding: .utf8)) ?? ""
        }
        let storeSrc = src("TogetherStore.swift")
        let playerSrc = src("TogetherPlayer.swift")
        check("store 的扫描自愈调 TogetherPolicy.lyricRegistration",
              storeSrc.contains("TogetherPolicy.lyricRegistration("))
        check("播放器跟随回放走 decideRemoteEvent",
              playerSrc.contains("TogetherPolicy.decideRemoteEvent("))
        check("播放器确认走 isPlayConfirmed / isSuperseded",
              playerSrc.contains("TogetherPolicy.isPlayConfirmed(")
              && playerSrc.contains("TogetherPolicy.isSuperseded("))
        check("AI 加载中暂停真的会进 pause()（pendingPause 路径）",
              playerSrc.contains("player != nil {")
              && playerSrc.contains("pendingPause = true"))
        // [1131 打回 1/10] 递交能真接上；词文件原地改内容也能刷新
        let hubSrc = src("TogetherStateHub.swift")
        let toolsSrc = (try? String(contentsOf: agentDir.deletingLastPathComponent()
            .appendingPathComponent("Chat/AIChatViewModel+ToolDefinitions.swift"), encoding: .utf8)) ?? ""
        let execSrc = (try? String(contentsOf: agentDir.deletingLastPathComponent()
            .appendingPathComponent("Chat/AIChatViewModel+ConcurrentTools.swift"), encoding: .utf8)) ?? ""
        check("AI 有接手遥控器的原生工具",
              toolsSrc.contains("name: \"together_claim\"")
              && execSrc.contains("claimOrAccept(to: .ai)"))
        check("store 的接手走 claimOrAccept（递给 AI 不会只剩过期）",
              storeSrc.contains("func claimOrAccept(to actor: TogetherActor")
              && storeSrc.contains("acceptHandoff(requestedAt: requestedAt ?? p.requestedAt)"))
        check("词文件原地改内容也能刷新（hub 记 lyricsStamp）",
              hubSrc.contains("lyricsStamp(of: store.lyricsDirectory)")
              && hubSrc.contains("func lyricsStamp"))

        if failures > 0 {
            print("\n\(failures) FAILURE(S)")
            exit(1)
        }
        print("\nALL PASS")
    }
}
