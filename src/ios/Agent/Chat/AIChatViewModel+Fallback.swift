import Foundation

private let logger = AppLogger(category: "AIChatVM")

// MARK: - Auto-Retry + Group-Level Fallback

extension AIChatViewModel {

    // MARK: - Auto-Retry on Network Errors

    static let retryDelays = [3, 5, 10, 15, 30]

    /// Throttle ladder ([T-throttle-retry 10-19]). Upstream account pools
    /// (WorkBuddy via our own gateway) cool a rate-limited account for
    /// minutes, and the whole pool can be mid-cooldown at once — the old
    /// 63-second budget expired right in the middle of that window, so every
    /// throttle became a 重试 she had to tap. Ten steps ≈ 4.5 minutes covers
    /// a full cooldown cycle; the countdown UI and the stop button stay the
    /// escape hatches.
    static let throttleRetryDelays = [3, 5, 10, 15, 30, 30, 45, 45, 60, 60]

    /// Which ladder a given failure runs on. Evaluated per failure, so an
    /// error that starts as a network blip and turns into a 429 upgrades
    /// itself to the long budget.
    static func retryLadder(for error: Error?) -> [Int] {
        (error as? LLMError)?.isThrottle == true ? throttleRetryDelays : retryDelays
    }

    /// [T-kelivo-retry 09-10] Exponential backoff with ±20% jitter, capped —
    /// kelivo's retry_policy thinking: fixed ladders make concurrent clients
    /// retry in lockstep and hammer the provider again; jitter spreads them.
    static func backoffDelay(attemptIndex: Int, retryAfterHint: Double?, ladder: [Int] = retryDelays) -> Int {
        // Honour the server's Retry-After for the FIRST retry when present.
        if attemptIndex == 0, let hint = retryAfterHint { return Int(max(1, min(60, hint))) }
        let base: Double = Double(ladder[min(attemptIndex, ladder.count - 1)])
        let jitter = 0.8 + Double.random(in: 0...0.4)  // ±20%
        return Int(max(1, base * jitter))
    }

    /// [T-kelivo-retry 09-10] kelivo-style error text triage: stop keywords
    /// (billing/quota/auth) must NEVER be retried — they surface immediately
    /// so she sees the real problem instead of five countdowns first.
    static let retryStopKeywords = [
        "余额", "不足", "额度", "欠费", "expired", "insufficient", "quota",
        "invalid api key", "unauthorized", "permission denied",
    ]
    static func isStopKeywordError(_ error: Error) -> Bool {
        let desc = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        let lower = desc.lowercased()
        return retryStopKeywords.contains { lower.contains($0) }
    }

