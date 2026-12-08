import Foundation
import UIKit

private let logger = AppLogger(category: "AIChatVM")

// MARK: - Background Task + Background Status Timer

extension AIChatViewModel {

    // MARK: - Background Task

    func beginBackgroundProcessing() {
        guard backgroundTaskID == .invalid else { return }
        let remaining = UIApplication.shared.backgroundTimeRemaining
        let remainingStr = remaining > 99999 ? "unlimited" : String(format: "%.1fs", remaining)
        let sessions = SessionActivityTracker.shared.activeSessions.count
        logger.info("[BKA][BGTask] Beginning 'AgentLoop' remaining=\(remainingStr) sessions=\(sessions)")
        backgroundSuspended = false
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "AgentLoop") { [weak self] in
            guard let self else { return }
            let expRemaining = UIApplication.shared.backgroundTimeRemaining
            let expRemainingStr = expRemaining > 99999 ? "unlimited" : String(format: "%.1fs", expRemaining)
            logger.warning("[BKA][BGTask] Expiry handler fired — id=\(self.backgroundTaskID.rawValue) remaining=\(expRemainingStr) sessions=\(SessionActivityTracker.shared.activeSessions.count) silentAudio=\(BackgroundKeepAliveManager.shared.silentAudioIsPlaying) keepAliveEffective=\(BackgroundKeepAliveManager.shared.enhancedBackgroundEffective)")
            // The FINITE UIApplication background task is expiring. This is a
            // separate mechanism from the silent-audio (`audio` background mode)
            // keep-alive: when keep-alive is active the process stays alive
            // regardless of this task's clock, so expiring it must NOT kill the
            // running shell / delay countdown — doing so was severing long
            // `delay:` tool waits (and any in-flight command) even though the
            // app was in no danger of termination. Instead, just re-arm a fresh
            // finite task to reset the clock and let the agent loop continue.
            // [T-bka-audio-dead-expiry] The setting is intent, not evidence.
            // Re-arm only while the silent audio is REALLY rendering; an app
            // that re-arms with seconds left on a dead track is killed by
            // RunningBoard (2026-10-09). A continued task holding the app gets
            // its finite task ended without stopping the loop.
            let keepAlive = BackgroundKeepAliveManager.shared
            self.didHandleBackgroundExpiryDecision = true
            let expiryAction = BGTaskExpiryPolicy.decide(
                continuedTaskRunning: keepAlive.continuedTaskRunning,
                keepAliveConfigured: keepAlive.enhancedBackgroundConfigured,
                silentAudioPlaying: keepAlive.silentAudioIsPlaying)
            if expiryAction == .endOnly {
                logger.info("[Background] Finite task expiring while a continued-processing task holds the app — ending it, loop keeps running")
                let expiringId = self.backgroundTaskID
                self.backgroundTaskID = .invalid
                if expiringId != .invalid {
                    UIApplication.shared.endBackgroundTask(expiringId)
                    AIChatViewModel.noteBackgroundTaskEnded()
                }
                // If the continued task ends first, take a fresh finite task so
                // this expiry path runs again instead of the app being frozen.
                let sid = self.sessionId
                keepAlive.onContinuedTaskEndedMidRun { [weak self] in
                    guard let self, let sid,
                          SessionActivityTracker.shared.activeSessions.contains(sid) else { return }
                    logger.info("[Background] Continued task ended mid-run — taking a fresh finite task")
                    self.beginBackgroundProcessing()
                }
                return
            }
            if expiryAction == .rearm {
                logger.info("[Background] Finite task expiring but silent audio is REALLY playing — re-arming, NOT cancelling")
                let expiringId = self.backgroundTaskID
                self.backgroundTaskID = .invalid
                if expiringId != .invalid {
                    UIApplication.shared.endBackgroundTask(expiringId)
                    AIChatViewModel.noteBackgroundTaskEnded()
                }
                self.beginBackgroundProcessing()
                return
            }
            let audioLost = keepAlive.enhancedBackgroundConfigured
            if audioLost {
                logger.warning("[Background] Task expiring and keep-alive audio is NOT playing (interrupted and not restored) — suspending agent loop instead of re-arming")
                keepAlive.reviveSilentAudioIfDead(source: "bgTaskExpiry")
            } else {
                logger.warning("[Background] Task expiring (no keep-alive) — suspending agent loop")
            }
            self.backgroundSuspended = true
            if !keepAlive.enhancedBackgroundConfigured || audioLost {
                BackgroundInterruptionTracker.shared.recordInterruption()
                // [T-session-paused-badge-active-false-positive] The PAUSED badge
                // is now driven solely by `canResume` (see AIChatViewModel's
                // canResume didSet) — the authoritative interrupted flag — so it
                // tracks genuine interruption + resolution uniformly. No explicit
                // push here: a background-suspended in-flight loop sets canResume
                // on the next session load / cleanup, which raises the badge.
                // [T-tool-bg-suspended-hint] Stamp the tool blocks that are
                // in-flight RIGHT NOW — these are the ones the OS is about to
                // suspend. They'll be force-finalized to .cancelled (here via
                // stopCurrentCommand / later via the safety net or session
                // reload); the flag lets the chat capsule show the yellow ⓘ
                // hint only for genuine background suspensions. Follows the same
                // gate as the BackgroundInterruptionTracker banner.
                for msg in self.messages where msg.role == .assistant {
                    for block in msg.blocks {
                        switch block.toolStatus {
                        case .streaming, .running:
                            block.wasBackgroundSuspended = true
                        default:
                            break
                        }
                    }
                }
            }
            // [T-bka-interrupted-draft] Flush the partial reply before the
            // loop parks; this is what makes the second-line resume possible.
            Task { @MainActor [weak self] in
                await self?.flushStreamingDraft(reason: "bgTaskExpiry", force: true)
            }
            self.stopCurrentCommand()
            // Must end the background task to avoid termination.
            self.endBackgroundProcessing()
        }
        // [T-ios-bgkeepalive-diag] Only count a grant the OS actually gave
        // us: beginBackgroundTask returns .invalid when the request is refused,
        // and treating that as live is exactly the false "healthy" signal this
        // counter exists to remove.
        if backgroundTaskID != .invalid {
            AIChatViewModel.noteBackgroundTaskBegan()
            didHandleBackgroundExpiryDecision = false
        } else {
            logger.warning("[BKA][BGTask] beginBackgroundTask REFUSED (.invalid) — no OS grant held")
        }
        logger.info("[BKA][BGTask] started id=\(self.backgroundTaskID.rawValue) sessions=\(sessions) liveGrants=\(AIChatViewModel.liveBackgroundTaskCount)")
        startBackgroundStatusTimer()
    }

    func endBackgroundProcessing() {
        // [T-bka-bg-resume] Classify a network failure BEFORE the completion
        // notification / unread badge read `error`: a background suspension is
        // not shown to the user, it is resumed automatically on foreground.
        suppressBackgroundKillIfNeeded()
        // [T-ios-session-unread-badge / T-ios-unread-dot-reappears] Mark unread
        // when this session finished off-screen and produced NEW content. The
        // red dot means "this session finished and you haven't opened it yet".
        //
        // This funnel is hit from ~15 sites (normal completions, kernel-failure
        // early-returns, cancel cleanup, the bgTask-expiration handler,
        // resumeQueueAfterCancel, …). Pushing unconditionally re-added the dot
        // on late/duplicate calls that carried no new content — e.g. the user
        // reads and leaves the session, then a background keep-alive bgTask
        // expires and its handler calls endBackgroundProcessing(), re-badging a
        // session the user already read. Gate on the assistant-turn count
        // actually having grown since we last badged, so only a run that truly
        // produced a new assistant completion re-marks unread.
        if let sid = sessionId, !sid.isEmpty {
            let assistantTurns = agentHistory.reduce(0) { $0 + ($1.role == .assistant ? 1 : 0) }
            let hasNewCompletion = assistantTurns > lastBadgedAssistantTurnCount
            if Self.activeSessionId == sid {
                // User is looking at this session right now — they see the
                // completion, so never badge, but DO advance the baseline so a
                // later off-screen call for this same turn can't re-badge it.
                lastBadgedAssistantTurnCount = max(lastBadgedAssistantTurnCount, assistantTurns)
            } else if hasNewCompletion {
                lastBadgedAssistantTurnCount = assistantTurns
                SessionBadgeStore.shared.pushFront(.unread, for: sid)
            }
        }

        guard backgroundTaskID != .invalid else { return }
        stopBackgroundStatusTimer()
        let remaining = UIApplication.shared.backgroundTimeRemaining
        let remainingStr = remaining > 99999 ? "unlimited" : String(format: "%.1fs", remaining)
        logger.info("[BKA][BGTask] Ending id=\(self.backgroundTaskID.rawValue) remaining=\(remainingStr) sessions=\(SessionActivityTracker.shared.activeSessions.count) silentAudio=\(BackgroundKeepAliveManager.shared.silentAudioIsPlaying)")

        // Post local notification if task completed in background.
        // Await Live Activity "completed" state update BEFORE posting the
        // notification so the lock-screen capsule shows the checkmark when
        // the notification arrives, not "Responding · streaming".
        do {
            let sid = sessionId ?? ""
            let wasBackground = UIApplication.shared.applicationState != .active
            let hasError = messages.last?.error != nil || errorMessage != nil
            let responseSummary: String = {
                let allAssistantTurns = agentHistory.filter { $0.role == .assistant }
                logger.info("[BackgroundNotification] building responseSummary from agentHistory: totalMsgs=\(agentHistory.count) assistantTurns=\(allAssistantTurns.count) wasBackground=\(wasBackground) hasError=\(hasError)")

                func textFromTurn(_ msg: AgentMessage) -> String {
                    let raw = msg.parts.compactMap { part -> String? in
                        if case .text(let t) = part { return t }
                        return nil
                    }.joined(separator: "\n")
                    return MarkdownStripper.plainText(raw)
                }

                func hasToolUse(_ msg: AgentMessage) -> Bool {
                    msg.parts.contains { if case .toolUse = $0 { return true }; return false }
                }

                // [T-bgnotif-internal-text-leak] Never let a model-facing string
                // become the notification body.
                //
                // The internal "bridge" turn inserted when a queued user message
                // interrupts a tool loop is role=.assistant, a single .text part,
                // and has NO toolUse — i.e. it is precisely what the
                // "last pure-text turn" preference below looks for. It shipped to
                // a user's lock screen verbatim ("(Interrupted mid-task by a new
                // user message. Decide based on the new message…"), which is an
                // instruction addressed to the model, not a summary of anything.
                //
                // The chat UI already hides these rows (ChatModels.isInternalBridge,
                // CollectionViewMessageListV3, Persistence), but every one of those
                // filters is on RawMessage/ChatMessage. This path reads
                // `agentHistory` (AgentMessage), so it inherited none of them.
                // Filter here rather than at each `last(where:)` so any future
                // selection strategy added below is covered by construction.
                func isInternalOnly(_ msg: AgentMessage) -> Bool {
                    let raw = msg.parts.compactMap { part -> String? in
                        if case .text(let t) = part { return t }
                        return nil
                    }.joined(separator: "\n")
                    return RawMessage.isInternalBridgeText(raw)
                }

                let assistantTurns = allAssistantTurns.filter { !isInternalOnly($0) }
                if assistantTurns.count != allAssistantTurns.count {
                    logger.info("[BackgroundNotification] filtered \(allAssistantTurns.count - assistantTurns.count) internal-only turn(s) out of summary candidates")
                }

                for (idx, msg) in assistantTurns.enumerated() {
                    let hasTools = hasToolUse(msg)
                    let txt = textFromTurn(msg)
                    let preview = String(txt.prefix(20)).replacingOccurrences(of: "\n", with: "↵")
                    logger.info("[BackgroundNotification] agentTurns[\(idx)] hasToolUse=\(hasTools) textLen=\(txt.count) textPreview=\(preview.debugDescription)")
                }

                if let pure = assistantTurns.last(where: { !hasToolUse($0) }) {
                    let t = textFromTurn(pure)
                    if !t.isEmpty {
                        logger.info("[BackgroundNotification] source=pure-text-turn(agentHistory) first20=\(String(t.prefix(20)).debugDescription)")
                        return String(t.prefix(200))
                    }
                }
                if let any = assistantTurns.last(where: { !textFromTurn($0).isEmpty }) {
                    let t = textFromTurn(any)
                    logger.info("[BackgroundNotification] source=any-text-turn(agentHistory) first20=\(String(t.prefix(20)).debugDescription)")
                    return String(t.prefix(200))
                }
                // No usable assistant text. If the only thing this turn produced
                // was an internal bridge, the task did not finish — it was
                // interrupted by a queued user message — so say that in the
                // user's own terms instead of claiming completion.
                if allAssistantTurns.contains(where: { isInternalOnly($0) }) {
                    logger.info("[BackgroundNotification] source=fallback-interrupted")
                    return AppLocalized("Task interrupted by a new message. Open the session to continue.")
                }
                logger.info("[BackgroundNotification] source=fallback")
                return AppLocalized("Task completed.")
            }()
            logger.info("[BackgroundNotification] responseSummary ready length=\(responseSummary.count) first20=\(String(responseSummary.prefix(20)).debugDescription) wasBackground=\(wasBackground)")
            let fallbackTitle = messages.first(where: { $0.role == .user })?.content.prefix(60).description ?? "Agent task"
            let bgTaskID = backgroundTaskID
            backgroundTaskID = .invalid
            // [T-ios-bgkeepalive-diag] Decrement HERE, synchronously with the
            // `.invalid` reset — not inside the Task below. That Task first
            // awaits the Live Activity finish and a ChatStore lookup; if the
            // process is suspended or terminated before it lands, the decrement
            // never runs, while the `backgroundTaskID != .invalid` guard above
            // makes any retry a no-op. The count would then over-report live
            // grants forever — the same false-healthy signal this field was
            // added to eliminate. The OS-side endBackgroundTask stays in the
            // Task (it must outlive the notification work); only our own
            // bookkeeping moves up, so the two can disagree for a few hundred ms
            // in exchange for never leaking.
            if bgTaskID != .invalid {
                AIChatViewModel.noteBackgroundTaskEnded()
            }
            // [T-shortcut-duplicate-completion-notification] Read AND clear here,
            // synchronously, before the Task below: a Shortcuts intent already
            // posted its own completion notification for this run, so the generic
            // one would be a second, overlapping alert for one task. Consuming the
            // flag (rather than leaving it set) means only THIS completion is
            // suppressed — the cached VM stays usable, and a message the user
            // later sends by hand in the same session notifies normally.
            // Scope is deliberately narrow: only the notification is skipped.
            // Live Activity finish, badge counting, and endBackgroundTask all
            // still run below.
            let suppressGenericNotification = suppressGeneralCompletionNotification
            suppressGeneralCompletionNotification = false
            if suppressGenericNotification {
                logger.info("[BackgroundNotification] suppressed — a Shortcuts intent owns this run's notification")
            }
            // [turn-done-notice] Capture the turn-end state synchronously,
            // before the Task below: a "completed" notification must not go
            // out for a turn the user stopped (Stop means quiet), for a
            // sub-agent child turn (the job notice owns child completion and
            // a hidden child session id points nowhere tappable), or for a
            // turn that was only SUSPENDED by bg-task expiry (it resumes on
            // foreground; backgroundSuspended is cleared on resume, so a
            // real completion later still notifies).
            let wasCancelled = userDidCancel
            let isChildTurn = isSubAgentChild
            let wasSuspended = backgroundSuspended
            if wasCancelled || isChildTurn || wasSuspended {
                logger.info("[BackgroundNotification] suppressed — cancelled=\(wasCancelled) child=\(isChildTurn) suspended=\(wasSuspended)")
            }
            let otherActive = SessionActivityTracker.shared.activeSessions
                .filter { $0 != sid }
            logger.info("[BKA][BGTask] otherActive=\(otherActive.count) ids=[\(otherActive.map { $0.prefix(8) }.joined(separator: ","))] before Task")
            Task {
                if otherActive.isEmpty {
                    await AgentLiveActivityManager.shared.finishActivity(
                        lastMessages: sid.isEmpty ? [:] : [sid: responseSummary]
                    )
                } else {
                    AgentLiveActivityManager.shared.markSessionCompleted(
                        sessionId: sid,
                        lastMessage: responseSummary
                    )
                }
                let sessionTitle: String
                if let session = await ChatStore.shared.getSession(sid),
                   let t = session.title, !t.isEmpty {
                    sessionTitle = t
                } else {
                    sessionTitle = fallbackTitle
                }
                if !suppressGenericNotification && !wasCancelled && !isChildTurn && !wasSuspended {
                    BackgroundKeepAliveManager.shared.postBackgroundTaskNotification(
                        sessionTitle: sessionTitle, responseSummary: responseSummary, sessionId: sid, isError: hasError, wasBackground: wasBackground
                    )
                }
                await MainActor.run {
                    // Bookkeeping was already decremented synchronously above.
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                }
            }
        }
    }

    // MARK: - Background Status Timer

    /// Starts a periodic timer that logs tool execution status while backgrounded.
    /// Only emits logs when the app is actually in the background.
    func startBackgroundStatusTimer() {
        stopBackgroundStatusTimer()
        let timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            // Only log when actually in background
            guard UIApplication.shared.applicationState != .active else { return }
            let remaining = UIApplication.shared.backgroundTimeRemaining
            guard remaining < 99999 else {
                // Background task ended — stop timer
                timer.invalidate()
                self.backgroundStatusTimer = nil
                return
            }
            let remainingStr = String(format: "%.1fs", remaining)
            // [T-bka-audio-dead-expiry] Act at <10 s instead of waiting for the
            // expiry handler: revive the audio and re-arm while there is still
            // time, or suspend cleanly when nothing really holds the app.
            if remaining < 10, !self.didHandleBackgroundExpiryDecision {
                self.didHandleBackgroundExpiryDecision = true
                self.handleBackgroundTimeLow(remaining: remaining)
            }
            let status = self.backgroundToolStatusSummary()
            // Escalate to WARN once we're inside the last 15s — past this
            // point iOS is liable to suspend the process at any moment, so
            // any subsequent log noise is ranked accordingly. Below 60s
            // we keep the existing 5s cadence; we don't need finer
            // granularity until we're closer to expiry.
            if remaining < 15 {
                logger.warning("[Background] ⏱ remaining: \(remainingStr) (CRITICAL <15s) | \(status)")
            } else {
                logger.info("[Background] ⏱ remaining: \(remainingStr) | \(status)")
            }
        }
        RunLoop.current.add(timer, forMode: .common)
        backgroundStatusTimer = timer
    }

    func stopBackgroundStatusTimer() {
        backgroundStatusTimer?.invalidate()
        backgroundStatusTimer = nil
    }

    /// [T-bka-audio-dead-expiry] Called once per finite task when
    /// `backgroundTimeRemaining` drops under 10 s. This is deliberately BEFORE
    /// the expiry handler: it gives the silent audio a chance to revive and the
    /// task a chance to re-arm while the grant still has time, and it lets a
    /// dead-audio run suspend cleanly instead of being killed while holding an
    /// assertion it cannot end.
    func handleBackgroundTimeLow(remaining: TimeInterval) {
        guard UIApplication.shared.applicationState != .active else { return }
        let keepAlive = BackgroundKeepAliveManager.shared
        let action = BGTaskExpiryPolicy.decide(
            continuedTaskRunning: keepAlive.continuedTaskRunning,
            keepAliveConfigured: keepAlive.enhancedBackgroundConfigured,
            silentAudioPlaying: keepAlive.silentAudioIsPlaying)
        logger.warning("[BKA][BGTask] Low background time remaining=\(String(format: "%.1f", remaining))s sessions=\(SessionActivityTracker.shared.activeSessions.count) audio=\(keepAlive.silentAudioIsPlaying) action=\(action)")

        switch action {
        case .rearm:
            let expiringId = backgroundTaskID
            backgroundTaskID = .invalid
            if expiringId != .invalid {
                UIApplication.shared.endBackgroundTask(expiringId)
                AIChatViewModel.noteBackgroundTaskEnded()
            }
            // beginBackgroundProcessing resets didHandleBackgroundExpiryDecision
            // and starts a fresh status timer.
            beginBackgroundProcessing()
        case .endOnly:
            let expiringId = backgroundTaskID
            backgroundTaskID = .invalid
            if expiringId != .invalid {
                UIApplication.shared.endBackgroundTask(expiringId)
                AIChatViewModel.noteBackgroundTaskEnded()
            }
            let sid = sessionId
            keepAlive.onContinuedTaskEndedMidRun { [weak self] in
                guard let self, let sid,
                      SessionActivityTracker.shared.activeSessions.contains(sid) else { return }
                logger.info("[Background] Continued task ended mid-run — taking a fresh finite task")
                self.beginBackgroundProcessing()
            }
        case .suspend:
            let audioLost = keepAlive.enhancedBackgroundConfigured
            if audioLost {
                logger.warning("[BKA][BGTask] Low time and keep-alive audio is NOT playing — suspending instead of re-arming")
                keepAlive.reviveSilentAudioIfDead(source: "bgTaskLowTime")
            }
            backgroundSuspended = true
            if !keepAlive.enhancedBackgroundConfigured || audioLost {
                BackgroundInterruptionTracker.shared.recordInterruption()
                // Same stamp as the expiry handler: only in-flight tool blocks
                // that the OS is about to suspend get the yellow hint.
                for msg in messages where msg.role == .assistant {
                    for block in msg.blocks {
                        switch block.toolStatus {
                        case .streaming, .running:
                            block.wasBackgroundSuspended = true
                        default:
                            break
                        }
                    }
                }
            }
            // [T-bka-interrupted-draft] Same last-moment flush as the expiry
            // handler, but 10 s earlier while we still have CPU to write.
            Task { @MainActor [weak self] in
                await self?.flushStreamingDraft(reason: "bgTaskLowTime", force: true)
            }
            stopCurrentCommand()
            endBackgroundProcessing()
        }
    }

    /// Builds a one-line summary of current tool execution state for background logging.
    func backgroundToolStatusSummary() -> String {
        // Find the active assistant message (last one being processed)
        guard let assistantMsg = messages.last, assistantMsg.role == .assistant else {
            return "no active tool"
        }

        // Find the most recent tool block
        guard let toolBlock = assistantMsg.blocks.last(where: { $0.kind != .text }) else {
            return "streaming text (\(assistantMsg.blocks.last?.content.count ?? 0) chars)"
        }

        let toolName: String
        switch toolBlock.kind {
        case .text: toolName = "text"
        case .thinking: toolName = "thinking"
        case .shellTool: toolName = "shell"
        case .fileReadTool: toolName = "file_read"
        case .fileWriteTool: toolName = "file_write"
        case .fileEditTool: toolName = "file_edit"
        case .browserTool: toolName = "browser"
        case .readImageTool: toolName = "read_image"
        case .memoryTool: toolName = "memory"
        case .delegateTool: toolName = SubAgentDefinition.toolName
        case .askUserTool: toolName = "ask_user"
        case .genericTool(let n): toolName = n
        case .info: toolName = "info"
        }

        // [T-ios-tool-title-lost-in-status] Prefer the model-supplied
        // `tool_title` (persisted as `toolSummary`) over the derived
        // `toolDescription`, matching every other display site
        // (AssistantBlockView.displayText, SessionsOffloadBridge,
        // GetSessionStatusIntent, ToolLiveSheet). This site read
        // `toolDescription` alone, so a tool call WITH a title still surfaced
        // the generic derivation — e.g. a `read_image` whose title was
        // "查看页面截图" reported the bare filename / "Read image" instead.
        let desc = toolBlock.toolSummary ?? toolBlock.toolDescription
        let elapsed: String
        if let start = toolBlock.toolStartTime {
            elapsed = String(format: "%.1fs", Date().timeIntervalSince(start))
        } else {
            elapsed = "?"
        }

        let statusStr: String
        switch toolBlock.toolStatus {
        case .streaming(let bytes):
            statusStr = "streaming(\(bytes)B)"
        case .running:
            statusStr = "running"
        case .success:
            statusStr = "success"
        case .failed(let msg):
            statusStr = "failed(\(msg.prefix(50)))"
        case .cancelled:
            statusStr = "cancelled"
        case .none:
            statusStr = "pending"
        }

        let outputPreview: String
        if !toolBlock.content.isEmpty {
            let trimmed = toolBlock.content.suffix(80).replacingOccurrences(of: "\n", with: "↵")
            outputPreview = " output=\"...\(trimmed)\""
        } else {
            outputPreview = ""
        }

        // Browser-specific info
        var browserInfo = ""
        if case .browserTool = toolBlock.kind {
            if let bm = browserTabPool.activeManager {
                let url = bm.currentURL
                if !url.isEmpty {
                    browserInfo = " url=\(url.prefix(60))"
                }
                if bm.isLoading {
                    browserInfo += " loading=true"
                }
            }
        }

        // Running command PID info
        var pidInfo = ""
        if !runningCommandPids.isEmpty {
            let pidList = runningCommandPids.sorted().map(String.init).joined(separator: ",")
            pidInfo = " pids=[\(pidList)]"
        }

        let summary = "tool=\(toolName) status=\(statusStr) elapsed=\(elapsed)\(pidInfo) desc=\"\(desc.prefix(40))\"\(outputPreview)\(browserInfo)"
        SessionActivityTracker.shared.currentToolStatus = "\(toolName): \(statusStr)"
        if let sid = self.sessionId {
            // [T-ios-tool-title-lost-in-status] `toolStatus` is the USER-FACING
            // string (the SSE path at AIChatViewModel+SSEStream.swift ~830
            // passes `toolSummary ?? toolDescription` here, and the Live
            // Activity renders it as the tool's subtitle). This site passed the
            // internal lifecycle token instead — "running" / "streaming(512B)" —
            // so whenever the background path won the race the descriptive
            // title was replaced by machine state. Pass the same descriptive
            // text; the lifecycle token stays in `currentToolStatus` above,
            // which is what actually wants it.
            SessionActivityTracker.shared.updateToolInfo(sessionId: sid, toolName: toolName, toolStatus: desc)
        }
        return summary
    }

    /// [T-bka-interrupted-draft] A new turn must never finalize the previous
    /// turn's draft row. Clears the in-memory link only; the old row stays in
    /// the DB flagged interrupted (Resume-able) until the user retries/deletes.
    func resetStreamingDraftState() {
        streamingDraftRowId = nil
        streamingDraftLastFlushAt = nil
        pendingBackgroundAutoResume = false
        lastCaughtError = nil
        lastSuppressedBackgroundError = nil
        // [T-turn-scoped-suspension] A new turn must not inherit the previous
        // turn's last text timestamp: zero output in this turn would otherwise
        // be classified as a background suspension and its real error hidden.
        lastStreamActivityAt = nil
        currentRunAssistantId = nil
        // [T-turn-scoped-suspension] A new turn must not inherit the previous
        // turn's last text timestamp: zero output in this turn would otherwise
        // be classified as a background suspension and its real error hidden.
        lastStreamActivityAt = nil
        currentRunAssistantId = nil
    }

    // MARK: - [T-bka-bg-resume] 第二道防线：挂起致死自动续写

    /// True only when the failure looks like iOS suspended the process (not a
    /// real network outage): the background segment lasted beyond the normal
    /// ~30 s grace, the stream had produced content before/within it, no content
    /// arrived after returning, and the underlying error is the connection
    /// lost / not-connected / timeout family (-1005 / -1009 / -1001).
    func isBackgroundSuspensionError(_ error: Error) -> Bool {
        guard let bgAt = lastBackgroundEntryAt else { return false }
        let segmentEnd: Date = {
            if let fg = lastForegroundEntryAt, fg > bgAt { return fg }
            return Date()  // still backgrounded: the segment is ongoing
        }()
        guard segmentEnd.timeIntervalSince(bgAt) >= 20 else { return false }
        guard let lastDelta = lastStreamActivityAt else { return false }
        if let fgAt = lastForegroundEntryAt, lastDelta > fgAt { return false }
        // [T-turn-scoped-suspension] The activity stamp must belong to THIS
        // turn. A stamp from the previous turn would classify a zero-output new
        // turn as a suspension and hide its real error.
        if let turnStart = lastTurnStartAt,
           segmentEnd < turnStart || lastDelta < turnStart { return false }
        var code: Int?
        if let llm = error as? LLMError, case .networkError(let underlying) = llm {
            let ns = underlying as NSError
            if ns.domain == NSURLErrorDomain { code = ns.code }
        } else {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain { code = ns.code }
        }
        guard let code else { return false }
        return code == URLError.Code.networkConnectionLost.rawValue
            || code == URLError.Code.notConnectedToInternet.rawValue
            || code == URLError.Code.timedOut.rawValue
    }

    /// Called once at the turn epilogue. If the turn died from a background
    /// suspension, hide the network error the user should never see, mark the
    /// partial reply resumable, and queue the automatic continuation.
    func suppressBackgroundKillIfNeeded() {
        guard let error = lastCaughtError else { return }
        lastCaughtError = nil
        guard isBackgroundSuspensionError(error) else { return }
        // [T-bka-bg-resume-once] One auto-resume per background segment. If a
        // resume is already queued, or one already fired for this segment, do
        // not append a second partial or suppress the next failure — otherwise
        // a real outage loops resume → fail → classify → resume forever and the
        // user never sees the error.
        guard !pendingBackgroundAutoResume else { return }
        // [T-bka-bg-resume] Never auto-continue through a half-executed tool:
        // a side-effecting shell/file/browser call must not be re-run by a
        // resume. Leave it for the user's explicit Resume, which goes through
        // the normal stop/cancel cleanup.
        if let last = messages.last(where: { $0.role == .assistant }),
           last.blocks.contains(where: { block in
               guard let status = block.toolStatus else { return false }
               if case .running = status { return true }
               if case .streaming = status { return true }
               return false
           }) {
            logger.warning("[BKA][Resume] background kill left a running tool — NOT auto-resuming")
            return
        }

        // Consume this background segment NOW: the resumed request failing
        // again must fall through to the normal error path, not re-classify.
        lastBackgroundEntryAt = nil
        lastStreamActivityAt = nil
        pendingBackgroundAutoResume = true
        canResume = true
        lastSuppressedBackgroundError = (error as? LocalizedError)?.errorDescription
            ?? error.localizedDescription
        if let last = messages.last(where: { $0.role == .assistant }) {
            last.error = nil
            last.wasInterrupted = true
            last.interruptedByBackground = true
            // [T-bka-bg-resume] Feed the visible partial text back into the
            // model context as the assistant's in-progress answer. resume()
            // then injects "Continue" and the model truly continues instead of
            // starting over; final persistence only carries the NEW blocks, so
            // the DB doesn't duplicate the partial text.
            var partialParts: [AgentContentPart] = []
            var reasoning: String?
            // Only blocks from the current iteration; earlier ones are already
            // in agentHistory and would otherwise be duplicated by the resume.
            let resumeStart = min(max(committedBlockCount, 0), last.blocks.count)
            for block in last.blocks[resumeStart...] {
                switch block.kind {
                case .text:
                    if !block.content.isEmpty { partialParts.append(.text(block.content)) }
                case .thinking:
                    if reasoning == nil, !block.content.isEmpty { reasoning = block.content }
                default:
                    break
                }
            }
            if !partialParts.isEmpty {
                var partial = AgentMessage(role: .assistant, parts: partialParts)
                partial.isInterrupted = true
                partial.interruptedByBackground = true
                partial.reasoningContent = reasoning
                partial.dbMessageId = streamingDraftRowId
                agentHistory.append(partial)
            }
            // The draft row is the interrupted prefix; the continuation must
            // append a NEW row. Finalizing the old row here would overwrite the
            // partial text with only the continuation.
            streamingDraftRowId = nil
        }
        errorMessage = nil
        logger.warning("[BKA][Resume] background-suspension network error classified — suppressing error, queuing auto-resume: \(error.localizedDescription)")
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Undo any error_info the failure epilogue may have written.
            await self.persistErrorInfo(nil)
        }
        scheduleAutoResumeIfActive()
    }

    /// Queued auto-resume only fires when the app is actually active. If it
    /// failed while still backgrounded, the didBecomeActive observer calls this.
    func scheduleAutoResumeIfActive() {
        guard pendingBackgroundAutoResume, !pendingAutoResumeScheduled else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        pendingAutoResumeScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let self else { return }
            self.pendingAutoResumeScheduled = false
            self.attemptBackgroundAutoResume()
        }
    }

    func attemptBackgroundAutoResume() {
        guard pendingBackgroundAutoResume,
              UIApplication.shared.applicationState == .active else { return }
        // Still processing means the turn did not die — a queued resume would
        // fight a live stream. Drop it instead of retrying forever.
        guard !isProcessing else {
            pendingBackgroundAutoResume = false
            return
        }
        guard canResume else {
            pendingBackgroundAutoResume = false
            // [T-turn-scoped-suspension] Giving up on the auto-resume must not
            // also hide the failure: put the real error (network code incl.)
            // back on screen instead of dropping it silently.
            let desc = lastSuppressedBackgroundError.map { Self.friendlyErrorMessage($0) }
                ?? Self.friendlyErrorMessage(lastCaughtError.map { (($0 as? LocalizedError)?.errorDescription ?? String(describing: $0)) } ?? "")
            if !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                logger.warning("[BKA][Resume] canResume=false — restoring the original error to the user")
                reportTurnFailure(desc)
            }
            return
        }
        pendingBackgroundAutoResume = false
        logger.info("[BKA][Resume] auto-resuming the background-interrupted turn")
        resume()
    }

    // MARK: - [T-bka-interrupted-draft] 增量落盘

    /// Called from the text-delta path (MainActor) while a reply streams.
    /// At most one flush every ~2 s; the actual DB write hops to ChatStore.
    func scheduleStreamingDraftFlush() {
        guard isProcessing, sessionId != nil else { return }
        guard !streamingDraftInFlight else { return }
        let now = Date()
        if let last = streamingDraftLastFlushAt, now.timeIntervalSince(last) < 2.0 { return }
        streamingDraftLastFlushAt = now
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.flushStreamingDraft(reason: "periodic", force: false)
        }
    }

    /// Persist the visible text of the in-flight assistant reply as an
    /// interrupted draft row. First call INSERTs once, later calls UPDATE that
    /// row in place; final persist reuses the same row (no duplicate bubble).
    ///
    /// `force` is used on background entry / expiry / stream failure, where the
    /// throttle must not delay the write. Tool calls are NOT persisted here:
    /// a partial tool_use with an incomplete JSON input would poison the next
    /// request; leaving it out makes the draft a plain text continuation.
    func flushStreamingDraft(reason: String, force: Bool) async {
        // Deliberately NOT guarded on isProcessing: the expiry/background tasks
        // may run one tick after the loop parked, and that last write is exactly
        // the one that makes the interrupted row recoverable.
        guard let sid = sessionId, !sid.isEmpty else { return }
        guard !streamingDraftInFlight else { return }
        let now = Date()
        if !force, let last = streamingDraftLastFlushAt, now.timeIntervalSince(last) < 2.0 { return }
        // [T-draft-owner] 只认这一轮的回复：currentRunAssistantId 在流式开始时
        // 就记着当前轮的那条。以前取「最后一条没挂错的 assistant」，当前回复
        // 被标 error 时会落到上一轮，切片插进旧回复，后半段还把 dbRowId /
        // wasInterrupted 盖到旧消息上。没有身份就不写。
        guard let runId = currentRunAssistantId,
              let msgIdx = messages.firstIndex(where: { $0.id == runId }) else { return }
        let msg = messages[msgIdx]
        guard msg.role == .assistant else { return }
        var dbParts: [ContentPart] = []
        var agentParts: [AgentContentPart] = []
        var reasoning: String?
        // Only the CURRENT iteration's blocks: blocks before committedBlockCount
        // belong to an earlier assistant row that was already persisted. Writing
        // them again would duplicate those paragraphs on reload (merge chain).
        let draftStart = min(max(committedBlockCount, 0), msg.blocks.count)
        for block in msg.blocks[draftStart...] {
            switch block.kind {
            case .text:
                if !block.content.isEmpty {
                    dbParts.append(.text(block.content))
                    agentParts.append(.text(block.content))
                }
            case .thinking:
                if reasoning == nil, !block.content.isEmpty { reasoning = block.content }
            default:
                break
            }
        }
        guard !dbParts.isEmpty else { return }

        streamingDraftInFlight = true
        streamingDraftLastFlushAt = now
        defer { streamingDraftInFlight = false }
        // 2 = background-caused: the second-line auto-resume treats this as a
        // suspension candidate, not a real network loss.
        let interrupted = UIApplication.shared.applicationState == .active ? 1 : 2

        if let draftId = streamingDraftRowId {
            await ChatStore.shared.updateMessageDraft(
                messageId: draftId, parts: dbParts,
                reasoningContent: reasoning, interrupted: interrupted)
            // [T-draft-owner] await 之后复查：会话或行换了就别再动状态。
            guard sessionId == sid, messages.firstIndex(where: { $0.id == runId }) != nil else {
                logger.warning("[DraftFlush] update landed but session/row changed during await sid=\(sid.prefix(8)) — no UI stamp")
                return
            }
            logger.debug("[DraftFlush] updated id=\(draftId.prefix(8)) parts=\(dbParts.count) reason=\(reason) interrupted=\(interrupted)")
            return
        }

        var partial = AgentMessage(role: .assistant, parts: agentParts)
        partial.isInterrupted = true
        partial.interruptedByBackground = (interrupted == 2)
        partial.reasoningContent = reasoning
        guard let raw = await buildRawMessage(partial) else {
            logger.error("[DraftFlush] buildRawMessage failed reason=\(reason)")
            return
        }
        // [T-draft-owner] build 是 await：落盘前按 id 复查会话和行还在不在，
        // 对不上就放弃这次写入，绝不把行标错。
        guard sessionId == sid, messages.firstIndex(where: { $0.id == runId }) != nil else {
            logger.warning("[DraftFlush] dropped before append — session/row changed during build sid=\(sid.prefix(8))")
            return
        }
        let inserted = await ChatStore.shared.appendMessage(raw)
        guard inserted > 0 else {
            logger.error("[DraftFlush] append failed reason=\(reason)")
            return
        }
        // append 也是 await：写回 dbRowId / 中断标记前再查一次身份，
        // 避免盖到别的消息上。
        guard sessionId == sid,
              let idxAfter = messages.firstIndex(where: { $0.id == runId }) else {
            logger.warning("[DraftFlush] inserted id=\(raw.id.prefix(8)) but session/row changed during append — not stamping the UI row")
            return
        }
        streamingDraftRowId = raw.id
        // The draft is a real new row: keep the external-change baseline in
        // sync so this write isn't mistaken for a DB change from another device.
        lastKnownDbSortOrder += 1
        lastKnownDbCount += 1
        // Do NOT stamp agentHistory here: the streaming reply's AgentMessage is
        // appended only at the end of the iteration, so "last assistant" is a
        // previous turn. The next assistant persist is the one that owns this
        // draft; persistAgentMessage finalizes this row then.
        messages[idxAfter].dbRowId = raw.id
        messages[idxAfter].wasInterrupted = true
        messages[idxAfter].interruptedByBackground = (interrupted == 2)
        logger.info("[DraftFlush] INSERTED id=\(raw.id.prefix(8)) parts=\(dbParts.count) reason=\(reason) interrupted=\(interrupted)")
    }

    /// Called from the agent loop after a tool result is collected.
    /// If the background task was expired, this suspends the loop until
    /// the app returns to the foreground, then re-registers a background task
    /// so the next iteration can proceed.
    func waitIfBackgroundSuspended() async {
        // If enhanced background keep-alive is active, skip suspension entirely
        if BackgroundKeepAliveManager.shared.enhancedBackgroundEffective { return }
        guard backgroundSuspended else { return }

        // If the app is already in the foreground (user returned before we got here),
        // just clear the flag, re-register background task, and continue.
        if UIApplication.shared.applicationState == .active {
            logger.info("[Background] App already active — resuming immediately")
            backgroundSuspended = false
            beginBackgroundProcessing()
            return
        }

        logger.info("[Background] Agent loop suspended — waiting for foreground")

        // [ContinuationDiag] (#181) Parks until willEnterForeground. A known
        // registration race here was already fixed once (see the comment further
        // down about T-ios-bgresume-registration-race), so an
        // entering-without-resumed here means the loop is waiting on a
        // foreground event that already passed — the loop then looks stalled
        // even though nothing is wrong with the network.
        let diagStart = Date()
        logger.info("[ContinuationDiag] entering wait for backgroundSuspended at \(Self.diagTimestamp(diagStart)) session=\(self.sessionId ?? "nil") appState=\(Self.diagAppStateName())")

        // Listen for foreground notification to resume
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.foregroundContinuation = continuation
            self.foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                logger.info("[Background] Foreground notification — resuming agent loop")
                self.backgroundSuspended = false
                // Re-register a background task for the continued work
                self.beginBackgroundProcessing()
                if let c = self.foregroundContinuation {
                    self.foregroundContinuation = nil
                    c.resume()
                }
                if let obs = self.foregroundObserver {
                    NotificationCenter.default.removeObserver(obs)
                    self.foregroundObserver = nil
                }
            }
            // [T-ios-bgresume-registration-race] The `.active` early-return
            // above and this observer leave a gap: if the loop reaches here
            // during the inactive window of a foreground transition
            // (willEnterForeground already delivered, didBecomeActive not
            // yet), the notification this observer waits for has ALREADY
            // fired and never repeats this cycle — the continuation would
            // park forever and the loop silently dies mid-run with no
            // error and no resume affordance. Re-check AFTER registration
            // (same main-thread turn, so no notification can interleave):
            // any state other than .background means we may have missed the
            // signal — resume through the same idempotent drain the
            // observer uses.
            if UIApplication.shared.applicationState != .background {
                logger.warning("[Background] App left .background before observer registration — resuming immediately (missed willEnterForeground)")
                self.backgroundSuspended = false
                self.beginBackgroundProcessing()
                if let c = self.foregroundContinuation {
                    self.foregroundContinuation = nil
                    c.resume()
                }
                if let obs = self.foregroundObserver {
                    NotificationCenter.default.removeObserver(obs)
                    self.foregroundObserver = nil
                }
            }
        }
        logger.info("[ContinuationDiag] resumed backgroundSuspended after \(Int(Date().timeIntervalSince(diagStart) * 1000))ms appState=\(Self.diagAppStateName())")
    }

    /// Pauses the agent loop when the user activates browser takeover.
    /// The loop suspends here until the user dismisses the browser sheet.
    func waitIfBrowserTakeover() async {
        guard browserTakeoverActive else { return }
        logger.info("[Takeover] Agent loop pausing for browser takeover")
        // [ContinuationDiag] (#181) This continuation has no timeout — if it is
        // never resumed the agent loop parks here forever and the user sees a
        // stalled session. An "entering" line with no matching "resumed" line is
        // the signature of candidate 1 (continuation deadlock).
        let diagStart = Date()
        logger.info("[ContinuationDiag] entering wait for browserTakeover at \(Self.diagTimestamp(diagStart)) session=\(self.sessionId ?? "nil")")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.takeoverContinuation = continuation
        }
        logger.info("[ContinuationDiag] resumed browserTakeover after \(Int(Date().timeIntervalSince(diagStart) * 1000))ms")
        logger.info("[Takeover] Agent loop resumed from browser takeover")

        // Take a screenshot so the agent sees what the user did during takeover
        let screenshotInput = BrowserActionInput(
            action: .screenshot, url: nil, selector: nil, text: nil,
            coordinateX: nil, coordinateY: nil, direction: nil, amount: nil,
            script: nil, userAgent: nil, maxDepth: nil, tabId: nil
        )
        if let result = try? await browserTabPool.execute(action: screenshotInput),
           let b64 = result.base64Image,
           let data = Data(base64Encoded: b64) {
            // Persist the takeover screenshot the same way browser_use
            // does so request-level budget elision can point the model
            // back at it via read_image.
            let timestamp = Int(Date().timeIntervalSince1970)
            let screenshotFilename = "takeover_\(timestamp).jpg"
            let sid = sessionId ?? "unknown"
            let persistDir = Self.minisBrowserPersistentDir(for: sid)
            try? FileManager.default.createDirectory(at: persistDir, withIntermediateDirectories: true)
            let persistPath = persistDir.appendingPathComponent(screenshotFilename)
            try? data.write(to: persistPath)
            let linuxPath = "\(Self.minisBrowserLinuxDir)/\(screenshotFilename)"

            // Inject a user message with the takeover screenshot so the model sees the current state
            let takeoverNote = "[Browser takeover] The user manually operated the browser. Here is a screenshot of the current browser state after their interaction."
            let msg = AgentMessage(role: .user, parts: [
                .text(takeoverNote),
                .imageData(data: data, mimeType: "image/jpeg", linuxPath: linuxPath)
            ])
            agentHistory.append(msg)
        }
    }

    /// Waits for the user to finish a mid-action browser takeover.
    /// Called after `browserTabPool.execute(action:)` when `browserTakeoverActive` is true.
    /// Returns a fresh screenshot result after the user finishes, or nil on timeout.
    func waitForMidActionTakeover() async -> BrowserActionResult? {
        logger.info("[Takeover] Mid-action: pausing browser action for user takeover")

        // Start 5-minute timeout
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: 5 * 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                logger.info("[Takeover] Mid-action takeover timed out after 5 minutes")
                self.browserTakeoverActive = false
                if let c = self.midActionTakeoverContinuation {
                    self.midActionTakeoverContinuation = nil
                    c.resume()
                }
            }
        }
        self.takeoverTimeoutTask = timeoutTask

        // Suspend until the user finishes or timeout fires
        // [ContinuationDiag] (#181) This one DOES have a 5-minute timeout, so it
        // should always produce a matching "resumed" line. If a stall shows this
        // entering-without-resumed, the timeout task itself failed to fire —
        // which would point at Task.sleep being stretched (candidate 3) rather
        // than a plain deadlock.
        let diagStart = Date()
        logger.info("[ContinuationDiag] entering wait for midActionTakeover at \(Self.diagTimestamp(diagStart)) session=\(self.sessionId ?? "nil")")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.midActionTakeoverContinuation = continuation
        }
        logger.info("[ContinuationDiag] resumed midActionTakeover after \(Int(Date().timeIntervalSince(diagStart) * 1000))ms")

        // Clean up timeout — if cancel() is a no-op, the timeout already fired
        let timedOut = timeoutTask.isCancelled == false
        timeoutTask.cancel()
        self.takeoverTimeoutTask = nil

        logger.info("[Takeover] Mid-action: resumed (timedOut=\(timedOut))")

        // Take a fresh screenshot so the agent sees the user's changes
        let screenshotInput = BrowserActionInput(
            action: .screenshot, url: nil, selector: nil, text: nil,
            coordinateX: nil, coordinateY: nil, direction: nil, amount: nil,
            script: nil, userAgent: nil, maxDepth: nil, tabId: nil
        )
        if let result = try? await browserTabPool.execute(action: screenshotInput) {
            return result
        }
        return nil
    }

    /// Called when the user dismisses the browser takeover sheet.
    func resumeFromBrowserTakeover() {
        browserTakeoverActive = false
        // Cancel mid-action timeout
        takeoverTimeoutTask?.cancel()
        takeoverTimeoutTask = nil
        // Resume mid-action continuation if active
        if let c = midActionTakeoverContinuation {
            midActionTakeoverContinuation = nil
            c.resume()
        }
        // Resume between-turn continuation if active
        if let c = takeoverContinuation {
            takeoverContinuation = nil
            c.resume()
        }
    }

    func stopCurrentCommand() {
        // A tool can be in several cancellable states:
        //   - one or more live iSH processes (runningCommandPids non-empty),
        //   - a pre-execution delay countdown (toolDelayWaitActive),
        //   - an in-flight browser_use load (a tab is mid-navigation).
        // Any of these is a valid stop target. [T-ios-browser-tool-stop-button]
        // Browser tools don't go through iSH, so without the hasLoadingTab arm
        // the per-bubble stop button was a NOOP for a hung `navigate` — it bailed
        // here because runningCommandPids was empty. Bail only when NONE apply,
        // so random taps don't poison the flag for a future real invocation.
        let browserLoading = browserTabPool.hasLoadingTab
        guard !runningCommandPids.isEmpty || toolDelayWaitActive || browserLoading else { return }
        commandCancelledByUser = true
        // Stop any in-flight browser page loads. stopLoading() resolves the
        // manager's navigationContinuation, so the awaited browserTabPool
        // .execute(action:) returns and the hung tool call completes.
        if browserLoading {
            let n = browserTabPool.stopAllLoading()
            logger.info("⏹️ stopCurrentCommand — stopped \(n) loading browser tab(s)")
        }
        // Stop ALL currently running shells — concurrent tool execution
        // can have many in flight at once and a stop tap should cancel
        // the entire batch. [T-concurrent-tools 2026-05-25]
        if !runningCommandPids.isEmpty {
            // [T-shell-stop-blocked-by-actor] SYNCHRONOUS and nonisolated —
            // deliberately not `Task { await …stopCurrentCommand() }`.
            //
            // That form has to queue on the coordinator actor, and the case
            // Stop exists for is exactly when the coordinator is stuck: a
            // guest process wedged on iSH's global `pids_lock` blocks the
            // actor, so the kill request sat in the queue behind the very
            // thing it was meant to kill. Field crash 2026-08-23 20:11 shows
            // no `Coordinator stopping command` line at all — the user
            // pressed Stop and the code never ran.
            //
            // Killing needs nothing from the actor but the pid, which is
            // mirrored under a lock, so this runs right here on the caller.
            // [P1-5] 只杀本会话：以前不传 sessionId，点一个对话的停止会把兄弟
            // 会话里正在跑的命令一起杀掉。
            let killed = ISHExecutionCoordinator.stopAllNonisolated(sessionId: sessionId)
            logger.info("⏹️ stopCurrentCommand — signalled \(killed) shell pid(s)")
        }
        runningCommandPids.removeAll()
        commandStartTime = nil
    }

    func clearChat() {
        // [S10] Snapshot first: the DB deletes below are awaited, and if
        // they do not land the UI rows + history go back from this snapshot
        // instead of the cleared transcript silently resurrecting on the
        // next reload with no error (same pattern as deleteSingleMessage).
        // `messages` holds ChatMessage objects (a class) — the snapshot
        // shares them, which is safe: clear/restore only add/remove array
        // entries, never mutate a message in place. agentHistory /
        // toolSnapshots / cachedLatestMarker are value types, so their
        // snapshots are full copies.
        let snapshotMessages = messages
        let snapshotHistory = agentHistory
        let snapshotToolSnapshots = toolSnapshots
        let snapshotMarker = cachedLatestMarker

        messages.removeAll()
        agentHistory.removeAll()
        toolSnapshots.removeAll()
        errorMessage = nil
        cachedLatestMarker = nil
        toolLoopDetector.reset()

        if let sessionId {
            let sid = sessionId
            Task { await ISHExecutionCoordinator.shared.sessionDidTerminate(sessionId: sid) }
            BrowserUseOffloadBridge.releasePool(forSession: sid)
            // [S10] The DB deletes are awaited, not fire-and-forget, and
            // the truncation guard stays up until they land: a reload
            // landing in the window would otherwise rebuild `messages`
            // from a snapshot taken before the commit and resurrect the
            // cleared transcript. The flag is set synchronously here
            // (same pattern as deleteSingleMessage) and cleared inside
            // the Task after the writes; reloadMessagesFromDB also
            // re-checks the flag after its loadMessages await.
            isTruncatingForRetry = true
            Task { @MainActor [weak self] in
                let messagesOk = await ChatStore.shared.deleteMessages(sessionId: sid)
                let markersOk = await ChatStore.shared.deleteCompactMarkers(sessionId: sid)
                guard let self else { return }
                if messagesOk {
                    // [P-22] 「清空」要连会话文件一起删。新会话引导卡写着这些目录
                    // "wiped when the session ends"，但这里只删了 DB 行 ——
                    // workspace/attachments/offloads/browser 全留着。
                    // 走 SessionTeardown 的同一个删除函数（内含 BrowserTabPool 清理），
                    // 保证跟删会话的行为一致。
                    // Only after the messages DELETE landed: deleting the
                    // files first would leave restored messages pointing at
                    // files that no longer exist if the DB write failed.
                    SessionTeardown.deleteSessionFiles(sid)
                }
                if !messagesOk {
                    self.restoreClearedChat(
                        messages: snapshotMessages,
                        agentHistory: snapshotHistory,
                        toolSnapshots: snapshotToolSnapshots,
                        marker: snapshotMarker
                    )
                    self.errorMessage = AppLocalized("Couldn't clear this conversation — your messages are still here. Please try again.")
                } else if !markersOk {
                    // Markers-only failure: nothing to restore (the
                    // transcript is genuinely gone, so the marker's anchor
                    // is gone and the marker stays dropped) and nothing
                    // the user can act on — the visible clear succeeded.
                    // The failure is logged in ChatStore; a stale marker
                    // row cannot leak content because its anchor rows no
                    // longer exist.
                    logger.warning("[ClearChat] compact markers DELETE did not land — transcript is gone, marker stays dropped")
                }
                self.isTruncatingForRetry = false
            }
        }
    }

    /// [S10] Undo a clear whose messages DELETE did not land: put the UI
    /// rows, history, tool snapshots and compact marker back instead of
    /// leaving the user believing the chat is cleared while the DB still
    /// holds it (it would come back on the next reload anyway, with no
    /// error shown). Same honesty rule as Batch 6's S7 session delete and
    /// deleteSingleMessage's restoreSingleDelete. Entries already present
    /// (a send — or a reload that slipped past the flag — landing during
    /// the clear window) are skipped, and the snapshot goes back in front
    /// of them, so a concurrent send cannot duplicate or reorder the
    /// transcript. The marker goes back only together with the transcript:
    /// its anchor lives in the restored rows.
    /// Note: the keep-alive snapshot is NOT restored — nil-ing
    /// cachedLatestMarker during the clear already dropped it (S12), and
    /// the next warmup simply uses the live (restored) history instead of
    /// replaying the pre-clear copy. No message content is lost.
    private func restoreClearedChat(messages snapshotMessages: [ChatMessage], agentHistory snapshotHistory: [AgentMessage], toolSnapshots snapshotToolSnapshots: [ToolSnapshotItem], marker snapshotMarker: CompactMarker?) {
        let existingMessageIds = Set(messages.map { $0.id })
        let missingMessages = snapshotMessages.filter { !existingMessageIds.contains($0.id) }
        messages = missingMessages + messages
        let existingHistoryIds = Set(agentHistory.compactMap { $0.dbMessageId })
        let missingHistory = snapshotHistory.filter { entry in
            guard let dbId = entry.dbMessageId else { return true }
            return !existingHistoryIds.contains(dbId)
        }
        agentHistory = missingHistory + agentHistory
        let existingSnapshotIds = Set(toolSnapshots.map { $0.id })
        let missingSnapshots = snapshotToolSnapshots.filter { !existingSnapshotIds.contains($0.id) }
        toolSnapshots = missingSnapshots + toolSnapshots
        if let marker = snapshotMarker, cachedLatestMarker == nil {
            cachedLatestMarker = marker
        }
        if !transitionSuspended { objectWillChange.send() }
        logger.warning("[ClearChat] DB delete did not land — restored \(missingMessages.count) messages + \(missingHistory.count) history entries")
    }

}
