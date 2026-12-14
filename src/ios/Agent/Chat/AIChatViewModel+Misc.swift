import Foundation
import UIKit

private let logger = AppLogger(category: "AIChatVM")

// MARK: - Kernel Boot + Prompt Queue + Minis paths + Dynamic Max Tokens

extension AIChatViewModel {

    // MARK: - Kernel Boot

    /// [P-05] 内核启动失败后重试。失败页原来一个按钮都没有，只能退出 App。
    /// 先把状态退回 notBooted（ensureKernelBooted 只在 notBooted 时动），
    /// 再走同一条启动链。内核若已经 boot 到一半，bootWithRootPath 会自己返回错误。
    func retryKernelBoot() {
        guard case .failed = kernelStatus else { return }
        logger.info("[KernelBoot] retry requested by user")
        kernelStatus = .notBooted
        ensureKernelBooted()
    }

    func ensureKernelBooted() {
        guard kernelStatus == .notBooted else { return }
        kernelStatus = .booting

        Task {
            let bootStart = CFAbsoluteTimeGetCurrent()
            do {
                if !ISHKernel.shared.isBooted {
                    let installStart = CFAbsoluteTimeGetCurrent()
                    try RootfsManager.shared.installIfNeeded()
                    let installElapsed = (CFAbsoluteTimeGetCurrent() - installStart) * 1000
                    logger.info("[KernelBoot] installIfNeeded: \(String(format: "%.1f", installElapsed))ms")

                    // [T-ish-meta-dead-entry-reconcile] 内核启动前先跟磁盘对一遍账：
                    // 登记表里记着、data/ 下已经没有的路径（死条目）会让 guest 里
                    // mkdir 报 File exists、rm 报 No such file，模型只能自己绕。
                    // 放在 boot 之前是因为此刻 meta.db 没有被别的 sqlite 连接占着。
                    let reconcileStart = CFAbsoluteTimeGetCurrent()
                    let pruned = RootfsManager.shared.reconcileFakefsDeadEntries()
                    let reconcileMs = (CFAbsoluteTimeGetCurrent() - reconcileStart) * 1000
                    logger.info("[KernelBoot] meta.db reconcile: \(pruned) dead entries pruned in \(String(format: "%.1f", reconcileMs))ms")

                    // ［persona］旧版审计账本是所有人平铺在一个文件里，任何会话
                    // 都能读到别人的命令和输出摘要。这里按 session 回查人设，
                    // 把旧账拆进各自的目录；查不到人设的封存进隔离区，不发给
                    // 任何人。读文件和拆账都在后台任务里跑，别卡启动。
                    let migration = await ShellAuditLog.shared.migrateLegacyIfNeeded()
                    if migration.moved > 0 || migration.sealed > 0 || !migration.failedFiles.isEmpty {
                        logger.info("[Audit] legacy migration: \(migration.summary); failed files: \(migration.failedFiles.count)")
                    }

                    let kernelStart = CFAbsoluteTimeGetCurrent()
                    let rootPath = RootfsManager.shared.rootfsPath.path
                    let err = ISHKernel.shared.boot(withRootPath: rootPath)
                    let kernelElapsed = (CFAbsoluteTimeGetCurrent() - kernelStart) * 1000
                    logger.info("[KernelBoot] kernel boot call: \(String(format: "%.1f", kernelElapsed))ms")
                    if err < 0 {
                        kernelStatus = .failed("Kernel boot failed: \(err)")
                        return
                    }

                    // Install per-session path-translate hook. Must run
                    // before any session task is spawned so the first
                    // /var/minis/* access already routes correctly.
                    MinisFsRouter.shared.installHook()
                }
                RootfsManager.shared.applyDefaultMountOverlay()
                Task { @MainActor in MirrorSpeedTestViewModel.shared.autoDetectOnceIfNeeded() }
                kernelStatus = .booted
                let totalElapsed = (CFAbsoluteTimeGetCurrent() - bootStart) * 1000
                logger.info("[KernelBoot] TOTAL: \(String(format: "%.1f", totalElapsed))ms")
            } catch {
                kernelStatus = .failed(error.localizedDescription)
                logger.error("[KernelBoot] error: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Prompt Queue

    /// Queue the current input text as a prompt to be injected into the running agent loop.
    /// The message immediately appears in the chat with a dashed border (isQueued=true).
    ///
    /// - Parameter overrideText: when non-nil, this text is queued INSTEAD of the
    ///   composer's `inputText`, and the composer draft is left untouched — the
    ///   same split `send(overrideText:)` makes for programmatic prompts.
    ///   Used by `sendSticker` so a sticker tap while generating queues just
    ///   the sticker without eating a half-written draft.
    func enqueuePrompt(overrideText: String? = nil) {
        // [T-ios-photo-pick-placeholder] Drop any non-ready attachments before
        // snapshotting: a still-loading placeholder's bytes would be discarded
        // once it leaves `attachments` (finalize*Placeholder only looks there)
        // and a failed chip has no file at all, so only fully-loaded files may
        // enter the queue. Mirrors the pruning send() applies at entry.
        // An override enqueue carries no attachments: the composer's staged
        // chips belong to the user, not to the queued text.
        if overrideText == nil {
            attachments.removeAll { $0.loadState != .ready }
        }
        var text = (overrideText ?? inputText).trimmingCharacters(in: .whitespacesAndNewlines)
        // [sticker-inline 12-03] 输入栏挂着的贴纸跟正文一起排队。
        if overrideText == nil {
            text = consumePendingSticker(text)
        }
        guard !text.isEmpty || !attachments.isEmpty, isProcessing else {
            // [S23] Mirror image of send()'s fallback: an enqueue attempt while
            // NOT generating must not silently vanish — send it instead. The
            // guard in send() passes in this state (!isProcessing), so this
            // cannot bounce back there. (An empty enqueue still drops: there is
            // nothing to send.)
            if !isProcessing, (!text.isEmpty || !attachments.isEmpty) {
                send(overrideText: overrideText)
            }
            return
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let pendingAttachments = overrideText == nil ? attachments : []
        // [sticker-double-tap 12-03] 贴纸托盘连点两下：第一下空闲走 send()，
        // 第二下 isProcessing 已为 true 走到这里，同一句又排一次队。
        // 同文同附件、1 秒内的重复入队直接吞掉。
        if let last = promptQueue.last,
           last.text == text,
           last.attachments.count == pendingAttachments.count,
           Date().timeIntervalSince(last.timestamp) < 1.0 {
            logger.info("⏭️ enqueuePrompt: duplicate within 1s dropped")
            return
        }
        let prompt = QueuedPrompt(text: text, attachments: pendingAttachments)
        promptQueue.append(prompt)
        // Show in chat immediately with queued styling
        let chatMsg = ChatMessage(role: .user, content: text, isQueued: true)
        chatMsg.queuedPromptId = prompt.id
        chatMsg.inputAttachments = pendingAttachments
        messages.append(chatMsg)
        // [用户发送必跳底] 排队也是用户发送：append 之后再发信号，必跳底。
        // 程序化排队（overrideText）不算用户动作，仍尊重浏览态。
        if overrideText == nil {
            userSentScrollSignal.send()
        } else {
            scrollToBottomSignal.send()
        }
        // [S1-fix] An override enqueue leaves the composer entirely alone.
        if overrideText == nil {
            inputText = ""
            attachments = []
        }
        logger.info("Enqueued prompt (\(text.count)ch, \(pendingAttachments.count) attachments), queue size=\(self.promptQueue.count)")
        // [T-ios-queued-candidate-not-onscreen] Log the queued candidate text
        // (prefix 100) + a queue/messages snapshot so we can later correlate a
        // queued send against whether it ever rendered.
        logger.info("📋[QueueDiag] ENQUEUE candidate id=\(prompt.id.uuidString.prefix(8)) text(prefix100)=\"\(text.prefix(100))\"")
        dumpQueueSnapshot("after-enqueue")
    }

    /// Remove a queued prompt by ID and its corresponding chat message.
    func removeQueuedPrompt(id: UUID) {
        promptQueue.removeAll { $0.id == id }
        messages.removeAll { $0.queuedPromptId == id }
    }

    /// Withdraw a queued message from the chat before it gets injected into the agent loop.
    func withdrawQueuedMessage(_ messageId: UUID) {
        guard let msg = messages.first(where: { $0.id == messageId }), msg.isQueued,
              let promptId = msg.queuedPromptId else { return }
        promptQueue.removeAll { $0.id == promptId }
        messages.removeAll { $0.id == messageId }
        logger.info("Withdrew queued message, queue size=\(self.promptQueue.count)")
    }

    // MARK: - /var/minis/ Shared Directory
    //
    // Unified bidirectional file area between iOS and iSH:
    //   /var/minis/attachments/  — screenshots, images, media
    //   /var/minis/offloads/     — large tool outputs (migrated from /var/offloads/)
    //   /var/minis/workspace/    — general session working area
    //
    // Persistent storage: Library/MinisChat/minis/<sessionId>/{attachments,offloads,workspace}/
    // iSH-visible path:   /var/minis/{attachments,offloads,workspace}/  (session-unaware)
    //
    // On session load/switch, the current session's files are synced into the
    // iSH-visible directory so the model and shell commands always see /var/minis/.

    nonisolated static let minisLinuxBaseDir = "/var/minis"
    nonisolated static let minisAttachmentsLinuxDir = "/var/minis/attachments"
    nonisolated static let minisOffloadsLinuxDir = "/var/minis/offloads"
    nonisolated static let minisWorkspaceLinuxDir = "/var/minis/workspace"
    nonisolated static let minisBrowserLinuxDir = "/var/minis/browser"
    nonisolated static let minisMemoryLinuxDir = "/var/minis/memory"
    nonisolated static let minisSkillsLinuxDir = "/var/minis/skills"
    nonisolated static let minisSharedLinuxDir = "/var/minis/shared"
    nonisolated static let minisMcpServersLinuxDir = "/var/minis/mcp-servers"
    nonisolated static let minisStickersLinuxDir = "/var/minis/stickers"
    nonisolated static let minisPersonasLinuxDir = "/var/minis/personas"

    /// iOS persistent base for all minis data (Library/MinisChat/minis/).
    nonisolated static var minisPersistentBase: URL {
        let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
        return lib.appendingPathComponent("MinisChat/minis", isDirectory: true)
    }

    /// Persistent storage directory for a specific session's offloads.
    nonisolated static func minisOffloadsPersistentDir(for sid: String) -> URL {
        minisPersistentBase.appendingPathComponent(sid, isDirectory: true)
            .appendingPathComponent("offloads", isDirectory: true)
    }

    /// Persistent storage directory for a specific session's attachments.
    nonisolated static func minisAttachmentsPersistentDir(for sid: String) -> URL {
        minisPersistentBase.appendingPathComponent(sid, isDirectory: true)
            .appendingPathComponent("attachments", isDirectory: true)
    }

    /// Persistent storage directory for a specific session's uploaded attachments.
    static func minisUploadsDir(for sid: String) -> URL {
        minisAttachmentsPersistentDir(for: sid)
            .appendingPathComponent("uploads", isDirectory: true)
    }

    /// Downsample a freshly-captured `UIImage` (e.g. from the built-in camera)
    /// and encode it as JPEG. Unlike `resizedImageData(_:maxLongEdge:)` this
    /// ALWAYS re-encodes — the camera hands us a full-resolution UIImage
    /// (~12MP on recent iPhones), and saving it via `pngData()` /
    /// `jpegData(compressionQuality: 1.0)` produced 15–25 MB files
    /// (GH#33 / #565). Capping the long edge and using a normal JPEG quality
    /// brings a single photo down to ~1–3 MB while keeping it legible, matching
    /// what photo-library / screenshot attachments already weigh. If the image
    /// is already at/under `maxLongEdge` we skip the resize but still JPEG-encode.
    /// Returns nil only if the image has no backing `cgImage`.
    static func downsampledCameraJPEG(_ image: UIImage,
                                      maxLongEdge: CGFloat = 2560,
                                      quality: CGFloat = 0.82) -> Data? {
        guard image.cgImage != nil else {
            // No pixel buffer to measure — fall back to a plain JPEG encode so
            // we never silently drop the capture.
            return image.jpegData(compressionQuality: quality)
        }
        let pixelW = image.size.width * image.scale
        let pixelH = image.size.height * image.scale
        let longest = max(pixelW, pixelH)
        guard longest > maxLongEdge else {
            // Already small enough — just compress, don't upscale.
            return image.jpegData(compressionQuality: quality)
        }
        let scale = maxLongEdge / longest
        let newSize = CGSize(width: (pixelW * scale).rounded(), height: (pixelH * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: newSize)) }
        return resized.jpegData(compressionQuality: quality)
    }

    /// Resize image so its longest edge is at most `maxLongEdge` pixels.
    /// Returns nil if the image is already within bounds.
    static func resizedImageData(_ data: Data, maxLongEdge: CGFloat = 2000) -> Data? {
        guard let image = UIImage(data: data), image.cgImage != nil else { return nil }
        let pixelW = image.size.width * image.scale
        let pixelH = image.size.height * image.scale
        let longest = max(pixelW, pixelH)
        guard longest > maxLongEdge else { return nil }
        let scale = maxLongEdge / longest
        let newSize = CGSize(width: pixelW * scale, height: pixelH * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: newSize)) }
        return resized.jpegData(compressionQuality: 0.85)
    }

    /// Encode an image into a JPEG that fits under `targetMaxBytes`, falling
    /// back through progressively smaller max-edges and lower JPEG qualities.
    /// Returns the smallest acceptable encoding plus the mime type ("image/jpeg").
    /// When the input is already under target, returns the input data verbatim.
    /// When even the most aggressive pass still exceeds target, returns the
    /// best (smallest) encoding we managed — caller decides whether to drop
    /// the image or send it anyway. T-imgsize-13b7d81c.
    static func compressedImageDataUnderBudget(
        _ data: Data,
        targetMaxBytes: Int
    ) -> (data: Data, didCompress: Bool) {
        guard data.count > targetMaxBytes else { return (data, false) }
        // Re-encode passes ordered most-permissive → most-aggressive. Each
        // pass starts from the ORIGINAL bytes so we never compound JPEG
        // artifacts by re-encoding an already-encoded encoding.
        let passes: [(maxEdge: CGFloat, quality: CGFloat)] = [
            (2000, 0.80),
            (1600, 0.75),
            (1280, 0.70),
            (1024, 0.65),
            (800,  0.55),
            (640,  0.45),
        ]
        var best: Data = data
        for (edge, q) in passes {
            guard let encoded = jpegEncode(data, maxLongEdge: edge, quality: q) else { continue }
            if encoded.count < best.count { best = encoded }
            if encoded.count <= targetMaxBytes { return (encoded, true) }
        }
        return (best, true)
    }

    // MARK: - Dynamic Max Tokens

    /// Effective context window for the given model, respecting the bound
    /// group's context-limit override. The slider's "Unlimited" stop stores
    /// `Int.max` as a sentinel meaning "no override — use whatever the model
    /// declares natively". This keeps the slider visible (toggle stays ON,
    /// slider at the rightmost stop) without leaking Int.max as a real ceiling.
    ///
    /// The group limit is read LIVE from the store on every call — it used to
    /// be mirrored into an in-memory `activeContextLimitTokens` that was only
    /// refreshed on model/group re-bind, so editing the group's limit (or the
    /// model's context window) with a session open kept judging capacity by
    /// the stale mirror until the user re-picked the model. One live lookup
    /// (binding + group) per capacity check is cheap and always current.
    func effectiveContextWindow(for model: LLMModel) -> Int {
        resolvedContextWindow(for: model).window
    }

    /// [T-user-cap] 窗口 + 这个窗口是不是用户设的。
    ///
    /// 两件事必须一起返回：算阈值的要用 `isUserCap` 走百分比，算余量的要
    /// `window`。分开成两个函数就会出现"阈值按用户上限算、余量按模型原生
    /// 算"这种自相矛盾的组合。
    ///
    /// isUserCap 只在用户设的上限**真的小于**模型原生窗口时为真：给 128K
    /// 模型设 200K 不是限制，是写错了，按原生窗口算。
    func resolvedContextWindow(for model: LLMModel) -> (window: Int, isUserCap: Bool) {
        Self.resolveWindow(native: model.contextWindowTokens, groupLimit: activeGroupContextLimit())
    }

    /// [Phase 0] Pure window resolution, extracted so it can be pinned by a
    /// test (the instance method reads the live group limit from the store).
    ///
    /// A group-limit override that exceeds the model's native window is a
    /// misconfiguration, not a bigger window — the model cannot take more
    /// than native. Before this fix the override was returned unclamped, so
    /// her DeepSeek entry (native 198K, group limit 200K) showed a 200K
    /// window on the usage sheet while the model can only take 198K.
    /// Only the above-native case changes; a real cap below native and the
    /// no-limit case behave exactly as before.
    static func resolveWindow(native: Int, groupLimit: Int?) -> (window: Int, isUserCap: Bool) {
        guard let limit = groupLimit, limit < Int.max else { return (native, false) }
        if limit < native { return (limit, true) }
        return (native, false)
    }

    /// The bound group's context-limit override for the current session, or nil
    /// when the session is bound to a direct entry / has no binding / the group
    /// has no limit configured.
    private func activeGroupContextLimit() -> Int? {
        guard let sid = sessionId,
              let binding = ProviderConfigStore.shared.binding(for: sid),
              case .group(let gid, _) = binding.primarySource,
              let group = ProviderConfigStore.shared.group(for: gid) else { return nil }
        return group.contextLimitTokens
    }

    /// Hard ceiling on max_tokens we ever send to a provider, regardless of
    /// what the model itself claims. Some models advertise very large output
    /// windows; this bounds a single turn so it can't run away and burn the
    /// whole context budget. The final effective limit is
    /// min(globalMaxTokensCeiling, contextWindow - used, modelMaxTokens).
    ///
    /// Raised 64K → 128K: newer models (and the number-budget thinking tiers
    /// whose budget is carved out of max_tokens — Anthropic legacy high/xhigh/
    /// max, Qwen) were being clipped at 64K, squeezing high-effort thinking.
    static let globalMaxTokensCeiling: Int = 128_000

    /// Compute max output tokens that fits within the remaining context window.
    /// Returns `min(provider.defaultMaxTokens, contextWindow - inputTokens)`, floored at 1024.
    /// `lastContextTokens` is the API-reported input token count from the last call;
    /// when 0 (first call in a turn), falls back to char-based estimate.
    func dynamicMaxTokens(provider: any AgentProvider, model: LLMModel, lastContextTokens: Int = 0) -> Int {
        // Upper bound: prefer the user's configured value on this model.
        //
        // `model.maxOutputTokens` already combines `ModelEntry.baseModel.maxOutputTokens`
        // (API truth, may be nil) with `ModelEntry.overrides.maxOutputTokens` (user edit
        // in the model detail view). If the user set an override, it wins here —
        // previously this function only looked at `provider.defaultMaxTokens` and
        // silently ignored the override, which was the bug that made tiny per-model
        // limits have no effect on the actual request body.
        //
        // Fall back to provider.defaultMaxTokens only when neither the API nor the user
        // gave us a model-specific cap.
        //
        // Then clamp by the global ceiling so a model claiming 200K output never
        // actually causes us to request 200K.
        // ［persona］人设未知时不取任何人设的 token 上限（回退模型/服务商
        // 默认），绝不拿全局当前人设的上限顶替。
        let personaMaxTokens = sessionPersonaId.flatMap { pid in PersonaStore.shared.personas.first(where: { $0.id == pid })?.maxTokens }
        let modelOrProvider = personaMaxTokens ?? model.maxOutputTokens ?? provider.defaultMaxTokens
        let upperBound = min(Self.globalMaxTokensCeiling, modelOrProvider)

        let contextWindow = effectiveContextWindow(for: model)
        guard contextWindow > 0 else { return upperBound }

        let inputTokens = lastContextTokens > 0 ? lastContextTokens : estimateContextTokens()
        let remaining = contextWindow - inputTokens

        // Floor: originally a fixed 1024, to guarantee enough room for a useful reply
        // when the context window is nearly full. If the user deliberately set a tiny
        // upper bound (e.g. 32 to test something), respect it — cap the floor to the
        // upper bound so we never inflate a deliberately small value.
        let floor = min(1024, upperBound)
        let clamped = max(remaining, floor)
        let result = min(upperBound, clamped)

        if result != upperBound {
            logger.info("📐 dynamicMaxTokens: \(result) (upperBound \(upperBound), remaining \(remaining), floor \(floor), window \(contextWindow), input \(inputTokens))")
        }
        // [T-maxtokens-override-receipt] One line per computation naming the
        // SOURCE of the upper bound. Field reports of "I changed Max Output
        // Tokens and the request still says 16384" have two very different
        // causes — the override never reaching this computation (code bug) vs
        // the user editing a different entry than the one the session is
        // bound to (data/UX issue). The 2026-07-21 audit traced every request
        // path (group loop, auto-retry, reminder/retry call sites) to
        // entry-merged models, so src=model here with the expected value
        // proves the chain; src=providerDefault on a model the user "edited"
        // means the bound entry has no override — check WHICH entry they edited.
        logger.info("📐 maxTokens=\(result) src=\(model.maxOutputTokens != nil ? "model(\(model.maxOutputTokens!))" : "providerDefault(\(provider.defaultMaxTokens))") ceiling=\(Self.globalMaxTokensCeiling) model=\(model.id)")
        return result
    }

}
