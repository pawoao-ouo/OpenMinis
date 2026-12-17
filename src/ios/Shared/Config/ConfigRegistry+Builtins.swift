import Foundation

/// Built-in field registrations. This file is the single place to add
/// or remove a setting from the agent-facing surface. Each section is
/// keyed by topic; topic names line up with the CLI subcommands.
///
/// Registration is idempotent and runs once at app launch from
/// `MinisApp.onAppear` via `ConfigRegistry.shared.registerBuiltinsIfNeeded()`.
extension ConfigRegistry {
    @MainActor
    static func registerBuiltins(into r: ConfigRegistry) {
        registerSelfMeta(into: r)
        registerAppearance(into: r)
        registerChat(into: r)
        registerFiles(into: r)
        registerBrowser(into: r)
        registerSpeech(into: r)
        registerBackground(into: r)
        registerLogs(into: r)
        registerProviderCollections(into: r)
        registerDefaults(into: r)
        registerRootfsMirror(into: r)
        registerNetwork(into: r)
        registerShellAudit(into: r)
        registerSession(into: r)
        registerSoul(into: r)
        registerMemory(into: r)
    }

    // MARK: Memory — global default toggle for the persistent memory feature
    //
    // `memory.enabled` mirrors the Settings → Memory switch
    // (MemoryManagementView, AppStorage key "memory.global.enabled").
    // It is the global DEFAULT applied to newly created sessions: a new
    // chat starts with its per-session memoryEnabled seeded from this
    // value (see ChatStore.getMemoryEnabled). It does NOT retroactively
    // flip already-open sessions — those carry their own per-session
    // toggle, changed via the /memory slash command.
    //
    // When off, new sessions skip auto-injection of GLOBAL.md + recent
    // daily logs into the system prompt AND drop the memory_get /
    // memory_write tools from the registered tool list
    // (see AIChatViewModel.makeAgentTools). So this one bool gates both
    // injection and tool access for sessions that inherit the default.

    @MainActor
    private static func registerMemory(into r: ConfigRegistry) {
        r.register(AppStorageBoolField(
            path: "memory.enabled",
            displayName: "Memory enabled (global default)",
            description: "Default for whether NEW chat sessions start with memory on. When on, a new session auto-injects GLOBAL.md + recent daily logs into the system prompt and exposes the memory_get / memory_write tools. When off, new sessions get neither. Already-open sessions keep their own per-session setting (toggle with /memory) and are not changed by this.",
            userDefaultsKey: "memory.global.enabled",
            defaultValue: true
        ))
    }

    // MARK: Soul — SOUL.md (persistent personality / identity file)
    //
    // Each field reads/writes one piece of SOUL.md (path:
    // <minisMemoryPersistentDir>/SOUL.md). The four fields below mirror
    // the SOUL Settings UI exactly; everything goes through SoulStore so
    // the on-disk file, the cached metadata, the chat bubble header, the
    // sidebar title, and the system-prompt builder all observe the same
    // .soulMdChanged notification fired by SoulStore.save().
    //
    // emoji is intentionally NOT exposed — the user-facing UI has it
    // locked to ✨ (commit 9240f58); allowing the agent to mutate the
    // on-disk emoji field would create the appearance of customization
    // without any UI surface to read it back.

    @MainActor
    private static func registerSoul(into r: ConfigRegistry) {
        // ［persona］The persona these fields target is the CALLING
        // SESSION's persona (the one prompt injection uses), resolved
        // from ConfigRegistry.callingSessionPersonaId, which the bridge
        // sets around each field read/write. It is NEVER the global
        // current persona: editing the wrong persona's SOUL.md from
        // another chat was the F6 hole. When no calling session could
        // be determined, refuse — do not silently edit whoever happens
        // to be current.
        @MainActor func soulPersonaId() throws -> String {
            guard let pid = ConfigRegistry.callingSessionPersonaId, !pid.isEmpty else {
                throw ConfigError.permissionDenied(reason: "soul.* needs a calling session — run minis-config from inside the chat whose persona you mean to change")
            }
            return pid
        }

        // Helper: load the CALLING session's persona SOUL.md or
        // synthesize a default-meta + empty-body file so writes against
        // a missing/blank file still work (we'll create the file on
        // first save).
        @MainActor func currentFile() throws -> SoulFile {
            SoulStore.load(for: try soulPersonaId()) ?? SoulFile(metadata: .default, body: "")
        }

        // Helper: rewrite SOUL.md with one of the metadata fields replaced.
        // Re-reads on every write so two consecutive set calls compose
        // (e.g. set name then style without losing the prior write).
        @MainActor func updateMetadata(_ mutate: (inout SoulMetadata) -> Void) throws {
            let pid = try soulPersonaId()
            var file = try currentFile()
            mutate(&file.metadata)
            do {
                try SoulStore.save(file, for: pid)
            } catch {
                throw ConfigError.io("SOUL.md write failed: \(error.localizedDescription)")
            }
        }

        r.register(ClosureField(
            path: "soul.name",
            displayName: "Soul name",
            description: "Assistant display name (applies to the CURRENT persona only — switching persona switches the name). Shown in the sidebar title, chat bubble header, and substituted into the identity line of the system prompt (`You are <name>.`). Empty name means no identity line is written at all.",
            valueSchema: .string(maxLength: 64),
            risk: .normal, revertable: true,
            reader: { .string(try currentFile().metadata.name) },
            writer: { v in
                guard case .string(let s) = v else { throw ConfigError.typeMismatch(expected: "string") }
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    throw ConfigError.invalidValue("name must not be empty")
                }
                try updateMetadata { $0.name = trimmed }
            }
        ))

        r.register(ClosureField(
            path: "soul.style",
            displayName: "Soul style",
            description: "Short voice / style tag (e.g. \"Warm, direct, opinionated\"). Stored in the SOUL.md frontmatter and injected into the system prompt as a HARD response-style constraint on every reply.",
            valueSchema: .string(maxLength: 200),
            risk: .normal, revertable: true,
            reader: { .string(try currentFile().metadata.style) },
            writer: { v in
                guard case .string(let s) = v else { throw ConfigError.typeMismatch(expected: "string") }
                try updateMetadata { $0.style = s }
            }
        ))

