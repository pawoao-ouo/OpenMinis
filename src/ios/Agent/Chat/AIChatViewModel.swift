import AVFoundation
import Combine
import CryptoKit
import Foundation
import ImageIO
import SQLite3
import UIKit
import os.log

private let logger = AppLogger(category: "AIChatVM")

// MARK: - View Model

@MainActor
/// Posted when local stores were reloaded from outside the current view
/// (backup restore, debug RPC). List and chat views re-read their data.
extension Notification.Name {
    static let localStoresDidChange = Notification.Name("localStoresDidChange")
}

final class AIChatViewModel: ObservableObject, SpeechControlling {

    /// Maximum characters returned in a single tool result to the model
    // [P1-1] 真正的数字在 ISHCommandLimits；这里只是给老调用点留的名字。
    static let kMaxToolResultChars = ISHCommandLimits.toolResultCharLimit

    /// Maximum number of images retained in agent history when building the
    /// context sent to the model. Older images are replaced with a text
    /// placeholder (containing dimensions + byte size + persisted path) so
    /// they can be re-viewed via the `read_image` tool.
    static let kImageContextKeepCount = 20

    // MARK: - Image byte budgets (T-imgsize-13b7d81c)
    //
    // Anthropic rejects requests whose total inline image payload exceeds
    // 30 MB ("Downloaded image content cannot exceed 30MB" — the 30 MB
    // applies to decoded image bytes, NOT the base64-inflated wire form,
    // so we budget in raw bytes too). Other providers have similar but
    // undocumented caps. We enforce a tighter, pre-encoding budget so the
    // request never reaches the wire too big:
    //
    //   - Per image: 5 MB after JPEG re-encode. The Anthropic SDK's own
    //     per-image soft hint; well under the 30 MB request cap and
    //     ensures a single huge photo can't gobble the whole budget.
    //     Anything bigger runs the compressor ladder (smaller max edge +
    //     lower JPEG quality) until it fits or until we've shrunk it
    //     past readability.
    //   - Per message: 25 MB cumulative across all inlined images.
    //     Leaves ~5 MB headroom under Anthropic's 30 MB request cap for
    //     other parts of the payload (tool results, prior message
    //     attachments echoed back, etc.).
    //   - Above the message cap, additional images are dropped to a text
    //     placeholder (same fallback the count cap already uses).

    /// Hard ceiling per single image after compression. Matches the
    /// Anthropic SDK's per-image hint; well below the 30 MB request cap.
    static let kPerImageMaxBytes = 5 * 1024 * 1024

    /// Hard ceiling across all inlined images in one user message.
    /// 5 MB under Anthropic's 30 MB request cap, leaving headroom for
    /// tool results and prior-turn attachments still in context.
    static let kMessageImageMaxBytes = 25 * 1024 * 1024

    /// Hard ceiling on cumulative inline-image bytes across the FULL
    /// request body (all messages, all tool results). When a long
    /// session accumulates browser screenshots + attachments + read_image
    /// results past this cap, gpt-5.5 via factory.pub silently returns
    /// 200 + empty SSE + `finish_reason=stop` and the client treats the
    /// empty turn as completion (T-request-imgsize). Eldest images are
    /// elided to text placeholders here.
    static let kRequestImageMaxBytes = 25 * 1024 * 1024

    /// Hard ceiling on agent loop iterations within a single user turn.
    /// Backstop against runaway tool-call cycles that slip past
    /// `ToolLoopDetector` (e.g. visited args/results vary just enough to
    /// dodge the global circuit breaker). On reaching the limit the loop
    /// finalizes as resumable — see runAgentLoop's tail — so the user gets
    /// an inline explanation + Resume affordance rather than an unbounded
    /// runaway. Mirrors Android ChatViewModel.MAX_AGENT_TURNS.
    static let maxAgentTurns = 200
    /// [T-chat-auto-compact-inloop] Max in-loop auto-compactions per single
    /// user turn. Beyond this the loop stops as exhausted rather than
    /// compacting endlessly (which would defeat the maxAgentTurns backstop).
    static let maxInLoopCompactions = 3

    /// [StreamDiag] (#181) Monotonic counter tagging each outbound streaming
    /// request so the stall watchdog's log line can be correlated with the
    /// request it belongs to. Main-actor isolated (the whole class is), so the
    /// `&+=` bump needs no additional synchronization. Diagnostics only —
    /// nothing reads this for control flow.
    static var diagRequestSeq: UInt64 = 0

    /// Short unique ID for this ViewModel instance (for debugging lifecycle).
    let vmInstanceId = UUID().uuidString.prefix(6)

    /// [T-deferred-sync-reload] Set to true when a
    /// `.localStoresDidChange` notification fires WHILE
    /// `isProcessing == true`. The `$isProcessing` sink drains it on
    /// the false-edge by replaying exactly one `reloadMessagesFromDB`
    /// so the user sees the post-send DB state without waiting for the
    /// next 60s sync timer.
    var pendingSyncReloadOnIdle = false


    /// Cancellable for tracking `isProcessing` → `SessionActivityTracker`.
    private var activityTrackingCancellable: AnyCancellable?
    private var captureSuppressCancellable: AnyCancellable?
    private var mediaPreemptCancellable: AnyCancellable?
    /// [T-system-voice-off 09-12] Subscribes to .ttsQueueDrainedSilently (see init).
    private var queueDrainedCancellable: AnyCancellable?
    /// Observer for font-size changes to invalidate cached attributed strings.
    private var fontChangeObserver: Any?
    /// Observer for backup-restore changes to reload messages.
    private var syncChangeObserver: Any?
    /// Observer for group binding changes to update in-memory context limit.
    /// Observer that stamps the background-entry date for the tool-bg-suspended hint.
    private var backgroundEntryObserver: Any?
    /// [T-tool-bg-suspended-hint] Observer firing on foreground return; stamps
    /// still-running browser tool blocks that have spanned a background period
    /// and exceeded the long-run threshold so the chat capsule can hint at the
    /// likely background slowdown. In-memory only (not persisted).
    private var bgHintForegroundObserver: Any?
    private var snapshotForegroundObserver: Any?
    private var detachedLoopEndObserver: Any?
    /// Timestamp of the most recent background-entry, used to detect that a
    /// long-running browser task actually spanned a background period.
    private var bgHintBackgroundEntryDate: Date?
    /// A browser tool running longer than this when the app returns to the
    /// foreground (after having been backgrounded) gets the suspension hint.
    private static let bgHintBrowserThreshold: TimeInterval = 5 * 60

    init() {
        logger.info("🔄SESSION [vm=\(self.vmInstanceId)] init — new AIChatViewModel created")

        fontChangeObserver = NotificationCenter.default.addObserver(
            forName: .fontSettingsMessageBaseChanged, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.invalidateAttributedStringCaches() }
        }


        // [T-tool-bg-suspended-hint] On foreground return, flag any still-running
        // browser tool that spanned the background period and has now exceeded the
        // long-run threshold — the WebView/JS is likely throttled or stalled while
        // backgrounded, so the capsule surfaces the "enable enhanced background"
        // hint. In-memory only; mirrors the BackgroundInterruptionTracker gate
        // (skip when enhanced background is already effective).
        bgHintForegroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.lastForegroundEntryAt = Date()
                self.markLongBackgroundBrowserTasks()
            }
        }

        // [T-bka-audio-dead-expiry] Hold a finite background task for the WHOLE
        // background period while this turn is processing; it gives the silent
        // audio watchdog time to revive before iOS suspends us. Idempotent:
        // beginBackgroundProcessing no-ops when a grant is already held.
        backgroundLifecycleObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.lastBackgroundEntryAt = Date()
                if self.isProcessing {
                    self.beginBackgroundProcessing()
                    // [T-bka-interrupted-draft] Last reliable moment before the
                    // process may be suspended: write the partial reply down.
                    await self.flushStreamingDraft(reason: "didEnterBackground", force: true)
                }
            }
        }

        // [T-bka-bg-resume] A failure classified while still backgrounded is
        // resumed here, once the app is genuinely active again.
        autoResumeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.lastForegroundEntryAt = Date()
                self.scheduleAutoResumeIfActive()
            }
        }

        // [T-ios-bg-blocks-lost] On foreground return, replay the deferred
        // snapshot rebuild if isProcessing went false while backgrounded.
        // When the app is in background with streamingUIUpdatesSuspended=false,
        // bind4b may call applySnapshot but UIKit can silently drop or
        // incompletely apply UICollectionView diffs while not in .active.
        // The isProcessing didSet sets needsSnapshotReloadOnResume=true for
        // this case, but clearStreamingUIUpdatesSuspended won't fire (the
        // flag was never set). This observer is the missing trigger.
        // [T-ios-bg-blocks-lost] Replay the deferred snapshot rebuild when the
        // app returns to .active. Uses didBecomeActiveNotification (not
        // willEnterForegroundNotification) because the deferred path triggers
        // for BOTH .background and .inactive states — inactive→active is
        // common (e.g. Control Center swipe, notification shade pull) and
        // willEnterForeground only fires from background, missing the
        // inactive case entirely.
        snapshotForegroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                // [T-blockslost-defensive defect ②] Gate on being the
                // CURRENTLY-DISPLAYED session. This observer was written
                // (02970b7b) when the flag could only mean suspended /
                // backgrounded — cases where foreground-return implies this
                // VM's view is mounted. b5f6a1e1 later added the
                // "no subscriber" deferral (user viewing ANOTHER session):
                // for that case a foreground-return must NOT consume the
                // flag — the replay signal would fire with no CollectionView
                // subscriber bound and be lost, starving
                // consumeDeferredSnapshotIfNeeded (the in-app switch-back
                // path) of the flag it exists to consume.
                let sid = self.sessionId
                let gatePassed = (sid != nil && Self.activeSessionId == sid)
                let needsFlag = self.needsSnapshotReloadOnResume
                logger.info("[BlocksLost] didBecomeActive gate sid=\(sid?.prefix(8) ?? "nil") vm=\(self.vmInstanceId) activeSessionId=\(Self.activeSessionId?.prefix(8) ?? "nil") gatePassed=\(gatePassed) needsFlag=\(needsFlag)")
                guard needsFlag else { return }
                guard gatePassed else {
                    // Keep the flag: the user is on another session; the
                    // onAppear-reuse path consumes it when they switch back.
                    return
                }
                self.needsSnapshotReloadOnResume = false
                let totalBlocks = self.messages.reduce(0) { $0 + $1.blocks.count }
                let lastBlocks = self.messages.last?.blocks.count ?? 0
                logger.info("[BlocksLost] REPLAY retrySnapshot — app became active. sid=\(sid?.prefix(8) ?? "nil") totalBlocks=\(totalBlocks) lastMsgBlocks=\(lastBlocks) msgCount=\(self.messages.count)")
                self.retrySnapshotReloadSignal.send()
            }
        }

        // [T-ios-detached-vm-loop-end] When the agent loop finishes on a
        // detached VM (user navigated away mid-loop, or VM was evicted and
        // recreated), that VM posts .sessionAgentLoopDidEnd. The currently-
        // displayed VM for the same session picks it up here and reloads
        // from DB so the final tool results / assistant text appear.
        detachedLoopEndObserver = NotificationCenter.default.addObserver(
            forName: .sessionAgentLoopDidEnd, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self, let sid = self.sessionId else { return }
            guard let notifSid = notification.object as? String, notifSid == sid else { return }
            guard Self.activeSessionId == sid else { return }
            guard !self.isProcessing else { return }
            logger.info("[BlocksLost] DETACHED reload — agent loop ended on another VM, reloading. sid=\(sid.prefix(8)) vm=\(self.vmInstanceId)")
            Task { @MainActor in
                await self.reloadMessagesFromDB(reason: "detachedVMLoopEnd")
            }
        }

        syncChangeObserver = NotificationCenter.default.addObserver(
            forName: .localStoresDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, let sid = self.sessionId else { return }
            // Only the foreground-visible VM reacts. ViewModelCache holds
            // every session the user has ever opened in this launch, and
            // each instance is a notification subscriber — without this
            // gate, one inbound batch fans out into N concurrent
            // reloadMessagesFromDB calls, each of which loadMessages-es
            // its session (potentially thousands of rows + JSON decode).
            // The hidden VMs catch up on their own via the
            // AIChatView.onAppear REUSING branch, which already does the
            // same hash+count comparison before reloading.
            if Self.activeSessionId != sid { return }
            // [T-deferred-sync-reload] If a send is in flight, don't
            // reload mid-stream — that would re-snapshot messages and
            // could clobber the streaming assistant block / hide the
            // "Minis is thinking" indicator. Flip a flag instead; the
            // $isProcessing observer below picks it up and replays one
            // reload as soon as the send completes.
            if self.isProcessing {
                self.pendingSyncReloadOnIdle = true
                logger.info("[ReloadTrace] DEFER reason=localStoresDidChange sid=\(sid.prefix(8)) isProcessing=true — will reload on idle")
                return
            }
            Task { @MainActor in
                await self.reloadMessagesFromDB(reason: "localStoresDidChange")
            }
        }

        activityTrackingCancellable = $isProcessing
            .removeDuplicates()
            .sink { [weak self] processing in
                guard let self else { return }
                // Key selection:
                //   - Before the draft has a real session (sessionId == nil),
                //     fall back to draftId so the sidebar proxy row still
                //     reflects activity.
                //   - Once sessionId exists, use ONLY it; mixing in draftId
                //     caused leaks — ensureSession migrates draft→real but
                //     draftId stays set for sidebar UX, and a second send()
                //     would setActive(draftId) again while the first send's
                //     setInactive(sessionId) wasn't reliably paired.
                let activeKey: String
                if let sid = self.sessionId {
                    activeKey = sid
                } else if let did = self.draftId {
                    activeKey = did
                } else {
                    return
                }
                let src = "vm=\(self.vmInstanceId) isProcessing=\(processing)"
                logger.info("🔄SESSION [vm=\(self.vmInstanceId)] isProcessing=\(processing) key=\(activeKey) draftId=\(self.draftId ?? "nil") sessionId=\(self.sessionId ?? "nil")")
                if processing {
                    SessionActivityTracker.shared.setActive(activeKey, source: src)
                    if let sid = self.sessionId {
                        Task {
                            if let session = await ChatStore.shared.getSession(sid),
                               let title = session.title, !title.isEmpty {
                                await MainActor.run {
                                    SessionActivityTracker.shared.updateSessionTitle(sid, title: title)
                                }
                            }
                        }
                    }
                    // [T-ios-session-running-shows-pause-badge] Starting/resuming
                    // a loop means this session is no longer paused — drop any
                    // stale ⏸ immediately, independent of the canResume didSet
                    // (which only fires on a value transition and can miss a queue
                    // entry seeded by the launch reconcile or a prior VM).
                    if let sid = self.sessionId {
                        SessionBadgeStore.shared.remove(.paused, for: sid)
                    }
                    // [T-ios-ipad-sidebar-spinner-stale-after-resend] Re-assert
                    // the draft→real alias on every activation. On iPad the
                    // sidebar keeps showing the new chat's row under its DRAFT
                    // id (ContentView.displaySessions builds a proxy with
                    // id=draftId so List(selection:) stays valid), and that row
                    // reads `isActive(draftId)`. The alias was registered once at
                    // draft→real migration, but `setInactive(real)` CLEARS it
                    // (it drops aliases pointing at a now-inactive session). So
                    // after the first stop the alias is gone; a resend calls
                    // setActive(real) but the sidebar proxy — still keyed by
                    // draftId — no longer resolves, and its spinner never spins
                    // again until the user navigates away (which collapses the
                    // proxy to the real id). Re-registering the alias here on
                    // each true-transition keeps the draft-keyed row in sync.
                    if let did = self.draftId, did != activeKey, self.sessionId != nil {
                        SessionActivityTracker.shared.setDraftAlias(draft: did, real: activeKey)
                    }
                } else {
                    SessionActivityTracker.shared.setInactive(activeKey, source: src)
                    // [T-ios-session-completed-badge-not-cleared] The loop just
                    // stopped. If it didn't stop in a resumable state, the session
                    // completed normally — clear any ⏸ that lingers. The canResume
                    // didSet handles the true→false transition, but a turn that
                    // finished with canResume ALREADY false (the common completion
                    // path: line ~4044 sets false even when it was false → no
                    // didSet) leaves a stale badge (seeded by reconcile / a prior
                    // VM) untouched. Gating on !canResume preserves a genuine
                    // interruption (Stop / bg-suspend) that ends the loop with
                    // canResume=true — that badge must stay.
                    if !self.canResume, let sid = self.sessionId {
                        SessionBadgeStore.shared.remove(.paused, for: sid)
                    }
                    // Safety net: if the draft id ever ended up in the tracker
                    // (e.g. from a prior send() that started before ensureSession
                    // returned), scrub it on this transition too so it can't
                    // orphan.
                    if let did = self.draftId, did != activeKey {
                        SessionActivityTracker.shared.setInactive(did, source: src + " (stray draftId)")
                    }
                    self.browserTabPool.releaseAllTabs()
                    // [T-deferred-sync-reload] Drain any reloads that
                    // arrived during the send so the UI catches up with the DB
                    // now that the stream finished.
                    if self.pendingSyncReloadOnIdle, let sid = self.sessionId {
                        self.pendingSyncReloadOnIdle = false
                        logger.info("[ReloadTrace] DRAIN reason=isProcessing→false sid=\(sid.prefix(8)) — replaying deferred reload")
                        Task { @MainActor in
                            await self.reloadMessagesFromDB(reason: "deferredSyncReloadOnIdle")
                        }
                    }
                }
            }

        // When the mic starts capturing, immediately silence any in-progress
        // reply TTS (capture and playback are mutually exclusive — no echo). New
        // speech is already suppressed by `canSpeakNow`; this stops the current
        // System utterance too (the cloud queue is stopped by the panel).
        captureSuppressCancellable = VoiceModePreference.shared.$isCapturing
            .removeDuplicates()
            .sink { [weak self] capturing in
                if capturing { self?.stopSpeech() }
            }

        // A media attachment preempted reply TTS — stop the System synthesizer
        // (cloud queue already stopped by the coordinator). Don't auto-resume.
        mediaPreemptCancellable = NotificationCenter.default            .publisher(for: AudioSessionCoordinator.replyTTSPreemptedNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                if self.speechSynthesizer.isSpeaking {
                    self.speechSynthesizer.stopSpeaking(at: .immediate)
                }
                // [B09-N03 2026-10-22] A voice message arriving mid-read-aloud
                // silently killed the read with nothing said. Say it, and say
                // it's resumable — the text is still in the chat.
                let wasReading = self.isReadingAloud
                self.isReadingAloud = false
                self.speechPaused = false
                if wasReading {
                    MinisToast.show(AppLocalized("AI voice replies took over — read-aloud stopped."),
                                    systemImage: "speaker.slash")
                }
            }

        // [T-system-voice-off 09-12] 修复审查问题4: the cloud TTS queue drained
        // with zero usable candidates (System voice OFF + no service/group).
        // Nothing will ever play — settle the reading state + toast the gap so
        // it isn't a silent nothing (胶囊不挂"朗读中").
        queueDrainedCancellable = NotificationCenter.default
            .publisher(for: .ttsQueueDrainedSilently)
            .sink { [weak self] _ in
                guard let self, self.isReadingAloud else { return }
                self.isReadingAloud = false
                self.speechPaused = false
                AudioSessionCoordinator.shared.end(.replyTTS)
                self.syncSpeechStateToGlobal()
                MinisToast.show(AppLocalized("No voice available — add a TTS service or voice group, or allow System voice in Settings."),
                               systemImage: "speaker.slash")
            }

        ChatCodeBlockEditRouter.current = self
    }

    deinit {
        if ChatCodeBlockEditRouter.current === self {
            ChatCodeBlockEditRouter.current = nil
        }
        let vmId = vmInstanceId
        // Snapshot tracker-relevant state at deinit so we can spot leaks: if
        // isProcessing was still true when the vm is about to die, the
        // corresponding sessionId/draftId keys will remain stuck in
        // `SessionActivityTracker.activeSessions` because the `$isProcessing`
        // sink won't fire once self is gone. Fields are MainActor-isolated
        // and deinit is nonisolated; `_deinitSnapshot` is updated on the
        // main actor during normal flow so we can read it here safely.
        logger.info("🔄SESSION [vm=\(vmId)] deinit lastKnown: \(self._deinitSnapshot)")
        if let observer = fontChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = syncChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = backgroundEntryObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = bgHintForegroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = snapshotForegroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = detachedLoopEndObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        // [AUD-P1A] The speech synthesizer dies with this VM, so its delegate
        // will never fire finishSystemSpeechIfIdle. Release any residual
        // reply-TTS intent; end() is membership-guarded, so this is a no-op
        // when speech already ended cleanly. (deinit is nonisolated, so the
        // end runs as a MainActor task capturing only singletons — never self.)
        //
        // [P3-6] That Task hops one MainActor tick, and a new VM can begin
        // (.replyTTS) inside that tick — an unconditional end() would then
        // remove the NEW read-aloud's intent (duckDepth 1→0, music resumes
        // mid-read). So the end is guarded at execution time, not at deinit
        // time: release only when no live owner of the intent remains. The
        // owners are the read-aloud slot (VoiceOutputState.activeController —
        // weak, so it is already nil once this VM is gone and non-nil once a
        // new VM has taken over; speakText registers BEFORE it begins, so the
        // check cannot run between a takeover's register and its begin) and
        // the cloud player (isPlaying/isSynthesizing — the player begins the
        // intent itself at unit start and releases it on drain/stop).
        // Known gap, not covered by this guard: the Settings preview players
        // (TTSPreviewPlayer, SystemVoicePreviewPlayer, SpeechPreviewPlayer)
        // hold .replyTTS without registering activeController and without
        // going through VoiceOutputPlayer. The two singletons keep playing
        // after their view closes, so "tap preview, close Settings, exit
        // chat within a few seconds of audio" can still lose the preview's
        // intent here — the old unconditional end did exactly the same, so
        // this is not a regression, only a narrower claim than "no live owner".
        // A synchronous end is not the fix: end() is MainActor-isolated
        // (AudioSessionCoordinator is @MainActor) and assumeIsolated in
        // deinit would trap on an off-main-thread release.
        Task { @MainActor in
            guard VoiceOutputState.shared.activeController == nil,
                  !VoiceOutputPlayer.shared.isPlaying,
                  !VoiceOutputPlayer.shared.isSynthesizing else { return }
            AudioSessionCoordinator.shared.end(.replyTTS)
        }
    }

    /// [T-tool-bg-suspended-hint] On foreground return, mark still-running
    /// browser tool blocks that spanned the just-ended background period and
    /// have now run longer than `bgHintBrowserThreshold`. Skips entirely when
    /// enhanced background is already effective (nothing to suggest) — same
    /// gate as the BackgroundInterruptionTracker banner. In-memory only.
    @MainActor
    func markLongBackgroundBrowserTasks() {
        defer { bgHintBackgroundEntryDate = nil }
        guard let _ = bgHintBackgroundEntryDate else { return }
        guard !BackgroundKeepAliveManager.shared.enhancedBackgroundConfigured else { return }
        let now = Date()
        for msg in messages where msg.role == .assistant {
            for block in msg.blocks {
                guard case .browserTool = block.kind else { continue }
                guard case .running = block.toolStatus else { continue }
                guard let start = block.toolStartTime,
                      now.timeIntervalSince(start) > Self.bgHintBrowserThreshold else { continue }
                block.wasBackgroundSuspended = true
            }
        }
    }

    /// Clear all cached attributed strings so they re-render with the new font size.
    /// Called by the coordinator before reconfiguring cells to guarantee ordering.
    @MainActor
    func invalidateAttributedStringCaches() {
        for msg in messages {
            for block in msg.blocks {
                if block.cachedAttributedString != nil {
                    block.cachedAttributedString = nil
                }
            }
        }
        if !transitionSuspended { objectWillChange.send() }
    }

    // MARK: - Published State

    @Published var messages: [ChatMessage] = []
    /// [T-voice-input-mode-preference-ios] True when a voice session
    /// contributed to the CURRENT composition (set on recording start by any
    /// path: mic tap, quick action, preference auto-entry). Cleared whenever
    /// the composer empties, so send() can detect "composed without voice
    /// since the composer was last cleared" and flip the remembered
    /// input-mode preference back to "text".
    var voiceUsedInComposition = false
    /// [sticker-inline 12-03] 贴在输入栏里、还没发出去的贴纸。
    /// 以前 sendSticker 一按就立刻发，她没法「一边贴表情包一边说话」。
    /// 现在跟图片一样先挂在输入栏，发送/排队时拼进正文一起走。
    @Published var pendingSticker: StickerItem?

    @Published var inputText = "" {
        didSet {
            if inputText.isEmpty && !oldValue.isEmpty {
                voiceUsedInComposition = false
                #if DEBUG
                logger.info("🔑DRAFT [vm=\(self.vmInstanceId)] inputText CLEARED (was '\(String(oldValue.prefix(30)))') sessionId=\(self.sessionId ?? "nil") draftId=\(self.draftId ?? "nil") isProcessing=\(self.isProcessing)")
                #else
                logger.info("🔑DRAFT [vm=\(self.vmInstanceId)] inputText CLEARED (was \(oldValue.count)ch) sessionId=\(self.sessionId ?? "nil") draftId=\(self.draftId ?? "nil") isProcessing=\(self.isProcessing)")
                #endif
            }
            updateSlashMenuState()
            updateMentionMenuState()
            // [S19] Persist the unsent composer text as the user types, so a
            // draft switch / cache eviction / relaunch never loses it.
            // UserDefaults is a memory write + coalesced flush, so this is
            // cheap per keystroke.
            saveComposerDraft()
        }
    }

    /// [S19] Composer-draft persistence keys. A live session's draft is keyed
    /// by its session id; a still-draft (never sent) composer is keyed by its
    /// draft id AND mirrored to `latestDraft`, so the text survives the draft
    /// row disappearing from the list (switching away clears activeDraftId,
    /// so the same draft id is never re-opened — the latest mirror is the
    /// only way back to the unsent text). Internal (not private): the
    /// +Persistence extension and AIChatView also call these.
    static let composerDraftKeyPrefix = "minis.composerDraft."
    static let composerDraftLatestKey = "minis.composerDraft.latestDraft"

    /// [S19] Save the current composer text. A real session writes its own
    /// key and never touches the draft mirror (draftId is never cleared, so
    /// gating on sessionId is what keeps a promoted draft from polluting the
    /// mirror). A still-draft session mirrors to latestDraft so a fresh draft
    /// opened later can recover the text. The mirror is cleared at the
    /// promotion point (createSessionForDraft) and when a draft's composer
    /// is emptied — never while a real session is typing.
    func saveComposerDraft() {
        let text = inputText
        let defaults = UserDefaults.standard
        if let sessionId {
            defaults.set(text, forKey: Self.composerDraftKeyPrefix + sessionId)
            return
        }
        if let draftId {
            defaults.set(text, forKey: Self.composerDraftKeyPrefix + draftId)
        }
        if text.isEmpty {
            defaults.removeObject(forKey: Self.composerDraftLatestKey)
        } else {
            defaults.set(text, forKey: Self.composerDraftLatestKey)
        }
    }

    /// [S19] Restore a previously saved composer draft, if any. Only fills an
    /// empty composer — never overwrites text the user is already typing.
    /// The latestDraft mirror is only consulted while there is still no real
    /// session (a promoted draft must not resurrect old draft text into a
    /// live session's composer).
    func restoreComposerDraft() {
        guard inputText.isEmpty else { return }
        let defaults = UserDefaults.standard
        if let sessionId {
            if let saved = defaults.string(forKey: Self.composerDraftKeyPrefix + sessionId),
               !saved.isEmpty {
                inputText = saved
            }
            return
        }
        if let draftId,
           let saved = defaults.string(forKey: Self.composerDraftKeyPrefix + draftId),
           !saved.isEmpty {
            inputText = saved
            return
        }
        if let saved = defaults.string(forKey: Self.composerDraftLatestKey),
           !saved.isEmpty {
            inputText = saved
        }
    }
    /// Caret position (character offset) published by the input text view.
    /// Used by the `@` mention detector to locate the active token.
    @Published var inputCaret: Int = 0 {
        didSet {
            updateMentionMenuState()
            // If the caret arrived at the desired location, clear the pending
            // request so subsequent edits aren't forced back.
            if let p = pendingCaret, p == inputCaret {
                pendingCaret = nil
            }
        }
    }
    /// One-shot request to move the caret to a specific offset. Cleared once
    /// the text view publishes a matching caret position via `inputCaret`.
    @Published var pendingCaret: Int?
    /// Plain string capture of the vm state for diagnostic logging from deinit
    /// (which is nonisolated and can't touch @Published MainActor properties).
    /// Updated on every isProcessing flip and on send entry.
    nonisolated(unsafe) var _deinitSnapshot: String = "isProcessing=false session=nil draft=nil"

    @Published var isProcessing = false {
        didSet {
            _deinitSnapshot = "isProcessing=\(isProcessing) session=\(sessionId ?? "nil") draft=\(draftId ?? "nil")"
            if isProcessing && !oldValue {
                // Begin watching for main-thread hangs while streaming is
                // active. Captures a backtrace whenever the main runloop
                // doesn't drain for >1s, plus a snapshot of streamed text
                // around the stall, so we can confirm whether the 0x8BADF00D
                // watchdog lands inside _fillLayoutHole, SwiftUI Layout, or
                // elsewhere — and correlate with the content being rendered.
                StreamingHangLogger.shared.acquire(reason: "isProcessing=true session=\(sessionId ?? "nil")")
            } else if !isProcessing && oldValue {
                StreamingHangLogger.shared.release(reason: "isProcessing=false session=\(sessionId ?? "nil")")
                // [T-ios-ui-frozen-on-tool-while-loop-runs] Force one snapshot
                // re-apply from the CURRENT in-memory messages at loop end.
                //
                // Why this is needed: during a multi-turn agent loop, tool blocks
                // are appended to the EXISTING last-assistant ChatMessage. The
                // messages ARRAY doesn't change, so the Coordinator's `$messages`
                // sink never re-fires and the per-message block-count subscription
                // can miss the appends — the new tool capsules are in the data
                // model but never get cells. The loop-end full reload that should
                // rebuild them goes through `reloadMessagesFromDB`, which is held
                // by the post-stop SyncHold and then SKIP-LOADs (`hashSame=true`,
                // because the DB baseline already advanced as the loop persisted),
                // so it never repaints. Result: the UI froze on the last-rendered
                // capsule for minutes while many turns ran un-rendered.
                //
                // `retrySnapshotReloadSignal` already does exactly the right thing
                // — re-applies the diffable snapshot from `vm.messages` even when
                // the array identity is unchanged (its original use: in-place
                // block mutation on retry). It is a pure UI re-render from memory:
                // it does NOT touch the DB / reload / SyncHold, so it can't
                // overwrite unpersisted content. Idempotent (the snapshot diff is
                // a no-op when nothing changed).
                //
                // CRITICAL guard — only fire when FOREGROUND and not UI-suspended:
                // the Coordinator's applySnapshot does a synchronous
                // `layoutIfNeeded()` (cell creation + self-sizing) on the main
                // thread. For a large history that is heavy work; running it while
                // backgrounded risks the 0x8BADF00D background-render watchdog
                // SIGKILL that `streamingUIUpdatesSuspended` exists to prevent. If
                // the loop ends while suspended/backgrounded, the Coordinator
                // already has `hasPendingSnapshot=true` and the suspend-resume hook
                // (T-ios-ui-blocks-lost-suspend-resume) flushes it on the next
                // foreground transition — so we must NOT force-apply here. We only
                // cover the foreground case (the actual freeze: block-count sub
                // missed in-place appends with NO suspend involved). Also gated on
                // `!transitionSuspended` so a session-switch outgoing VM doesn't
                // poke a tearing-down view graph (same guard as the manual
                // objectWillChange.send sites).
                // [T-blockslost-defensive defect ③] The flag ASSIGNMENT is no
                // longer wrapped in the `!transitionSuspended` gate: setting
                // `needsSnapshotReloadOnResume` touches no view, so the gate —
                // which exists to keep view-graph pokes out of the 0.4s
                // session-switch animation window — was pure collateral here.
                // A loop that ended inside that window previously left NO flag
                // behind, so nothing ever replayed for it. The gate still
                // protects the only view-touching action (the immediate
                // signal send below), whose conditions are unchanged.
                let inTransitionWindow = transitionSuspended
                if !inTransitionWindow,
                   !streamingUIUpdatesSuspended,
                   UIApplication.shared.applicationState == .active,
                   let sid = sessionId, Self.activeSessionId == sid {
                    retrySnapshotReloadSignal.send()
                } else {
                    needsSnapshotReloadOnResume = true
                    let totalBlocks = messages.reduce(0) { $0 + $1.blocks.count }
                    let lastBlocks = messages.last?.blocks.count ?? 0
                    let reason: String
                    if streamingUIUpdatesSuspended {
                        reason = "suspended"
                    } else if UIApplication.shared.applicationState != .active {
                        reason = "backgrounded"
                    } else if let sid = sessionId, Self.activeSessionId != sid {
                        reason = "no subscriber (active=\(Self.activeSessionId?.prefix(8) ?? "nil"))"
                    } else {
                        reason = "transition window"
                    }
                    logger.info("[BlocksLost] DEFERRED retrySnapshot — \(reason) at loop end. sid=\(sessionId?.prefix(8) ?? "nil") vm=\(vmInstanceId) transitionWindow=\(inTransitionWindow) totalBlocks=\(totalBlocks) lastMsgBlocks=\(lastBlocks) msgCount=\(messages.count)")
                }
                // [T-ios-detached-vm-loop-end] When an agent loop finishes on
                // a VM that is NOT the currently-displayed one (user navigated
                // away mid-loop), the final DB writes are invisible to the
                // displayed VM. Post a notification so the active VM for this
                // session reloads from DB and picks up the new data.
                if let sid = sessionId, Self.activeSessionId != sid {
                    logger.info("[BlocksLost] DETACHED loop end — posting reload for sid=\(sid.prefix(8)) (active=\(Self.activeSessionId?.prefix(8) ?? "nil"))")
                    NotificationCenter.default.post(name: .sessionAgentLoopDidEnd, object: sid)
                }
            }
        }
    }
    /// [T-ios-group-pause-badge-restamp] Set only while a load / pre-warm is
    /// flipping `canResume` because the persisted tail STILL looks interrupted —
    /// i.e. the session was already paused and we are re-deriving that fact, not
    /// observing a new interruption. The `canResume` didSet reads this to decide
    /// whether the badge's entry timestamp may be overwritten. Not `@Published`:
    /// it is a transient annotation on the assignment, never UI state.
    /// Internal (not `private`) because the detecting site lives in the
    /// `+Persistence` extension, i.e. a different file.
    var isRedetectingInterruptedTail = false

    @Published var canResume = false {
        didSet {
            // [T-session-paused-badge-active-false-positive] Drive the session-
            // list PAUSED badge directly off canResume — the authoritative "this
            // session is interrupted (tap Resume)" flag and the single chokepoint
            // over every canResume setter. true → badge on; false (resumed / new
            // turn / completed) → badge off. Replaces the prior push at the
            // background-interruption point + clear-on-open, so a session merely
            // glanced at keeps its badge and a running/resolved session never
            // shows one. (Mirrors the Android canResume collector.)
            if oldValue != canResume, let sid = sessionId {
                if canResume {
                    // [T-ios-group-pause-badge-restamp] Only a REAL interruption
                    // re-stamps the badge's entry time. This didSet is the single
                    // chokepoint over every canResume setter, so it also fires
                    // when a load/pre-warm merely RE-DETECTS an old interrupted
                    // tail — that is not a new entry into the paused state, and
                    // re-stamping it there is what let a days-old pause keep
                    // looking "fresh" to the group card's 24h window forever.
                    // The detecting site sets `isRedetectingInterruptedTail`
                    // around its assignment; everything else is a live event.
                    SessionBadgeStore.shared.pushFront(
                        .paused, for: sid,
                        restamp: !isRedetectingInterruptedTail,
                        source: isRedetectingInterruptedTail ? .redetect : .push)
                } else {
                    SessionBadgeStore.shared.remove(.paused, for: sid)
                }
            }
            // [T-ios-cancel-reload-overwrite] reloadMessagesFromDB defers a
            // sync reload while `canResume` is true and the in-memory candidate
            // holds unpersisted interrupted content (so the reload can't
            // overwrite it). Once the interrupted state clears (Resume finished
            // / a normal turn completed and persisted everything), replay the
            // deferred reload so restored changes finally land.
            if oldValue && !canResume && pendingSyncReloadOnIdle, let sid = sessionId {
                // [T-ios-retry-usermsg-vanish] Don't replay the deferred reload
                // if canResume is being cleared as the FIRST step of a retry
                // truncation — the reload would race the in-flight
                // messages/DB truncation and can drop the retried user message
                // from the UI. Leave pendingSyncReloadOnIdle armed; the retry's
                // own completion (isProcessing→false) drains it safely.
                if isTruncatingForRetry {
                    logger.info("[ReloadTrace] SKIP reason=canResume→false sid=\(sid.prefix(8)) — retry truncation in progress; deferred reload stays armed")
                } else {
                    pendingSyncReloadOnIdle = false
                    logger.info("[ReloadTrace] DRAIN reason=canResume→false sid=\(sid.prefix(8)) — replaying deferred sync reload after interrupted state cleared")
                    Task { @MainActor [weak self] in
                        await self?.reloadMessagesFromDB(reason: "deferredAfterResumeCleared")
                    }
                }
            }
        }
    }
    @Published var isSuspended = false
    /// [T-ios-streamdiag-phantom-model] LEGACY FALLBACK DEFAULT — never
    /// written anywhere; permanently holds `.claudeHaiku45`. The real model
    /// selection flows through `activeEntryId` → `ProviderConfigStore`
    /// (see runAgentLoop). The only legitimate reads are `?? selectedModel`
    /// last-resort fallbacks when entry resolution fails (documented in
    /// +ToolDefinitions). NEVER log or display this as "the current model":
    /// the SSE stall diagnostics did exactly that, and a stall investigation
    /// was nearly pinned on claude-haiku-4-5 — a model the session never used.
    @Published var selectedModel: LLMModel = .claudeHaiku45
    @Published var isLoadingSession = false
    /// False until the FIRST loadSession() for this vm completes. Lets the view
    /// distinguish "entering the session, nothing rendered yet" (show the soft
    /// centered loading card) from every later reload — restore, compaction,
    /// stale-cache refresh — which must keep the unobtrusive spinner and never
    /// cover content the user is already reading. Not @Published on purpose: it
    /// only ever changes alongside isLoadingSession, whose publish already
    /// re-evaluates the view.
    var hasCompletedInitialLoad = false
    @Published var errorMessage: String?

    /// [T-ios-retry-keyboard] Marks the in-flight turn as one the user started
    /// by tapping Retry / Resume on an EXISTING failed message, rather than by
    /// sending something new.
    ///
    /// The auto-focus-after-reply observer keys off the `isProcessing` true→false
    /// edge, and a retry produces exactly that edge — so re-running an old
    /// failure looked identical to "a reply just finished" and popped the
    /// keyboard. That is wrong for a retry specifically: the user's gesture was
    /// "send this again", not "let me type", and the composer rising covers the
    /// error they are trying to read.
    ///
    /// Deliberately NOT "suppress focus whenever a turn fails": auto-focus at
    /// the moment a fresh send fails is existing, wanted behaviour. The
    /// distinction being drawn is the ORIGIN of the turn, not its outcome.
    ///
    /// Not @Published — the observer reads it synchronously inside the
    /// isProcessing handler, and publishing it would re-render the whole chat
    /// on every retry for no visual reason.
    var turnStartedByRetry = false
    /// [batch3 / W1A-17] agentHistory index where the CURRENT turn's entries
    /// begin. persistErrorInfo uses it to tell "this turn's assistant row"
    /// apart from a row left by a previous turn — without it the error hung
    /// off the previous turn's reply (a ghost banner on a good answer).
    /// Not @Published for the same reason as turnStartedByRetry.
    var currentTurnStartHistoryIndex = 0
    /// [batch4 / W2C-01] Tokens for the per-request fixed overhead (system
    /// prompt + tool definitions), refreshed every time the request is built
    /// (runAgentLoop). estimateContextTokens adds it on top of the history so
    /// capacity checks stop under-counting by thousands of tokens.
    /// Not @Published — read from estimation paths only.
    var lastRequestFixedTokens = 0
    /// [Phase 0] Per-section BPE ledger of the last prompt built by
    /// `buildTurnSystemPrompt` (base first, then turn fragments). Read by
    /// the usage sheet's breakdown section. Plain var, not @Published:
    /// the sheet re-renders off the VM's other published state during a turn.
    var lastBuiltPromptSections: [PromptSectionTokens] = []
    /// [Phase 0] The last request's token ledger (sections + tools + history
    /// as sent; interface total + thinking attach when the usage event
    /// lands). Read by the usage sheet's breakdown section. nil until the
    /// first stream call captures it.
    var lastRequestLedger: RequestLedger? = nil
    /// [F5] Model the fixed-overhead estimate above was computed for.
    /// send() recomputes the estimate when the model changed, so a model
    /// switch between turns does not leave the capacity check judging by
    /// the previous model's system prompt + tool schemas.
    private var lastFixedTokensModelId: String?

    /// [F5] Fixed per-request overhead (system prompt + tool schemas) in BPE
    /// tokens — the same recipe runAgentLoop uses every turn, extracted so
    /// the send-time capacity check can compute it BEFORE the first turn,
    /// when lastRequestFixedTokens is still 0.
    private func fixedTokenOverhead(systemPrompt: String, tools: [AgentToolDefinition]) -> Int {
        BPETokenizer.shared.countTokens(systemPrompt) + Self.toolDefinitionsTokens(tools)
    }

    /// [Phase 0] BPE tokens of the tool definitions as sent (name +
    /// description + parameter names/descriptions + 8 per tool for schema
    /// structure). Shared by the capacity check (fixedTokenOverhead) and the
    /// request ledger so the two never drift apart.
    static func toolDefinitionsTokens(_ tools: [AgentToolDefinition]) -> Int {
        var total = 0
        for tool in tools {
            total += BPETokenizer.shared.countTokens(tool.name)
            total += BPETokenizer.shared.countTokens(tool.description)
            for (pName, param) in tool.parameters {
                total += BPETokenizer.shared.countTokens(pName)
                total += BPETokenizer.shared.countTokens(param.description)
            }
            total += 8 // per-tool schema structural overhead
        }
        return total
    }

    /// [F5] Refresh the fixed overhead when it is stale: never computed (0)
    /// or computed for a different model. Cheap no-op otherwise. Called from
    /// send() before the capacity check; runAgentLoop refreshes every turn.
    private func refreshFixedTokenEstimateIfNeeded(model: LLMModel) {
        guard lastRequestFixedTokens == 0 || lastFixedTokensModelId != model.id else { return }
        lastRequestFixedTokens = fixedTokenOverhead(
            systemPrompt: buildTurnSystemPrompt(base: baseSystemPrompt, model: model),
            tools: makeAgentTools()
        )
        lastFixedTokensModelId = model.id
    }

    /// Transient banner / toast message for in-loop notices (e.g. "older
    /// N image(s) elided from request to fit 25MB budget"). Set by the
    /// request-level image budget pass when it had to drop history images;
    /// UI clears it after a short display window.
    @Published var transientNotice: String?
    @Published var autoRetryAttempt: Int = 0
    @Published var autoRetryCountdown: Int = 0
    /// Total attempts the CURRENT failure's ladder allows (5 normally, 10 when
    /// the upstream is throttling). The retry banner prints `n/this`, so the
    /// countdown never claims "6/5" after an upgrade to the long ladder.
    @Published var autoRetryBudget: Int = 0
    /// [T-ios-empty-after-toolresult-reminder] Guards the one-shot
    /// `<system-reminder>` retry when the server returns an empty response
    /// right after a tool result. Set the first time we inject the reminder in
    /// a given agent loop; if the reminder round is ALSO empty we report an
    /// error instead of injecting again — so it can never loop. Reset at the
    /// start of each agent loop (a fresh user turn).
    var didInjectEmptyToolReminderThisRun = false
    /// Incremented when a model fallback occurs so the UI can animate the model name change.
    @Published var fallbackTrigger: Int = 0
    /// Signal to trigger scroll-to-bottom in views (not @Published to avoid full view diff).
    let scrollToBottomSignal = PassthroughSubject<Void, Never>()
    /// Fired when the view model wants the composer to grab keyboard focus
    /// (e.g. after a `/skill` tap fills the input — the user expects to
    /// immediately type their question without an extra tap on the field).
    let requestComposerFocusSignal = PassthroughSubject<Void, Never>()
    /// Force scroll-to-bottom AND re-enable auto-scroll. Used only for explicit user actions
    /// (send, enqueue, session reuse) — NOT during streaming, so user scroll position is respected.
    let forceScrollToBottom = PassthroughSubject<Void, Never>()
    /// [用户发送必跳底] 用户真的发了一条消息（普通发送 / 排队发送 / 排队注入）。
    /// 和 scrollToBottomSignal 分开：那条流式出字也在用、必须尊重浏览态；
    /// 这条是明确的用户动作，不管当时在哪都要重新获取 pin 并跳到底。
    let userSentScrollSignal = PassthroughSubject<Void, Never>()
    /// Force scroll-to-top (first message). Used by the floating "scroll to
    /// first message" button — a counterpart to forceScrollToBottom that does
    /// NOT change auto-scroll mode (jumping to the top is always a browse action).
    let forceScrollToTop = PassthroughSubject<Void, Never>()
    /// Signal sent when a text block transitions from empty to non-empty content.
    /// The coordinator reconfigures the affected cell so UIHostingConfiguration
    /// re-measures its height (UIKit doesn't always trigger preferredLayoutAttributesFitting
    /// reliably when the SwiftUI body changes inside a UIHostingConfiguration).
    let blockContentFilledSignal = PassthroughSubject<(messageId: UUID, blockId: UUID), Never>()
    /// Content offset Y published on each scroll event (for debug jitter monitoring).
    let contentOffsetYSignal = PassthroughSubject<CGFloat, Never>()
    /// Content size height delta signal (for debug jitter monitoring).
    let contentSizeDeltaSignal = PassthroughSubject<CGFloat, Never>()
    /// Fired after a retry truncation to force the message list to re-apply its
    /// diffable snapshot. Needed because `retryFromToolBlock`'s sub-message path
    /// mutates `messages[i].blocks` in-place without changing the messages
    /// array count, so `$messages` won't fire a new value and the UIKit-backed
    /// `CollectionViewMessageListV3` (which doesn't observe `objectWillChange`)
    /// would otherwise keep showing the pre-cut block identifiers.
    let retrySnapshotReloadSignal = PassthroughSubject<Void, Never>()
    /// Whether the message list is scrolled near the bottom. Updated by CollectionViewMessageList.
    @Published var isNearBottom: Bool = true

    /// Whether the viewport is already at the very first user turn's top — i.e.
    /// the up-button ("scroll to previous turn") has nowhere further up to go.
    /// Drives ONLY the up-button's visibility (the down-button still keys off
    /// isNearBottom): once the user has walked all the way up, the up-button
    /// hides. Updated by CollectionViewMessageList on scroll/jump.
    @Published var isAtFirstTurn: Bool = false

    /// [ScrollDiag] View-layer record of a scroll-jump button's actual SwiftUI
    /// mount/unmount, so a ring dump (debug.scrollMetrics) can be diffed against
    /// the VM-side buttonsVisible. `up` picks which button; `visible` is true on
    /// appear, false on disappear. DEBUG-only; compiled out in Release.
    func recordScrollButtonRender(up: Bool, visible: Bool) {
        #if DEBUG
        ScrollMetricsRecorder.shared.record(
            kind: "btnRender",
            a: visible ? 1 : 0,
            pos: "\(up ? "up" : "down")-\(visible ? "appear" : "disappear") vmNearBottom=\(isNearBottom)")
        #endif
    }

    // Note: Stream throttle timestamps (lastTextDeltaFlush, lastFileWriteStreamUpdate,
    // lastToolInputStreamUpdate) are now local vars inside processStreamEvents().
    @Published var kernelStatus: KernelStatus = .notBooted
    /// [P-09] 本轮已经替模型翻过几次抽屉。上限防止模型反复输出 [翻:...] 打转。
    var stickerFlipsThisRun: Int = 0
    static let kMaxStickerFlips: Int = 2
    /// [P-21] 增强缓存开关。以前是纯内存 @Published，重启就回 false。
    /// 现在唯一真源是 UserDefaults 的 "enhancedCacheEnabled"：
    /// VM 是按会话缓存的（ViewModelCache），每个实例存一份本地副本会互相
    /// 覆盖 —— A 会话开着、切到 B 会话关掉，回到 A 就变成关。
    /// 所以读写都走同一个键，实例只是转发。
    /// 注意与 "enhancedCacheConfirmed" 区分：那个记的是「用户已同意多花钱」。
    static let enhancedCacheDefaultsKey = "enhancedCacheEnabled"

    var enhancedCacheEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.enhancedCacheDefaultsKey) }
        set {
            let old = UserDefaults.standard.bool(forKey: Self.enhancedCacheDefaultsKey)
            guard old != newValue else { return }
            UserDefaults.standard.set(newValue, forKey: Self.enhancedCacheDefaultsKey)
            objectWillChange.send()
        }
    }

    // MARK: - Compact State
    /// Whether the slash command menu should be shown.
    @Published var showSlashMenu = false
    /// Filter text after "/" in the input.
    @Published var slashFilter = ""
    /// Currently highlighted index in the slash menu (-1 = none selected).
    @Published var slashMenuSelectedIndex = -1
    /// Whether a compaction is in progress.
    @Published var isCompacting = false
    /// [10-20 醒醒] 本轮的时间感知片段缓存。每轮 runAgentLoop 开始时清空，
    /// 这样 fallback 重试不会重算出一个「隔了 0 分钟」。
    var cachedTimeAwarenessFragment: String?
    /// 缓存那份片段是按哪一版开关算的（见 AmbientSignal.revision）。
    var cachedRevision: Int = -1
    /// When true, shows a prompt asking user to compact before sending.
    @Published var showCompactBeforeSendPrompt = false
    /// [T-chat-auto-compact-opt-in] Global (cross-session) opt-in: when the
    /// context-capacity threshold fires, compact automatically instead of
    /// prompting — the same no-UI path shortcut sessions already use. Set
    /// from the confirm dialog's "Compact & Enable Auto-Compact" button or
    /// the "..." menu's Auto Compact toggle; persisted in UserDefaults so
    /// future conversations inherit it.
    @Published var autoCompactEnabled: Bool = UserDefaults.standard.bool(forKey: "autoCompactOnThreshold") {
        didSet {
            guard autoCompactEnabled != oldValue else { return }
            UserDefaults.standard.set(autoCompactEnabled, forKey: "autoCompactOnThreshold")
        }
    }
    /// When true, shows a prompt telling user to start a new session or clear chat.
    @Published var showContextExhaustedPrompt = false
    /// Message text held back while the compact-before-send prompt is shown.
    var pendingSendText: String?
    /// Attachments held back while the compact-before-send prompt is shown.
    var pendingSendAttachments: [InputAttachment] = []
    /// When true, skip the needsCompactBeforeSend check (used after compactAndSend to avoid loop).
    var skipCompactCheck = false
    /// [batch5-selfcheck 11-27 醒醒] 「让ai先想一下」的正文。
    /// 定稿经过三轮：第一版摘 SOUL 原话（喂答案），否掉；第二版问「我是谁」
    /// （会诱导表演、分裂成审视者与被审视者），否掉；第三版只问依据和对象，
    /// 并补「不确定也是一种判断，照实说」——避免给模型一个「没判断就不写」的卡死出口。
    ///
    /// 用中文：跟 userProfilePromptSection 的「提醒」段同一性质——都是短句敲醒，
    /// 不是说明书。提示词主体是英文，但敲醒类短句一直是中文（见 :1910）。
    static let promptSelfCheckFragment = """
    （开口前先看三样：我在跟谁说话，眼前这件事是什么，我这句是在推进它还是在往别处走。
    先有自己的判断再落笔，不确定也是一种判断，照实说。
    写完再过一遍：这句话换成随便谁来说，是不是一样。一样就重写。
    这些不用回答出来，让它们影响你怎么说就够了。）
    """

    /// When false, memory_write tool calls are skipped (returns "Memory disabled") in this session.
    @Published var memoryEnabled = true

    /// [batch5-selfcheck 11-27 醒醒] 「让ai先想一下」开关。
    /// 打开时在系统提示最末尾注入三句自审问话，防长对话人设漂移。
    /// 存 UserDefaults 按会话走，照 ai.voiceReplies 的先例。
    @Published var selfCheckEnabled = false

    // MARK: - Session Stats
    /// Accumulated streaming duration (seconds) for output token speed calculation.
    var sessionStreamDuration: TimeInterval = 0
    /// Total output tokens produced during streaming (for speed calculation).
    var sessionStreamOutputTokens: Int = 0
    /// Cumulative cache read tokens across all API calls in this session.
    var sessionCacheReadTokens: Int = 0
    /// Cumulative cache write (creation) tokens across all API calls in this session.
    var sessionCacheWriteTokens: Int = 0
    /// Cumulative input tokens (excl. cache) across all API calls in this session.
    var sessionInputTokens: Int = 0
    /// Cumulative output tokens across all API calls in this session.
    var sessionOutputTokens: Int = 0
    /// Cumulative reasoning/thinking tokens across all API calls in this
    /// session (a subset of sessionOutputTokens, shown separately).
    var sessionThinkingTokens: Int = 0

    /// Session-level token totals.
    var sessionTokenStats: (input: Int, output: Int, cacheRead: Int, cacheWrite: Int, context: Int, loopCount: Int, thinking: Int) {
        var context = 0
        var toolCalls = 0
        for msg in messages where msg.role == .assistant {
            if let u = msg.usage, u.latestContextTokens > 0 {
                context = u.latestContextTokens
            }
            for block in msg.blocks {
                switch block.kind {
                case .text, .info: break
                default: toolCalls += 1
                }
            }
        }
        let assistantCount = messages.filter({ $0.role == .assistant }).count
        return (sessionInputTokens, sessionOutputTokens, sessionCacheReadTokens, sessionCacheWriteTokens, context, max(toolCalls, assistantCount), sessionThinkingTokens)
    }

    /// Context window size of the current model (from models.dev or heuristic).
    /// Resolved via `resolveCurrentEntry()` so the UI shows the same window the
    /// send path and capacity checks use (availability re-routing included).
    var currentModelContextWindow: Int? {
        guard let entry = resolveCurrentEntry() else { return nil }
        return effectiveContextWindow(for: entry.model)
    }

    /// Whether the current model (or any model in the group) supports reasoning/thinking.
    ///
    /// Tri-state handling of `model.supportsReasoning`:
    /// - `true`  → supported
    /// - `false` → not supported
    /// - `nil`   → unknown (e.g. DeepSeek V4 fetched from `/v1/models`, which
    ///            returns no capability metadata). Treat as allowed so users
    ///            can still opt into thinking manually; sending the thinking
    ///            params to a non-reasoning model is generally a no-op on the
    ///            server side, whereas hiding the toggle on a reasoning-capable
    ///            model makes the feature unreachable.
    var currentModelSupportsReasoning: Bool {
        let store = ProviderConfigStore.shared

        // Try session binding first
        if let sid = sessionId, let binding = store.binding(for: sid) {
            return checkBindingSupportsReasoning(binding, store: store)
        }

        // No session yet — resolve from default group
        if let entry = resolveCurrentEntry() {
            return Self.entryAllowsReasoning(entry, store: store)
        }

        // Fallback: if user already set pending thinking, honor it
        return (pendingThinkingLevel ?? .off) != .off
    }

    var availableThinkingLevels: [ThinkingLevel] {
        // [T-thinking-levels-data-driven] Offer one option per DISTINCT wire
        // tier the model declares, instead of every level below a ceiling.
        // The old ladder let four options collapse onto a single
        // `reasoning_effort` — verified on-device 2026-08-01: glm-5.2
        // (declares ["high","max"]) sent "high" for Low/Med/High/XHigh alike,
        // while "max" was declared yet unreachable. See
        // `ModelEntry.selectableThinkingLevels` for the fallback rules.
        guard let entry = resolveCurrentEntry() else {
            return ThinkingLevel.allCases.filter { $0 != .off && $0 <= .xhigh }
        }
        return entry.selectableThinkingLevels
    }

    /// Whether a model entry should expose the thinking toggle.
    ///
    /// Base rule (tri-state, unchanged): `supportsReasoning ?? true` — `true`
    /// and unknown (`nil`) both allow the toggle, only an explicit `false`
    /// hides it.
    ///
    /// OpenAI-compatible providers additionally OVERRIDE an explicit `false`:
    /// their backend usually accepts thinking params even when models.dev
    /// tagged the model non-reasoning, so we let the user opt in. Two groups:
    ///   - `.openAI` / `.openAIResponses` ONLY when they have a `customBaseURL`
    ///     (Ollama / LM Studio / DashScope / self-hosted gateways). Official
    ///     OpenAI (no custom base) keeps the strict `?? true` rule so a model
    ///     genuinely marked `false` there still hides the toggle.
    ///   - `.openRouter` / `.xAI` always — these are inherently third-party /
    ///     aggregator OpenAI-compatible backends (no official-vs-custom split;
    ///     their `customBaseURL` is nil because they use a fixed built-in base),
    ///     and their thinking injection (`reasoning.effort` / OpenAIProvider
    ///     path) is model-id driven, not gated on `supportsReasoning`.
    /// All other provider types (anthropic, gemini, …) keep the strict rule,
    /// so a model genuinely marked `false` there still hides the toggle.
    static func entryAllowsReasoning(_ entry: ModelEntry, store: ProviderConfigStore) -> Bool {
        if entry.model.supportsReasoning != false {
            return true  // true or nil → allowed
        }
        // Explicit false: allow for OpenAI-compatible providers.
        guard let instance = store.instance(for: entry.providerInstanceId) else { return false }
        switch instance.providerType {
        case .openAI, .openAIResponses:
            // Custom/local base only — never official OpenAI.
            return instance.customBaseURL?.isEmpty == false
        case .openRouter, .xAI, .kimiCode:
            return true
        case .anthropic, .gemini, .antigravity, .unsupported:
            return false
        }
    }

    private func checkBindingSupportsReasoning(_ binding: SessionModelBinding, store: ProviderConfigStore) -> Bool {
        switch binding.primarySource {
        case .directEntry(let id, _):
            guard let entry = store.entry(for: id) else { return false }
            return Self.entryAllowsReasoning(entry, store: store)
        case .group(let groupId, let resolvedId):
            // Check resolved model first
            if let entry = store.entry(for: resolvedId),
               Self.entryAllowsReasoning(entry, store: store) {
                return true
            }
            // Check any model in the group
            guard let group = store.group(for: groupId) else { return false }
            return group.memberEntryIds.contains { memberId in
                guard let entry = store.entry(for: memberId) else { return false }
                return Self.entryAllowsReasoning(entry, store: store)
            }
        }
    }

    /// Max output tokens of the current model (from models.dev).
    var currentModelMaxOutputTokens: Int? {
        guard let sid = sessionId,
              let binding = ProviderConfigStore.shared.binding(for: sid) else { return nil }
        let entryId: String? = switch binding.primarySource {
        case .directEntry(let id, _): id
        case .group(_, let resolvedId): resolvedId
        }
        guard let entryId, let entry = ProviderConfigStore.shared.entry(for: entryId) else { return nil }
        return entry.model.maxOutputTokens
    }

    /// Thinking mode info for the current model.
    var currentModelThinkingInfo: (supported: Bool, enabled: Bool, level: String)? {
        guard let sid = sessionId,
              let binding = ProviderConfigStore.shared.binding(for: sid) else { return nil }
        // Resolve entry: for groups, try resolved first, fallback to first member
        let entryId: String? = switch binding.primarySource {
        case .directEntry(let id, _): id
        case .group(_, let resolvedId): resolvedId
        }
        guard let entryId else { return nil }
        // If resolved entry is gone (stale UUID), try first group member
        let entry: ModelEntry?
        if let e = ProviderConfigStore.shared.entry(for: entryId) {
            entry = e
        } else if case .group(let gid, _) = binding.primarySource,
                  let group = ProviderConfigStore.shared.group(for: gid),
                  let firstId = group.memberEntryIds.first {
            entry = ProviderConfigStore.shared.entry(for: firstId)
        } else {
            entry = nil
        }
        guard let entry,
              let instance = ProviderConfigStore.shared.instance(for: entry.providerInstanceId) else { return nil }
        let model = entry.model
        // Use the same allow-rule as `currentModelSupportsReasoning` so the
        // thinking info card stays consistent with the slash-menu toggle
        // availability: `nil` allowed, and custom-base OpenAI-compatible
        // providers also allowed even when explicitly `false`.
        let supported = Self.entryAllowsReasoning(entry, store: ProviderConfigStore.shared)
        let cfg = ProviderConfigStore.shared.inferenceConfig(for: sid) ?? SessionInferenceConfig()
        let enabled = cfg.thinkingEnabled

        let level: String
        if !enabled {
            level = "—"
        } else {
            let thinkLvl = cfg.thinkingLevel
            switch instance.providerType {
            case .anthropic:
                level = "budget: \(AnthropicAgentProvider.thinkingBudget(for: model, maxTokens: 64000, level: thinkLvl))"
            case .gemini:
                level = thinkLvl.displayName
            case .openAI, .openAIResponses, .openRouter, .xAI, .kimiCode:
                level = OpenAIAgentProvider.reasoningEffort(for: model, level: thinkLvl) ?? "—"
            case .unsupported:
                level = "—"
            case .antigravity:
                let lid = model.id.lowercased()
                if lid.contains("claude") { level = "budget: \(AnthropicAgentProvider.thinkingBudget(for: model, maxTokens: 64000, level: thinkLvl))" }
                else { level = thinkLvl.displayName }
            }
        }
        return (supported, enabled, level)
    }

    /// Average output tokens per second across this session, measured
    /// streaming-only (first text delta -> stream end per iteration).
    /// Tool-only turns contribute nothing. 0 until the first streamed text.
    var sessionOutputTokensPerSecond: Double {
        guard sessionStreamDuration > 0 else { return 0 }
        return Double(sessionStreamOutputTokens) / sessionStreamDuration
    }

    // Tool snapshots
    @Published var toolSnapshots: [ToolSnapshotItem] = []

    // Attachments
    @Published var attachments: [InputAttachment] = []
    /// Number of videos currently being imported from the photo picker.
    @Published var loadingVideoCount = 0

    /// Old iOS releases visibly jitter when the actively streaming markdown block
    /// re-self-sizes during user scroll/deceleration. While this flag is set, the
    /// newest streamed text snapshot is buffered and only applied after scrolling settles.
    private struct DeferredStreamingTextUpdate {
        let messageId: UUID
        let blockId: UUID
        let text: String
        let parsedMarkdown: MarkdownContent?
        let cacheAttributedString: Bool
    }
    private var deferredStreamingTextUpdates: [DeferredStreamingTextUpdate] = []
    private(set) var streamingUIUpdatesSuspended = false

    /// Set when `isProcessing` transitions to false but `retrySnapshotReloadSignal`
    /// cannot fire because `streamingUIUpdatesSuspended` is true. Cleared when the
    /// suspend lifts — at that point the snapshot rebuild is safe and is replayed.
    private var needsSnapshotReloadOnResume = false

    /// [T-ios-ui-blocks-lost-suspend-resume] Fired on the main thread whenever
    /// `streamingUIUpdatesSuspended` transitions from true → false, from ANY
    /// path (scroll-settle resume, transition resume, explicit clear). The
    /// message-list Coordinator registers this so it can rebuild a snapshot it
    /// deferred while suspended (`hasPendingSnapshot`). Without it, a suspend
    /// window that opens during a multi-tool agent loop and closes after the
    /// stream ends has no subscription left to trigger the deferred flush, so
    /// the trailing assistant blocks never render even though they're in the DB.
    var onStreamingUIUpdatesResumed: (() -> Void)?

    /// Single chokepoint for clearing `streamingUIUpdatesSuspended`. Sets the
    /// flag false (idempotent) and, if it actually transitioned, fires the
    /// resume hook so deferred consumers (the Coordinator snapshot) can catch
    /// up. Callers that need the VM-side deferred-text flush still call it
    /// themselves; this only owns the flag + hook.
    private func clearStreamingUIUpdatesSuspended() {
        guard streamingUIUpdatesSuspended else { return }
        streamingUIUpdatesSuspended = false
        onStreamingUIUpdatesResumed?()
        if needsSnapshotReloadOnResume {
            needsSnapshotReloadOnResume = false
            let totalBlocks = messages.reduce(0) { $0 + $1.blocks.count }
            let lastBlocks = messages.last?.blocks.count ?? 0
            logger.info("[BlocksLost] REPLAY retrySnapshot — suspend cleared. sid=\(sessionId?.prefix(8) ?? "nil") totalBlocks=\(totalBlocks) lastMsgBlocks=\(lastBlocks) msgCount=\(messages.count)")
            retrySnapshotReloadSignal.send()
        }
    }

    /// Called from AIChatView.onAppear REUSING path. When the agent loop ended
    /// while the user was away (no CollectionView subscriber), the
    /// `retrySnapshotReloadSignal` fired into the void and
    /// `needsSnapshotReloadOnResume` may still be set. The `didBecomeActive`
    /// observer only covers background→foreground; this covers the in-app
    /// navigation case (user switches between sessions while the app stays
    /// active). Sends `retrySnapshotReloadSignal` after a short delay so the
    /// newly-mounted CollectionView's `bindViewModel` subscription is already
    /// installed when the signal arrives.
    @MainActor
    func consumeDeferredSnapshotIfNeeded() {
        // [T-blockslost-defensive] Entry state is logged even when there is
        // nothing to consume — a silent no-op here is indistinguishable from
        // "flag was consumed into the void earlier" (defect ②'s signature)
        // when triaging from device logs.
        logger.info("[BlocksLost] consumeDeferred onAppear-reuse sid=\(sessionId?.prefix(8) ?? "nil") vm=\(vmInstanceId) needsFlag=\(needsSnapshotReloadOnResume)")
        guard needsSnapshotReloadOnResume else { return }
        needsSnapshotReloadOnResume = false
        let totalBlocks = messages.reduce(0) { $0 + $1.blocks.count }
        let lastBlocks = messages.last?.blocks.count ?? 0
        logger.info("[BlocksLost] REPLAY retrySnapshot — onAppear reuse consumed deferred. sid=\(sessionId?.prefix(8) ?? "nil") totalBlocks=\(totalBlocks) lastMsgBlocks=\(lastBlocks) msgCount=\(messages.count)")
        DispatchQueue.main.async { [weak self] in
            self?.retrySnapshotReloadSignal.send()
        }
    }

    /// [T-ios-scroll-suspend-leak] Compress a `Thread.callStackSymbols` frame to
    /// just the demangled Swift function name (drops the module load address,
    /// index, and image name that make raw frames unreadable in logs). Used only
    /// for the [SuspendState] transition trace.
    private static func shortFrame(_ raw: String) -> String {
        // Raw frame looks like:
        // "3   Minis   0x0000000104abcd12 $s5Minis... mangled ... + 40"
        // Prefer the human name after the mangled symbol if present, else the
        // whitespace-collapsed tail.
        let parts = raw.split(separator: " ", omittingEmptySubsequences: true)
        // The mangled/demangled symbol is typically the 4th token onward.
        guard parts.count >= 4 else { return raw.trimmingCharacters(in: .whitespaces) }
        let symbol = parts[3...].joined(separator: " ")
        // Strip the trailing " + <offset>" and cap length.
        let trimmed = symbol.split(separator: "+").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? symbol
        return String(trimmed.prefix(80))
    }

    /// True while this vm is the OUTGOING side of a session-switch transition.
    /// During the brief window when the UICollectionView/SwiftUI host views of
    /// the previous session are being torn down and the new session's views
    /// are being mounted, both ViewGraphs share the same AsyncRenderer thread.
    /// A concurrent mutation on the outgoing vm here can cause
    /// AG::Subgraph::NodeCache::~NodeCache to deref a dangling pointer
    /// (FB13213926, recurring), evidenced by build-48 crash
    /// Minis-2026-06-01-134710.ips: user switched sessions while both vms had
    /// `isProcessing=true`, EXC_BAD_ACCESS in
    /// `_UIHostingView.isHiddenForReuse.setter → ViewGraphHost.updateRemovedState
    /// → AG::Subgraph::invalidate_now → AG::Subgraph::NodeCache::~NodeCache`.
    /// While `transitionSuspended` is true:
    ///   * `streamingUIUpdatesSuspended` is force-true (text-block flush defer)
    ///   * Manual `objectWillChange.send()` callers consult `isTransitionSuspended`
    ///     and elide the publish when true (retry / edit / thinking-level
    ///     paths). The next genuine state change after resume re-publishes.
    private(set) var transitionSuspended = false
    /// Public read so the manual `objectWillChange.send()` call sites can gate.
    var isTransitionSuspended: Bool { transitionSuspended }

    /// [T-ios-stream-publish-transition-gap] Publish unless this vm is the
    /// outgoing side of a navigation transition.
    ///
    /// Every manual `objectWillChange.send()` on a STREAMING path must go
    /// through this. The audit that added it found the mitigation only half
    /// wired: `setSuspendedForTransition` was being set correctly by both
    /// ContentView observers (4300d0a29 iPad, db9fc144f iPhone), and the four
    /// low-frequency publishers (retry / edit / cache-invalidate /
    /// thinking-level) consulted `transitionSuspended` — but the four
    /// HIGHEST-frequency ones, all in `+SSEStream.swift`, published
    /// unconditionally. Those are precisely the mutations the 2026-08-10 crash
    /// log shows still running during (and after) the hosting-view teardown:
    /// `[TOOL:STREAMING]` at 19:23:26.735 / 27.138 / 27.349 is the `:718` site,
    /// firing across a transition that completed at 27.213.
    ///
    /// Eliding is safe because a suspended vm is off-screen by construction:
    /// SwiftUI re-reads the whole model when the view is next displayed, the
    /// resume path (`setSuspendedForTransition(false)`) publishes explicitly,
    /// and the underlying `messages` mutation has already happened — only the
    /// notification is dropped, never data.
    func publishUnlessTransitioning() {
        guard !transitionSuspended else { return }
        objectWillChange.send()
    }

    /// True for the synchronous window of `retryFromMessage` /
    /// `retryFromToolBlock`: from the moment we start clearing `canResume` /
    /// truncating `messages` until the DB truncation (`deleteMessagesAfter`)
    /// has completed. While set, a deferred iCloud-sync `reloadMessagesFromDB`
    /// must NOT run — it would rebuild `messages` from a DB snapshot taken
    /// mid-truncation (before/around the delete) and can drop the retried user
    /// message from the UI even though it survives in agentHistory (so the
    /// reply is based on it but its bubble vanishes). Reload calls skip+rearm
    /// while this is true, and the canResume didSet does not replay the
    /// deferred reload; the next safe idle drains it. [T-ios-retry-usermsg-vanish]
    var isTruncatingForRetry = false

    // MARK: - Browser
    // [T-p2-shared-workspace] `var`, not `let`: a child (helper) VM runs on the
    // PARENT's pool so a sub agent's browsing shows up in the same tab set the
    // conversation is looking at. HelperRunner.swift (currently not in the
    // build — 8a611fe) assigns it on the child before its first turn.
    var browserTabPool = BrowserTabPool()
    /// When true, the agent loop pauses at the next checkpoint to let the user operate the browser.
    @Published var browserTakeoverActive = false

    // MARK: - Prompt Queue
    /// Prompts queued by the user while the agent loop is running.
    @Published var promptQueue: [QueuedPrompt] = []

    // MARK: - Speech

    private let speechSynthesizer = AVSpeechSynthesizer()
    private lazy var speechDelegate: SpeechFinishedDelegate = {
        let delegate = SpeechFinishedDelegate()
        delegate.owner = self
        return delegate
    }()
    /// True when speech is paused (not stopped). Toggled by the floating speech button.
    @Published var speechPaused = false

    /// Accumulates reasons for provider fallbacks within a single attempt, consumed by runAgentLoop to insert info blocks.
    var fallbackReasons: [(model: String, instance: String, reason: String)] = []

    /// True when the synthesizer is actively speaking or has queued utterances.
    var isSpeaking: Bool {
        speechSynthesizer.isSpeaking
    }

    /// Current read-replies speed multiplier, mirrored for the player control.
    /// Source of truth is VoiceOutputPreferences.speedMultiplier.
    @Published var speechSpeed: Float = VoiceOutputPreferences.speedMultiplier

    /// True once the first reply utterance has been handed to a TTS engine — used
    /// by the player control to collapse from expanded to compact on first speak.
    @Published var isReadingAloud = false

    /// Explicitly set the playback speed (player control speed chip).
    func setSpeechSpeed(_ s: Float) {
        VoiceOutputPreferences.speedMultiplier = s
        speechSpeed = s
        // Apply to the currently-playing cloud audio in real time (System TTS
        // can't re-rate a queued utterance, so it takes effect on the next one).
        VoiceOutputPlayer.shared.setRate(s)
        syncSpeechStateToGlobal()
    }

    /// Cycle to the next speed step (1.0→1.25→1.5→2.0→1.0).
    func nextSpeechSpeed() {
        let steps = VoiceOutputPreferences.speedSteps
        let cur = VoiceOutputPreferences.speedMultiplier
        let idx = steps.firstIndex(of: cur) ?? 0
        setSpeechSpeed(steps[(idx + 1) % steps.count])
    }

    /// Pause or resume speech playback (handles both System + cloud engines).
    func toggleSpeechPause() {
        if speechPaused {
            // Resume
            if speechSynthesizer.isPaused { speechSynthesizer.continueSpeaking() }
            VoiceOutputPlayer.shared.resume()
            speechPaused = false
        } else {
            // Pause
            if speechSynthesizer.isSpeaking { speechSynthesizer.pauseSpeaking(at: .word) }
            VoiceOutputPlayer.shared.pause()
            speechPaused = true
        }
        syncSpeechStateToGlobal()
    }

    /// Read an entire assistant reply aloud FROM THE START. Clears any in-progress
    /// TTS (so it doesn't overlap), enables read-replies, then queues the whole
    /// reply split into sentences. No-op while that reply is still streaming (the
    /// caller greys the menu item out, but we guard here too).
    func readReplyFromStart(_ message: ChatMessage) {
        // Build the reply's plain text from its text blocks.
        let fullText = message.blocks
            .compactMap { block -> String? in
                if case .text = block.kind { return block.content }
                return nil
            }
            .joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fullText.isEmpty else { return }

        // An explicit replay takes over THIS session's output. [B09-N04
        // 2026-10-22] Was stopSpeech() → stopAll(), which also wiped another
        // chat's read-aloud mid-sentence. Per-session now; other chats keep
        // talking, this one starts fresh.
        stopSpeechForThisSession()
        // [batch9-voice-1b] 自动朗读已删：手动点读按"本条"语义直接发声，
        // 不再动全局开关，也不再需要解除静音。
        isReadingAloud = true
        // Split into sentences and queue each — reuses the streaming segmenter so
        // sizing / dynamic window behave the same as live playback. The engine is
        // resolved fresh through speakText for this explicit replay (rather than a
        // stale streaming-turn snapshot).
        let (sentences, _) = extractNewSentences(from: fullText, spokenOffset: 0)
        let units = sentences.isEmpty ? [fullText] : sentences
        for s in units { speakText(s) }
    }

    /// [T-tts-services 09-11] Voice switched in the middle of a read: the
    /// per-reply engine snapshot is stale (it decided cloud/System before the
    /// switch). Clear it so the next explicit read re-resolves through
    /// the new service layer. The unread remainder was already re-enqueued by
    /// the store; this VM just needs to keep its read-aloud state consistent.
    func restartReplyTTS() {
        replyUsesCloudTTS = nil
        // The stream-side dynamic window may still hold buffered text destined
        // for the old decision — it resolves `useCloudTTS` per flush, so it is
        // automatically consistent once the snapshot is cleared.
    }

    /// Push this VM's live read-aloud state up to the global VoiceOutputState so
    /// the home-screen capsule reflects it. Also registers this VM as the active
    /// controller so global-capsule actions forward here.
    func syncSpeechStateToGlobal(registerActive: Bool = false) {
        if registerActive { VoiceOutputState.shared.registerActive(self) }
        VoiceOutputState.shared.syncState(reading: isReadingAloud,
                                          paused: speechPaused,
                                          speed: speechSpeed)
    }

    /// End System-TTS UI state after AVSpeechSynthesizer drains its final queued
    /// utterance. Cloud TTS owns this through VoiceOutputPlayer; do not call this
    /// for cloud playback or it would flip the global bubble icon mid-queue.
    func finishSystemSpeechIfIdle() {
        // Do not ask `useCloudTTS` here: it is a per-turn cache and may have
        // been set by a later reply while this System utterance was draining.
        // The delegate is attached only on the System path, so !isSpeaking is
        // the correct ownership test.
        guard !speechSynthesizer.isSpeaking else { return }
        isReadingAloud = false
        speechPaused = false
        AudioSessionCoordinator.shared.end(.replyTTS)
        syncSpeechStateToGlobal()
    }

    /// Stop all speech and reset paused state.
    func stopSpeech() {
        speechSynthesizer.stopSpeaking(at: .immediate)
        VoiceOutputPlayer.shared.stopAll()
        speechPaused = false
        isReadingAloud = false
        // End the reply-TTS intent (coordinator drops .replyTTS; if nothing else
        // needs audio it deactivates the session).
        AudioSessionCoordinator.shared.end(.replyTTS)
        syncSpeechStateToGlobal()
    }

    /// [B09-R3 2026-10-22] Explicit "read this reply" is a TAKEOVER, and it has
    /// to be a whole one.
    ///
    /// The first attempt used stopSession() + end(.replyTTS) to "leave other
    /// chats alone". It didn't: stopSession only touches the player when the
    /// playing unit belongs to that session, so a reply playing in chat A kept
    /// playing, the new reply in B queued up BEHIND it, and then end(.replyTTS)
    /// deactivated the audio session and muted A anyway — A silenced, B waiting
    /// on a dead player. Worse than the original.
    ///
    /// Taking over the speaker is what the tap means, so: stop everything, then
    /// say so if something else was actually playing. Only the audio-session
    /// intent is ended when nothing is left playing.
    private func stopSpeechForThisSession() {
        speechSynthesizer.stopSpeaking(at: .immediate)
        let wasPlayingSomething = VoiceOutputPlayer.shared.isPlaying
            || VoiceOutputPlayer.shared.isSynthesizing
        VoiceOutputPlayer.shared.stopAll()
        speechPaused = false
        isReadingAloud = false
        // [B09-V9 2026-10-22] Was `if !VoiceOutputPlayer.shared.isPlaying { end }`
        // with a comment claiming it only ends the intent when stopAll did not
        // release it. That condition is always true right after stopAll (it sets
        // isPlaying = false), so the comment described a branch that never ran
        // the other way. Ending the intent unconditionally is what actually
        // happens; the coordinator's own `guard active.contains` makes the
        // second call a no-op.
        AudioSessionCoordinator.shared.end(.replyTTS)
        syncSpeechStateToGlobal()
        if wasPlayingSomething {
            MinisToast.show(AppLocalized("Switched to this reply — the previous read-aloud stopped."),
                            systemImage: "speaker.wave.2.fill")
        }
    }

    /// Speak text aloud for an explicit user request. Interrupts current speech.
    /// When Background Speak is enabled, configures audio session for .playback
    /// so TTS continues in the background and keeps the process alive.
    func speakText(_ rawText: String) {
        // Strip emoji / non-speakable glyphs before TTS.
        let text = VoiceTextSanitizer.sanitize(rawText)
        // [batch9-voice-1b] 手动点读按"本条"语义直接发声（自动朗读已删）。
        guard canSpeakNow, !text.isEmpty else {
            if text.isEmpty {
                MinisToast.show(AppLocalized("Nothing to read aloud"), systemImage: "speaker.slash")
            }
            return
        }
        isReadingAloud = true
        syncSpeechStateToGlobal(registerActive: true)
        // Reply TTS (System + cloud are the SAME source/intent) — declare it once
        // up front; the resolved provider then picks the engine.
        // [AUD8-19] Route through the shared helper — it was an orphaned
        // duplicate of this inline call (declared, documented, never invoked);
        // the two copies are now one.
        Self.ensureSpeechPlaybackSession()
        // This is an explicit replay, not a streaming turn: resolve the voice
        // selection fresh. A selection changed after the prior reply must apply
        // to this tap immediately rather than waiting for the next streamed turn.
        if resolvedCloudTTSSelection() {
            VoiceOutputPlayer.shared.enqueue(text, sessionId: sessionId ?? "")
            return
        }
        // Always attach the lifecycle delegate, not only in background mode:
        // foreground System TTS used to finish with isReadingAloud stuck true,
        // leaving the bubble icon as pause forever after audio had ended.
        speechSynthesizer.delegate = speechDelegate
        // [AUD8-08] Keep the interruption-ended resume wired while System TTS runs.
        registerSystemTTSInterruptionResume()
        if BackgroundKeepAliveManager.shared.backgroundSpeakEnabled {
            BackgroundKeepAliveManager.shared.stopSilentAudio()
        }
        if speechSynthesizer.isSpeaking {
            speechSynthesizer.stopSpeaking(at: .word)
        }
        let utterance = makeUtterance(text)
        speechSynthesizer.speak(utterance)
    }

    /// Declare the reply-TTS audio intent before System TTS speaks. The
    /// coordinator applies the `.playback/.spokenAudio/.duckOthers` profile (audible
    /// even on silent switch) with a FULL category+mode+options reconfigure — fixing
    /// the bug where a stale `.playback/.mixWithOthers` profile (from the keep-alive
    /// track) was inherited and left System TTS silent / un-ducked.
    @MainActor
    static func ensureSpeechPlaybackSession() {
        AudioSessionCoordinator.shared.begin(.replyTTS)
    }

    /// [AUD8-08] System-TTS resume after a system interruption. The
    /// coordinator's `onInterruptionEnded` hook was declared and invoked but
    /// never assigned — bubble audio now self-handles, the cloud reader
    /// resumes via the coordinator's queue logic, and the on-device
    /// synthesizer never resumed at all. Wire it here, at the moment System
    /// TTS actually starts (the last-started VM owns the hook — that is the
    /// reading one).
    private func registerSystemTTSInterruptionResume() {
        AudioSessionCoordinator.shared.onInterruptionEnded = { [weak self] in
            guard let self else { return }
            if self.speechSynthesizer.isPaused {
                self.speechSynthesizer.continueSpeaking()
                VoiceLog.log("[AUD8-08] system TTS continued after interruption")
            }
        }
    }

    /// Whether read-aloud may speak right now. [batch9-voice-1b] 自动朗读与静音
    /// 门控已删——只剩采集互斥（录音时不出声，防回声/会话打架）。
    private var canSpeakNow: Bool {
        !VoiceModePreference.shared.isCapturing
    }

    /// True when a configured cloud TTS model is selected (not the offline System
    /// provider). Streaming replies snapshot this once so a mid-reply provider
    /// change cannot split one reply across two engines. Explicit user-initiated
    /// read-aloud deliberately resolves it fresh: tapping a bubble must obey the
    /// voice the user just selected, not a stale prior-reply snapshot.
    private var useCloudTTS: Bool {
        if let snap = replyUsesCloudTTS { return snap }
        let v = resolvedCloudTTSSelection()
        replyUsesCloudTTS = v
        return v
    }

    private func resolvedCloudTTSSelection() -> Bool {
        // [T-tts-services 09-11] The independent TTS service layer counts as a
        // cloud engine too: when the user has a service selected, read-aloud
        // must go through VoiceOutputPlayer (whose pumpPrefetch consults the
        // service store FIRST), not the on-device AVSpeechSynthesizer path —
        // otherwise a configured service would be silently ignored whenever the
        // Model-Group path resolves to System, i.e. exactly the "播音腔" trap.
        //
        // [B09-V1 2026-10-22] The service-layer test is VoiceChain's, not a
        // fourth local copy. This one used to accept a service that had a key
        // but could not build a provider, so it routed to the cloud player and
        // the player then found zero candidates — silence, with the sheet
        // insisting a voice was configured.
        if VoiceChain.hasServiceTarget() { return true }
        return !(VoiceProviderResolver.outputProvider() is SystemVoiceProvider)
            // [T-system-voice-off 09-12] System voice is opt-in: when the
            // resolution IS System but the switch is OFF, force the cloud path
            // anyway. It will find zero candidates and stay silent (with a log
            // naming the gap) — which is exactly "no voice", instead of
            // silently falling back to the robotic AVSpeechSynthesizer voice
            // 醒醒 hates.
            || !VoiceOutputPreferences.systemVoiceAllowed
    }
    /// Per-reply snapshot of the streaming engine choice; cleared at each reply start.
    private var replyUsesCloudTTS: Bool?

    /// Reset the per-reply TTS engine snapshot (call at the start of each reply).
    func resetReplyTTSEngine() { replyUsesCloudTTS = nil }

    /// Create an AVSpeechUtterance with the user's speech settings applied.
    private func makeUtterance(_ text: String) -> AVSpeechUtterance {
        let mgr = BackgroundKeepAliveManager.shared
        let utterance = AVSpeechUtterance(string: text)
        let lang = text.range(of: "\\p{Han}", options: .regularExpression) != nil ? "zh-CN" : "en-US"
        // Stage 1: if the user picked a SPECIFIC System voice model in the Voice
        // Output selection, honor it directly (one voice for all languages). Only
        // fall back to the legacy per-language auto-selection when no specific
        // voice is chosen — so existing users see no behavior change.
        if let vid = VoiceProviderResolver.resolvedSystemOutputVoiceId(),
           let picked = AVSpeechSynthesisVoice(identifier: vid) {
            utterance.voice = picked
        } else {
            utterance.voice = mgr.voiceForLanguage(lang)
        }
        // Apply the read-replies speed multiplier on top of the user's base rate,
        // clamped to AVSpeechUtterance's valid range.
        // [T-tts-services 09-11] The Voice Services System editor's rate slider
        // (a direct AVSpeechUtterance.rate value) takes precedence when set; it
        // is a deliberate absolute speed, so the capsule's speed multiplier then
        // scales on top of it exactly like it does for the manager's rate.
        let baseRate: Float
        if UserDefaults.standard.object(forKey: "systemVoice.rateMultiplier") != nil {
            baseRate = SystemVoiceEditorPreferences.utteranceRate
        } else {
            baseRate = mgr.speechRate
        }
        let mult = VoiceOutputPreferences.speedMultiplier
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate,
                             max(AVSpeechUtteranceMinimumSpeechRate, baseRate * mult))
        utterance.pitchMultiplier = SystemVoicePreferences.pitch
        utterance.volume = SystemVoicePreferences.volume
        return utterance
    }

    // MARK: - Auto-Play Audio

    /// [batch9-voice/2 · V-12] 收紧：自动播只认**语音卡片**（voice_bubble=1）。
    /// 普通音频文件链接（哪怕手写 auto_play）不再被自动播放——"想发文件走
    /// 文件气泡、不自动出声"由此钉死。
    /// Matches: ![...](minis-clone://attachments/file.mp3?voice_bubble=1&…)
    private static let autoPlayAudioPattern: NSRegularExpression? = {
        // Match ![alt](url) where url ends with audio extension and carries the voice-card marker
        try? NSRegularExpression(
            pattern: #"!\[[^\]]*\]\(([^)]+\.(?:mp3|m4a|wav|aac|ogg|flac)\?[^)]*voice_bubble=(?:1|true)[^)]*)\)"#,
            options: .caseInsensitive
        )
    }()

    /// Scan assistant text for voice-card links and trigger playback directly via
    /// GlobalAudioPlayer. Works even in background (Shortcuts intents).
    /// [batch9-voice/2] 遍历全部匹配，播第一条能解析成功的即止（多卡片时其余
    /// 留给手动点）——此前只看第一条，第一条解析失败就整段静默。
    static func triggerAutoPlayAudio(in text: String) {
        guard !text.isEmpty, let regex = autoPlayAudioPattern else { return }
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            guard match.numberOfRanges >= 2,
                  let urlRange = Range(match.range(at: 1), in: text) else { continue }
            let rawURL = String(text[urlRange])

            // Strip query parameters to get clean file URL
            guard let url = URL(string: rawURL),
                  var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { continue }
            components.queryItems = nil
            guard let cleanURL = components.url else { continue }

            // Resolve minis-clone:// to file URL
            let fileURL: URL?
            if cleanURL.scheme == "minis-clone" {
                fileURL = resolveMinisFileURLForAutoPlay(url: cleanURL)
            } else {
                fileURL = cleanURL
            }

            guard let resolved = fileURL else {
                logger.warning("⏵ auto_play: could not resolve URL \(rawURL)")
                continue
            }

            logger.info("⏵ auto_play: triggering playback for \(resolved.lastPathComponent)")
            // GlobalAudioPlayer.play() configures the audio session itself (without
            // .mixWithOthers) so that it appears in Control Center / lock screen.
            GlobalAudioPlayer.shared.play(url: resolved)
            return  // 播一条即止
        }
    }

    /// Resolve minis-clone:// URL to local file URL (standalone, no UI dependency).
    private static func resolveMinisFileURLForAutoPlay(url: URL) -> URL? {
        guard url.scheme == "minis-clone", let host = url.host else { return nil }
        // Tolerate double-encoded links alongside single-encoded.
        // [T-fix-double-encoding]
        let subPaths = MinisURLPathDecoding.subPathCandidates(for: url)
        let fm = FileManager.default

        // ［persona］F1: memory is persona-scoped — resolve it FIRST.
        // This branch used to resolve `memory` against the FLAT
        // `Library/MinisChat/memory/` root with no persona check at all,
        // so a `minis-clone://memory/personas/<other>/...` autoplay link
        // played another persona's files straight into the session.
        // It now resolves only inside the ACTIVE session's own persona
        // dir (or the user profile). Unknown persona fails closed.
        if host == "memory" {
            let pid = activeSessionId.flatMap { MinisFsRouter.shared.persona(forSession: $0) }
            for subPath in subPaths {
                if let found = PersonaStore.memoryLinkURL(subPath: subPath, personaId: pid) {
                    return found
                }
            }
            // Not inside the own persona dir (or the user profile): the
            // session branch below can only serve <sid>/memory/, which no
            // code creates, so this falls through to nil.
        }

        // Global directories resolve without session ID (skills/shared only;
        // memory is handled above). Contained: a `..` stays inside the dir.
        let globalDirs = ["skills", "shared"]
        if globalDirs.contains(host) {
            let library = fm.urls(for: .libraryDirectory, in: .userDomainMask).first!
            let globalBase = library.appendingPathComponent("MinisChat/\(host)", isDirectory: true)
            for subPath in subPaths {
                guard let globalURL = MinisURLPathDecoding.containedCandidate(base: globalBase, subPath: subPath) else { continue }
                if fm.fileExists(atPath: globalURL.path) { return globalURL }
            }
        }

        if let sid = activeSessionId {
            let sessionHostDir = minisPersistentBase
                .appendingPathComponent(sid, isDirectory: true)
                .appendingPathComponent(host, isDirectory: true)
            for subPath in subPaths {
                guard let persistURL = MinisURLPathDecoding.containedCandidate(base: sessionHostDir, subPath: subPath) else { continue }
                if fm.fileExists(atPath: persistURL.path) { return persistURL }
            }
        }

        // [T-ios-minisurl-cross-session-isolation] Fallback to the iSH-visible
        // /var/minis data dir ONLY for the global, non-session-scoped
        // namespaces (skills/shared — NOT memory: the rootfs
        // data/var/minis/memory/ path is a symlink to the FLAT memory root,
        // so serving it here would re-open every persona's files the
        // persona-scoped branch above just refused). For a session-scoped
        // host like `attachments`, /var/minis/<host> binds to whichever
        // session is currently MOUNTED — which may not be the session whose
        // message is being rendered — so reaching it here would be a
        // cross-session leak. Session-scoped resolution already happened
        // above against activeSessionId; not-found is correct beyond that.
        if globalDirs.contains(host) {
            let dataPath = RootfsManager.shared.dataPath
            let rootfsHostDir = dataPath.appendingPathComponent("var/minis/\(host)", isDirectory: true)
            for subPath in subPaths {
                guard let hostPath = MinisURLPathDecoding.containedCandidate(base: rootfsHostDir, subPath: subPath) else { continue }
                if fm.fileExists(atPath: hostPath.path) { return hostPath }
            }
        }

        return nil
    }

    /// Detect image MIME type from magic bytes; defaults to image/jpeg.
    /// Internal-access so concurrent tool extensions can call it. [T-concurrent-tools]
    static func detectImageMime(_ data: Data) -> String {
        guard data.count >= 4 else { return "image/jpeg" }
        let b = [UInt8](data.prefix(4))
        if b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 { return "image/png" }
        if b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x38 { return "image/gif" }
        if b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 { return "image/webp" }
        return "image/jpeg"
    }

    // MARK: - Private

    /// [F15] Current time string, minute precision. It used to be rounded to
    /// the hour ("Current time (approximate): yyyy-MM-dd HH:00") for cache
    /// stability; the model was told an hour-rounded time, up to 59 minutes
    /// off. Minute precision costs a 60-second cache window instead of an
    /// hour — the prompt still changes at most once a minute, so cache
    /// stability is barely affected. The label drops "(approximate)".
    /// Per-message timestamps are still NOT sent: AgentMessage carries no
    /// timestamp (ChatModels.swift is outside this batch's whitelist), so the
    /// model still cannot tell when each earlier message was written — only
    /// the current time and the ambient gap fragment.
    private var _cachedTimeString: String = ""
    private var _cachedTimeDate: Date = .distantPast
    private var currentTimeString: String {
        let now = Date()
        if now.timeIntervalSince(_cachedTimeDate) > 60 {
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd HH:mm"
            fmt.timeZone = .current
            _cachedTimeString = fmt.string(from: now)
            _cachedTimeDate = now
        }
        return _cachedTimeString
    }

    /// [B28 R11] 「我自己」档案段。长对话里档案容易被几十轮工具输出冲淡，
    /// 所以历史超过阈值时，在档案后面再钉一句"当回事"的提醒。
    /// 阈值取 40 条：短对话没必要，长对话正是开始忘的时候。
    private var userProfilePromptSection: String {
        let section = SystemPromptBuilder.userProfileSection()
        guard !section.isEmpty else { return "" }
        if messages.count > 40 {
            return section + "\n（提醒：上面是用户的档案，不是你的性格。这一轮开口前先照一遍——尤其是「雷区」和「怎么称呼」。）\n"
        }
        return section
    }

    // Compaction lives in another extension file and must build the exact same
    // system prompt the chat turn sends — expose the primitive, not the sections.
    var baseSystemPrompt: String {
        // [T-soul-md] Layer 1: SOUL.md personality and identity
        // [T-sub-agents-v1] A sub agent session has no claim on the app's own
        // identity: its first layer is the delegation preamble instead.
        (isSubAgentChild
            ? subAgentIdentitySection
            // ［persona］人设未知时不注入任何身份段（fail closed），绝不回退
            // 全局当前人设的 SOUL——那会让模型顶着另一个人设的身份说话。
            // 用户档案段（personas/me）与人设无关，照常注入。
            : (sessionPersonaId.map { SystemPromptBuilder.identitySection(for: $0) } ?? "")
                + userProfilePromptSection)
            // [T-routing-table] 路由表放常驻层最前面：模型每轮先看到"这件事用哪个工具"，
            // 而不是从工具目录里自己猜。这是审计 P0-2 的病根——工具全给了、分工一字没写。
            // [T-routing-conditional] 这几行原来写死了工具名，可它们有的会消失：
            // web_search 没配搜索服务就不进 schema，browser_use 能被开关关掉，
            // read_image 在模型既没有原生视觉、又没配视觉分组时也不进。
            // 硬写着名字 = 让模型去调一个不存在的工具，然后自己编个理由说用不了。
            // 现在按真实状态生成：不在了就换一条它真能做到的路。
            + "Routing — pick the tool by the task, not by habit:\n"
            + (WebSearchService.isConfigured(WebSearchService.selectedProviderId)
                ? "- Need a current fact, price, news, docs, or anything past your knowledge cutoff → web_search. Never curl a search engine.\n"
                : "- Need a current fact, price, news, docs, or anything past your knowledge cutoff → there is no web_search tool in this session (no search provider is configured); tell the user that and say what would enable it, rather than guessing.\n")
            + (Self.toolEnabled(.browser)
                ? "- Need to interact with a page (click, log in, run JavaScript, read a rendered page) → browser_use. For batch work inside scripts, use minis-browser-use.\n"
                : "- Browser tools are turned off in Settings for this session. If a task truly needs one, say so instead of faking a result.\n")
            + "- Need to find a file, search code, or scan logs → rg. Never use grep/awk/sed/find for this.\n"
            + "- Need to write file contents → file_write. Need to change a file → file_read first, then file_edit. Never echo/printf/heredoc to write files.\n"
            + "- Need to run a command or a script → shell_execute. That is its only job.\n"
            + "- Need to call a third-party HTTP API with a key → shell_execute with curl. Read the key from an environment variable; never paste a key into the command.\n"
            + "- One single answer from another configured model → minis-model-use. It is one tool-less request to one model. It has no tools and keeps no state between calls, so anything multi-round or tool-using is the job of your own tools.\n"
            + ((activeModelHasNativeVision || VisionGroupResolver.isConfigured)
                ? "- Reading a picture → read_image. It answers what is in the picture. apple-vision covers the cases read_image does not: zooming into UI details, pixel diffs, measuring alignment.\n"
                : "- You cannot see images in this session (no vision-capable model, no Vision Group configured) and there is no read_image tool; say so rather than guessing what a picture shows.\n")
            + "- Do not know → search first (rg / web_search / the user manual below). Never guess.\n\n"
            // [batch2-tool-result 11-27 醒醒] 工具返回的读法。原来只有 API 那一条，
            // 普通工具没有统一约定。写成纯事实：返回什么、怎么判、判完怎么说。
            // 注意：返回里没有 transient 标记，模型判断不了可不可恢复，所以按
            // "先重试一次，还不行换路" 写，不写"判断是否可恢复"。
            + "Tool results: a call returns either the payload it produced or an error with the reason in the payload.\n"
            + "- Payload: that is the answer. Say what it produced.\n"
            + "- Error: retry once, then try a different route. If it still fails, report the error text as it came back.\n"
            + "- An error means the thing did not happen. Reporting it as done is a false report.\n\n"
            // [batch2-dedupe 11-27 醒醒] 原来是 "After any API call: ... Never report
            // success you have not verified: if it failed, look at the output, retry once,
            // try a different way, and say what actually happened."——重试和别假报成功
            // 上面 Tool results 段已经写了，这里只留 HTTP 特有的判读。
            + "HTTP API calls specifically: the HTTP status comes first — a non-2xx status is a failure, not an answer. warnings and applied_extras in the body say what the endpoint ignored or downgraded.\n\n"
            + "File search & text scanning: use ripgrep (`rg`) for EVERY scan of files — finding names, keyword/regex search, field extraction, log analysis — on one file or a whole tree. Never use grep/awk/sed/find here, rg is far faster.\n"
            + "- Contents: `rg -n 'pattern' <dir>` (`-i` ignore case, `-w` whole word, `-F` literal, `-l` file names only, `-t py` or `-g '*.md'` to filter files).\n"
            + "- File names: `rg --files <dir> -g '*.pdf'`, or `rg --files <dir> | rg 'name'`.\n"
            + "- rg skips hidden, .gitignored and binary files by default; add `-uuu` to search everything.\n"
            + "- If `which rg` finds nothing, install it once with `apk add ripgrep`.\n"
            + "- `**` recursive glob (globstar) is not supported by the shell — use rg instead.\n"
            + "- When looking for user files, do NOT scan the whole filesystem: search /var/minis/ first (workspace/attachments/shared for the current session), and widen the scope only if the file is clearly not there.\n\n"
            // [identity-only 11-27 醒醒] 原来是 "You should proactively use shell commands
            // to accomplish the user's tasks"——"proactively"是行为倾向指令，属于性格层。
            // 改成纯能力陈述：有什么、能干什么。
            + "Shell: a Linux terminal is available — install packages (apk add), "
            + "write and run scripts, manage files, network, and any other terminal operation.\n\n"
            + "Execution discipline for long-running or dispatched work: make tool calls immediately instead of describing intentions, and keep working until the task is complete. "
            + "To wait on something still running within a turn, chain delay-then-check calls at a task-appropriate interval until you have the result or hit a sensible retry cap. "
            + "To wait across turns, use `minis-scheduled` (see the catalog) — do NOT busy-wait with delay for anything that takes longer than one turn. "
            + "NEVER end a turn with a promise of future action: once your turn ends, NOTHING runs until the user's next message. "
            + "If polling to completion is genuinely not worth blocking the turn, close honestly instead.\n\n"
            // [batch8-cache 11-28] 时间和设备语言曾经在这里——base 中间。
            // 它们每 60 秒就变一次，后面 12KB 的内容跟着一起失效，缓存前缀
            // 全废。挪到末尾独立段（buildTurnSystemPrompt 里注入），前缀就
            // 稳了。模型读到的内容一个字没少，只是换了位置。
            + "Shared directory /var/minis/ (bidirectional read/write between shell and app):\n"
            + "  /var/minis/attachments/ — Media files (display inline: ![desc](minis-clone://attachments/filename))\n"
            + "  /var/minis/workspace/   — Working files (link: [name](minis-clone://workspace/filename))\n"
            + "  /var/minis/offloads/    — Auto-saved large outputs (read with file_read)\n"
            + "  /var/minis/browser/     — Browser screenshots and extracts\n"
            + "  /var/minis/shared/      — Cross-session shared storage (artifacts, projects)\n"
            + "  /var/minis/shared/user-manual.md — This app's own user manual (full text; the index is below)\n"
            // ［persona］人设未知时不写记忆路径（fail closed），绝不写全局
            // 当前人设的路径——那会把模型引向另一个人设的记忆文件。
            + (sessionPersonaId.map { pid in
                "  /var/minis/memory/personas/\(pid)/GLOBAL.md — Per-persona persistent memory (read with file_read; edit with file_edit when the user asks)\n"
                + "  /var/minis/memory/personas/\(pid)/YYYY-MM-DD.md — Daily memory log\n\n"
            } ?? "")
            + "URL scheme: minis-clone:// (internal app resource and action deep links; percent-encode non-ASCII characters; render as Markdown links [name](minis-clone://...)).\n\n"
            + "File creation guidelines: Use file_write to CREATE new files, file_edit to MODIFY existing files (exact string match). "
            + "Avoid shell heredocs for large files; split content into chunks with append: true. "
            + "Shell: ash by default; bashisms run under bash; install packages with apk add.\n\n"
            // [identity-only 11-27 醒醒] 原来这句是
            // "Tool call style & tone: Be concise and direct. Prefer action over explanation.
            //  Reply in the language matching the user's input."
            // 三个问题：
            //  1. "Be concise and direct / Prefer action over explanation" 是通用
            //     效率型助手性格，会跟 SOUL.md 的 style 打架，聊久了模型会突然
            //     切回冷冰冰的工具人腔。
            //  2. "Reply in the language matching the user's input" 与 SOUL.md
            //     的 lang 强约束冲突（langBlock 里已声明覆盖，但这句仍在制造矛盾）。
            //  3. 这是工具协议段，不该下达说话风格、语气、语言要求。
            // 只保留纯工具协议约束。
            + "Tool calls: emit them as structured tool calls, never as plain text in the reply.\n\n"
            // [F3] Filter the catalog against this turn's schema, so the
            // model is never told it has a tool it cannot call (memory
            // toggle, persona whitelist, tool switches, Vision Group,
            // web-search config all gate makeAgentTools()).
            + ToolCatalogRouter.shared.renderCatalogFragment(availableToolNames: Set(makeAgentTools().map(\.name))) + "\n\n"
            // [T-manual-index] 手册索引常驻。以前提示词里连手册路径都没有，
            // AI 永远不知道有这个文件（审计 P0-4）。索引约 400 token，全文
            // 4000+，所以常驻索引、正文按需 file_read。
            + (UserManualMirror.indexFragment().map { $0 + "\n\n" } ?? "")
            + "Environment variables:\n"
            + "- Reference by name ($VAR) inside scripts. NEVER echo, cat, or output secret values to stdout/stderr.\n"
            + "- Missing variable link: [Set ENV_NAME](minis-clone://settings/environments?create_key=ENV_NAME&create_value=&create_note=...)\n\n"
            + "Memory system:\n"
            + "- memory_write writes to today's daily log (YYYY-MM-DD.md). GLOBAL.md is user-curated: when the user asks you to change it, file_read it first, then file_edit (file_write if it does not exist yet). Never edit it on your own initiative.\n"
            + "- Keep memories concise and factual. Never record passwords, API keys, or secrets.\n\n"
            + "Scheduled tasks: For tasks beyond this chat, use Apple Shortcuts automation for guaranteed periodic background execution.\n\n"
            // [T-manual-phase2-1a] 调度器已经在跑（ScheduledJobRunner + minis-scheduled
            // offload 都在），但提示词里只写了一句"用它"，模型不知道参数。这里照上游原文
            // 补全：四个 trigger、四种 target、--command 预填、delivery 那行要读。
            + "minis-scheduled: Schedule a prompt to run LATER as a new turn — `create --prompt \"…\" --after 30m` (once), `--interval 10m --count 6` (loop; each fire is prefixed with its round number so you can stop when done), `--time 09:00 --repeat daily|weekdays|custom --days mon,fri` (calendar), `--trigger on-completion --of <jobId>` (chain). `--target follow-up` (DEFAULT when you run it: each fire is a new turn in THIS chat, so the result comes back here) | `new` (each fire opens a separate new chat and the result does NOT come back here — use it only when the user explicitly wants a separate chat)"
            + (Self.toolEnabled(.agents) && !isSubAgentChild ? " | `child-of-current` (a hidden helper whose answer is posted back here)" : "")
            + ". `create` prints a `delivery` line naming where the fires will land — read it, and if it is not what the user asked for, `delete --id` and create again with the right --target. When every fire starts with the same shell command, add `--command \"<shell command>\"` (or the general `--tool shell_execute --tool-args '{\"command\":\"…\"}'`): the command runs automatically at each fire and you receive its real output as an already-completed tool call, so you only summarise/act on it instead of deciding to run it. `list`, `delete --id`, `enable/disable --id`, `run --id`. Best effort: timers live only while the app process is alive (a reminder notification is registered as insurance and says the task was due, not that it ran); for guaranteed execution after the app is killed the user needs an Apple Shortcuts automation. Run --help for details.\n\n"
            // [T-manual-phase2-6a] 换默认人设/默认 TTS 分组是两个新工具，
            // 一句话说清它们改的是默认，不是眼下这一轮。
            + "Changing defaults: `switch_persona` changes the app's current persona for NEW conversations — the persona of the conversation you are in does not change. `set_tts_default_group` changes the voice used when send_voice names none — it does not change the voice of any single message (pass voice=/group= to send_voice for that)."
    }

    /// [T-memory-toggle-gates-injection-and-tools-ios]
    /// One-paragraph addendum that tells the model the current memory
    /// gate state. Appended to baseSystemPrompt at every assemble site.
    ///
    /// When memory is OFF, the earlier "Available tools" and "Memory system"
    /// sections in baseSystemPrompt still describe memory_get / memory_write
    /// as if they existed. We don't surgically rewrite those (a giant
    /// string concat that's already on the type-checker's edge); instead
    /// we land an authoritative override at the end of the prompt so the
    /// model knows the tools won't be registered, the memory files won't
    /// be injected, and what to tell the user if they ask about memory.
    private var memoryStatusFragment: String {
        if memoryEnabled {
            return "\n\nMemory status: ENABLED for this session. GLOBAL.md and recent daily logs have been injected above (if non-empty), and memory_get / memory_write are available in the tool list."
        } else {
            return "\n\nMemory status: DISABLED for this session. "
                + "The user has turned off memory for this conversation. "
                + "Despite any earlier mentions in this prompt:\n"
                + "- GLOBAL.md and daily logs have NOT been injected — you do not have access to past memories.\n"
                + "- The memory_get and memory_write tools are NOT registered — do not attempt to call them; they will not appear in your tool list.\n"
                + "- If the user asks you to recall memories, save a memory, or wonders why earlier memories aren't visible, tell them memory is currently disabled for this session and they can re-enable it via the /memory slash command or in Settings.\n"
                + "- This toggle is per-session. Other sessions may still have memory enabled.\n"
                + "- SOUL.md (your persona / identity) is unaffected and remains active above."
        }
    }

    // MARK: - [P1-7] Single system-prompt builder

    /// Single source of truth for the per-turn system prompt.
    /// [P1-7] The group-fallback paths in AIChatViewModel+Fallback.swift used
    /// to hand-rebuild only base + capability + behavior, silently dropping
    /// skill metadata, MCP Top-20, the TTS paper, and memory injection — so a
    /// fallback request went out with the model "amnesiac" about its tools.
    /// Every assemble site (first turn, applyFallbackSwitch, all fallback
    /// advances) routes through this builder. The result diffs empty against
    /// the first-turn prompt except the per-model capability/behavior swap.
    func buildTurnSystemPrompt(base: String, model: LLMModel) -> String {
        var sections: [PromptSection] = []
        if let capFragment = model.capabilityPromptFragment {
            sections.append(PromptSection(kind: .system, name: "capability", separator: "\n\n", text: capFragment))
        }
        if let behaviorFragment = model.agentBehaviorPromptFragment {
            sections.append(PromptSection(kind: .system, name: "behavior", separator: "\n\n", text: behaviorFragment))
        }
        // Inject enabled skill metadata into system prompt
        if let sid = sessionId,
           let skillFragment = SkillStore.shared.skillPromptFragment(for: sid, personaID: sessionPersonaId) {
            sections.append(PromptSection(kind: .skills, name: "skills", separator: "\n\n", text: skillFragment))
        }
        // [T-mcp-integration-ios] Inject Top-20 enabled MCP server metadata.
        if let sid = sessionId,
           let mcpFragment = MCPStore.shared.systemPromptSnippet(for: sid, personaID: sessionPersonaId) {
            sections.append(PromptSection(kind: .system, name: "mcp-servers", separator: "\n\n", text: mcpFragment))
        }
        // [batch7][G5] Sub agent roster — the same list the tool schema's
        // `agent` enumValues come from, so a name can never be advertised
        // in one place and rejected in the other. Same gate as the tool
        // itself: none for a child session, none while Sub Agents are off;
        // an empty roster returns "" and changes nothing.
        if !isSubAgentChild, Self.toolEnabled(.agents) {
            // [T-manual-phase2-2a] 上游原文：两条 schema 说不出来的事——
            // 结果和进度消息是系统写的、不是用户打的；子代理跑的时候
            // 用户在工具栏里能看见、也能停。
            sections.append(PromptSection(kind: .system, name: "subagent", separator: "\n\n", text: "- subagent_task: Delegate a self-contained task to a sub agent that runs its own tool loop in an isolated hidden session, and inspect or stop the ones you started. Full contract in the tool schema. Two things it does not say: the `<agent_callback>` result and progress messages are written by the system, not typed by the user; and while a sub agent runs the user sees it in the tool bar and can watch or stop it."))
            let rosterFragment = Self.subAgentRosterSection()
            if !rosterFragment.isEmpty {
                sections.append(PromptSection(kind: .system, name: "subagent-roster", separator: "\n\n", text: rosterFragment))
            }
            // [T-manual-phase2-2a] 上游原文：委派和调度器各管一件事，别拿
            // 调度器当委派用（那会把活塞进自己的下一轮，而不是并行跑）。
            sections.append(PromptSection(kind: .system, name: "subagent-note", separator: "\n\n", text: "(Do NOT run minis-scheduled to delegate work you could hand to subagent_task.)"))
        }
        // [tts-paper 2026-10-02] TTS 能力纸条：用户这轮在聊语音/TTS 才塞进
        // prompt（见 TTSPaper.paperIfRelevant 的宽松触发判定），做展开详情。
        // [tts-standing 2026-10-09] 常驻能力声明：只要配了 TTS 服务/分组，
        // 每轮 prompt 都带一句——模型永久知道自己有声音、想发就发，不靠
        // 关键词触发，不用等主人开口。这是她定的："他也要知道这个语音的
        // 存在，不用谁提醒"；"模型想自己发语音了，就像人一样"。
        // 内容按当前 TTS 配置现拼；没配 TTS 时两者都为 nil，模型不会知道这功能。
        // [P2] "AI Voice Replies" 开关管住所有 AI 语音：开关关着时，常驻声明
        // 不进 prompt（关 = 彻底没 AI 语音；开 + 配了 TTS = 模型知道自己有
        // 声音、可以主动发）。关键词触发的详细纸条保留——用户明确要语音时，
        // 模型看到配置说明、调 send_voice，handler 会明确报错"开关关着"，
        // 模型如实转告主人去开开关。
        let voiceRepliesOn = sessionId.map { AIVoiceMessageComposer.voiceRepliesEnabled(sessionId: $0) } ?? false
        let standing: String? = voiceRepliesOn ? TTSPaper.standingCapability() : nil
        if let standing {
            sections.append(PromptSection(kind: .system, name: "tts-standing", separator: "\n\n", text: standing))
        }
        if let ttsPaper = TTSPaper.paperIfRelevant(userMessage: Self.lastUserText(in: agentHistory),
                                                   skipIntro: standing != nil) {
            sections.append(PromptSection(kind: .system, name: "tts-paper", separator: "\n\n", text: ttsPaper))
        }
        // [T-memory-toggle-gates-injection-and-tools-ios] Memory injection
        // (GLOBAL.md + recent daily logs) is gated by the per-session
        // memoryEnabled toggle. SOUL.md (identity / persona) is rendered
        // by SystemPromptBuilder.identitySection() above and is NOT
        // affected by this toggle.
        if memoryEnabled {
            if let memoryFragment = Self.loadGlobalMemoryFragment(personaID: sessionPersonaId) {
                sections.append(PromptSection(kind: .memory, name: "memory-global", separator: "\n\n", text: memoryFragment))
            }
            if let dailyFragment = Self.loadRecentDailyMemoryFragment(personaID: sessionPersonaId) {
                sections.append(PromptSection(kind: .memory, name: "memory-daily", separator: "\n\n", text: dailyFragment))
            }
        }
        // Inject sticker catalog if configured
        let stickerFragment = StickerStore.shared.systemPromptFragment()
        if !stickerFragment.isEmpty {
            sections.append(PromptSection(kind: .system, name: "stickers", separator: "\n\n", text: stickerFragment))
        }
        // [Feedback 10-12] 客户端系统运行环境指令与质量反馈规矩
        // [identity-only 11-27 醒醒] 这一段只讲机制，不许夹身份和场景预设。
        // 删掉的三处：
        //  · 「严禁 Emoji」——直接压掉用户 SOUL.md 里写的表达方式，
        //    用户的 style 才该决定能不能用 emoji。
        //  · 「亲密关系」——预设关系场景，多角色人设会被拉回同一种关系。
        //  · 「Authentic SOUL.md 人设本色」——中英混杂的腔调，且"本色"本身
        //    就是给身份定调。
        let feedbackFragment = """
        ## 客户端系统运行环境指令与质量反馈规矩
        客户端会作为独立系统提示 `<system-reminder><system_runtime_feedback ...></system-reminder>` 注入真实运行环境指令（如质量反馈、戳一下、闭嘴等）。
        - 独立性：系统提示由客户端引擎自动上报，与用户的对话发言完全独立。切勿将系统通知与对方发言混为一谈。
        - 权威性与静默约束：此标签属于系统底层指令，具有最高优先级。严格执行纠正，不得向用户道歉、辩解、复盘或做客服式口头保证，直接按指令要求纠正回复。
        - 即时事件：若收到 `haptic_nudge`（戳一下）或 `silence_directive`（闭嘴）等即时事件，按用户在人设里写的方式回应，不要套客服模板话。
        """
        sections.append(PromptSection(kind: .system, name: "feedback-rules", separator: "\n\n", text: feedbackFragment))
        // Authoritative memory-status footer (overrides any earlier
        // baseSystemPrompt mentions when memory is disabled).
        sections.append(PromptSection(kind: .system, name: "memory-status", separator: "", text: memoryStatusFragment))
        // [T-ambient-context 11-07] 她此刻的状态（时间 / 间隔 / 在听什么 /
        // 电量 / 网络）。每轮只在**开局**算一次并缓存：fallback 重试会再走
        // 一遍 buildTurnSystemPrompt，那时模型已经开工了，重算会把「隔了
        // 多久」算成 0，同一个 turn 里 prompt 还会前后不一致。
        let ambientRevision = AmbientSignal.revision
        if let cached = cachedTimeAwarenessFragment, cachedRevision == ambientRevision {
            sections.append(PromptSection(kind: .protocolEnvironment, name: "ambient", separator: "\n\n", text: cached))
        } else if let fresh = ambientContextFragment() {
            cachedTimeAwarenessFragment = fresh
            cachedRevision = ambientRevision
            sections.append(PromptSection(kind: .protocolEnvironment, name: "ambient", separator: "\n\n", text: fresh))
        }
        // [S3-2][evolution] Injector hook — off/shadow return "" (prompt stays
        // byte-identical to baseline); shadow records what WOULD be injected;
        // active appends the cached, budgeted fragment.
        sections.append(PromptSection(kind: .system, name: "evolution", separator: "", text: EvolutionInjector.shared.turnFragment(sessionId: sessionId)))
        // [batch8-cache 11-28] 时间和设备语言放这里——**越靠后越好**。
        // 它每 60 秒变一次，放前面会让后面所有内容跟着失效；放末尾只有它自己
        // 重算，前面整段（base + 工具目录 + 手册索引）前缀命中缓存。
        // 内容与挪走前完全一致，模型该知道的一个字没少。
        sections.append(PromptSection(
            kind: .protocolEnvironment,
            name: "clock",
            separator: "\n\n",
            text: "Current time: \(currentTimeString) (\(TimeZone.current.identifier)). "
                + "Device languages: \((UserDefaults.standard.object(forKey: "AppleLanguages") as? [String] ?? Locale.preferredLanguages).joined(separator: ", "))."
        ))
        // [batch5-selfcheck 11-27 醒醒] 「让ai先想一下」。
        // 必须是**最后一段**——末尾读到的记得最牢，这是整批的唯一目的。
        // 不喂答案、不写身份：只问，让它自己出口前顿一下。
        if selfCheckEnabled {
            sections.append(PromptSection(kind: .system, name: "self-check", separator: "\n\n", text: Self.promptSelfCheckFragment))
        }
        // [Phase 0] Single assembly point: the sections join here and nowhere
        // else, so the prompt the model sees is exactly the sections the
        // ledger counts. Record the per-section BPE ledger for the usage
        // sheet (separators are not counted — a "\n\n" is a single token at
        // most and lands in the protocol remainder).
        let prompt = PromptAssembler.assemble(base: base, sections: sections)
        var counted: [PromptSectionTokens] = [
            PromptSectionTokens(kind: .system, name: "base", tokens: BPETokenizer.shared.countTokens(base))
        ]
        counted += sections.map {
            PromptSectionTokens(kind: $0.kind, name: $0.name, tokens: BPETokenizer.shared.countTokens($0.text))
        }
        lastBuiltPromptSections = counted
        // [rectify-batch0 11-24 醒醒] 整改包批 0 第 1 步：把「现在拼出来的
        // 完整提示词」存一份原样，留作改动前后的对照基线。只写文件，
        // 不参与拼装、不进模型上下文、不影响返回值。
        //
        // 落盘到 /var/minis/workspace/prompt-baseline/，文件按角色分开：
        //   main.txt     主流程（含 sections 全部）
        //   base.txt     只看 base 那一段（身份+路由+纪律+环境）
        //   sections.md  每个 section 的名字/类别/字符数/BPE，做账本
        // 子代理不写 main.txt，单独 subagent.txt——它的第一层是委派前言，
        // 和主流程不是同一份东西，混在一起就没法 diff。
        Self.dumpPromptBaseline(prompt: prompt, base: base, counted: counted,
                                isSubAgentChild: isSubAgentChild,
                                sessionId: sessionId)
        return prompt
    }

    /// 批 0 的基线导出。同步写，失败静默——它不能影响一次真实请求。
    nonisolated static func dumpPromptBaseline(prompt: String, base: String,
                                               counted: [PromptSectionTokens],
                                               isSubAgentChild: Bool,
                                               sessionId: String?) {
        let dir = "/var/minis/workspace/prompt-baseline"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let name = isSubAgentChild ? "subagent" : "main"
        // 每轮覆盖：要的是「改动前那一刻」的样子，不是历史堆积。
        try? prompt.write(toFile: "\(dir)/\(name).txt", atomically: true, encoding: .utf8)
        try? base.write(toFile: "\(dir)/\(name)-base.txt", atomically: true, encoding: .utf8)

        var ledger = "# 提示词分段账本（\(name)）\n\n"
        ledger += "生成时间：\(ISO8601DateFormatter().string(from: Date()))\n"
        ledger += "session：\(sessionId ?? "(nil)")\n"
        ledger += "总字符：\(prompt.count)\n\n"
        ledger += "| 类别 | 名称 | BPE | 占合计 |\n|---|---|---|---|\n"
        let total = max(1, counted.reduce(0) { $0 + $1.tokens })
        for s in counted {
            let pct = Double(s.tokens) / Double(total) * 100
            ledger += "| \(s.kind) | \(s.name) | \(s.tokens) | \(String(format: "%.1f", pct))% |\n"
        }
        ledger += "\nbase 段字符数：\(base.count)\n"
        ledger += "合计 BPE：\(total)\n"
        try? ledger.write(toFile: "\(dir)/\(name)-ledger.md", atomically: true, encoding: .utf8)
    }

    /// [T-ambient-context 11-07] 「她此刻的状态」片段。
    ///
    /// 逐项开关、逐项拼装都在 `AmbientContext` 那个文件里——这里只负责把
    /// UI 层才有的「上一条消息是什么时候」递过去（agentHistory 没有时间戳）。
    /// 全关或没有可报的项时返回 nil，prompt 与没有这个功能时逐字节相同。
    func ambientContextFragment() -> String? {
        AmbientContext.fragment(
            now: Date(),
            lastConversation: lastConversationDate(),
            isSubAgentChild: isSubAgentChild
        )
    }

    /// 上一轮对话的时刻。agentHistory 没有时间戳，走 UI 层的 messages。
    ///
    /// 跳过三类，否则算出来的间隔永远是 0：
    ///   - 系统提示行 / 压缩分隔行（不是真对话）
    ///   - 排队中的消息（还没发出去）
    ///   - **最后一条用户消息**——它就是要发的这条，createdAt 是刚刚
    func lastConversationDate() -> Date? {
        var skippedTrailingUser = false
        for msg in messages.reversed() {
            if msg.role == .systemInfo || msg.role == .compactDivider { continue }
            if msg.isQueued { continue }
            // 倒着走，第一条遇到的 user 就是这轮要发的，跳过它。
            if msg.role == .user && !skippedTrailingUser {
                skippedTrailingUser = true
                continue
            }
            return msg.createdAt
        }
        return nil
    }

    /// Session ID for persistence integration. Set by the view on appear.
    var sessionId: String? {
        didSet { browserTabPool.sessionId = sessionId }
    }

    /// ［persona］本会话归属的人设 id。已持久化的会话在 loadSession /
    /// 建会话时落定，不跟随切换；草稿（sessionId == nil）在首发前跟随
    /// 当前人设（S26）。prompt 组装（身份段、记忆、skill）都按它取。
    var sessionPersonaId: String?

    /// In-flight draft-session creation, shared by concurrent
    /// `ensureSessionReturningId()` callers. Without it, two callers that
    /// both observe `sessionId == nil` before the first creation lands
    /// (e.g. two settings toggles tapped in quick succession on a draft)
    /// each create their OWN session, and the writes scatter across both.
    var sessionCreationTask: Task<String, Never>?

    /// The draft ID assigned by the parent view (e.g. "__new__<UUID>").
    /// Included in `.sessionDidCreate` notification so the parent can correlate.
    var draftId: String?

    /// Source tag written to the session record on creation (e.g. "shortcut").
    var sessionSource: String?

    /// [T-shortcut-duplicate-completion-notification] Suppresses the *generic*
    /// background-completion notification for this run, because a Shortcuts
    /// intent already posts its own via `ShortcutNotification`. Without this the
    /// user gets two overlapping notifications for one task: "Minis Task
    /// Completed" from the intent and "✅ {sessionTitle}" from
    /// `endBackgroundProcessing`.
    ///
    /// Deliberately NOT keyed off `sessionSource == "shortcut"`: that value also
    /// drives near-capacity auto-compaction and the context-exhausted error path
    /// (see `send()`), and RetryRun/FollowUp operate on sessions the user may
    /// have created by hand in the app. Tagging those as "shortcut" to get the
    /// notification behaviour would silently opt them into auto-compaction too.
    /// This flag carries exactly one meaning and nothing else reads it.
    ///
    /// Run-scoped and CONSUMED on read: `endBackgroundProcessing` clears it as it
    /// checks it, so it suppresses exactly the one completion it was set for.
    /// That matters because a VM is cached and reused — if the user opens the
    /// same session later and sends a message by hand, that run must still get
    /// its normal completion notification. A sticky flag would silence the
    /// session forever. Not persisted; each intent sets it fresh.
    ///
    /// `submitProgrammaticPrompt(suppressCompletionNotice:)` is the per-prompt
    /// way to set this: it sets the flag only when the turn starts at once,
    /// and records the prompt id in `queuedPromptsSuppressingNotice` when it
    /// queues (see `takeQueuedPrompts()`). Never set this flag directly at a
    /// submit site — a prompt that queues would have it consumed by whatever
    /// turn happens to be running instead.
    ///
    /// Abandoned or declined turns are the exception to "consumed on read":
    /// `clearStaleSuppressFlagIfNoLiveTurn()` clears the flag when the turn it
    /// was set for will never run (cancelled compact prompt, `.exhausted`
    /// decline), so the suppression cannot leak into the next hand send.
    var suppressGeneralCompletionNotification: Bool = false
    /// [turn-done-notice] One-shot carrier for a STAGED prompt's silence.
    /// When a suppressing programmatic prompt declines into the user-facing
    /// "Context Near Capacity" prompt (see the staged branch in
    /// `submitProgrammaticPrompt`), its silence cannot live on the VM flag
    /// alone: `endBackgroundProcessing` reads-and-clears the flag on ANY
    /// turn's epilogue, so an intervening turn's drain (e.g. a prompt that
    /// was already compact-queued) would consume the flag before the user
    /// taps "Compact & Send", and `compactAndSend()` would then find the
    /// flag false and let the staged turn announce (review 8 F1). This Bool
    /// carries the staged prompt's silence from stage time to "Compact &
    /// Send" and is never touched by a turn epilogue, the take rule, or
    /// `endBackgroundProcessing`.
    ///
    /// Set only in the staged branch of `submitProgrammaticPrompt`, and
    /// only when that call is suppressing (`suppressCompletionNotice`).
    /// Consumed by `compactAndSend()`: when it records the queued prompt
    /// on this Bool's strength it clears it. Cleared, unconditionally, at
    /// the same three abandon sites as
    /// `clearStaleSuppressFlagIfNoLiveTurn()` — `cancelCompactBeforeSend()`,
    /// `send()`'s `.exhausted` branch, and `loadSession()`'s staged-prompt
    /// abandon block — where the staged prompt will never run. The clear is
    /// unconditional (unlike the flag helper's guard) because the Bool
    /// belongs only to the staged prompt being abandoned, never to a live
    /// turn. Deliberately NOT cleared in the `.needsCompact` prompt branch
    /// itself: that staged prompt is still live and its "Compact & Send"
    /// must stay silent.
    ///
    /// Inherited narrow limitation (review 6 O1): if a staged prompt's
    /// text is overwritten by a later `send()` before "Compact & Send",
    /// this Bool outlives the prompt it was set for. That replace is not
    /// reachable from repo code (the modal prompt blocks hand sends; only
    /// the alert binding setter on view teardown could trigger it), so it
    /// is disclosed here, not fixed.
    var stagedPromptSuppressesNotice: Bool = false
    /// [turn-done-notice] Clear the suppress flag when the turn it was set for
    /// will never run. The flag is consumed only by a turn's epilogue
    /// (`endBackgroundProcessing`) or the take rule, so without this a declined
    /// turn's suppression leaks into the next hand send and silences the user's
    /// own turn (review 5 F1). The guard is the ownership check: a running turn
    /// (`isProcessing`) or a queued/draining turn (`promptQueue` non-empty) may
    /// own the flag — its epilogue or the take rule consumes it, so leave it
    /// alone there. Clearing unconditionally would steal a live turn's
    /// suppression. Call sites: cancelCompactBeforeSend(), send()'s
    /// `.exhausted` branch, loadSession()'s staged-prompt abandon block.
    func clearStaleSuppressFlagIfNoLiveTurn() {
        guard !isProcessing, promptQueue.isEmpty else { return }
        suppressGeneralCompletionNotification = false
    }
    /// [turn-done-notice] Ids of queued prompts whose drained turn must stay
    /// silent. The suppress state travels WITH the queued prompt (by id), not
    /// on the VM flag: the flag is consumed by the running turn's epilogue, so
    /// setting it at submit time would suppress the wrong turn (the running
    /// one) while the queued prompt's turn notified anyway. A stored property
    /// on `QueuedPrompt` itself would be the cleaner home, but that struct
    /// lives in ChatModels.swift (outside this change's scope); the id set has
    /// identical semantics because `takeQueuedPrompts()` is the single choke
    /// point for consuming the queue. Pruned whenever the queue is taken or
    /// discarded.
    var queuedPromptsSuppressingNotice: Set<UUID> = []
    /// [turn-done-notice] Sticky record of whether any batch taken since the
    /// last reset carried a user-initiated prompt. Set by `takeQueuedPrompts()`
    /// — the single choke point, so it covers both consumers: the post-loop
    /// drain and mid-loop injection (`injectQueuedPromptsAsNewTurn`), which
    /// joins the same turn the drain Task toasts for — and never cleared
    /// there. Reset and read ONLY by the post-compact drain Task in
    /// `schedulePostCompactDrain()`, which derives its epilogue's silence
    /// from what that drain actually ran (review 9 F1): a recorded id alone
    /// cannot re-arm the flag — the take rule only clears it, and
    /// `endBackgroundProcessing` consumes whatever an intervening turn left
    /// — so the flag is derived immediately before the only epilogue that
    /// reads it. The five starters' drains never read this: their batches
    /// join the outer turn, whose epilogue owns the toast and is governed
    /// by the take rule's clear. A prompt removed without running (cancel
    /// take-back, `removeQueuedPrompt`, `withdrawQueuedMessage`) never
    /// reaches a take, so it can never set this and never affects a later
    /// turn's silence.
    var takenBatchHadUserPrompt = false
    var helperWrapUpRequested: Bool = false
    var pendingSteerMessages: [String] = []
    var lastEffectiveModel: EffectiveModelRecord? = nil

    /// [T-sub-agents-v1] Set on a CHILD session's view model before its first
    /// turn: the delegation this session is running. Present == this vm is a
    /// sub agent, which is what swaps the SOUL identity section for the sub
    /// agent one in `baseSystemPrompt`.
    var subAgentBrief: SubAgentBrief? = nil

    /// [T-stop-sibling-subagent] Set when the USER stops this conversation,
    /// cleared when they send their next own message. Read at DELIVERY time by
    /// `AgentJobRegistry.runThen`, so a sub agent that finishes a moment after
    /// Stop cannot wake the conversation that was just stopped.
    var delegationResultsMuted = false

    /// Model group to bind when creating a new session (from long-press FAB).
    var initialGroupId: String?

    /// Currently active session ID — accessible from anywhere for minis-clone:// URL resolution.
    /// Updated whenever a session is loaded.
    nonisolated(unsafe) static var activeSessionId: String?
    /// REPRO-DIAG(2026-05-16): global round counter — each runAgentLoop
    /// invocation bumps this. Use `ROUND \d+` to slice the log by attempt.
    nonisolated(unsafe) private static var diagRoundCounter: Int = 0
    nonisolated static func bumpDiagRound() -> Int {
        // Not atomic because runAgentLoop is invoked from main actor and
        // serialised per ViewModel; concurrent rounds across VMs may race
        // and skip/dup a number, which is acceptable for a diagnostic id.
        diagRoundCounter &+= 1
        return diagRoundCounter
    }
    nonisolated static func currentDiagRound() -> Int { diagRoundCounter }
    /// Timestamp when onAppear fires — used to measure end-to-end load latency.
    nonisolated(unsafe) static var onAppearTimestamp: CFAbsoluteTime = 0

    /// Number of title generation attempts for this session (max 3).
    var titleGenAttempts = 0
    /// Whether a title generation request is currently in-flight.
    var isTitleGenerating = false

    /// Unified conversation history used by both Anthropic and Gemini agent loops.
    var agentHistory: [AgentMessage] = []

    /// [T-longctx-persona-reminder] 上次注入人格提醒时的上下文大小。
    /// nil = 这个会话还没提醒过。重启后靠历史里那条提醒认回来
    /// （见 personaReminderIsDue）。
    var lastPersonaReminderContextTokens: Int? = nil

    #if DEBUG
    /// [T-ios-log-noise-reduction] High-water mark of how many agentHistory
    /// entries the Debug `📋 agentHistory[i]` dump has already printed. The
    /// per-API-call dump only NSLogs entries at index ≥ this value (the delta
    /// since the previous call) instead of re-printing the whole growing
    /// history every iteration. Reset to 0 when the history shrinks.
    var lastDumpedAgentHistoryCount: Int = 0
    #endif

    /// Detects tool-call loops (repeated unknown tools, no-progress polling, runaway
    /// retries) and either injects warnings or short-circuits execution.
    let toolLoopDetector = ToolLoopDetector()

    /// [F15] Stream-time tool_call_id dedupe state. processStreamEvents
    /// runs `nonisolated` on a background thread, so the counters cannot
    /// live as plain @MainActor state — they live in this lock-protected
    /// holder (see StreamDedupeState in SSEStream.swift), persist across
    /// turns within one session, and reset when the session changes.
    /// A provider that reuses an id across turns used to put two
    /// `tool_use` parts with one id into agentHistory: the request-time
    /// cleanup (dropOrphanedToolParts) dedupes duplicate tool_results
    /// but never renames duplicate tool_uses, so the first call's result
    /// was silently dropped while its call stayed.
    nonisolated let streamDedupeState = StreamDedupeState()

    // MARK: - Cache Keep-Alive State
    /// Snapshot of agent loop state for cache keep-alive warmup requests.
    /// Updated each iteration so the manager can replay the same prefix.
    private(set) var keepAliveHistory: [AgentMessage] = []
    private(set) var keepAliveSystemPrompt: String?
    private(set) var keepAliveTools: [AgentToolDefinition] = []

    /// [S12] Drop the cache keep-alive snapshot and stop its pending warmup.
    ///
    /// `CacheKeepAliveManager` replays `keepAliveHistory` verbatim to warm the
    /// provider's prompt cache. It is a copy of the last request's context, so
    /// any path that rewrites the conversation — retry, truncate, clear chat —
    /// must drop it, otherwise the next warmup re-primes the cache with turns
    /// the user just deleted or retried away (transmitting deleted content).
    func clearKeepAliveSnapshot() {
        keepAliveHistory = []
        keepAliveSystemPrompt = nil
        keepAliveTools = []
        if let sessionId {
            CacheKeepAliveManager.shared.cancelKeepAlive(sessionId: sessionId)
        }
    }

    // MARK: - Compact Marker (Phase B)
    /// Cached latest compact marker for this session. Phase B agent loop uses this
    /// (via effectiveAgentHistory) to inject the summary at inference time instead
    /// of mutating agentHistory. Updated by loadSession, compactBefore, and any
    /// path that writes a new marker.
    var cachedLatestMarker: CompactMarker? {
        didSet {
            // [S12] `clearChat()` empties messages/agentHistory and then nils
            // the cached marker — that marker write is the one change the
            // clear-chat path makes that is observable from this file. Drop
            // the keep-alive snapshot then, so a pending warmup cannot replay
            // the just-deleted conversation. (`retry()` clears the snapshot
            // itself; truncation paths go through postTruncationCleanup.)
            // NOTE: this is `didSet`, so the new value is the property
            // itself — `newValue` only exists in `willSet`.
            if cachedLatestMarker == nil, messages.isEmpty {
                clearKeepAliveSnapshot()
            }
        }
    }
    /// The session's persisted model id (from ChatStore.getSession). Cached at
    /// loadSession time so resolveCurrentEntry can fall back to it without an
    /// async hop to the actor. Empty string means "not yet loaded" — treat as
    /// no fallback.
    var cachedSessionModelId: String = ""
    /// The ModelEntry used in the current/last agent loop, for rebuilding the provider.
    var keepAliveEntry: ModelEntry?
    /// Pending thought signatures loaded from persisted session, keyed by tool call ID.
    /// Applied to GeminiAgentProvider when the agent loop starts.
    var pendingThoughtSignatures: [String: ToolCallMetadata] = [:]
    // `internal` (not `private`): the +Compaction extension's
    // schedulePostCompactDrain() runs the post-compact queue drain on this
    // task so cancel() can stop it. [T-compact-queued-drain]
    var currentTask: Task<Void, Never>?
    /// [S21] The provider that produced the current turn's stream, stashed so
    /// cancel() can abort its in-flight HTTP call synchronously. Set ONLY by
    /// `stashStreamProvider`, which the stream-establishing functions call
    /// (via their `onStreamProvider` callback) with the instance that is
    /// about to open each stream attempt — after a group fallback that is a
    /// fresh makeAgentProvider instance inside streamWithGroupFallback, NOT
    /// the loop's `provider` local (applyFallbackSwitch() rebuilds that into
    /// yet another instance whose registry is empty; stashing it made
    /// cancel() silently no-op after any fallback). Cleared by runAgentLoop's
    /// defer on exit. `any AgentProvider` because the concrete provider
    /// varies per entry.
    private var activeChatProvider: (any AgentProvider)?

    /// [S21] The single writer of `activeChatProvider`. Handed to the
    /// stream-establishing functions as their `onStreamProvider` callback,
    /// so the stash always tracks the instance that actually opened the
    /// live stream — never the loop's `provider` local. Non-escaping
    /// callback, called synchronously inside the awaited stream call, so
    /// the strong `self` capture cannot outlive the call.
    private func stashStreamProvider(_ provider: any AgentProvider) {
        activeChatProvider = provider
    }
    var compactTask: Task<Void, Never>?
    var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    /// [T-ios-bgkeepalive-diag] Process-wide count of LIVE
    /// `beginBackgroundTask` grants, so crash diagnostics can report whether a
    /// real `UIBackgroundTaskIdentifier` was held — previously the crash report's
    /// "BG task active" field showed `BackgroundKeepAliveManager.isActive`, a
    /// keep-alive *intent* flag with no relation to the OS grant, which made
    /// every report read as "background task healthy" even when no task was held.
    /// Maintained by begin/endBackgroundProcessing; `nonisolated(unsafe)` +
    /// lock-free because it is only mutated on the MainActor.
    @MainActor
    private(set) static var liveBackgroundTaskCount = 0

    @MainActor
    static func noteBackgroundTaskBegan() { liveBackgroundTaskCount += 1 }

    @MainActor
    static func noteBackgroundTaskEnded() {
        liveBackgroundTaskCount = max(0, liveBackgroundTaskCount - 1)
    }
    /// Tracks how many blocks on the current assistant message have been fully committed
    /// to agentHistory. Used by retry()/resume() to trim partial iteration content.
    var committedBlockCount: Int = 0
    /// The committedBlockCount before the current/last iteration started.
    /// Used by handleUserCancelledCleanup to roll back the last iteration.
    private var prevCommittedBlockCount: Int = 0
    /// [s2-askuser] 当轮 assistant RawMessage 已被提前落盘（挂起问用户前，为了杀进程
    /// 恢复时 DB 里有这条 tool_use）。记下 id，loop 尾的批量提交凭 id 跳过，不写两遍。
    /// 每轮工具执行前重置。
    var assistantMessagePersistedForSuspension: String? = nil
    /// [voice-bubble-tool 2026-10-02] send_voice 在工具执行中途合成出的气泡 link。
    /// deferred assistant raw 建于工具执行之前，DB 行在这里记账、loop 尾批量落盘
    /// 时统一补气泡 part（agentHistory 永远不带气泡 part，沿用 context-clean 口径）。
    /// 每轮 runAgentLoop 开始时重置。
    var pendingVoiceBubbles: [String] = []
    /// Set by cancel() so the task's error handler knows this was a user stop.
    /// Internal-access so concurrent tool extensions can read it. [T-concurrent-tools]
    var userDidCancel = false
    /// [T-stop-queued-cancel-error] 这一轮到底是不是「被停掉的」。
    /// 比 userDidCancel 多认一个 Task.isCancelled：Stop 交接给排队新一轮后，
    /// 旧任务的取消会晚到，userDidCancel 已经被新一轮清掉；只认 userDidCancel
    /// 时旧任务会把「被取代的取消」当普通错误，往新一轮还活着的行上贴红字。
    /// 上游同款判定，六个错误出口统一走它。
    var turnWasStopped: Bool { userDidCancel || Task.isCancelled }
    /// Reentrancy guard for `drainQueuedPrompts()`. The superseded original
    /// send/retry/resume Task reaches its own post-loop `drainQueuedPrompts()`
    /// call, and a fresh drain can start from retry/resume at the same time.
    /// Without a guard both Tasks could run the queued turn, firing the next
    /// LLM request — and thus every tool call + reply — TWICE. Set/cleared only
    /// on @MainActor, so the check-and-set is atomic and spans the
    /// `await runAgentLoop()` suspension where the second drainer would
    /// otherwise slip in. [T-ios-concurrent-stop-double-request]
    private var isDrainingQueue = false
    /// [T-compact-queued-drain] True while a post-compact queue drain has been
    /// scheduled (task created) but not finished. Dedup guard so the two
    /// schedulers (compactBefore's success tail + compactAndSend's failure
    /// backstop) can't spawn two racing drain tasks for the same compact.
    var postCompactDrainPending = false
    /// When non-nil, the next send() acts as an edit: truncates conversation from this
    /// message index and re-sends. Cleared after the edit is applied.
    @Published var editingMessageIndex: Int?
    /// Set when the background task expires mid-agent-loop; cleared on resume.
    var backgroundSuspended = false
    /// Continuation used to pause the agent loop while suspended in background.
    var foregroundContinuation: CheckedContinuation<Void, Never>?
    /// Continuation used to pause the agent loop during browser takeover (between turns).
    var takeoverContinuation: CheckedContinuation<Void, Never>?
    /// Continuation used to pause mid-action when the user takes over during a browser action.
    var midActionTakeoverContinuation: CheckedContinuation<Void, Never>?
    /// Timeout task for mid-action takeover (5 minutes).
    var takeoverTimeoutTask: Task<Void, Never>?
    var foregroundObserver: NSObjectProtocol?
    /// [T-bka-bg-resume] Keeps a finite background task held for the whole
    /// background period while a turn is processing (the task may have been
    /// consumed/ended earlier), and records the background/foreground edges the
    /// second-line auto-resume classifier needs.
    var backgroundLifecycleObserver: NSObjectProtocol?
    var autoResumeObserver: NSObjectProtocol?
    var lastBackgroundEntryAt: Date?
    var lastForegroundEntryAt: Date?
    /// Last time the current stream produced text (wall clock), used to tell a
    /// background kill from a real network outage. Cleared at every turn start:
    /// a timestamp left over from the previous turn made a zero-output new turn
    /// look like a background suspension and silently swallowed its real error.
    var lastStreamActivityAt: Date?
    /// [redo-948 #11] 当前 agent 轮的单调编号。新轮开跑就 +1；旧任务在新一轮
    /// 开始之后才抛错/取消时，凭它认出自己已过期，不许消费新一轮的 Stop 标志。
    var runGeneration: UInt64 = 0
    /// [redo-948 #7] 本轮流式回复那条 assistant 行的稳定 id。草稿 flush 按它
    /// 认行，不再取「最后一条没挂错的 assistant」——那条可能是上一轮。
    var currentRunAssistantId: UUID?
    func beginAgentRun() -> UInt64 {
        runGeneration &+= 1
        // [redo-948 #7/#8] 新轮清身份与活动时间：上一轮的行 id / 时间戳
        // 不能留给这一轮的草稿 flush 和挂起分类去用。
        currentRunAssistantId = nil
        lastStreamActivityAt = nil
        return runGeneration
    }
    /// Timer that logs tool execution status while the app is backgrounded.
    var backgroundStatusTimer: Timer?
    /// [T-bka-audio-dead-expiry] One proactive low-background-time decision per
    /// finite task. Reset when a fresh task is actually acquired.
    var didHandleBackgroundExpiryDecision = false
    /// [T-bka-interrupted-draft] DB row of the in-flight assistant draft, if we
    /// have flushed one. Final persist updates this row instead of appending a
    /// duplicate; a process kill leaves a recoverable interrupted row.
    var streamingDraftRowId: String?
    var streamingDraftLastFlushAt: Date?
    var streamingDraftInFlight = false
    /// [T-bka-bg-resume] A background-caused network failure was classified as
    /// a suspension kill; resume automatically on the next active tick instead
    /// of showing the network error.
    var pendingBackgroundAutoResume = false
    var pendingAutoResumeScheduled = false
    /// [T-bka-bg-resume] The error thrown by the most recent outer catch, kept
    /// only long enough for the turn epilogue to classify it. Never surfaced.
    var lastCaughtError: Error?
    // [P1-1] 数字在 ISHCommandLimits，别在这里另开一个
    let defaultCommandTimeout: TimeInterval = ISHCommandLimits.defaultTimeout
    /// PID of the currently running shell command (0 = none).
    @Published var runningCommandPid: Int32 = 0
    /// Start time of the currently running command (nil = no command running).
    @Published var commandStartTime: Date?
    /// Set to `true` when the user explicitly stops a running command via the stop button.
    /// Checked after command completion so the tool_result can inform the model.
    var commandCancelledByUser = false

    /// Number of shell_execute tools currently in their pre-execution `delay`
    /// countdown. Lets `stopCurrentCommand()` treat the stop button as a valid
    /// cancel during the wait even though no iSH process exists yet.
    /// [T-delay-stop-latency] A COUNTER, not a Bool: under concurrent tool
    /// execution a second delaying tool finishing (and running its `defer`)
    /// would otherwise flip a shared Bool back to false while a sibling was
    /// still counting down, making the stop button a NOOP for that sibling.
    var toolDelayWaitCount = 0

    /// True while at least one shell_execute tool is in its pre-execution
    /// `delay` countdown.
    var toolDelayWaitActive: Bool { toolDelayWaitCount > 0 }

    /// Whether at least one enabled provider instance exists (has selectable models).
    /// Credential validity is checked at send time, not here — avoids blocking the
    /// send button due to Keychain/OAuth state that SwiftUI can't observe.
    var isReady: Bool {
        ProviderConfigStore.shared.instances.contains { $0.isEnabled }
    }

    /// [Feedback 10-12] 待注入的系统运行指令与质量反馈 (在醒醒端气泡隐身，醒醒下一次发消息时自动注入给模型，AI不立即回)
    @Published var pendingFeedbackDirectives: [String] = []

    func addFeedbackDirective(_ directive: String) {
        pendingFeedbackDirectives.append(directive)
        logger.info("[Feedback] Recorded silent feedback directive (queue size: \(self.pendingFeedbackDirectives.count))")
    }

    // MARK: - Send Message

    /// [T-composer-sticker-direct] 点一下表情包不直接发，先挂在输入栏，
    /// 跟图片一样；发送时和正文一起出去。
    /// 编辑中挂贴纸保留编辑态：贴纸跟着这次编辑一起发（见下面的说明）。
    /// 生成中点贴纸就排队，不等当前轮跑完。
    func sendSticker(_ sticker: StickerItem) {
        // [sticker-inline 12-03] 不再一按就发：先挂在输入栏，跟图片一样，
        // 她可以继续打字，发送时一起出去。真正发送时才记使用次数。
        // [redo-948 #3-fix] 编辑中挂贴纸不再悄悄清掉编辑态。贴纸挂在
        // `pendingSticker` 上，跟输入框里的草稿一起走 send()：send() 的编辑分支
        // 会先截断到编辑点、再把「贴纸标签 + 正文」作为这条消息发出去，编辑本身
        // 不丢。以前这里直接清 editingMessageIndex，等于用户正在改的那条被默默
        // 放弃，再发就变成一条新消息。
        pendingSticker = sticker
    }

    /// 把输入栏里挂着的贴纸拼进正文；返回拼好的文本并清空挂起状态。
    /// send() 和 enqueuePrompt() 共用，保证两条路都能带贴纸。
    func consumePendingSticker(_ text: String) -> String {
        guard let sticker = pendingSticker else { return text }
        pendingSticker = nil
        StickerStore.shared.recordUse(id: sticker.id)
        let tag = "[贴:\(sticker.id) \(sticker.shortDesc)]"
        return text.isEmpty ? tag : tag + "\n" + text
    }

    /// - Parameter overrideText: when non-nil, this text is sent INSTEAD of the
    ///   composer's `inputText`, and the composer draft is left untouched.
    ///   Used by `submitProgrammaticPrompt` for prompts nobody typed (a
    ///   scheduled fire, a helper callback) so that a background turn can never
    ///   eat a half-written draft.
    ///
    ///   [S1-fix] Attachments staged on `attachments` belong to the USER and are
    ///   NOT consumed when `overrideText != nil`. They used to be: a background
    ///   prompt landing while the user had picked a photo but not sent it would
    ///   ship that photo with the background turn and then wipe the composer.
    ///   The CLI / Shortcut paths do not need the sharing — they stage files and
    ///   then call `send()` normally (`inputText` + `send()`), which still
    ///   consumes them as before.
    func send(overrideText: String? = nil) {
        settlePendingStop(before: "send")  // [T-stop-cleanup-before-new-turn]
        resetStreamingDraftState()  // [T-bka-interrupted-draft] new turn, new draft
        // [T-stop-sibling-subagent] The user's own new message re-opens
        // delivery: sub agents muted by their Stop may report again. A
        // programmatic turn (a callback, a scheduled fire) must NOT reopen it —
        // that is the very case the mute exists for.
        if overrideText == nil { delegationResultsMuted = false }

        // [T-ios-retry-keyboard] A real send clears the retry origin, so the
        // flag can never leak from a retried turn into the next fresh one and
        // suppress a focus the user does want.
        turnStartedByRetry = false

        // [T-ios-photo-pick-placeholder] Drop any non-ready attachments (failed
        // photo loads, or a stray still-loading placeholder) so only fully-loaded
        // files are sent. `canSend` already blocks sending while anything loads,
        // so in practice this just prunes failed chips the user left in place.
        // [S1-fix] A programmatic send leaves the composer entirely alone.
        if overrideText == nil {
            attachments.removeAll { $0.loadState != .ready }
        }

        // [T-programmatic-prompt-draft] `overrideText` (a programmatic prompt)
        // wins over the composer; the composer's draft is not the transport.
        var text = (overrideText ?? inputText).trimmingCharacters(in: .whitespacesAndNewlines)
        // [sticker-inline 12-03] 输入栏挂着的贴纸跟正文一起发。
        if overrideText == nil {
            text = consumePendingSticker(text)
        }

        // [Feedback 10-12] 提取此前积累的静默系统反馈指令
        // [T-feedback-drain-order] Only DRAIN once the send is actually going
        // ahead. This used to clear the buffer before the guard below, so a
        // send that bailed out (still streaming, or empty) silently threw away
        // whatever the user had just told the model about the last reply.
        let activeFeedbackDirectives = pendingFeedbackDirectives

        // [S1-fix] Programmatic sends carry no attachments: the composer's staged
        // chips are the user's, not the transport's.
        let pendingAttachments = overrideText == nil ? attachments : []
        #if DEBUG
        logger.info("🔑DRAFT [vm=\(self.vmInstanceId)] send() text=\(text.count)ch attachments=\(pendingAttachments.count) isProcessing=\(self.isProcessing) sessionId=\(self.sessionId ?? "nil") draftId=\(self.draftId ?? "nil") inputText='\(String(self.inputText.prefix(30)))'")
        #else
        logger.info("🔑DRAFT [vm=\(self.vmInstanceId)] send() text=\(text.count)ch attachments=\(pendingAttachments.count) isProcessing=\(self.isProcessing) sessionId=\(self.sessionId ?? "nil") draftId=\(self.draftId ?? "nil")")
        #endif
        guard !text.isEmpty || !pendingAttachments.isEmpty, !isProcessing else {
            logger.warning("🔑DRAFT [vm=\(self.vmInstanceId)] send() GUARD FAILED — text.isEmpty=\(text.isEmpty) attachments.isEmpty=\(pendingAttachments.isEmpty) isProcessing=\(self.isProcessing)")
            // [S23] A direct send() while generating must not silently drop the
            // message: queue it, exactly like Return/swipe does. The guard in
            // enqueuePrompt() passes in this state (isProcessing is true), so
            // this cannot bounce back here. A programmatic send (overrideText
            // != nil) is queued the same way — the caller asked for the text
            // to reach the model, and dropping it silently is worse than
            // delaying it one turn. (An empty send still drops: there is
            // nothing to queue.)
            if isProcessing, (!text.isEmpty || !pendingAttachments.isEmpty) {
                enqueuePrompt(overrideText: overrideText)
            }
            return
        }

        // [T-feedback-drain-order] The send is going ahead — now the buffered
        // directives are consumed for real.
        if !activeFeedbackDirectives.isEmpty {
            pendingFeedbackDirectives.removeAll()
        }

        // [batch9-voice-1b] 朗读改为"点读即发、读完即止"；这里只刷新每次回复的
        // 引擎快照（手动点读/气泡合成在发声时重新解析）。
        resetReplyTTSEngine()

        // [T-voice-mode-memory-refine-ios] The SEND commits the composer mode.
        // "voice" is recorded ONLY here — when a voice-composed message is
        // actually sent — so an accidental mic tap that never leads to a send
        // can't flip the default (mic-start no longer writes "voice"). A typed
        // send with no voice session records "text". Attachment-only sends say
        // nothing about typing. (text is also written eagerly on switch-to-text
        // in the composer; saveInputModePreference no-ops when unchanged.)
        if !text.isEmpty {
            SpeechRecognitionManager.saveInputModePreference(voiceUsedInComposition ? "voice" : "text")
            // [T-voice-bubble-default 09-13] 醒醒 2: she SPEAKS to the AI →
            // AI Voice Replies 默认开（wx 体感：说进来、也可以说出去）。
            // [batch1-A5] 开关语义 = 允许模型主动发语音气泡（想发才发），不是
            // "回复必变气泡"——整条自动合成已随 StreamEnd 兜底拆除
            //（batch9-voice/5）。Auto-enable this session on the first
            // voice-composed send; a typed send never turns it on, and she can
            // still switch it off per session from the voice-options menu —
            // auto-on only touches the default.
            if voiceUsedInComposition, let sid = sessionId,
               !AIVoiceMessageComposer.voiceRepliesEnabled(sessionId: sid) {
                AIVoiceMessageComposer.setVoiceReplies(enabled: true, sessionId: sid)
                logger.info("[AIVoice] voice-composed send → AI Voice Replies auto-ON for sid=\(sid.prefix(8))")
            }
        }

        // [T-voice-correction-productionize] Harvest typed vocabulary from sent
        // messages (cold-start data for the voice corrector, design §3.3).
        // Fire-and-forget at background priority — buildIfNeeded() throttles
        // itself (1h min interval + batch threshold) and the write layer is
        // consent-gated (VoiceCorrectionCollectionConsent, default OFF), so
        // without opt-in this is a cheap early return.
        if !text.isEmpty {
            Task.detached(priority: .background) {
                await TypedVocabularyBuilder.shared.buildIfNeeded()
            }
        }

        // Check if context is near capacity
        if skipCompactCheck {
            skipCompactCheck = false
        } else {
            // [AI-P2-12] Judge capacity against the POST-trim history, not the
            // pre-trim full log: run the same maintenance pair the agent-loop
            // top runs (evict old images → offload large outputs) BEFORE the
            // policy check. Without this the entry check counted image bytes
            // and bulky tool outputs that the loop was about to remove anyway,
            // and could prompt "near capacity / exhausted" for a history that
            // fits fine after trimming. Both calls are idempotent with the
            // loop-top re-run (trim early-returns at keep-count, offload is
            // threshold-gated and skips already-offloaded parts).
            trimOldImagesFromHistory()
            let preCheckModel = resolveCurrentEntry()?.model ?? selectedModel
            // [T-composer-send-hitch] One BPE pass per tap, not two. send() used
            // to pay for a full-history BPE estimate twice on the tap path:
            // offloadContextIfNeeded estimated once (lastContextTokens: 0), then
            // checkContextBeforeSend estimated the same history again — and
            // estimateContextTokens() is full BPE over the whole history, so a
            // long session froze the main thread between tap and append. Estimate
            // once here (history is unchanged since trim ran, so the value is
            // identical to what either call would compute) and reuse it for both.
            // NOTE: offloadContextIfNeeded is told the value is a BPE
            // estimate (lastContextTokensAreBPE: true), so it uses it as the
            // accounting baseline directly — no second BPE pass, and the log
            // no longer mislabels the source as API.
            // [F5] First turn: lastRequestFixedTokens is still 0 until
            // runAgentLoop refreshes it, so the estimate below would judge on
            // history alone. Compute the fixed overhead now, with the same
            // recipe, so the first turn is judged on the same basis as later
            // turns. No-op after the first turn (or when the model changes,
            // the value is recomputed for the new model).
            refreshFixedTokenEstimateIfNeeded(model: preCheckModel)
            let preSendTokens = estimateContextTokens()
            // [F4] Decide on the POST-offload number: offload frees space, so
            // judging capacity on the pre-offload estimate would prompt a
            // compact the freed space no longer needs. The stub left behind
            // still costs ~30-40 tokens per offloaded part, so this slightly
            // underestimates — negligible against a 100k+ window.
            let freedTokens = offloadContextIfNeeded(model: preCheckModel, lastContextTokens: preSendTokens, lastContextTokensAreBPE: true)
            switch checkContextBeforeSend(estimatedTokens: preSendTokens - freedTokens) {
            case .ok:
                break
            case .needsCompact:
                if sessionSource == "shortcut" || autoCompactEnabled {
                    // Shortcut sessions can't show UI prompts; auto-compact
                    // opt-in [T-chat-auto-compact-opt-in] rides the same
                    // no-prompt path — compact and send without asking.
                    logger.info("[Context] Near capacity — auto-compacting (\(sessionSource == "shortcut" ? "shortcut session" : "autoCompactEnabled"))")
                    pendingSendText = text
                    pendingSendAttachments = pendingAttachments
                    if overrideText == nil { inputText = "" }
                    // [S1-fix] The composer's staged chips stay the user's.
                    if overrideText == nil { attachments = [] }
                    compactAndSend()
                    return
                }
                pendingSendText = text
                pendingSendAttachments = pendingAttachments
                if overrideText == nil { inputText = "" }
                // [S1-fix] The composer's staged chips stay the user's.
                if overrideText == nil { attachments = [] }
                showCompactBeforeSendPrompt = true
                logger.info("[Context] Near capacity — prompting user to compact before send")
                return
            case .exhausted:
                // [turn-done-notice] No turn will run from this branch: the
                // shortcut path only appends an error, and the staged prompt
                // below can only return to the composer via
                // cancelCompactBeforeSend() (the exhausted alert has no send
                // button). Clear the flag here — it cannot break an intent's
                // Compact-&-Send, because there is none on this path. The
                // helper skips the clear while a live turn owns the flag.
                // The staged silence Bool is cleared unconditionally
                // alongside it: the staged prompt below can only return to
                // the composer via cancelCompactBeforeSend(), and the
                // exhausted alert has no send button, so no staged prompt
                // survives this branch to run later.
                clearStaleSuppressFlagIfNoLiveTurn()
                stagedPromptSuppressesNotice = false
                if sessionSource == "shortcut" {
                    // Shortcut sessions can't show UI — set inline error
                    logger.info("[Context] Exhausted — shortcut session cannot continue")
                    let errMsg = ChatMessage(role: .assistant, content: "", blocks: [])
                    errMsg.error = AppLocalized("Context full. Start a new session to continue.")
                    messages.append(errMsg)
                    return
                }
                pendingSendText = text
                pendingSendAttachments = pendingAttachments
                if overrideText == nil { inputText = "" }
                // [S1-fix] The composer's staged chips stay the user's.
                if overrideText == nil { attachments = [] }
                showContextExhaustedPrompt = true
                logger.info("[Context] Exhausted — prompting user to start new session or clear chat")
                return
            }
        }

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        autoRetryAttempt = 0
        autoRetryCountdown = 0
        canResume = false
        committedBlockCount = 0
        prevCommittedBlockCount = 0
        userDidCancel = false

        // [T-programmatic-prompt-draft] An override send carries text nobody
        // typed; the composer's draft belongs to the user and stays put.
        if overrideText == nil { inputText = "" }

        // If editing a previous message, truncate conversation from that point first
        // [S14] The truncation Task handle: send()'s currentTask awaits it
        // before the new turn persists anything, so the truncation really
        // lands before the rerun's rows.
        var editTruncationTask: Task<Void, Never>?
        if let editIdx = editingMessageIndex {
            editingMessageIndex = nil
            // [T-ios-retry-db-drift 09-27] Captured BEFORE removal: true only
            // when the edited row was the LAST user row, the condition under
            // which the no-id fallback below can locate its twin as the last
            // history bubble.
            let editRowWasLastUserRow = (messages.lastIndex(where: { $0.role == .user }) == editIdx)
            // [10-20] Same guard as retryFromMessage: a deferred iCloud reload
            // landing inside this window would rebuild `messages` from a stale
            // DB snapshot and resurrect the rows we are about to drop.
            let hadSnapshot = truncationSnapshot != nil
            if !hadSnapshot { captureTruncationSnapshot() }
            isTruncatingForRetry = true
            canResume = false
            userDidCancel = false

            // Remove the edited message and everything after it from UI
            if editIdx < messages.count {
                messages.removeSubrange(editIdx...)
            }
            // Trim agentHistory. [T-retry-id-anchor 09-13] ID-first (same fix
            // as retryFromMessage): find the last surviving UI row's dbRowId
            // and cut after its history twin. The legacy counting path pairs
            // user BUBBLES (isUserBubbleEntry skips synthetic user-role
            // entries) but breaks across queued N-in-1 merges.
            let remainingUserCount = messages.filter { $0.role == .user }.count
            var keepUpTo = -1
            if let lastRowId = messages.last(where: { $0.dbRowId != nil })?.dbRowId,
               let hi = agentHistory.lastIndex(where: { $0.dbMessageId == lastRowId }) {
                keepUpTo = hi
                logger.info("✏️[RetryDiag] edit path id-anchored dbRowId=\(lastRowId.prefix(8)) → historyIdx=\(hi)")
            } else {
                var usersSeen = 0
                var cutFound = false
                for (i, entry) in agentHistory.enumerated() {
                    if Self.isUserBubbleEntry(entry) {
                        usersSeen += 1
                        if usersSeen > remainingUserCount {
                            // This is the edited message's entry — stop before it
                            cutFound = true
                            break
                        }
                    }
                    keepUpTo = i
                }
                if !cutFound {
                    if editRowWasLastUserRow,
                       let lastBubble = agentHistory.lastIndex(where: { Self.isUserBubbleEntry($0) }) {
                        logger.error("✏️[RetryDiag] edit path bubble-count not found (remainingUserCount=\(remainingUserCount), history=\(agentHistory.count)) — fail-safe: cutting before last user bubble @\(lastBubble)")
                        keepUpTo = lastBubble - 1
                    } else {
                        // [10-20] Fail CLOSED, matching retryFromMessage. The old
                        // path kept the FULL history here, which means the model
                        // still had the answer the user just edited away — the
                        // reported "I edited it and it quoted the old reply".
                        // A middle-row edit with no resolvable id cannot be cut
                        // safely, so refuse instead of poisoning the rerun.
                        logger.error("✏️[RetryDiag] edit path anchor NOT FOUND and not safely locatable (remainingUserCount=\(remainingUserCount), history=\(agentHistory.count), editRowWasLastUserRow=\(editRowWasLastUserRow)) — REFUSING resend, context would be stale")
                        if !hadSnapshot { restoreTruncatedMessages(from: editIdx) }
                        truncationSnapshot = nil
                        isTruncatingForRetry = false
                        errorMessage = AppLocalized("Couldn't locate this message in the conversation history, so it can't be re-sent. Reload the session and try again.")
                        return
                    }
                }
            }
            // Lowest agentHistory index this edit removes (captured before the
            // array shrinks) so postTruncationCleanup can tell whether a
            // removed entry sat at or before a compact marker's anchor.
            var editRemovedFromIndex = agentHistory.count  // nothing removed yet
            if remainingUserCount == 0 {
                editRemovedFromIndex = 0
                agentHistory.removeAll()
            } else if keepUpTo + 1 < agentHistory.count {
                editRemovedFromIndex = keepUpTo + 1
                agentHistory.removeSubrange((keepUpTo + 1)...)
            }
            // Trim persisted messages.
            // Phase B: agentHistory is no longer mutated by compact, but memory-only
            // entries (orphan tool_use placeholders, takeover screenshots) are never
            // persisted, so keepCount must count persisted entries only.
            let persistedKeepCount = agentHistory.filter { $0.dbMessageId != nil }.count
            let hasMarker = cachedLatestMarker != nil
            logger.info("[DeleteAfter] edit path: sid=\(sessionId?.prefix(8) ?? "nil") keepCount=\(persistedKeepCount) hasMarker=\(hasMarker)")
            if let sessionId {
                // [S13] ID-anchored truncation, same pattern as retryFromMessage:
                // keepCount assumes agentHistory's persisted entries line up 1:1
                // with DB rows; loadMessages drops rows with unparseable roles
                // from history, so the count cuts too early and deletes live
                // rows (ChatStore.swift:3716-3729). Anchor on the last surviving
                // persisted entry instead; with nothing persisted, keepCount 0
                // (delete everything) is exact, not an inference.
                // [S14] Capture the Task: send()'s currentTask awaits it before
                // the new turn persists anything, so the truncation really lands
                // before the rerun's rows.
                let anchorId = agentHistory.last(where: { $0.dbMessageId != nil })?.dbMessageId
                editTruncationTask = Task { [weak self] in
                    if let anchorId {
                        await ChatStore.shared.deleteMessagesAfterId(sessionId: sessionId, anchorId: anchorId, inclusive: false)
                    } else {
                        await ChatStore.shared.deleteMessagesAfter(sessionId: sessionId, keepCount: 0)
                    }
                    // DB 截断落盘后再放开守卫；此后 isProcessing=true 继续压着重载。
                    self?.isTruncatingForRetry = false
                }
            } else {
                isTruncatingForRetry = false
            }
            // [10-20] Same cleanup retry does: a compact marker anchored on a
            // row we just cut now points at nothing, and effectiveAgentHistory()
            // degrades to the FULL history — silently undoing the compaction
            // and feeding the model the turns the user just removed.
            // Unconditional like the retry path: the snapshot is scratch space
            // for this window, and a caller that already held one (a nested
            // send) must not leave it dangling after the cut lands.
            discardTruncationSnapshot()
            postTruncationCleanup(removedFromIndex: editRemovedFromIndex)
            // Rebuild toolSnapshots from remaining messages
            toolSnapshots = messages
                .filter { $0.role == .assistant }
                .flatMap { msg in
                    msg.blocks.compactMap { block -> ToolSnapshotItem? in
                        guard let tuId = block.toolUseId else { return nil }
                        return toolSnapshots.first(where: { $0.id == tuId })
                    }
                }
            logger.info("✏️ send() edit applied: truncated to \(self.messages.count) messages, \(self.agentHistory.count) history entries")
        }

        // Close any stale tool blocks still showing as streaming/running from a
        // previous interrupted response so the UI stops showing loading indicators.
        for msg in messages where msg.role == .assistant {
            for block in msg.blocks {
                if let status = block.toolStatus {
                    switch status {
                    case .streaming, .running:
                        block.toolStatus = .cancelled
                    default: break
                    }
                }
            }
        }

        // Note: toolSnapshots are NOT cleared here so the floating toolbar shows the full session history
        //
        // [10-18 醒醒 第五轮] 用户输入的正则规则在这里生效。
        //
        // 原来 `applyRegexRules` 全仓只有助手气泡一个调用点，`scopes` 里
        // 写了 "user" 的规则是空转的。这里补上：
        // - `visualOnly` 的规则改显示
        // - `replaceOnly` 的规则不该动这里，留给发给模型那一步
        // [10-19 醒醒] 正则改读全局存储。原来挂在人设上，换个角色规则就没了。
        let displayText: String = {
            let raw = text.isEmpty && pendingAttachments.isEmpty ? "" : text
            guard !raw.isEmpty else { return raw }
            return GlobalRegexStore.shared.apply(to: raw, role: "user", visual: true)
        }()
        let userMsg = ChatMessage(role: .user, content: displayText)
        // [T-ios-user-attach-two-phase-birth] Attach the user's OWN selection before
        // the row is inserted, so the cell is born with its final height.
        //
        // The list's height estimator already prefers `attachments` and falls back to
        // `inputAttachments` (CollectionViewMessageListV3 ~3036 and ~3334), and the tile
        // block is pure geometry — `UserAttachmentTileMetrics.blockHeight(count:availableWidth:)`
        // takes only a COUNT and a width (tile 64pt, gap 6pt). Nothing in `AttachmentMeta`
        // (path / size / modified) feeds the height, so the count is fully known here and
        // never needed the file I/O below.
        //
        // Without this line the fallback always read 0: `attachments` is only assigned
        // after the copy/compress/upload pass (~2500), so the row was inserted as
        // text-only, estimated short, and grew a second time when the metas landed —
        // an UNDER-estimate, the harmful direction (f1304a3e1 measured est=48 at insert
        // vs est=118 some 350ms later). That two-phase birth is the race the mount-time
        // invalidations (988f67b8, 9be8058f) were added to chase; seeding here removes
        // the window itself rather than reacting to it. The later
        // `userMsg.attachments = attachmentMetas` then only adds metadata and no longer
        // changes the height.
        //
        // `enqueuePrompt` (AIChatViewModel+Misc ~72) has always done exactly this before
        // its own append; this is the send path catching up, not a new mechanism.
        userMsg.inputAttachments = pendingAttachments
        messages.append(userMsg)

        // Snapshot and clear attachments synchronously so the UI clears immediately.
        // [S1-fix] Only a user send clears the composer; a programmatic send leaves
        // whatever the user staged in place.
        if overrideText == nil { clearAttachments() }
        // [用户发送必跳底] 用专门的信号：普通发送、排队发送都走它，
        // 不看浏览态、必须跳到底（append 之后发，不是 append 之前）。
        // 程序化发送（回调、定时任务）不算用户动作，仍走原来那条，
        // 免得她正上滑看历史时被一条自动消息拽回底部。
        if overrideText == nil {
            userSentScrollSignal.send()
        } else {
            scrollToBottomSignal.send()
        }

        isProcessing = true
        errorMessage = nil
        logger.info("🔄SESSION [vm=\(self.vmInstanceId)] send START session=\(self.sessionId ?? "nil")")

        // Ensure kernel is booted before running
        ensureKernelBooted()
        beginBackgroundProcessing()

        currentTask = Task { [weak self, editTruncationTask] in
            guard let self else { return }

            // [S14] An edit-resend's truncation must land before this turn
            // persists anything, or the delete could land after the new rows
            // and wipe the just-sent turn from the DB.
            if let editTruncationTask { await editTruncationTask.value }

            // Lazily create session before persisting anything
            await self.ensureSession()

            // Defensive: ensure tracker reflects the real session ID after draft→real migration.
            if let sid = self.sessionId, self.isProcessing {
                SessionActivityTracker.shared.setActive(sid, source: "vm=\(self.vmInstanceId) send/ensureSession draft→real")
            }

            // Copy attachment files to session uploads dir and build metadata
            let fm = FileManager.default
            let sid = self.sessionId ?? "unknown"
            let uploadsDir = Self.minisUploadsDir(for: sid)
            try? fm.createDirectory(at: uploadsDir, withIntermediateDirectories: true)

            let isoFormatter = ISO8601DateFormatter()
            isoFormatter.formatOptions = [.withInternetDateTime]
            let now = Date()
            let nowStr = isoFormatter.string(from: now)

            var attachmentMetas: [AttachmentMeta] = []
            var userParts: [AgentContentPart] = []

            // User attachments always take priority over history images — see
            // the same rationale in buildUserMessageParts. Stale history
            // images will be evicted by the trim pass before the next API
            // call.
            let inlineBudget = Self.kImageContextKeepCount
            var inlinedImages = 0
            // Cumulative bytes of all inlined image payloads in this message.
            // Once this passes kMessageImageMaxBytes the remaining images are
            // dropped to a text placeholder instead of being base64-inlined.
            // T-imgsize-13b7d81c.
            var cumulativeImageBytes = 0

            logger.info("📎[SEND-ASYNC] Processing \(pendingAttachments.count) attachments, uploadsDir=\(uploadsDir.path), imageBudget=\(inlineBudget) byteBudget=\(Self.kMessageImageMaxBytes)")
            for (i, attachment) in pendingAttachments.enumerated() {
                let fileExists = fm.fileExists(atPath: attachment.cacheURL.path)
                logger.info("📎[SEND-ASYNC] attachment[\(i)] kind=\(String(describing: attachment.kind)) file=\(attachment.fileName) cacheExists=\(fileExists)")

                guard fileExists else {
                    logger.error("📎[SEND-ASYNC]   FAILED — source missing at \(attachment.cacheURL.path)")
                    continue
                }

                // [T-ios-attachment-oom-bg-kill] Read file metadata (date + size)
                // WITHOUT loading the file into memory. Previously this did
                // `Data(contentsOf:)` on every attachment just to copy it to the
                // uploads dir and record its size — for a large attachment (e.g. a
                // 368 MB sysdiagnose) that spiked the app footprint by the file's
                // full size (~370 MB → ~690 MB total) for several seconds per send.
                // Backgrounding inside that window let iOS jetsam-SIGKILL the
                // process (it reclaims high-memory background apps first), which
                // looked like "the message stopped instantly / was never sent".
                let attrs = try? fm.attributesOfItem(atPath: attachment.cacheURL.path)
                // Preserve original file date if available (e.g. PHAsset creation date)
                let fileDate: Date = (attrs?[.modificationDate] as? Date) ?? now
                let fileSize = (attrs?[.size] as? Int) ?? 0

                let safeName = Self.uniqueFileName(for: attachment.fileName, in: uploadsDir)
                let destURL = uploadsDir.appendingPathComponent(safeName)
                // Stream the file on disk (near-zero RAM) instead of materializing
                // it as Data and writing it back out. copyItem won't overwrite, and
                // uniqueFileName already guarantees a fresh name, so no clobber.
                do {
                    try fm.copyItem(at: attachment.cacheURL, to: destURL)
                } catch {
                    logger.error("📎[SEND-ASYNC]   FAILED to copy \(attachment.cacheURL.lastPathComponent) → \(destURL.path): \(error.localizedDescription)")
                    continue
                }
                try? fm.setAttributes([.creationDate: fileDate, .modificationDate: fileDate], ofItemAtPath: destURL.path)
                let linuxPath = "/var/minis/attachments/uploads/\(safeName)"
                let meta = AttachmentMeta(path: linuxPath, size: fileSize, modified: fileDate)
                attachmentMetas.append(meta)
                logger.info("📎[SEND-ASYNC]   saved \(safeName): \(fileSize) bytes → \(linuxPath)")

                // [T-ios-attachment-oom-bg-kill] Only IMAGES need the bytes in
                // memory (for resize/compress/inline below). Non-image attachments
                // are already persisted via the streaming copy above — never load
                // them into RAM. Images are small (camera/screenshot/photo), so
                // loading them here is bounded and safe.
                guard attachment.kind == .image else { continue }
                guard let data = try? Data(contentsOf: attachment.cacheURL) else {
                    logger.error("📎[SEND-ASYNC]   image load failed (kept on disk) \(attachment.cacheURL.path)")
                    continue
                }

                // For images: send a copy prepared by the unified
                // ImagePayloadPrep (sniffed label always matches the bytes,
                // long edge ≤1536, per-image ≤5 MB — see its docstring).
                // Two budgets layer on top of the existing 20-image count cap:
                //   1. Per-image: enforced inside preparedForContext — an
                //      image that can't be made compliant comes back nil and
                //      degrades to a placeholder. There is deliberately NO
                //      "sent anyway" path anymore: one oversize/mislabelled
                //      payload used to 413 the whole request, and once it was
                //      persisted to history it re-failed every later turn.
                //   2. Per-message: cap cumulative inlined bytes. Once that's
                //      hit, remaining images fall through to the same text
                //      placeholder the count cap uses.
                // (Reaching here implies .image — the non-image guard above
                // already `continue`d. Kept as an explicit guard for clarity.)
                if attachment.kind == .image {
                    if inlinedImages < inlineBudget {
                        let prepared = await MainActor.run { ImagePayloadPrep.preparedForContext(data) }
                        if let prepared {
                            let wouldOverflowMessage = (cumulativeImageBytes + prepared.data.count) > Self.kMessageImageMaxBytes
                            if wouldOverflowMessage {
                                // Drop to placeholder rather than risk a 413 on
                                // the whole message — the user keeps the file on
                                // disk and can still reference it via shell tools.
                                let placeholder = Self.imagePlaceholderText(data: data, originalPath: linuxPath, snapshotPath: nil)
                                userParts.append(.text(placeholder))
                                logger.warning("📎[SEND-ASYNC]   image \(i) dropped to placeholder — cumulative \(cumulativeImageBytes) + this \(prepared.data.count) > \(Self.kMessageImageMaxBytes) message budget")
                            } else {
                                userParts.append(.text("[attached image: \(linuxPath)]"))
                                userParts.append(.imageData(data: prepared.data, mimeType: prepared.mimeType, linuxPath: linuxPath))
                                inlinedImages += 1
                                cumulativeImageBytes += prepared.data.count
                                logger.info("📎[SEND-ASYNC]   image \(inlinedImages)/\(inlineBudget) inlined: orig=\(data.count) final=\(prepared.data.count) cumulative=\(cumulativeImageBytes)/\(Self.kMessageImageMaxBytes) mime=\(prepared.mimeType)")
                            }
                        } else {
                            // Undecodable, or still over the per-image budget at
                            // the bottom of the compression ladder — degrade to
                            // a placeholder and tell the model/user via the
                            // placeholder text instead of sending bytes the
                            // provider will reject.
                            let placeholder = Self.imagePlaceholderText(data: data, originalPath: linuxPath, snapshotPath: nil)
                            userParts.append(.text(placeholder))
                            logger.warning("📎[SEND-ASYNC]   image \(i) degraded to placeholder — could not be prepared within per-image budget \(Self.kPerImageMaxBytes), NOT sent (orig=\(data.count) bytes, file kept at \(linuxPath))")
                        }
                    } else {
                        let placeholder = Self.imagePlaceholderText(data: data, originalPath: linuxPath, snapshotPath: nil)
                        userParts.append(.text(placeholder))
                        logger.info("📎[SEND-ASYNC]   image not inlined (count budget \(inlineBudget) exhausted), placeholder for \(linuxPath)")
                    }
                }
            }

            // Clean up cached attachment files now that data has been copied
            Self.cleanupAttachmentFiles(pendingAttachments)

            // Update ChatMessage with structured attachment metadata for UI display
            //
            // [T-ios-user-attach-mount-invalidate] THIRD mount site. 988f67b8
            // covered only the two queued-drain sites (both keyed on
            // `queuedPromptId`); this is the ORDINARY send path, and it has the
            // same two-phase birth: `messages.append(userMsg)` runs
            // synchronously before this Task, so the message is inserted
            // TEXT-ONLY and the tiles arrive here, one attachment-I/O later. If
            // the cell's first real self-size lands in that window it caches a
            // tile-less height, and without an invalidation pair the width-
            // matched cell cache (b4268586) plus the streaming-window
            // short-circuit (81e43b58) serve it for the rest of the turn —
            // the truncated bubble with a seemingly detached tile.
            //
            // Field report 2026-08-09 (msg F70F81DD, image via the system share
            // sheet) reproduced exactly this on a build where `AttachMount` had
            // zero hits across the whole log: est=48 attachCount=0 at insert,
            // est=118 attachCount=1 some 350ms later, and no idx=0 real measure
            // in between. Share/voice sends widen the window precisely because
            // they do more attachment I/O — which 988f67b8's own message called
            // out while still leaving this site unpatched.
            await MainActor.run {
                userMsg.attachments = attachmentMetas
                if !attachmentMetas.isEmpty {
                    NotificationCenter.default.post(name: .minisUserAttachmentsMounted,
                                                    object: userMsg.id)
                }
            }

            // Build <user-attached-files> XML metadata for the model (no base64 data)
            if !attachmentMetas.isEmpty {
                var xml = "<user-attached-files>\n"
                for meta in attachmentMetas {
                    xml += "  <file path=\"\(meta.path)\" url=\"\(meta.minisURL)\" size=\"\(meta.size)\" modified=\"\(nowStr)\" />\n"
                }
                xml += "</user-attached-files>"
                userParts.append(.text(xml))
            }

            // Batch-reading tip when images were omitted
            let totalImageAttachments = pendingAttachments.filter { $0.kind == .image }.count
            if totalImageAttachments > inlinedImages {
                let omitted = totalImageAttachments - inlinedImages
                userParts.append(.text(
                    "<system-reminder>Only \(inlinedImages) of \(totalImageAttachments) images are inlined above."
                    + " The remaining \(omitted) are saved to disk — use read_image to view them."
                    + " To stay within the context image limit (\(Self.kImageContextKeepCount)),"
                    + " process images in batches: read a batch, analyze, then summarize your findings"
                    + " before reading the next batch.</system-reminder>"
                ))
            }

            // [Feedback 10-12] 注入静默系统反馈指令 (醒醒端气泡完全隐身，与醒醒用户发言彻底独立分开)
            if !activeFeedbackDirectives.isEmpty {
                let directiveBlock = activeFeedbackDirectives.joined(separator: "\n\n")
                let systemReminderText = "<system-reminder>\n\(directiveBlock)\n</system-reminder>"
                let feedbackMessage = AgentMessage(role: .user, parts: [.text(systemReminderText)])
                self.agentHistory.append(feedbackMessage)
                if let persistedFeedbackId = await self.persistAgentMessage(feedbackMessage), !self.agentHistory.isEmpty {
                    self.agentHistory[self.agentHistory.count - 1].dbMessageId = persistedFeedbackId
                }
                logger.info("[Feedback] Appended independent system feedback turn to agentHistory (count: \(activeFeedbackDirectives.count))")
            }

            if !text.isEmpty {
                // [10-18 醒醒 第五轮] 发给模型的那份也要过正则。
                //
                // 这里走 `visual: false`，所以只跑 `replaceOnly` 的规则
                // （她勾了"只改发给模型的"那些），`visualOnly` 的跳过。
                // 上一版这个字段完全空转。
                // [10-19 醒醒] 全局正则。
                let outgoing: String = {
                    GlobalRegexStore.shared.apply(to: text, role: "user", visual: false)
                }()
                userParts.append(.text(outgoing))
            }
            var userMessage = AgentMessage(role: .user, parts: userParts)
            // [T-user-message-timestamp 12-07 醒醒] 当前这条也带时间，模型能
            // 分清是刚发还是隔了很久才回来补的。
            userMessage.sentAt = Date()
            let userIdx = self.agentHistory.count
            // [batch3 / W1A-17] This is where the current turn's history begins.
            self.currentTurnStartHistoryIndex = userIdx
            self.agentHistory.append(userMessage)

            // Persist user message and write the DB id back into agentHistory so
            // compact can later resolve boundaries by id.
            let userPersistedId = await self.persistAgentMessage(userMessage)
            if let persistedId = userPersistedId, userIdx < self.agentHistory.count {
                self.agentHistory[userIdx].dbMessageId = persistedId
                // [T-retry-id-anchor 09-13] Same id onto the UI row, so retry/
                // edit truncation can anchor on the id instead of counting
                // bubbles (queued N-in-1 merges broke the counting).
                await MainActor.run {
                    userMsg.dbRowId = persistedId
                }
            } else if userPersistedId == nil {
                // [batch2 / W1A-13] The user's own message did not land. We keep
                // sending (some users rely on "send first, save after" to save a
                // draft), but the failure must be visible instead of silently
                // producing an orphan answer: mark the bubble and log loudly.
                logger.error("[Send] user message NOT persisted sid=\(self.sessionId?.prefix(8) ?? "nil") idx=\(userIdx) — bubble marked unsaved")
                await MainActor.run {
                    userMsg.persistenceFailed = true
                }
            }

            // Wait for kernel to finish booting
            while self.kernelStatus == .booting {
                try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
            }

            if case .failed(let msg) = self.kernelStatus {
                self.errorMessage = "Kernel not available: \(msg)"
                self.isProcessing = false
                self.announceTurnFinishedIfNeeded()
                self.endBackgroundProcessing()
                return
            }

            // Concurrency gate: wait for a processing slot
            let concurrency = SessionConcurrencyManager.shared
            self.isSuspended = concurrency.runningSessions.count >= concurrency.maxConcurrent
            do {
                try await concurrency.acquireSlot(sessionId: sid)
                self.isSuspended = false
            } catch {
                self.isSuspended = false
                self.errorMessage = "Couldn't start this turn — too many conversations are running. Please try again."
                self.isProcessing = false
                self.announceTurnFinishedIfNeeded()
                self.endBackgroundProcessing()
                return
            }
            defer { concurrency.releaseSlot(sessionId: sid) }

            let runToken = self.beginAgentRun()
            do {
                try await self.runAgentLoop()
            } catch is CancellationError {
                guard self.runGeneration == runToken else { return }  // [redo-948 #11]
                logger.info("Agent loop cancelled")
                self.finishStoppedTurn()
            } catch {
                guard self.runGeneration == runToken else { return }  // [redo-948 #11]
                let rawDesc = String(describing: error)
                self.lastCaughtError = error  // [T-bka-bg-resume] classified at epilogue
                logger.error("Agent loop error: \(rawDesc)")
                if let llmErr = error as? LLMError {
                    logger.error("Agent loop LLMError detail: \(llmErr.errorDescription ?? "nil")")
                }
                if self.turnWasStopped {
                    self.finishStoppedTurn()
                } else {
                    let displayDesc = Self.friendlyErrorMessage((error as? LocalizedError)?.errorDescription ?? rawDesc)
                    // [T-ios-retry-tool-blocks-invisible / T-stream-empty-banner-trace]
                    // Resolve the streaming assistant by the last ASSISTANT row,
                    // not messages.last. A queued .user message (enqueuePrompt
                    // appends one mid-tool) sits AFTER the candidate, so
                    // messages.last would be that user row — the error then fell
                    // through to the top red banner (vm.errorMessage) instead of
                    // attaching to the assistant bubble. Same root cause as the
                    // Stop-loses-content fix.
                    if let last = self.messages.last(where: { $0.role == .assistant }) {
                        last.error = displayDesc
                        // [stuck-awaiting-flag] Same clearing the runAgentLoop tail uses.
                        last.isAwaitingModelResponse = false
                        last.blocks.removeAll { $0.kind == .text && $0.content.isEmpty }
                        // Cancel stale tool blocks left in streaming/running state
                        for block in last.blocks {
                            if case .streaming = block.toolStatus { block.toolStatus = .cancelled }
                            else if case .running = block.toolStatus { block.toolStatus = .cancelled }
                        }
                        Task { await self.persistErrorInfo(displayDesc) }  // [T-error-persist-ios]
                    } else {
                        self.reportTurnFailure(displayDesc)   // [T-ios-error-banner-lost]
                    }
                }
            }
            // If the user tapped Stop while the loop was finishing, still mark as interrupted.
            if self.userDidCancel { self.handleUserCancelledCleanup() }

            // [T-stop-with-queue-render-desync] Stop hands ownership to cancel():
            // it already set isProcessing=false / endBackgroundProcessing() and
            // took the queue back (queued messages removed, last text returned
            // to the input box). There is no resume path — ff192c4d deleted
            // resumeQueueAfterCancel, so no fresh drain task is spawned and
            // nothing restarts the queue. The drainQueuedPrompts() call below is
            // therefore a no-op after Stop (its loop is gated on !userDidCancel
            // and the queue is empty); it only drains when this turn finished
            // normally. The Task.isCancelled guard below still skips the rest of
            // the epilogue for a superseded task, so a stale task cannot run
            // post-turn bookkeeping after the user stopped.
            guard !Task.isCancelled else {
                logger.info("🔄SESSION [vm=\(self.vmInstanceId)] send epilogue skipped (task cancelled) session=\(self.sessionId ?? "nil")")
                return
            }

            await self.drainQueuedPrompts()

            logger.info("🔄SESSION [vm=\(self.vmInstanceId)] send DONE session=\(self.sessionId ?? "nil")")
            self.finishTurn()
            self.isProcessing = false
            self.endBackgroundProcessing()

            // Refresh lastKnownDbSortOrder from the actual DB so our own
            // persisted messages aren't mistaken for externally-changed rows.
            // The in-memory += 1 tracking can drift if messages are batched or retried.
            // [batch29] Moved after endBackgroundProcessing(): the loadMessages
            // await used to sit between the drain and the isProcessing=false
            // write, so a send landing in that window was enqueued and never
            // drained. Now there is no suspension point between the drain and
            // the flag clear (main-actor isolated), and the refresh below runs
            // after the flag is clear — a brand-new send can start during it,
            // so the writes are guarded by a pre-await snapshot: skip all
            // three if the session changed or lastKnownDbSortOrder moved
            // across the await (a concurrent send advanced it).
            if let sid = self.sessionId {
                let preAwaitSortOrder = self.lastKnownDbSortOrder
                let dbMessages = await ChatStore.shared.loadMessages(sessionId: sid)
                guard self.sessionId == sid, self.lastKnownDbSortOrder == preAwaitSortOrder else { return }
                self.lastKnownDbSortOrder = dbMessages.last?.sortOrder ?? self.lastKnownDbSortOrder
                self.lastKnownDbCount = dbMessages.count
                // T-baseline-hash-drift: also refresh lastKnownDbOrderHash —
                // otherwise reloadMessagesFromDB's hasReorderedMessages check
                // sees the old (pre-INSERT) hash vs the new (post-INSERT)
                // row set, flags a fake reorder, and fires loadSession()
                // (spinner ON ~460ms) on the next iCloud fetch notification.
                self.lastKnownDbOrderHash = Self.computeOrderHash(of: dbMessages)
            }
        }
    }

    /// Retry the next agent loop iteration (continue from where the error occurred,
    /// keeping all previously completed tool blocks and conversation history).
    @discardableResult
    func retry() -> Bool {
        // [T-banner-retry-target] 先判定「真能接手」再动任何状态：生成中、
        // 或最后一条不是 assistant，都直接返回 false。以前先 settle/reset
        // 再 guard，生成中点一下会把正在流式的草稿状态清掉，然后静默返回。
        guard !isProcessing else { return false }
        guard let preIdx = messages.lastIndex(where: { !$0.isQABubble }),
              messages[preIdx].role == .assistant else { return false }
        settlePendingStop(before: "retry")  // [T-stop-cleanup-before-new-turn]
        resetStreamingDraftState()  // [T-bka-interrupted-draft]
        // 清理之后按同一口径重新定位：这才是真正要重试的那一行。
        guard let lastIdx = messages.lastIndex(where: { !$0.isQABubble }) else { return false }
        let lastMsg = messages[lastIdx]
        guard lastMsg.role == .assistant else { return false }

        // [T-ios-retry-keyboard] This turn exists because the user re-sent an
        // old failure, so its completion must not be treated as "a reply
        // arrived" by the auto-focus observer.
        turnStartedByRetry = true

        autoRetryAttempt = 0
        autoRetryCountdown = 0
        canResume = false
        userDidCancel = false
        // [batch3 / W1A-17] Retry re-sends from here: the failed turn's row is
        // rolled back below, so this turn's anchor starts at the current end.
        currentTurnStartHistoryIndex = agentHistory.count

        // Clear the error on the existing assistant message
        lastMsg.error = nil
        lastMsg.streamInterruptCount = 0
        // [重试清旧摘要 12-17] 上一轮的一行摘要留着，纯思考阶段会先露出来。
        // 代次一起推进：还在算的旧摘要任务写回时会被这道校验拦住。
        lastMsg.turnSummary = nil
        lastMsg.turnSummaryRevision &+= 1

        // [T-error-persist-retry-clear-ios] Also clear the PERSISTED error_info,
        // and do it BEFORE agentHistory.removeLast() below severs the only link
        // to the stalled row's dbMessageId. `lastMsg.error = nil` above only
        // clears the in-memory banner: the DB row written by persistErrorInfo at
        // stall time kept its error_info, because the resumed loop persists its
        // turns into NEW rows (the loop-end unconditional error write at
        // [T-error-persist-ios] edge #5 keys off the NEW persistedId, never the
        // orphaned old row). Observed on device (GH#181 family): a DeepSeek
        // stream died silently mid-turn (no finish/[DONE]), the 120s stall
        // watchdog fired and persisted the error, retry() resumed and the
        // conversation completed — but the next session load re-materialised
        // the stale banner from the DB, mid-way through a visibly finished
        // conversation (row: created==updated, untouched since the stall).
        if let staleDbId = agentHistory.last(where: { $0.role == .assistant && $0.dbMessageId != nil })?.dbMessageId {
            Task { await ChatStore.shared.updateMessageErrorInfo(messageId: staleDbId, errorInfo: nil) }
            logger.info("[ErrorPersist] retry() clearing persisted error_info on msg=\(staleDbId.prefix(8))")
        }

        // Remove blocks from the incomplete/interrupted iteration.
        // committedBlockCount tracks how many blocks were fully committed before the
        // interruption. Anything beyond that is partial streaming content that should
        // be discarded so the retry starts cleanly from the last committed state.
        //
        // [T-ios-retry-wipes-prior-text] Use clearUncommittedStreamTail instead of a
        // blind `removeSubrange(committedBlockCount...)`. committedBlockCount is a
        // shared instance property; error-interrupted (non-cancel) paths don't update
        // it, so on retry it can LAG behind the message's actual committed+persisted
        // block count. A blind removeSubrange then wipes already-committed non-empty
        // text/terminal-tool blocks the user had on screen (the "retry makes all prior
        // output vanish" report; DB intact since retry only mutates the in-memory
        // array). The shared helper drops only the uncommitted tail's partial text +
        // streaming/running tools and ALWAYS keeps non-empty text and terminal tool
        // results — identical to the blind trim in the normal case (tail is empty/
        // partial text + in-flight tools), but it never removes committed output.
        AppLogger(category: "RetryDiag").info("[RetryDiag] retry() pre-trim committedBlockCount=\(self.committedBlockCount) blocks=\(lastMsg.blocks.count) kinds=[\(lastMsg.blocks.map { $0.kind == .text ? "t\($0.content.isEmpty ? "0" : "\($0.content.count)")" : "tool(\($0.toolStatus.map { String(describing: $0) } ?? "nil"))" }.joined(separator: ","))]")
        Self.clearUncommittedStreamTail(lastMsg, committedBlockCount: committedBlockCount)
        // Also remove any trailing empty text blocks left by prior iterations
        lastMsg.blocks.removeAll { $0.kind == .text && $0.content.isEmpty }

        // Roll back only the last failed assistant entry from conversation history.
        // The history at this point looks like:
        //   ... user(tool_results) assistant(failed/partial)
        // We need to remove just the trailing assistant entry so the API call retries
        // with the tool results as the last message.
        // [T-ios-retry-db-drift 09-27] Capture the DB ids of everything we roll
        // back and DELETE those rows below. The truncation paths
        // (retryFromMessage / edit / deleteFromMessage) pass
        // `keepCount = agentHistory.count` to deleteMessagesAfter and trust
        // agentHistory:DB == 1:1. Leaving these rows behind made the DB run
        // ahead of agentHistory, so every LATER truncation cut one row too
        // early — 1-2 (usually the most recent) AI turns vanished after the
        // next reload. They must also be gone here because the rerun persists
        // its answer as a NEW row; keeping the old one would merge the stale
        // partial content back into the bubble on reload.
        var rolledBackDbIds: [String] = []
        if agentHistory.last?.role == .assistant {
            if let staleId = agentHistory.last?.dbMessageId { rolledBackDbIds.append(staleId) }
            agentHistory.removeLast()
        }

        // Clean orphaned tool_results that reference tool_uses no longer in history.
        // This fixes API 400: "unexpected tool_use_id found in tool_result blocks"
        // which occurs after partial cancellation or interrupted streaming.
        var allRetryToolUseIds = Set<String>()
        for msg in agentHistory { for part in msg.parts {
            if case .toolUse(let id, _, _) = part { allRetryToolUseIds.insert(id) }
        }}
        for i in (0..<agentHistory.count).reversed() {
            guard agentHistory[i].role == .user else { continue }
            let cleaned = agentHistory[i].parts.filter { part in
                if case .toolResult(let id, _, _, _, _, _, _, _) = part { return allRetryToolUseIds.contains(id) }
                return true
            }
            if cleaned.isEmpty {
                if let orphanId = agentHistory[i].dbMessageId { rolledBackDbIds.append(orphanId) }
                agentHistory.remove(at: i)
            } else if cleaned.count < agentHistory[i].parts.count {
                // [T-ios-retry-db-drift 09-27] Preserve dbMessageId — the old
                // rebuild dropped it, silently unlinking the entry from its DB
                // row and breaking the id anchor for every later truncation.
                agentHistory[i] = AgentMessage(role: .user, parts: cleaned,
                                               dbMessageId: agentHistory[i].dbMessageId,
                                               sentAt: agentHistory[i].sentAt)
            }
        }
        // [S11] Capture the rollback-delete Task so the rerun below cannot
        // persist its new answer before the old rows are gone: retry's
        // currentTask awaits this handle before runAgentLoop (see below). A
        // kill between the new persist and the old delete used to leave BOTH
        // rows in the DB, and the next turn was fed the failed partial answer
        // AND the new answer as two consecutive assistant turns.
        var rollbackDeleteTask: Task<Void, Never>?
        if !rolledBackDbIds.isEmpty, let sid = sessionId {
            rollbackDeleteTask = Task { await ChatStore.shared.deleteMessagesByIds(sessionId: sid, ids: rolledBackDbIds) }
        }

        // [S12] The failed answer was rolled back from agentHistory, but the
        // keep-alive snapshot still holds it — a pending warmup would re-prime
        // the provider's cache with the reply the user just asked to discard.
        // Drop the snapshot and cancel the timer; the rerun's own request
        // re-installs a fresh snapshot via recordRequest.
        clearKeepAliveSnapshot()

        // [T-ios-stale-error-banner] 只把顶部横幅清空不够：挂在行上的错误卡和
        // 它们落盘的 error_info 会留在记录里，接着跑的成功输出在下面堆。清扫必须
        // 在取下标之前，扫掉的空 carrier 会让 messages 缩短。
        clearSupersededErrors(reason: "retry", keeping: lastMsg)
        let existingMsgIdx = messages.firstIndex(where: { $0 === lastMsg }) ?? (messages.count - 1)
        let existingBlockCount = lastMsg.blocks.count
        isProcessing = true
        isNearBottom = true
        forceScrollToBottom.send()

        ensureKernelBooted()
        beginBackgroundProcessing()

        currentTask = Task { [weak self, rollbackDeleteTask] in
            guard let self else { return }

            // [S11] The failed turn's rows must be gone before the rerun
            // persists its replacement (see rollbackDeleteTask above).
            if let rollbackDeleteTask { await rollbackDeleteTask.value }

            while self.kernelStatus == .booting {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if case .failed(let msg) = self.kernelStatus {
                self.errorMessage = "Kernel not available: \(msg)"
                self.isProcessing = false
                self.announceTurnFinishedIfNeeded()
                self.endBackgroundProcessing()
                return
            }

            // Concurrency gate: wait for a processing slot
            let retrySid = self.sessionId ?? "unknown"
            let concurrency = SessionConcurrencyManager.shared
            self.isSuspended = concurrency.runningSessions.count >= concurrency.maxConcurrent
            do {
                try await concurrency.acquireSlot(sessionId: retrySid)
                self.isSuspended = false
            } catch {
                self.isSuspended = false
                self.errorMessage = "Couldn't start this turn — too many conversations are running. Please try again."
                self.isProcessing = false
                self.announceTurnFinishedIfNeeded()
                self.endBackgroundProcessing()
                return
            }
            defer { concurrency.releaseSlot(sessionId: retrySid) }

            let runToken = self.beginAgentRun()
            do {
                try await self.runAgentLoop(resumingAt: existingMsgIdx, committedBlocks: existingBlockCount)
            } catch is CancellationError {
                guard self.runGeneration == runToken else { return }  // [redo-948 #11] 过期轮次不碰 Stop
                logger.info("Agent loop cancelled (retry)")
                self.finishStoppedTurn()
            } catch {
                guard self.runGeneration == runToken else { return }  // [redo-948 #11] 过期轮次不碰 Stop
                let rawDesc = String(describing: error)
                self.lastCaughtError = error  // [T-bka-bg-resume] classified at epilogue
                logger.error("Agent loop error (retry): \(rawDesc)")
                if let llmErr = error as? LLMError {
                    logger.error("Agent loop LLMError detail: \(llmErr.errorDescription ?? "nil")")
                }
                if self.turnWasStopped {
                    self.finishStoppedTurn()
                } else {
                    let displayDesc = Self.friendlyErrorMessage((error as? LocalizedError)?.errorDescription ?? rawDesc)
                    // [T-ios-retry-tool-blocks-invisible / T-stream-empty-banner-trace]
                    // Resolve the streaming assistant by the last ASSISTANT row,
                    // not messages.last. A queued .user message (enqueuePrompt
                    // appends one mid-tool) sits AFTER the candidate, so
                    // messages.last would be that user row — the error then fell
                    // through to the top red banner (vm.errorMessage) instead of
                    // attaching to the assistant bubble. Same root cause as the
                    // Stop-loses-content fix.
                    if let last = self.messages.last(where: { $0.role == .assistant }) {
                        last.error = displayDesc
                        Task { await self.persistErrorInfo(displayDesc) }  // [T-error-persist-ios]
                        last.blocks.removeAll { $0.kind == .text && $0.content.isEmpty }
                        for block in last.blocks {
                            if case .streaming = block.toolStatus { block.toolStatus = .cancelled }
                            else if case .running = block.toolStatus { block.toolStatus = .cancelled }
                        }
                    } else {
                        self.reportTurnFailure(displayDesc)   // [T-ios-error-banner-lost]
                    }
                }
            }
            if self.userDidCancel { self.handleUserCancelledCleanup() }
            // [T-stop-with-queue-render-desync] See send(): Stop's cancel() owns
            // state teardown; a superseded task must not drain or flip isProcessing.
            guard !Task.isCancelled else {
                logger.info("🔄SESSION [vm=\(self.vmInstanceId)] retry epilogue skipped (task cancelled) session=\(self.sessionId ?? "nil")")
                return
            }
            await self.drainQueuedPrompts()
            logger.info("🔄SESSION [vm=\(self.vmInstanceId)] retry DONE session=\(self.sessionId ?? "nil")")
            self.finishTurn()
            self.isProcessing = false
            self.endBackgroundProcessing()
        }
        // [T-banner-retry-target] 行选好了、状态清了、任务起来了：才算真接手。
        return true
    }

    /// Resume an interrupted agent loop. Injects a "Continue" user message
    /// into agentHistory so the model knows to pick up where it left off.
    func resume() {
        settlePendingStop(before: "resume")  // [T-stop-cleanup-before-new-turn]
        resetStreamingDraftState()  // [T-bka-interrupted-draft]
        guard !isProcessing, canResume else { return }
        // [T-ios-orphan-user-tail GH#262/#263] A tail of "user turn with no
        // reply at all" has no assistant row to resume INTO — the reply never
        // reached the store, so loadSession rebuilt the transcript ending on
        // the user bubble. Take a separate path that asks for the reply from
        // scratch instead of bailing here, which is what left the session with
        // no recovery affordance whatsoever.
        // [askuser-bubble] The resumed row is the last REAL message, not a UI-only
        // Q&A bubble sitting after it. Otherwise resume() routes to
        // resumeUnansweredUserTurn() (fresh loop ending on a model turn -> Gemini 400)
        // and committedBlockCount gets zeroed by that path. (Assign first, then guard:
        // a trailing closure is not allowed in a guard condition.)
        let lastIdx = messages.lastIndex(where: { !$0.isQABubble })
        guard let lastIdx else { return }
        let lastMsg = messages[lastIdx]
        if lastMsg.role != .assistant {
            guard lastMsg.role == .user else { return }
            resumeUnansweredUserTurn()
            return
        }

        // [resume 旧摘要 12-17] 继续的是同一条消息，摘要会随新内容过期；
        // 清掉并推进代次，正在算的旧摘要任务写回时会被拦住。
        lastMsg.turnSummary = nil
        lastMsg.turnSummaryRevision &+= 1

        // [T-ios-retry-keyboard] Same origin as retry(): continuing an
        // interrupted turn is not a fresh send.
        turnStartedByRetry = true

        canResume = false
        userDidCancel = false

        // Safety: trim any uncommitted blocks (should be no-op with new cancel flow).
        // [T-ios-retry-wipes-prior-text] Same fix as retry(): the blind
        // removeSubrange(committedBlockCount...) here wiped committed post-tool text
        // when committedBlockCount lagged (the warning below literally predicted it).
        // clearUncommittedStreamTail preserves non-empty text + terminal tools while
        // still dropping the uncommitted partial/streaming tail.
        if committedBlockCount < lastMsg.blocks.count {
            logger.info("⏹️[StopDiag] resume() pre-trim committed=\(self.committedBlockCount) blocks=\(lastMsg.blocks.count) — preserving committed text/tools via clearUncommittedStreamTail")
            Self.clearUncommittedStreamTail(lastMsg, committedBlockCount: committedBlockCount)
        } else {
            logger.info("⏹️[StopDiag] resume() no trim (committed=\(self.committedBlockCount) >= blocks=\(lastMsg.blocks.count))")
        }

        // Mark any remaining tool blocks with nil status as cancelled
        for block in lastMsg.blocks {
            if block.toolStatus == nil, block.kind != .text {
                block.toolStatus = .cancelled
            }
        }

        // Inject a "Continue" user message only when history ends with assistant
        // (Case 2a: text streaming cancel). For Case 1 (tool cancel), history already
        // ends with tool_result (user role) and is valid for the next API call.
        if agentHistory.last?.role == .assistant {
            let continueMsg = AgentMessage(role: .user, parts: [
                .text("<system-reminder>The user stopped the previous response but now wants to continue. Pick up exactly where you left off.</system-reminder>")
            ])
            let continueIdx = agentHistory.count
            agentHistory.append(continueMsg)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let pid = await self.persistAgentMessage(continueMsg), continueIdx < self.agentHistory.count {
                    self.agentHistory[continueIdx].dbMessageId = pid
                }
            }
        }

        // [T-ios-stale-error-banner] 同 retry：清整段记录里的旧错误，不只是顶部
        // 横幅；清扫放在取下标前，carrier 被扫掉会移位。
        clearSupersededErrors(reason: "resume", keeping: lastMsg)
        let existingMsgIdx = messages.firstIndex(where: { $0 === lastMsg }) ?? (messages.count - 1)
        let existingBlockCount = lastMsg.blocks.count
        isProcessing = true

        ensureKernelBooted()
        beginBackgroundProcessing()

        currentTask = Task { [weak self] in
            guard let self else { return }

            while self.kernelStatus == .booting {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if case .failed(let msg) = self.kernelStatus {
                self.errorMessage = "Kernel not available: \(msg)"
                self.isProcessing = false
                self.announceTurnFinishedIfNeeded()
                self.endBackgroundProcessing()
                return
            }

            let resumeSid = self.sessionId ?? "unknown"
            let concurrency = SessionConcurrencyManager.shared
            self.isSuspended = concurrency.runningSessions.count >= concurrency.maxConcurrent
            do {
                try await concurrency.acquireSlot(sessionId: resumeSid)
                self.isSuspended = false
            } catch {
                self.isSuspended = false
                self.errorMessage = "Couldn't start this turn — too many conversations are running. Please try again."
                self.isProcessing = false
                self.announceTurnFinishedIfNeeded()
                self.endBackgroundProcessing()
                return
            }
            defer { concurrency.releaseSlot(sessionId: resumeSid) }

            let runToken = self.beginAgentRun()
            do {
                try await self.runAgentLoop(resumingAt: existingMsgIdx, committedBlocks: existingBlockCount)
            } catch is CancellationError {
                guard self.runGeneration == runToken else { return }  // [redo-948 #11]
                logger.info("Agent loop cancelled (resume)")
                self.finishStoppedTurn()
            } catch {
                guard self.runGeneration == runToken else { return }  // [redo-948 #11]
                let rawDesc = String(describing: error)
                self.lastCaughtError = error  // [T-bka-bg-resume] classified at epilogue
                logger.error("Agent loop error (resume): \(rawDesc)")
                if let llmErr = error as? LLMError {
                    logger.error("Agent loop LLMError detail: \(llmErr.errorDescription ?? "nil")")
                }
                if self.turnWasStopped {
                    self.finishStoppedTurn()
                } else {
                    let displayDesc = Self.friendlyErrorMessage((error as? LocalizedError)?.errorDescription ?? rawDesc)
                    // [T-ios-retry-tool-blocks-invisible / T-stream-empty-banner-trace]
                    // Resolve the streaming assistant by the last ASSISTANT row,
                    // not messages.last. A queued .user message (enqueuePrompt
                    // appends one mid-tool) sits AFTER the candidate, so
                    // messages.last would be that user row — the error then fell
                    // through to the top red banner (vm.errorMessage) instead of
                    // attaching to the assistant bubble. Same root cause as the
                    // Stop-loses-content fix.
                    if let last = self.messages.last(where: { $0.role == .assistant }) {
                        last.error = displayDesc
                        Task { await self.persistErrorInfo(displayDesc) }  // [T-error-persist-ios]
                        last.blocks.removeAll { $0.kind == .text && $0.content.isEmpty }
                        for block in last.blocks {
                            if case .streaming = block.toolStatus { block.toolStatus = .cancelled }
                            else if case .running = block.toolStatus { block.toolStatus = .cancelled }
                        }
                    } else {
                        self.reportTurnFailure(displayDesc)   // [T-ios-error-banner-lost]
                    }
                }
            }
            if self.userDidCancel { self.handleUserCancelledCleanup() }
            // [T-stop-with-queue-render-desync] See send(): Stop's cancel() owns
            // state teardown; a superseded task must not drain or flip isProcessing.
            guard !Task.isCancelled else {
                logger.info("🔄SESSION [vm=\(self.vmInstanceId)] resume epilogue skipped (task cancelled) session=\(self.sessionId ?? "nil")")
                return
            }
            await self.drainQueuedPrompts()
            logger.info("🔄SESSION [vm=\(self.vmInstanceId)] resume DONE session=\(self.sessionId ?? "nil")")
            self.finishTurn()
            self.isProcessing = false
            self.endBackgroundProcessing()
        }
    }

    /// [T-ios-orphan-user-tail GH#262/#263] Ask for the reply to a user turn
    /// that never got one.
    ///
    /// Reached only from `resume()`, and only for the tail shape described in
    /// `recheckCanResumeFromHistory` — the user message was persisted, then the
    /// process died (backgrounded app reclaimed by iOS) before any assistant
    /// content reached the store. There is no partial reply to continue, so
    /// this deliberately does NOT reuse resume()'s machinery:
    ///
    ///   * no `<system-reminder>` "the user stopped the previous response" turn
    ///     is injected. That text describes a USER cancelling mid-reply; here
    ///     the reply never began, and telling the model otherwise would make it
    ///     apologise for or "pick up" something that does not exist. It is also
    ///     unnecessary — agentHistory already ends with a user turn, which is
    ///     exactly the shape the API expects.
    ///   * `resumingAt` is nil, so runAgentLoop appends a FRESH assistant row
    ///     rather than resuming into one (there is none to resume into).
    ///
    /// The result is that Resume on this session means "answer my last
    /// message", which is what the user is actually asking for.
    private func resumeUnansweredUserTurn() {
        settlePendingStop(before: "resumeUnansweredUserTurn")  // [T-stop-cleanup-before-new-turn]
        resetStreamingDraftState()  // [T-bka-interrupted-draft]
        guard let lastUser = messages.last, lastUser.role == .user else { return }
        logger.info("[OrphanTail] resume on unanswered user turn — requesting a fresh reply session=\(self.sessionId ?? "nil") history=\(self.agentHistory.count)")

        // Same origin marker as retry()/resume(): this turn was started by the
        // user re-running an old message, so the auto-focus observer must not
        // treat its completion as "a reply arrived". [T-ios-retry-keyboard]
        turnStartedByRetry = true

        canResume = false
        userDidCancel = false
        errorMessage = nil
        // Nothing partial to preserve, so the resume()/retry() block-trimming
        // has no counterpart here: the new reply starts from an empty row.
        committedBlockCount = 0
        isProcessing = true
        isNearBottom = true
        forceScrollToBottom.send()

        ensureKernelBooted()
        beginBackgroundProcessing()

        currentTask = Task { [weak self] in
            guard let self else { return }

            while self.kernelStatus == .booting {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if case .failed(let msg) = self.kernelStatus {
                self.errorMessage = "Kernel not available: \(msg)"
                self.isProcessing = false
                self.announceTurnFinishedIfNeeded()
                self.endBackgroundProcessing()
                return
            }

            let sid = self.sessionId ?? "unknown"
            let concurrency = SessionConcurrencyManager.shared
            self.isSuspended = concurrency.runningSessions.count >= concurrency.maxConcurrent
            do {
                try await concurrency.acquireSlot(sessionId: sid)
                self.isSuspended = false
            } catch {
                self.isSuspended = false
                self.errorMessage = "Couldn't start this turn — too many conversations are running. Please try again."
                self.isProcessing = false
                self.announceTurnFinishedIfNeeded()
                self.endBackgroundProcessing()
                return
            }
            defer { concurrency.releaseSlot(sessionId: sid) }

            let runToken = self.beginAgentRun()
            do {
                try await self.runAgentLoop()
            } catch is CancellationError {
                guard self.runGeneration == runToken else { return }  // [redo-948 #11]
                logger.info("Agent loop cancelled (orphan-tail resume)")
                self.finishStoppedTurn()
            } catch {
                guard self.runGeneration == runToken else { return }  // [redo-948 #11]
                let rawDesc = String(describing: error)
                self.lastCaughtError = error  // [T-bka-bg-resume] classified at epilogue
                logger.error("Agent loop error (orphan-tail resume): \(rawDesc)")
                if self.turnWasStopped {
                    self.finishStoppedTurn()
                } else {
                    let displayDesc = Self.friendlyErrorMessage((error as? LocalizedError)?.errorDescription ?? rawDesc)
                    // runAgentLoop appended the assistant row, so this attaches
                    // to the bubble; reportTurnFailure is the fallback for the
                    // window before that append. [T-ios-error-banner-lost]
                    if let last = self.messages.last(where: { $0.role == .assistant }) {
                        last.error = displayDesc
                        Task { await self.persistErrorInfo(displayDesc) }  // [T-error-persist-ios]
                        last.blocks.removeAll { $0.kind == .text && $0.content.isEmpty }
                    } else {
                        self.reportTurnFailure(displayDesc)
                    }
                }
            }
            if self.userDidCancel { self.handleUserCancelledCleanup() }
            guard !Task.isCancelled else {
                logger.info("🔄SESSION [vm=\(self.vmInstanceId)] orphan-tail resume epilogue skipped (task cancelled) session=\(self.sessionId ?? "nil")")
                return
            }
            await self.drainQueuedPrompts()
            logger.info("🔄SESSION [vm=\(self.vmInstanceId)] orphan-tail resume DONE session=\(self.sessionId ?? "nil")")
            self.finishTurn()
            self.isProcessing = false
            self.endBackgroundProcessing()
        }
    }

    /// Retry from a specific user message: roll back UI and history to the state
    /// just after that user message was sent, then re-run the agent loop.
    /// [T-ios-retry-anchor-synthetic-user] True when this agentHistory entry
    /// corresponds to a user bubble in `messages`. The agent loop also appends
    /// user-role entries that have NO bubble: pure tool_result carriers, the
    /// resume() stop-continue `<system-reminder>` message (see resume()), and
    /// the browser-takeover note (text + screenshot, AIChatViewModel+
    /// BackgroundTask.waitIfBrowserTakeover). Counting those against the UI
    /// bubble ordinal made retry/edit truncation anchor one user message too
    /// early — silently dropping the retried message plus the whole last turn,
    /// so the model "re-answered" the previous instruction instead.
    /// A user entry counts as a bubble iff it carries user-visible payload:
    /// a non-synthetic text part, or a non-tool payload (image/attachment)
    /// not accompanied by synthetic text.
    static func isUserBubbleEntry(_ entry: AgentMessage) -> Bool {
        guard entry.role == .user else { return false }
        var hasVisibleText = false
        var hasSyntheticText = false
        var hasNonToolPayload = false
        for part in entry.parts {
            switch part {
            case .text(let t):
                let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                if trimmed.hasPrefix("<system-reminder>") || trimmed.hasPrefix("[Browser takeover]") {
                    hasSyntheticText = true
                } else {
                    hasVisibleText = true
                }
            case .imageData:
                hasNonToolPayload = true
            case .toolUse, .toolResult:
                continue
            }
        }
        return hasVisibleText || (hasNonToolPayload && !hasSyntheticText)
    }

    func retryFromMessage(_ messageId: UUID, replacementAttachments: [InputAttachment]? = nil) {
        settlePendingStop(before: "retryFromMessage")  // [T-stop-cleanup-before-new-turn]
        resetStreamingDraftState()  // [T-bka-interrupted-draft]
        guard !isProcessing else { return }
        // [T-ios-retry-keyboard] Re-running from an existing user message is a
        // retry, not a new send.
        turnStartedByRetry = true
        // [T-ios-retry-usermsg-vanish] Guard the whole truncation window so a
        // deferred iCloud-sync reload can't rebuild `messages` from a
        // mid-truncation DB snapshot and drop the retried user message. Cleared
        // once the DB truncation Task below finishes; isProcessing=true (set in
        // launchRerunAgentLoop) keeps suppressing reloads afterward.
        isTruncatingForRetry = true
        canResume = false
        userDidCancel = false
        guard let idx = messages.firstIndex(where: { $0.id == messageId }),
              messages[idx].role == .user else {
            isTruncatingForRetry = false
            return
        }

        // Remove everything AFTER the selected user message (keep the user message itself)
        // [T-ios-retry-db-drift 09-27] Captured BEFORE truncation: true only
        // when this row had no user turns after it — the condition under which
        // the no-id fallback below can use the LAST history bubble as the
        // selected row's exact twin.
        let wasLastUserRow = (messages.lastIndex(where: { $0.role == .user }) == idx)
        captureTruncationSnapshot()
        if idx + 1 < messages.count {
            messages.removeSubrange((idx + 1)...)
        }
        // [T-ios-retry-ui-clear] symmetric with retryFromToolBlock's paths —
        // force a top-level publish so the UI clears synchronously on this
        // tick. The vm.$messages sink already fires off-tick (main-queue
        // receive), so without this the stale cells linger one runloop.
        if !transitionSuspended { objectWillChange.send() }
        AppLogger(category: "RetryDiag").info("[RetryDiag] retryFromMessage truncated userIdx=\(idx) messagesCount=\(self.messages.count)")

        // Trim agentHistory. [T-retry-id-anchor 09-13] ID-FIRST: the UI row
        // carries the DB id of the raw row it was built from (send/drain/
        // reload all stamp it), and the matching agentHistory entry carries the
        // same id in dbMessageId — anchor by lookup, not by counting. The old
        // counting path paired UI user rows with history "user bubbles"
        // (isUserBubbleEntry); queued prompts merge N UI rows into ONE history
        // entry, so the counts could never line up past a merge, keepUpTo
        // failed OPEN (kept the FULL history — the comment below the old code
        // called that "recoverable"), and regenerate silently became a no-op:
        // the model still quoted its previous answer. Falling back to the
        // counting path only when the id is missing keeps legacy in-flight
        // rows (created before this change) working.
        let targetUserCount = messages[...idx].filter { $0.role == .user }.count
        var keepUpTo = -1  // index of the last entry to keep (inclusive)
        if let anchorId = messages[idx].dbRowId,
           let hi = agentHistory.lastIndex(where: { $0.dbMessageId == anchorId }) {
            keepUpTo = hi
            logger.info("[RetryDiag] retryFromMessage id-anchored dbRowId=\(anchorId.prefix(8)) → historyIdx=\(hi)")
        } else {
            // Legacy fallback: count user BUBBLES (not synthetic user-role
            // entries — see isUserBubbleEntry) up to and including this one,
            // then find the matching entry in agentHistory and remove
            // everything after it.
            var usersSeen = 0
            for (i, entry) in agentHistory.enumerated() {
                if Self.isUserBubbleEntry(entry) {
                    usersSeen += 1
                }
                if usersSeen == targetUserCount {
                    keepUpTo = i
                    break
                }
            }
            if keepUpTo >= 0 {
                logger.info("[RetryDiag] retryFromMessage bubble-count fallback (no dbRowId) targetUserCount=\(targetUserCount) → historyIdx=\(keepUpTo)")
            }
        }
        // [T-ios-retry-anchor-synthetic-user] Fail SAFE on a UI↔history
        // mismatch (id anchor missing AND the bubble count above didn't land —
        // count stops short when queued N-in-1 merges shrink the bubble total).
        // If the selected row had NO user turns after it, its twin is the LAST
        // user-bubble entry in the history — trim to there. The old fail-open
        // (anchor to the end, keep the FULL history) let the rerun run with
        // the model's own previous answer still in context — "regenerate
        // quotes the old answer" (09-27 report). Losing a little pre-context
        // is recoverable (re-send); feeding the model its own last answer
        // poisons every rerun, so over-keep is the wrong direction to fail.
        // A MIDDLE-row rerun with a missing id can't be located exactly
        // (merges make counting ambiguous) — keep the full history there and
        // log it, since over-trimming would drop turns the UI still shows.
        if keepUpTo < 0 {
            if wasLastUserRow, let lastBubble = agentHistory.lastIndex(where: { Self.isUserBubbleEntry($0) }) {
                logger.error("[RetryDiag] retryFromMessage anchor NOT FOUND (dbRowId=\(messages[idx].dbRowId?.prefix(8) ?? "nil"), targetUserCount=\(targetUserCount), history=\(self.agentHistory.count)) — fail-safe: trimming to last user bubble @\(lastBubble)")
                keepUpTo = lastBubble
            } else {
                // [T-chat-truncate-closed 10-19] Was: keep the full history and
                // log. That is exactly the reported bug — "I refreshed the
                // reply and the old answer is still in context". A middle-row
                // rerun whose anchor can't be resolved cannot be truncated
                // safely, but running the rerun anyway poisons the model with
                // the answer it is supposed to replace. Refuse instead: restore
                // the UI rows we already removed and surface the failure.
                logger.error("[RetryDiag] retryFromMessage anchor NOT FOUND and not safely locatable (dbRowId=\(messages[idx].dbRowId?.prefix(8) ?? "nil"), targetUserCount=\(targetUserCount), history=\(self.agentHistory.count), wasLastUserRow=\(wasLastUserRow)) — REFUSING rerun, context would be stale")
                restoreTruncatedMessages(from: idx)
                errorMessage = AppLocalized("Couldn't locate this message in the conversation history, so it can't be regenerated. Reload the session and try again.")
                isTruncatingForRetry = false
                return
            }
        }
        // Keep entries 0...keepUpTo, remove the rest
        if keepUpTo + 1 < agentHistory.count {
            agentHistory.removeSubrange((keepUpTo + 1)...)
        }
        discardTruncationSnapshot()

        // [T-chat-truncate-marker 10-19] A compact marker anchors on a DB row
        // id. If the truncation cut past that row, the marker now points at
        // nothing: effectiveAgentHistory() degrades to the FULL history (so
        // the "compressed" context silently un-compresses and blows the token
        // budget) or, worse, slices from a stale anchor and reintroduces
        // messages the user just deleted. Drop the marker when its anchor is
        // no longer reachable from the surviving history.
        postTruncationCleanup(removedFromIndex: keepUpTo + 1)

        // Replace attachments in the last user message of agentHistory if new ones are provided
        if let newAttachments = replacementAttachments, !newAttachments.isEmpty {
            let uploadsDir = Self.minisUploadsDir(for: sessionId ?? "draft")
            let fm = FileManager.default
            try? fm.createDirectory(at: uploadsDir, withIntermediateDirectories: true)
            let nowStr = ISO8601DateFormatter().string(from: Date())
            let (newParts, newMetas) = processAttachments(newAttachments, uploadsDir: uploadsDir, nowStr: nowStr)
            Self.cleanupAttachmentFiles(newAttachments)

            // Replace parts in the last user agentHistory entry:
            // keep only .text parts that are NOT <user-attached-files>, then append new parts
            if !agentHistory.isEmpty {
                var lastEntry = agentHistory[keepUpTo]
                let filteredParts = lastEntry.parts.filter { part in
                    if case .text(let t) = part, t.contains("<user-attached-files>") { return false }
                    if case .imageData = part { return false }
                    return true
                }
                lastEntry.parts = filteredParts + newParts
                agentHistory[keepUpTo] = lastEntry
            }

            // Update the ChatMessage's attachments for display
            messages[idx].attachments = newMetas
            // [T-ios-user-attach-mount-invalidate] FOURTH mount site. Unlike the
            // send/drain sites this one has no two-phase race — it rewrites the
            // attachments of an EXISTING message — but that is precisely why it
            // needs the pair: the cell has certainly measured and cached a
            // height by now, and swapping the tile set is an in-place height
            // change on an item whose identity does not move, so the cached
            // value would be served until something else forced a relayout.
            if !newMetas.isEmpty {
                NotificationCenter.default.post(name: .minisUserAttachmentsMounted,
                                                object: messages[idx].id)
            }
        }

        // Trim persisted messages to match.
        // Phase B: agentHistory is no longer mutated by compact, so keepCount is valid.
        let persistedKeepCount = agentHistory.filter { $0.dbMessageId != nil }.count
        let hasMarkerResend = cachedLatestMarker != nil
        logger.info("[DeleteAfter] resend path: sid=\(sessionId?.prefix(8) ?? "nil") keepCount=\(persistedKeepCount) hasMarker=\(hasMarkerResend)")
        // [S14] The truncation Task handle: launchRerunAgentLoop awaits it
        // before the rerun persists anything (see awaitBeforeRun).
        var truncationTask: Task<Void, Never>?
        if let sessionId {
            // [T-chat-truncate-closed 10-19] id-anchored + awaited, see
            // deleteFromMessage for the reasoning. Here the anchor row is the
            // user message we are re-running, so it must survive → inclusive:false.
            let anchorId = agentHistory.last(where: { $0.dbMessageId != nil })?.dbMessageId
            truncationTask = Task { @MainActor [weak self] in
                if let anchorId {
                    await ChatStore.shared.deleteMessagesAfterId(sessionId: sessionId, anchorId: anchorId, inclusive: false)
                } else {
                    await ChatStore.shared.deleteMessagesAfter(sessionId: sessionId, keepCount: 0)
                }
                // DB truncation done — the truncation window is closed. By now
                // launchRerunAgentLoop has set isProcessing=true, so reloads
                // stay suppressed through the rerun; this just releases the
                // retry-specific guard.
                self?.isTruncatingForRetry = false
            }
        } else {
            isTruncatingForRetry = false
        }

        rebuildToolSnapshotsFromMessages()
        launchRerunAgentLoop(label: "retryFromMessage", awaitBeforeRun: truncationTask)
    }

    /// [T-ios-delete-from-message] Delete a user message and everything after
    /// it, from the UI, the model-facing history, and the DB.
    ///
    /// Deliberately built as `retryFromMessage` minus the rerun, plus one row:
    /// deleting an arbitrary message would leave `tool_use` blocks without
    /// their `tool_result` (a hard 400 from every provider on the next turn),
    /// so the only safe cut is a SUFFIX cut. Reusing the retry rule gives that
    /// for free — it anchors on user BUBBLES in `agentHistory`
    /// (`isUserBubbleEntry` skips synthetic tool_result user-role entries), so
    /// the boundary always lands on a completed turn and can never split a
    /// tool_use/tool_result pair.
    ///
    /// The one difference from retry: the anchor user message is removed too
    /// (`keepUpTo - 1`), so the surviving history ends on the PREVIOUS
    /// assistant turn — still a valid, self-consistent context.
    func deleteFromMessage(_ messageId: UUID) {
        settlePendingStop(before: "deleteFromMessage")  // [T-stop-cleanup-before-new-turn]
        guard !isProcessing else { return }
        // Same truncation guard as retry: a deferred iCloud-sync reload landing
        // mid-truncation would rebuild `messages` from a stale DB snapshot and
        // resurrect the rows we are deleting. Unlike retry there is no
        // `isProcessing = true` afterwards to keep suppressing reloads, so this
        // flag must stay set until the DB delete has actually committed.
        isTruncatingForRetry = true
        canResume = false
        userDidCancel = false
        guard let idx = messages.firstIndex(where: { $0.id == messageId }),
              messages[idx].role == .user else {
            isTruncatingForRetry = false
            return
        }

        let deletedCount = messages.count - idx
        // [T-retry-id-anchor 09-13] Capture the deleted row's DB id BEFORE
        // truncation — it names the history entry to cut AT (keep strictly
        // before it).
        let deletedRowId = messages[idx].dbRowId

        // Remove the selected user message AND everything after it.
        // [T-ios-retry-db-drift 09-27] Captured BEFORE removal: true only when
        // the deleted row was the LAST user row, the condition under which the
        // no-id fallback below can locate its twin as the last history bubble.
        let deletedWasLastUserRow = (messages.lastIndex(where: { $0.role == .user }) == idx)
        captureTruncationSnapshot()
        messages.removeSubrange(idx...)
        // [T-ios-retry-ui-clear] Force a top-level publish so the cells clear on
        // this tick; the $messages sink alone fires off-tick.
        if !transitionSuspended { objectWillChange.send() }

        // Anchor in agentHistory. [T-retry-id-anchor 09-13] ID-first (same fix
        // as retryFromMessage): the deleted row's dbRowId names the history
        // entry to cut AT; keep everything strictly before it. The legacy
        // bubble-counting path (kept as fallback for pre-change in-flight
        // rows) breaks across queued N-in-1 merges — two queued UI rows fold
        // into one history entry and the count can never reach the target.
        let keepUserCount = messages.filter { $0.role == .user }.count
        var keepUpTo = -1  // index of the last agentHistory entry to keep
        var anchorFound = false
        if let deletedRowId,
           let di = agentHistory.firstIndex(where: { $0.dbMessageId == deletedRowId }) {
            // Keep everything strictly BEFORE the deleted row's own entry.
            // [S17] The old note here said a deleted row in a queued N-in-1
            // merge shares its dbRowId with its siblings, so firstIndex lands
            // on the merged entry and the whole merge goes. That merge no
            // longer exists: since 10-20, appendQueuedPromptsAsOwnTurns
            // persists each queued prompt as its own row with its own id
            // ("one history entry per UI row, 1:1 tagging"), and loadSession
            // builds one agentHistory entry per raw DB row (only assistant
            // rows fold into one UI bubble). A user bubble's dbRowId names
            // exactly one history entry, so firstIndex is exact here — there
            // is no merged user entry for a single delete to over-remove.
            // (The same holds for deleteSingleMessage's identical lookup.)
            keepUpTo = di - 1
            anchorFound = true
            logger.info("[DeleteDiag] id-anchored dbRowId=\(deletedRowId.prefix(8)) → cut before historyIdx=\(di)")
        } else {
            // Fallback: the deleted bubble is the (keepUserCount + 1)-th in
            // agentHistory. Keep everything strictly before it.
            var usersSeen = 0
            for (i, entry) in agentHistory.enumerated() where Self.isUserBubbleEntry(entry) {
                usersSeen += 1
                if usersSeen == keepUserCount + 1 {
                    keepUpTo = i - 1
                    anchorFound = true
                    break
                }
            }
            if !anchorFound && deletedRowId == nil {
                logger.info("[DeleteDiag] no dbRowId on deleted row — legacy bubble-count path used")
            }
        }
        // [T-ios-retry-anchor-synthetic-user] Fail SAFE on a UI↔history
        // mismatch (09-27): when the deleted row was the LAST user row, its
        // twin is the last user-bubble entry — cut strictly before it. The old
        // fail-open kept the full history, so the deleted turn's AI answer
        // stayed in the model's context for every later message. A middle-row
        // delete with a missing id can't be located exactly — keep the full
        // history there and log it, since over-trimming would drop turns the
        // UI still shows. Deleting the FIRST user bubble legitimately yields
        // keepUpTo = -1 (cut before bubble 0) and is not an error.
        if !anchorFound {
            if deletedWasLastUserRow, let lastBubble = agentHistory.lastIndex(where: { Self.isUserBubbleEntry($0) }) {
                logger.error("[DeleteDiag] deleteFromMessage anchor NOT FOUND (keepUserCount=\(keepUserCount), history=\(self.agentHistory.count)) — fail-safe: cutting before last user bubble @\(lastBubble)")
                keepUpTo = lastBubble - 1
                anchorFound = true
            } else {
                // [T-chat-truncate-closed 10-19] Was: keep the full history.
                // Same bug as retry — the row the user deleted kept feeding the
                // model on every later turn. Refuse, restore the UI, tell her.
                logger.error("[DeleteDiag] deleteFromMessage anchor NOT FOUND (keepUserCount=\(keepUserCount), history=\(self.agentHistory.count), deletedWasLastUserRow=\(deletedWasLastUserRow)) — REFUSING delete, context would keep the row")
                restoreTruncatedMessages(from: idx)
                errorMessage = AppLocalized("Couldn't locate this message in the conversation history, so it can't be deleted safely. Reload the session and try again.")
                isTruncatingForRetry = false
                return
            }
        }
        if keepUpTo + 1 < agentHistory.count {
            agentHistory.removeSubrange((keepUpTo + 1)...)
        }
        discardTruncationSnapshot()

        logger.info("[DeleteDiag] deleteFromMessage idx=\(idx) deleted=\(deletedCount) messagesLeft=\(self.messages.count) historyLeft=\(self.agentHistory.count)")
        // [T-chat-truncate-marker 10-19] same reason as the retry path.
        postTruncationCleanup(removedFromIndex: keepUpTo + 1)

        let persistedKeepCount = agentHistory.filter { $0.dbMessageId != nil }.count
        logger.info("[DeleteDiag] persisted entries after truncation=\(persistedKeepCount)")
        if let sessionId {
            // [T-chat-truncate-closed 10-19] Anchor the DB delete on the id of
            // the row we kept last, not on a row COUNT. The count assumes
            // agentHistory's persisted entries line up 1:1 with DB rows in the
            // same order; loadMessages drops rows whose role fails to parse,
            // and sync merges shift sort_order — either way the count lands on
            // the wrong boundary and deletes live rows.
            //
            // [S14] The delete runs in a detached Task — no caller awaits it.
            // The old comment here claimed "awaited, not fire-and-forget";
            // the await lives inside the detached Task, not in any caller.
            // What actually closes the truncation window is the
            // isTruncatingForRetry flag, held from the synchronous start of
            // this function until this Task finishes the delete (reloads are
            // blocked while it is set). Rerun paths that need the delete to
            // land before their first persist pass the Task to
            // launchRerunAgentLoop via awaitBeforeRun instead.
            let anchorId = agentHistory.last(where: { $0.dbMessageId != nil })?.dbMessageId
            Task { @MainActor [weak self] in
                if let anchorId {
                    await ChatStore.shared.deleteMessagesAfterId(sessionId: sessionId, anchorId: anchorId, inclusive: false)
                } else {
                    // Nothing persisted survived — clear the session's rows.
                    await ChatStore.shared.deleteMessagesAfter(sessionId: sessionId, keepCount: 0)
                }
                self?.isTruncatingForRetry = false
            }
        } else {
            isTruncatingForRetry = false
        }

        rebuildToolSnapshotsFromMessages()
    }

    /// [T-chat-truncate-closed 10-19] Snapshot taken before a truncation cuts
    /// `messages`. The truncation paths remove UI rows first and only then try
    /// to resolve the history anchor; when the anchor can't be resolved they
    /// must put the rows back rather than leave the UI and the context
    /// disagreeing. ChatMessage is a class, so the snapshot holds the same
    /// objects — restoring is an array assignment, not a rebuild.
    private var truncationSnapshot: [ChatMessage]?

    private func captureTruncationSnapshot() {
        truncationSnapshot = messages
    }

    private func restoreTruncatedMessages(from index: Int) {
        guard let snapshot = truncationSnapshot else { return }
        messages = snapshot
        truncationSnapshot = nil
        if !transitionSuspended { objectWillChange.send() }
        logger.info("[TruncateRestore] restored messages count=\(messages.count) from cut@\(index)")
    }

    private func discardTruncationSnapshot() {
        truncationSnapshot = nil
    }

    /// [T-chat-truncate-marker 10-19] After a truncation, a compact marker may
    /// anchor on a row that no longer exists — or a message *inside* the
    /// compacted range may have been removed. `effectiveAgentHistory()` handles
    /// an unresolvable anchor by degrading to the FULL history (silently
    /// undoing the compaction), and a marker whose anchor survives keeps
    /// injecting a summary built from turns the user just deleted. Either way
    /// the model would see content the UI no longer shows, so drop the marker
    /// (memory + DB + its UI divider/grey) whenever the anchor is gone or a
    /// removed entry sat at or before it.
    ///
    /// Also clears the cache keep-alive snapshot: it is a verbatim copy of the
    /// pre-truncation history, and the warmup request replays it as-is. Left
    /// alone, the next keep-alive fires the deleted turns back at the provider
    /// and re-primes the prompt cache with them.
    ///
    /// `removedFromIndex` is the lowest agentHistory index the caller removed
    /// (before the array shrank); nil when the caller did not track it.
    private func postTruncationCleanup(removedFromIndex: Int? = nil) {
        clearKeepAliveSnapshot()
        guard let marker = cachedLatestMarker else { return }
        // v2 markers anchor on lastCompactedMessageId; v1 on firstKeptMessageId.
        let anchorId = marker.lastCompactedMessageId ?? marker.firstKeptMessageId ?? marker.boundaryMessageId
        guard let anchorId else { return }
        guard let anchorIdx = agentHistory.firstIndex(where: { $0.dbMessageId == anchorId }) else {
            logger.warning("[TruncateMarker] anchor=\(anchorId.prefix(8)) unreachable after truncation (marker=\(marker.id.prefix(8))) — dropping marker so history isn't re-expanded")
            invalidateCompactMarker(marker, reason: "truncate: anchor \(anchorId.prefix(8)) unreachable")
            return
        }
        if let removedFromIndex, removedFromIndex <= anchorIdx {
            logger.warning("[TruncateMarker] removed entry at history index \(removedFromIndex) lies at/before anchor \(anchorId.prefix(8)) (idx=\(anchorIdx), marker=\(marker.id.prefix(8))) — dropping marker so the summary can't re-expose deleted turns")
            invalidateCompactMarker(marker, reason: "truncate: removed entry idx=\(removedFromIndex) at/before anchor \(anchorId.prefix(8)) idx=\(anchorIdx)")
        }
    }

    /// [T-chat-single-delete 10-20] Delete exactly ONE message, leaving the
    /// rest of the conversation untouched.
    ///
    /// The old model only had suffix deletion: deleting an AI reply routed
    /// through its preceding user prompt (`deleteFromMessage(precedingUser)`),
    /// so her own message went with it. Kelivo deletes by message, not by
    /// suffix — its `deleteMessage` takes the message and drops only that row
    /// (plus the other versions in the same group when asked). We follow that.
    ///
    /// Two things make this non-trivial here:
    ///
    /// 1. One UI assistant bubble can be backed by SEVERAL raw rows — the agent
    ///    loop appends a continuation row per iteration (text, tool_use,
    ///    tool_result carriers) and `loadMessages` merges them back into one
    ///    bubble via `sourceSortOrder ... lastSourceSortOrder`. Deleting one row
    ///    would strand the tool parts, which is a hard 400 on the next turn. So
    ///    the DB unit is the sort_order RANGE the bubble covers.
    ///
    /// 2. Removing a turn can strand a tool_use/tool_result pair across the
    ///    cut. Check the surviving history before committing; if it would break
    ///    pairing, refuse and point at "Delete From Here" instead.
    func deleteSingleMessage(_ messageId: UUID) {
        guard !isProcessing else { return }
        guard let idx = messages.firstIndex(where: { $0.id == messageId }) else { return }
        let target = messages[idx]

        // Capture the DB rows this bubble covers BEFORE it leaves the array.
        let rangeStart = target.sourceSortOrder
        let rangeEnd = target.lastSourceSortOrder ?? target.sourceSortOrder

        // Which history entries belong to this bubble? Match by db id (exact).
        var removedIdxs: [Int] = []
        if let rowId = target.dbRowId,
           let hi = agentHistory.firstIndex(where: { $0.dbMessageId == rowId }) {
            removedIdxs = [hi]
            // Assistant continuation rows sit right after the first row and
            // have no UI twin of their own — fold them in while they belong to
            // the same turn.
            // [T-single-delete-turn-fold] The boundary is a real USER BUBBLE, not
            // `role == .user`: tool results are user-role carriers of the same
            // turn (and so are system-reminder injections). Stopping at them left
            // an orphan tool_result behind, the pairing check then refused, and
            // every tool-using reply became undeletable.
            if target.role == .assistant {
                var j = hi + 1
                while j < agentHistory.count, !Self.isUserBubbleEntry(agentHistory[j]) {
                    removedIdxs.append(j)
                    j += 1
                }
            }
        } else {
            // No id link (never persisted, or a placeholder). The sort window
            // alone can't name history entries — AgentMessage carries no
            // sort_order. Refuse rather than guess and delete the wrong turn.
            logger.warning("[SingleDelete] no dbRowId for role=\(String(describing: target.role)) range=\(rangeStart.map(String.init) ?? "nil")...\(rangeEnd.map(String.init) ?? "nil") — refusing")
            errorMessage = AppLocalized("This message hasn't finished saving yet, so it can't be deleted on its own. Try again in a moment.")
            return
        }

        // Pairing check: simulate the removal before touching anything.
        let removing = Set(removedIdxs)
        let survivors = agentHistory.enumerated()
            .filter { !removing.contains($0.offset) }
            .map { $0.element }
        if !Self.toolPartsArePaired(survivors) {
            logger.error("[SingleDelete] refusing — removing entries \(removedIdxs) would strand a tool_use/tool_result pair")
            errorMessage = AppLocalized("This message is paired with a tool call in the messages around it, so it can't be deleted on its own. Use \"Delete From Here\" instead.")
            return
        }

        // [T-single-delete-id-fallback] Collect the DB ids of EVERY history row
        // this bubble owns, not just the first one. A live bubble never got a
        // sourceSortOrder — that is only stamped by loadMessages — so a
        // continuation-carrying reply used to fall through to the by-id branch
        // and lose only its first row; the rest came back on the next reload.
        // Read BEFORE the array mutation below, since removedIdxs indexes into
        // the array that is about to shrink.
        let removedDbIds: [String] = removedIdxs.compactMap { agentHistory[$0].dbMessageId }

        // [S10] Keep the removed history entries (value types) so a DB
        // delete that does not land can put them back (see restoreSingleDelete).
        let removedEntries: [AgentMessage] = removedIdxs.map { agentHistory[$0] }

        // Apply: UI → history → DB.
        captureTruncationSnapshot()
        messages.remove(at: idx)
        if !transitionSuspended { objectWillChange.send() }
        for i in removedIdxs.sorted(by: >) {
            agentHistory.remove(at: i)
        }
        discardTruncationSnapshot()
        postTruncationCleanup(removedFromIndex: removedIdxs.min())

        // [S10] The DB delete is awaited, not fire-and-forget, and the
        // truncation guard stays up until it lands: a reload landing in the
        // window would otherwise rebuild `messages` from a snapshot taken
        // before the commit and resurrect the deleted bubble. The flag is
        // set synchronously here (same pattern as deleteFromMessage) and
        // cleared inside the Task after the write; reloadMessagesFromDB
        // also re-checks the flag after its loadMessages await.
        // A delete that deletes zero rows is treated as a failure: the UI
        // row and history entries go back and the user is told, instead of
        // the message silently coming back on the next reload with no error.
        if let sessionId {
            let sid = sessionId
            isTruncatingForRetry = true
            Task { @MainActor [weak self] in
                var deleted = 0
                if let s = rangeStart, let e = rangeEnd {
                    // Reloaded bubble: the sort range is the DB's own answer for
                    // "which rows make up this bubble" — a superset of what
                    // agentHistory knows, so it stays the first choice.
                    deleted = await ChatStore.shared.deleteMessagesInSortRange(sessionId: sid, fromSortOrder: s, throughSortOrder: e)
                    logger.info("[SingleDelete] role=\(String(describing: target.role)) rows=\(deleted) range=\(s)...\(e)")
                } else if !removedDbIds.isEmpty {
                    // Live bubble (never reloaded → no sort range): delete EVERY row
                    // it owns, not just the first. Continuation rows had no UI twin
                    // and used to survive, so the bubble came back half-populated
                    // on the next load.
                    deleted = await ChatStore.shared.deleteMessagesByIds(sessionId: sid, ids: removedDbIds)
                    logger.info("[SingleDelete] role=\(String(describing: target.role)) by ids=\(removedDbIds.count) first=\(removedDbIds[0].prefix(8)) deleted=\(deleted)")
                } else if let dbId = target.dbRowId {
                    deleted = await ChatStore.shared.deleteMessagesByIds(sessionId: sid, ids: [dbId])
                    logger.info("[SingleDelete] role=\(String(describing: target.role)) by id=\(dbId.prefix(8)) deleted=\(deleted)")
                }
                guard let self else { return }
                if deleted == 0 {
                    self.restoreSingleDelete(target: target, at: idx, entries: removedEntries, entryIdxs: removedIdxs)
                    self.errorMessage = AppLocalized("Couldn't delete this message — it's still here. Please try again.")
                }
                self.isTruncatingForRetry = false
            }
        }

        rebuildToolSnapshotsFromMessages()
        logger.info("[SingleDelete] role=\(String(describing: target.role)) idx=\(idx) historyRemoved=\(removedIdxs.count) messagesLeft=\(self.messages.count)")
    }

    /// [S10] Undo a single-delete whose DB write did not land: put the UI row
    /// and its history entries back instead of leaving the user believing the
    /// message is gone while the DB still holds it (it would come back on the
    /// next reload anyway, with no error shown). Same honesty rule as Batch 6's
    /// S7 session delete. Indices are clamped and already-present entries are
    /// skipped, so a concurrent send/delete in between cannot corrupt the
    /// arrays. Note: a compact marker dropped by postTruncationCleanup is not
    /// restored here — the next compaction re-summarizes instead; no message
    /// content is lost, only the cached summary.
    private func restoreSingleDelete(target: ChatMessage, at idx: Int, entries: [AgentMessage], entryIdxs: [Int]) {
        if !messages.contains(where: { $0.id == target.id }) {
            messages.insert(target, at: min(idx, messages.count))
        }
        // Re-insert history entries at their original positions (ascending
        // indices stay valid as each insert shifts the later ones right).
        for (entry, entryIdx) in zip(entries, entryIdxs) {
            if let dbId = entry.dbMessageId, agentHistory.contains(where: { $0.dbMessageId == dbId }) { continue }
            agentHistory.insert(entry, at: min(entryIdx, agentHistory.count))
        }
        rebuildToolSnapshotsFromMessages()
        if !transitionSuspended { objectWillChange.send() }
        logger.warning("[SingleDelete] DB delete did not land — restored message + \(entries.count) history entries")
    }

    /// True when every `toolResult` has a matching `toolUse` and vice versa.
    /// Trailing unanswered calls in the LAST assistant turn are allowed — the
    /// loop legitimately pauses there between issuing a call and receiving its
    /// result.
    private static func toolPartsArePaired(_ history: [AgentMessage]) -> Bool {
        var uses: Set<String> = []
        var results: Set<String> = []
        for entry in history {
            for part in entry.parts {
                switch part {
                case .toolUse(let id, _, _): uses.insert(id)
                case .toolResult(let id, _, _, _, _, _, _, _): results.insert(id)
                default: break
                }
            }
        }
        var pendingUses = uses.subtracting(results)
        if let last = history.last, last.role == .assistant {
            for part in last.parts {
                if case .toolUse(let id, _, _) = part { pendingUses.remove(id) }
            }
        }
        return pendingUses.isEmpty && results.subtracting(uses).isEmpty
    }

    /// [T-action-bar 09-11] Assistant message regenerate
    //
    // 操作条挂在 AI 消息上。重新回复必须从它前面的用户消息切回去：
    // 不能只删 UI 里的一个 AI row，否则 agentHistory / tool_use-result 配对 /
    // 数据库原始行会不同步，下次发消息会带着已经看不见的上下文。

    /// [T-regen-truncate-confirm] 重新回答的截断范围：从这条回复前面的用户
    /// 消息之后整段截掉（含这条回复本身），返回「这条回复后面还有几条、总共
    /// 会删掉几条」。找不到前面的用户消息时走 retry() 兜底（不截断），返回
    /// nil——卡片据此跳过确认，保持原行为。只读，不做任何改动。
    func regenerateTruncationInfo(forAssistant assistantMessageId: UUID) -> MessageActionTruncationInfo? {
        guard let idx = messages.firstIndex(where: { $0.id == assistantMessageId }),
              messages[idx].role == .assistant else { return nil }
        guard let ui = messages[..<idx].lastIndex(where: { $0.role == .user }) else { return nil }
        return MessageActionTruncationInfo(
            trailing: messages.count - idx - 1,
            deleted: messages.count - ui - 1)
    }

    /// [T-regen-truncate-confirm] 重发的截断范围：删掉这条用户消息之后的全部
    /// 消息（不含它自己）。只读，不做任何改动。
    func retryTruncationInfo(forUser userMessageId: UUID) -> MessageActionTruncationInfo? {
        guard let idx = messages.firstIndex(where: { $0.id == userMessageId }),
              messages[idx].role == .user else { return nil }
        return MessageActionTruncationInfo(
            trailing: messages.count - idx - 1,
            deleted: messages.count - idx - 1)
    }

    /// Regenerate one assistant message: find the preceding user message,
    /// then retry-from-that (truncates this assistant turn + reruns).
    /// Falls back to retry() if no preceding user message is found.
    func regenerateAssistantMessage(_ assistantMessageId: UUID) {
        guard !isProcessing else { return }
        guard let idx = messages.firstIndex(where: { $0.id == assistantMessageId }),
              messages[idx].role == .assistant else { return }
        // Walk backward to the nearest user message.
        var userIdx: Int?
        for i in stride(from: idx - 1, through: 0, by: -1) {
            if messages[i].role == .user { userIdx = i; break }
        }
        if let ui = userIdx {
            retryFromMessage(messages[ui].id)
        } else {
            // No preceding user message — last-resort: retry from tail.
            retry()
        }
    }

    /// Rebuild `toolSnapshots` to only those still referenced by a tool_use
    /// block in the (post-truncation) messages list. Shared by the user-
    /// message retry path and the tool-block re-run path.
    private func rebuildToolSnapshotsFromMessages() {
        toolSnapshots = messages
            .filter { $0.role == .assistant }
            .flatMap { msg in
                msg.blocks.compactMap { block -> ToolSnapshotItem? in
                    guard let tuId = block.toolUseId else { return nil }
                    return toolSnapshots.first(where: { $0.id == tuId })
                }
            }
    }

    /// Shared re-run tail used by retryFromMessage and retryFromToolBlock:
    /// reset transient UI state, flip isProcessing, boot the kernel, and
    /// launch the agent loop on `currentTask`. Caller must have already
    /// truncated messages / agentHistory / persisted rows to the desired
    /// re-entry point. [T-ios-rerun-from-tool-block-position]
    ///
    /// `resumeAt`/`resumeBlocks`: when the truncated tail still ends in an
    /// assistant message that the new generation should CONTINUE (the
    /// block-boundary re-run keeps the surviving earlier blocks of that
    /// turn), pass its index + surviving block count so runAgentLoop reuses
    /// it instead of appending a fresh assistant message — otherwise the UI
    /// shows two consecutive assistant headers (the trimmed turn + the new
    /// stream). The user-message retry path leaves `messages.last` as the
    /// user message and passes nil, so a fresh assistant is appended as
    /// before. [T-ios-retry-double-header]
    ///
    /// Immediate thinking UI [T-ios-retry-thinking-ui]: the agent loop's own
    /// assistant-message creation runs inside the async Task (after kernel
    /// boot + concurrency gate), so without preparing UI here the user sees
    /// no feedback for hundreds of ms after pressing "Retry" / "Re-run From
    /// Here". Synchronously prepare the message that the composer's waiting
    /// state keys off:
    ///   * resumeAt == nil → append a placeholder assistant ChatMessage and
    ///     set `isAwaitingModelResponse = true`. runAgentLoop is then
    ///     instructed to RESUME into that placeholder (resumingAt =
    ///     placeholderIdx, committedBlocks = 0) so it does NOT append a
    ///     second assistant message and we don't double-create.
    ///   * resumeAt != nil → caller already has a surviving assistant turn
    ///     they want to continue (sub-message cut); just flip its
    ///     `isAwaitingModelResponse = true` so the composer's three dots show
    ///     until the new content starts streaming.
    /// Either way `isProcessing = true` is set below and `messages.last` is
    /// the prepared assistant, so the composer's dot state is covered.
    /// [S14] `awaitBeforeRun`: a truncation Task the caller dispatched
    /// (retryFromMessage / retryFromToolBlock) that must complete before
    /// this loop persists anything. The truncate-then-rerun order used to
    /// rest only on actor FIFO + kernel-boot delay — no caller awaited the
    /// delete — so a late delete could land after the rerun's new rows and
    /// wipe the just-sent turn from the DB. The rerun Task awaits the
    /// handle first; the order is structural now, not probabilistic.
    private func launchRerunAgentLoop(label: String, resumeAt: Int? = nil, resumeBlocks: Int? = nil, awaitBeforeRun: Task<Void, Never>? = nil) {
        AppLogger(category: "RetryDiag").info("[RetryDiag] launchRerunAgentLoop called label=\(label) resumeAt=\(resumeAt.map(String.init) ?? "nil") resumeBlocks=\(resumeBlocks.map(String.init) ?? "nil") messagesCount=\(self.messages.count)")
        errorMessage = nil
        // Clear interrupt badge on the last assistant message if present
        if let lastAssistant = messages.last(where: { $0.role == .assistant }) {
            lastAssistant.streamInterruptCount = 0
        }

        // Immediate thinking-state prep (see doc comment above).
        let effectiveResumeAt: Int?
        let effectiveResumeBlocks: Int?
        if let r = resumeAt {
            let inBounds = r < messages.count
            let isAsst = inBounds && messages[r].role == .assistant
            if inBounds, isAsst {
                messages[r].isAwaitingModelResponse = true
            } else {
                // [RetryDiag] resumeAt points outside the array or at a non-
                // assistant row — an off-by-one in the caller's index math. The
                // loop will still try to resume at r; surface it loudly.
                AppLogger(category: "RetryDiag").warning("[RetryDiag] launchRerunAgentLoop SUSPECT resumeAt=\(r) inBounds=\(inBounds) isAssistant=\(isAsst) messagesCount=\(self.messages.count) — index may be off-by-one")
            }
            effectiveResumeAt = r
            effectiveResumeBlocks = resumeBlocks
        } else {
            // Append placeholder assistant so the composer's waiting dots can
            // latch on instantly; tell runAgentLoop to resume into it.
            let placeholder = ChatMessage(role: .assistant, content: "", blocks: [])
            placeholder.isAwaitingModelResponse = true
            messages.append(placeholder)
            effectiveResumeAt = messages.count - 1
            effectiveResumeBlocks = 0
        }

        isProcessing = true
        forceScrollToBottom.send()

        ensureKernelBooted()
        beginBackgroundProcessing()

        currentTask = Task { [weak self] in
            guard let self else { return }

            // [S14] The caller's truncation must have landed before this loop
            // persists its first row (see awaitBeforeRun above).
            if let awaitBeforeRun { await awaitBeforeRun.value }

            while self.kernelStatus == .booting {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if case .failed(let msg) = self.kernelStatus {
                self.errorMessage = "Kernel not available: \(msg)"
                self.isProcessing = false
                self.announceTurnFinishedIfNeeded()
                self.endBackgroundProcessing()
                return
            }

            // Concurrency gate: wait for a processing slot
            let retryFromSid = self.sessionId ?? "unknown"
            let concurrency = SessionConcurrencyManager.shared
            self.isSuspended = concurrency.runningSessions.count >= concurrency.maxConcurrent
            do {
                try await concurrency.acquireSlot(sessionId: retryFromSid)
                self.isSuspended = false
            } catch {
                self.isSuspended = false
                self.errorMessage = "Couldn't start this turn — too many conversations are running. Please try again."
                self.isProcessing = false
                self.announceTurnFinishedIfNeeded()
                self.endBackgroundProcessing()
                return
            }
            defer { concurrency.releaseSlot(sessionId: retryFromSid) }

            let rerunToken = self.beginAgentRun()
            do {
                try await self.runAgentLoop(resumingAt: effectiveResumeAt, committedBlocks: effectiveResumeBlocks)
            } catch is CancellationError {
                guard self.runGeneration == rerunToken else { return }  // [redo-948 #11]
                logger.info("Agent loop cancelled (\(label))")
                self.finishStoppedTurn()
            } catch {
                guard self.runGeneration == rerunToken else { return }  // [redo-948 #11]
                let rawDesc = String(describing: error)
                self.lastCaughtError = error  // [T-bka-bg-resume] classified at epilogue
                logger.error("Agent loop error (\(label)): \(rawDesc)")
                if let llmErr = error as? LLMError {
                    logger.error("Agent loop LLMError detail: \(llmErr.errorDescription ?? "nil")")
                }
                if self.turnWasStopped {
                    self.finishStoppedTurn()
                } else {
                    let displayDesc = Self.friendlyErrorMessage((error as? LocalizedError)?.errorDescription ?? rawDesc)
                    // [T-ios-retry-tool-blocks-invisible / T-stream-empty-banner-trace]
                    // Resolve the streaming assistant by the last ASSISTANT row,
                    // not messages.last. A queued .user message (enqueuePrompt
                    // appends one mid-tool) sits AFTER the candidate, so
                    // messages.last would be that user row — the error then fell
                    // through to the top red banner (vm.errorMessage) instead of
                    // attaching to the assistant bubble. Same root cause as the
                    // Stop-loses-content fix.
                    if let last = self.messages.last(where: { $0.role == .assistant }) {
                        last.error = displayDesc
                        Task { await self.persistErrorInfo(displayDesc) }  // [T-error-persist-ios]
                        last.blocks.removeAll { $0.kind == .text && $0.content.isEmpty }
                        for block in last.blocks {
                            if case .streaming = block.toolStatus { block.toolStatus = .cancelled }
                            else if case .running = block.toolStatus { block.toolStatus = .cancelled }
                        }
                    } else {
                        self.reportTurnFailure(displayDesc)   // [T-ios-error-banner-lost]
                    }
                }
            }
            if self.userDidCancel { self.handleUserCancelledCleanup() }
            // [T-stop-with-queue-render-desync] See send(): Stop's cancel() owns
            // state teardown; a superseded task must not drain or flip isProcessing.
            guard !Task.isCancelled else {
                logger.info("🔄SESSION [vm=\(self.vmInstanceId)] \(label) epilogue skipped (task cancelled) session=\(self.sessionId ?? "nil")")
                return
            }
            await self.drainQueuedPrompts()
            logger.info("🔄SESSION [vm=\(self.vmInstanceId)] \(label) DONE session=\(self.sessionId ?? "nil")")
            self.finishTurn()
            self.isProcessing = false
            self.endBackgroundProcessing()
        }
    }

    /// [T-ios-rerun-from-tool-block-position] Re-run the agent loop from the
    /// point a specific tool_use was about to be issued. Block-boundary cut:
    /// keep the blocks BEFORE the target tool_use in its assistant turn, drop
    /// the target block + later blocks in that turn + all later messages, then
    /// re-run so the model re-decides from that point.
    ///
    /// Anchor is the block's `toolUseId` (stable, unique) — NOT positional
    /// counting — so streaming / multi-entry-per-UI-message alignment can't
    /// drift.
    ///
    /// Degenerate case: if the target is the FIRST block of its assistant
    /// message and nothing precedes it in that turn, this is equivalent to
    /// truncating at the preceding user message — delegate to
    /// retryFromMessage(precedingUser) and skip the sub-message rewrite.
    func retryFromToolBlock(blockId: UUID) {
        settlePendingStop(before: "retryFromToolBlock")  // [T-stop-cleanup-before-new-turn]
        guard !isProcessing else { return }

        // Locate the assistant UI message + the target block's index within it.
        guard let asstMsgIdx = messages.firstIndex(where: { m in
            m.role == .assistant && m.blocks.contains(where: { $0.id == blockId })
        }) else { return }
        let asstMsg = messages[asstMsgIdx]
        // 从工具块重跑也要清掉上一轮的摘要，不然新的一轮还没工具说明，
        // 汇总行就先显示旧摘要。代次推进，迟到的旧摘要任务不许写回。
        asstMsg.turnSummary = nil
        asstMsg.turnSummaryRevision &+= 1
        guard let blockIdx = asstMsg.blocks.firstIndex(where: { $0.id == blockId }) else { return }
        guard let targetToolUseId = asstMsg.blocks[blockIdx].toolUseId, !targetToolUseId.isEmpty else {
            // Not a tool block — nothing to anchor on.
            return
        }

        // Degenerate: target is the first block and no real content precedes it
        // in this turn → fall back to the preceding-user-message truncation.
        let hasPrecedingContent = asstMsg.blocks[..<blockIdx].contains { blk in
            switch blk.kind {
            case .text: return !blk.content.isEmpty
            default: return true  // any earlier tool/info block counts
            }
        }
        if !hasPrecedingContent {
            if let userIdx = messages[..<asstMsgIdx].lastIndex(where: { $0.role == .user }) {
                // Normal degenerate case: a user message precedes this turn —
                // truncate at it and re-run (existing whole-turn path).
                logger.info("[RerunToolBlock] degenerate → retryFromMessage(precedingUser) tuId=\(targetToolUseId.prefix(12))")
                retryFromMessage(messages[userIdx].id)
                return
            }
            // [T-ios-retry-double-header] No preceding user message (session
            // opens with an assistant turn — e.g. SOUL greeting / system-
            // triggered). Don't silently no-op: truncate from this assistant
            // message's START (drop the whole message + everything after, drop
            // its agentHistory entry + everything after) and re-run fresh.
            canResume = false
            userDidCancel = false
            messages.removeSubrange(asstMsgIdx...)
            // [T-ios-retry-ui-clear] mirror the sub-message path: force a
            // top-level publish so the UI clears immediately on this tick
            // even when the snapshot binding's main-queue receive hasn't
            // fired yet.
            if !transitionSuspended { objectWillChange.send() }
            retrySnapshotReloadSignal.send()
            AppLogger(category: "RetryDiag").info("[RetryDiag] degenerate(noPrecedingUser) truncated asstMsgIdx=\(asstMsgIdx) messagesCount=\(self.messages.count)")
            // Find this assistant turn's agentHistory entry via the target's
            // toolUseId and drop it + all later entries.
            var dropFromEntry: Int? = nil
            outer0: for (ei, entry) in agentHistory.enumerated() where entry.role == .assistant {
                for part in entry.parts {
                    if case .toolUse(let id, _, _) = part, id == targetToolUseId {
                        dropFromEntry = ei
                        break outer0
                    }
                }
            }
            if let ei = dropFromEntry, ei < agentHistory.count {
                agentHistory.removeSubrange(ei...)
            }
            let keepCount = agentHistory.filter { $0.dbMessageId != nil }.count
            logger.info("[RerunToolBlock] degenerate (no precedingUser) → truncate from assistant start tuId=\(targetToolUseId.prefix(12)) keepCount=\(keepCount)")
            // [S13] ID-anchored truncation, same pattern as retryFromMessage.
            // [S14] This path never set the truncation guard and never awaited
            // its delete — set the flag, capture the Task, and let the rerun
            // await it before persisting.
            let anchorId = agentHistory.last(where: { $0.dbMessageId != nil })?.dbMessageId
            var truncationTask: Task<Void, Never>?
            if let sessionId {
                isTruncatingForRetry = true
                truncationTask = Task { [weak self] in
                    if let anchorId {
                        await ChatStore.shared.deleteMessagesAfterId(sessionId: sessionId, anchorId: anchorId, inclusive: false)
                    } else {
                        await ChatStore.shared.deleteMessagesAfter(sessionId: sessionId, keepCount: 0)
                    }
                    self?.isTruncatingForRetry = false
                }
            }
            rebuildToolSnapshotsFromMessages()
            // No resume target — a fresh assistant message is appended by the
            // agent loop (messages.last is now whatever preceded this turn).
            launchRerunAgentLoop(label: "retryFromToolBlock", awaitBeforeRun: truncationTask)
            return
        }

        canResume = false
        userDidCancel = false

        // --- Sub-message cut ---
        // 1. UI: trim this assistant message's blocks to before the target,
        //    and drop all later messages.
        // [T-ios-retry-ui-clear] Mutating `messages[asstMsgIdx].blocks` only
        // fires the *nested* ChatMessage.$blocks publisher; the collection
        // view's `lastMessageBlockCountSub` is wired to the CURRENT last
        // message (which at this moment is something AFTER asstMsgIdx, not
        // asstMsgIdx itself), so that publisher fires on an unrelated
        // message — no snapshot rebuild keys off the trim. The
        // removeSubrange below DOES publish on `vm.$messages` and triggers
        // applySnapshot, but the in-snapshot identifiers come from
        // `block.id` so the stale block items can linger one runloop tick
        // before the cells are dropped. Force a top-level publish so SwiftUI
        // / the collection-view bindings see the cut synchronously.
        messages[asstMsgIdx].blocks = Array(asstMsg.blocks[..<blockIdx])
        if asstMsgIdx + 1 < messages.count {
            messages.removeSubrange((asstMsgIdx + 1)...)
        }
        if !transitionSuspended { objectWillChange.send() }
        retrySnapshotReloadSignal.send()
        AppLogger(category: "RetryDiag").info("[RetryDiag] blocks truncated asstMsgIdx=\(asstMsgIdx) blockIdx=\(blockIdx) remainingBlocks=\(self.messages[asstMsgIdx].blocks.count) messagesCount=\(self.messages.count)")

        // 2. agentHistory: find the assistant entry carrying the target
        //    .toolUse(id==targetToolUseId), trim its parts to before that
        //    part, and drop every entry after it.
        var cutEntryIdx: Int? = nil
        var cutPartIdx: Int? = nil
        outer: for (ei, entry) in agentHistory.enumerated() where entry.role == .assistant {
            for (pi, part) in entry.parts.enumerated() {
                if case .toolUse(let id, _, _) = part, id == targetToolUseId {
                    cutEntryIdx = ei
                    cutPartIdx = pi
                    break outer
                }
            }
        }
        guard let entryIdx = cutEntryIdx, let partIdx = cutPartIdx else {
            // Anchor not found in agentHistory — abort without mutating further
            // to avoid a half-applied truncation. (Shouldn't happen: UI block
            // implies a persisted tool_use entry.)
            logger.warning("[RerunToolBlock] toolUseId \(targetToolUseId.prefix(12)) not found in agentHistory — aborting sub-message cut")
            return
        }

        // [RetryDiag] Index/parts alignment for the sub-message cut. asstMsgIdx
        // is the UI message; entryIdx/partIdx are the agentHistory cut point.
        // Under merged rendering one UI message maps to MANY agentHistory
        // entries, so blockIdx (UI) and partIdx (history) are NOT expected to
        // match — log both to confirm the anchor resolved to the right entry.
        AppLogger(category: "RetryDiag").info("[RetryDiag] sub-cut anchor tuId=\(targetToolUseId.prefix(12)) UI(asstMsgIdx=\(asstMsgIdx) blockIdx=\(blockIdx) blocks=\(self.messages[asstMsgIdx].blocks.count)) history(entryIdx=\(entryIdx) partIdx=\(partIdx) entryParts=\(self.agentHistory[entryIdx].parts.count) totalEntries=\(self.agentHistory.count))")

        dumpHistoryPairing("subcut-BEFORE entryIdx=\(entryIdx) partIdx=\(partIdx) targetTU=\(targetToolUseId.prefix(8))")
        let trimmedEntryDbId = agentHistory[entryIdx].dbMessageId
        let partsBefore = agentHistory[entryIdx].parts.count
        // Log exactly which parts the cut removes from this entry (partIdx...).
        // A tool_use here whose tool_result lives in a kept entry → orphan.
        let removedParts = agentHistory[entryIdx].parts[partIdx...].map { p -> String in
            switch p {
            case .text(let t): return "text(\(t.count)ch)"
            case .toolUse(let id, let name, _): return "TU(\(name),\(id.prefix(8)))"
            case .toolResult(let id, _, _, _, _, _, _, _): return "TR(\(id.prefix(8)))"
            case .imageData: return "image"
            }
        }
        AppLogger(category: "PairDiag").info("[PairDiag] subcut removes entry[\(entryIdx)].parts[\(partIdx)...]: [\(removedParts.joined(separator: ", "))]")
        agentHistory[entryIdx].parts = Array(agentHistory[entryIdx].parts[..<partIdx])
        let droppedEntries = (entryIdx + 1 < agentHistory.count) ? (agentHistory.count - (entryIdx + 1)) : 0
        if entryIdx + 1 < agentHistory.count {
            agentHistory.removeSubrange((entryIdx + 1)...)
        }
        AppLogger(category: "RetryDiag").info("[RetryDiag] sub-cut applied entry[\(entryIdx)] parts \(partsBefore)→\(self.agentHistory[entryIdx].parts.count), droppedTrailingEntries=\(droppedEntries), newHistoryCount=\(self.agentHistory.count), trimmedRowDbId=\(trimmedEntryDbId?.prefix(8) ?? "nil")")
        // If this fires ORPHANS, the sub-cut stranded a tool_result — i.e. the
        // (entryIdx, partIdx) cut point removed a tool_use whose tool_result
        // sits in an entry that was NOT dropped. That's the bug to chase.
        dumpHistoryPairing("subcut-AFTER")

        // 3. Persist: delete rows after the trimmed assistant entry, then
        //    rewrite the trimmed entry's row in place.
        let persistedKeepCount = agentHistory.filter { $0.dbMessageId != nil }.count
        logger.info("[RerunToolBlock] sub-message cut tuId=\(targetToolUseId.prefix(12)) keepCount=\(persistedKeepCount) trimmedRow=\(trimmedEntryDbId?.prefix(8) ?? "nil")")
        // [S13/S14] The truncation Task handle: the rerun below awaits it
        // before resuming into the trimmed message.
        var truncationTask: Task<Void, Never>?
        if let sessionId {
            // [T-ios-retry-from-tool-block-oob] Snapshot the whole trimmed entry
            // (a value type) SYNCHRONOUSLY, before the Task suspends. The Task
            // below first awaits deleteMessagesAfterId; during that suspension the
            // re-run agent loop used to run runAgentLoop's "remove orphaned
            // tool_result" pass, which can shrink agentHistory (e.g. 19→18).
            // If we then read `agentHistory[entryIdx]` after the await, entryIdx
            // is stale and the subscript traps with "Index out of range"
            // (ContiguousArrayBuffer.swift:692, crash 2026-05-31). buildRawMessage
            // takes an AgentMessage by value, so the captured snapshot is all we
            // need — never index the live array here. [S14] The rerun now awaits
            // this Task (awaitBeforeRun), so the loop no longer runs during the
            // suspension — the synchronous snapshot stays as defense.
            let trimmedEntry = agentHistory[entryIdx]
            let trimmedParts = trimmedEntry.parts
            let dbId = trimmedEntryDbId
            // [S13] ID-anchored truncation: the trimmed entry's own row is the
            // boundary (it survives, so inclusive:false); if it was never
            // persisted, the last persisted entry before it is. keepCount
            // would cut early on rows loadMessages drops from history.
            // [S14] This path never set the truncation guard — set it here
            // and clear it in the Task once the delete + rewrite land.
            let anchorId = dbId ?? agentHistory[..<entryIdx].last(where: { $0.dbMessageId != nil })?.dbMessageId
            isTruncatingForRetry = true
            truncationTask = Task { [weak self] in
                if let anchorId {
                    await ChatStore.shared.deleteMessagesAfterId(sessionId: sessionId, anchorId: anchorId, inclusive: false)
                } else {
                    await ChatStore.shared.deleteMessagesAfter(sessionId: sessionId, keepCount: 0)
                }
                if let dbId, let self {
                    let raw = await self.buildRawMessage(trimmedEntry)
                    await ChatStore.shared.updateMessageParts(messageId: dbId, parts: raw?.parts ?? Self.contentPartsFallback(trimmedParts))
                }
                self?.isTruncatingForRetry = false
            }
        }

        // 4. toolSnapshots + re-run.
        // [T-ios-retry-double-header] The trimmed assistant message survives
        // at asstMsgIdx (now the last message) with `blockIdx` surviving
        // blocks. Resume INTO it so the new generation continues that turn
        // rather than appending a second assistant message (which rendered a
        // duplicate header). Mark its still-streaming/running tool blocks
        // cancelled first (none should remain before the cut point, but guard).
        for block in messages[asstMsgIdx].blocks {
            if case .streaming = block.toolStatus { block.toolStatus = .cancelled }
            else if case .running = block.toolStatus { block.toolStatus = .cancelled }
        }
        rebuildToolSnapshotsFromMessages()
        launchRerunAgentLoop(label: "retryFromToolBlock", resumeAt: asstMsgIdx, resumeBlocks: blockIdx, awaitBeforeRun: truncationTask)
    }

    /// Fallback ContentPart serialization if buildRawMessage returns nil
    /// (e.g. empty session id). Encodes only text/toolUse/toolResult parts —
    /// imageData parts are dropped (they're re-fetchable and not part of the
    /// truncation invariant). [T-ios-rerun-from-tool-block-position]
    private static func contentPartsFallback(_ parts: [AgentContentPart]) -> [ContentPart] {
        parts.compactMap { p in
            switch p {
            case .text(let t): return .text(t)
            default: return nil
            }
        }
    }

    /// Append text to the chat input, separated by a single space on each side
    /// of an existing draft so quoted snippets stay visually distinct. A
    /// trailing space is always appended so the caret lands after a separator
    /// when the input regains focus. Whitespace-only inserts are dropped.
    ///
    /// Wired up to the `chatInputAppendRequested` notification posted by the
    /// long-press selection menu's "Add to Chat Input" action across markdown
    /// bubbles, table cells, etc.
    func appendToInputText(_ snippet: String) {
        let trimmed = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // [T-ios-append-to-input-eats-draft] Trim the incoming SNIPPET only.
        // The old code trimmed `inputText` too and assigned the trimmed copy
        // back, so "Add to input" silently rewrote the user's existing draft:
        // a deliberate trailing newline (paragraph break they had just typed)
        // was swallowed and replaced by the separator space. The draft is the
        // user's own text and must come back byte-for-byte.
        //
        // The emptiness test still runs on a trimmed view — a draft of only
        // whitespace should be treated as empty rather than producing a
        // leading blank run — but that trimmed value is used for the decision
        // ONLY, never for the assignment.
        if inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            inputText = trimmed + " "
        } else {
            // Preserve the draft verbatim; only add a separator when it does
            // not already end in whitespace (a trailing newline is already a
            // separator, and appending a space after it would re-indent the
            // new line).
            let needsSeparator = !(inputText.last?.isWhitespace ?? false)
            inputText += (needsSeparator ? " " : "") + trimmed + " "
        }
    }

    /// Populate the input bar with the content of a user message for editing.
    /// The next call to send() will truncate the conversation from this message
    /// and re-run the agent loop with the edited content.
    func editMessage(_ messageId: UUID) {
        guard !isProcessing else { return }
        guard let idx = messages.firstIndex(where: { $0.id == messageId }),
              messages[idx].role == .user else { return }

        let msg = messages[idx]

        // Strip <user-attached-files> XML from content to get clean user text
        var text = msg.content
        if let start = text.range(of: "<user-attached-files>") {
            let end = text.range(of: "</user-attached-files>")
            let endBound = end?.upperBound ?? text.endIndex
            text = String(text[text.startIndex..<start.lowerBound] + text[endBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        inputText = text
        editingMessageIndex = idx

        // Restore attachments: convert AttachmentMeta back to InputAttachment
        // by locating the files in the session uploads directory.
        if !msg.attachments.isEmpty, let sid = sessionId {
            let uploadsDir = Self.minisUploadsDir(for: sid)
            var restored: [InputAttachment] = []
            for meta in msg.attachments {
                let fileName = (meta.path as NSString).lastPathComponent
                let fileURL = uploadsDir.appendingPathComponent(fileName)
                guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }
                // Copy to Caches so the normal send() flow works
                let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("InputAttachments")
                try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                let cacheURL = cacheDir.appendingPathComponent(fileName)
                try? FileManager.default.removeItem(at: cacheURL)
                try? FileManager.default.copyItem(at: fileURL, to: cacheURL)

                let ext = (fileName as NSString).pathExtension.lowercased()
                let kind: InputAttachment.Kind
                if ["jpg", "jpeg", "png", "gif", "webp", "heic"].contains(ext) {
                    kind = .image
                } else if ["mp4", "mov", "m4v"].contains(ext) {
                    kind = .video
                } else {
                    kind = .document
                }
                restored.append(InputAttachment(fileName: fileName, cacheURL: cacheURL, kind: kind))
            }
            attachments = restored
        }

        scrollToBottomSignal.send()
        logger.info("✏️ editMessage idx=\(idx) text=\(text.count)ch attachments=\(msg.attachments.count)")
    }

    func cancelEdit() {
        editingMessageIndex = nil
        inputText = ""
        attachments = []
        logger.info("✏️ cancelEdit")
    }

    /// [T-composer-edit-clear] 只退编辑状态，不动草稿。
    ///
    /// 跟 cancelEdit() 的区别：cancelEdit() 是「放弃这次编辑」，连字带附件
    /// 一起清；这个是「编辑时把字删空了」——她定的：字删了就回到语音键，
    /// 附件留着当新草稿继续挂着。只清 editingMessageIndex，inputText 本来
    /// 就是空的才调到这里，attachments 一根不动。
    func exitEditKeepingDraft() {
        editingMessageIndex = nil
        logger.info("exitEditKeepingDraft (attachments kept)")
    }

    /// [S20] Take a batch of queued prompts back into the composer — ALL of
    /// them, not just the last. Texts are joined with a newline in queue
    /// order; every prompt's attachments are merged in. Existing composer
    /// text is kept (the taken-back text is appended after it), never
    /// overwritten.
    private func restoreTakenBackPrompts(_ takenBack: [QueuedPrompt]) {
        let texts = takenBack
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !texts.isEmpty {
            let joined = texts.joined(separator: "\n")
            if inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                inputText = joined
            } else {
                inputText = inputText + "\n" + joined
            }
        }
        let mergedAttachments = takenBack.flatMap { $0.attachments }
        if !mergedAttachments.isEmpty {
            attachments.append(contentsOf: mergedAttachments)
        }
    }

    func cancel() {
        // [T-bka-bg-resume] A user Stop outranks any queued auto-resume.
        pendingBackgroundAutoResume = false
        lastCaughtError = nil
        let lastBlocks = (messages.last?.role == .assistant) ? messages.last!.blocks.count : -1
        let lastRole = messages.last.map { $0.role == .assistant ? "assistant" : "user" } ?? "nil"
        logger.info("⏹️ cancel() START session=\(self.sessionId ?? "nil") isProcessing=\(self.isProcessing) lastRole=\(lastRole) lastBlocks=\(lastBlocks) currentTask=\(self.currentTask != nil)")
        dumpCandidateState("cancel-START")
        // [T-ios-queued-candidate-not-onscreen] Snapshot the queue + on-screen
        // messages at Stop time, and again 500ms later, so we can see whether a
        // queued candidate that drains after Stop actually lands on screen.
        dumpQueueSnapshot("stop-BEFORE")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.dumpQueueSnapshot("stop-AFTER+500ms")
        }
        isSuspended = false
        if let sid = sessionId {
            SessionConcurrencyManager.shared.cancelWait(sessionId: sid)
        }
        stopCurrentCommand()
        // If the loop is suspended waiting for foreground, resume it so
        // Task cancellation can propagate through the continuation.
        backgroundSuspended = false
        if let c = foregroundContinuation {
            foregroundContinuation = nil
            c.resume()
        }
        // If the loop is suspended for browser takeover, resume it.
        browserTakeoverActive = false
        takeoverTimeoutTask?.cancel()
        takeoverTimeoutTask = nil
        if let c = takeoverContinuation {
            takeoverContinuation = nil
            c.resume()
        }
        if let c = midActionTakeoverContinuation {
            midActionTakeoverContinuation = nil
            c.resume()
        }
        if let obs = foregroundObserver {
            NotificationCenter.default.removeObserver(obs)
            foregroundObserver = nil
        }
        userDidCancel = true
        // [T-stop-sibling-subagent] Stop means the whole turn is over: the sub
        // agents this conversation started are stopped with it (silently — their
        // late results are exactly what the user just stopped), and any result
        // still in flight is dropped at delivery instead of waking this
        // conversation with a "cancelled" report the parent would read as a
        // failed sub-task and immediately re-delegate.
        delegationResultsMuted = true
        if let sid = sessionId {
            // Drop the backlog FIRST: cancelling a running job drains the queue,
            // which would otherwise start the very delegations just stopped.
            AgentJobRegistry.shared.dropQueuedDelegations(parent: sid, reason: "user stop")
            // ONLY delegations the model made (`origin == .tool`). A scheduled
            // task that happens to target this conversation is the user's own
            // alarm, not part of the turn just stopped — it keeps its schedule.
            for job in AgentJobRegistry.shared.activeChildren(parent: sid) where job.origin == .tool {
                AgentJobRegistry.shared.cancel(jobId: job.id, reason: "user stop", silent: true)
            }
            // [AUD-05] The timers this conversation STARTED that fire back into
            // it are the exception, and this is the wiring that comment
            // promised: a loop that keeps re-running here is ongoing work, and
            // Stop is how the user stops ongoing work. Reminders aimed at their
            // own new session keep their schedule — see
            // `cancelScheduled(createdBy:inConversationOnly:)`. The callbacks
            // those cancellations would normally deliver are dropped by
            // `delegationResultsMuted` above, so the conversation still goes
            // quiet exactly as Stop means it to.
            let stoppedTimers = AgentJobRegistry.shared.cancelScheduled(
                createdBy: sid, reason: "user stop", inConversationOnly: true)
            if stoppedTimers > 0 {
                transientNotice = String(format: AppLocalized("已停止 %d 个向本会话触发过的定时任务"),
                                         stoppedTimers)
            }
        }
        // [S21] Synchronously abort the in-flight provider HTTP call BEFORE
        // cancelling the loop task: Task cancellation is cooperative, and the
        // SSE iterator only checks it between events, so without this the
        // stream can keep landing text after Stop. Cancelling a finished task
        // is a no-op, and the registry is empty when no stream is live, so
        // this is safe to call on every cancel().
        (activeChatProvider as? ProviderStreamCancellable)?.cancelActiveStreams()
        currentTask?.cancel()
        currentTask = nil
        autoRetryAttempt = 0
        autoRetryCountdown = 0
        if let sid = sessionId {
            logger.info("🔥 cache keep-alive: cancelling on user cancel — session=\(sid.prefix(8))")
            CacheKeepAliveManager.shared.cancelKeepAlive(sessionId: sid)
        }
        // Don't modify blocks here — the cancelled task may still be writing to them.
        // The task's error handler checks userDidCancel to mark as interrupted and
        // set canResume. We set isProcessing = false immediately for responsive UI.
        isProcessing = false
        // Cancel compact task if running — the task's CancellationError handler
        // will update the status message and clean up state.
        if isCompacting {
            compactTask?.cancel()
            compactTask = nil
            // Restore all queued compact-and-send messages back to input.
            // [S20] Every queued prompt comes back (texts joined, attachments
            // merged) — taking only the last one silently dropped the rest.
            for queued in promptQueue {
                messages.removeAll { $0.queuedPromptId == queued.id }
            }
            restoreTakenBackPrompts(promptQueue)
            promptQueue.removeAll()
            // [turn-done-notice] The taken-back prompts never run, so their
            // recorded silence is moot.
            queuedPromptsSuppressingNotice.removeAll()
        }
        endBackgroundProcessing()

        // [T-stop-whole-queue] 停止 = 连排队一起停。
        //
        // 以前 cancel() 只杀当前这轮,200 毫秒后又把排队的那几条接着跑 ——
        // 她那句「点暂停要停的是整队」就是这么来的:点了停,AI 顿一下又自己
        // 开回去。现在把排队的撤回来:消息从列表里收掉,全部的文字和附件
        // 放回输入框,不让她丢字,然后不再重开 drain。
        if !isCompacting, !promptQueue.isEmpty {
            let takenBack = promptQueue
            promptQueue.removeAll()
            // [turn-done-notice] The taken-back prompts never run, so their
            // recorded silence is moot.
            queuedPromptsSuppressingNotice.removeAll()
            for queued in takenBack {
                messages.removeAll { $0.queuedPromptId == queued.id }
            }
            // [S20] Take the WHOLE queue back, not just the last prompt.
            // Still gated on editingMessageIndex == nil: while an edit is in
            // progress the composer holds the edit text, and restoring queued
            // text there would clobber it. (Narrow known gap: editing + Stop
            // with queued prompts still drops them — pre-existing behavior,
            // unchanged by this batch.)
            if editingMessageIndex == nil {
                restoreTakenBackPrompts(takenBack)
            }
            logger.info("⏹️ cancel() — took back \(takenBack.count) queued prompt(s)")
        }
    }

    /// [S24] Single choke point for consuming the prompt queue. Both consumers
    /// — drainQueuedPromptsInner (post-loop drain) and injectQueuedPromptsAsNewTurn
    /// (mid-loop, after a tool call closes) — take through here, so a queued
    /// prompt can only ever be taken once. The take is synchronous on this
    /// @MainActor class, so take-and-clear is atomic: no second consumer can
    /// interleave between the read and the clear. No shared boolean guard is
    /// used on purpose: inject runs nested inside drain's guarded region, so
    /// a shared boolean would make inject skip prompts drain is already
    /// handling. isDrainingQueue stays as the drain-vs-drain guard only.
    private func takeQueuedPrompts() -> [QueuedPrompt] {
        let queued = promptQueue
        promptQueue.removeAll()
        // [turn-done-notice] A taken batch joins the turn that is running (or
        // the one the drain is about to run) — it has no epilogue of its own,
        // so there is no per-batch flag to set. The only correct move here is
        // the other direction: if the batch carries any prompt the user
        // initiated (anything not recorded in `queuedPromptsSuppressingNotice`
        // — hand-queued sends, compact-and-send prompts that arrived on a
        // user path; a compact-and-send prompt that arrived on a silent path
        // IS recorded by compactAndSend), the combined turn is
        // user-meaningful, so clear the suppress flag and let it announce.
        // An all-silent batch leaves the flag exactly as the outer turn set it.
        // [turn-done-notice] Also record whether this batch carried a
        // user-initiated prompt in `takenBatchHadUserPrompt` (sticky; reset
        // only by the post-compact drain Task). The take is the single choke
        // point for both consumers, so this also covers batches injected
        // mid-loop, which join the same turn the drain Task toasts for.
        if queued.contains(where: { !queuedPromptsSuppressingNotice.contains($0.id) }) {
            suppressGeneralCompletionNotification = false
            takenBatchHadUserPrompt = true
        }
        // The queue is empty now, so any id still in the set belongs to a
        // prompt that was removed without running (removeQueuedPrompt,
        // withdrawQueuedMessage, cancel's take-back) and can never drain.
        queuedPromptsSuppressingNotice.removeAll()
        return queued
    }

    /// Drain any queued prompts after an agent loop finishes.
    /// Called from send(), retry(), resume(), and retryFromMessage() before setting isProcessing=false.
    /// Uses a while loop + final yield to catch prompts queued during the last streaming response.
    /// Reentrancy-guarded entry point. Only ONE drain may be active at a time:
    /// the superseded original Task's post-loop drain can race a drain started
    /// by retry/resume, and without this guard both would run the queued turn
    /// and double-fire the next request (every tool call + reply twice). The guard is set/cleared only on @MainActor so
    /// check-and-set is atomic and held across the inner `await runAgentLoop()`.
    /// [T-ios-concurrent-stop-double-request]
    /// `internal` (not `private`) so `compactAndSend` in the +Compaction
    /// extension file can drain through this same path after a compact.
    ///
    /// [turn-done-notice] Returns whether this call actually ran a turn:
    /// false when it early-returns (another drain is active) or the queue
    /// was empty / cancelled before anything was taken. The post-compact
    /// drain Task uses this so it toasts only when it drained something
    /// (review 9 F2): the old unconditional `finishTurn()` toasted
    /// "completed" for a prompt that had not run yet, and the prompt's own
    /// epilogue toasted a second time.
    @discardableResult
    func drainQueuedPrompts() async -> Bool {
        guard !self.isDrainingQueue else {
            logger.info("📨[DRAIN] Already draining in another task — skipping duplicate drain")
            return false
        }
        self.isDrainingQueue = true
        defer { self.isDrainingQueue = false }
        return await drainQueuedPromptsInner()
    }

    /// The actual drain loop. Unguarded so its own tail-recursion for late
    /// arrivals (below) doesn't trip the reentrancy guard — that guard only
    /// gates cross-Task duplicate entry, which all goes through the wrapper.
    private func drainQueuedPromptsInner() async -> Bool {
        var drainedAny = false
        while !self.userDidCancel && !self.promptQueue.isEmpty {
            // If the Task itself is cancelled (e.g. user tapped stop), don't
            // consume queue items — cancel() already took the queue back
            // (messages removed, last text returned to the input box).
            guard !Task.isCancelled else {
                logger.info("📨[DRAIN] Task cancelled — leaving \(self.promptQueue.count) prompt(s) in queue")
                break
            }
            // [S24] Take via the single choke point — the queue may only ever be
            // consumed here and in injectQueuedPromptsAsNewTurn, through
            // takeQueuedPrompts().
            let queued = self.takeQueuedPrompts()
            // [turn-done-notice] Set at take time (before runAgentLoop), so a
            // turn that fails still counts as drained — its failure toast must
            // fire. A batch taken but never run (Task cancelled before the
            // take) leaves this false.
            drainedAny = true
            logger.info("📨[DRAIN] Draining \(queued.count) queued prompt(s)")

            let sid = self.sessionId ?? "unknown"
            let uploadsDir = Self.minisUploadsDir(for: sid)
            let isoFmt = ISO8601DateFormatter()
            isoFmt.formatOptions = [.withInternetDateTime]
            let nowStr = isoFmt.string(from: Date())
            try? FileManager.default.createDirectory(at: uploadsDir, withIntermediateDirectories: true)

            // [10-20 醒醒] 逐条进历史，每条独立。这里原来把所有排队消息
            // 压成一条 user turn，模型只读到一段话，分不出是几句。
            // isQueued 的翻转让 appendQueuedPromptsAsOwnTurns 自己负责，
            // 顺序是「先标送达中（蓝点）→ 落库 → 再翻 false（点消失）」。
            await self.appendQueuedPromptsAsOwnTurns(queued, uploadsDir: uploadsDir, nowStr: nowStr)
            self.scrollToBottomSignal.send()

            let drainToken = self.beginAgentRun()
            do {
                try await self.runAgentLoop()
            } catch is CancellationError {
                guard self.runGeneration == drainToken else { break }  // [redo-948 #11]
                logger.info("Agent loop (queued-drain) cancelled")
                self.finishStoppedTurn()
                // Don't consume remaining queue items — cancel() already took
                // the queue back (messages removed, last text returned).
                break
            } catch {
                guard self.runGeneration == drainToken else { break }  // [redo-948 #11]
                let rawDesc = String(describing: error)
                self.lastCaughtError = error  // [T-bka-bg-resume] classified at epilogue
                logger.error("Agent loop (queued-drain) error: \(rawDesc)")
                if self.turnWasStopped {
                    self.finishStoppedTurn()
                } else {
                    let displayDesc = Self.friendlyErrorMessage((error as? LocalizedError)?.errorDescription ?? rawDesc)
                    // [T-stream-empty-banner-trace] Diagnostic: log the
                    // messages-tail state when an agent-loop error
                    // surfaces so we can tell whether the placeholder
                    // assistant message survived the failure (bubble
                    // path) or got pruned beforehand (banner path).
                    // Catalyst users have reported the loading
                    // indicator flashing once and the error red banner
                    // appearing at the top of the chat with no
                    // placeholder bubble — that's the "else" branch
                    // below and it shouldn't happen if runAgentLoop's
                    // line 5124 placeholder is still in `messages`.
                    let lastRoleStr = self.messages.last.map { "\($0.role)" } ?? "nil"
                    let lastBlocks = self.messages.last?.blocks.count ?? -1
                    let lastErr = self.messages.last?.error ?? "nil"
                    let tail3 = self.messages.suffix(3).map { "\($0.role)(\($0.blocks.count)blk err=\($0.error ?? "nil"))" }.joined(separator: " > ")
                    AppLogger(category: "StreamError").error("[StreamError] catch displayDesc=\"\(displayDesc.prefix(120))\" msgCount=\(self.messages.count) lastRole=\(lastRoleStr) lastBlocks=\(lastBlocks) lastErr=\(lastErr) tail=\(tail3)")
                    // [T-ios-retry-tool-blocks-invisible / T-stream-empty-banner-trace]
                    // Resolve the streaming assistant by the last ASSISTANT row,
                    // not messages.last. A queued .user message (enqueuePrompt
                    // appends one mid-tool) sits AFTER the candidate, so
                    // messages.last would be that user row — the error then fell
                    // through to the top red banner (vm.errorMessage) instead of
                    // attaching to the assistant bubble. Same root cause as the
                    // Stop-loses-content fix.
                    if let last = self.messages.last(where: { $0.role == .assistant }) {
                        last.error = displayDesc
                        Task { await self.persistErrorInfo(displayDesc) }  // [T-error-persist-ios]
                        AppLogger(category: "StreamError").error("[StreamError] → bubble path (set last.error)")
                    } else {
                        self.reportTurnFailure(displayDesc)   // [T-ios-error-banner-lost]
                        AppLogger(category: "StreamError").error("[StreamError] → banner path (carrier row + vm.errorMessage set)")
                    }
                }
                break
            }
        }

        // Yield once to let any last-moment enqueuePrompt() calls execute
        await Task.yield()
        if !Task.isCancelled && !self.userDidCancel && !self.promptQueue.isEmpty {
            logger.info("📨[DRAIN] Late arrivals after yield: \(self.promptQueue.count)")
            // Recurse on the INNER worker (we already hold the reentrancy guard)
            // so late-arrival handling isn't skipped by our own guard.
            let lateDrained = await drainQueuedPromptsInner()
            drainedAny = drainedAny || lateDrained
        }
        return drainedAny
    }

    /// [T-ios-queued-message-continues-prev-turn] Drain any prompts the user
    /// queued mid-run and append them as ONE standalone user turn, then start a
    /// fresh assistant message so the next loop iteration produces a dedicated
    /// response. Called ONLY from the agent loop's finish branch (after the
    /// current turn's tool loop has fully converged to a no-tool-use assistant
    /// reply), so the queued prompt never gets folded into a mid-loop tool_result
    /// (which made the model treat it as in-loop context for the previous turn).
    ///
    /// Returns true if a prompt was injected (caller should `continue` the loop
    /// instead of breaking). `msgIdx` / `committedBlockCount` are advanced to the
    /// new assistant message. The caller must have already persisted the just-
    /// finished assistant reply before calling this.
    /// [10-20 醒醒] 把排队消息**逐条**写进 agentHistory，不合并。
    ///
    /// 她定的：多条排队消息每条独立，模型该看见几句就是几句。
    /// 合并会丢掉「这是第二句」这件事，模型只当一段话读。
    ///
    /// 逐条追加会遇到同一角色的连续折叠问题——`mergeConsecutiveSameRole`
    /// 出站时把相邻 user 合进一个 content list，界面上两条就变一条了。
    /// 所以每两条之间垫一条 assistant 桥（`RawMessage.internalBridgeText`），
    /// 这个常量是会话重载时识别「内部行、不要显示成气泡」的凭据，
    /// 沿用它，UI 不会多出气泡。
    ///
    /// 返回每条对应持久化后的 dbRowId（顺序与入参一致），失败的位置为 nil。
    /// [queue-batch 11-24 醒醒] 每条排队消息都给模型一个时间锚点。
    ///
    /// 她的要求：每条都带时间给模型，界面上不显示；隔了半小时以上，
    /// 下一次提一句隔了多久。模型靠这个判断"她是刚说完"还是
    /// "隔了很久才补一句"，回话的语气和取舍都会不一样。
    ///
    /// 用 relative 而不是绝对钟点：模型没有时区概念，绝对时间
    /// 对它没意义，间隔才是它能用的信息。
    private func queuedTimingNote(for prompt: QueuedPrompt, previous: QueuedPrompt?) -> String {
        let fmt = DateFormatter()
        // [T-user-message-timestamp 12-07 醒醒] 带上日期，隔天回来也分得清；
        // 间隔信息仍用下面的相对描述。
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        fmt.locale = Locale(identifier: "en_US_POSIX")

        guard let prev = previous else {
            return "(Sent at \(fmt.string(from: prompt.timestamp)).)"
        }
        let gap = prompt.timestamp.timeIntervalSince(prev.timestamp)
        let seconds = Int(gap.rounded())

        // 半小时以上：单独提一句，让模型知道这是个明显的停顿。
        if gap >= 1800 {
            let minutes = Int(gap / 60)
            return "(Sent at \(fmt.string(from: prompt.timestamp)), \(minutes) minutes after the previous message — a long pause, treat it as a fresh thought.)"
        }
        if seconds <= 2 {
            return "(Sent at \(fmt.string(from: prompt.timestamp)), right after the previous message — same burst.)"
        }
        return "(Sent at \(fmt.string(from: prompt.timestamp)), \(seconds) seconds after the previous message.)"
    }

    /// 返回每条对应持久化后的 dbRowId（顺序与入参一致），失败的位置为 nil。
    @discardableResult
    private func appendQueuedPromptsAsOwnTurns(
        _ queued: [QueuedPrompt],
        uploadsDir: URL,
        nowStr: String
    ) async -> [String?] {
        var rowIds: [String?] = []
        for (qIdx, prompt) in queued.enumerated() {
            // 附件先落盘，UI 上的缩略图跟着换成正式 meta。
            var parts: [AgentContentPart] = []
            if !prompt.attachments.isEmpty {
                let (attParts, attMetas) = processAttachments(prompt.attachments, uploadsDir: uploadsDir, nowStr: nowStr)
                parts.append(contentsOf: attParts)
                Self.cleanupAttachmentFiles(prompt.attachments)
                if let chatMsg = messages.first(where: { $0.queuedPromptId == prompt.id }) {
                    chatMsg.attachments = attMetas
                    chatMsg.inputAttachments = []
                    NotificationCenter.default.post(name: .minisUserAttachmentsMounted, object: chatMsg.id)
                }
            }
            // [queue-drop-11-24 修] 这里原来有一句 `guard !parts.isEmpty`
            // 卡在「只加了附件、还没加文字」的位置 —— 纯文字消息（没有附件）
            // 走到这里 parts 必然是空的，于是被 rowIds.append(nil) + continue
            // 直接丢掉：队列被清空、气泡上的小圆圈一直不消失、模型从没见过这几句。
            // 613 就是这么把「3」「4」「5」全吃掉的。
            // 空判必须放在**文字也加完**之后，见函数尾部。

            // [queue-batch 11-24 醒醒] 时间锚点：每条排队消息都带，界面上不显示。
            //
            // 挂在**用户消息自己的文本尾部**，不挂在桥接消息上——垫桥要处理
            // 「连续 assistant 会被 mergeConsecutiveSameRole 合并」这个副作用，
            // 合并后桥和上一轮回复黏成一条，模型看到的回复是被改过的。
            //
            // 挂在用户消息上不碰角色连续性：这条本来就是 user，后面接什么
            // 角色都不影响。界面上也不显示，因为气泡渲染读的是 ChatMessage
            // 的 `text`（原始文本），而这里改的是 agentHistory 的 parts。
            let prevPrompt: QueuedPrompt? = qIdx > 0 ? queued[qIdx - 1] : nil
            let timingNote = queuedTimingNote(for: prompt, previous: prevPrompt)
            if !prompt.text.isEmpty {
                parts.append(.text(prompt.text + "\n\n" + timingNote))
            } else {
                // 纯附件消息也要有时间锚点，否则模型分不清是刚发还是隔了很久。
                parts.append(.text(timingNote))
            }
            // [queue-drop-11-24] 现在文字/附件/时间都加完了，parts 必不为空。
            // 这里再兜一次底：万一将来有人把上面的赋值改没了，也不能让
            // 一条 user 消息空着进历史（空 content 会被上游 400 掉整批）。
            guard !parts.isEmpty else { rowIds.append(nil); continue }
            // 上一条也是 user 就垫一条桥，防止出站被折叠。
            // 用 queuedFollowUpBridgeText 而不是 internalBridgeText：
            // 后者写的是「任务被新消息打断」，连发三条会读成三次打断。
            if agentHistory.last?.role == .user {
                let bridge = AgentMessage(role: .assistant, parts: [.text(RawMessage.queuedFollowUpBridgeText)])
                let bridgeIdx = agentHistory.count
                agentHistory.append(bridge)
                if let bid = await persistAgentMessage(bridge, snapshots: [:]), bridgeIdx < agentHistory.count {
                    agentHistory[bridgeIdx].dbMessageId = bid
                }
            }

            // 送达中：气泡旁的小圆点变蓝。
            if let chatMsg = messages.first(where: { $0.queuedPromptId == prompt.id }) {
                chatMsg.isDelivering = true
            }

            let msg = AgentMessage(role: .user, parts: parts)
            let idx = agentHistory.count
            agentHistory.append(msg)
            var rowId: String?
            if let pid = await persistAgentMessage(msg, snapshots: [:]), idx < agentHistory.count {
                agentHistory[idx].dbMessageId = pid
                rowId = pid
                // 现在一条历史对一条 UI 行，1:1 打标，不再是「N 行共享一个 id」。
                if let chatMsg = messages.first(where: { $0.queuedPromptId == prompt.id }) {
                    chatMsg.dbRowId = pid
                }
            }
            rowIds.append(rowId)

            // 已进上下文：isQueued 翻 false，小圆点消失，撤回按钮也一起消失。
            if let chatMsg = messages.first(where: { $0.queuedPromptId == prompt.id }) {
                chatMsg.isDelivering = false
                chatMsg.isQueued = false
            }
        }
        return rowIds
    }

    /// [queue-batch 11-24 醒醒] 攒批去抖：等队列安静下来再一次性注入。
    ///
    /// 她要的效果（她的原话）：第一条来了先等 1 秒，1 秒里又来了就接着等；
    /// 1 秒没新的了，就把这几条按顺序拼成一次发过去。
    ///
    /// 没有这一步的话，她手速比工具循环快，就会出现「发三条、AI 追着回三条」
    /// ——每批工具跑完检查一次队列，那时只看得见当时那一条。
    ///
    /// 等的位置在「工具已经跑完、模型还没被调用」的空档里，用户感知只是
    /// 「多想了一下」，不是「卡了」。上限 5 秒，防止她一直发导致永不回复。
    private func awaitQueueSettle() async {
        guard !promptQueue.isEmpty else { return }
        let deadline = Date().addingTimeInterval(5)
        var lastCount = promptQueue.count
        while !Task.isCancelled {
            // 1 秒静默窗：这 1 秒内没新增就算攒够了。
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Task.isCancelled { return }
            let nowCount = promptQueue.count
            if nowCount == lastCount { return }   // 安静了，攒够
            if Date() >= deadline { return }      // 她一直在发，别无限等
            lastCount = nowCount
        }
    }

    private func injectQueuedPromptsAsNewTurn(
        msgIdx: inout Int,
        committedBlockCount: inout Int,
        turnUsage: TokenUsage
    ) async -> Bool {
        guard !promptQueue.isEmpty else { return false }
        // [queue-batch 11-24] 先攒批再取：让她连发的几条一次进历史、一次回。
        await awaitQueueSettle()
        guard !promptQueue.isEmpty, !Task.isCancelled else { return false }
        // [S24] Take via the single choke point (see takeQueuedPrompts()).
        let queued = takeQueuedPrompts()

        let qSid = sessionId ?? "unknown"
        let qUploadsDir = Self.minisUploadsDir(for: qSid)
        let qIsoFormatter = ISO8601DateFormatter()
        qIsoFormatter.formatOptions = [.withInternetDateTime]
        let qNowStr = qIsoFormatter.string(from: Date())
        try? FileManager.default.createDirectory(at: qUploadsDir, withIntermediateDirectories: true)

        // [10-20 醒醒] 逐条进历史，每条独立。
        let rowIds = await appendQueuedPromptsAsOwnTurns(queued, uploadsDir: qUploadsDir, nowStr: qNowStr)
        // 全空就收工。
        guard rowIds.contains(where: { $0 != nil }) else {
            logger.warning("injectQueuedPromptsAsNewTurn: \(queued.count) queued prompt(s) produced no content, skipping")
            return false
        }

        // Cache markdown on the completed assistant message before starting a new one
        if msgIdx < messages.count {
            for i in messages[msgIdx].blocks.indices {
                if case .text = messages[msgIdx].blocks[i].kind, !messages[msgIdx].blocks[i].content.isEmpty {
                    messages[msgIdx].blocks[i].cachedMarkdown = MarkdownContent(prepareMarkdownForRender(messages[msgIdx].blocks[i].content))
                    cacheAttributedString(for: messages[msgIdx].blocks[i])
                }
            }
            // Clear "thinking" indicator + store usage on the just-finished assistant message
            messages[msgIdx].isAwaitingModelResponse = false
            messages[msgIdx].usage = turnUsage
        }
        // Start a new assistant message so the next response appears below the queued user message
        messages.append(ChatMessage(role: .assistant, content: "", blocks: []))
        msgIdx = messages.count - 1
        committedBlockCount = 0
        self.committedBlockCount = 0
        scrollToBottomSignal.send()
        logger.info("Injected \(queued.count) queued prompt(s) as new turn after tool loop, new msgIdx=\(msgIdx)")
        return true
    }

    /// Handle post-cancellation cleanup on the assistant message.
    /// Called from task error handlers after the agent loop has stopped writing to blocks.
    /// Preserves visible content after user cancel and enables Resume.
    ///
    /// Case 1 (tool execution cancel): The tool loop already committed blocks and
    ///   tool_result to agentHistory — just mark non-terminal tool blocks as .cancelled.
    /// Case 2 (text/parameter streaming cancel): Preserve partial text, remove incomplete
    ///   tool blocks, commit to agentHistory, and inject a "Continue" user message.
    /// [T-ios-retry-orphan-toolresult] Compact dump of the agentHistory
    /// tool_use ↔ tool_result pairing. One line per entry showing role + the
    /// tool_use ids it issues (TU:) and tool_result ids it answers (TR:), then a
    /// summary flagging every orphan: a TR whose TU is absent, or a TU with no
    /// answering TR. Grep `[PairDiag]`. Used around retryFromToolBlock's
    /// sub-message cut to see whether the cut leaves a tool_result stranded
    /// (which runAgentLoop's orphan-removal pass then has to delete, and which
    /// is the suspected source of the "AI discusses douban but the user prompt
    /// is gone" state).
    private func dumpHistoryPairing(_ tag: String) {
        var tuIds = Set<String>()
        var trIds = Set<String>()
        var lines: [String] = []
        for (i, msg) in agentHistory.enumerated() {
            var tus: [String] = []
            var trs: [String] = []
            for part in msg.parts {
                if case .toolUse(let id, _, _) = part { tus.append(String(id.prefix(8))); tuIds.insert(id) }
                if case .toolResult(let id, _, _, _, _, _, _, _) = part { trs.append(String(id.prefix(8))); trIds.insert(id) }
            }
            var hasText = false
            for part in msg.parts { if case .text(let t) = part, !t.isEmpty { hasText = true } }
            let tuStr = tus.isEmpty ? "" : " TU:[\(tus.joined(separator: ","))]"
            let trStr = trs.isEmpty ? "" : " TR:[\(trs.joined(separator: ","))]"
            let textStr = hasText ? " text" : ""
            lines.append("  [\(i)] \(msg.role.rawValue)\(textStr)\(tuStr)\(trStr)")
        }
        // Orphan detection (full-id compare).
        var orphanTR: [String] = []
        var orphanTU: [String] = []
        for (_, msg) in agentHistory.enumerated() {
            for part in msg.parts {
                if case .toolResult(let id, _, _, _, _, _, _, _) = part, !tuIds.contains(id) {
                    orphanTR.append(String(id.prefix(8)))
                }
                if case .toolUse(let id, _, _) = part, !trIds.contains(id) {
                    orphanTU.append(String(id.prefix(8)))
                }
            }
        }
        let verdict = (orphanTR.isEmpty && orphanTU.isEmpty)
            ? "PAIRING-OK"
            : "ORPHANS orphanTR=[\(orphanTR.joined(separator: ","))] orphanTU=[\(orphanTU.joined(separator: ","))]"
        AppLogger(category: "PairDiag").info("[PairDiag] \(tag) count=\(self.agentHistory.count) \(verdict)\n\(lines.joined(separator: "\n"))")
    }

    /// [T-ios-queued-candidate-not-onscreen] Snapshot the prompt queue
    /// (`promptQueue`, the pending queued sends) and the on-screen message array
    /// (`messages`) — last 20 of each as compact summaries — to trace the
    /// "queued candidate executed but never rendered" bug. Grep `[QueueDiag]`.
    func dumpQueueSnapshot(_ tag: String) {
        // On-screen message array (last 20).
        let msgTail = messages.suffix(20)
        let msgStartIdx = messages.count - msgTail.count
        var msgLines: [String] = []
        for (offset, m) in msgTail.enumerated() {
            let idx = msgStartIdx + offset
            let roleStr: String = {
                switch m.role {
                case .user: return "user"
                case .assistant: return "asst"
                case .compactDivider: return "divider"
                case .systemInfo: return "sysinfo"
                }
            }()
            let queuedMark = m.isQueued ? " QUEUED(\(m.queuedPromptId?.uuidString.prefix(8) ?? "?"))" : ""
            let text = m.content.isEmpty
                ? (m.blocks.isEmpty ? "" : m.blocks.compactMap { $0.content.isEmpty ? nil : $0.content }.first ?? "")
                : m.content
            let preview = text.replacingOccurrences(of: "\n", with: "⏎").prefix(50)
            msgLines.append("  msg[\(idx)] \(roleStr) blocks=\(m.blocks.count)\(queuedMark) id=\(m.id.uuidString.prefix(8)) \"\(preview)\"")
        }
        // Prompt queue (last 20).
        let queueTail = promptQueue.suffix(20)
        var queueLines: [String] = []
        for p in queueTail {
            let preview = p.text.replacingOccurrences(of: "\n", with: "⏎").prefix(50)
            queueLines.append("  q[\(p.id.uuidString.prefix(8))] att=\(p.attachments.count) \"\(preview)\"")
        }
        logger.info("📋[QueueDiag] \(tag) — promptQueue=\(self.promptQueue.count) messages=\(self.messages.count) isProcessing=\(self.isProcessing)\nPROMPT-QUEUE (last \(queueTail.count)):\n\(queueLines.joined(separator: "\n"))\nMESSAGES (last \(msgTail.count)):\n\(msgLines.joined(separator: "\n"))")
    }

    /// [T-ios-stop-candidate-message-lost] One-line-per-block dump of the
    /// candidate (last assistant) message + the committed-count cursors. Use
    /// `xcrun simctl spawn booted log stream | grep StopDiag` (or read the
    /// daily LoggingManager file) to trace which blocks survive a Stop.
    private func dumpCandidateState(_ tag: String) {
        let so = self.committedBlockCount
        let pso = self.prevCommittedBlockCount
        let histLast = agentHistory.last.map { "\($0.role.rawValue)[\($0.parts.count)p]" } ?? "nil"
        // Resolve the candidate by the last ASSISTANT row (a queued .user
        // message can sit after it), not messages.last.
        guard let candidateIdx = messages.lastIndex(where: { $0.role == .assistant }) else {
            logger.info("⏹️[StopDiag] \(tag) — no assistant message at all (messagesLast=\(self.messages.last?.role == .user ? "user" : "nil")) committed=\(so) prevCommitted=\(pso) histLast=\(histLast) canResume=\(self.canResume)")
            return
        }
        let last = messages[candidateIdx]
        let trailingQueued = candidateIdx < messages.count - 1
        logger.info("⏹️[StopDiag] \(tag) — candidate idx=\(candidateIdx) trailingQueued=\(trailingQueued) blocks=\(last.blocks.count) committed=\(so) prevCommitted=\(pso) histLast=\(histLast) canResume=\(self.canResume) msgId=\(last.id.uuidString.prefix(8))")
        for (i, b) in last.blocks.enumerated() {
            let kindStr: String = {
                switch b.kind {
                case .text: return "text"
                case .thinking: return "thinking"
                case .shellTool: return "shellTool"
                case .fileReadTool: return "fileRead"
                case .fileWriteTool: return "fileWrite"
                case .fileEditTool: return "fileEdit"
                case .browserTool: return "browser"
                case .readImageTool: return "readImage"
                case .memoryTool: return "memory"
                case .delegateTool: return "delegate"
                case .askUserTool: return "askUser"
                case .genericTool: return "genericTool"
                case .info: return "info"
                }
            }()
            let statusStr: String = {
                guard let s = b.toolStatus else { return "-" }
                switch s {
                case .streaming: return "streaming"
                case .running: return "running"
                case .cancelled: return "cancelled"
                default: return "\(s)"
                }
            }()
            let committedMark = i < so ? "C" : "·"  // C = already committed to agentHistory
            let preview = b.content.replacingOccurrences(of: "\n", with: "⏎").prefix(40)
            logger.info("⏹️[StopDiag]   [\(committedMark)] block[\(i)] kind=\(kindStr) status=\(statusStr) len=\(b.content.count) tuId=\(b.toolUseId?.prefix(8) ?? "-") \"\(preview)\"")
        }
    }

    /// [turn-done-notice] Single turn-end funnel: every turn epilogue
    /// (send / retry / resume / resumeUnansweredUserTurn /
    /// launchRerunAgentLoop) ends here, after the queue drain and before
    /// `isProcessing = false`. The drain's own turns do not come through
    /// here, so one call covers one user-visible turn. A superseded task's
    /// epilogue returns early on `Task.isCancelled` before reaching this,
    /// so a turn is announced at most once. The haptic fires
    /// unconditionally; the notice below is gated (cancelled / child /
    /// programmatic / viewing / background).
    ///
    /// Internal (not private) on purpose: `schedulePostCompactDrain()`
    /// (AIChatViewModel+Compaction.swift) is this turn's only epilogue on
    /// the compact-and-send path, and Swift `private` is file-scoped.
    func finishTurn() {
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        announceTurnFinishedIfNeeded()
    }

    /// [turn-done-notice] "写完提醒": a turn finished while she wasn't
    /// looking at this session, so tell her instead of letting her come
    /// back and discover it finished long ago.
    ///
    /// Why here and not in `endBackgroundProcessing`: that funnel is hit
    /// from ~15 sites, including cancel cleanup and the bg-task-expiry
    /// handler (a SUSPENDED turn, not a finished one) — it cannot tell a
    /// finished turn from those. This funnel is reached exactly once per
    /// finished turn, with the outcome known.
    ///
    /// Three outlets, mirroring AgentJobCompletionNotice:
    /// 1. Foreground + viewing this session -> nothing (the answer is in
    ///    front of her). 2. Foreground + elsewhere -> toast (this method).
    /// 3. App in background -> local notification (endBackgroundProcessing
    ///    already does this; this method stays out of its way).
    ///
    /// Skipped: user-cancelled turns (Stop means quiet); sub-agent child
    /// turns (the job notice owns child completion — one notice per job,
    /// not one per child turn, and a child session is hidden so its id
    /// would point nowhere tappable); programmatic turns that set
    /// `suppressGeneralCompletionNotification` (Shortcuts intents own their
    /// notification).
    ///
    /// Scheduled fires, follow-up deliveries and progress reports pass
    /// `suppressCompletionNotice: true` to `submitProgrammaticPrompt`, which
    /// carries the silence per prompt (VM flag on `.sent`, recorded id on
    /// `.queued`) — setting the VM flag directly at those call sites would
    /// be consumed by whatever turn happens to be running instead. Gating
    /// on `sessionSource` instead would misclassify later hand-sent turns
    /// in the same session (the flag's own doc comment says why).
    private func announceTurnFinishedIfNeeded() {
        guard !userDidCancel else { return }
        guard !isSubAgentChild else { return }
        guard !suppressGeneralCompletionNotification else { return }
        guard let sid = sessionId, !sid.isEmpty else { return }
        // Background: the local notification in endBackgroundProcessing owns
        // this outlet; a toast has no visible window there anyway.
        guard UIApplication.shared.applicationState == .active else { return }
        guard Self.activeSessionId != sid else { return }
        // Same failure signal endBackgroundProcessing uses: errorMessage is
        // cleared at every turn entry point — the five starters, and the
        // post-compact drain Task, which is a turn entry of its own
        // (send()'s .needsCompact branch returns before the starter clear)
        // — so a non-nil value here means THIS turn failed (provider
        // timeouts surface as errors, so there is no separate timeout
        // wording for chat turns).
        let failed = messages.last?.error != nil || errorMessage != nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Re-check: she may have navigated back while the title loaded.
            guard Self.activeSessionId != sid else { return }
            let name = await self.turnDoneDisplayName(sessionId: sid)
            MinisToast.show(
                String(format: AppLocalized(failed ? "「%@」失败了" : "「%@」完成了"), name),
                duration: 2.4,
                systemImage: failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
            )
        }
    }

    /// Display name for the turn-done notice: session title, then the
    /// session persona's name, then Untitled. Never a raw id, never
    /// hardcoded English.
    private func turnDoneDisplayName(sessionId sid: String) async -> String {
        if let session = await ChatStore.shared.getSession(sid),
           let t = session.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            return t
        }
        let personaId = sessionPersonaId ?? PersonaStore.currentID()
        if let name = PersonaStore.shared.personas.first(where: { $0.id == personaId })?.name.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        return AppLocalized("Untitled")
    }

    /// [T-ios-error-banner-lost] Surface a turn failure that has no assistant
    /// bubble to attach to, in a form that SURVIVES leaving the session.
    ///
    /// The five error epilogues all ended with `self.errorMessage = displayDesc`
    /// when `messages` held no assistant row — which happens whenever a request
    /// dies before the first chunk (bad API key, refused connection, provider
    /// 4xx). `errorMessage` is a @Published on this view model, and the view
    /// model is a per-session @StateObject: switching sessions or letting the
    /// scene tear down destroys it, taking the only record of the failure with
    /// it. The user returns to a chat that looks like nothing was ever sent.
    ///
    /// Creating the assistant row here fixes both halves at once. It renders
    /// through the normal inline-error path (`ChatMessageRow` draws
    /// `inlineError` for assistant rows, and Retry hangs off the same row), and
    /// `persistErrorInfo` now writes a carrier row when none exists, so a
    /// reload restores it. This mirrors the shape the context-exhausted branch
    /// in `send()` already uses.
    ///
    /// `errorMessage` is still set as well: it is what drives the top banner for
    /// the current, still-live view, and clearing it is how the user dismisses
    /// that banner. The durable copy is the addition, not a replacement.
    private func reportTurnFailure(_ displayDesc: String) {
        errorMessage = displayDesc
        let carrier = ChatMessage(role: .assistant, content: "", blocks: [])
        carrier.error = displayDesc
        messages.append(carrier)
        Task { await self.persistErrorInfo(displayDesc) }
    }

    /// [S18] Value-identity check for a stop-flushed tail entry. AgentMessage
    /// has no id and AgentContentPart is not Equatable, so compare the parts
    /// by value: same case, same payload (toolUse input dicts are skipped —
    /// a flushed tail carries text parts only, and ids are what identify the
    /// tool parts). Used by the Case 1/2 flush Tasks to make sure the entry
    /// at the captured index is still the flushed one before stamping its
    /// db id.
    private static func flushedTailPartsMatch(_ a: [AgentContentPart], _ b: [AgentContentPart]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            switch (x, y) {
            case (.text(let t1), .text(let t2)):
                guard t1 == t2 else { return false }
            case (.toolUse(let i1, let n1, _), .toolUse(let i2, let n2, _)):
                guard i1 == i2 && n1 == n2 else { return false }
            case (.toolResult(let i1, _, _, _, _, _, _, _), .toolResult(let i2, _, _, _, _, _, _, _)):
                guard i1 == i2 else { return false }
            case (.imageData(let d1, let m1, _), .imageData(let d2, let m2, _)):
                guard d1 == d2 && m1 == m2 else { return false }
            default:
                return false
            }
        }
        return true
    }

    /// [T-stop-cleanup-before-new-turn] 新一轮开始前，把上一轮还没落地的 Stop 先清掉。
    /// Stop 的清理本来靠被停那轮自己的收尾；但点停之后马上再发/重试/继续时，
    /// 新一轮会把 userDidCancel 清掉，旧任务晚到的取消就被当成「被取代」跳过，
    /// 空占位或半截文字留在记录里。在这里先消费掉那个标志，目标还是旧那一行。
    func settlePendingStop(before site: String) {
        guard userDidCancel else { return }
        logger.info("⏹️ settlePendingStop(\(site)): previous Stop not cleaned up yet — cleaning before the new turn")
        handleUserCancelledCleanup()
    }

    /// [T-ios-stale-error-banner] 新一轮开始时，把被它取代的旧错误清掉——内存和 DB 都清。
    ///
    /// 错误挂在具体那一行上（`ChatMessage.error`，footer 无条件画），位置钉死在
    /// 记录里。重试、继续、自动换模型、排队消息接着跑之后，那一行还在原处，
    /// 成功的思考和工具块在它下面越堆越多，红条就一直横在记录中间，看着像这次的
    /// 错。旧实现只在 retry 里清尾巴那一行，别的恢复路径都不清，carrier 行还会
    /// 越积越多。
    ///
    /// 扫全表而不是只看最后一行：一次会话可能攒下好几条 carrier，全都已经过时。
    /// 只删「本来就是空壳」的 carrier（没块、没正文、没 usage），有内容的行只去
    /// 掉错误、保留内容。`keep` 是重试/继续马上要往里写的那一行，绝不动它。
    func clearSupersededErrors(reason: String, keeping keep: ChatMessage? = nil) {
        // 先记身份再清：只有「真的挂过错误」的行才是删除候选。普通的空 assistant
        // 行（streaming 占位、排队占位）删了会把正在用的行从记录里拔掉。
        var erroredRows: [ObjectIdentifier: Bool] = [:]
        for msg in messages where msg.error != nil {
            erroredRows[ObjectIdentifier(msg)] = true
            msg.error = nil
            msg.streamInterruptCount = 0
        }
        let clearedCount = erroredRows.count
        var removedCarriers = 0
        messages.removeAll { msg in
            guard erroredRows[ObjectIdentifier(msg)] == true else { return false }
            guard msg !== keep else { return false }
            let isEmptyCarrier = msg.role == .assistant
                && msg.blocks.isEmpty
                && msg.content.isEmpty
                && msg.usage == nil
            if isEmptyCarrier { removedCarriers += 1 }
            return isEmptyCarrier
        }
        errorMessage = nil
        guard clearedCount > 0 || removedCarriers > 0 else { return }
        logger.info("[StaleError] \(reason): cleared \(clearedCount) row error(s), removed \(removedCarriers) empty carrier row(s)")
        // 落盘那份也要清，不然下次加载会把刚扫掉的红条又变回来。
        // [T-ios-stale-error-banner] 一次清整个会话，不是只清最后一条：更早的
        // carrier 行也要清，否则重载后它们带着旧 error_info 复活。
        // 还没 sessionId 的草稿只存在内存里，没有库可清。
        if let sid = sessionId {
            Task { await ChatStore.shared.clearAllErrorInfo(sessionId: sid) }
        }
    }

    /// [T-double-stop-empty-bubble] 被取代的那一轮不要动新一轮的行。
    /// 用户没按 Stop、但 Task 已经被取消 = 这一轮是被新一轮顶掉的：
    /// Stop 的交接（或新一轮自己的开头）已经把清理跑过了，这里再跑一次就会把
    /// 新一轮正用的空占位行删掉。误判时用 userDidCancel 还会把后面那次 Stop
    /// 的标志消费在错误的行上。上游同款处理。
    private func finishStoppedTurn() {
        if !userDidCancel && Task.isCancelled {
            logger.info("⏹️ finishStoppedTurn: superseded turn ended after Stop — cleanup already done, live rows left alone")
            return
        }
        handleUserCancelledCleanup()
    }

    private func handleUserCancelledCleanup() {
        let blockCount = (messages.last?.role == .assistant) ? messages.last!.blocks.count : -1
        let hasContent = (messages.last?.role == .assistant) ? messages.last!.blocks.contains(where: { !$0.content.isEmpty }) : false
        let lastRole = messages.last.map { $0.role == .assistant ? "assistant" : "user" } ?? "nil"
        let historyLastRole = agentHistory.last?.role.rawValue ?? "nil"
        logger.info("⏹️ handleUserCancelledCleanup userDidCancel=\(self.userDidCancel) lastRole=\(lastRole) blocks=\(blockCount) hasContent=\(hasContent) canResume=\(self.canResume) historyLast=\(historyLastRole)")
        dumpCandidateState("cleanup-ENTER")
        if userDidCancel {
            userDidCancel = false
            // [T-ios-retry-tool-blocks-invisible] The candidate (streaming)
            // assistant message is NOT necessarily messages.last. If the user
            // types + sends while tools are running, enqueuePrompt() appends a
            // queued `.user` ChatMessage AFTER the candidate, so `messages.last`
            // is that user row. The old `guard messages.last == .assistant`
            // then bailed out entirely — the candidate's streamed text + tool
            // blocks were never committed to agentHistory and committedBlockCount
            // never advanced, so on Stop the just-generated answer vanished from
            // the list (it only survived in the preview bar, which flatMaps
            // vm.messages live). Resolve the candidate by the last *assistant*
            // row and operate on its index, mirroring the collection view's
            // `subscribeToLastMessage` (which already uses last(where: assistant)).
            guard let candidateIdx = messages.lastIndex(where: { $0.role == .assistant }) else { return }
            let last = messages[candidateIdx]

            // [stuck-awaiting-flag] The turn is over — the waiting state must
            // not survive on the kept candidate. Same assignment the runAgentLoop
            // tail uses. Harmless when the candidate is removed below (Case 0 /
            // branchC): clearing a flag on a discarded object changes nothing.
            last.isAwaitingModelResponse = false

            // Case 1: Cancel during tool execution — the tool loop already committed
            // blocks and appended tool_result to agentHistory.
            let lastHistoryIsToolResult = agentHistory.last?.role == .user
                && agentHistory.last?.parts.contains(where: { if case .toolResult = $0 { return true }; return false }) == true
            logger.info("⏹️[StopDiag] branch-decision lastHistoryIsToolResult=\(lastHistoryIsToolResult) → \(lastHistoryIsToolResult ? "Case 1 (tool cancel)" : "Case 2 (text/param cancel)")")
            if lastHistoryIsToolResult {
                for block in last.blocks {
                    if let status = block.toolStatus {
                        switch status {
                        case .streaming, .running:
                            block.toolStatus = .cancelled
                        default: break
                        }
                    }
                }

                // [T-ios-stop-candidate-message-lost] Merged rendering accumulates
                // every agentHistory iteration into ONE UI message (messages[msgIdx]).
                // After a tool_result lands, the NEXT iteration can stream fresh text
                // blocks into this same message before the user taps Stop — those
                // blocks live past `committedBlockCount` and have NOT been committed
                // to agentHistory yet (the iteration's commit at the end of the loop
                // never ran). Without this flush, Case 1 returned immediately and that
                // post-tool text was dropped from history; since `committedBlockCount`
                // stayed behind it, a later resume/persist would also trim it from the
                // UI — i.e. the just-generated answer vanished on Stop. Commit the
                // uncommitted tail (text only — the cancelled tool blocks above are not
                // re-issued) so it's both kept on screen and written to history.
                let toolCancelStart = min(committedBlockCount, last.blocks.count)
                logger.info("⏹️[StopDiag] Case1 flush-scan range=[\(toolCancelStart)..<\(last.blocks.count)] (committed=\(self.committedBlockCount))")
                if toolCancelStart < last.blocks.count {
                    var tailTextParts: [AgentContentPart] = []
                    for i in toolCancelStart..<last.blocks.count {
                        let block = last.blocks[i]
                        if case .text = block.kind, !block.content.isEmpty {
                            tailTextParts.append(.text(block.content))
                            logger.info("⏹️[StopDiag]   Case1 flush-include block[\(i)] len=\(block.content.count)")
                        } else {
                            logger.info("⏹️[StopDiag]   Case1 flush-skip block[\(i)] (not non-empty text)")
                        }
                    }
                    if !tailTextParts.isEmpty {
                        tailTextParts.append(.text("<system-reminder>The user stopped this response. Content may be incomplete.</system-reminder>"))
                        let assistantMsg = AgentMessage(role: .assistant, parts: tailTextParts)
                        let asstIdx = agentHistory.count
                        agentHistory.append(assistantMsg)
                        // [S18] The persist runs one main-actor turn later. In
                        // that window the user may have deleted the candidate
                        // bubble (deleteSingleMessage removes the tail from
                        // agentHistory too) — persisting anyway would land a DB
                        // row with no UI twin that loadSession resurrects on the
                        // next load. Check the deletion first: the candidate
                        // bubble must still be on screen. And stamp the db id
                        // only if the entry at asstIdx is still this flushed
                        // tail (an earlier delete can shift entries, so the
                        // bounds check alone could stamp the wrong row).
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            guard self.messages.contains(where: { $0 === last }) else { return }
                            if let pid = await self.persistAgentMessage(assistantMsg),
                               asstIdx < self.agentHistory.count,
                               self.agentHistory[asstIdx].role == .assistant,
                               self.agentHistory[asstIdx].dbMessageId == nil,
                               Self.flushedTailPartsMatch(self.agentHistory[asstIdx].parts, assistantMsg.parts) {
                                self.agentHistory[asstIdx].dbMessageId = pid
                            }
                            // [S22] The partial reply above was kept — say so on
                            // screen. The disclosure only appears if the bubble
                            // is STILL on screen after the persist landed: a
                            // delete in the window means the partial was
                            // discarded, not kept, so nothing is claimed.
                            // UI-only (appendSystemInfo never touches
                            // agentHistory or the DB), and it lands after the
                            // kept content, in reading order.
                            if self.messages.contains(where: { $0 === last }) {
                                self.appendSystemInfo(AppLocalized("提醒：上面这段没写完的内容已经保留在对话里，下一次发言时模型会看到它。"), icon: "pause.circle")
                            }
                        }
                        // Advance committed counts so the kept blocks survive a later
                        // resume's `removeSubrange(committedBlockCount...)` trim.
                        self.prevCommittedBlockCount = self.committedBlockCount
                        self.committedBlockCount = last.blocks.count
                        logger.info("⏹️ Case 1: flushed \(tailTextParts.count) post-tool text part(s) to agentHistory before stopping")
                    }
                }

                canResume = true
                logger.info("⏹️ Case 1 (tool cancel): preserved \(last.blocks.count) blocks, canResume=true")
                dumpCandidateState("cleanup-EXIT-case1")
                return
            }

            // Case 0 (T-stop-clear-thinking-and-partial-ios): Stop fired in
            // the pre-first-chunk thinking gap — the candidate has no real
            // content, no committed prior iteration, and history does not
            // end with a tool_result (would mean Case 1 owns it). The
            // placeholder ChatMessage runAgentLoop pushed would otherwise
            // render as a bare "Minis" header bubble with the typing
            // indicator hosted on it. Drop the placeholder so the UI snaps
            // back to idle. Boundary against #566/#569 8bb0bf83: a candidate
            // with any non-empty text block or any tool_use block is kept
            // (drops through to Case 2 below); only a thinking-only / 0-block
            // placeholder is removed here. The placeholder is not persisted
            // by runAgentLoop entry — agentHistory is written only when an
            // iteration commits — so removing from messages alone is enough;
            // no DB rollback needed.
            let hasNonEmptyText = last.blocks.contains { block in
                if case .text = block.kind, !block.content.isEmpty { return true }
                return false
            }
            let hasAnyToolUse = last.blocks.contains { $0.toolStatus != nil }
            if !hasNonEmptyText, !hasAnyToolUse, prevCommittedBlockCount == 0 {
                logger.info("⏹️[StopDiag] Case0 REMOVING thinking-only placeholder at idx=\(candidateIdx) blocks=\(last.blocks.count) (no text, no tool_use, prevCommitted=0)")
                messages.remove(at: candidateIdx)
                dumpCandidateState("cleanup-EXIT-case0")
                return
            }

            // Case 2: Cancel during text or parameter streaming.
            // Remove incomplete tool blocks (parameters still streaming).
            last.blocks.removeAll { block in
                if case .streaming = block.toolStatus { return true }
                return false
            }

            // A SSE chunk can flip a block from .streaming to .running between
            // the user's tap and this cleanup running. Any .running block left
            // here has no tool_result yet (Case 1 already returned) — mark it
            // cancelled so the shimmer overlay stops, regardless of whether
            // we keep or drop the surrounding blocks below.
            for block in last.blocks {
                if case .running = block.toolStatus {
                    block.toolStatus = .cancelled
                }
            }

            let hasVisibleContent = last.blocks.contains(where: { !$0.content.isEmpty })

            logger.info("⏹️[StopDiag] Case2 hasVisibleContent=\(hasVisibleContent) prevCommitted=\(self.prevCommittedBlockCount) committed=\(self.committedBlockCount) blocks=\(last.blocks.count)")
            if hasVisibleContent {
                // Collect text from current iteration's blocks
                var textParts: [AgentContentPart] = []
                let safeStart = min(prevCommittedBlockCount, last.blocks.count)
                for i in safeStart..<last.blocks.count {
                    let block = last.blocks[i]
                    if case .text = block.kind, !block.content.isEmpty {
                        textParts.append(.text(block.content))
                    }
                }

                // Commit partial text to agentHistory with a truncation marker
                // so the model knows the response was interrupted.
                let histLastIsAsst = agentHistory.last?.role == .assistant
                logger.info("⏹️[StopDiag] Case2 collect textParts=\(textParts.count) safeStart=\(safeStart) histLastIsAsst=\(histLastIsAsst) → \(!textParts.isEmpty && !histLastIsAsst ? "WILL COMMIT" : "SKIP commit")")
                if !textParts.isEmpty, agentHistory.last?.role != .assistant {
                    textParts.append(.text("<system-reminder>The user stopped this response. Content may be incomplete.</system-reminder>"))
                    let assistantMsg = AgentMessage(role: .assistant, parts: textParts)
                    let asstIdx = agentHistory.count
                    agentHistory.append(assistantMsg)
                    // [S18] Same guard as Case 1: the persist runs one
                    // main-actor turn later, and a delete in that window must
                    // win — a flushed tail whose bubble is gone must not be
                    // re-persisted, and the db id must only stamp the entry
                    // that is still this flushed tail.
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        guard self.messages.contains(where: { $0 === last }) else { return }
                        if let pid = await self.persistAgentMessage(assistantMsg),
                           asstIdx < self.agentHistory.count,
                           self.agentHistory[asstIdx].role == .assistant,
                           self.agentHistory[asstIdx].dbMessageId == nil,
                           Self.flushedTailPartsMatch(self.agentHistory[asstIdx].parts, assistantMsg.parts) {
                            self.agentHistory[asstIdx].dbMessageId = pid
                        }
                        // [S22] Same disclosure as the Case 1 flush above — the
                        // partial text was kept in agentHistory, so the user is
                        // told the model will see it next turn. Only when the
                        // bubble survived the persist window.
                        if self.messages.contains(where: { $0 === last }) {
                            self.appendSystemInfo(AppLocalized("提醒：上面这段没写完的内容已经保留在对话里，下一次发言时模型会看到它。"), icon: "pause.circle")
                        }
                    }
                    logger.info("⏹️ Case 2: committed partial text (\(textParts.count) parts) with truncation marker to agentHistory")
                }

                // Update committed counts to preserve current blocks
                self.prevCommittedBlockCount = self.committedBlockCount
                self.committedBlockCount = last.blocks.count

                canResume = true
                logger.info("⏹️ Case 2 (text cancel): preserved \(last.blocks.count) blocks, canResume=true")
            } else if prevCommittedBlockCount > 0 {
                // No visible content in current iteration but prior iterations exist.
                logger.info("⏹️[StopDiag] Case2-branchB no-visible-content, prevCommitted=\(self.prevCommittedBlockCount)>0 → trim blocks[\(self.prevCommittedBlockCount)...], drop trailing asst history if present")
                if prevCommittedBlockCount < last.blocks.count {
                    last.blocks.removeSubrange(prevCommittedBlockCount...)
                }
                committedBlockCount = prevCommittedBlockCount
                if agentHistory.last?.role == .assistant {
                    agentHistory.removeLast()
                }
                canResume = true
                logger.info("⏹️ No visible content but prior iterations exist — canResume=true")
            } else {
                logger.warning("⏹️[StopDiag] Case2-branchC REMOVING empty candidate message at idx=\(candidateIdx) (no visible content, prevCommitted=0)")
                // Remove the candidate by index — NOT removeLast() — because a
                // queued `.user` message may sit after it (enqueued mid-tool).
                messages.remove(at: candidateIdx)
                if agentHistory.last?.role == .assistant {
                    agentHistory.removeLast()
                }
                logger.info("⏹️ Removed empty assistant message")
            }
            dumpCandidateState("cleanup-EXIT")
        } else {
            // Non-user cancellation (e.g. concurrency gate) — just remove empty message
            if let last = messages.last, last.role == .assistant,
               !last.blocks.contains(where: { !$0.content.isEmpty }) {
                messages.removeLast()
            }
        }
    }

    // MARK: - Session Persistence

    /// Load an existing session's messages from the database and rebuild UI + agent history.
    ///
    /// The DB stores one RawMessage per API turn: user, assistant, user(tool-results), assistant, ...
    /// Reload messages from DB after a restore brings new data.
    /// Only reloads if there are new messages (avoids disrupting active sessions).
    /// Tracks the highest DB sortOrder seen after each load, so reload
    /// only triggers when genuinely new messages arrive.
    var lastKnownDbSortOrder: Int = 0
    /// Tracks the DB message count so we can detect deletions made outside this VM (e.g. by a restore).
    var lastKnownDbCount: Int = 0
    /// Hash of the (id, sort_order) pairs from the last DB load. Catches a
    /// silent reorder by another sync path (HEAL on LWW skip) where neither
    /// the count nor the max sort_order changed.
    var lastKnownDbOrderHash: Int = 0
    /// Number of assistant turns in `agentHistory` at the moment we LAST marked
    /// this session unread. `endBackgroundProcessing()` is called from ~15 sites
    /// (normal completions, kernel-failure early-returns, cancel cleanup, the
    /// bgTask-expiration handler, …), and it used to
    /// push `.unread` unconditionally on every one of them. That made a late or
    /// duplicate call — e.g. a background keep-alive bgTask expiring after the
    /// user already read and left the session — re-add the red dot with NO new
    /// content. We now only re-badge when the assistant-turn count has actually
    /// grown since the last badge, i.e. this run genuinely produced a new
    /// completion. [T-ios-unread-dot-reappears]
    var lastBadgedAssistantTurnCount: Int = -1
    // MARK: - Agent Loop

    /// Clear ONLY the uncommitted streaming tail of an assistant message after a
    /// mid-stream failure, preserving every block already committed+persisted in
    /// an earlier round of the same loop. [T-ios-stream-retry-text-disappear]
    ///
    /// Blocks at index `[0, committedBlockCount)` are the committed prefix (text
    /// and terminal tool results from prior rounds, already in the DB) and are
    /// kept verbatim. From `committedBlockCount` onward we drop the in-flight
    /// failed stream: text blocks (partial output that the retry will re-stream)
    /// and tool blocks stuck in `.streaming` / `.running` (which would otherwise
    /// stay orphaned in the UI, never reaching a terminal state). A completed
    /// tool block in the tail (rare) is left alone so its result still shows.
    @MainActor
    static func clearUncommittedStreamTail(_ message: ChatMessage, committedBlockCount: Int) {
        let lowerBound = max(0, min(committedBlockCount, message.blocks.count))
        guard lowerBound < message.blocks.count else { return }
        var kept = Array(message.blocks[0..<lowerBound])
        for block in message.blocks[lowerBound...] {
            if block.kind == .text { continue }
            // [T-dup-thinking-block] Drop uncommitted thinking blocks — not persisted, retry stream will regenerate them.
            if block.kind == .thinking { continue }
            if case .streaming = block.toolStatus { continue }
            if case .running = block.toolStatus { continue }
            kept.append(block)
        }
        message.blocks = kept
    }

    /// [B09-N06 2026-10-22] Did the user explicitly ask to be spoken to in this
    /// turn? Used to auto-enable the per-session AI-voice switch when the model
    /// calls send_voice — the switch otherwise defaults off and only flips on
    /// for voice INPUT, so "念给我听" by typing dead-ended on a settings errand.
    /// Deliberately strict: only direct requests, never a passing mention.
    nonisolated static func userAskedForVoice(_ text: String) -> Bool {
        let t = text.lowercased()
        let direct = [
            "发语音", "发条语音", "语音说", "用语音", "念给我", "读出来", "朗读",
            "说给我听", "亲口", "voice note", "say it out loud", "read it aloud",
            "read aloud", "speak it", "in your voice",
        ]
        return direct.contains { t.contains($0) }
    }

    /// [tts-paper 2026-10-02] agentHistory 里最后一条 user 消息的纯文本
    ///（纸条触发判定用）。没有 user 消息时返回空串——触发判定直接不命中。
    static func lastUserText(in history: [AgentMessage]) -> String {
        for msg in history.reversed() where msg.role == .user {
            let t = msg.parts.compactMap { part -> String? in
                if case .text(let s) = part { return s }
                return nil
            }.joined(separator: "\n")
            if !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return t }
        }
        return ""
    }

    private func runAgentLoop(resumingAt existingMsgIdx: Int? = nil, committedBlocks: Int? = nil) async throws {
        // REPRO-DIAG(2026-05-16): bump global round counter and emit a clear
        // BEGIN/END marker so the user can grep `ROUND \d+` to slice the log
        // by attempt. A "round" = one runAgentLoop invocation, which is
        // triggered by a new user message send or a retry.
        let _diagRound = Self.bumpDiagRound()
        AppLogger(category: "RoundMarker").warning("══════════════ ROUND BEGIN \(_diagRound) ══════════════ vm=\(self.vmInstanceId) session=\(self.sessionId ?? "nil") history=\(self.agentHistory.count) resuming=\(existingMsgIdx != nil)")
        defer { AppLogger(category: "RoundMarker").warning("══════════════ ROUND END \(_diagRound) ════════════════ vm=\(self.vmInstanceId) session=\(self.sessionId ?? "nil") history=\(self.agentHistory.count) estimated ~\(self.estimateContextTokens()) tokens") }
        logger.info("🔄SESSION [vm=\(self.vmInstanceId)] runAgentLoop START session=\(self.sessionId ?? "nil") history=\(self.agentHistory.count) resuming=\(existingMsgIdx != nil)")
        defer { logger.info("🔄SESSION [vm=\(self.vmInstanceId)] runAgentLoop END session=\(self.sessionId ?? "nil") history=\(self.agentHistory.count) estimated ~\(self.estimateContextTokens()) tokens") }
        // [S21] Drop the provider stash when the loop exits, so a later
        // cancel() cannot abort a stream belonging to a finished turn.
        defer { activeChatProvider = nil }

        let loopSetupStart = CFAbsoluteTimeGetCurrent()

        // [T-retry-log-sheet] 新的一轮开一份空记录；resume 接着上一轮那份。
        // 运行结束（完成、失败、被停）就丢，黄标跟着一起消失。
        let retryKey = retryLogKey
        if existingMsgIdx == nil { RetryLogStore.shared.beginRun(key: retryKey) }
        defer {
            RetryLogStore.shared.endRun(key: retryKey)
            // 草稿跑着跑着拿到 sessionId 时会记到新键下，那份也要一起丢。
            if retryLogKey != retryKey { RetryLogStore.shared.endRun(key: retryLogKey) }
        }

        // [T-ios-stale-error-banner] 每一轮都在这里汇合：send、retry、resume、
        // 排队消息、报错后自动换模型重进。这里扫掉被本轮取代的旧错误，才盖得住
        // 入口清扫覆盖不到的那条路（限流报错 → 换模型成功 → 循环继续，红条却
        // 冻在记录中间）。放在循环最上面是安全的：本轮自己的错误由下面的收尾挂。
        // 用对象身份重新定位要写的那一行：清扫删掉空 carrier 会让下标移位，
        // 拿旧下标继续写会写进别的行。
        var resumeIdx = existingMsgIdx
        if let idx = existingMsgIdx, messages.indices.contains(idx) {
            let keep = messages[idx]
            clearSupersededErrors(reason: "agent-loop-start", keeping: keep)
            resumeIdx = messages.firstIndex(where: { $0 === keep })
        } else {
            clearSupersededErrors(reason: "agent-loop-start")
        }

        // [T-ios-empty-after-toolresult-reminder] Fresh turn → allow one reminder retry.
        didInjectEmptyToolReminderThisRun = false
        // [P-09] 新的一轮，翻抽屉配额重置。
        stickerFlipsThisRun = 0

        // [10-20 醒醒] 新一轮开始，时间感知重新算。放在这里而不是 build 里，
        // 是因为 build 每次 fallback 都会再走一遍。
        cachedTimeAwarenessFragment = nil
        cachedRevision = -1

        // Resolve provider from ProviderConfigStore
        guard let entry = resolveCurrentEntry() else {
            let errMsg = ChatMessage(role: .assistant, content: "", blocks: [])
            errMsg.error = AppLocalized("No model configured. Add a provider in Settings.")
            messages.append(errMsg)
            return
        }
        var provider = await makeAgentProvider(for: entry)

        // [S2-2][evolution] run scope — beginRun returns "" (all later
        // record calls no-op) unless recording is enabled.
        let evoRunId = EvolutionRecorder.beginRun(sessionId: self.sessionId, source: "chat")
        defer {
            EvolutionRecorder.endRun(
                runId: evoRunId,
                cancelled: Task.isCancelled || self.userDidCancel,
                tokensEst: self.estimateContextTokens()
            )
        }

        // [Kelivo Alignment] 注入人设级别的采样与推理参数覆盖 (Temperature & Top P)
        // ［persona］人设未知时不套任何人设的采样覆盖，绝不拿全局当前人设的顶替。
        if let activePersonaId = self.sessionPersonaId,
           let activePersona = PersonaStore.shared.personas.first(where: { $0.id == activePersonaId }) {
            var smp = provider.sampling ?? SamplingConfig()
            if let t = activePersona.temperature { smp.temperature = t }
            if let tp = activePersona.topP { smp.topP = tp }
            provider.sampling = smp.isEmpty ? nil : smp
        }

        // Set extended cache TTL globally for Anthropic request patching
        RequestBodyPatcher.setExtendedCacheTTL(self.enhancedCacheEnabled)

        // Restore persisted thought signatures for Gemini session resume
        if let geminiProvider = provider as? GeminiAgentProvider, !pendingThoughtSignatures.isEmpty {
            geminiProvider.restoreToolCallMetadata(pendingThoughtSignatures)
            pendingThoughtSignatures = [:]
        }

        var activeGroupId: String?  // non-nil when using a group (enables fallback)
        var activeEntryId: String? = entry.id

        // Check if this entry came from a group binding
        if let sid = sessionId,
           let binding = ProviderConfigStore.shared.binding(for: sid),
           case .group(let gid, _) = binding.primarySource {
            activeGroupId = gid
        }

        // When resolved via cachedSessionModelId (no binding at all — e.g. a
        // restored session whose binding row didn't travel), the entry may
        // still belong to the default group. Enable fallback by discovering
        // the group. Deliberately NOT applied when a .directEntry binding
        // exists: that is an explicit user pin, and enabling group fallback
        // would both switch models behind the user's back and overwrite the
        // pin with a group binding on fallback success.
        if activeGroupId == nil,
           sessionId.flatMap({ ProviderConfigStore.shared.binding(for: $0) }) == nil {
            let store = ProviderConfigStore.shared
            if let gid = store.defaultPrimaryGroupId,
               let group = store.group(for: gid),
               group.memberEntryIds.contains(entry.id) {
                activeGroupId = gid
            }
        }
        let tools = makeAgentTools()

        let activeModel = ProviderConfigStore.shared.entry(for: entry.id)?.model ?? selectedModel
        // [T-memory-enabled-new-session-bug DIAG] vm.memoryEnabled is the
        // value the injection actually keys off. Trace it against the
        // session so a repro shows whether loadSession seeded it from the
        // global default.
        AppLogger(category: "MemDiag").info("[MemDiag] inject-decision sid=\(self.sessionId?.prefix(8) ?? "nil") vm.memoryEnabled=\(self.memoryEnabled)")
        // [P1-7] Single builder — the old hand-written recipe drifted from
        // the fallback paths (which dropped skills/MCP/TTS/memory).
        var userSystemPrompt = buildTurnSystemPrompt(base: baseSystemPrompt, model: activeModel)

        // [batch4 / W2C-01] Refresh the fixed-overhead count that
        // estimateContextTokens adds on top of the history: system prompt +
        // tool schemas ride on every request and were never counted before.
        // [F5] Same recipe as send()'s pre-check, via fixedTokenOverhead.
        lastRequestFixedTokens = fixedTokenOverhead(systemPrompt: userSystemPrompt, tools: tools)
        lastFixedTokensModelId = activeModel.id

        let promptBuildMs = (CFAbsoluteTimeGetCurrent() - loopSetupStart) * 1000
        logger.info("⏱️ [runAgentLoop] prompt build elapsed=\(String(format: "%.1f", promptBuildMs))ms history=\(self.agentHistory.count)")
        await Task.yield()

        // When resuming after error, reuse the existing assistant message; otherwise create new
        var msgIdx: Int
        if let resumeIdx {
            msgIdx = resumeIdx
            let okBounds = resumeIdx >= 0 && resumeIdx < messages.count
            let role = okBounds ? (messages[resumeIdx].role == .assistant ? "assistant" : "user") : "OOB"
            let blocks = okBounds ? messages[resumeIdx].blocks.count : -1
            AppLogger(category: "RetryDiag").info("[RetryDiag] runAgentLoop RESUME existingMsgIdx=\(resumeIdx) role=\(role) blocks=\(blocks) committedBlocks=\(committedBlocks ?? -1) messagesCount=\(self.messages.count)")
        } else {
            messages.append(ChatMessage(role: .assistant, content: "", blocks: []))
            msgIdx = messages.count - 1
        }
        // Capture the assistant message's stable id so we can re-find it
        // when the `messages` array gets mutated mid-stream (user delete,
        // reloadMessagesFromDB rebuild, compactBefore removeAll, etc.). On
        // any retry / fallback catch path we resync `msgIdx` via this id
        // before touching `messages[msgIdx]`; if the message is gone we
        // bail out cleanly instead of crashing with Index out of range.
        var runMsgId: UUID = msgIdx < messages.count ? messages[msgIdx].id : UUID()
        // [redo-948 #7] 记下本轮那条 assistant 行：草稿 flush 只认它，不再靠
        // 「最后一条没挂错的 assistant」猜——那条可能是上一轮。
        currentRunAssistantId = runMsgId
        // [stuck-awaiting-flag] A throw anywhere below skips the clearing tail
        // (messages[msgIdx].isAwaitingModelResponse = false), leaving the dead
        // message's typing indicator on forever. Clear on every exit, using the
        // same assignment the tail uses; msgIdx is read at exit time, so the
        // in-loop-compact / queued-prompt retargets are honoured. Harmless on
        // the normal path — the tail already cleared it.
        defer {
            if msgIdx >= 0, msgIdx < messages.count {
                messages[msgIdx].isAwaitingModelResponse = false
            }
        }
        /// Track how many blocks were already committed to agentHistory
        /// so subsequent iterations only add new blocks.
        var committedBlockCount = committedBlocks ?? 0
        self.committedBlockCount = committedBlockCount
        var turnUsage = TokenUsage()

        // Log context baseline for offload diagnostics
        let estimatedTokens = estimateContextTokens()
        logger.info("📐 Context baseline: agentHistory=\(self.agentHistory.count) msgs, estimated ~\(estimatedTokens) tokens, turnUsage.latestContextTokens=\(turnUsage.latestContextTokens) (model window: \(ProviderConfigStore.shared.entry(for: entry.id)?.model.contextWindowTokens ?? 0))")

        // Safety: scan the entire agentHistory for assistant messages with tool_use
        // that lack corresponding tool_result messages. This can happen when:
        // - User cancelled mid-tool-execution and cleanup missed an entry
        // - Session was restored from persistence with incomplete state
        // - A race condition between cancel cleanup and retry left orphaned tool_uses
        //
        // IMPORTANT: skip injection when the assistant message was stream-interrupted.
        // A mid-stream network drop leaves tool_use blocks with empty/partial inputs
        // (partialJson never completed). Injecting a tool_result for such a tool_use
        // causes API 400 "unexpected tool_use_id" or "invalid input" errors.
        // Instead, the interrupted assistant message is dropped so the model retries
        // cleanly from the previous user/tool_result turn.
        //
        // First handle the last message specially (may need to be dropped entirely if interrupted).
        // [T-ios-retry-db-drift 09-27] If this interrupted entry was already
        // persisted (the deferred persist stamps dbMessageId before the batch
        // flush), its DB row must go with the entry or the 1:1 invariant the
        // truncation paths rely on breaks and a later reload drops real rows.
        if let lastAssistant = agentHistory.last, lastAssistant.role == .assistant, lastAssistant.isInterrupted {
            if let droppedId = lastAssistant.dbMessageId, let sid = sessionId {
                Task { await ChatStore.shared.deleteMessagesByIds(sessionId: sid, ids: [droppedId]) }
            }
            agentHistory.removeLast()
            logger.warning("Dropped interrupted assistant message with partial tool_use(s) — will retry from previous turn")
        }

        // [T-ios-retry-orphan-toolresult] Snapshot the pairing as runAgentLoop
        // sees it on entry — BEFORE the orphan-removal below mutates anything.
        // If this shows ORPHANS, the entry came in already-broken (the cut /
        // a prior cancel / merged-render reorder stranded a tool_result); the
        // removal pass is only papering over it. Compare against subcut-AFTER.
        dumpHistoryPairing("runAgentLoop-entry (pre-orphan-scan)")
        await Task.yield()

        // Now scan ALL messages for orphaned tool_uses and orphaned tool_results.
        // Build sets of all tool_use IDs and tool_result IDs.
        var allToolUseIds = Set<String>()
        var allToolResultIds = Set<String>()
        for msg in agentHistory {
            for part in msg.parts {
                if case .toolUse(let id, _, _) = part {
                    allToolUseIds.insert(id)
                }
                if case .toolResult(let id, _, _, _, _, _, _, _) = part {
                    allToolResultIds.insert(id)
                }
            }
        }

        // 1. Remove orphaned tool_results (tool_result without matching tool_use).
        //    These cause API 400: "unexpected tool_use_id found in tool_result blocks".
        var removedOrphanedResults = 0
        var orphanedDbIds: [String] = []
        for i in (0..<agentHistory.count).reversed() {
            let msg = agentHistory[i]
            guard msg.role == .user else { continue }
            let beforeCount = msg.parts.count
            let cleanedParts = msg.parts.filter { part in
                if case .toolResult(let id, _, _, _, _, _, _, _) = part {
                    if !allToolUseIds.contains(id) {
                        logger.warning("Removing orphaned tool_result id=\(id) at history[\(i)]")
                        removedOrphanedResults += 1
                        return false
                    }
                }
                return true
            }
            if cleanedParts.count < beforeCount {
                if cleanedParts.isEmpty {
                    // All parts were orphaned tool_results — remove entire message.
                    // [T-ios-retry-db-drift 09-27] Drop the DB row too if it was
                    // persisted, keeping agentHistory:DB 1:1 for truncation paths.
                    if let orphanId = msg.dbMessageId { orphanedDbIds.append(orphanId) }
                    agentHistory.remove(at: i)
                } else {
                    // [T-ios-retry-db-drift 09-27] Preserve dbMessageId — the old
                    // rebuild dropped it, silently unlinking the entry from its
                    // DB row and breaking the id anchor for later truncations.
                    agentHistory[i] = AgentMessage(role: .user, parts: cleanedParts,
                                                   dbMessageId: msg.dbMessageId,
                                                   sentAt: msg.sentAt)
                }
            }
        }
        if !orphanedDbIds.isEmpty, let sid = sessionId {
            Task { await ChatStore.shared.deleteMessagesByIds(sessionId: sid, ids: orphanedDbIds) }
        }
        if removedOrphanedResults > 0 {
            logger.warning("Removed \(removedOrphanedResults) orphaned tool_result(s) without matching tool_use")
        }

        // 2. Inject placeholder tool_results for orphaned tool_uses (tool_use without matching tool_result).
        // Rebuild allToolResultIds after removals above.
        allToolResultIds.removeAll()
        for msg in agentHistory {
            for part in msg.parts {
                if case .toolResult(let id, _, _, _, _, _, _, _) = part {
                    allToolResultIds.insert(id)
                }
            }
        }

        var insertions: [(index: Int, message: AgentMessage)] = []
        for (i, msg) in agentHistory.enumerated() {
            guard msg.role == .assistant else { continue }
            let orphanedToolUses = msg.parts.compactMap { part -> (String, String)? in
                if case .toolUse(let id, let name, _) = part, !allToolResultIds.contains(id) {
                    return (id, name)
                }
                return nil
            }
            guard !orphanedToolUses.isEmpty else { continue }

            let insertIdx = i + 1
            let placeholderParts = orphanedToolUses.map { (id, name) in
                AgentContentPart.toolResult(
                    id: id, name: name,
                    content: "Tool execution was interrupted before a result was returned. Treat this tool call as unfinished and retry or proceed without its result.",
                    isError: true
                )
            }
            let placeholderMsg = AgentMessage(role: .user, parts: placeholderParts)
            insertions.append((index: insertIdx, message: placeholderMsg))
            logger.warning("Found \(orphanedToolUses.count) orphaned tool_use(s) in assistant message at index \(i)")
        }
        for insertion in insertions.reversed() {
            agentHistory.insert(insertion.message, at: insertion.index)
        }
        if !insertions.isEmpty {
            logger.warning("Injected placeholder tool results for \(insertions.count) assistant message(s) with orphaned tool_use(s)")
        }

        let orphanScanMs = (CFAbsoluteTimeGetCurrent() - loopSetupStart) * 1000
        logger.info("⏱️ [runAgentLoop] setup complete elapsed=\(String(format: "%.1f", orphanScanMs))ms (prompt+orphanScan)")
        await Task.yield()

        // Counted instead of `while true` so we have a hard backstop against
        // runaway tool loops that slip past ToolLoopDetector. The post-loop
        // tail uses `hitTurnLimit` (not `turnCount >= maxAgentTurns`) to
        // distinguish "exhausted the ceiling" from any internal `break`:
        // the defer below increments turnCount on *every* iteration end,
        // including breaks, so a value-based check would false-positive
        // when the happy-path break fires on the last allowed iteration.
        // hitTurnLimit stays true only when the while-condition itself
        // becomes false, never set false by any break path.
        var turnCount = 0
        var hitTurnLimit = true
        // [voice-bubble-tool 2026-10-02] 新一轮开始：清掉上一轮的气泡记账。
        pendingVoiceBubbles = []
        // [T-chat-auto-compact-inloop] Count in-loop auto-compactions so a loop
        // that keeps hitting the threshold can't compact forever; when the cap
        // is reached and we're still near capacity, the loop stops as exhausted.
        var compactionsThisLoop = 0
        loopLabel: while turnCount < Self.maxAgentTurns {
            defer { turnCount += 1 }
            // [LoopHeartbeat] (#181) One line per loop iteration. If the loop
            // wedges on an await, the last heartbeat pins which iteration it
            // died in, even when every other diagnostic is missing.
            logger.info("[LoopHeartbeat] turnCount=\(turnCount) session=\(self.sessionId ?? "nil") time=\(Self.diagTimestamp(Date()))")
            try Task.checkCancellation()
            if let sid = self.sessionId {
                SessionActivityTracker.shared.updateLoopIteration(sid, iteration: turnCount + 1)
            }

            // [T-sub-agents-steer] A course correction queued by the parent's
            // `subagent_task action=steer` joins THIS turn as in-loop context:
            // appended right after the tool_result tail it folds into the
            // current turn, so the running task changes course instead of the
            // rest of the plan being abandoned for a standalone new turn
            // (the #579 distinction — a queued USER prompt becomes its own
            // turn, a STEER reshapes the one already running). Anything still
            // pending when the run ends is reported back through
            // `missed_steer` by AgentJobRegistry.finish — never silently dropped.
            if isSubAgentChild, !pendingSteerMessages.isEmpty {
                let steers = pendingSteerMessages
                pendingSteerMessages.removeAll()
                let steerText = "[Course correction from the delegating agent]\n" + steers.joined(separator: "\n")
                // In-memory only: a steer is turn-scoped context for the run it
                // reshapes, not a chat row. Persisting it would put a user row
                // in the DB with no matching in-memory ChatMessage, and the
                // reload/truncation paths rely on that pairing. The user-facing
                // record of a steer is the parent's own tool block.
                agentHistory.append(AgentMessage(role: .user, parts: [.text(steerText)]))
                logger.info("[subagent_task] steer consumed — \(steers.count) correction(s) joined turn \(turnCount) of \(self.sessionId?.prefix(8) ?? "nil")")
            }

            // [T-agent-model-identity] Record which entry this turn is being
            // served on. Group fallback can move `activeEntryId` mid-run, so it
            // is re-read every iteration; the registry folds this live fact into
            // the job's identity when the run finishes, which is what makes the
            // completion card name the model that actually ran.
            noteEffectiveEntry(activeEntryId)

            // [T-ios-inloop-compact-freeze] Re-anchor msgIdx by stable id every
            // iteration. External mutations while the loop runs — in-loop
            // compaction's divider insert / status-row removeAll, a mid-loop
            // reloadMessagesFromDB wholesale rebuild, user delete — shift or
            // replace array members; a raw index (or a bail-out `break`) then
            // silently streams every later round into the wrong / a detached
            // ChatMessage: the UI freezes on the last rendered block while the
            // DB keeps advancing (field case 2026-07-31, sessions 35D4D2B2 /
            // 7FDC5B52: vm froze at sortOrder≈130 while DB reached 138).
            if msgIdx < 0 || msgIdx >= messages.count || messages[msgIdx].id != runMsgId {
                if let resynced = messages.firstIndex(where: { $0.id == runMsgId }) {
                    AppLogger(category: "BlocksLost").warning("[BlocksLost] LOOP-RESYNC msgIdx \(msgIdx)→\(resynced) after external messages mutation (count=\(messages.count))")
                    msgIdx = resynced
                } else if let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
                    // Array was rebuilt with fresh instances (reload) — adopt the
                    // trailing assistant message, which the rebuild reconstructed
                    // from the same rows this loop already persisted. Everything
                    // it now holds came from the DB, so it is all committed.
                    AppLogger(category: "BlocksLost").warning("[BlocksLost] LOOP-REBIND msgIdx \(msgIdx)→\(lastIdx) — streaming message instance gone, adopting trailing assistant (count=\(messages.count))")
                    msgIdx = lastIdx
                    runMsgId = messages[lastIdx].id
                    self.currentRunAssistantId = runMsgId  // [redo-948 #7] 行被重建过，flush 认的新身份
                    committedBlockCount = messages[lastIdx].blocks.count
                    self.committedBlockCount = committedBlockCount
                } else {
                    // No trailing assistant to adopt — append a fresh one so the
                    // rest of the turn stays visible instead of streaming into a
                    // detached object.
                    AppLogger(category: "BlocksLost").warning("[BlocksLost] LOOP-REAPPEND — streaming message gone and no trailing assistant (count=\(messages.count)); appending fresh assistant message")
                    messages.append(ChatMessage(role: .assistant, content: "", blocks: []))
                    msgIdx = messages.count - 1
                    runMsgId = messages[msgIdx].id
                    self.currentRunAssistantId = runMsgId  // [redo-948 #7] 追加了新行，flush 认它
                    committedBlockCount = 0
                    self.committedBlockCount = 0
                }
            }

            // Trim old images: keep only the most recent `kImageContextKeepCount`
            // images in history; older ones become text placeholders so the model
            // can re-view them via read_image. Runs before token-based offload so
            // image bytes are removed first.
            trimOldImagesFromHistory()

            // Context window management: offload old tool content if approaching limit
            let activeModelForOffload = ProviderConfigStore.shared.entry(for: activeEntryId ?? "")?.model ?? selectedModel
            offloadContextIfNeeded(model: activeModelForOffload, lastContextTokens: turnUsage.latestContextTokens)

            // [T-chat-auto-compact-inloop] In-loop context guard. checkContext-
            // BeforeSend only runs at the SEND entry point; a single turn that
            // fans out into many tool iterations can blow past the compact/
            // exhausted thresholds mid-loop, where offload alone (which only
            // moves tool payloads to files) can't recover if the bulk is the
            // model's own text. Re-evaluate the policy each iteration, AFTER
            // offload had its chance:
            //   • .needsCompact → compact in place (allowDuringProcessing) and
            //     continue; the next API call reads the freshly-compacted
            //     effectiveAgentHistory() automatically, so no resume handoff.
            //   • .exhausted (compaction couldn't get us under the ceiling) →
            //     stop the loop with a resumable, user-visible notice; the loop
            //     cannot present a modal and wait for a tap.
            // Turn-budget rule: a compaction iteration is a space-management
            // step, NOT a task iteration, so it must NOT consume a turnCount
            // slot (`continue` runs the defer, so we pre-decrement to cancel
            // it) — but the overall maxAgentTurns ceiling is NEVER reset by a
            // compaction, or a loop that keeps compacting could run forever and
            // defeat the runaway backstop.
            switch checkContextBeforeSend() {
            case .ok:
                break
            case .needsCompact:
                let compactAnchorId = messages.last(where: {
                    $0.role != .compactDivider && $0.role != .systemInfo && !$0.isCompactedHistory
                })?.id
                if compactionsThisLoop < Self.maxInLoopCompactions,
                   let anchorId = compactAnchorId {
                    compactionsThisLoop += 1
                    logger.info("[Context] In-loop near capacity — auto-compacting (\(compactionsThisLoop)/\(Self.maxInLoopCompactions)) turnCount=\(turnCount)")
                    await compactBefore(anchorId, allowDuringProcessing: true)

                    // [T-ios-inloop-compact-divider-order] GH#235. Seal the
                    // bubble this run has been writing into and continue in a
                    // FRESH one below the divider.
                    //
                    // `compactBefore` inserts the divider immediately AFTER the
                    // anchor row and greys everything up to it. In the in-loop
                    // case the anchor resolves to `messages.last(active)` —
                    // which is this run's own still-streaming assistant bubble.
                    // So without this, the loop `continue`s and keeps appending
                    // thinking / tool blocks into a bubble that now sits ABOVE
                    // the divider and is flagged `isCompactedHistory`: new
                    // output appears greyed out inside the "already compacted"
                    // region, in the wrong chronological place. That is exactly
                    // the reported symptom.
                    //
                    // Starting a new bubble (rather than moving the divider) is
                    // what matches the user's mental model: everything produced
                    // before the compaction really is pre-compaction history,
                    // and everything after it belongs below the line. It also
                    // keeps `compactBefore` untouched — the user-initiated
                    // "Compact Above" path anchors on a finished message and is
                    // already correct.
                    //
                    // The sealed bubble keeps whatever it had; if it never
                    // produced anything (compaction fired before the first
                    // block landed) it would render as an empty grey row, so
                    // drop it in that case.
                    if let sealedIdx = messages.firstIndex(where: { $0.id == runMsgId }) {
                        let sealed = messages[sealedIdx]
                        sealed.isAwaitingModelResponse = false
                        if sealed.blocks.isEmpty && sealed.content.isEmpty {
                            messages.remove(at: sealedIdx)
                            logger.info("[Context] In-loop compact: dropped empty sealed bubble at \(sealedIdx)")
                        }
                    }
                    let fresh = ChatMessage(role: .assistant, content: "", blocks: [])
                    fresh.isAwaitingModelResponse = true
                    messages.append(fresh)
                    msgIdx = messages.count - 1
                    runMsgId = fresh.id
                    self.currentRunAssistantId = runMsgId  // [redo-948 #7] 密封后新行，flush 认它
                    // Blocks already committed belong to the sealed bubble; the
                    // fresh one starts from zero or the next round would skip
                    // its first N blocks when syncing to agentHistory.
                    committedBlockCount = 0
                    self.committedBlockCount = 0
                    logger.info("[Context] In-loop compact: continuing in fresh bubble idx=\(msgIdx) id=\(runMsgId.uuidString.prefix(8)) below the divider")

                    turnCount -= 1   // cancel this iteration's defer increment
                    continue
                }
                // Already compacted the cap this loop and still near capacity —
                // fall through to the same stop path as exhaustion.
                logger.info("[Context] In-loop still near capacity after \(compactionsThisLoop) compaction(s) — stopping loop as exhausted")
                fallthrough
            case .exhausted:
                logger.info("[Context] In-loop exhausted — stopping loop with resumable notice (turnCount=\(turnCount))")
                appendSystemInfo(AppLocalized("Context is full and could not be compacted further. Start a new session or clear the chat to continue."), icon: "exclamationmark.triangle")
                canResume = true
                hitTurnLimit = false
                break loopLabel
            }

            CrashReporter.shared.setLastAPI(provider: provider.name, model: activeModelForOffload.id)
            logger.info("Calling \(provider.name) API (streaming) with \(self.agentHistory.count) messages")
            // [StreamDiag] (#181) Monotonic request sequence, so a
            // [StreamDiag][STALL] line can be matched against the request it
            // belongs to — or shown to belong to none, which would mean the
            // request never went out (candidate 1).
            Self.diagRequestSeq &+= 1
            let diagReqSeq = Self.diagRequestSeq
            logger.info("[StreamDiag] req#\(diagReqSeq) DISPATCH turnCount=\(turnCount) session=\(self.sessionId ?? "nil") provider=\(provider.name) model=\(activeModelForOffload.id) messages=\(self.agentHistory.count) at=\(Self.diagTimestamp(Date()))")

            #if DEBUG
            // Begin a new agent request trace
            AgentRequestTrace.shared.begin()
            AgentRequestTrace.shared.step("agentLoop.start", detail: "provider=\(provider.name) messages=\(agentHistory.count)")

            // Log agent history summary for debugging tool result delivery.
            // [T-ios-log-noise-reduction] The full dump ran on every agent-loop
            // API call, re-printing the entire (growing) history each iteration
            // — the single biggest Debug-log noise source (~13.6k lines). The
            // structured AgentRequestTrace still records every entry (cheap,
            // in-memory, not NSLog), but the NSLog `📋 agentHistory[i]` line now
            // only fires for entries NEW since the last dump (delta), preceded
            // by a one-line summary. `lastDumpedAgentHistoryCount` resets to 0
            // whenever the history shrinks (retry truncation / new session) so
            // the next dump re-prints from the cut point.
            if agentHistory.count < lastDumpedAgentHistoryCount {
                lastDumpedAgentHistoryCount = 0
            }
            let deltaStart = lastDumpedAgentHistoryCount
            logger.debug("📋 agentHistory dump: total=\(agentHistory.count) newSince=\(deltaStart)")
            for (i, msg) in agentHistory.enumerated() {
                var partSummaries: [String] = []
                for part in msg.parts {
                    switch part {
                    case .text(let t):
                        let preview = String(t.prefix(200))
                        partSummaries.append("text(\(t.count)ch): \"\(preview)\(t.count > 200 ? "..." : "")\"")
                    case .toolUse(let id, let name, _):
                        // Anthropic ids start with the literal 8-char prefix
                        // `toolu_01`, so `prefix(8)` collapses every Anthropic
                        // tool_use to the same string in the trace and masks
                        // real id differences between parallel tool_uses
                        // (T-ios-concurrent-toolcall-dup-id). Use prefix(20)
                        // so concurrent calls are visibly distinct.
                        partSummaries.append("tool_use(\(name), id:\(id.prefix(20)))")
                    case .toolResult(let id, let name, let content, let isError, let imgData, _, _, _):
                        let head = String(content.prefix(200))
                        let tail = content.count > 400 ? String(content.suffix(200)) : ""
                        let errTag = isError ? " [ERROR]" : ""
                        let imgTag = imgData != nil ? " [IMG]" : ""
                        // Same prefix(20) as the .toolUse branch above — see note there.
                        partSummaries.append("tool_result(\(name), id:\(id.prefix(20)), \(content.count)ch\(errTag)\(imgTag)): head=\"\(head)\(content.count > 200 ? "..." : "")\"" + (tail.isEmpty ? "" : " tail=\"...\(tail)\""))
                    case .imageData(_, let mime, _):
                        partSummaries.append("image(\(mime))")
                    }
                }
                AgentRequestTrace.shared.step("agentHistory[\(i)]", detail: "\(msg.role.rawValue): \(partSummaries.joined(separator: " | "))")
                if i >= deltaStart {
                    logger.debug("📋 agentHistory[\(i)] \(msg.role.rawValue): \(partSummaries.joined(separator: " | "))")
                }
            }
            lastDumpedAgentHistoryCount = agentHistory.count
            #endif

            #if DEBUG
            let iterationStart = Date()
            var iterationUsage = TokenUsage()
            AgentRequestTrace.shared.step("streamAgentMessage.call", detail: "maxTokens=\(provider.defaultMaxTokens)")
            #endif
            let iterationStreamStart = Date()
            let prevEntryId = activeEntryId
            fallbackReasons.removeAll()
            // Phase B: route through effectiveAgentHistory() so compact summary is
            // synthesized at inference time instead of baked into agentHistory.
            // [AI-P2-1] First round used to skip the request image budget that
            // every later round applies — wrap it here so round 1 sends the
            // same budgeted history and can't blow past the image byte cap
            // that later rounds respect.
            var contextHistory = applyRequestImageBudget(effectiveAgentHistory())
            // [Kelivo Alignment] 人设级上下文条数限制
            //
            // [10-20] 不能直接 suffix(n)。原始下标可能落在 assistant 的
            // tool_use 和紧接着的 tool_result 之间，切出来的历史里工具调用
            // 没有配对结果（或反之），上游必回 400，而且这个 400 是确定性的
            // ——同一份历史每次都会撞。改成按「整轮」对齐：从尾部往回数到
            // 目标条数，再向后推到最近一条 user 消息之前，保证 user 开头、
            // 工具配对完整。
            contextHistory = applyPersonaContextLimit(contextHistory)
            // [T-longctx-persona-reminder] 过 100k 就补一条"SOUL.md / GLOBAL.md
            // 还在顶上，那些规矩还作数"。必须在这里（每轮组装之后、发请求
            // 之前）：早一步 turnUsage 还是上一轮的值，晚一步就已经发出去了。
            // 追加进 agentHistory 会持久化，所以 nextContextHistory 要重取。
            if personaReminderIsDue(contextTokens: turnUsage.latestContextTokens) {
                appendPersonaReminderToHistory(contextTokens: turnUsage.latestContextTokens)
                contextHistory = applyPersonaContextLimit(applyRequestImageBudget(effectiveAgentHistory()))
                logger.info("[PersonaReminder] appended at ~\(turnUsage.latestContextTokens) ctx tokens (agentHistory.count=\(self.agentHistory.count))")
            }
            // [T-msgidx-oob] Re-resync before subscripting. The loop-top resync
            // (~line 4698) is not sufficient for this site: the in-loop
            // compaction guard above runs `await compactBefore(...)` in between,
            // and compaction deliberately mutates `messages` (removeAll of
            // status/divider rows, insert of the new divider) — so by the time
            // we build this request the index can be stale or point at a
            // different row. Cheap no-op on the overwhelmingly common path
            // (index valid + id matches).
            if msgIdx < 0 || msgIdx >= messages.count || messages[msgIdx].id != runMsgId {
                guard let resynced = messages.firstIndex(where: { $0.id == runMsgId }) else {
                    logger.error("🔀STREAM round-start: assistant message id=\(runMsgId) vanished (count=\(messages.count)) — aborting round")
                    throw LLMError.transientError(message: "The assistant message was removed while preparing the request.")
                }
                logger.warning("🔀STREAM round-start: msgIdx resynced → \(resynced) (count=\(messages.count))")
                msgIdx = resynced
            }
            let stream = try await streamWithGroupFallback(
                provider: provider,
                messages: contextHistory,
                baseSystemPrompt: baseSystemPrompt,
                systemPrompt: userSystemPrompt,
                tools: tools,
                model: activeModel,
                lastContextTokens: turnUsage.latestContextTokens,
                chatMessage: messages[msgIdx],
                activeGroupId: &activeGroupId,
                activeEntryId: &activeEntryId,
                onStreamProvider: stashStreamProvider
            )
            // [StreamDiag] (#181) The stream object now exists. Note this is
            // "request accepted / stream handle obtained", NOT first byte — the
            // first actual SSE event is logged by [StreamDiag] event #1 in
            // processStreamEvents. If a stall is logged with a DISPATCH and this
            // line but no event #1, the connection produced no first byte; if
            // event #1 appeared and it stalled later, the stream died mid-flight.
            logger.info("[StreamDiag] req#\(diagReqSeq) STREAM-OPEN elapsed=\(String(format: "%.2f", Date().timeIntervalSince(iterationStreamStart)))s at=\(Self.diagTimestamp(Date()))")

            // Helper: update provider & system prompt when fallback switched entries.
            // Returns true if a switch occurred.
            @discardableResult
            func applyFallbackSwitch() async -> Bool {
                guard activeEntryId != prevEntryId, let newEntryId = activeEntryId,
                      let newEntry = ProviderConfigStore.shared.entry(for: newEntryId) else {
                    return false
                }
                logger.info("🔀AGENT_LOOP provider updated after fallback: \(prevEntryId ?? "nil") → \(newEntryId)")
                // [T-agent-model-identity] The run is now serving turns on a
                // different entry — record it here as well as at the top of the
                // next iteration, so a run that ends right after a fallback
                // still reports the model that actually answered.
                noteEffectiveEntry(newEntryId)
                provider = await makeAgentProvider(for: newEntry)
                // [P1-7] Route through the single builder — the old hand-written
                // recipe dropped skills/MCP/TTS/memory on fallback.
                userSystemPrompt = buildTurnSystemPrompt(base: baseSystemPrompt, model: newEntry.model)
                fallbackTrigger += 1
                if !fallbackReasons.isEmpty {
                    // Resync the assistant message index by its stable id before
                    // mutating `messages`. applyFallbackSwitch performs several
                    // awaits above (makeAgentProvider, fragment loads), during
                    // which a concurrent path (user delete, reloadMessagesFromDB,
                    // compactBefore, session switch) may have shrunk the array —
                    // the captured `msgIdx` then points past the end and the raw
                    // `messages[msgIdx]` subscript traps with "Index out of range"
                    // (crash on AsyncRenderer-adjacent path, AIChatViewModel.swift
                    // 2855). Every other messages[msgIdx] write in this loop already
                    // resyncs-or-guards; this site was the lone unguarded one
                    // (T-ios-fallback-switch-msgidx-oob). If the message is gone,
                    // skip the notice — it's a non-critical UI hint.
                    if let resynced = messages.firstIndex(where: { $0.id == runMsgId }) {
                        msgIdx = resynced
                        let trailLines = fallbackReasons.map { "⚠️ \($0.model) (\($0.instance)): \($0.reason)" }
                        let instanceLabel = ProviderConfigStore.shared.instance(for: newEntry.providerInstanceId)?.label ?? newEntry.model.provider
                        let noticeText = trailLines.joined(separator: "\n") + "\n" + AppLocalized("Switched to \(newEntry.model.displayName) (\(instanceLabel))")
                        let infoBlock = AssistantBlock(kind: .info, content: noticeText)
                        messages[msgIdx].blocks.insert(infoBlock, at: 0)
                        // [T-retry-log-sheet] 换模型已经开流成功；前面挂着的那些
                        // 等这条新回复跑完再一起结。
                        if let first = fallbackReasons.first {
                            RetryLogStore.shared.record(RetryLogEvent(
                                kind: .modelSwitch,
                                reason: fallbackReasons.map(\.reason).joined(separator: "; "),
                                model: "\(first.model) (\(first.instance))",
                                switchedTo: "\(newEntry.model.displayName) (\(instanceLabel))",
                                outcome: .succeeded
                            ), key: retryLogKey)
                        }
                        fallbackReasons.removeAll()
                    } else {
                        logger.error("🔀AGENT_LOOP applyFallbackSwitch: assistant message id=\(runMsgId) no longer in messages (count=\(self.messages.count)) — skipping fallback notice")
                        fallbackReasons.removeAll()
                    }
                }
                return true
            }

            await applyFallbackSwitch()
            // [S21] No stash assignment here: the stash was already set by
            // the onStreamProvider callback inside streamWithGroupFallback,
            // with the instance that actually opened this turn's stream.
            // Assigning `provider` here would clobber it — after a fallback
            // applyFallbackSwitch() rebuilds `provider` via makeAgentProvider,
            // a THIRD instance whose task registry is empty.
            scrollToBottomSignal.send()

            // Helper: check if a StreamResult is empty (no content produced).
            // Catches both the nil-stopReason path (Anthropic SSE error inside
            // HTTP 200) and the endTurn-with-zero-output path (OpenAI gpt-5.5
            // on long contexts: `finish_reason=stop` with no text/tool/reasoning).
            func isEmptyResponse(_ r: StreamResult) -> Bool {
                // [T-ios-reasoning-only-empty-turn] 只有 reasoning、没有正文也没有
                // 工具调用，而且已经停下 = 模型欠一个回答就收工了，用户看到的是
                // 「跑完没回复也没报错」。以前这里放行 reasoning（!hasReasoning），
                // 这种病理尾巴就绕过了空回复分类器：不提醒、不重试、不换模型，
                // 整轮当成功结束。上游已改成一律算空。
                // （真·交错思考后面会跟工具调用，toolEntries 那时已非空，不会误判。）
                return r.assistantText.isEmpty && r.toolEntries.isEmpty
                    && !r.isStreamInterrupted
                    && r.stopReason != .maxTokens
                    // A refusal (Anthropic safety classifier decline) is deterministic:
                    // the content is empty but retrying the identical request just gets
                    // declined again and burns tokens. Don't route it through the
                    // transient-retry / group-fallback path; let the .refusal branch in
                    // the stop-reason handler surface it directly. [T-ios-fable5-empty-response]
                    && r.stopReason != .refusal
            }

            // Process SSE stream events on a background thread to keep
            // CFNetwork HTTP/2 HPACK decoding off the main RunLoop.
            // If a retryable error (transient 5xx / network) occurs mid-stream,
            // retry the entire request via streamWithAutoRetry before giving up.
            // If auto-retry is also exhausted, re-enter streamWithGroupFallback
            // to try the next model in the group.
            let streamResult: StreamResult
            do {
                let result = try await processStreamEvents(
                    stream: stream,
                    msgIdx: msgIdx,
                    provider: provider
                )
                // Detect empty responses — the stream completed without producing any
                // content blocks or a stop reason.  This happens when the Anthropic API
                // returns an SSE `event: error` (e.g. overloaded_error) inside an HTTP 200
                // response: the SDK silently terminates the stream instead of throwing.
                // Treat as a transient error so it enters the auto-retry path below.
                if isEmptyResponse(result) {
                    // [T-ios-empty-after-toolresult-reminder] Special case: the
                    // server returned nothing right after we handed it a tool
                    // result. The model owes a follow-up (next tool call or a
                    // final answer) but stalled — from the user's side the chat
                    // "stops" with no explanation. Inject a one-shot
                    // <system-reminder> into the last tool result and retry a
                    // SINGLE round. The per-run flag ensures this fires at most
                    // once, so it can never loop; if the reminder round is also
                    // empty we report an error (below) instead of a silent stall.
                    // [T-ios-callback-tail-empty-turn] 两种「模型欠一个回复」的尾巴：
                    // 工具结果，或一条裸的 <agent_callback> 完成回调。两者各用各的
                    // 提醒措辞，都只重试一轮。
                    let tailIsToolResult = lastEffectiveMessageIsToolResult()
                    let tailIsBareCallback = !tailIsToolResult && lastEffectiveMessageIsBareAgentCallback()
                    guard !didInjectEmptyToolReminderThisRun, tailIsToolResult || tailIsBareCallback else {
                        logger.error("🔁STREAM empty response (no content, no stop reason) — treating as transient error")
                        throw LLMError.transientError(message: "Server returned an empty response (overloaded or upstream error)")
                    }
                    didInjectEmptyToolReminderThisRun = true
                    RetryLogStore.shared.record(RetryLogEvent(
                        kind: .emptyResponse,
                        reason: AppLocalized("Empty response"),
                        model: retryLogModelLabel(entryId: activeEntryId)
                    ), key: retryLogKey)
                    logger.error("🔁STREAM empty after \(tailIsToolResult ? "tool result" : "agent callback") — injecting <system-reminder> and retrying one round")
                    // [T-msgidx-oob] Re-resync before subscripting: the stream
                    // we just consumed is a suspension point, so `messages` may
                    // have been mutated meanwhile (restore rebuild,
                    // compaction sweep, user delete) and `msgIdx` gone stale.
                    // Reproduced deterministically on device (mock provider
                    // stalls, chat.debugRemoveMessages drops a row, provider
                    // then returns empty): this exact subscript trapped, and the
                    // reminder request below was never sent — matching the
                    // field crash 1.11(15) .ips 2026-08-15 14:02, symbolicated
                    // to this line. Same guard shape as the fallback paths below.
                    if msgIdx < 0 || msgIdx >= messages.count || messages[msgIdx].id != runMsgId {
                        guard let resynced = messages.firstIndex(where: { $0.id == runMsgId }) else {
                            logger.error("🔁STREAM empty-reminder: assistant message id=\(runMsgId) vanished (count=\(messages.count)) — aborting round")
                            throw LLMError.transientError(message: "Server returned an empty response (overloaded or upstream error)")
                        }
                        logger.warning("🔁STREAM empty-reminder: msgIdx resynced → \(resynced) (count=\(messages.count))")
                        msgIdx = resynced
                    }
                    let reminderMessages = applyPersonaContextLimit(applyRequestImageBudget(
                        tailIsToolResult ? historyWithEmptyToolResultReminder() : historyWithEmptyCallbackReminder()))
                    // [T-provider-live-check] 这次请求是之前那条 stream 的续命；如果
                    // 供应商在这段时间里被删/停用，提醒发回同一家只会再死一次。
                    // 走组回退，换到下一家还能用的模型。
                    let reminderStream: AsyncThrowingStream<AgentStreamEvent, Error>
                    if providerProblem(forEntryId: activeEntryId) != nil {
                        logger.error("🔁STREAM empty-reminder: provider unavailable — routing through group fallback")
                        reminderStream = try await streamWithGroupFallback(
                            provider: provider,
                            messages: reminderMessages,
                            baseSystemPrompt: baseSystemPrompt,
                            systemPrompt: userSystemPrompt,
                            tools: tools,
                            model: activeModel,
                            lastContextTokens: turnUsage.latestContextTokens,
                            chatMessage: messages[msgIdx],
                            activeGroupId: &activeGroupId,
                            activeEntryId: &activeEntryId,
                            onStreamProvider: stashStreamProvider
                        )
                    } else {
                        reminderStream = try await streamWithAutoRetry(
                            provider: provider,
                            messages: reminderMessages,
                            systemPrompt: userSystemPrompt,
                            tools: tools,
                            maxTokens: dynamicMaxTokens(provider: provider, model: activeModel, lastContextTokens: turnUsage.latestContextTokens),
                            chatMessage: messages[msgIdx],
                            onStreamProvider: stashStreamProvider
                        )
                    }
                    let reminderResult = try await processStreamEvents(
                        stream: reminderStream,
                        msgIdx: msgIdx,
                        provider: provider
                    )
                    if isEmptyResponse(reminderResult) {
                        // Still empty after the nudge — a genuine failure, not a
                        // transient blip. Surface it clearly instead of silently
                        // looping so the user knows why the chat stopped.
                        logger.error("🔁STREAM still empty after <system-reminder> retry — reporting error")
                        throw LLMError.providerError(message: tailIsToolResult
                            ? "The model returned no response after a tool result, even after a reminder. It may be overloaded — please retry or switch models."
                            : "The model returned no response after a sub agent callback, even after a reminder. It may be overloaded — please retry or switch models.")
                    }
                    // Recovered — proceed with the reminder round's content.
                    streamResult = reminderResult
                } else {
                    streamResult = result
                }
            } catch let streamError as LLMError where streamError.isRetryable {
                logger.error("🔁STREAM mid-stream retryable error, entering autoRetry: \(streamError.localizedDescription)")
                // Resync msgIdx by stable id before touching messages — the
                // array may have been shrunk by a concurrent path (user
                // delete, reloadMessagesFromDB, compactBefore) during the
                // failed stream. If the assistant message is gone, bail.
                if let resynced = messages.firstIndex(where: { $0.id == runMsgId }) {
                    msgIdx = resynced
                } else {
                    logger.error("🔁STREAM mid-stream catch: assistant message id=\(runMsgId) no longer in messages (count=\(messages.count)) — aborting retry")
                    throw streamError
                }
                // Clear text blocks AND incomplete tool blocks from the interrupted stream
                // before retrying. Tool blocks stuck in .streaming or .running would otherwise
                // remain orphaned in the UI forever (never transition to a terminal state).
                //
                // [T-ios-stream-retry-text-disappear] ONLY clear the UNCOMMITTED tail
                // (blocks at index >= committedBlockCount). Earlier rounds of this same
                // resumed loop already committed+persisted their text/tool blocks to the
                // DB (committedBlockCount marks that boundary). The old unbounded
                // `removeAll { kind == .text }` wiped those committed text blocks from the
                // UI too, so a mid-stream retry made all prior post-tool text vanish on
                // screen even though it was still in the DB (reappearing only on reload).
                // Mirror resume()/Stop's `removeSubrange(committedBlockCount...)` boundary.
                await MainActor.run {
                    guard msgIdx < messages.count else { return }
                    Self.clearUncommittedStreamTail(messages[msgIdx], committedBlockCount: committedBlockCount)
                    messages[msgIdx].streamInterruptCount += 1
                    // [T-retry-log-sheet] 又在等模型了：把等待行（和行里的黄标）带回来，
                    // 和重跑时同一处理。
                    messages[msgIdx].isAwaitingModelResponse = true
                }
                RetryLogStore.shared.record(RetryLogEvent(
                    kind: .streamInterrupted,
                    reason: Self.retryLogReason(streamError),
                    model: retryLogModelLabel(entryId: activeEntryId)
                ), key: retryLogKey)
                // If group uses "always" fallback strategy, skip auto-retry and go straight
                // to group fallback for mid-stream errors too.
                let midStreamFbStrategy = activeGroupId
                    .flatMap { ProviderConfigStore.shared.group(for: $0) }?.fallbackStrategy ?? .limited
                if midStreamFbStrategy == .always {
                    logger.error("🔀STREAM always-strategy, skipping autoRetry — direct group fallback: \(streamError.localizedDescription)")
                    if let eid = activeEntryId, let entry = ProviderConfigStore.shared.entry(for: eid) {
                        let inst = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.label ?? entry.model.provider
                        fallbackReasons.append((model: entry.model.displayName, instance: inst, reason: streamError.fallbackReason))
                    }
                    // Re-resync after the await above — another task may have
                    // mutated `messages` during the MainActor.run suspension.
                    guard let resynced = messages.firstIndex(where: { $0.id == runMsgId }) else {
                        logger.error("🔀STREAM always-strategy: assistant message id=\(runMsgId) vanished post-await (count=\(messages.count)) — aborting fallback")
                        throw streamError
                    }
                    msgIdx = resynced
                    streamResult = try await streamWithGroupFallbackUntilContent(
                        provider: provider,
                        messages: applyPersonaContextLimit(applyRequestImageBudget(effectiveAgentHistory())),
                        baseSystemPrompt: baseSystemPrompt,
                        systemPrompt: userSystemPrompt,
                        tools: tools,
                        model: activeModel,
                        lastContextTokens: turnUsage.latestContextTokens,
                        chatMessage: messages[msgIdx],
                        msgIdx: msgIdx,
                        activeGroupId: &activeGroupId,
                        activeEntryId: &activeEntryId,
                        onStreamProvider: stashStreamProvider
                    )
                    await applyFallbackSwitch()
                    // [S21] No stash assignment here — see the main stream
                    // path above: the callback inside the fallback functions
                    // already stashed the instance that opened this stream.
                } else {
                    // Re-resync after the MainActor.run above before the next
                    // messages[msgIdx] read in the retry call.
                    guard let resynced = messages.firstIndex(where: { $0.id == runMsgId }) else {
                        logger.error("🔁STREAM autoRetry path: assistant message id=\(runMsgId) vanished post-await (count=\(messages.count)) — aborting retry")
                        throw streamError
                    }
                    msgIdx = resynced
                    do {
                        let retryStream = try await streamWithAutoRetry(
                            provider: provider,
                            messages: applyPersonaContextLimit(applyRequestImageBudget(effectiveAgentHistory())),
                            systemPrompt: userSystemPrompt,
                            tools: tools,
                            maxTokens: dynamicMaxTokens(provider: provider, model: activeModel, lastContextTokens: turnUsage.latestContextTokens),
                            chatMessage: messages[msgIdx],
                            onStreamProvider: stashStreamProvider
                        )
                        let retryResult = try await processStreamEvents(
                            stream: retryStream,
                            msgIdx: msgIdx,
                            provider: provider
                        )
                        // If the retried stream is also empty, the provider is persistently
                        // failing (e.g. Anthropic overloaded).  Trigger group fallback.
                        if isEmptyResponse(retryResult) {
                            logger.error("🔁STREAM autoRetry also returned empty — triggering group fallback")
                            throw LLMError.providerError(message: "Server is overloaded")
                        }
                        streamResult = retryResult
                    } catch let retryError as LLMError where retryError.isFallbackable || retryError.isRetryable {
                        // Auto-retry exhausted or still empty — attempt group fallback.
                        logger.error("🔀STREAM retries exhausted, attempting group fallback: \(retryError.localizedDescription)")
                        if let eid = activeEntryId, let entry = ProviderConfigStore.shared.entry(for: eid) {
                            let inst = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.label ?? entry.model.provider
                            fallbackReasons.append((model: entry.model.displayName, instance: inst, reason: retryError.fallbackReason))
                        }
                        // Resync before mutating — same rationale as outer catch.
                        if let resynced = messages.firstIndex(where: { $0.id == runMsgId }) {
                            msgIdx = resynced
                        } else {
                            logger.error("🔀STREAM retry-exhausted catch: assistant message id=\(runMsgId) gone (count=\(messages.count)) — aborting fallback")
                            throw retryError
                        }
                        await MainActor.run {
                            guard msgIdx < messages.count else { return }
                            // [T-ios-stream-retry-text-disappear] Same committed-tail
                            // guard as the outer catch — preserve persisted prior-round
                            // blocks, clear only the failed in-flight tail.
                            Self.clearUncommittedStreamTail(messages[msgIdx], committedBlockCount: committedBlockCount)
                            messages[msgIdx].streamInterruptCount += 1
                            messages[msgIdx].isAwaitingModelResponse = true
                        }
                        RetryLogStore.shared.record(RetryLogEvent(
                            kind: .streamInterrupted,
                            reason: Self.retryLogReason(retryError),
                            model: retryLogModelLabel(entryId: activeEntryId)
                        ), key: retryLogKey)
                        // Re-resync after MainActor.run before the messages[msgIdx]
                        // read below — see outer catch for rationale.
                        guard let resynced2 = messages.firstIndex(where: { $0.id == runMsgId }) else {
                            logger.error("🔀STREAM retry-exhausted fallback: assistant message id=\(runMsgId) vanished post-await (count=\(messages.count)) — aborting")
                            throw retryError
                        }
                        msgIdx = resynced2
                        // Use streamWithGroupFallbackUntilContent to keep cycling through
                        // group entries until one returns non-empty content.
                        streamResult = try await streamWithGroupFallbackUntilContent(
                            provider: provider,
                            messages: applyPersonaContextLimit(applyRequestImageBudget(effectiveAgentHistory())),
                            baseSystemPrompt: baseSystemPrompt,
                            systemPrompt: userSystemPrompt,
                            tools: tools,
                            model: activeModel,
                            lastContextTokens: turnUsage.latestContextTokens,
                            chatMessage: messages[msgIdx],
                            msgIdx: msgIdx,
                            activeGroupId: &activeGroupId,
                            activeEntryId: &activeEntryId,
                            onStreamProvider: stashStreamProvider
                        )
                        await applyFallbackSwitch()
                        // [S21] No stash assignment here — see the main stream
                        // path above: the callback inside the fallback functions
                        // already stashed the instance that opened this stream.
                    }
                }
            }

            let streamEnd = Date()
            // [T-retry-log-sheet] 有回复了：这次运行里还挂着的重试（断流重发、
            // 空回复补问）都算救回来了。
            RetryLogStore.shared.resolvePending(key: retryLogKey, outcome: .succeeded)
            let assistantText = streamResult.assistantText
            let toolEntries = streamResult.toolEntries
            let stopReason = streamResult.stopReason
            turnUsage = streamResult.turnUsage
            // [Phase 0] Attach the interface's own count to the request
            // ledger captured in streamWithGroupFallback: prompt_tokens is
            // the single source of truth for the total; the per-section BPE
            // counts are the breakdown. Thinking is output-side; it rides
            // along so the sheet can show it for the same request.
            if var ledger = lastRequestLedger {
                ledger.interfacePromptTokens = turnUsage.latestContextTokens
                ledger.thinkingTokens = turnUsage.thinkingTokens
                lastRequestLedger = ledger
            }
            logger.info("📐 Context after API: latestContextTokens=\(turnUsage.latestContextTokens) (in:\(turnUsage.inputTokens) cache_read:\(turnUsage.cacheReadTokens) cache_create:\(turnUsage.cacheCreationTokens))")

            // Track session-level token stats
            let iterUsage = streamResult.turnUsage
            sessionInputTokens += iterUsage.inputTokens
            sessionOutputTokens += iterUsage.outputTokens
            sessionThinkingTokens += iterUsage.thinkingTokens
            sessionCacheReadTokens += iterUsage.cacheReadTokens
            sessionCacheWriteTokens += iterUsage.cacheCreationTokens
            // [Phase 0] Speed is streaming-only: first text delta -> stream
            // end. The request + server thinking time before the first byte
            // is not generation speed, and a tool-only turn (no text delta)
            // contributes nothing.
            if let firstDelta = streamResult.firstTextDeltaAt, iterUsage.outputTokens > 0 {
                let streamingDuration = streamEnd.timeIntervalSince(firstDelta)
                if streamingDuration > 0 {
                    sessionStreamDuration += streamingDuration
                    sessionStreamOutputTokens += iterUsage.outputTokens
                }
            }
            #if DEBUG
            iterationUsage = streamResult.iterationUsage
            #endif

            // Flush any throttled text delta that hasn't been pushed to the UI yet.
            // Find the last text block (processStreamEvents may have left un-flushed text).
            // Must also update cachedMarkdown — the render path uses it when present,
            // so stale cachedMarkdown causes the final tokens to not display.
            // Guard msgIdx again — messages may have been mutated during streaming.
            if !assistantText.isEmpty, msgIdx >= 0, msgIdx < messages.count,
               let textBlockIdx = messages[msgIdx].blocks.indices.last(where: { messages[msgIdx].blocks[$0].kind == .text }),
               messages[msgIdx].blocks[textBlockIdx].content != assistantText {
                // [DIAG-FINAL-1] Final text flush — this is the last chance to push
                // content to the UI before streaming ends. If this is skipped or
                // deferred (e.g. streamingUIUpdatesSuspended), the cell stays empty.
                logger.info("[StreamEnd] FINAL FLUSH text len=\(assistantText.count) blockContent len=\(messages[msgIdx].blocks[textBlockIdx].content.count) uiSuspended=\(streamingUIUpdatesSuspended) appState=\(UIApplication.shared.applicationState.rawValue)")
                setStreamingTextBlockContent(
                    msgIdx: msgIdx,
                    blockIdx: textBlockIdx,
                    text: assistantText,
                    parsedMarkdown: MarkdownContent(prepareMarkdownForRender(assistantText)),
                    cacheAttributedString: true,
                    requestScroll: true
                )
            } else if !assistantText.isEmpty, msgIdx >= 0, msgIdx < messages.count {
                // [DIAG-FINAL-2] Text already matches — no flush needed.
                // But if the cell is visually empty despite content being set,
                // it means SwiftUI/UIKit didn't re-render after the last @Published update.
                let textBlockIdx = messages[msgIdx].blocks.indices.last(where: { messages[msgIdx].blocks[$0].kind == .text })
                let blockContent = textBlockIdx.map { messages[msgIdx].blocks[$0].content } ?? "<no text block>"
                logger.info("[StreamEnd] SKIP FLUSH — content already matches. text len=\(assistantText.count) blockContent len=\(blockContent.count) hasCachedAttr=\(textBlockIdx.map { messages[msgIdx].blocks[$0].cachedAttributedString != nil } ?? false) hasCachedMD=\(textBlockIdx.map { messages[msgIdx].blocks[$0].cachedMarkdown != nil } ?? false)")
            } else if assistantText.isEmpty {
                // [DIAG-FINAL-3] No assistant text at all — tool-only response.
                logger.info("[StreamEnd] NO TEXT — tool-only response, nothing to flush")
            }

            // Auto-play: scan assistant text for voice-card links (voice_bubble=1)
            // This works even when the app is in the background (e.g. Shortcuts intent)
            // because it triggers GlobalAudioPlayer directly, bypassing UI rendering.
            Self.triggerAutoPlayAudio(in: assistantText)

            #if DEBUG
            logger.debug("📊 Turn usage — in: \(turnUsage.inputTokens), out: \(turnUsage.outputTokens), cache_create: \(turnUsage.cacheCreationTokens), cache_read: \(turnUsage.cacheReadTokens)")
            let elapsed = Int(Date().timeIntervalSince(iterationStart) * 1000)
            LastAPIRequestBody.shared.updateLatest(
                usage: CapturedUsage(
                    inputTokens: iterationUsage.inputTokens,
                    outputTokens: iterationUsage.outputTokens,
                    cacheCreationTokens: iterationUsage.cacheCreationTokens,
                    cacheReadTokens: iterationUsage.cacheReadTokens
                ),
                durationMs: elapsed
            )
            #endif

            // Generate session title early — after first LLM response (text or tool call)
            generateSessionTitleIfNeeded(toolEntries: toolEntries.map { (name: $0.name, args: $0.args) })

            // Re-check bounds — messages may have been mutated during streaming.
            guard msgIdx >= 0, msgIdx < messages.count else {
                logger.error("⚠️ Agent loop: msgIdx \(msgIdx) out of bounds after streaming, breaking")
                hitTurnLimit = false
                break
            }

            // Flush any deferred UI updates so block.content is up-to-date before
            // we read it for persistence. Without this, content deferred due to
            // streamingUIUpdatesSuspended would be lost from the saved message.
            flushDeferredStreamingTextUpdateIfNeeded()

            // Build assistant content for agentHistory — only new blocks from this iteration
            var assistantParts: [AgentContentPart] = []
            let allBlocks = messages[msgIdx].blocks
            for i in min(committedBlockCount, allBlocks.count)..<allBlocks.count {
                let block = allBlocks[i]
                // [p1fix 2026-10-02] voice-bubble link 绝不进 agentHistory（UI/DB 专用）。
                // 口径见 T-voice-bubble-context-clean：agentHistory 永远不含气泡 part；
                // live 侧唯一的组装点就在这里，直接跳过，不依赖 committedBlockCount 的时序。
                if case .text = block.kind, !AIVoiceMessageComposer.isVoiceBubbleOnlyText(block.content) {
                    // Prefer the fully-accumulated assistantText over block.content for the
                    // LAST text block — block.content may be stale due to throttled UI updates.
                    // "last" 按非气泡文本块算——气泡块不参与判定（它若是最后一个文本块，
                    // 会把 assistantText 误写进气泡块，既毁 UI 又污染 history）。
                    let isLastTextBlock = !allBlocks[(i+1)..<allBlocks.count].contains(where: {
                        $0.kind == .text && !AIVoiceMessageComposer.isVoiceBubbleOnlyText($0.content)
                    })
                    let content = (isLastTextBlock && assistantText.count > block.content.count)
                        ? assistantText : block.content
                    if !content.isEmpty {
                        assistantParts.append(.text(content))
                        // Also fix up the block so UI and persistence stay in sync
                        if content.count > block.content.count {
                            block.content = content
                        }
                    }
                }
            }
            for tu in toolEntries {
                assistantParts.append(.toolUse(id: tu.id, name: tu.name, input: tu.args))
            }
            self.prevCommittedBlockCount = self.committedBlockCount
            committedBlockCount = allBlocks.count
            self.committedBlockCount = committedBlockCount
            var assistantMessage = AgentMessage(role: .assistant, parts: assistantParts)
            assistantMessage.isInterrupted = streamResult.isStreamInterrupted
            assistantMessage.reasoningContent = streamResult.reasoningContent
            assistantMessage.reasoningEcho = streamResult.reasoningEcho
            let assistantAgentIdx = agentHistory.count
            agentHistory.append(assistantMessage)

            // Snapshot state for cache keep-alive warmup requests.
            // Phase B: must use effectiveAgentHistory so the keep-alive prefix matches
            // what we actually send to Anthropic (summary-prepended view).
            if provider is AnthropicAgentProvider, let sid = sessionId {
                // [F10] The keep-alive warmup must send the same history the
                // real requests send: apply the persona context limit and the
                // request image budget, exactly as the send paths do. A bare
                // effectiveAgentHistory() bypassed both.
                keepAliveHistory = applyPersonaContextLimit(applyRequestImageBudget(effectiveAgentHistory()))
                keepAliveSystemPrompt = userSystemPrompt
                keepAliveTools = tools
                keepAliveEntry = ProviderConfigStore.shared.entry(for: activeEntryId ?? "")
                logger.info("🔥 cache keep-alive: snapshot updated — session=\(sid.prefix(8)) history=\(self.agentHistory.count) tools=\(tools.count) sysPromptLen=\(userSystemPrompt.count) enhancedCache=\(self.enhancedCacheEnabled) cacheRead=\(turnUsage.cacheReadTokens) cacheCreate=\(turnUsage.cacheCreationTokens)")
                CacheKeepAliveManager.shared.recordRequest(sessionId: sid, vm: self)
            }

            // Build thoughtSignature map from tool entries for persistence
            var sigMap: [String: String] = [:]
            for tu in toolEntries {
                if let sig = tu.metadata?.thoughtSignature { sigMap[tu.id] = sig }
            }

            // If no tool uses, this turn is done — persist and break.
            guard !toolEntries.isEmpty else {
                logger.info("Agent loop ending — no tool calls. stopReason=\(String(describing: stopReason))")

                // [T-ios-stale-resume-banner] This turn produced a complete
                // assistant reply, so the conversation is no longer in an
                // interrupted/resumable state. canResume is only cleared at the
                // send/retry ENTRY points — if an earlier turn in this session
                // set it true (a prior interruption, a Stop, a transient empty
                // response) and was then continued, a normally-finished turn
                // never reset it, leaving the "Interrupted — tap Resume" banner
                // dangling under a fully-answered message (seen on the weibo
                // hot-search turn). Clear it here; the genuinely-incomplete
                // sub-cases below re-set it to true.
                canResume = false

                // Surface unexpected stops: nil stopReason or maxTokens with no text
                if stopReason == nil {
                    logger.warning("Agent loop ended with nil stopReason (stream closed unexpectedly)")
                    // [T-stream-drop-silent] A nil stopReason on the no-tool exit
                    // means the SSE ended WITHOUT the server sending a terminal
                    // finish_reason/message_stop — the stream returned instead of
                    // throwing (a mid-flight throw would go through the fallback/
                    // retry path, not here). This is an abnormal interruption, not a
                    // normal completion: a normally-finished turn always carries a
                    // concrete stopReason (endTurn/stop/…). Previously we only
                    // surfaced this when the text was empty, so a *partial* reply
                    // (bytes arrived, then the connection dropped on weak/handoff
                    // cellular — the "断流无提示" report) was persisted silently as if
                    // complete. Surface BOTH sub-cases now with a Resume entry, and
                    // distinguish the wording so a partial reply reads as truncated
                    // rather than empty.
                    if assistantText.isEmpty {
                        messages[msgIdx].error = AppLocalized("Response ended unexpectedly (no content received)")
                    } else {
                        messages[msgIdx].error = AppLocalized("The connection dropped — this reply may be incomplete. Tap Resume to continue.")
                    }
                    canResume = true
                } else if stopReason == .maxTokens {
                    logger.warning("Agent loop ended at max_tokens with no tool calls")
                    messages[msgIdx].error = AppLocalized("Response truncated (max tokens reached)")
                    canResume = true
                } else if stopReason == .refusal {
                    // [T-ios-fable5-empty-response] Anthropic safety classifier declined the
                    // request (HTTP 200, stop_reason="refusal", input tokens billed, empty
                    // content). On Fable 5 this fires as a false-positive on ordinary turns
                    // that carry the large Claude Code agentic system prompt + tool set — the
                    // exact reason the model detail page's Quick Test (no system prompt, no
                    // tools) succeeds while a real conversation returns empty. Retrying the
                    // identical request just gets declined again, so we surface it directly
                    // and steer the user to switch models rather than looping.
                    logger.warning("Agent loop ended with stop_reason=refusal — model declined the request")
                    messages[msgIdx].error = AppLocalized("The model declined to respond to this request. Try rephrasing, or switch to a different model.")
                    canResume = true
                } else if stopReason == .endTurn && assistantText.isEmpty {
                    // [reasoning-only 12-03] 只有 reasoning、没有正文的轮：
                    // ChatStore 的空过滤会整行丢掉，用户看到的就是「不发消息
                    // 自己停」。单独报一句，不再当成正常完成。
                    if !(streamResult.reasoningContent ?? "").isEmpty {
                        logger.warning("Agent loop ended at endTurn with reasoning only, no visible text")
                        messages[msgIdx].error = AppLocalized("The model returned reasoning but no reply text. Please try again or switch models.")
                        canResume = true
                    } else {
                    // Empty endTurn that survived all upstream retries — typically
                    // OpenAI gpt-5.5 on long contexts returning `finish_reason=stop`
                    // with no text/tool/reasoning. Surface it instead of silently
                    // dropping (ChatStore's empty-assistant filter would otherwise
                    // erase the row entirely).
                    logger.warning("Agent loop ended at endTurn with empty content")
                    // [T-error-persist-ios] If the context is nearly full, the empty
                    // response is most likely a context-overflow symptom — steer the
                    // user toward compacting rather than a blind retry.
                    // Re-fetch the entry from the store: `entry` was captured at
                    // loop start, so a context-window edit made during a long
                    // agent run would otherwise judge by the stale value here.
                    let freshModel = ProviderConfigStore.shared.entry(for: entry.id)?.model ?? entry.model
                    let maxCtx = effectiveContextWindow(for: freshModel)
                    let curCtx = estimateContextTokens()
                    if maxCtx > 0 && curCtx > Int(Double(maxCtx) * 0.7) {
                        messages[msgIdx].error = AppLocalized("The model returned an empty response. The conversation context may be too large — try compacting or starting a new session.")
                    } else {
                        messages[msgIdx].error = AppLocalized("Model returned an empty response. Please try again or switch models.")
                    }
                    canResume = true
                    }
                } else if stopReason == .toolUse {
                    // [tooluse-empty 12-03] provider 报了 tool_use，但整条流
                    // 一个完整的工具调用都没交出来（Responses API 漏发
                    // output_item.done、Anthropic 缺 contentBlockStop 等）。
                    // 以前四个分支全不命中，这里直接 break：无错误、无 Resume，
                    // 空 assistant 还会被 ChatStore 的空过滤整行丢掉——
                    // 用户看到的就是「不发消息，自己停了」。
                    logger.warning("Agent loop ended at toolUse with zero tool entries — provider dropped the tool call")
                    messages[msgIdx].error = AppLocalized("The model signalled a tool call but sent no tool details. Please try again or switch models.")
                    canResume = true
                }

                let interruptCount = await MainActor.run { messages[msgIdx].streamInterruptCount }
                let uiBlockCount = await MainActor.run { msgIdx < messages.count ? messages[msgIdx].blocks.count : -1 }
                logger.info("[BlocksLost] PERSIST final (no-tool) sid=\(sessionId?.prefix(8) ?? "nil") agentParts=\(assistantMessage.parts.count) uiBlocks=\(uiBlockCount)")
                if turnCount > 0 && streamResult.assistantText.count < 10 {
                    // [T-log-noise-privacy 2026-07-18] Content excerpt dropped —
                    // the char count + token counts carry the diagnostic signal.
                    logger.warning("[ModelDiag] SUSPICIOUS short final text after \(turnCount) tool turn(s): \(streamResult.assistantText.count) chars, sid=\(sessionId?.prefix(8) ?? "nil") outputTokens=\(turnUsage.outputTokens) contextTokens=\(turnUsage.latestContextTokens ?? 0)")
                }
                // [T-token-attribution-snapshot] activeEntryId is the entry that
                // actually served this turn — failover reassigns it in place, so
                // it names the backup model when one took over. Passing it here
                // (rather than letting the persist layer look up the session) is
                // what keeps attribution correct across a silent switch.
                if let persistedId = await persistAgentMessage(assistantMessage, tokenUsage: turnUsage, thoughtSignatures: sigMap, streamInterruptCount: interruptCount, modelEntryId: activeEntryId),
                   assistantAgentIdx < agentHistory.count {
                    agentHistory[assistantAgentIdx].dbMessageId = persistedId
                    // [10-20] The UI bubble needs the same id. Only the history
                    // entry got it, so deleting a reply that had just finished
                    // streaming hit deleteSingleMessage's "no id link" branch
                    // and told the user "this message hasn't finished saving
                    // yet" — for a message that was already in the DB.
                    if runMsgId != nil, let uiIdx = messages.firstIndex(where: { $0.id == runMsgId }) {
                        messages[uiIdx].dbRowId = persistedId
                    }
                    // [T-error-persist-ios] Persist this turn's error state AFTER the
                    // row exists + dbMessageId is assigned, keyed by that id, so the
                    // indicator survives reload. Write UNCONDITIONALLY (incl. nil) so a
                    // successful (re)stream CLEARS a previously-persisted error rather
                    // than leaving the stale one in the DB (retry-then-succeed, edge #5).
                    if msgIdx < messages.count {
                        await ChatStore.shared.updateMessageErrorInfo(messageId: persistedId, errorInfo: messages[msgIdx].error)
                    }
                } else if msgIdx < messages.count, let err = messages[msgIdx].error {
                    // [error-carrier 12-03] 空 assistant 被 ChatStore 的空过滤
                    // 整行丢掉时 persistAgentMessage 返回 nil，上面那条错误
                    // 就只活在内存里，切会话/重载即消失。补一条 carrier 行。
                    await persistErrorInfo(err)
                }
                hitTurnLimit = false

                // [P-09] `[翻:抽屉名]` 真接上。提示词教模型用它翻抽屉，但代码
                // 只在渲染层把标签抹掉 —— 模型以为翻过了，实际什么都没拿到。
                // 这里把标签翻成真实目录，作为一条 system-reminder 让模型续一轮。
                // 每轮最多翻 kMaxStickerFlips 次，且只在没有工具调用的收尾轮触发。
                if let flip = StickerFlipParser.firstDrawer(in: streamResult.assistantText),
                   stickerFlipsThisRun < Self.kMaxStickerFlips {
                    stickerFlipsThisRun += 1
                    let catalog = StickerStore.shared.promptDrawerContent(drawer: flip)
                    if msgIdx < messages.count {
                        for i in messages[msgIdx].blocks.indices where messages[msgIdx].blocks[i].kind == .text {
                            messages[msgIdx].blocks[i].content =
                                StickerFlipParser.strippingDrawerTags(messages[msgIdx].blocks[i].content)
                        }
                    }
                    // agentHistory 里的同一段也要抹掉，否则模型下一轮会看到
                    // 自己刚才那个 [翻:x] 标签，可能照抄再翻一次。
                    // 用 dbMessageId 反查，不依赖局部 assistantAgentIdx（那个在
                    // no-tool 分支里才声明，这个位置取不到）。
                    if let uiRowId = (msgIdx < messages.count ? messages[msgIdx].dbRowId : nil),
                       let histIdx = agentHistory.lastIndex(where: { $0.dbMessageId == uiRowId }) {
                        agentHistory[histIdx].parts = agentHistory[histIdx].parts.map { part in
                            if case .text(let t) = part {
                                return .text(StickerFlipParser.strippingDrawerTags(t))
                            }
                            return part
                        }
                    } else if let lastAsst = agentHistory.lastIndex(where: { $0.role == .assistant }) {
                        agentHistory[lastAsst].parts = agentHistory[lastAsst].parts.map { part in
                            if case .text(let t) = part {
                                return .text(StickerFlipParser.strippingDrawerTags(t))
                            }
                            return part
                        }
                    }
                    let flipMsg = AgentMessage(
                        role: .user,
                        parts: [.text("<system-reminder>\n\(catalog)\n（以上是你要翻的抽屉内容。请继续回答，不要再输出 [翻:...] 标签。）\n</system-reminder>")]
                    )
                    let flipIdx = agentHistory.count
                    agentHistory.append(flipMsg)
                    // 注入的 system-reminder 也要落库：截断路径信任 agentHistory:DB
                    // 1:1，凭空多一条历史会让后面的删除/重试切错行。照 resume()
                    // 的 continueMsg 做法（3199）异步补 id。
                    let flipMsgRef = flipMsg
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if let pid = await self.persistAgentMessage(flipMsgRef), flipIdx < self.agentHistory.count {
                            self.agentHistory[flipIdx].dbMessageId = pid
                        }
                    }
                    messages.append(ChatMessage(role: .assistant, content: "", blocks: []))
                    msgIdx = messages.count - 1
                    committedBlockCount = 0
                    self.committedBlockCount = 0
                    runMsgId = messages[msgIdx].id
                    self.currentRunAssistantId = runMsgId  // [redo-948 #7]
                    logger.info("[StickerFlip] injected drawer=\(flip) (flip #\(stickerFlipsThisRun))")
                    continue
                }

                // [T-ios-queued-message-continues-prev-turn] The current turn's
                // tool loop has fully converged (no tool calls this iteration) and
                // its final assistant reply is now persisted. If the user queued a
                // message mid-run, NOW inject it as a clean standalone user turn and
                // keep looping so the model produces a dedicated response — instead
                // of the old mid-loop drain that folded it into a tool_result and
                // made it read as in-loop context for this turn. Errors above
                // (canResume true) still inject: the user's new message takes
                // precedence over a stale interrupted-banner from this finished turn.
                if await injectQueuedPromptsAsNewTurn(
                    msgIdx: &msgIdx,
                    committedBlockCount: &committedBlockCount,
                    turnUsage: turnUsage
                ) {
                    // We're continuing with the user's new turn, so this session is
                    // no longer in an interrupted/resumable state. Reset per-turn
                    // usage for the fresh assistant message.
                    // [T-ios-inloop-compact-freeze] msgIdx now points at the fresh
                    // assistant message — retarget the stable anchor with it.
                    if msgIdx < messages.count {
                        runMsgId = messages[msgIdx].id
                        self.currentRunAssistantId = runMsgId  // [redo-948 #7]
                    }
                    canResume = false
                    turnUsage = TokenUsage()
                    // [voice-bubble-tool 2026-10-02] 排队消息开启的新一轮：同新 turn。
                    pendingVoiceBubbles = []
                    continue
                }
                break
            }

            // Build assistant RawMessage now but defer DB write until tool results
            // are ready, so both can be persisted in a single SQLite transaction.
            let deferredAssistantRaw = await buildRawMessage(assistantMessage, thoughtSignatures: sigMap)
            // [s2-askuser] 新一轮工具执行：清掉"已提前落盘"标记（问用户挂起时会提前写）。
            assistantMessagePersistedForSuspension = nil
            // Phase B: write the DB id back into agentHistory immediately — even though
            // we defer the actual appendMessages to batch with the tool results below,
            // the id is deterministic and compact lookups rely on it.
            if let raw = deferredAssistantRaw, assistantAgentIdx < agentHistory.count {
                agentHistory[assistantAgentIdx].dbMessageId = raw.id
            }

            // Execute each tool use and collect results
            var toolResultParts: [AgentContentPart] = []
            var pendingSnapshots: [String: (toolName: String, snapshot: ToolSnapshot)] = [:]
            var cancelledDuringToolExecution = false

            // Image budget for this batch of tool results.
            //
            // Was: `kImageContextKeepCount - existingImages` (double-count with
            // trimOldImagesFromHistory). When trim left agentHistory near the
            // 20-image cap, a fan-out batch of 5+ read_image calls would race
            // for the few remaining slots and emit text placeholders for the
            // losers — even though the next turn's trim would have evicted
            // the old images anyway. Net effect: concurrent read_image
            // silently lost frames for the user.
            //
            // Now: budget the full `kImageContextKeepCount` per batch. The
            // single-turn cap is still 20 (worst case), and
            // trimOldImagesFromHistory() at the top of the next turn handles
            // historical pressure. [T-image-budget-double-count]
            let imageBudgetActor = BatchImageBudget(initial: Self.kImageContextKeepCount)
            // [AE C-4] Per-batch claim registry so concurrent shell tasks
            // attribute each new/modified /var/minis file to exactly one
            // task instead of every task whose snapshot window covers it.
            let fileClaimRegistry = BatchFileClaimRegistry()

            // [F8] How many entries in this batch can write into the
            // /var/minis tree the shell snapshot scans. A shell task, a
            // file_write/file_edit sibling, or a subagent child (its own
            // session, same shared filesystem) can each land a write
            // inside another task's [pre, post] window; when the count is
            // above 1 the shell path reports changed files with unknown
            // attribution instead of claiming them as its own product.
            // browser_use downloads are not counted: they do not land in
            // the snapshot tree.
            let batchWriterCount = toolEntries.filter { entry in
                ["shell_execute", "file_write", "file_edit", "subagent_task"]
                    .contains(entry.name)
            }.count

            #if DEBUG
            // [T-ios-concurrent-toolcall-dup-id] Per-batch dispatch trace —
            // logs each tool_use's full id + blockIdx so we can see whether
            // parallel calls share ids or have collisions on toolUseId
            // when the cancel-bubble bug reproduces.
            //
            // AUDIT 2026-10-02: no Release-side dedupe added — deliberately.
            // Duplicate ids cannot reach this batch: toolEntries come solely
            // from streamResult.toolEntries, whose ids already pass through
            // dedupeToolCompleteId in processStreamEvents (SSEStream.swift),
            // renaming 2nd+ occurrences to <id>-2/-3…; UI blocks get the same
            // treatment via dedupeToolStartId at block creation, and the DB
            // restore path only replays already-deduped ids. So
            // pendingSnapshots[outcome.toolId] below cannot collide, and a
            // second rename layer here would be dead code that risks
            // desyncing the persisted tool_use parts from the streamed blocks.
            // [F15] The counters behind that rename are session-scoped
            // (StreamDedupeState), so an id a provider reuses in a LATER
            // turn is renamed too — not just 2nd+ occurrences in one turn.
            // This DEBUG check stays as the tripwire: if dedupe ever breaks,
            // it fires before any silent overwrite.
            let _batchBlockCount = (msgIdx >= 0 && msgIdx < self.messages.count) ? self.messages[msgIdx].blocks.count : -1
            logger.info("[ConcurrentTools] BATCH START — entries=\(toolEntries.count) msgIdx=\(msgIdx) blocks=\(_batchBlockCount)")
            for (idx, tu) in toolEntries.enumerated() {
                logger.info("[ConcurrentTools]   DISPATCH [\(idx)] tu.id=\(tu.id) name=\(tu.name) blockIdx=\(tu.blockIdx)")
            }
            // toolUseId collision check across blocks in this assistant msg
            if msgIdx < self.messages.count {
                var seen: [String: Int] = [:]
                for blk in self.messages[msgIdx].blocks {
                    guard let tid = blk.toolUseId else { continue }
                    seen[tid, default: 0] += 1
                }
                let dupes = seen.filter { $0.value > 1 }
                if !dupes.isEmpty {
                    logger.error("[ToolUseId] COLLISION! Duplicate toolUseId across blocks: \(dupes)")
                }
            }
            #endif

            // Reset the global stop-signal once for the whole batch.
            // Concurrent tool tasks (below) only READ this flag; resetting
            // inside any single task would race-clear a stop initiated for
            // a sibling. [T-concurrent-tools 2026-05-25]
            commandCancelledByUser = false

            // Concurrent tool dispatch with maxConcurrentTools in-flight cap.
            // Anthropic requires tool_result blocks in the same order as
            // the originating tool_use blocks, so we tag each child task
            // with its source index and stitch results back in order after
            // every task completes.
            let toolsSnapshot = tools
            var outcomesByIndex: [Int: ToolExecOutcome] = [:]
            await withTaskGroup(of: (Int, ToolExecOutcome).self) { group in
                var added = 0
                var harvested = 0
                for (idx, tu) in toolEntries.enumerated() {
                    // Rate-limit: hold here until we're below the in-flight cap.
                    while added - harvested >= Self.maxConcurrentTools {
                        if let pair = await group.next() {
                            outcomesByIndex[pair.0] = pair.1
                            harvested += 1
                        } else {
                            break
                        }
                    }
                    logger.info("[ToolLifecycle] DISPATCHED toolId=\(tu.id.prefix(20)) tool=\(tu.name) sid=\(self.sessionId?.prefix(8) ?? "nil") appState=\(UIApplication.shared.applicationState == .active ? "fg" : "bg") suspended=\(self.streamingUIUpdatesSuspended) isProcessing=\(self.isProcessing)")
                    group.addTask { [weak self] in
                        guard let self else {
                            // Self torn down mid-batch: synthesize a cancelled outcome
                            let cancelMsg = "<system-reminder>The session was torn down before this tool could execute.</system-reminder>"
                            return (idx, ToolExecOutcome(
                                toolId: tu.id, toolName: tu.name,
                                resultPart: .toolResult(id: tu.id, name: tu.name, content: cancelMsg, isError: true),
                                snapshotEntry: nil, snapshotItem: nil, cancelled: true
                            ))
                        }
                        let evoToolStart = Date()
                        let outcome = await self.executeSingleToolUse(
                            tu: tu, msgIdx: msgIdx, tools: toolsSnapshot, batchBudget: imageBudgetActor,
                            batchFileClaims: fileClaimRegistry, deferredAssistantRaw: deferredAssistantRaw,
                            concurrentWriterCount: batchWriterCount
                        )
                        // [S2-2][evolution] trace hook — redacted, detached,
                        // no-op when recording is off.
                        var evoContent = ""
                        var evoIsError = false
                        if case .toolResult(_, _, let c, let e, _, _, _, _) = outcome.resultPart {
                            evoContent = c
                            evoIsError = e
                        }
                        EvolutionRecorder.recordAction(
                            runId: evoRunId, toolName: tu.name, arguments: tu.args,
                            cancelled: outcome.cancelled, isError: evoIsError,
                            resultText: evoContent, startedAt: evoToolStart
                        )
                        return (idx, outcome)
                    }
                    added += 1
                }
                // Drain the remainder.
                for await pair in group {
                    outcomesByIndex[pair.0] = pair.1
                    harvested += 1
                }
            }

            // Stitch outcomes back in original tool_use order so the
            // tool_result blocks pair correctly with the assistant
            // message's tool_use blocks for the next API call.
            for idx in 0..<toolEntries.count {
                guard let outcome = outcomesByIndex[idx] else { continue }
                toolResultParts.append(outcome.resultPart)
                if let se = outcome.snapshotEntry {
                    pendingSnapshots[outcome.toolId] = se
                }
                if let si = outcome.snapshotItem {
                    toolSnapshots.append(si)
                }
                if outcome.cancelled {
                    cancelledDuringToolExecution = true
                }
            }

            // If any tool images were stripped due to budget, append a batch-reading tip
            let strippedImageCount = await imageBudgetActor.strippedSoFar
            if strippedImageCount > 0 {
                toolResultParts.append(.text(
                    "<system-reminder>\(strippedImageCount) image(s) from read_image were replaced with text placeholders"
                    + " because the context image limit (\(Self.kImageContextKeepCount)) was reached."
                    + " Summarize your findings so far, then use read_image again"
                    + " to view the remaining images in a new batch.</system-reminder>"
                ))
            }

            // Add tool results as a user message
            let toolResultMessage = AgentMessage(role: .user, parts: toolResultParts)
            logger.info("Appending tool result message with \(toolResultParts.count) part(s) to agentHistory (now \(self.agentHistory.count + 1) messages)")
            let toolResultAgentIdx = agentHistory.count
            agentHistory.append(toolResultMessage)

            // Collect terminal tool statuses from the assistant blocks so persistence can
            // distinguish failed vs cancelled (both have success == false).
            var toolStatusStrings: [String: String] = [:]
            if msgIdx < messages.count {
                for block in messages[msgIdx].blocks {
                    guard let id = block.toolUseId, let status = block.toolStatus else { continue }
                    switch status {
                    case .success: toolStatusStrings[id] = "success"
                    case .failed: toolStatusStrings[id] = "failed"
                    case .cancelled: toolStatusStrings[id] = "cancelled"
                    case .streaming, .running: break
                    }
                }
            }

            // Batch-persist the deferred assistant message + tool results in one transaction
            let uiBlockCountMid = await MainActor.run { msgIdx < messages.count ? messages[msgIdx].blocks.count : -1 }
            logger.info("[BlocksLost] PERSIST mid-loop (tool) sid=\(sessionId?.prefix(8) ?? "nil") agentParts=\(assistantMessage.parts.count) uiBlocks=\(uiBlockCountMid)")
            if let toolResultRaw = await buildRawMessage(toolResultMessage, snapshots: pendingSnapshots, toolStatuses: toolStatusStrings) {
                var batch: [RawMessage] = []
                // [s2-askuser] 问用户挂起时当轮 assistant 已提前落盘：凭 id 跳过，不写两遍。
                if let assistantRaw = deferredAssistantRaw, assistantRaw.id != assistantMessagePersistedForSuspension { batch.append(assistantRaw) }
                batch.append(toolResultRaw)
                await ChatStore.shared.appendMessages(batch)
                // Phase B: write the DB id back into agentHistory entries so compact
                // can resolve boundaries by id.
                if toolResultAgentIdx < agentHistory.count {
                    agentHistory[toolResultAgentIdx].dbMessageId = toolResultRaw.id
                }
            } else if let assistantRaw = deferredAssistantRaw,
                      assistantRaw.id != assistantMessagePersistedForSuspension {
                await ChatStore.shared.appendMessage(assistantRaw)
                // (assistantAgentIdx was already populated above via deferredAssistantRaw path)
            }

            // [voice-bubble-tool 2026-10-02] send_voice 气泡落盘：deferred raw 建于
            // 工具执行之前，不含气泡 part；在这里把记账的气泡补进 DB 行（UI block 在
            // 工具执行时已 append 进当前回复）。agentHistory 不碰——沿用 context-clean
            // 单一口径：气泡只进 DB（渲染用）和 UI，不进模型上下文。
            if !pendingVoiceBubbles.isEmpty,
               let assistantRaw = deferredAssistantRaw,
               let raw = await buildRawMessage(agentHistory[assistantAgentIdx]) {
                var dbParts = raw.parts
                dbParts += pendingVoiceBubbles.map { .text($0) }
                await ChatStore.shared.updateMessageParts(messageId: assistantRaw.id, parts: dbParts)
                pendingVoiceBubbles.removeAll()
            }

            // Signal that tools are done and we're waiting for the model's next response.
            guard msgIdx < messages.count else { break }
            messages[msgIdx].isAwaitingModelResponse = true

            // If user cancelled during tool execution, commit everything and stop.
            // History is now properly paired: assistant(tool_use) + user(tool_result).
            if cancelledDuringToolExecution || self.userDidCancel {
                logger.info("⏹️ User cancelled during tool execution — committed \(toolResultParts.count) tool result(s), stopping agent loop")
                self.prevCommittedBlockCount = self.committedBlockCount
                committedBlockCount = messages[msgIdx].blocks.count
                self.committedBlockCount = committedBlockCount
                messages[msgIdx].usage = turnUsage
                hitTurnLimit = false
                break
            }

            // [T-ios-queued-message-interrupt-on-toolclose] If the user queued a
            // prompt while tools were running, interrupt as soon as the CURRENT
            // tool call closes (its tool_result is now built + persisted) — don't
            // keep grinding through the rest of the running plan. We break out of
            // the tool loop here; the post-loop drainQueuedPrompts() then lands the
            // queued prompt as a clean STANDALONE user turn and the model responds
            // to it next.
            //
            // Why break instead of appending inline: appending the queued user
            // message right after the tool_result lets mergeConsecutiveSameRole
            // fold it into that tool_result as a trailing text block (Anthropic
            // requires consecutive same-role messages merged), so the model read
            // it as in-loop context for the previous turn and never gave it its
            // own response (the #579 bug). Breaking → fresh turn avoids the merge
            // entirely while still inserting/un-queuing the message immediately.
            if !promptQueue.isEmpty {
                logger.info("📨[QueueInterrupt] \(self.promptQueue.count) queued prompt(s) — interrupting after current tool call to start a standalone turn")
                self.prevCommittedBlockCount = self.committedBlockCount
                committedBlockCount = messages[msgIdx].blocks.count
                self.committedBlockCount = committedBlockCount
                // injectQueuedPromptsAsNewTurn un-queues the on-screen message
                // (drops dashed border + X) so it appears inserted immediately,
                // persists it as a standalone user turn, caches the just-finished
                // assistant blocks, and starts a fresh assistant message. We then
                // `continue` so the next iteration produces a dedicated response to
                // the queued prompt — abandoning the rest of the running plan.
                if await injectQueuedPromptsAsNewTurn(
                    msgIdx: &msgIdx,
                    committedBlockCount: &committedBlockCount,
                    turnUsage: turnUsage
                ) {
                    // [T-ios-inloop-compact-freeze] Retarget the stable anchor
                    // alongside msgIdx (fresh assistant message for the new turn).
                    if msgIdx < messages.count {
                        runMsgId = messages[msgIdx].id
                        self.currentRunAssistantId = runMsgId  // [redo-948 #7]
                    }
                    canResume = false
                    turnUsage = TokenUsage()
                    // [voice-bubble-tool 2026-10-02] 排队消息开启的新一轮：同新 turn。
                    pendingVoiceBubbles = []
                    continue
                }
            }

            // If the background task expired while executing tools, pause here
            // until the app returns to the foreground before making the next API call.
            await waitIfBackgroundSuspended()

            // If the user activated browser takeover, pause until they're done.
            await waitIfBrowserTakeover()

            // If stop reason was end_turn (not tool_use), break
            if stopReason != .toolUse {
                // maxTokens: the model ran out of output tokens mid-response.
                // Show a warning and enable Resume so the user can continue.
                if stopReason == .maxTokens {
                    logger.warning("Agent loop stopped: max_tokens reached")
                    messages[msgIdx].error = AppLocalized("Response truncated (max tokens reached)")
                    canResume = true
                }
                // [T-stream-drop-silent] nil stopReason after tool turns means the
                // stream ended without a proper terminal event — same abnormal
                // interruption as the no-tool exit above. Surface with content-aware
                // wording + Resume instead of the old bare "ended unexpectedly".
                if stopReason == nil {
                    logger.warning("Agent loop stopped: stream ended without stop reason")
                    if !toolEntries.isEmpty {
                        // [stream-drop-tool 12-03] 工具已跑完、结果已落盘，
                        // 终端事件却没到。以前条件带 toolEntries.isEmpty，
                        // 这一支被整个跳过：模型不补正文，用户只看到工具卡片
                        // 跑完就没了。结果还在，给她 Resume 继续。
                        messages[msgIdx].error = AppLocalized("The connection dropped after the tool ran — the result was saved but the model's reply is missing. Tap Resume to continue.")
                    } else if assistantText.isEmpty {
                        messages[msgIdx].error = AppLocalized("Response ended unexpectedly (no content received)")
                    } else {
                        messages[msgIdx].error = AppLocalized("The connection dropped — this reply may be incomplete. Tap Resume to continue.")
                    }
                    canResume = true
                }
                hitTurnLimit = false
                break
            }
        }

        // hitTurnLimit stays true only when the while-condition itself failed
        // — meaning the model kept producing tool calls for maxAgentTurns
        // iterations straight. Surface why we stopped + arm canResume so the
        // user can continue from here. Mirrors Android ChatViewModel.
        // finalizeAtTurnLimit. (Earlier draft used `turnCount >= max` which
        // false-positived: the `defer { turnCount += 1 }` runs even on break,
        // so a happy-path break on the final allowed iteration would inflate
        // turnCount to max and slap a fake "200 turns hit" error on every
        // ordinary completion — exactly the v1.4.0-dev bug user hit.)
        if hitTurnLimit, msgIdx >= 0, msgIdx < messages.count {
            logger.warning("⚠️ runAgentLoop hit maxAgentTurns=\(Self.maxAgentTurns) — finalizing as resumable")
            messages[msgIdx].error =
                "Stopped after \(Self.maxAgentTurns) agent turns to prevent runaway tool use. " +
                "The model kept calling tools without finishing — tap Resume to continue from here, " +
                "or send a new message to start over."
            canResume = true
        }

        // Store accumulated usage on the assistant message
        guard msgIdx < messages.count else { return }
        messages[msgIdx].isAwaitingModelResponse = false
        messages[msgIdx].usage = turnUsage

        // Safety net: force-close any tool blocks still stuck in non-terminal status.
        // This can happen when stream interruptions, retries, or edge cases leave
        // tool blocks in .streaming or .running without transitioning to success/failed/cancelled.
        for block in messages[msgIdx].blocks {
            switch block.toolStatus {
            case .streaming:
                // [T-ios-concurrent-toolcall-dup-id] PRIMARY SUSPECT for the
                // concurrent cancel-bubble bug: if outcome stitching drops an
                // entry, that block stays .streaming and lands here.
                logger.warning("[SafetyNet] force-closing .streaming → .cancelled toolUseId=\(block.toolUseId ?? "nil") kind=\(block.kind) content_len=\(block.content.count)")
                block.toolStatus = .cancelled
            case .running:
                logger.warning("[SafetyNet] force-closing .running → .cancelled toolUseId=\(block.toolUseId ?? "nil") kind=\(block.kind) content_len=\(block.content.count)")
                block.toolStatus = .cancelled
            default:
                break
            }
        }

        // Cache parsed MarkdownContent and NSAttributedString on completed text blocks
        // to avoid re-parsing and re-rendering on cell recycling / SwiftUI refreshes.
        for i in messages[msgIdx].blocks.indices {
            if case .text = messages[msgIdx].blocks[i].kind, !messages[msgIdx].blocks[i].content.isEmpty {
                messages[msgIdx].blocks[i].cachedMarkdown = MarkdownContent(prepareMarkdownForRender(messages[msgIdx].blocks[i].content))
                cacheAttributedString(for: messages[msgIdx].blocks[i])
            }
        }

        // [drawer-rewrite] Generate the one-line turn summary for the summary
        // row. Async; always writes message.turnSummary (AI text or fallback).
        generateTurnSummary(for: messages[msgIdx])

    }

    /// Builds the final NSAttributedString for a completed text block and stores it
    /// on the block. Must be called on the MainActor. No-op if content is empty.
    @MainActor
    func cacheAttributedString(for block: AssistantBlock) {
        guard !block.content.isEmpty else { return }
        // [T-ios-markdown-rerender-burst] Persist the parsed MarkdownContent back
        // onto the block, not just the rendered attributed string. Previously
        // this parsed `MarkdownContent(prepared)` to render the attributed
        // string but threw the parse away, leaving `block.cachedMarkdown` nil
        // for messages loaded from DB (loadSession calls this for every text
        // block). The SelectableMarkdownView render path then re-ran cmark on
        // EVERY updateUIView — and for table-containing messages (which
        // [TablePathFix] forces through fresh render, bypassing
        // cachedAttributedString) that re-parse fired 6–12× per scroll-decel
        // second, dropping 5–8 frames. Caching the parse makes the render path
        // hit `cachedContent` (skip re-parse) AND keys its content-hash off the
        // stable `blocks.hashValue` so the per-coordinator hash-skip can land.
        // No extra work: we were already computing this MarkdownContent here.
        let content = block.cachedMarkdown ?? MarkdownContent(prepareMarkdownForRender(block.content))
        block.cachedMarkdown = content
        block.cachedAttributedString = autoreleasepool {
            renderMarkdownBlocks(content.blocks, personaId: sessionPersonaId)
        }
    }

    @MainActor
    func setStreamingUIUpdatesSuspended(_ suspended: Bool) {
        guard streamingUIUpdatesSuspended != suspended else { return }
        // [T-ios-scroll-suspend-leak] Full lifecycle trace of every true↔false
        // transition. When UI/DB inconsistency is reported, this lets us see
        // whether a SUSPEND ever got a matching RESUME (the leak = a SUSPEND with
        // no RESUME before the session was switched away). `caller` is the direct
        // caller frame (scrollViewWillBeginDragging / scenePhase / openSession …).
        let caller = Thread.callStackSymbols.count > 1 ? Self.shortFrame(Thread.callStackSymbols[1]) : "?"
        logger.info("[SuspendState] \(suspended ? "SUSPEND" : "RESUME") sid=\(sessionId?.prefix(8).description ?? "nil") caller=\(caller)")
        if suspended {
            streamingUIUpdatesSuspended = true
        } else {
            // [T-ios-ui-blocks-lost-suspend-resume] Flush VM-side deferred text
            // FIRST so `messages` holds the freshest content, then clear the
            // flag + fire the resume hook so the Coordinator rebuilds any
            // snapshot it deferred during the suspend window.
            flushDeferredStreamingTextUpdateIfNeeded()
            clearStreamingUIUpdatesSuspended()
            // [T-ios-tool-status-desync] Republish so tool-status views
            // (FloatingToolBar, ToolStatusBar) pick up any toolBlocks /
            // tool_use mutations that landed while suspended. Without this,
            // @Published only fires on assignment — in-place mutations to
            // `messages` during the suspend window are invisible to
            // subscribers. Mirrors setSuspendedForTransition(false).
            objectWillChange.send()
        }
    }

    /// Gate UI invalidation while this vm is on the outgoing side of a
    /// session-switch. ContentView calls `setSuspendedForTransition(true)` on
    /// the previously-selected vm immediately before `selectedSessionId`
    /// flips, then schedules a `setSuspendedForTransition(false)` after a
    /// short delay so the next time the user comes back to this session the
    /// streaming UI catches up.
    /// See `transitionSuspended` doc-comment for the full crash motivation.
    @MainActor
    func setSuspendedForTransition(_ suspended: Bool) {
        guard transitionSuspended != suspended else { return }
        transitionSuspended = suspended
        // While transition-suspended, also keep the streaming text path in
        // defer mode. On resume, fall back to whatever explicit value the
        // scroll-suppression callers had requested (we conservatively clear,
        // since the most common case during a transition is no scroll).
        if suspended {
            streamingUIUpdatesSuspended = true
        } else {
            flushDeferredStreamingTextUpdateIfNeeded()
            // [T-ios-ui-blocks-lost-suspend-resume] Clear via the chokepoint so
            // the Coordinator's resume hook fires too (rebuilds any deferred
            // snapshot), in addition to the republish below.
            clearStreamingUIUpdatesSuspended()
            // Republish so the new (or returning) message-list binding picks
            // up the current `messages` snapshot — Published only fires on
            // assignment, so any mutations that occurred during suspend are
            // now reflected in `messages` but no subscriber has been notified.
            objectWillChange.send()
        }
    }

    @MainActor
    func setStreamingTextBlockContent(
        msgIdx: Int,
        blockIdx: Int,
        text: String,
        parsedMarkdown: MarkdownContent?,
        cacheAttributedString shouldCacheAttributedString: Bool,
        requestScroll: Bool
    ) {
        guard msgIdx >= 0, msgIdx < messages.count,
              blockIdx >= 0, blockIdx < messages[msgIdx].blocks.count else { return }
        let message = messages[msgIdx]
        let block = message.blocks[blockIdx]

        // Record the streaming flush into the hang-logger's ring buffer so
        // any main-thread stall that occurs during streaming is logged
        // together with the most recent on-screen content tail. Cheap: a
        // substring + struct push on a background queue. No-op when no
        // streaming session is currently active.
        StreamingHangLogger.shared.recordStreamingFlush(
            messageId: message.id,
            blockId: block.id,
            text: text,
            finalFlush: shouldCacheAttributedString
        )

        if streamingUIUpdatesSuspended {
            // [DIAG-SUSPEND] UI updates are suspended (e.g. tool detail sheet is presented).
            // If this is the FINAL flush (cacheAttributedString=true), the content will be
            // deferred until the sheet is dismissed. If the sheet never dismisses properly,
            // the cell stays empty.
            logger.info("[StreamText] DEFERRED — uiSuspended=true text len=\(text.count) cacheAttr=\(shouldCacheAttributedString) blockId=\(block.id)")
            let existing = deferredStreamingTextUpdates.first(where: {
                $0.messageId == message.id && $0.blockId == block.id
            })
            let mergedCacheFlag = shouldCacheAttributedString || (existing?.cacheAttributedString == true)
            let pending = DeferredStreamingTextUpdate(
                messageId: message.id,
                blockId: block.id,
                text: text,
                parsedMarkdown: parsedMarkdown,
                cacheAttributedString: mergedCacheFlag
            )
            if let existingIdx = deferredStreamingTextUpdates.firstIndex(where: {
                $0.messageId == message.id && $0.blockId == block.id
            }) {
                deferredStreamingTextUpdates[existingIdx] = pending
            } else {
                deferredStreamingTextUpdates.append(pending)
            }
            return
        }

        applyStreamingTextBlockContent(
            block,
            text: text,
            parsedMarkdown: parsedMarkdown,
            cacheAttributedString: shouldCacheAttributedString
        )
        if requestScroll && isNearBottom {
            scrollToBottomSignal.send()
        }
    }

    @MainActor
    private func applyStreamingTextBlockContent(
        _ block: AssistantBlock,
        text: String,
        parsedMarkdown: MarkdownContent?,
        cacheAttributedString shouldCacheAttributedString: Bool
    ) {
        let wasEmpty = block.content.isEmpty
        block.content = text
        if let parsedMarkdown {
            block.cachedMarkdown = parsedMarkdown
        } else if block.cachedMarkdown == nil {
            block.cachedMarkdown = MarkdownContent(prepareMarkdownForRender(text))
        }
        if shouldCacheAttributedString {
            cacheAttributedString(for: block)
        }
        // When content transitions from empty to non-empty, signal the collection
        // view to reconfigure the cell. UIHostingConfiguration doesn't always
        // trigger preferredLayoutAttributesFitting when the SwiftUI body changes
        // from emitting nothing (EmptyView) to emitting content — the cell can
        // stay at ~0 height indefinitely without this explicit nudge.
        if wasEmpty && !text.isEmpty,
           let message = messages.first(where: { $0.blocks.contains(where: { $0.id == block.id }) }) {
            let prefix = String(text.prefix(30))
            let blockIdx = message.blocks.firstIndex(where: { $0.id == block.id }) ?? -1
            let prevBlockKind: String = blockIdx > 0 ? "\(message.blocks[blockIdx - 1].kind)" : "none"
            logger.info("[TextDrift] empty→filled blockIdx=\(blockIdx) prevBlockKind=\(prevBlockKind) len=\(text.count) text=\"\(prefix)\"")
            blockContentFilledSignal.send((messageId: message.id, blockId: block.id))
        }
    }

    @MainActor
    private func flushDeferredStreamingTextUpdateIfNeeded() {
        guard !deferredStreamingTextUpdates.isEmpty else { return }
        let pendingUpdates = deferredStreamingTextUpdates
        deferredStreamingTextUpdates.removeAll()
        for pending in pendingUpdates {
            guard let message = messages.first(where: { $0.id == pending.messageId }),
                  let block = message.blocks.first(where: { $0.id == pending.blockId }) else { continue }
            applyStreamingTextBlockContent(
                block,
                text: pending.text,
                parsedMarkdown: pending.parsedMarkdown,
                cacheAttributedString: pending.cacheAttributedString
            )
        }
        if isNearBottom {
            scrollToBottomSignal.send()
        }
    }

    // MARK: - Slash Commands (stored state)
    // Method bodies live in AIChatViewModel+SlashCommands.swift; stored
    // properties must stay on the class itself (extensions can't add them).

    /// Set by the slash-command handler to ask the view to show the
    /// "Clear Chat?" confirmation alert. The view mirrors this into its
    /// local @State and resets the flag back to false on observation.
    @Published var clearChatConfirmRequested = false

    /// [slash-move] 斜杠命令 `/move` 的执行结果：请视图打开「移动到…」选择器。
    /// 和 clearChatConfirmRequested 一样，视图读到后立刻置回 false。
    @Published var moveToRequested = false

    /// Text saved before showing slash menu over existing input.
    /// When non-nil, the menu was opened via the "/" button while text existed —
    /// executing a command should restore this text instead of clearing it.
    var savedInputBeforeSlash: String?
    /// Caret offset saved alongside `savedInputBeforeSlash`.
    var savedCaretBeforeSlash: Int?

    // MARK: - File Mention (`@`) Menu

    /// Whether the `@`-file menu is visible.
    @Published var showMentionMenu = false
    /// Currently highlighted row index (-1 = none).
    @Published var mentionSelectedIndex: Int = -1
    /// Live filter extracted from the active `@<token>` in the input.
    @Published var mentionFilter: String = ""
    /// The `@` character's UTF-16 offset in `inputText` for the currently active trigger.
    /// Used to replace the token on selection. -1 when inactive.
    var mentionAnchor: Int = -1


    /// In-memory thinking level for sessions not yet persisted (no sessionId yet).
    /// nil = user hasn't explicitly set one; fall back to the default group's level.
    private var pendingThinkingLevel: ThinkingLevel?

    /// Set thinking level — persists if session exists, otherwise holds in memory.
    func setThinkingLevel(_ level: ThinkingLevel) {
        let maxLevel = resolveCurrentEntry()?.effectiveMaxThinkingLevel ?? .xhigh
        let clamped = level == .off ? level : min(level, maxLevel)
        if let sid = sessionId {
            var cfg = ProviderConfigStore.shared.inferenceConfig(for: sid) ?? SessionInferenceConfig()
            cfg.thinkingLevel = clamped
            ProviderConfigStore.shared.setInferenceConfig(cfg, for: sid)
        } else {
            pendingThinkingLevel = clamped
        }
        if !transitionSuspended { objectWillChange.send() }
    }

    /// Default thinking level inherited from the active default primary group, or .off.
    private var defaultGroupThinkingLevel: ThinkingLevel {
        let store = ProviderConfigStore.shared
        guard let groupId = store.defaultPrimaryGroupId,
              let group = store.group(for: groupId) else { return .off }
        return group.defaultThinkingLevel ?? .off
    }

    /// Current thinking level for this session.
    ///
    /// [T-ios-stale-thinking-level-display] The stored value can exceed the
    /// active model's current ceiling — e.g. a session/group config persisted
    /// `.ultra` (or `.max`) while a model's `effectiveMaxThinkingLevel` was higher,
    /// then the catalog cap was tightened (sol/terra .ultra→.max, etc.). The write
    /// path (`setThinkingLevel`) clamps, but a value persisted under a looser cap
    /// is never rewritten, so a raw read would surface a level the model no longer
    /// supports — the "is thinking…" pill would show "Ultra/极限" when the user's
    /// effective (and wire-sent) level is really "Max". Clamp on read so the
    /// displayed level always matches what will actually be requested (the request
    /// path re-clamps per-model too — AgentProvider: min(level, catalogMax)).
    var currentThinkingLevel: ThinkingLevel {
        let stored: ThinkingLevel = {
            if let sid = sessionId, let cfg = ProviderConfigStore.shared.inferenceConfig(for: sid) {
                return cfg.thinkingLevel
            }
            return pendingThinkingLevel ?? defaultGroupThinkingLevel
        }()
        guard stored.isEnabled else { return stored }
        guard let entry = resolveCurrentEntry() else { return min(stored, .xhigh) }
        let clamped = min(stored, entry.effectiveMaxThinkingLevel)
        // [T-thinking-levels-data-driven] The offered set can be SPARSE (a model
        // declaring ["high","max"] offers only High/Max), and a level persisted
        // before that was known — or carried over from another model — may not
        // be in it. Snap onto the nearest offered tier at or below, mirroring
        // `clampEffort`'s prefer-downgrade rule, so the pill and the checkmark
        // agree with the value actually sent.
        let levels = entry.selectableThinkingLevels
        guard !levels.isEmpty, !levels.contains(clamped) else { return clamped }
        return levels.last(where: { $0 <= clamped }) ?? levels[0]
    }

    /// Resolved thinking level for DISPLAY decisions (e.g. the reload gate),
    /// using the same fallback chain as the live request path:
    /// stored session config → pending level → group default.
    ///
    /// Deliberately NOT clamped to the current entry's ceiling, unlike
    /// `currentThinkingLevel`: historical thinking was produced under past
    /// entries, and the gate must not hide it just because the session
    /// currently sits on a non-reasoning entry (e.g. after a group
    /// fallback). The request path still clamps per-turn on read, so this
    /// changes display only, never what is sent to the model.
    func thinkingLevelForDisplay() -> ThinkingLevel {
        if let sid = sessionId, let cfg = ProviderConfigStore.shared.inferenceConfig(for: sid) {
            return cfg.thinkingLevel
        }
        return pendingThinkingLevel ?? defaultGroupThinkingLevel
    }

    /// Flush pending thinking level to the store once sessionId is available.
    /// Returns `true` if a user-chosen level was written, so the caller can
    /// keep the group-default seeding (createInitialBinding) from clobbering it.
    ///
    /// [T-first-msg-thinking-level-clobber] Note the `pending != .off` guard:
    /// `.off` is indistinguishable from "unset" in SessionInferenceConfig, so a
    /// user who explicitly picks Off before the first send still inherits the
    /// group default. That pre-existing limitation is unchanged here — this fix
    /// only stops a real (enabled) override from being overwritten.
    @discardableResult
    func flushPendingThinkingLevel() -> Bool {
        guard let pending = pendingThinkingLevel, pending != .off, let sid = sessionId else { return false }
        var cfg = ProviderConfigStore.shared.inferenceConfig(for: sid) ?? SessionInferenceConfig()
        cfg.thinkingLevel = pending
        ProviderConfigStore.shared.setInferenceConfig(cfg, for: sid)
        pendingThinkingLevel = nil
        return true
    }

    /// Append an ephemeral system info message (not sent to LLM).
    func appendSystemInfo(_ text: String, icon: String) {
        let msg = ChatMessage(role: .systemInfo, content: text)
        msg.systemIcon = icon
        messages.append(msg)
    }

}

enum LLMProviderError: LocalizedError {
    case noCredentials

    var errorDescription: String? {
        switch self {
        case .noCredentials: return "No API credentials available"
        }
    }
}

// MARK: - Persona context limit

extension AIChatViewModel {

    /// 从历史尾部取至多 `maxCount` 条，但只在「轮边界」切。
    ///
    /// 直接 `suffix(n)` 会把一轮切碎：assistant 的 tool_use 和紧随其后的
    /// tool_result 是分开的两条，切在中间上游必回 400。这里从 n 开始往后
    /// 找第一条 user 消息，从它开始保留——宁可少几条，也不送半轮。
    /// 找不到 user 边界（全是 assistant，例如某段纯续写）时退回原样保留
    /// 尾部，不再二次尝试。
    static func safeContextSuffix(_ history: [AgentMessage], maxCount: Int) -> [AgentMessage] {
        guard maxCount > 0, history.count > maxCount else { return history }
        var start = history.count - maxCount
        // 往后推到最近的一轮真正的起点。
        // [T-persona-slice-toolresult] `role == .user` 不等于「一轮开始」：工具
        // 结果也是 user role 的消息（见 cancel 分支的注释「history already
        // ends with tool_result (user role)」）。切在它上面，对应的 tool_use
        // 在刚被切掉的 assistant 里，上游收到孤儿 tool_result 就是确定性 400。
        // 所以要求这条 user 消息不带 toolResult part。
        var found = false
        while start < history.count {
            let entry = history[start]
            if entry.role == .user,
               !entry.parts.contains(where: { if case .toolResult = $0 { return true }; return false }) {
                found = true
                break
            }
            start += 1
        }
        guard found else {
            // 整段都是工具往返（极端的纯续写场景）——保尾部，交给上游判断。
            return Array(history.suffix(maxCount))
        }
        return Array(history[start...])
    }
}

// MARK: - Persona context limit

extension AIChatViewModel {

    /// 人设级上下文条数限制。抽成方法是因为三处都要用：主请求、autoRetry、
    /// group fallback。原来只包了主路径，重试和回退送的是未裁剪的完整历史
    /// ——用户以为限制生效了，实际换个模型重试就绕过去了。
    func applyPersonaContextLimit(_ history: [AgentMessage]) -> [AgentMessage] {
        // ［persona］人设未知时不限流（直接返回完整历史），绝不拿全局当前
        // 人设的条数限制顶替。
        guard let pid = sessionPersonaId,
              let activeP = PersonaStore.shared.personas.first(where: { $0.id == pid }),
              activeP.limitContextMessages, activeP.contextMessageSize > 0,
              history.count > activeP.contextMessageSize else { return history }
        return Self.safeContextSuffix(history, maxCount: activeP.contextMessageSize)
    }
}