    /// Retries a stream open on retryable errors with a countdown ladder.
    /// `onStreamProvider` — when given, called with the provider instance
    /// that is about to open each attempt (see [S21] below): the model may
    /// have changed during the countdown rebuild, so the driving instance
    /// is not necessarily the one the caller handed in.
    func streamWithAutoRetry(
        provider initialProvider: any AgentProvider,
        messages: [AgentMessage],
        systemPrompt: String?,
        tools: [AgentToolDefinition],
        maxTokens: Int,
        chatMessage: ChatMessage?,
        onStreamProvider: ((any AgentProvider) -> Void)? = nil
    ) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        var lastError: Error?
        var currentProvider = initialProvider
        // Ladder is re-read after every failure (see `retryLadder`), so the
        // loop bound is a while, not a fixed range.
        var ladder = Self.retryDelays
        var attempt = 0
        while attempt <= ladder.count {
            if attempt > 0 {
                let delay = Self.backoffDelay(
                    attemptIndex: attempt - 1,
                    retryAfterHint: (lastError as? LLMError)?.retryAfterHint,
                    ladder: ladder
                )
                self.autoRetryAttempt = attempt
                self.autoRetryBudget = ladder.count
                // Show the network error on the message during countdown
                if let lastError {
                    let desc = (lastError as? LocalizedError)?.errorDescription ?? String(describing: lastError)
                    // [API-10] Same plain-language triage as the final error.
                    chatMessage?.error = Self.friendlyErrorMessage(desc)
                }
                // [T-retry-log-sheet] 每等一次记一条，梯子长度用这次实际用的。
                RetryLogStore.shared.record(RetryLogEvent(
                    kind: .autoRetry,
                    attempt: attempt, maxAttempts: ladder.count, delaySeconds: delay,
                    reason: lastError.map(Self.retryLogReason) ?? "",
                    model: retryLogModelLabel(entryId: resolveCurrentEntry()?.id)
                ), key: retryLogKey)
                for remaining in stride(from: delay, through: 1, by: -1) {
                    self.autoRetryCountdown = remaining
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    try Task.checkCancellation()
                }
                self.autoRetryCountdown = 0
                chatMessage?.error = nil

                // Re-read current model binding — user may have switched models during countdown
                if let entry = resolveCurrentEntry() {
                    let newProvider = await makeAgentProvider(for: entry)
                    if newProvider.model.id != currentProvider.model.id {
                        logger.info("🔄 Retry: model changed during countdown \(currentProvider.model.id) → \(newProvider.model.id)")
                        currentProvider = newProvider
                    }
                }
            }
            do {
                var thinkLvl = sessionId.flatMap { ProviderConfigStore.shared.inferenceConfig(for: $0)?.thinkingLevel } ?? .off
                // [T-fallback-thinking-preclamp] Clamp to the CURRENT entry's
                // effective max BEFORE building the request — the session's
                // persisted level may exceed what this (possibly re-resolved)
                // model accepts, and the protocol-extension clamp only knows
                // the catalog max, not the entry-level override.
                if let entry = resolveCurrentEntry() {
                    thinkLvl = min(thinkLvl, entry.effectiveMaxThinkingLevel)
                }
                // [S21] Stash the instance that is about to drive this
                // attempt, so cancel() aborts the right registry — the
                // model may have changed during the countdown rebuild above,
                // and `currentProvider` is then a different object from the
                // one the caller stashed.
                // [T-provider-live-check] 这条梯子只在一家身上重发，没地方可去；
                // 供应商已经被删/停用就直接给原因，外面有组的话会接着换下一家。
                if let hit = providerProblem(forEntryId: resolveCurrentEntry()?.id) {
                    let msg: String
                    switch hit.problem {
                    case .removed:
                        msg = AppLocalized("The provider \(hit.label) was removed, so this model can no longer be used. Choose another model to continue.")
                    case .disabled:
                        msg = AppLocalized("The provider \(hit.label) is disabled, so this model cannot be used. Enable it in Settings or choose another model to continue.")
                    }
                    throw LLMError.providerError(message: msg)
                }
                onStreamProvider?(currentProvider)
                let stream = try await currentProvider.streamAgentMessage(
                    messages: messages,
                    systemPrompt: systemPrompt,
                    tools: tools,
                    maxTokens: maxTokens,
                    thinkingLevel: thinkLvl
                )
                if attempt > 0 {
                    RetryLogStore.shared.resolvePending(key: retryLogKey, outcome: .succeeded, kind: .autoRetry)
                }
                self.autoRetryAttempt = 0
                self.autoRetryBudget = 0
                return stream
            } catch let error as LLMError where error.isRetryable && !Self.isStopKeywordError(error) {
                lastError = error
                ladder = Self.retryLadder(for: error)
                attempt += 1
                continue
            } catch {
                self.autoRetryAttempt = 0
                self.autoRetryBudget = 0
                if attempt > 0 {
                    RetryLogStore.shared.resolvePending(key: retryLogKey, outcome: .failed, kind: .autoRetry)
                }
                throw error
            }
        }
        self.autoRetryAttempt = 0
        self.autoRetryBudget = 0
        RetryLogStore.shared.resolvePending(key: retryLogKey, outcome: .failed, kind: .autoRetry)
        throw lastError!
    }


    // MARK: - Group-Level Fallback

    /// [IMG-2b] Heuristic: does this error read like the provider rejected
    /// the request over an IMAGE payload (bad format, dimension/size limit,
    /// payload too large)? Deliberately conservative — the strip-retry it
    /// gates costs the turn its images, so phrases stay image-specific
    /// rather than matching any 400. Provider wordings covered: Anthropic
    /// ("image exceeds size limit", "Could not process image",
    /// media_type mismatches), OpenAI ("Invalid image", "image_url" errors),
    /// Gemini ("image" rejections), and relay size phrases that ride along
    /// with an image token.
    /// [AI-P2-2] A bare "413" is deliberately NOT matched on its own:
    /// plain-text over-limit rejections (context length, oversized text)
    /// also surface as HTTP 413, and matching them would strip the user's
    /// images for a problem stripping can't fix. 413 only counts when an
    /// image-ish token is present in the same message (e.g. Anthropic's
    /// "image content" 413 wording) — those are caught by the image
    /// needles above.
    static func errorImplicatesImagePayload(_ error: Error) -> Bool {
        let text = ((error as? LLMError)?.fallbackReason ?? error.localizedDescription).lowercased()
        let needles = [
            "image", "media_type", "media type",
            "payload too large", "request too large", "too many images",
        ]
        return needles.contains { text.contains($0) }
    }

    /// [API-9] Heuristic: does this error read like the provider rejected a
    /// thinking/reasoning PARAMETER it doesn't know — as opposed to a bad
    /// value, an auth failure, or a quota stop? Deliberately requires BOTH a
    /// thinking-ish token AND a rejection-ish token (or the verbatim
    /// `enable_thinking` name), so ordinary 400s (context length, content
    /// policy, malformed messages) never trigger the strip-retry. Wording
    /// covered: OpenAI-style validators ("Unknown parameter:
    /// 'enable_thinking'", "Additional properties are not allowed"),
    /// Anthropic ("thinking: Extra inputs are not permitted"), Gemini
    /// ("Unknown name \"thinkingConfig\""), and relay paraphrases.
    static func errorImplicatesUnknownThinkingParam(_ error: Error) -> Bool {
        let text = ((error as? LLMError)?.errorDescription ?? error.localizedDescription).lowercased()
        if text.contains("enable_thinking") { return true }
        let thinkingTokens = ["thinking", "reasoning_effort", "reasoning effort", "reasoning"]
        let rejectionTokens = [
            "unknown", "unrecognized", "unrecognised", "unsupported",
            "not allowed", "not permitted", "extra inputs", "additional properties",
            "invalid parameter", "invalid argument",
            // [thinking-blocks] Mistral rejects per-model, not per-parameter:
            //   "reasoning_effort is not enabled for this model"
            //   "reasoning_effort low is not supported for this model"
            // Both mean "strip it and retry", exactly like the unknown-param case.
            // Phrase-scoped on purpose: bare "not supported" would also match
            // unrelated capability complaints and cost the turn its thinking.
            "not enabled for this model", "not supported for this model",
        ]
        // [T-thinking-auto] 有的端点不说"不认识"，它直接报允许哪几档：
        //   "reasoning_effort low is not supported for this model, supported values: [high, none]"
        // 这同样是"参数不对、剥掉重试就能跑"，必须自愈，否则整轮直接报错。
        if text.contains("reasoning_effort") && text.contains("supported values") { return true }
        return thinkingTokens.contains { text.contains($0) }
            && rejectionTokens.contains { text.contains($0) }
    }

    /// Resolve the entry and open a stream. This is the entry point for EVERY
    /// LLM request in the agent loop — it tries the current entry first and
    /// returns its stream on success. The `🔀ROUTE start → success with original
    /// entry` log on every request is therefore the normal happy path, NOT error
    /// recovery; only the `advancing`/`fallbackable` branches below are actual
    /// fallback. [diag-0800 Q1]
    ///
    /// On provider-level errors (rate limit, invalid key, provider rejection)
    /// immediately fallback to the next model in the group. On retryable errors
    /// (network, 5xx), retry with countdown on the current entry via
    /// `streamWithAutoRetry`; if retries are exhausted, also fallback to the next
    /// model in the group.
    ///
    /// `onStreamProvider` — when given, called with the provider instance
    /// that is about to open each stream attempt, immediately before the
    /// `streamAgentMessage` call. [S21] This is the ONLY correct stash
    /// source: every fallback advance rebuilds `currentProvider` via
    /// `makeAgentProvider` (a fresh instance with its own task registry),
    /// and the caller's `provider` is yet another instance after its own
    /// `applyFallbackSwitch` rebuild — stashing either of those leaves
    /// cancel() talking to an empty registry.
    func streamWithGroupFallback(
        provider initialProvider: any AgentProvider,
        messages: [AgentMessage],
        baseSystemPrompt: String,
        systemPrompt initialSystemPrompt: String?,
        tools: [AgentToolDefinition],
        model: LLMModel,
        lastContextTokens: Int = 0,
        chatMessage: ChatMessage?,
        activeGroupId: inout String?,
        activeEntryId: inout String?,
        onStreamProvider: ((any AgentProvider) -> Void)? = nil
    ) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        var currentProvider = initialProvider
        var currentSystemPrompt = initialSystemPrompt
        var currentEntryId = activeEntryId
        var triedEntries: Set<String> = []
        if let eid = currentEntryId { triedEntries.insert(eid) }
        // [IMG-2b] Mutable copy for the image-strip self-heal below: when a
        // provider rejects the request over an image payload, we retry ONCE
        // on the same entry with images degraded to text placeholders
        // instead of advancing through the whole group re-sending the same
        // offending bytes to every member.
        var effectiveMessages = messages
        var didStripImagesForRetry = false
        // [API-9] Same idea for thinking parameters: when a provider 400s
        // over a thinking/reasoning parameter it doesn't know (the Groq
        // `enable_thinking` case — a fallback member whose rule-table entry
        // doesn't cover the shape this relay actually accepts), retry ONCE
        // on the same entry with thinking forced off instead of re-sending
        // the identical rejected parameter to every group member in turn.
        // `thinkingOverride` is scoped to the entry that rejected the
        // parameter (other members resolve their own thinking shape and
        // keep it); `lastAttemptThinkingLevel` mirrors what the most
        // recent attempt actually sent (the catch blocks can't see the
        // do-scope local).
        var thinkingOverride: ThinkingLevel? = nil
        var thinkingOverrideEntryId: String? = nil
        var strippedThinkingEntries: Set<String> = []
        var lastAttemptThinkingLevel: ThinkingLevel = .off

        do {
            let _aeid = activeEntryId; let _agid = activeGroupId
            logger.info("🔀ROUTE start: activeEntryId=\(_aeid ?? "nil") activeGroupId=\(_agid ?? "nil") provider=\(initialProvider.name)")
        }

        while true {
            do {
                logger.info("🔀ROUTE trying entry=\(currentEntryId ?? "nil") provider=\(currentProvider.name) tried=\(triedEntries)")
                // First attempt: call provider directly (no auto-retry) so we can
                // distinguish fallbackable errors from network errors.
                let currentModel = currentEntryId.flatMap { ProviderConfigStore.shared.entry(for: $0)?.model } ?? model
                let maxTok = dynamicMaxTokens(provider: currentProvider, model: currentModel, lastContextTokens: lastContextTokens)
                var thinkLvl = sessionId.flatMap { ProviderConfigStore.shared.inferenceConfig(for: $0)?.thinkingLevel } ?? .off
                // [T-fallback-thinking-preclamp] When falling back (e.g. a
                // Responses-API primary at xhigh → a Chat-API seed model that
                // tops out at high), the session's persisted level was passed
                // through unclamped and 400'd ("Invalid reasoning_effort:
                // xhigh"): the existing effectiveMaxThinkingLevel clamp below
                // runs only AFTER a successful request, to update the
                // persisted config. Clamp for THIS request up front; the
                // post-success write-back stays so the next turn starts right.
                if let eid = currentEntryId, let entry = ProviderConfigStore.shared.entry(for: eid) {
                    thinkLvl = min(thinkLvl, entry.effectiveMaxThinkingLevel)
                }
                // [API-9] A previous attempt's self-heal wins over the
                // session level — but only for the entry that rejected the
                // parameter; a different member keeps its own thinking.
                if let thinkingOverride, thinkingOverrideEntryId == currentEntryId { thinkLvl = thinkingOverride }
                lastAttemptThinkingLevel = thinkLvl
                // [Phase 0] Capture the request ledger for THIS attempt, just
                // before the provider call: a fallback advance rebuilds the
                // system prompt (buildTurnSystemPrompt refreshes
                // lastBuiltPromptSections), so a single capture at entry would
                // leave the System section reflecting the FIRST attempt's
                // model, not the model that answered. The interface total and
                // the thinking tokens attach in runAgentLoop when the usage
                // event lands; the last capture always pairs with the turn's
                // usage. Tools/history are unchanged across attempts, so
                // re-capturing them is a no-op.
                do {
                    var ledger = RequestLedger()
                    for section in lastBuiltPromptSections {
                        ledger.sectionTokens[section.kind, default: 0] += section.tokens
                    }
                    ledger.toolsTokens = Self.toolDefinitionsTokens(tools)
                    ledger.historyTokens = Self.countHistoryTokens(messages)
                    lastRequestLedger = ledger
                }
                // [S21] Stash the instance that is about to drive this
                // attempt — after a group advance this is a fresh
                // makeAgentProvider instance, NOT the caller's provider
                // (see the onStreamProvider doc on this function).
                onStreamProvider?(currentProvider)
                let stream = try await currentProvider.streamAgentMessage(
                    messages: effectiveMessages,
                    systemPrompt: currentSystemPrompt,
                    tools: tools,
                    maxTokens: maxTok,
                    thinkingLevel: thinkLvl
                )
                // Success — update binding if we fell back to a different entry
                let prevEntryId = activeEntryId
                if currentEntryId != activeEntryId, let currentEntryId,
                   let groupId = activeGroupId, let sid = sessionId {
                    logger.info("🔀ROUTE success with different entry: \(prevEntryId ?? "nil") → \(currentEntryId)")
                    activeEntryId = currentEntryId
                    let binding = SessionModelBinding(
                        sessionId: sid,
                        primarySource: .group(groupId: groupId, resolvedEntryId: currentEntryId),
                        subModelSource: ProviderConfigStore.shared.binding(for: sid)?.subModelSource
                    )
                    ProviderConfigStore.shared.setBinding(binding, for: sid)
                    if let entry = ProviderConfigStore.shared.entry(for: currentEntryId) {
                        Task { await ChatStore.shared.updateSessionModelId(sid, modelId: entry.model.id) }
                    }
                    // [thinking-fallback-clamp] Do NOT write the new entry's
                    // ceiling back into the stored config: one fallback onto
                    // a non-reasoning entry used to permanently set the
                    // stored level to .off, which then hid ALL historical
                    // thinking on every reload. The request path already
                    // clamps per-turn on read (currentThinkingLevel), so
                    // dropping the write-back changes no request behaviour.
                    logger.info("🔀ROUTE binding updated to entry \(currentEntryId)")
                } else {
                    logger.info("🔀ROUTE success with original entry=\(currentEntryId ?? "nil")")
                }
                return stream
            } catch let error as LLMError where error.isFallbackable {
                // [IMG-2b] Image-payload self-heal, BEFORE any group advance:
                // when the error points at an image and the request carries
                // image bytes, degrade every image to a text placeholder and
                // retry once on the SAME entry. Advancing first (the old
                // behaviour) re-sent the identical offending payload to each
                // group member in turn — burning the whole group on a client
                // side data problem no other member could accept either.
                if !didStripImagesForRetry,
                   Self.errorImplicatesImagePayload(error),
                   AgentMessage.containsImagePayload(effectiveMessages) {
                    didStripImagesForRetry = true
                    effectiveMessages = AgentMessage.replacingImagesWithPlaceholders(effectiveMessages)
                    logger.error("🔀ROUTE entry=\(currentEntryId ?? "nil") image-implicated error — stripped image payloads, retrying same entry once: \(error.localizedDescription)")
                    continue
                }
                // [API-9] Thinking-parameter self-heal, BEFORE any group
                // advance and before the rate-limit rethrow: the provider
                // rejected a thinking parameter it doesn't know while this
                // attempt actually sent thinking. Force thinking off for
                // THIS entry and retry it once; advancing first would send
                // the same unknown parameter shape down the whole group
                // (the Groq fallback death in the field report).
                if !strippedThinkingEntries.contains(currentEntryId ?? ""),
                   lastAttemptThinkingLevel != .off,
                   Self.errorImplicatesUnknownThinkingParam(error) {
                    strippedThinkingEntries.insert(currentEntryId ?? "")
                    thinkingOverride = .off
                    thinkingOverrideEntryId = currentEntryId
                    // [T-thinking-auto] 记一句给用户看：不是 APP 坏了，是这条端点不认
                    // 当前这档思考参数，已经自动关掉重发。
                    LastThinkingResolve.shared.noteSelfHeal(
                        "这条端点拒了思考参数，已自动关掉思考重试：" + error.localizedDescription
                    )
                    logger.error("🔀ROUTE entry=\(currentEntryId ?? "nil") unknown-thinking-param error — stripped thinking params, retrying same entry once: \(error.localizedDescription)")
                    continue
                }
                // [T-kelivo-retry 09-10] Rate limits no longer switch models
                // immediately — a 429 is usually seconds-long throttling, and
                // kelivo's approach (back off, retry same model) keeps the
                // conversation's model affinity. Only after the backoff retries
                // are exhausted does group fallback advance (which happens via
                // the retryable path rethrowing). Invalid key / provider
                // rejection still switch instantly — retrying those is a waste.
                if case .rateLimited = error {
                    logger.error("🔀ROUTE entry=\(currentEntryId ?? "nil") rate-limited: backing off and retrying same entry")
                    throw error
                }
                // Provider-level error (invalid key, provider rejection):
                // immediately try next model in group without retry countdown.
                logger.error("🔀ROUTE entry=\(currentEntryId ?? "nil") fallbackable error: \(error.localizedDescription)")
                if let eid = currentEntryId, let entry = ProviderConfigStore.shared.entry(for: eid) {
                    let inst = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.label ?? entry.model.provider
                    fallbackReasons.append((model: entry.model.displayName, instance: inst, reason: error.fallbackReason))
                }

                let gid = activeGroupId
                let eid = currentEntryId
                guard let groupId = gid,
                      let currentEid = eid,
                      let group = ProviderConfigStore.shared.group(for: groupId) else {
                    logger.error("🔀ROUTE no group context, re-throwing. groupId=\(gid ?? "nil") entryId=\(eid ?? "nil")")
                    throw error
                }

                let nextEntryId = ModelGroupRouter.nextFallback(
                    group: group, currentEntryId: currentEid, store: ProviderConfigStore.shared
                )
                logger.info("🔀ROUTE nextFallback returned: \(nextEntryId ?? "nil")")

                guard let nextEntryId,
                      !triedEntries.contains(nextEntryId),
                      let nextEntry = ProviderConfigStore.shared.entry(for: nextEntryId) else {
                    logger.error("🔀ROUTE exhausted: nextEntryId=\(nextEntryId ?? "nil") alreadyTried=\(nextEntryId.map { triedEntries.contains($0) } ?? false)")
                    let skipped = ModelGroupRouter.unavailableMembers(group: group, store: ProviderConfigStore.shared)
                    fallbackReasons.append(contentsOf: skipped)
                    if !fallbackReasons.isEmpty {
                        let trailLines = fallbackReasons.map { "⚠️ \($0.model) (\($0.instance)): \($0.reason)" }
                        let finalDesc = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        throw LLMError.providerError(message: trailLines.joined(separator: "\n") + "\n" + finalDesc)
                    }
                    throw error
                }

                logger.info("🔀ROUTE advancing: \(currentEid) → \(nextEntryId) (model=\(nextEntry.model.id) instance=\(nextEntry.providerInstanceId))")
                triedEntries.insert(nextEntryId)
                currentEntryId = nextEntryId
                currentProvider = await makeAgentProvider(for: nextEntry)
                // [AI-P2-2] The image strip was a self-heal scoped to the entry
                // that rejected the payload — the next member may accept images
                // fine, so restore the original bytes instead of keeping the
                // placeholders for the rest of the turn.
                if didStripImagesForRetry {
                    effectiveMessages = messages
                    logger.info("🔀ROUTE image payloads restored for entry=\(nextEntryId)")
                }
                // Rebuild system prompt for the new model's capabilities
                // [P1-7] Single builder — the old hand-written recipe dropped
                // skills/MCP/TTS/memory on fallback.
                currentSystemPrompt = buildTurnSystemPrompt(base: baseSystemPrompt, model: nextEntry.model)
                // continue loop — will try next entry immediately
            } catch {
                // [IMG-2b] Same image-payload self-heal for errors that
                // surface as generic (non-LLMError) throws at stream open.
                if !didStripImagesForRetry,
                   Self.errorImplicatesImagePayload(error),
                   AgentMessage.containsImagePayload(effectiveMessages) {
                    didStripImagesForRetry = true
                    effectiveMessages = AgentMessage.replacingImagesWithPlaceholders(effectiveMessages)
                    logger.error("🔀ROUTE entry=\(currentEntryId ?? "nil") image-implicated error (generic) — stripped image payloads, retrying same entry once: \(error.localizedDescription)")
                    continue
                }
                // [API-9] Same thinking-parameter self-heal for generic
                // throws (some providers surface the 400 outside LLMError).
                if !strippedThinkingEntries.contains(currentEntryId ?? ""),
                   lastAttemptThinkingLevel != .off,
                   Self.errorImplicatesUnknownThinkingParam(error) {
                    strippedThinkingEntries.insert(currentEntryId ?? "")
                    thinkingOverride = .off
                    thinkingOverrideEntryId = currentEntryId
                    logger.error("🔀ROUTE entry=\(currentEntryId ?? "nil") unknown-thinking-param error (generic) — stripped thinking params, retrying same entry once: \(error.localizedDescription)")
                    continue
                }
                // Check if group uses "always" fallback strategy — if so, treat all
                // errors as immediately fallbackable (skip auto-retry on current model).
                let groupFallbackStrategy = activeGroupId
                    .flatMap { ProviderConfigStore.shared.group(for: $0) }?.fallbackStrategy ?? .limited
                if groupFallbackStrategy == .always {
                    logger.error("🔀ROUTE entry=\(currentEntryId ?? "nil") always-strategy, immediate fallback for: \(error.localizedDescription)")
                    if let eid = currentEntryId, let entry = ProviderConfigStore.shared.entry(for: eid) {
                        let inst = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.label ?? entry.model.provider
                        fallbackReasons.append((model: entry.model.displayName, instance: inst, reason: (error as? LLMError)?.fallbackReason ?? AppLocalized("Error")))
                    }

                    let gid = activeGroupId
                    let eid = currentEntryId
                    guard let groupId = gid,
                          let currentEid = eid,
                          let group = ProviderConfigStore.shared.group(for: groupId) else {
                        logger.error("🔀ROUTE no group context (always), re-throwing. groupId=\(gid ?? "nil") entryId=\(eid ?? "nil")")
                        throw error
                    }

                    let nextEntryId = ModelGroupRouter.nextFallback(
                        group: group, currentEntryId: currentEid, store: ProviderConfigStore.shared
                    )
                    logger.info("🔀ROUTE always-strategy nextFallback returned: \(nextEntryId ?? "nil")")

                    guard let nextEntryId,
                          !triedEntries.contains(nextEntryId),
                          let nextEntry = ProviderConfigStore.shared.entry(for: nextEntryId) else {
                        logger.error("🔀ROUTE always-strategy exhausted: nextEntryId=\(nextEntryId ?? "nil") alreadyTried=\(nextEntryId.map { triedEntries.contains($0) } ?? false)")
                        let skipped = ModelGroupRouter.unavailableMembers(group: group, store: ProviderConfigStore.shared)
                        fallbackReasons.append(contentsOf: skipped)
                        if !fallbackReasons.isEmpty {
                            let trailLines = fallbackReasons.map { "⚠️ \($0.model) (\($0.instance)): \($0.reason)" }
                            let finalDesc = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                            throw LLMError.providerError(message: trailLines.joined(separator: "\n") + "\n" + finalDesc)
                        }
                        throw error
                    }

                    logger.info("🔀ROUTE always-strategy advancing: \(currentEid) → \(nextEntryId) (model=\(nextEntry.model.id) instance=\(nextEntry.providerInstanceId))")
                    triedEntries.insert(nextEntryId)
                    currentEntryId = nextEntryId
                    currentProvider = await makeAgentProvider(for: nextEntry)
                    // [AI-P2-2] Same image restore as the main advance path:
                    // the strip was scoped to the entry that rejected the
                    // payload; the next member gets the original bytes back.
                    if didStripImagesForRetry {
                        effectiveMessages = messages
                        logger.info("🔀ROUTE image payloads restored for entry=\(nextEntryId)")
                    }
                    // [P1-7] Single builder — the old hand-written recipe dropped
                    // skills/MCP/TTS/memory on fallback.
                    currentSystemPrompt = buildTurnSystemPrompt(base: baseSystemPrompt, model: nextEntry.model)
                    continue
                }

                // Network error, unknown error, etc.: use auto-retry with countdown
                // on the *current* entry first. If retries are exhausted, fallback to
                // the next model in the group.
                logger.error("🔀ROUTE entry=\(currentEntryId ?? "nil") non-fallbackable error, using auto-retry: \(error.localizedDescription)")
                let retryModel = currentEntryId.flatMap { ProviderConfigStore.shared.entry(for: $0)?.model } ?? model
                do {
                    let stream = try await streamWithAutoRetry(
                        provider: currentProvider,
                        messages: effectiveMessages,
                        systemPrompt: currentSystemPrompt,
                        tools: tools,
                        maxTokens: dynamicMaxTokens(provider: currentProvider, model: retryModel, lastContextTokens: lastContextTokens),
                        chatMessage: chatMessage,
                        onStreamProvider: onStreamProvider
                    )
                    // Auto-retry succeeded
                    let prevEntryId = activeEntryId
                    if currentEntryId != activeEntryId, let currentEntryId,
                       let groupId = activeGroupId, let sid = sessionId {
                        logger.info("🔀ROUTE auto-retry success with different entry: \(prevEntryId ?? "nil") → \(currentEntryId)")
                        activeEntryId = currentEntryId
                        let binding = SessionModelBinding(
                            sessionId: sid,
                            primarySource: .group(groupId: groupId, resolvedEntryId: currentEntryId),
                            subModelSource: ProviderConfigStore.shared.binding(for: sid)?.subModelSource
                        )
                        ProviderConfigStore.shared.setBinding(binding, for: sid)
                        if let entry = ProviderConfigStore.shared.entry(for: currentEntryId) {
                            Task { await ChatStore.shared.updateSessionModelId(sid, modelId: entry.model.id) }
                        }
                    }
                    return stream
                } catch {
                    // Auto-retry exhausted — attempt group fallback
                    logger.error("🔀ROUTE auto-retry exhausted for entry=\(currentEntryId ?? "nil"), attempting group fallback")
                    if let eid = currentEntryId, let entry = ProviderConfigStore.shared.entry(for: eid) {
                        let inst = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.label ?? entry.model.provider
                        fallbackReasons.append((model: entry.model.displayName, instance: inst, reason: AppLocalized("Retries exhausted")))
                    }

                    let gid = activeGroupId
                    let eid = currentEntryId
                    guard let groupId = gid,
                          let currentEid = eid,
                          let group = ProviderConfigStore.shared.group(for: groupId) else {
                        logger.error("🔀ROUTE no group context after retry exhaustion, re-throwing. groupId=\(gid ?? "nil") entryId=\(eid ?? "nil")")
                        throw error
                    }

                    let nextEntryId = ModelGroupRouter.nextFallback(
                        group: group, currentEntryId: currentEid, store: ProviderConfigStore.shared
                    )
                    logger.info("🔀ROUTE after retry exhaustion, nextFallback returned: \(nextEntryId ?? "nil")")

                    guard let nextEntryId,
                          !triedEntries.contains(nextEntryId),
                          let nextEntry = ProviderConfigStore.shared.entry(for: nextEntryId) else {
                        logger.error("🔀ROUTE exhausted all entries after retry: nextEntryId=\(nextEntryId ?? "nil") alreadyTried=\(nextEntryId.map { triedEntries.contains($0) } ?? false)")
                        let skipped = ModelGroupRouter.unavailableMembers(group: group, store: ProviderConfigStore.shared)
                        fallbackReasons.append(contentsOf: skipped)
                        if !fallbackReasons.isEmpty {
                            let trailLines = fallbackReasons.map { "⚠️ \($0.model) (\($0.instance)): \($0.reason)" }
                            let finalDesc = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                            throw LLMError.providerError(message: trailLines.joined(separator: "\n") + "\n" + finalDesc)
                        }
                        throw error
                    }

                    logger.info("🔀ROUTE after retry exhaustion, advancing: \(currentEid) → \(nextEntryId) (model=\(nextEntry.model.id) instance=\(nextEntry.providerInstanceId))")
                    triedEntries.insert(nextEntryId)
                    currentEntryId = nextEntryId
                    currentProvider = await makeAgentProvider(for: nextEntry)
                    // [AI-P2-2] Same image restore as the main advance path:
                    // the strip was scoped to the entry that rejected the
                    // payload; the next member gets the original bytes back.
                    if didStripImagesForRetry {
                        effectiveMessages = messages
                        logger.info("🔀ROUTE image payloads restored for entry=\(nextEntryId)")
                    }
                    // [P1-7] Single builder — the old hand-written recipe dropped
                    // skills/MCP/TTS/memory on fallback.
                    currentSystemPrompt = buildTurnSystemPrompt(base: baseSystemPrompt, model: nextEntry.model)
                    // continue loop — will try next entry
                }
            }
        }
    }

    // MARK: - Group Fallback Until Content

    /// Wraps `streamWithGroupFallback` + `processStreamEvents` in a loop that
    /// keeps advancing through group entries when a model returns an empty response
    /// (HTTP 200 but no content blocks). This handles the case where one provider
    /// is silently failing (e.g. Anthropic overloaded returning empty SSE) and the
    /// group should advance to a different provider (e.g. OpenAI).
    ///
    /// `onStreamProvider` is forwarded to the inner `streamWithGroupFallback`
    /// call — see its doc for why the stash must come from the callback, not
    /// from the caller's `provider` ([S21]).
    func streamWithGroupFallbackUntilContent(
        provider: any AgentProvider,
        messages: [AgentMessage],
        baseSystemPrompt: String,
        systemPrompt: String?,
        tools: [AgentToolDefinition],
        model: LLMModel,
        lastContextTokens: Int,
        chatMessage: ChatMessage?,
        msgIdx: Int,
        activeGroupId: inout String?,
        activeEntryId: inout String?,
        onStreamProvider: ((any AgentProvider) -> Void)? = nil
    ) async throws -> StreamResult {
        // Track entries we've gotten empty responses from to avoid infinite loops.
        var emptyResponseEntries: Set<String> = []
        // Mutable copies advanced alongside `activeEntryId` below — the loop
        // must stream through the provider built for the entry it claims to
        // be trying, not the one handed in for the first entry.
        var currentProvider = provider
        var currentSystemPrompt = systemPrompt
        var currentModel = model

        while true {
            let fbStream = try await streamWithGroupFallback(
                provider: currentProvider,
                messages: messages,
                baseSystemPrompt: baseSystemPrompt,
                systemPrompt: currentSystemPrompt,
                tools: tools,
                model: currentModel,
                lastContextTokens: lastContextTokens,
                chatMessage: chatMessage,
                activeGroupId: &activeGroupId,
                activeEntryId: &activeEntryId,
                onStreamProvider: onStreamProvider
            )
            let result = try await processStreamEvents(
                stream: fbStream,
                msgIdx: msgIdx,
                provider: currentProvider
            )

            // Empty-response detection: HTTP 200 + stream finished, but no text,
            // no tool calls, no reasoning. Some providers (e.g. OpenAI gpt-5.5
            // on long contexts) emit `finish_reason=stop` with zero output, which
            // the provider maps to `.endTurn`. Treat any such "ghost" turn as
            // empty regardless of the reported stopReason — only `.maxTokens` is
            // excluded since it has its own surfaced error path. `.toolUse` is
            // implicitly excluded because toolEntries would be non-empty.
            let hasReasoning = !(result.reasoningContent ?? "").isEmpty
            let isEmpty = !Self.hasVisibleAssistantText(result.assistantText) && result.toolEntries.isEmpty
                && !hasReasoning && !result.isStreamInterrupted
                && result.stopReason != .maxTokens
                // [refusal-deterministic 12-03] 安全拒绝是确定性的，换个成员
                // 再烧一次请求也一样被拒。主循环的 isEmptyResponse 已经排除了
                // .refusal，这条回退路径要对齐，不然只会拖长等待、白计费。
                && result.stopReason != .refusal

            guard isEmpty else { return result }

            // Empty response — record this entry and force-fail so the next
            // streamWithGroupFallback call advances to a different entry.
            let entryKey = activeEntryId ?? "unknown"
            logger.error("🔀ROUTE-CONTENT entry=\(entryKey) returned empty response, advancing")
            if let eid = activeEntryId, let entry = ProviderConfigStore.shared.entry(for: eid) {
                let inst = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.label ?? entry.model.provider
                fallbackReasons.append((model: entry.model.displayName, instance: inst, reason: AppLocalized("Empty response")))
            }

            emptyResponseEntries.insert(entryKey)

            // Check if we've exhausted all entries
            if let gid = activeGroupId, let group = ProviderConfigStore.shared.group(for: gid) {
                let available = group.memberEntryIds.filter { !emptyResponseEntries.contains($0) }
                if available.isEmpty {
                    logger.error("🔀ROUTE-CONTENT all entries returned empty, giving up")
                    return result  // Return the empty result — caller will surface the error
                }
            } else {
                return result  // No group context — can't fallback further
            }

            // Clear the incomplete in-flight tail before trying the next entry.
            // [T-ios-stream-retry-text-disappear] Bound the clear to the
            // uncommitted tail (>= committedBlockCount) so text/tool blocks
            // already committed+persisted by earlier rounds of this loop stay on
            // screen — the old unbounded removeAll wiped them from the UI on a
            // mid-stream fallback even though they were still in the DB.
            await MainActor.run {
                guard msgIdx < self.messages.count else { return }
                AIChatViewModel.clearUncommittedStreamTail(self.messages[msgIdx], committedBlockCount: self.committedBlockCount)
            }

            // Advance to the next entry ourselves and loop: update
            // activeEntryId + the binding, AND rebuild the provider, model
            // and system prompt for that entry (same recipe
            // streamWithGroupFallback uses when it advances internally).
            // streamWithGroupFallback streams through the provider it is
            // handed — without the rebuild, the next iteration would query
            // the entry that just returned empty again while recording the
            // empty against the new entry, draining the whole group.
            if let gid = activeGroupId, let currentEid = activeEntryId,
               let group = ProviderConfigStore.shared.group(for: gid) {
                let nextEid = ModelGroupRouter.nextFallback(
                    group: group, currentEntryId: currentEid, store: ProviderConfigStore.shared
                )
                if let nextEid, !emptyResponseEntries.contains(nextEid),
                   let nextEntry = ProviderConfigStore.shared.entry(for: nextEid) {
                    logger.info("🔀ROUTE-CONTENT manually advancing: \(currentEid) → \(nextEid)")
                    activeEntryId = nextEid
                    if let sid = sessionId {
                        let binding = SessionModelBinding(
                            sessionId: sid,
                            primarySource: .group(groupId: gid, resolvedEntryId: nextEid),
                            subModelSource: ProviderConfigStore.shared.binding(for: sid)?.subModelSource
                        )
                        ProviderConfigStore.shared.setBinding(binding, for: sid)
                    }
                    currentProvider = await makeAgentProvider(for: nextEntry)
                    currentModel = nextEntry.model
                    // [P1-7] Single builder — the old hand-written recipe dropped
                    // skills/MCP/TTS/memory on fallback.
                    currentSystemPrompt = buildTurnSystemPrompt(base: baseSystemPrompt, model: nextEntry.model)
                } else {
                    logger.error("🔀ROUTE-CONTENT no more untried entries")
                    return result
                }
            }
        }
    }

}