        // [T-soul-custom-icon] [T-soul-icon-config-images] An image only —
        // emoji are NOT accepted as the icon ([avatar]: the user removed
        // emoji from the avatar entirely).
        //
        // An image may be given as a data URI, bare base64, a `minis-clone://`
        // resource, a path inside the minis directories, or an http(s) URL.
        // Whatever the source, it is decoded and pushed through the SAME
        // `SoulIconImage.store(_:named:)` the Settings picker uses — square
        // crop, 512px stored bound, PNG file — and the RESULT is a relative
        // path reference ("avatars/<name>.png"). There is no stored-size
        // refusal on this path either.
        //
        // An address is an import source only, never the stored value: keeping
        // a path would leave the icon dangling the moment the attachment is
        // cleaned up, the session is deleted, or the value syncs to a device
        // where that path means nothing.
        //
        // The resolution (including the download) happens in
        // `ConfigOffloadBridge.performWriteBatch`, which is `async`, so by the
        // time this synchronous writer runs the value is already a finished
        // file reference. See `SoulIconSource` for why.
        //
        // Reading stays summarized: an image is reported as `<image>` so
        // `minis-config get` never floods the context with base64, and the
        // same substitution keeps the confirmation sheet and the audit log
        // clean. Clearing (empty string) restores the default sparkle.
        r.register(ClosureField(
            path: "soul.icon",
            displayName: "Soul icon",
            // [T-soul-icon-config-images] The description IS the API doc —
            // `minis-config topic-help soul` renders it verbatim, so every
            // accepted form is spelled out with a runnable example. Claims
            // here are limited to what is actually implemented: the decodable
            // formats were checked against ImageIO on-device rather than
            // assumed, and SVG is absent because it genuinely does not decode.
            description: "The Soul's identity icon — also called its avatar, its persona image, or its "
                + "character image (中文：角色形象 / 图标 / 头像). They all mean the same picture. "
                + "The single source of truth is the contacts entry (`Persona.avatar`); this `soul.icon` is a "
                + "MIRROR that stays in sync automatically, so `minis-theme avatar` is the preferred way to write it. "
                + "Shown beside the assistant name in the chat header and on the Soul settings card "
                + "(read-only there — the editable entry is contacts). Accepts an image only — emoji are not accepted.\n"
                + "\n"
                + "IMAGE — any of these forms:\n"
                + "  • data URI (imported — converted to a local file on write, never stored inline):\n"
                + "      data:image/png;base64,iVBORw0KGgo...\n"
                + "      MIME may be image/png, image/jpeg, image/webp, image/gif, image/heic or image/tiff.\n"
                + "  • bare base64 (no data: prefix) — auto-detected, e.g. iVBORw0KGgo...\n"
                + "  • minis-clone:// resource, e.g. minis-clone://attachments/icon.png or minis-clone://workspace/icon.png\n"
                + "  • local path inside the minis directories, e.g. /var/minis/attachments/icon.png\n"
                + "  • https:// URL, e.g. https://example.com/icon.png (http:// also works; "
                + "private/loopback/link-local hosts are refused)\n"
                + "\n"
                + "TRANSPARENCY — not required. Both transparent and opaque images are accepted "
                + "(a JPEG or a flattened PNG is fine); the icon is displayed with rounded corners, "
                + "so an opaque image still reads as a normal small avatar. Transparency is preserved "
                + "when the source has it.\n"
                + "\n"
                + "PROCESSING — identical to picking an image in Settings → Soul: "
                + "the image is centre-cropped to a square, downscaled to at most 512×512 and re-encoded as PNG, "
                + "then stored as a local file (Application Support/avatars/); SOUL.md keeps only the relative path. "
                + "An address is only an import source — "
                + "it is never persisted, so the file can be deleted afterwards and the icon survives "
                + "attachment cleanup and syncing to other devices.\n"
                + "\n"
                + "READING — `get soul.icon` returns \"<image>\" for an image, never the base64.\n"
                + "\n"
                + "EXAMPLES (note the value is JSON, so the string needs its own quotes)\n"
                + "  minis-config set soul.icon '\"minis-clone://attachments/icon.png\"'\n"
                + "  minis-config set soul.icon '\"https://example.com/icon.png\"'\n"
                + "  minis-config set soul.icon '\"data:image/png;base64,iVBORw0KGgo...\"'\n"
                + "  minis-config set soul.icon '\"\"'    # back to the default sparkle\n"
                + "A long data URI is easier to pass via a file. --file reads the JSON VALUE "
                + "(a quoted string), not the raw image — write the quoted data URI to the file first:\n"
                + "  printf '\"%s\"' \"data:image/png;base64,$(base64 -w0 icon.png)\" > /tmp/icon-value.json\n"
                + "  minis-config set soul.icon --file /tmp/icon-value.json\n"
                + "Simpler still: point at the file directly with minis-clone:// or a path and skip base64 entirely.",
            // Wide enough for an inline base64 argument; `SoulIconSource`
            // applies the real byte/pixel limits once it knows the source
            // kind.
            valueSchema: .string(maxLength: SoulIconSource.maxInlineBase64Chars),
            // .sensitive: this is the assistant's visible identity, and an
            // image write cannot be rolled back from the audit log (see
            // `revertable` below), so it deserves an explicit confirmation.
            risk: .sensitive,
            // An image write is not revertable: the audit log stores
            // `<image>` rather than the base64, so there is nothing to
            // restore from. Claiming otherwise would give `audit revert`
            // a button that silently does the wrong thing.
            revertable: false,
            reader: {
                let raw = try currentFile().metadata.icon
                // Never surface the image payload — a path or a legacy
                // inline value both report as <image>.
                return .string(SoulIconImage.isImageReference(raw) ? "<image>" : raw)
            },
            writer: { v in
                guard case .string(let s) = v else { throw ConfigError.typeMismatch(expected: "string") }
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                // Empty clears back to the default sparkle.
                guard !trimmed.isEmpty else {
                    try updateMetadata { $0.icon = "" }
                    return
                }
                // A finished stored reference, or a legacy inline data URI
                // handed over directly: the inline form is migrated to a
                // file here, so SOUL.md never stores base64 again.
                if SoulIconImage.isImageReference(trimmed) {
                    let stored: String
                    if SoulIconImage.isDataURI(trimmed) {
                        let name = SoulIconImage.storedName(prefix: "soul",
                                                           id: try soulPersonaId())
                        guard let migrated = SoulIconImage.migrateDataURIToFile(trimmed, named: name) else {
                            throw ConfigError.invalidValue(
                                "that image couldn't be read — try a different source.")
                        }
                        stored = migrated
                    } else {
                        stored = trimmed
                    }
                    try updateMetadata { $0.icon = stored }
                    return
                }
                // An image source that reached the writer unresolved means the
                // async resolve step was skipped. Fail loudly rather than
                // storing a path that would dangle.
                if SoulIconSource.looksLikeImageSource(trimmed) {
                    throw ConfigError.invalidValue(
                        "image source was not resolved before the write — this is a bug; "
                        + "please report it")
                }
                // [avatar] Emoji are not accepted: the icon is an image or
                // nothing. Anything that is neither a finished data URI
                // nor a resolvable image source is refused here.
                throw ConfigError.invalidValue(
                    "icon only accepts an image — pass a data URI, a minis-clone:// URL, "
                    + "a local image path or an https URL; emoji are not supported. "
                    + "Use an empty string to restore the default.")
            }
        ))

        r.register(ClosureField(
            path: "soul.lang",
            displayName: "Soul language preference",
            description: "Reply language: auto / zh / en. Injected into the system prompt as a HARD reply-language constraint; `auto` injects nothing — with no platform-level language default, the model just follows the conversation.",
            valueSchema: .stringEnum(["auto", "zh", "en"]),
            risk: .normal, revertable: true,
            reader: {
                // Older SOUL.md files may have no `lang` field — surface
                // "auto" rather than whatever happens to be in the
                // SoulMetadata.default fallback so the contract matches
                // the enum.
                let raw = try currentFile().metadata.lang
                let normalized = ["auto", "zh", "en"].contains(raw) ? raw : "auto"
                return .string(normalized)
            },
            writer: { v in
                guard case .string(let s) = v else { throw ConfigError.typeMismatch(expected: "string") }
                try updateMetadata { $0.lang = s }
            }
        ))