// MARK: - Retry log (one run) [T-retry-log-sheet]

/// 一次运行里跟重试有关的一条事件。黄标挂在「×× 正在思考…」前面，点开是明细。
/// 只在内存里：运行还在时显示，运行结束就丢；不落盘、不挂到消息上。
/// 消息原来的 streamInterruptCount 计数不变，只是不再用它画「↻ N」。
struct RetryLogEvent: Identifiable, Equatable {
    enum Kind: Equatable {
        /// 请求没开起来，倒数后重发。
        case autoRetry
        /// 回复中途断了，整轮重发。
        case streamInterrupted
        /// 组里换了一个模型。
        case modelSwitch
        /// 工具结果之后空回复，补一次提醒重问。
        case emptyResponse
    }
    enum Outcome: Equatable {
        case pending, succeeded, failed
        /// 运行先结束了（被停/别处失败），这条没等到结果。
        case unfinished
    }

    let id = UUID()
    let time = Date()
    let kind: Kind
    var attempt: Int? = nil
    var maxAttempts: Int? = nil
    var delaySeconds: Int? = nil
    var reason: String
    var model: String
    var switchedTo: String? = nil
    var outcome: Outcome = .pending
}

/// 每个会话当前这次运行的重试记录，键是 `AIChatViewModel.retryLogKey`。
/// 新一轮开始时清键，运行结束丢键（只留一行日志）。
@MainActor
final class RetryLogStore: ObservableObject {
    static let shared = RetryLogStore()
    @Published private(set) var events: [String: [RetryLogEvent]] = [:]

    func events(for key: String) -> [RetryLogEvent] { events[key] ?? [] }

    /// 正在重试：开始了、还没成功、没失败到底、也没被停。黄标只看这个。
    func isRetrying(key: String) -> Bool {
        events[key]?.contains { $0.outcome == .pending } ?? false
    }

    func beginRun(key: String) {
        if events[key] != nil { events[key] = nil }
    }

    func record(_ event: RetryLogEvent, key: String) {
        events[key, default: []].append(event)
        logger.info("[RetryLog] key=\(key.prefix(8)) +\(String(describing: event.kind)) attempt=\(event.attempt.map(String.init) ?? "-")/\(event.maxAttempts.map(String.init) ?? "-") model=\(event.model) total=\(self.events[key]?.count ?? 0)")
    }

    /// 结掉还挂着的事件——全部，或只结某一类。自动重试梯子只结自己那种，
    /// 之前那次断流可能还要靠后面的换模型救回来。
    func resolvePending(key: String, outcome: RetryLogEvent.Outcome, kind: RetryLogEvent.Kind? = nil) {
        func matches(_ e: RetryLogEvent) -> Bool { e.outcome == .pending && (kind == nil || e.kind == kind) }
        guard var list = events[key], list.contains(where: matches) else { return }
        for i in list.indices where matches(list[i]) { list[i].outcome = outcome }
        events[key] = list
    }