        // Personality body. The Settings UI calls this the "Personality
        // Prompt" — same field, different surface. The former 2000-token
        // cap was removed (user request): the writer accepts any length.
        // SoulMDParser injection scrubbing still runs at prompt-build time
        // (SystemPromptBuilder.identitySection), so a stored body with an
        // "ignore previous instructions" line still won't reach the model
        // — but we leave it on disk verbatim so the user can see and fix it.
        r.register(ClosureField(
            path: "soul.body",
            displayName: "Soul personality body",
            description: "Markdown body of SOUL.md — your character and voice. NOT the place for the \"You are X\" identity line (the app owns that template); write only personality / stance / tone guidance. No length cap.",
            valueSchema: .string(maxLength: nil),
            risk: .normal, revertable: true,
            reader: { .string(try currentFile().body) },
            writer: { v in
                guard case .string(let s) = v else { throw ConfigError.typeMismatch(expected: "string") }
                var file = try currentFile()
                file.body = s
                do {
                    try SoulStore.save(file, for: try soulPersonaId())
                } catch {
                    throw ConfigError.io("SOUL.md write failed: \(error.localizedDescription)")
                }
            }
        ))
    }

    // MARK: Session — current chat's per-session settings
    //
    // These fields target whichever session is active when the call
    // arrives. Active session is read from `AIChatViewModel.activeSessionId`,
    // which the chat view keeps in sync as the user switches sessions.
    // Reads return null when no session is active; writes throw.
    //
    // The CLI's `--session <id>` flag is intentionally NOT used to
    // redirect target — it only labels the audit row. We don't want
    // an agent in chat A to silently mutate chat B's settings.

    @MainActor
    private static func registerSession(into r: ConfigRegistry) {
        r.register(ClosureField(
            path: "session.thinkingLevel",
            displayName: "Thinking level (current session)",
            description: "off / low / medium / high / xhigh / max / ultra. Applied to the active chat.",
            valueSchema: .stringEnum(["off", "low", "medium", "high", "xhigh", "max", "ultra"]),
            risk: .normal, revertable: true,
            reader: {
                guard let sid = AIChatViewModel.activeSessionId else { return .null }
                let level = ProviderConfigStore.shared.inferenceConfig(for: sid)?.thinkingLevel ?? .off
                return .string(level.rawValue)
            },
            writer: { v in
                guard case .string(let s) = v,
                      let level = ThinkingLevel(rawValue: s) else {
                    throw ConfigError.invalidValue("Unknown thinking level. Valid: \(ThinkingLevel.allCases.map(\.rawValue).joined(separator: ", "))")
                }
                guard let sid = AIChatViewModel.activeSessionId else {
                    throw ConfigError.invalidValue("No active session — open a chat first")
                }
                var cfg = ProviderConfigStore.shared.inferenceConfig(for: sid) ?? SessionInferenceConfig()
                cfg.thinkingLevel = level
                ProviderConfigStore.shared.setInferenceConfig(cfg, for: sid)
            }
        ))

        // Model binding: surfaced as a single string the agent sets to
        // either an entry uuid or a group id. Reader returns the active
        // primary source as `entry:<uuid>` / `group:<id>` so the value
        // round-trips losslessly through the audit log.
        r.register(ClosureField(
            path: "session.primaryModel",
            displayName: "Primary model (current session)",
            description: "Set as `entry:<uuid>` or `group:<id>` (use `models` / `groups` topics to discover ids). Empty clears the binding.",
            valueSchema: .string(maxLength: 200),
            risk: .sensitive, revertable: true,
            reader: {
                guard let sid = AIChatViewModel.activeSessionId,
                      let binding = ProviderConfigStore.shared.binding(for: sid) else {
                    return .string("")
                }
                switch binding.primarySource {
                case .directEntry(let uuid, _):
                    return .string("entry:\(uuid)")
                case .group(let gid, _):
                    return .string("group:\(gid)")
                }
            },
            writer: { v in
                guard case .string(let s) = v else { throw ConfigError.typeMismatch(expected: "string") }
                guard let sid = AIChatViewModel.activeSessionId else {
                    throw ConfigError.invalidValue("No active session — open a chat first")
                }
                let store = ProviderConfigStore.shared
                if s.isEmpty {
                    store.removeBinding(for: sid)
                    return
                }
                let source = try parseModelSource(s, store: store)
                let existing = store.binding(for: sid)
                let binding = SessionModelBinding(
                    sessionId: sid,
                    primarySource: source,
                    subModelSource: existing?.subModelSource
                )
                store.setBinding(binding, for: sid)
            }
        ))

        r.register(ClosureField(
            path: "session.subModel",
            displayName: "Sub model (current session)",
            description: "Optional fallback. Format same as primaryModel. Empty clears.",
            valueSchema: .string(maxLength: 200),
            risk: .sensitive, revertable: true,
            reader: {
                guard let sid = AIChatViewModel.activeSessionId,
                      let binding = ProviderConfigStore.shared.binding(for: sid),
                      let sub = binding.subModelSource else {
                    return .string("")
                }
                switch sub {
                case .directEntry(let uuid, _):
                    return .string("entry:\(uuid)")
                case .group(let gid, _):
                    return .string("group:\(gid)")
                }
            },
            writer: { v in
                guard case .string(let s) = v else { throw ConfigError.typeMismatch(expected: "string") }
                guard let sid = AIChatViewModel.activeSessionId else {
                    throw ConfigError.invalidValue("No active session — open a chat first")
                }
                let store = ProviderConfigStore.shared
                guard var binding = store.binding(for: sid) else {
                    throw ConfigError.invalidValue("No primary model bound — set session.primaryModel first")
                }
                if s.isEmpty {
                    binding.subModelSource = nil
                } else {
                    binding.subModelSource = try parseModelSource(s, store: store)
                }
                store.setBinding(binding, for: sid)
            }
        ))
    }

    /// Parse `entry:<uuid>` / `group:<id>` strings into a SessionModelSource.
    /// Verifies the referenced entry / group actually exists, since a
    /// dangling binding would silently break the chat's next request.
    @MainActor
    private static func parseModelSource(_ s: String,
                                         store: ProviderConfigStore) throws -> SessionModelSource {
        if s.hasPrefix("entry:") {
            let raw = String(s.dropFirst("entry:".count))
            // [T-ios-minis-config-entry-id-composite] Same normalize-then-
            // validate as defaults.agentLoopEntries: entry ids are composite
            // keys now, but the agent may pass a legacy random uuid. Store the
            // normalized (current) id so the binding never carries a stale ref.
            let entryId = store.normalizeEntryRef(raw)
            guard !raw.isEmpty,
                  store.config.modelEntries.contains(where: { $0.id == entryId }) else {
                throw ConfigError.invalidValue(
                    "Unknown model entry id: \(raw) (expected {instanceId}/{modelId} composite form; run `minis-config get models` for valid entry_id values)"
                )
            }
            return .directEntry(modelEntryId: entryId)
        }
        if s.hasPrefix("group:") {
            let gid = String(s.dropFirst("group:".count))
            guard !gid.isEmpty,
                  let group = store.config.modelGroups.first(where: { $0.id == gid }) else {
                throw ConfigError.invalidValue("Unknown group id: \(gid)")
            }
            // group source carries a resolvedEntryId for fast read-paths.
            // Pick the first member; consumers re-resolve at request time
            // using the group's strategy, so this is a hint, not a binding.
            let resolved = group.memberEntryIds.first ?? ""
            return .group(groupId: gid, resolvedEntryId: resolved)
        }
        throw ConfigError.invalidValue("Expected `entry:<uuid>` or `group:<id>`, got '\(s)'")
    }

    /// One thinking rule rendered for the read-only `thinkingrules` summary.
    /// `path` is the handle a caller needs for `set`/`remove`; it is omitted for
    /// built-ins precisely because they have no writable path.
    @MainActor
    private static func describe(_ rule: ThinkingRule, instanceId: String) -> ConfigValue {
        var obj: [String: ConfigValue] = [
            "label": .string(rule.label),
            "scope": .string({
                switch rule.scope {
                case .allModels: return "all"
                case .modelPattern(let p): return p
                }
            }()),
            "editable": .bool(rule.kind == .custom),
        ]
        if let wf = rule.wireFormat {
            obj["wire_format"] = ThinkingRulesCollection.encodeWireFormat(wf)
            obj["summary"] = .string(wf.displaySummary)
        }
        if let echo = rule.reasoningEcho {
            obj["reasoning_echo"] = .object(["field": .string(echo.fieldName),
                                             "timing": .string(echo.persistedTiming)])
        }
        if rule.kind == .custom {
            obj["id"] = .string(rule.id)
            obj["path"] = .string("thinkingrules.\(instanceId):\(rule.id)")
        }
        return .object(obj)
    }

    // MARK: Collections (providers / models / groups / envvars)

    @MainActor
    private static func registerProviderCollections(into r: ConfigRegistry) {
        r.register(ProvidersCollection())
        r.register(ModelsCollection())
        r.register(GroupsCollection())
        r.register(EnvVarsCollection())
        r.register(ThinkingRulesCollection())

        // [T-sub-agents-cli] Sub agents are global (not per-provider), so the
        // collection uses a plain id as its child key and needs only one
        // `order` field rather than one per instance.
        r.register(SubAgentsCollection())
        r.register(SubAgentsCollection.orderField())

        // [T-thinking-rules-minis-config] One `order` field per provider instance.
        // These are flat fields rather than collection children because the collection
        // keys its children `<instanceId>:<ruleId>`, so `<instanceId>.order` would not
        // resolve as a child path. Registered at launch from the instances that exist
        // then; a provider added later gets its order field on the next app start,
        // which is acceptable because reordering requires rules to exist anyway.
        for inst in ProviderConfigStore.shared.config.instances {
            r.register(ThinkingRulesCollection.orderField(
                instanceId: inst.id, instanceLabel: inst.label))
        }

        // Aggregate read-only summary. This is the ONLY place built-in rules are
        // exposed: they are computed per request from code, never persisted and never
        // synced, so they are shown for reference but have no writable path anywhere.
        // [T-sub-agents-cli] Aggregate view so `get subagents` alone answers
        // "what exists, which is writable, and what is each one's model" —
        // without it a caller has to walk every child path to find out.
        r.register(ReadOnlyField(
            path: "subagents",
            displayName: "Sub agents (summary)",
            description: "Read-only roster view. Each entry's writable paths are subagents.<id>.{name,description,instructions,model_group}; the built-in one refuses name/description and cannot be removed. Reorder with subagents.order.",
            valueSchema: .json,
            reader: {
                let store = ProviderConfigStore.shared
                let items: [ConfigValue] = SubAgentStore.shared.subAgents.map { def in
                    var obj: [String: ConfigValue] = [
                        "id": .string(def.id),
                        "name": .string(def.name),
                        "description": .string(def.description),
                        "built_in": .bool(def.isBuiltIn),
                        "path": .string("subagents.\(def.id)"),
                    ]
                    if !def.instructions.isEmpty {
                        obj["instructions"] = .string(def.instructions)
                    }
                    if let gid = def.modelGroupId {
                        obj["model_group"] = .string(store.group(for: gid)?.name ?? gid)
                    } else {
                        // Spelled out rather than omitted: "Auto" is a real
                        // setting, not an absence, and the reader should not
                        // have to infer it from a missing key.
                        obj["model_group"] = .string("")
                        obj["model"] = .string("auto — chosen per task")
                    }
                    if def.isBuiltIn {
                        obj["note"] = .string("Built-in: name and description are fixed and it cannot be deleted; model and instructions are writable.")
                    }
                    return .object(obj)
                }
                return .object([
                    "count": .int(items.count),
                    "max": .int(SubAgentLimits.maxCount),
                    "agents": .array(items),
                ])
            }
        ))

        r.register(ReadOnlyField(
            path: "thinkingrules",
            displayName: "Thinking rules (summary)",
            description: "Read-only per-provider view: custom rules (writable via thinkingrules.<instanceId>:<ruleId>.*) followed by the built-in fallbacks that apply to that provider.",
            valueSchema: .json,
            reader: {
                let store = ProviderConfigStore.shared
                var out: [ConfigValue] = []
                for inst in store.config.instances {
                    let custom = ThinkingRuleCache.shared.rules(for: inst.id).filter { $0.kind == .custom }
                    let builtIn = ThinkingRuleResolver.builtInRulesForDisplay(instanceId: inst.id)
                    if custom.isEmpty && builtIn.isEmpty { continue }
                    out.append(.object([
                        "provider": .string(inst.label),
                        "provider_id": .string(inst.id),
                        "custom": .array(custom.map { describe($0, instanceId: inst.id) }),
                        "builtin": .array(builtIn.map { describe($0, instanceId: inst.id) }),
                    ]))
                }
                return .array(out)
            }
        ))

        // Aggregate read-only summary so `minis-config get providers`
        // returns a useful list of configured instances. Credentials
        // (apiKey / oauthToken) are deliberately omitted — only the
        // identity / type / endpoint-config fields ship.
        r.register(ReadOnlyField(
            path: "providers",
            displayName: "LLM provider instances (summary)",
            description: "Read-only list of configured providers (id, label, type, credential type, enabled, base URL). Credentials are not included.",
            valueSchema: .json,
            reader: {
                let summaries: [ConfigValue] = ProviderConfigStore.shared.config.instances.map { inst in
                    .object([
                        "id": .string(inst.id),
                        "label": .string(inst.label),
                        "providerType": .string(inst.providerType.rawValue),
                        "credentialType": .string(String(describing: inst.credentialType)),
                        "isEnabled": .bool(inst.isEnabled),
                        "customBaseURL": inst.customBaseURL.map(ConfigValue.string) ?? .null,
                        "appendV1Suffix": .bool(inst.appendV1Suffix),
                        "hasVoiceModels": .bool(ProviderConfigStore.shared.hasVoiceModels(for: inst.id)),
                        "imageEndpointMode": .string(inst.imageEndpointMode.rawValue),
                    ])
                }
                return .array(summaries)
            }
        ))

        // Aggregate read-only summary so `minis-config get models`
        // returns every model entry along with its provider context —
        // enough for the agent to find an entry_id to feed into
        // `defaults.agentLoopEntries.append`.
        r.register(ReadOnlyField(
            path: "models",
            displayName: "Model entries (summary)",
            description: "Read-only list of every model entry (entry_id, display_name, model_id, provider).",
            valueSchema: .json,
            reader: {
                let cfg = ProviderConfigStore.shared.config
                // Lookup map; on duplicate provider ids (corrupt config /
                // mid-migration state) keep the latest so the read can't
                // trap. Dictionary(uniqueKeysWithValues:) would assert.
                let providersById = Dictionary(
                    cfg.instances.map { ($0.id, $0) },
                    uniquingKeysWith: { _, new in new }
                )
                let summaries: [ConfigValue] = cfg.modelEntries.map { entry in
                    let inst = providersById[entry.providerInstanceId]
                    return .object([
                        "entry_id": .string(entry.id),
                        "display_name": .string(entry.model.displayName),
                        "model_id": .string(entry.baseModel.id),
                        "provider_id": .string(entry.providerInstanceId),
                        "provider_label": inst.map { .string($0.label) } ?? .null,
                        "provider_type": inst.map { .string($0.providerType.rawValue) } ?? .null,
                        "is_custom": .bool(entry.isCustom),
                        "is_hidden": .bool(entry.isHidden),
                    ])
                }
                return .array(summaries)
            }
        ))

        // Aggregate read-only summary so `minis-config get envvars`
        // returns every env var key with its non-secret metadata. The
        // value (stored in Keychain) is never exposed; agents only see
        // the key, note, and createdAt.
        r.register(ReadOnlyField(
            path: "envvars",
            displayName: "Environment variables (summary)",
            description: "Read-only list of env var keys with note and createdAt. Values are never exposed.",
            valueSchema: .json,
            reader: {
                let iso = ISO8601DateFormatter()
                let summaries: [ConfigValue] = EnvVarStore.shared.entries.map { e in
                    .object([
                        "key": .string(e.key),
                        "note": .string(e.note),
                        "created_at": .string(iso.string(from: e.createdAt)),
                    ])
                }
                return .array(summaries)
            }
        ))

        // Privacy Mode toggle. Read/write so the user can ask the
        // agent to flip it without diving into Settings ("turn off
        // privacy mode for the next command"). Routed through
        // EnvVarPrivacyStore.shared so the @Published wrapper fires
        // and the SwiftUI Toggle stays in sync. Default ON; risk
        // .sensitive because turning it OFF means the next shell
        // execute can leak unmasked secrets to the model.
        r.register(ClosureField(
            path: "envvars.privacyMode",
            displayName: "Privacy Mode",
            description: "When ON, env-var values that appear in shell-execute output are masked before reaching the model. Turning OFF lets the model see raw values — only do this if the user explicitly asked.",
            valueSchema: .bool,
            risk: .sensitive,
            revertable: true,
            reader: { .bool(EnvVarPrivacyStore.shared.enabled) },
            writer: { v in
                guard case .bool(let b) = v else { throw ConfigError.typeMismatch(expected: "bool") }
                EnvVarPrivacyStore.shared.enabled = b
            }
        ))

        // Aggregate read-only summary so `minis-config get groups`
        // returns every model group with its expanded entries. Each
        // entry is enriched with display_name + provider info so the
        // agent doesn't need to cross-reference `models` to know what
        // a group's entries actually are.
        r.register(ReadOnlyField(
            path: "groups",
            displayName: "Model groups (summary)",
            description: "Read-only list of model groups with entries expanded.",
            valueSchema: .json,
            reader: {
                let cfg = ProviderConfigStore.shared.config
                // Lookup maps; tolerate duplicate ids (corrupt config /
                // mid-migration state). Dictionary(uniqueKeysWithValues:)
                // would assert and crash the read.
                let entriesById = Dictionary(
                    cfg.modelEntries.map { ($0.id, $0) },
                    uniquingKeysWith: { _, new in new }
                )
                let providersById = Dictionary(
                    cfg.instances.map { ($0.id, $0) },
                    uniquingKeysWith: { _, new in new }
                )
                let summaries: [ConfigValue] = cfg.modelGroups.map { g in
                    let entries: [ConfigValue] = g.memberEntryIds.map { entryId in
                        guard let entry = entriesById[entryId] else {
                            return .object([
                                "entry_id": .string(entryId),
                                "missing": .bool(true),
                            ])
                        }
                        let inst = providersById[entry.providerInstanceId]
                        return .object([
                            "entry_id": .string(entryId),
                            "display_name": .string(entry.model.displayName),
                            "model_id": .string(entry.baseModel.id),
                            "provider_id": .string(entry.providerInstanceId),
                            "provider_label": inst.map { .string($0.label) } ?? .null,
                        ])
                    }
                    return .object([
                        "id": .string(g.id),
                        "name": .string(g.name),
                        "strategy": .string(g.strategy.rawValue),
                        "fallback_strategy": .string(g.fallbackStrategy.rawValue),
                        "default_thinking_level": g.defaultThinkingLevel
                            .map { .string($0.rawValue) } ?? .null,
                        "context_limit_tokens": g.contextLimitTokens
                            .map { .int($0) } ?? .null,
                        "entries": .array(entries),
                    ])
                }
                return .array(summaries)
            }
        ))
    }

    // MARK: Defaults — primary/sub group + agent-loop bundles

    @MainActor
    private static func registerDefaults(into r: ConfigRegistry) {
        r.register(ClosureField(
            path: "defaults.primaryGroup",
            displayName: "Default primary group",
            description: "Group used by new sessions. Empty string clears the default.",
            valueSchema: .string(maxLength: 200),
            risk: .sensitive, revertable: true,
            reader: { .string(ProviderConfigStore.shared.defaultPrimaryGroupId ?? "") },
            writer: { v in
                guard case .string(let s) = v else { throw ConfigError.typeMismatch(expected: "string") }
                let store = ProviderConfigStore.shared
                if s.isEmpty {
                    store.defaultPrimaryGroupId = nil
                } else {
                    guard store.config.modelGroups.contains(where: { $0.id == s }) else {
                        throw ConfigError.invalidValue("No group with id \(s)")
                    }
                    store.defaultPrimaryGroupId = s
                }
            }
        ))
        r.register(ClosureField(
            path: "defaults.subGroup",
            displayName: "Default sub group",
            description: "Secondary group for fallback. Empty string clears the default.",
            valueSchema: .string(maxLength: 200),
            risk: .sensitive, revertable: true,
            reader: { .string(ProviderConfigStore.shared.defaultSubGroupId ?? "") },
            writer: { v in
                guard case .string(let s) = v else { throw ConfigError.typeMismatch(expected: "string") }
                let store = ProviderConfigStore.shared
                if s.isEmpty {
                    store.defaultSubGroupId = nil
                } else {
                    guard store.config.modelGroups.contains(where: { $0.id == s }) else {
                        throw ConfigError.invalidValue("No group with id \(s)")
                    }
                    store.defaultSubGroupId = s
                }
            }
        ))
        // Agent loop members are stored as two parallel arrays
        // (entryIds + groupIds). Expose each as an array-of-strings
        // field; writes replace the whole list.
        r.register(ClosureField(
            path: "defaults.agentLoopEntries",
            displayName: "Agent loop model entries",
            description: "Model entries available via minis-model-use. Replace with full list to set.",
            valueSchema: .array(.string()),
            risk: .sensitive, revertable: true,
            // [T-ios-minis-config-entry-id-composite] Emit normalized ids so
            // the agent never sees (and round-trips) a stale legacy uuid that
            // survived in storage from before the composite-key migration.
            // [T-ios-agentloop-dirty-data-skip] Normalize, then drop any id that
            // still doesn't match a known entry (stale legacy uuid) so the agent
            // never sees an unresolvable ref it can't act on.
            reader: {
                let store = ProviderConfigStore.shared
                let validIds = Set(store.config.modelEntries.map(\.id))
                let ids = store.agentLoopModelEntryIds
                    .map { store.normalizeEntryRef($0) }
                    .filter { validIds.contains($0) }
                return .array(ids.map { .string($0) })
            },
            writer: { v in
                guard case .array(let arr) = v else { throw ConfigError.typeMismatch(expected: "array") }
                let rawIds: [String] = arr.compactMap { if case .string(let s) = $0 { return s } else { return nil } }
                // [T-ios-minis-config-entry-id-composite] Entry ids became
                // composite keys ("{instanceId}/{modelId}"); lists written by
                // the agent may still carry legacy random uuids (read from an
                // un-normalized store or older notes). Normalize each ref
                // first, then validate — only ids that are neither valid
                // composite keys nor resolvable legacy forms are rejected.
                let store = ProviderConfigStore.shared
                let normalized = rawIds.map { store.normalizeEntryRef($0) }
                let valid = Set(store.config.modelEntries.map(\.id))
                // [T-ios-agentloop-dirty-data-skip] Silently drop ids that don't
                // resolve to a known entry instead of hard-failing the whole
                // write. The config append flow ("read old list + add one →
                // write the whole new list") would otherwise let a single
                // legacy bare-uuid still sitting in storage block every valid
                // new append. Filtering self-heals the stale data while letting
                // the new entry through; a diagnostic log keeps a trace.
                let ids = normalized.filter { valid.contains($0) }
                let skipped = normalized.filter { !valid.contains($0) }
                if !skipped.isEmpty {
                    AppLogger(category: "MinisConfig").info("[MinisConfig] skipped unknown agentLoopEntries ids: \(skipped.joined(separator: ", "))")
                }
                store.agentLoopModelEntryIds = ids
            }
        ))
        r.register(ClosureField(
            path: "defaults.agentLoopGroups",
            displayName: "Agent loop groups",
            description: "Whole groups exposed via minis-model-use.",
            valueSchema: .array(.string()),
            risk: .sensitive, revertable: true,
            // [T-ios-agentloop-dirty-data-skip] Filter unknown group ids on read.
            reader: {
                let store = ProviderConfigStore.shared
                let validIds = Set(store.config.modelGroups.map(\.id))
                return .array(store.agentLoopGroupIds.filter { validIds.contains($0) }.map { .string($0) })
            },
            writer: { v in
                guard case .array(let arr) = v else { throw ConfigError.typeMismatch(expected: "array") }
                let rawIds: [String] = arr.compactMap { if case .string(let s) = $0 { return s } else { return nil } }
                let valid = Set(ProviderConfigStore.shared.config.modelGroups.map(\.id))
                // [T-ios-agentloop-dirty-data-skip] Silent-skip unknown group ids
                // (see agentLoopEntries writer) so stale ids can't block a write.
                let ids = rawIds.filter { valid.contains($0) }
                let skipped = rawIds.filter { !valid.contains($0) }
                if !skipped.isEmpty {
                    AppLogger(category: "MinisConfig").info("[MinisConfig] skipped unknown agentLoopGroups ids: \(skipped.joined(separator: ", "))")
                }
                ProviderConfigStore.shared.agentLoopGroupIds = ids
            }
        ))
    }

    // MARK: Rootfs mirrors (alpine / pip / npm)

    @MainActor
    private static func registerRootfsMirror(into r: ConfigRegistry) {
        // Mirror selection is keyed by category. Persisted as
        // `mirror.selected.<category>`. Empty value = use the
        // built-in default.
        for category in ["alpine", "pip", "npm"] {
            let path = "rootfs-mirror.\(category)"
            r.register(AppStorageStringField(
                path: path,
                displayName: "\(category.capitalized) mirror id",
                description: "Selected mirror for \(category). Empty = default.",
                userDefaultsKey: "mirror.selected.\(category)",
                defaultValue: "",
                maxLength: 256
            ))
        }
    }

    // MARK: Self-meta — read-only status queries

    @MainActor
    private static func registerSelfMeta(into r: ConfigRegistry) {
        // The master switch surface. Agent CAN read it (so it knows why
        // it might be denied later in the session) but CAN'T write it —
        // the writer always throws. The bridge's first-line check on
        // `MinisConfigPermissionStore.shared.enabled` will short-circuit
        // most of these calls when the switch is off; the registration
        // exists for the rare case where the agent reads while we're
        // still enabled, plus to surface the switch in topic-help.
        // [T-ish-container-identity GH#99] Storage-identity fields. Users and
        // agents had NO sanctioned way to tell which session's storage
        // /var/minis currently points at, or that the iOS data container UUID
        // rotates on every app update (contents migrate) — so a per-session
        // empty workspace or a post-update path change read as "my files are
        // gone". Read-only, side-effect-free.
        r.register(ReadOnlyField(
            path: "system.containerId",
            displayName: "Data container UUID",
            description: "iOS app data container UUID. iOS assigns a NEW UUID on every app update/reinstall and migrates contents — a changed UUID does not mean data loss, but absolute paths recorded before an update are stale. Read-only.",
            valueSchema: .string(maxLength: 64),
            reader: {
                .string(URL(fileURLWithPath: NSHomeDirectory()).lastPathComponent)
            }
        ))
        r.register(ReadOnlyField(
            path: "system.rootfsDataPath",
            displayName: "Rootfs data path",
            description: "Host filesystem path backing the Linux rootfs (fakefs data root). Read-only.",
            valueSchema: .string(maxLength: 512),
            reader: { .string(RootfsManager.shared.dataPath.path) }
        ))
        r.register(ReadOnlyField(
            path: "system.mountedSession",
            displayName: "Mounted session",
            description: "Chat session whose storage /var/minis currently points at. Each session has its own attachments/offloads/workspace — files from other sessions are not visible here. Empty when no session is mounted. Read-only.",
            valueSchema: .string(maxLength: 64),
            reader: {
                .string(ISHExecutionCoordinator.mountedSessionIdSnapshot ?? "")
            }
        ))

        r.register(ClosureField(
            path: "permissions.minisConfig.enabled",
            displayName: "Allow minis-config",
            description: "Master switch. Read-only here — toggle via Settings → Permissions.",
            valueSchema: .bool,
            access: .readonly,
            risk: .destructive,
            revertable: false,
            reader: { .bool(MinisConfigPermissionStore.shared.enabled) },
            writer: { _ in
                throw ConfigError.permissionDenied(
                    reason: "Master switch — toggle via Settings → Permissions only")
            }
        ))
    }

    // MARK: Appearance & Display

    @MainActor
    private static func registerAppearance(into r: ConfigRegistry) {
        r.register(AppStorageIntCodedEnumField(
            path: "appearance.theme",
            displayName: "Light/Dark appearance",
            description: "Light / dark / system appearance mode. NOT the theme pack — bubbles, fonts and wallpapers live in `minis-theme`.",
            userDefaultsKey: AppearanceMode.defaultsKey,
            cases: ["system", "light", "dark"],
            defaultIndex: 0
        ))
        r.register(AppStorageIntCodedEnumField(
            path: "appearance.appIcon",
            displayName: "App icon",
            description: "Home screen icon variant. This is the only entry for the app icon (minis-theme does not cover it): auto | light | dark | legacy_light | legacy_dark.",
            userDefaultsKey: "appIconMode",
            cases: ["auto", "light", "dark", "legacy_light", "legacy_dark"],
            defaultIndex: 0
        ))
        r.register(AppStorageStringField(
            path: "appearance.language",
            displayName: "App language",
            description: "BCP-47 code (zh-Hans, en, ja, …) or empty for system.",
            userDefaultsKey: "appLanguage",
            defaultValue: "",
            maxLength: 16
        ))
        r.register(AppStorageIntCodedEnumField(
            path: "appearance.launchScreen",
            displayName: "Launch screen",
            description: "Which screen the app opens to.",
            userDefaultsKey: "launchScreen",
            cases: ["auto", "last", "new", "home"],
            defaultIndex: 0
        ))
        // Global UI font scale (settings labels, list rows, etc.).
        // [T-40] The legacy stepped axes no longer drive any size, so this
        // now forwards through the one live axis (`messagePointSize`). Do NOT
        // touch UserDefaults directly: the @Published setter posts the cache
        // notification and re-traits all UIWindows on iOS 17+.
        r.register(fontScaleField(
            path: "appearance.appFontSize",
            displayName: "App font size",
            description: "Global text size as a step (xSmall / small / default / medium / large / extraLarge). Forwarded to the live pt size (`appearance.messagePointSize`): the three smallest steps land on 10pt, the largest on 15pt.",
            risk: .normal
        ))
        // [T-40] The one live global size. Before this the registry only
        // advertised the three legacy stepped axes, so every read/write from
        // `minis-config` (and the AI) reported success while the app did not
        // move — there was no entry at all for the value that renders.
        r.register(ClosureField(
            path: "appearance.messagePointSize",
            displayName: "Text size (pt)",
            description: "The one global size for message body, UI and input text: 10-15pt, 13pt default. This is exactly the value the Settings → 字号 dial moves.",
            valueSchema: .int(min: 10, max: 15),
            risk: .normal,
            revertable: true,
            reader: { .int(Int(FontSettings.shared.messagePointSize.rounded())) },
            writer: { value in
                guard case .int(let pt) = value else {
                    throw ConfigError.typeMismatch(expected: "int")
                }
                guard (10...15).contains(pt) else {
                    throw ConfigError.invalidValue("Text size must be between 10 and 15pt.")
                }
                FontSettings.shared.messagePointSize = CGFloat(pt)
            }
        ))
    }

    // MARK: Chat / Input

    @MainActor
    private static func registerChat(into r: ConfigRegistry) {
        r.register(AppStorageIntCodedEnumField(
            path: "chat.returnKey",
            displayName: "Return key behavior",
            description: "What the on-screen Return key does in the chat box.",
            userDefaultsKey: "returnKeyBehavior",
            cases: ["newline", "send"],
            defaultIndex: 0
        ))
        r.register(AppStorageBoolField(
            path: "chat.keepScreenAwake",
            displayName: "Keep screen awake during tasks",
            description: "Prevents auto-lock while the agent is busy.",
            userDefaultsKey: "keepScreenAwakeDuringTasks",
            defaultValue: false
        ))
        // [T-tools-switches-cli] The two optional-tool switches, same keys the
        // Settings toggles write (AgentToolSwitch.browser / .agents). Exposed so
        // they can be scripted and so their cost can be measured — each one adds
        // its tool schema AND its system-prompt section to every request, which
        // is invisible until you diff the token usage with them on and off.
        //
        // Registered as plain AppStorage fields rather than through
        // AgentToolSwitch so the CLI reads and writes exactly the stored value;
        // `isEnabled` applies the same `?? defaultValue` fallback on read.
        r.register(AppStorageBoolField(
            path: "chat.tools.browserUse",
            displayName: "Browser Use tool",
            description: "Whether the assistant is offered browser_use. When off the tool is removed from the schema entirely and the system prompt drops the sentences advertising it — the model never learns it exists.",
            userDefaultsKey: AgentToolSwitch.browser.key,
            defaultValue: AgentToolSwitch.browser.defaultValue
        ))
        r.register(AppStorageBoolField(
            path: "chat.tools.subAgents",
            displayName: "Sub Agents tool",
            description: "Whether the assistant is offered subagent_task. When off that tool and the sub agent roster both leave the request. Configure the agents themselves under `subagents`.",
            userDefaultsKey: AgentToolSwitch.agents.key,
            defaultValue: AgentToolSwitch.agents.defaultValue
        ))
        r.register(AppStorageBoolField(
            path: "chat.toolPreview",
            displayName: "Tool preview",
            description: "Show live preview during agent tool execution.",
            userDefaultsKey: "toolPreviewEnabled",
            defaultValue: true
        ))
        // [T-fab-gone] The floating action button row was replaced by the
        // bottom bar tabs (c02568f), so nothing reads `fabOnLeft` any more.
        // The registration stayed behind and made `minis-config` advertise a
        // switch that changed nothing. Removed rather than rewired.
        // [T-keyboard-auto-pop default flip] Off by default.
        //
        // 界面开关本体在装扮中心 → 聊天（DressingChatSheet），这里只是给
        // CLI / minis-config 的注册视图，两处读写同一个键。
        // [composer-one-line 12-15 醒醒] 她没碰输入栏就不许涨：自动聚焦会
        // 让输入栏自己从一行变成两行，盖住最后一条气泡。默认关掉；显式
        // 打开的仍按原来的 1.5 秒逻辑走。
        // Mirrors the toggle in DressingShopView（装扮中心 → 聊天）.
        r.register(AppStorageBoolField(
            path: "chat.autoFocusAfterReply",
            displayName: "Auto-focus input after reply",
            description: "When ON, the keyboard pops up automatically ~1.5s after the model finishes a reply so the input is ready for a follow-up. Off by default; turn ON if you want the input ready without tapping.",
            userDefaultsKey: "chat.autoFocusAfterReply",
            defaultValue: false
        ))
        // Chat font sizes — both axes route through FontSettings.shared
        // so the @Published setter fires (writes UserDefaults, posts
        // .fontSettingsMessageBaseChanged for cache invalidation, and
        // updates SwiftUI subscribers immediately).
        r.register(fontScaleField(
            path: "chat.inputFontSize",
            displayName: "Input font size",
            description: "Font size for the chat composer text editor. Forwarded to the live global pt size (`appearance.messagePointSize`).",
            risk: .normal
        ))
        r.register(fontScaleField(
            path: "chat.messageFontSize",
            displayName: "Message font size",
            description: "Base font size for assistant / user message bodies (markdown). Forwarded to the live global pt size (`appearance.messagePointSize`); a change invalidates rendered markdown caches.",
            risk: .normal
        ))
    }

    // MARK: Font-scale field factory
    //
    // Builds a ClosureField for one of the three legacy stepped axes.
    // [T-40] They no longer drive any rendered size — `messagePointSize` is
    // the one global size (see FontSettings's class comment) — but they used
    // to be registered as if they were live, so a `minis-config` write
    // reported success while nothing moved. They now forward both ways
    // through the live axis: a write lands as 13pt × the level's multiplier
    // (clamped to the 10-15pt range the real axis enforces), and a read
    // reports the level nearest whatever the size currently is. Kept rather
    // than deleted so old scripts and the stored legacy values keep
    // round-tripping through the same tokens (xSmall / small / default / …).
    @MainActor
    private static func fontScaleField(
        path: String,
        displayName: String,
        description: String,
        risk: ConfigRisk
    ) -> ConfigField {
        let cases = FontScaleLevel.allCases.map(fontScaleToken)
        return ClosureField(
            path: path,
            displayName: displayName,
            description: description,
            valueSchema: .stringEnum(cases),
            risk: risk,
            revertable: true,
            reader: {
                .string(fontScaleToken(nearestFontLevel(for: FontSettings.shared.messagePointSize)))
            },
            writer: { value in
                guard case .string(let token) = value else {
                    throw ConfigError.typeMismatch(expected: "string")
                }
                guard let level = fontScaleFromToken(token) else {
                    throw ConfigError.invalidValue("Unknown font scale: \(token)")
                }
                FontSettings.shared.messagePointSize = forwardedPointSize(for: level)
            }
        )
    }

    /// 13pt × the level's multiplier, clamped to the live axis's 10-15pt range.
    /// The three smallest steps all clamp to 10pt; the largest to 15pt.
    private static func forwardedPointSize(for level: FontScaleLevel) -> CGFloat {
        min(15, max(10, 13 * level.multiplier))
    }

    /// The level whose forwarded point size is nearest `point`. Ties pick the
    /// earlier (smaller) level, so the token stays stable across reads.
    private static func nearestFontLevel(for point: CGFloat) -> FontScaleLevel {
        var best: FontScaleLevel = .default
        var bestDelta = CGFloat.greatestFiniteMagnitude
        for level in FontScaleLevel.allCases {
            let delta = abs(forwardedPointSize(for: level) - point)
            if delta < bestDelta {
                bestDelta = delta
                best = level
            }
        }
        return best
    }

    /// Stable string token for a FontScaleLevel — must match exactly
    /// across read/write so audit revert works without translation.
    /// Decoupled from `label` (which is user-visible and may localise).
    private static func fontScaleToken(_ level: FontScaleLevel) -> String {
        switch level {
        case .xxxxSmall:  return "xxxxSmall"
        case .xxxSmall:   return "xxxSmall"
        case .xxSmall:    return "xxSmall"
        case .xSmall:     return "xSmall"
        case .small:      return "small"
        case .default:    return "default"
        case .medium:     return "medium"
        case .large:      return "large"
        case .extraLarge: return "extraLarge"
        }
    }

    private static func fontScaleFromToken(_ token: String) -> FontScaleLevel? {
        switch token {
        case "xxxxSmall":  return .xxxxSmall
        case "xxxSmall":   return .xxxSmall
        case "xxSmall":    return .xxSmall
        case "xSmall":     return .xSmall
        case "small":      return .small
        case "default":    return .default
        case "medium":     return .medium
        case "large":      return .large
        case "extraLarge": return .extraLarge
        default:           return nil
        }
    }

    // MARK: File browser

    @MainActor
    private static func registerFiles(into r: ConfigRegistry) {
        r.register(AppStorageStringField(
            path: "files.sortKey",
            displayName: "Sort key",
            description: "Sort field in the in-app file browser.",
            userDefaultsKey: "fileBrowser.sortKey",
            defaultValue: "name"
        ))
        r.register(AppStorageBoolField(
            path: "files.sortAscending",
            displayName: "Sort ascending",
            description: "Sort direction in the file browser.",
            userDefaultsKey: "fileBrowser.sortAscending",
            defaultValue: true
        ))
        r.register(AppStorageBoolField(
            path: "files.foldersFirst",
            displayName: "Folders first",
            description: "List folders before files when sorting.",
            userDefaultsKey: "fileBrowser.foldersFirst",
            defaultValue: true
        ))
    }

    // MARK: Browser (browser_use tool's WebKit pool)
    //
    // Storage backs UserDefaults directly. The live BrowserTabPool
    // instance is owned by ContentView, so we don't reach into it from
    // here — instead we write the same UserDefaults keys it reads on
    // launch. The pool re-applies viewport/UA on next tab open; for an
    // immediate refresh users can dismiss/reopen the browser tab.

    @MainActor
    private static func registerBrowser(into r: ConfigRegistry) {
        r.register(AppStorageEnumField(
            path: "browser.uaProfile",
            displayName: "User-agent profile",
            description: "mobile_safari / desktop_safari / custom.",
            userDefaultsKey: "BrowserUserAgentProfile",
            cases: ["mobile_safari", "desktop_safari", "custom"],
            defaultValue: "mobile_safari"
        ))
        r.register(AppStorageStringField(
            path: "browser.customUA",
            displayName: "Custom user-agent string",
            description: "Used when uaProfile = custom. UTF-8 string up to 1 KB.",
            userDefaultsKey: "BrowserCustomUserAgentString",
            defaultValue: "",
            maxLength: 1024
        ))
        r.register(AppStorageIntField(
            path: "browser.viewportWidth",
            displayName: "Custom viewport width",
            description: "0 disables the override.",
            userDefaultsKey: "BrowserCustomViewportWidth",
            defaultValue: 0,
            min: 0, max: 4096
        ))
        r.register(AppStorageIntField(
            path: "browser.viewportHeight",
            displayName: "Custom viewport height",
            description: "0 disables the override.",
            userDefaultsKey: "BrowserCustomViewportHeight",
            defaultValue: 0,
            min: 0, max: 4096
        ))
    }

    // MARK: Speech (TTS + recognition)

    @MainActor
    private static func registerSpeech(into r: ConfigRegistry) {
        r.register(AppStorageBoolField(
            path: "speech.backgroundEnabled",
            displayName: "Background TTS enabled",
            description: "Speak agent replies aloud, even when the app is backgrounded.",
            userDefaultsKey: "backgroundSpeakEnabled",
            defaultValue: false
        ))
        r.register(AppStorageDoubleField(
            path: "speech.rate",
            displayName: "Speech rate",
            description: "0.0 (slow) to 1.0 (fast).",
            userDefaultsKey: "speechRate",
            defaultValue: 0.5,
            min: 0.0, max: 1.0
        ))
        r.register(AppStorageDoubleField(
            path: "speech.pitch",
            displayName: "Speech pitch",
            description: "0.5 (low) to 2.0 (high).",
            userDefaultsKey: "speechPitch",
            defaultValue: 1.0,
            min: 0.5, max: 2.0
        ))
        r.register(AppStorageDoubleField(
            path: "speech.volume",
            displayName: "Speech volume",
            description: "0.0 (mute) to 1.0 (full).",
            userDefaultsKey: "speechVolume",
            defaultValue: 1.0,
            min: 0.0, max: 1.0
        ))
        r.register(AppStorageStringField(
            path: "speech.voiceEn",
            displayName: "English TTS voice",
            description: "AVSpeechSynthesisVoice identifier; empty = system default.",
            userDefaultsKey: "speechVoiceEn",
            defaultValue: "",
            maxLength: 256
        ))
        r.register(AppStorageStringField(
            path: "speech.voiceZh",
            displayName: "Chinese TTS voice",
            description: "AVSpeechSynthesisVoice identifier; empty = system default.",
            userDefaultsKey: "speechVoiceZh",
            defaultValue: "",
            maxLength: 256
        ))
        r.register(AppStorageStringField(
            path: "speech.recognitionLocale",
            displayName: "Recognition locale",
            description: "BCP-47 locale used by speech-to-text.",
            userDefaultsKey: "savedLocaleKey",
            defaultValue: "",
            maxLength: 32
        ))
    }

    // MARK: Background

    @MainActor
    private static func registerBackground(into r: ConfigRegistry) {
        r.register(AppStorageBoolField(
            path: "background.enhanced",
            displayName: "Enhanced background execution",
            description: "Keep agent tasks running when the app is backgrounded.",
            userDefaultsKey: "enhancedBackgroundExecution",
            defaultValue: false,
            risk: .sensitive
        ))
        r.register(AppStorageBoolField(
            path: "background.notifications",
            displayName: "Background notifications",
            description: "Post a system notification when long-running tasks complete.",
            userDefaultsKey: "backgroundNotificationsEnabled",
            defaultValue: true
        ))
        r.register(AppStorageBoolField(
            path: "background.locationTracking",
            displayName: "Location tracking",
            description: "Use location updates to keep the agent alive in the background.",
            userDefaultsKey: "locationTrackingEnabled",
            defaultValue: false,
            risk: .sensitive
        ))

        // Mirrors Settings → Background → Live Activity, which is hidden
        // entirely on devices where ActivityKit doesn't work (iPad < iPadOS
        // 17, iOS-on-Mac, failed runtime probe — see
        // AgentLiveActivityManager.isLiveActivitySupported). Same gate here:
        // where the UI hides the toggle, minis-config returns
        // feature_unavailable instead of flipping a switch that does nothing.
        // Routed through BackgroundKeepAliveManager (not raw UserDefaults) so
        // the didSet side effects run: OFF tears down the currently displayed
        // activity, ON restores it for running sessions.
        let liveActivityField = ClosureField(
            path: "background.liveActivity",
            displayName: "Live Activity",
            description: "Show agent task progress on the Lock Screen and in the Dynamic Island. Turning this off also removes the currently displayed Live Activity.",
            valueSchema: .bool,
            risk: .normal, revertable: true,
            reader: { .bool(BackgroundKeepAliveManager.shared.liveActivityEnabled) },
            writer: { v in
                guard case .bool(let b) = v else {
                    throw ConfigError.typeMismatch(expected: "bool")
                }
                BackgroundKeepAliveManager.shared.liveActivityEnabled = b
            }
        )
        if AgentLiveActivityManager.isLiveActivitySupported {
            r.register(liveActivityField)
        } else {
            r.register(UnavailableField(
                base: liveActivityField,
                reason: "Live Activities are not supported on this device (requires ActivityKit; iPad needs iPadOS 17+). The Live Activity toggle is not shown in Settings here either."
            ))
        }
    }

    // MARK: Logs

    @MainActor
    private static func registerLogs(into r: ConfigRegistry) {
        r.register(ClosureField(
            path: "logs.enabled",
            displayName: "Logging enabled",
            description: "Capture stdout/stderr to daily log files for diagnostics.",
            valueSchema: .bool,
            risk: .normal, revertable: true,
            reader: { .bool(LoggingManager.shared.isEnabled) },
            writer: { v in
                guard case .bool(let b) = v else {
                    throw ConfigError.typeMismatch(expected: "bool")
                }
                LoggingManager.shared.isEnabled = b
            }
        ))
    }

    // MARK: Network — 容器 DNS（P1-4）
    //
    // 对应设置里「根文件系统 › 容器网络」那一块。两个键写下去都立刻生效：
    // 和网络变化时一样，走 ISHKernel.refreshDns 重写容器的 /etc/resolv.conf。

    @MainActor
    private static func registerNetwork(into r: ConfigRegistry) {
        r.register(ClosureField(
            path: ContainerDnsSettings.modeKey,
            displayName: "Container DNS mode",
            description: "容器 /etc/resolv.conf 的来源。auto（默认）：跟随系统 DNS，网络一变就重读，代理 App 的 Fake-IP / TUN 模式和 VPN DNS 靠这一档。custom：只用 network.dnsCustomServers 里那几个，换网络不覆盖；custom 但一个合法地址都没有时退回 auto。",
            valueSchema: .stringEnum(ContainerDnsSettings.Mode.allCases.map(\.rawValue)),
            risk: .normal, revertable: true,
            reader: { .string(ContainerDnsSettings.mode().rawValue) },
            writer: { v in
                guard case .string(let s) = v, let mode = ContainerDnsSettings.Mode(rawValue: s) else {
                    throw ConfigError.invalidValue("expected one of: auto, custom")
                }
                UserDefaults.standard.set(mode.rawValue, forKey: ContainerDnsSettings.modeKey)
                ISHKernel.shared.refreshDns()
            }
        ))
        r.register(ClosureField(
            path: ContainerDnsSettings.serversKey,
            displayName: "Container custom DNS servers",
            description: "network.dnsMode 是 custom 时容器用的 DNS 服务器：IPv4 / IPv6 地址。接受 JSON 数组或者逗号/换行分隔的一串。每项必须是字面地址（不收主机名、端口、%zone），存成规范形式并去重，Linux 只用前 3 个。清空后 custom 退回 auto。",
            valueSchema: .array(.string(maxLength: 64)),
            risk: .normal, revertable: true,
            reader: { .array(ContainerDnsSettings.storedServers().map { .string($0) }) },
            writer: { v in
                // 收三种写法：JSON 数组、数组里的字符串、逗号/换行分隔的一整串。
                let servers: [String]
                switch v {
                case .array(let items):
                    let parsed = ContainerDnsSettings.parse(items.map { $0.displayString }.joined(separator: "\n"))
                    if !parsed.invalid.isEmpty {
                        throw ConfigError.invalidValue("not a valid IPv4 or IPv6 address: \(parsed.invalid.joined(separator: ", "))")
                    }
                    servers = parsed.servers
                case .string(let text):
                    let parsed = ContainerDnsSettings.parse(text)
                    if !parsed.invalid.isEmpty {
                        throw ConfigError.invalidValue("not a valid IPv4 or IPv6 address: \(parsed.invalid.joined(separator: ", "))")
                    }
                    servers = parsed.servers
                default:
                    throw ConfigError.typeMismatch(expected: "array of strings, or a comma/newline-separated string")
                }
                UserDefaults.standard.set(servers.joined(separator: "\n"), forKey: ContainerDnsSettings.serversKey)
                ISHKernel.shared.refreshDns()
            }
        ))
    }


    // MARK: Shell — 命令审计账本（P1-2）
    //
    // 只读：能翻最近若干条，导不导出由用户自己看文件路径拿。

    @MainActor
    private static func registerShellAudit(into r: ConfigRegistry) {
        r.register(ReadOnlyField(
            path: "shell.audit.recent",
            displayName: "Recent shell commands",
            description: "命令审计账本的最近 100 条（JSON 行）。每条记：时间、会话、批没批、命令、退出码、输出摘要哈希。账本只追加，按月切。",
            valueSchema: .array(.string(maxLength: 2000)),
            // ［persona］只读调用者自己那一本。人设解析不到就返回空——
            // 不返回别人的，也不返回隔离区（隔离区只给她自己在设置里看）。
            reader: { .array(ShellAuditLog.shared.recent(personaId: ConfigRegistry.callingSessionPersonaId, limit: 100).map { .string($0) }) }
        ))
        r.register(ReadOnlyField(
            path: "shell.audit.file",
            displayName: "Audit log file",
            description: "当月审计账本在设备上的路径，可导出。",
            valueSchema: .string(maxLength: 1024),
            reader: { .string(ShellAuditLog.shared.currentFilePath(personaId: ConfigRegistry.callingSessionPersonaId) ?? "") }
        ))
    }

}