    /// 运行结束（完成、失败、被停）：结掉并丢掉这次记录。
    func endRun(key: String) {
        guard let list = events[key] else { return }
        let pending = list.filter { $0.outcome == .pending }.count
        let summary = list.map { "\($0.kind)/\($0.outcome == .pending ? "unfinished" : String(describing: $0.outcome))" }
            .joined(separator: ",")
        logger.info("[RetryLog] key=\(key.prefix(8)) run ended: \(list.count) event(s), \(pending) unfinished [\(summary)]")
        events[key] = nil
    }
}

extension AIChatViewModel {
    /// 这次运行的重试记录挂哪个会话；草稿还没 session 就用这个 VM 自己当键。
    var retryLogKey: String { sessionId ?? "vm-\(vmInstanceId)" }

    /// "模型 (实例)"，和换模型 trail 行同一种写法。
    func retryLogModelLabel(entryId: String?) -> String {
        guard let eid = entryId, let entry = ProviderConfigStore.shared.entry(for: eid) else {
            return AppLocalized("Unknown model")
        }
        let inst = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.label ?? entry.model.provider
        return "\(entry.model.displayName) (\(inst))"
    }

    nonisolated static func retryLogReason(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }

    /// [T-provider-live-check] 这条 entry 背后的供应商现在还能不能用。
    /// 拿不到 entry 时按「已被删掉」算；一切正常返回 nil，不拦请求。
    /// 每次只查两次 store（内存里的数组扫一遍），不发网络。
    func providerProblem(forEntryId entryId: String?) -> (problem: ProviderAvailabilityRules.Problem, label: String)? {
        guard let entryId else { return nil }
        let store = ProviderConfigStore.shared
        guard let entry = store.entry(for: entryId) else {
            return (.removed, AppLocalized("This model's provider"))
        }
        let inst = store.instance(for: entry.providerInstanceId)
        guard let p = ProviderAvailabilityRules.problem(
            instanceExists: inst != nil,
            instanceEnabled: inst?.isEnabled ?? false
        ) else { return nil }
        return (p, inst?.label ?? entry.model.provider)
    }
}

/// [T-provider-live-check] 供应商在请求发出前就已经被删掉或停用时的判定。
/// 只认这两种；模型条目被隐藏只是列表显示，不影响使用。
enum ProviderAvailabilityRules {
    enum Problem: Equatable {
        case removed
        case disabled
    }

    static func problem(instanceExists: Bool, instanceEnabled: Bool) -> Problem? {
        if !instanceExists { return .removed }
        if !instanceEnabled { return .disabled }
        return nil
    }
}
