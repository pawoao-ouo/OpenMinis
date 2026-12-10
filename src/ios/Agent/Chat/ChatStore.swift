import Foundation
import SQLite3
import SwiftAnthropic
import UIKit
import os.log

private let logger = AppLogger(category: "ChatStore")
private let storeLogger = AppLogger(category: "ChatStore")
/// [T-memory-enabled-new-session-bug DIAG] dedicated category so the
/// memory-toggle trace is grep-able (`[MemDiag]`) without ChatStore noise.
private let memDiagLogger = AppLogger(category: "MemDiag")

// MARK: - Data Model

/// A chat session (conversation thread).
struct ChatSession: Identifiable, Codable, Hashable {
    let id: String
    var title: String?
    var category: String?
    let modelId: String
    let createdAt: Date
    var updatedAt: Date
    var lastMessage: String?
    var source: String?       // e.g. "shortcut" for Shortcuts-triggered sessions
    var lastSyncedAt: Date?   // legacy remote-origin marker (sync removed; always nil locally)
    var remoteDeviceId: String?   // legacy remote-origin marker (sync removed; always nil locally)
    var remoteDeviceName: String? // legacy remote-origin marker (sync removed; always nil locally)
    var pinnedAt: Date?       // non-nil if session is pinned; timestamp of when it was pinned
    var folderId: String?     // non-nil if filed into a folder; NULL = ungrouped
    /// [batch7][T-p1-delegate-task] Non-nil ⇒ this is a hidden CHILD session
    /// (a sub agent run spawned by `subagent_task`). Visibility is derived
    /// from this one column: nil → home list; set → reachable only from the
    /// parent (the transcript sheet).
    var parentSessionId: String?
    /// The parent's `subagent_task` tool_use id that spawned this child, or
    /// nil for a child created without a tool block (scheduled).
    var parentToolUseId: String?
    /// ［persona］归属人设 id。nil = 老数据，视为默认人设。
    var personaId: String? = nil
    /// [batch6b / W3A-08] Last METADATA edit (rename/category/pin/folder/
    /// memory/model). nil on rows written before the column existed — sync
    /// falls back to updatedAt for those. Message activity never touches it.
    var metaUpdatedAt: Date? = nil

    /// Whether this session is from a remote device (read-only).
    var isRemote: Bool { remoteDeviceId != nil }

    /// Whether this session is pinned to the top of the list.
    var isPinned: Bool { pinnedAt != nil }

    /// Whether this session is a hidden child of another session.
    var isChild: Bool { parentSessionId != nil }

    /// Whether this session belongs to a folder.
    var isFiled: Bool { folderId != nil }

    // MARK: - Equatable / Hashable (cheap, content-via-proxy)
    //
    // [T-ios-session-list-equatable-jank] The compiler-synthesized
    // `==`/`hash` compared EVERY stored field — including the long
    // `lastMessage` / `title` strings. SwiftUI's sidebar `ForEach(groupedSessions)`
    // makes AttributeGraph deep-compare the whole `[ChatSession]` array on every
    // transaction flush (session switch, tap, foreground, restore). In
    // DEBUG that synthesized `String.==` runs the Unicode NFC normalization
    // slow path (no inlining / ARC elision), and across a long session list it
    // pinned the main thread for 1–2s+ (HangDetector: ChatSession
    // __derived_struct_equals → _stringCompareSlow → _NFCNormalizer). Release
    // optimizes it away, which is why Release didn't stall.
    //
    // Replace with an explicit cheap comparison: identity + the short
    // change-driving fields, using `updatedAt` as the proxy for the heavy
    // `lastMessage` (and any other body content) — every content mutation bumps
    // `updatedAt`, so we never need to NFC-compare the long string to detect a
    // change. `title`/`category`/`source` ARE compared (they can change without
    // a content write, e.g. rename / categorize) but they're short. Net: the
    // sidebar diff no longer touches the long strings.
    static func == (lhs: ChatSession, rhs: ChatSession) -> Bool {
        lhs.id == rhs.id
            && lhs.updatedAt == rhs.updatedAt
            && lhs.pinnedAt == rhs.pinnedAt
            // `folderId` MUST be compared: moving a session between folders
            // changes neither `updatedAt` nor any other compared field, so
            // without this the sidebar would keep rendering the row in its old
            // section until some unrelated mutation bumped the diff.
            && lhs.folderId == rhs.folderId
            // Promotion (clearing the parent) must re-sort the list.
            && lhs.parentSessionId == rhs.parentSessionId
            && lhs.title == rhs.title
            && lhs.category == rhs.category
            && lhs.source == rhs.source
            && lhs.lastSyncedAt == rhs.lastSyncedAt
            && lhs.remoteDeviceId == rhs.remoteDeviceId
            && lhs.remoteDeviceName == rhs.remoteDeviceName
        // Intentionally NOT comparing `lastMessage` (long string; `updatedAt`
        // is its change proxy) or the immutable `modelId` / `createdAt`.
    }

    func hash(into hasher: inout Hasher) {
        // Mirror ==: cheap, identity + updatedAt. Avoids hashing long strings.
        hasher.combine(id)
        hasher.combine(updatedAt)
    }
}

/// A user-created folder that groups sessions on the home list.
///
/// Named "Folder" rather than "Group" on purpose: the codebase already has
/// three other "group"s — `ModelGroup` (the LLM provider fallback group behind
/// the home FAB's "New Chat with Group"), the `__grp__` draft-session id
/// encoding (which embeds a ModelGroup id), and SwiftUI's `Group {}`.
///
/// Identity is a locally generated UUID, and `name` deliberately carries no
/// uniqueness constraint:
///
/// - **Why not key on the name.** Renaming would stop being a single-field
///   edit and become an identity change (delete old key, create new key,
///   migrate every member). That multi-row operation tears across devices: if
///   device A renames while device B files sessions under the old name, B's
///   sessions end up referencing a key that no longer exists and silently fall
///   back to ungrouped. With a UUID, a rename is one LWW field on `FolderV2`
///   and members are untouched.
/// - **Why duplicate names are allowed.** Two devices each creating "Work"
///   offline produce two distinct UUIDs, and both are kept. Auto-merging is
///   irreversible and two same-named folders are not necessarily the same
///   thing; the user can always move sessions across and dissolve the leftover.
///   Consequence: any *name-based* lookup must tolerate multiple matches (see
///   `findFolderByName`).
struct ChatFolder: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var icon: String?         // SF Symbol name; nil = use the composed icon
    var color: String?        // theme color token
    var origin: String        // "manual" | "ai" — provenance only, no behavior
    var sortIndex: Int        // reserved for V2 drag-reorder
    var pinnedAt: Date?       // non-nil = folder pinned above unpinned folders
    /// One-sentence description (≤100 chars). Auto-grouping context; never
    /// rendered in the home list, but shown as the Move-to-Group picker row
    /// subtitle and surfaced for editing in the rename dialog.
    var desc: String?
    let createdAt: Date
    var updatedAt: Date

    var isPinned: Bool { pinnedAt != nil }

    init(
        id: String = UUID().uuidString,
        name: String,
        icon: String? = nil,
        color: String? = nil,
        origin: String = "manual",
        sortIndex: Int = 0,
        pinnedAt: Date? = nil,
        desc: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.color = color
        self.origin = origin
        self.sortIndex = sortIndex
        self.pinnedAt = pinnedAt
        self.desc = desc
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Role for a raw message turn.
enum MessageRole: String, Codable {
    case user
    case assistant
}

/// Reference to a media file stored in Library/MinisChat/minis/<sessionId>/
struct MediaRef: Codable, Hashable {
    let id: String
    let relativePath: String
    let mimeType: String
    let originalFileName: String?
    /// iSH-visible linux path the file is mirrored to (e.g.
    /// `/var/minis/attachments/uploads/<name>`, `/var/minis/browser/<sid>/...`).
    /// Optional — older persisted rows decode with `nil` and fall back to
    /// spillover at request-budget elide time. New writes always populate
    /// this when the file is offloaded to iSH-visible storage.
    let linuxPath: String?

    init(id: String, relativePath: String, mimeType: String, originalFileName: String?, linuxPath: String? = nil) {
        self.id = id
        self.relativePath = relativePath
        self.mimeType = mimeType
        self.originalFileName = originalFileName
        self.linuxPath = linuxPath
    }
}

/// A tool call requested by the assistant.
struct ToolUse: Codable, Hashable {
    let toolUseId: String
    let name: String
    let input: String
    let description: String?
    let thoughtSignature: String?  // Gemini 3.x thought signature
}

/// A snapshot captured from a tool execution result.
struct ToolSnapshot: Codable, Hashable {
    enum SnapshotType: String, Codable, Hashable {
        case text
        case image
    }
    let type: SnapshotType
    let text: String?        // For .text snapshots (last N lines of output)
    let mediaRef: MediaRef?  // For .image snapshots (browser screenshot)
    let duration: TimeInterval?  // Execution duration in seconds
}

/// Result of executing a tool.
struct ToolResult: Codable, Hashable {
    let toolUseId: String
    let output: String
    let success: Bool
    let mediaRef: MediaRef?
    let snapshot: ToolSnapshot?
    /// Final page URL after browser tool execution (for display in tool detail sheet).
    /// Truncated to ≤512 characters if the original was longer.
    let pageURL: String?
    /// Terminal execution status: "success" | "failed" | "cancelled".
    /// Optional for backward compatibility with rows written before this field existed;
    /// when nil, callers fall back to `success` (which cannot distinguish failed from cancelled).
    let status: String?

    /// Truncate a URL to at most `maxLength` characters by eliding the middle.
    /// Returns the original if it's already short enough.
    static func truncateURL(_ url: String, maxLength: Int = 512) -> String {
        guard url.count > maxLength else { return url }
        let marker = "…[truncated]…"
        let keep = (maxLength - marker.count) / 2
        let head = String(url.prefix(keep))
        let tail = String(url.suffix(keep))
        return head + marker + tail
    }
}

/// A single content part within a message — the atomic unit.
enum ContentPart: Codable, Hashable {
    case text(String)
    case mediaRef(MediaRef)
    case toolUse(ToolUse)
    case toolResult(ToolResult)

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case type
        case value
    }

    private enum PartType: String, Codable {
        case text
        case mediaRef
        case toolUse
        case toolResult
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let s):
            try container.encode(PartType.text, forKey: .type)
            try container.encode(s, forKey: .value)
        case .mediaRef(let ref):
            try container.encode(PartType.mediaRef, forKey: .type)
            try container.encode(ref, forKey: .value)
        case .toolUse(let tu):
            try container.encode(PartType.toolUse, forKey: .type)
            try container.encode(tu, forKey: .value)
        case .toolResult(let tr):
            try container.encode(PartType.toolResult, forKey: .type)
            try container.encode(tr, forKey: .value)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let partType = try container.decode(PartType.self, forKey: .type)
        switch partType {
        case .text:
            self = .text(try container.decode(String.self, forKey: .value))
        case .mediaRef:
            self = .mediaRef(try container.decode(MediaRef.self, forKey: .value))
        case .toolUse:
            self = .toolUse(try container.decode(ToolUse.self, forKey: .value))
        case .toolResult:
            self = .toolResult(try container.decode(ToolResult.self, forKey: .value))
        }
    }
}

/// A compact boundary marker in a session's message history.
/// Represents the point where older messages were summarized to save context.
///
/// Identity model (post Phase A):
///   - `firstKeptMessageId` is the authoritative active-region start.
///   - `lastCompactedMessageId` is the last message in the compacted range.
///   - Sort-order fields (`firstKeptSortOrder`, `uiBoundarySortOrder`) and
///     `boundaryMessageId` are retained for legacy markers and cross-device
///     sync compatibility with older builds, used only as fallbacks.
struct CompactMarker: Identifiable, Codable {
    let id: String
    let sessionId: String
    /// LLM-generated summary of the compacted messages.
    let summary: String
    /// LEGACY: sort_order of the first message AFTER the compacted range.
    /// Only used as fallback when firstKeptMessageId resolution fails.
    let firstKeptSortOrder: Int
    /// Number of raw messages that were compacted. UI display only.
    let compactedCount: Int
    let createdAt: Date
    /// LEGACY: sort_order of the UI boundary message.
    /// Only used as fallback for divider positioning on legacy markers.
    let uiBoundarySortOrder: Int?
    /// LEGACY: DB message ID of the boundary message (pre-Phase A name for firstKeptMessageId).
    /// Kept for cross-device sync compatibility with older builds.
    let boundaryMessageId: String?
    /// PRIMARY: DB message ID of the first kept (active-region) message.
    /// All restore / compact logic resolves boundaries through this id.
    /// Optional only for legacy markers written before Phase A.
    let firstKeptMessageId: String?
    /// PRIMARY: DB message ID of the last compacted message (right edge of the
    /// compacted range). Used by prune protection to avoid deleting marker anchors.
    /// Optional only for legacy markers written before Phase A.
    let lastCompactedMessageId: String?
    /// Marker schema version. 1 = legacy multi-field model (firstKept/boundary/
    /// sortOrder fallback chain). 2 = simplified id-only model: only
    /// `lastCompactedMessageId` is authoritative; everything before it (incl.)
    /// is the compacted range, everything after it is "live anchor + new msgs".
    /// `compactedCount` and `summary` are still meaningful for UI; all other
    /// columns are ignored for v2 markers.
    var version: Int = 1
}

/// Token usage stats stored with a message.
struct StoredTokenUsage: Codable, Hashable {
    var inputTokens: Int
    var outputTokens: Int
    var cacheCreationTokens: Int
    var cacheReadTokens: Int
    var latestContextTokens: Int?
    /// Reasoning/thinking tokens (subset of outputTokens). Default 0 so rows
    /// written before Phase 0 decode without migration.
    var thinkingTokens: Int = 0
}

/// A single message in the conversation (one "turn").
struct RawMessage: Identifiable, Codable, Hashable {
    let id: String
    let sessionId: String
    let role: MessageRole
    let parts: [ContentPart]
    let createdAt: Date
    var tokenUsage: StoredTokenUsage?
    /// Reasoning content from thinking models (Kimi, DeepSeek, QwQ, etc.) — must be echoed back.
    var reasoningContent: String?
    /// Number of mid-stream auto-retries that occurred before this message completed successfully.
    /// 0 means no interruption. Persisted to DB for display after session reload.
    var streamInterruptCount: Int = 0
    /// [T-bka-interrupted-draft] 0/nil = complete; 1 = interrupted mid-stream;
    /// 2 = interrupted while the app was backgrounded (second-line auto-resume
    /// candidate). Optional so older backup JSON without the key still decodes.
    var interrupted: Int? = nil
    /// Database sort_order value. Populated during loadMessages, used for compact boundary tracking.
    var sortOrder: Int = 0
    /// [T-error-persist-ios] Device-local error string for a failed assistant
    /// turn. Mirrors ChatMessage.error; persisted to the messages.error_info
    /// column so the error indicator survives reload. nil = no error.
    var errorInfo: String? = nil

    /// [T-token-attribution-snapshot] The model that ACTUALLY produced this
    /// message, snapshotted when it was written.
    ///
    /// Snapshot rather than a reference to resolve later: usage is a record of
    /// what happened, and it must not change when the configuration it once
    /// pointed at changes. `modelDisplayName` / `providerType` travel with the
    /// id so a deleted provider does not make history unreadable.
    ///
    /// nil on rows written before these columns existed — the signal the Usage
    /// page uses to mark a row estimated rather than measured.
    var modelId: String? = nil
    var modelDisplayName: String? = nil
    /// `ProviderType` **rawValue** (e.g. `openAI`), never a display name.
    var providerType: String? = nil
    /// Diagnostics / disambiguation only; the UI never resolves through it.
    var providerInstanceId: String? = nil

    /// True if this message contains only tool results (no user text).
    /// These are internal agent loop messages that shouldn't render as user bubbles.
    var isToolResultOnly: Bool {
        role == .user && !parts.isEmpty && parts.allSatisfy {
            if case .toolResult = $0 { return true }
            return false
        }
    }

    /// [T-bridge-message-ui-leak] The internal assistant "bridge" row inserted
    /// when a queued user message interrupts a tool loop (#579): it exists
    /// purely to keep agentHistory role-alternation intact
    /// (…user(tool_result) → assistant(bridge) → user(queued)…) and must
    /// never render in the chat UI. Detected by content match rather than a
    /// schema flag: we generate this text verbatim, a content match also hides
    /// rows persisted by OLDER builds (a new column could not), and no
    /// DB wiring is needed.
    static let internalBridgeText =
        "(Interrupted mid-task by a new user message. Decide based on the new message and overall context whether the prior task should continue — do not forget or abandon it unless the user explicitly says to stop, or the new message makes clear it is no longer needed.)"

    /// Every bridge text this app has ever generated. A row persisted by an
    /// OLDER build carries the PREVIOUS wording; matching the current constant
    /// alone would fail and leak that row into the UI (the exact regression seen
    /// after the 2026-07-23 wording change, d2e111e9). Match against the full
    /// set so old and new persisted bridges are both recognized. Prefix-match
    /// (not equality) tolerates trailing-whitespace / normalization drift from
    /// DB round-trips.
    static let internalBridgeTexts: [String] = [
        internalBridgeText,
        // [10-20 醒醒] 排队消息逐条进历史时垫的桥。跟上面那条语义不同：
        // 上面是「任务被新消息打断」，这条是「用户连发了几条，都还没回」。
        // 用错文本会让模型以为每一条都在打断它。
        queuedFollowUpBridgeText,
        // Pre-d2e111e9 wording.
        "(Interrupted mid-task to handle your new message. Will return to the prior task after.)",
    ]

    /// [10-20 醒醒] 排队消息之间的分隔桥。
    ///
    /// Anthropic 要求 user/assistant 严格交替，两条相邻 user 会被
    /// `mergeConsecutiveSameRole` 折成一条。排队消息要「每条独立」，
    /// 就得在中间垫一条 assistant。文本保持中性：不宣称任务被打断，
    /// 也不规定模型怎么回，只说这几条是一起发的、都还没回。
    ///
    /// 必须登记进 `internalBridgeTexts`，否则重载会话时它会显示成一条
    /// 真的 AI 回复。
    static let queuedFollowUpBridgeText =
        "(The user sent this while you were still working. Several of their messages are queued back to back and none of them has been answered yet — read them in order before replying.)"


    /// True when `text` is any known internal-bridge string. Shared by
    /// RawMessage and ChatMessage so every layer recognizes the same rows.
    ///
    /// [queue-batch 11-24] 改成**前缀匹配**：排队消息的桥接文本现在会在尾部
    /// 追加一条时间锚点（`(Sent at 10:53, 3 seconds after the previous
    /// message.)`），精确匹配会漏掉它 —— 那条桥就会显示成一句真的 AI 回复。
    static func isInternalBridgeText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return internalBridgeTexts.contains { trimmed == $0 || trimmed.hasPrefix($0) }
    }

    var isInternalBridge: Bool {
        guard role == .assistant, parts.count == 1,
              case .text(let s) = parts[0] else { return false }
        return Self.isInternalBridgeText(s)
    }

    /// 系统静默提醒/指令判断：纯 `<system-reminder>` 块的消息仅供大模型作为上下文，不在 UI 聊天气泡中渲染
    /// [T-scheduled-prefill-and-pulse] 同时支持自主脉搏的 `<silent/>` 静默标记
    var isSystemReminderOnly: Bool {
        guard parts.count == 1, case .text(let s) = parts[0] else { return false }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<system-reminder>") && trimmed.hasSuffix("</system-reminder>") {
            return true
        }
        return trimmed.range(of: #"^<silent\s*/?>$"#, options: .regularExpression) != nil
    }
}

// MARK: - ChatStore Actor

/// Persistent store for chat sessions, messages, and media files.
/// All methods are synchronous SQLite operations (call from background if needed).
actor ChatStore {
    static let shared = ChatStore()

    private var db: OpaquePointer?
    /// Base URL for per-session media storage: Library/MinisChat/minis/
    let minisBaseURL: URL

    private let dbURL: URL

    // [T-ios-listsessions-cache] Cache the last listSessions() result and only
    // recompute when a mutation that can change the list has fired. listSessions
    // parses every session's parts_json into fresh preview Strings (~1772 String
    // allocations per call); ContentView fires it from many refresh paths, and a
    // malloc_history stack proved these Strings dominated the heap (hundreds of
    // MB) — every redundant call minted a whole new batch that SwiftUI kept
    // referencing across body passes. With this cache, back-to-back calls with
    // no intervening write return the SAME array (no new Strings). Guarded by

    // ChatStore is an actor, so these fields need no extra locking.
    // ［persona］按人设 key：切换人设不串缓存。
    // [T-ios-listsessions-cache / audit-E11] Cached [ChatSession] per persona.
    //
    // [audit-E11] Root cause of the cross-persona stale cache: `sessionListCache`
    // was already keyed by personaID, but its dirty flag was a SINGLE global
    // Bool (`sessionListCacheDirty = false` when persona A read, so a subsequent
    // read of persona B observed false and served B's stale cached slice).
    //
    // The dictionary itself IS the cache state: a missing key means "stale/uncached,
    // re-query SQLite"; an existing entry means "fresh". Invalidating a single
    // persona removes its key; invalidating all removes all keys. No separate
    // boolean can get out of step with the dictionary.
    // ChatStore is an actor, so access needs no extra locking.
    private var sessionListCache: [String: [ChatSession]] = [:]

    /// [T-ios-listsessions-cache] Mark the cached session list stale. Called by
    /// every mutation that can change what listSessions() returns.
    ///
    /// [audit-E11] Optional `personaId`: when given, invalidates ONLY that
    /// persona's slice; nil invalidates all personas (the safe default used by
    /// general mutations like restores).
    func invalidateSessionListCache(personaId: String? = nil) {
        if let pid = personaId {
            sessionListCache.removeValue(forKey: pid)
        } else {
            sessionListCache.removeAll(keepingCapacity: true)
        }
    }

    init() {
        let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
        let baseURL = libraryURL.appendingPathComponent("MinisChat", isDirectory: true)
        self.dbURL = baseURL.appendingPathComponent("minis.db")
        self.minisBaseURL = baseURL.appendingPathComponent("minis", isDirectory: true)

        try? FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: minisBaseURL, withIntermediateDirectories: true)

        openDatabase()
        createTables()
        armRebootGuardIfDegraded()
    }

    // MARK: - [T-ios-reboot-config-loss] Protected-data reboot guard

    /// True when the DB cannot actually serve queries after open. After a
    /// device reboot iOS can relaunch the app in the background BEFORE first
    /// unlock (BGTask / location session). minis.db carries
    /// the default completeUntilFirstUserAuthentication protection class, so
    /// sqlite3_open "succeeds" lazily but every statement fails — the session
    /// list reads as empty and the home screen looks freshly installed until
    /// the process is killed. Nothing is deleted (we never drop/recreate on
    /// failure), so a post-unlock reopen fully restores the store.
    private var dbDegraded = false

    private func probeDBUsable() -> Bool {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, "SELECT count(*) FROM sessions", -1, &stmt, nil)
        sqlite3_finalize(stmt)
        return rc == SQLITE_OK
    }

    private func armRebootGuardIfDegraded() {
        guard !probeDBUsable() else { return }
        dbDegraded = true
        logger.error("[RebootGuard] minis.db unusable after open — likely launched before first unlock; arming post-unlock reopen")
        // Recover when protected data unlocks, plus on every foreground
        // activation (covers the unlock racing observer registration).
        // Observers stay registered after recovery; reopenIfDegraded no-ops.
        for name in [UIApplication.protectedDataDidBecomeAvailableNotification,
                     UIApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                Task { await ChatStore.shared.reopenIfDegraded() }
            }
        }
    }

    func reopenIfDegraded() {
        guard dbDegraded else { return }
        reloadDatabase()
        guard probeDBUsable() else {
            logger.warning("[RebootGuard] reopen attempt still degraded — will retry on the next unlock/activation signal")
            return
        }
        dbDegraded = false
        invalidateSessionListCache()
        logger.info("[RebootGuard] minis.db reopened after unlock — session store restored")
    }

    /// Initialize with a custom base URL (for testing).
    init(baseURL: URL) {
        self.dbURL = baseURL.appendingPathComponent("minis.db")
        self.minisBaseURL = baseURL.appendingPathComponent("minis", isDirectory: true)

        try? FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: minisBaseURL, withIntermediateDirectories: true)

        openDatabase()
        createTables()
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    // MARK: - Reload / Close (for backup & restore)

    func closeDatabase() {
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
    }

    func reloadDatabase() {
        closeDatabase()
        openDatabase()
        createTables()
    }

    // MARK: - Database Setup

    private func openDatabase() {
        let result = sqlite3_open(dbURL.path, &db)
        if result != SQLITE_OK {
            logger.error("Failed to open database at \(self.dbURL.path): \(result)")
        }
        // Enable WAL mode for better concurrent read performance
        exec("PRAGMA journal_mode=WAL")
        exec("PRAGMA foreign_keys=ON")
    }

    private func createTables() {
        exec("""
            CREATE TABLE IF NOT EXISTS sessions (
                id          TEXT PRIMARY KEY,
                title       TEXT,
                model_id    TEXT NOT NULL,
                created_at  REAL NOT NULL,
                updated_at  REAL NOT NULL,
                persona_id  TEXT,
                pinned_at   REAL
            )
        """)

        exec("""
            CREATE TABLE IF NOT EXISTS messages (
                id          TEXT PRIMARY KEY,
                session_id  TEXT NOT NULL REFERENCES sessions(id),
                role        TEXT NOT NULL,
                parts_json  TEXT NOT NULL,
                created_at  REAL NOT NULL,
                token_usage TEXT,
                sort_order  INTEGER NOT NULL,
                interrupted INTEGER NOT NULL DEFAULT 0
            )
        """)

        exec("CREATE INDEX IF NOT EXISTS idx_messages_session ON messages(session_id, sort_order)")
        // [T-ios-listsessions-part-flags] Supports listSessions' per-role
        // preview subqueries: SEARCH … (session_id=? AND role=?) ORDER BY
        // sort_order DESC LIMIT 1. Measured ~30ms vs ~58ms on the plain
        // idx_messages_session, on the 100k-message DB.
        exec("CREATE INDEX IF NOT EXISTS idx_msg_sess_role_sort ON messages(session_id, role, sort_order DESC)")

        // Idempotent column migrations — guarded via PRAGMA table_info so
        // re-runs on already-migrated DBs don't emit duplicate-column errors.
        addColumnIfMissing(table: "sessions", column: "category", definition: "TEXT")
        addColumnIfMissing(table: "sessions", column: "model_binding", definition: "TEXT")
        addColumnIfMissing(table: "sessions", column: "source", definition: "TEXT")
        addColumnIfMissing(table: "messages", column: "reasoning_content", definition: "TEXT")
        addColumnIfMissing(table: "messages", column: "stream_interrupt_count", definition: "INTEGER NOT NULL DEFAULT 0")
        // [T-bka-interrupted-draft] 草稿行是否因后台挂起而没写完。0 = 正常；
        // 1 = 通用中断；2 = 后台挂起（第二道防线自动续写的候选）。
        addColumnIfMissing(table: "messages", column: "interrupted", definition: "INTEGER NOT NULL DEFAULT 0")
        addColumnIfMissing(table: "sessions", column: "memory_enabled", definition: "INTEGER NOT NULL DEFAULT 1")
        addColumnIfMissing(table: "sessions", column: "last_synced_at", definition: "REAL")
        addColumnIfMissing(table: "sessions", column: "remote_origin_device_id", definition: "TEXT")
        // ［persona］会话归属人设。NULL = 老数据，视为默认人设。
        // Intentionally NOT a declared FK: a persona_id pointing at a
        // persona that no longer exists is a transient state (delete
        // cascades clean it up); such orphans render under the default
        // persona rather than failing a constraint.
        addColumnIfMissing(table: "sessions", column: "persona_id", definition: "TEXT")
        // Session pinning. listSessions() SELECTs s.pinned_at and so do
        // restoreSession / getSession / pin toggle — a
        // fresh DB without this column makes every one of those prepares
        // fail. Per the add-column wipe trap, the column must exist in BOTH
        // the initial DDL above and this idempotent migration (it was
        // dropped from here by 51a4e062, which is why fresh installs showed
        // an empty chat list forever).
        addColumnIfMissing(table: "sessions", column: "pinned_at", definition: "REAL")
        // [batch6b / W3A-08] Meta-updated clock: metadata edits (rename /
        // category / pin / folder / memory / model) bump THIS column, while
        // message activity keeps bumping updated_at. Sync's LWW rides this one,
        // so "device B chatted" can no longer overwrite "device A renamed".
        addColumnIfMissing(table: "sessions", column: "meta_updated_at", definition: "REAL")
        exec("CREATE INDEX IF NOT EXISTS idx_sessions_persona ON sessions(persona_id)")
        // Folder membership. NULL = ungrouped. Intentionally NOT a declared FK:
        // a folder_id pointing at a folder that does not exist locally is a
        // legitimate transient state (the session's SessionV2 record can arrive
        // before its FolderV2 record, and a folder deleted on another device
        // leaves references behind). Such orphans render as ungrouped rather
        // than failing a constraint — see foldersById callers in ContentView.
        addColumnIfMissing(table: "sessions", column: "folder_id", definition: "TEXT")
        // Folder pinning (mirrors sessions.pinned_at). Also present in the
        // CREATE TABLE DDL above — per the add-column wipe trap, a new column
        // must exist in BOTH the initial DDL and the idempotent migration.
        addColumnIfMissing(table: "folders", column: "pinned_at", definition: "REAL")
        // One-sentence group description (≤100 chars): written at creation
        // (typed or AI-suggested), edited in the rename dialog, and fed to
        // the auto-grouping prompt as context. Not rendered in the list.
        addColumnIfMissing(table: "folders", column: "description", definition: "TEXT")
        addColumnIfMissing(table: "messages", column: "updated_at", definition: "REAL")
        // [T-error-persist-ios] Device-local error string shown on a failed
        // assistant turn (provider/network/empty-response/context-full/…). Persisted
        // so the indicator survives session reload / app restart. NULL = no error.
        // Never leaves the device (errors are device-local).
        addColumnIfMissing(table: "messages", column: "error_info", definition: "TEXT")
        // [T-ios-listsessions-part-flags] Device-local bitmask of which
        // ContentPart types a row's parts_json contains — bit0=hasText,
        // bit1=hasToolUse. Lets listSessions() replace 4 un-indexable
        // `parts_json LIKE '%…%'` subqueries per session with cheap integer
        // masks (523ms → single-digit ms cold on a 100k-message DB). Derived
        // purely from parts_json, so it never leaves the device (like
        // error_info): restores / backfills recompute it locally on write.
        // Backfilled once for pre-existing rows below.
        addColumnIfMissing(table: "messages", column: "part_flags", definition: "INTEGER NOT NULL DEFAULT 0")
        // Legacy soft-delete tombstone from the deleted sync (sessions
        // deleted on another device but kept locally). Non-nil = tombstoned
        // at that timestamp. Column kept for old databases; nothing writes it.
        addColumnIfMissing(table: "sessions", column: "remote_tombstoned_at", definition: "REAL")
        // [batch7][T-p1-delegate-task] Child-session linkage for sub agents:
        // optional columns, no version bump — pre-column rows read as NULL
        // (`nil` ⇒ top-level), so an old database shows exactly the old list.
        addColumnIfMissing(table: "sessions", column: "parent_session_id", definition: "TEXT")
        addColumnIfMissing(table: "sessions", column: "parent_tool_use_id", definition: "TEXT")

        // [T-token-attribution-snapshot] Which model actually produced each
        // message, captured at write time.
        //
        // The Usage page used to derive this by joining `sessions.model_id` —
        // one mutable column per session, rewritten on every model switch
        // (including silent failover) with no history. The join has no time
        // dimension, so a session's entire past was re-attributed to whatever
        // model it currently pointed at: a billion deepseek tokens became grok
        // tokens on switch, and moved back on switching back.
        //
        // The display name and provider type are stored alongside the id, not
        // just the id, so a provider the user later deletes still renders as
        // the model they actually used instead of collapsing into "Other" —
        // for a custom model the live config is the only other source, and
        // deleting the instance removes it.
        //
        // All four are nullable BY DESIGN: rows written before this point read
        // NULL, which is precisely how the UI separates "measured" from
        // "estimated from the session". A NOT NULL DEFAULT would erase that.
        addColumnIfMissing(table: "messages", column: "model_id", definition: "TEXT")
        addColumnIfMissing(table: "messages", column: "model_display_name", definition: "TEXT")
        addColumnIfMissing(table: "messages", column: "provider_type", definition: "TEXT")
        addColumnIfMissing(table: "messages", column: "provider_instance_id", definition: "TEXT")


        // Compact markers table — tracks context compaction boundaries per session
        exec("""
            CREATE TABLE IF NOT EXISTS compact_markers (
                id                      TEXT PRIMARY KEY,
                session_id              TEXT NOT NULL REFERENCES sessions(id),
                summary                 TEXT NOT NULL,
                first_kept_sort_order   INTEGER NOT NULL,
                compacted_count         INTEGER NOT NULL,
                created_at              REAL NOT NULL,
                ui_boundary_sort_order  INTEGER
            )
        """)
        exec("CREATE INDEX IF NOT EXISTS idx_compact_markers_session ON compact_markers(session_id, created_at)")
        // Idempotent column migrations for compact_markers.
        addColumnIfMissing(table: "compact_markers", column: "ui_boundary_sort_order", definition: "INTEGER")
        addColumnIfMissing(table: "compact_markers", column: "boundary_message_id", definition: "TEXT")
        // Phase A: id-first boundary model. New markers MUST fill these columns.
        addColumnIfMissing(table: "compact_markers", column: "first_kept_message_id", definition: "TEXT")
        addColumnIfMissing(table: "compact_markers", column: "last_compacted_message_id", definition: "TEXT")
        // Phase v2: simplified marker model. version=2 markers anchor on
        // last_compacted_message_id ONLY (a real, persisted, UI-visible message
        // id). All other id/sortOrder fields are unused for v2 markers. Older
        // markers default to version=1 so legacy resolution code keeps running.
        addColumnIfMissing(table: "compact_markers", column: "version", definition: "INTEGER NOT NULL DEFAULT 1")
        exec("CREATE INDEX IF NOT EXISTS idx_compact_markers_first_kept ON compact_markers(session_id, first_kept_message_id)")

        // [T-ios-listsessions-part-flags] One-shot backfill of part_flags for
        // rows written before the column existed (all default to 0). Computed
        // in pure SQL with the SAME LIKE patterns the old listSessions used, so
        // backfilled flags reproduce the previous preview selection exactly.
        // Guarded by a UserDefaults flag (mirrors zombieCleanupKey) so it runs
        // once. Scoped to rows still at the default (part_flags = 0 AND the JSON
        // actually contains a text/toolUse part) so re-runs after a partial
        // failure stay cheap and correct.
        let partFlagsBackfillKey = "chatStore.partFlagsBackfillV1Done"
        if !UserDefaults.standard.bool(forKey: partFlagsBackfillKey) {
            let expr = Self.partFlagsSQLExpr("parts_json")
            let backfillSQL = """
                UPDATE messages SET part_flags = \(expr)
                WHERE part_flags = 0
                  AND (parts_json LIKE '%"type":"text"%' OR parts_json LIKE '%"type":"toolUse"%')
            """
            if sqlite3_exec(db, backfillSQL, nil, nil, nil) == SQLITE_OK {
                let changed = Int(sqlite3_changes(db))
                UserDefaults.standard.set(true, forKey: partFlagsBackfillKey)
                storeLogger.info("[part_flags] backfill done: updated \(changed) row(s)")
            } else {
                let err = String(cString: sqlite3_errmsg(db))
                // Leave the flag unset so it retries next launch.
                storeLogger.error("[part_flags] backfill FAILED (will retry next launch): \(err)")
            }
        }


        // Session folders (home-list grouping). `id` is a locally generated
        // UUID — uniqueness needs no cross-device coordination, which is why
        // it beats keying on the name when devices create folders offline.
        // `name` deliberately has NO UNIQUE constraint: two devices may each
        // create a "Work" folder and both are kept (see ChatFolder's doc
        // comment for the full rationale).
        exec("""
            CREATE TABLE IF NOT EXISTS folders (
                id          TEXT PRIMARY KEY,
                name        TEXT NOT NULL,
                icon        TEXT,
                color       TEXT,
                origin      TEXT NOT NULL DEFAULT 'manual',
                sort_index  INTEGER NOT NULL DEFAULT 0,
                pinned_at   REAL,
                description TEXT,
                created_at  REAL NOT NULL,
                updated_at  REAL NOT NULL
            )
        """)
        // WebApp-style home-screen shortcuts. One row per HTML the user has
        // "Added to Home Screen". Path resolution and host-URL derivation
        // happen at launch via WebAppPathResolver — stored values are
        // sandbox-relative so the row survives container UUID rotation.
        exec("""
            CREATE TABLE IF NOT EXISTS webapp_shortcuts (
                id                 TEXT PRIMARY KEY,
                html_path          TEXT NOT NULL,
                path_scope         TEXT NOT NULL,
                scope_context      TEXT,
                title              TEXT NOT NULL,
                icon_ref           TEXT NOT NULL,
                icon_cache_path    TEXT,
                created_at         REAL NOT NULL,
                source_session_id  TEXT
            )
        """)
        exec("CREATE INDEX IF NOT EXISTS idx_webapp_shortcuts_created ON webapp_shortcuts(created_at DESC)")

        purgeUnusableSessionRows()
    }

    /// [T-ios-listsessions-cstring-trap] Delete session rows whose primary key
    /// is NULL or empty.
    ///
    /// SQLite does NOT imply NOT NULL for a non-INTEGER `TEXT PRIMARY KEY`, so
    /// such a row is legal at the storage layer but unusable at every layer
    /// above it: it cannot be opened, deleted, or synced by id, and its
    /// `sqlite3_column_text` returns NULL — which trapped `String(cString:)` and
    /// SIGABRT'd the app inside `listSessions()` on every launch (crash loop
    /// 09:13:09 → 09:14:15). `listSessions` now skips these defensively; this
    /// clears them at startup so they stop being re-encountered.
    ///
    /// Child rows are removed first: `messages.session_id` has a FK to
    /// `sessions(id)` and `PRAGMA foreign_keys=ON` is set, so deleting the
    /// parent alone would fail. Orphaned children (session_id NULL / pointing at
    /// a NULL-id parent) can't be reattached to anything, so they go too.
    private func purgeUnusableSessionRows() {
        var stmt: OpaquePointer?
        var count = 0
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM sessions WHERE id IS NULL OR id = ''", -1, &stmt, nil) == SQLITE_OK,
           sqlite3_step(stmt) == SQLITE_ROW {
            count = Int(sqlite3_column_int64(stmt, 0))
        }
        sqlite3_finalize(stmt)
        guard count > 0 else { return }

        logger.error("[ChatStore] purging \(count) unusable session row(s) with NULL/empty id (T-ios-listsessions-cstring-trap)")
        exec("DELETE FROM messages WHERE session_id IS NULL OR session_id = ''")
        exec("DELETE FROM sessions WHERE id IS NULL OR id = ''")
    }

    private func exec(_ sql: String) {
        var errMsg: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if result != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown"
            logger.error("SQL error: \(msg)")
            sqlite3_free(errMsg)
        }
    }

    /// Bool-returning variant of `exec`, for the few statements whose failure
    /// must change control flow (BEGIN/COMMIT in deleteSessionLocalRowsOnly).
    /// `exec` stays Void — it has many call sites that only need the log.
    /// Returns false with the SQLite error (and rc) logged when the
    /// statement fails.
    private func execChecked(_ sql: String) -> Bool {
        var errMsg: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if result != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown"
            logger.error("SQL error: \(msg) (rc=\(result))")
            sqlite3_free(errMsg)
            return false
        }
        return true
    }

    /// Returns true if `column` exists on `table`. Uses `PRAGMA table_info`.
    private func columnExists(table: String, column: String) -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "PRAGMA table_info(\(table))"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        while sqlite3_step(stmt) == SQLITE_ROW {
            // table_info columns: cid(0), name(1), type(2), notnull(3), dflt_value(4), pk(5)
            if let cName = sqlite3_column_text(stmt, 1) {
                if String(cString: cName) == column { return true }
            }
        }
        return false
    }

    /// Idempotent `ALTER TABLE ADD COLUMN` — checks `PRAGMA table_info` first
    /// so re-runs don't emit `duplicate column name` SQL errors into the log.
    private func addColumnIfMissing(table: String, column: String, definition: String) {
        if columnExists(table: table, column: column) { return }
        exec("ALTER TABLE \(table) ADD COLUMN \(column) \(definition)")
    }

    // MARK: - Session CRUD

    /// [S1] Legacy wrapper: preserves the old unconditional-return behavior
    /// for programmatic callers (jobs / fork / sub-agent delegation) that
    /// have not been migrated to the checked variant. When the INSERT fails
    /// this returns a phantom session that exists nowhere in SQLite — the
    /// exact defect S1 describes — so callers that need failure handling
    /// must use `createSessionChecked`. The user-facing draft path already
    /// does (see `createSessionForDraft`).
    @discardableResult
    func createSession(modelId: String, title: String? = nil, source: String? = nil,
                       parentSessionId: String? = nil, parentToolUseId: String? = nil,
                       personaId: String? = nil) -> ChatSession {
        if let created = createSessionChecked(modelId: modelId, title: title, source: source,
                                             parentSessionId: parentSessionId, parentToolUseId: parentToolUseId,
                                             personaId: personaId) {
            return created
        }
        // Rebuild the same phantom shape the old code returned, so
        // unmigrated callers see byte-identical behavior.
        let now = Date()
        var phantom = ChatSession(
            id: UUID().uuidString,
            title: title,
            category: nil,
            modelId: modelId,
            createdAt: now,
            updatedAt: now,
            source: source,
            personaId: personaId ?? PersonaStore.currentID()
        )
        phantom.parentSessionId = parentSessionId
        phantom.parentToolUseId = parentToolUseId
        logger.error("[S1] createSession INSERT failed — returning phantom session id=\(phantom.id.prefix(8)) (unmigrated caller; use createSessionChecked)")
        return phantom
    }

    /// [S1] Checked session creation: returns nil when the INSERT fails
    /// instead of a phantom session that exists nowhere in SQLite. A failed
    /// INSERT used to be logged only, and the caller still received a
    /// valid-looking `ChatSession` with a fresh UUID — the sidebar showed
    /// it, the user sent messages into it, and the next list refresh
    /// dropped it. Callers must handle nil (no row, no promotion).
    func createSessionChecked(modelId: String, title: String? = nil, source: String? = nil,
                              parentSessionId: String? = nil, parentToolUseId: String? = nil,
                              personaId: String? = nil) -> ChatSession? {
        invalidateSessionListCache()
        let now = Date()
        // ［persona］不传则归属当前人设。
        let pid = personaId ?? PersonaStore.currentID()
        var session = ChatSession(
            id: UUID().uuidString,
            title: title,
            category: nil,
            modelId: modelId,
            createdAt: now,
            updatedAt: now,
            source: source,
            personaId: pid
        )
        // [batch7][T-p1-delegate-task] Child-session linkage rides on the
        // session value too, so the caller's returned object matches the row.
        session.parentSessionId = parentSessionId
        session.parentToolUseId = parentToolUseId

        // [T-memory-enabled-new-session-bug] Explicitly write memory_enabled
        // from the global default. Previously the INSERT omitted the column
        // and relied on the SQL `DEFAULT 1`, so every new session was
        // memory_enabled=1 regardless of the Settings → Memory global toggle
        // (UserDefaults "memory.global.enabled"). That also made
        // getMemoryEnabled()'s "no row → read global default" fallback dead
        // code, since the row always existed with 1. Read the global default
        // here (mirroring that fallback) so turning the toggle off actually
        // starts new sessions with memory disabled. Existing sessions keep
        // their stored value; restored sessions (the INSERT at ~L4492)
        // intentionally use the package's memory_enabled and are NOT
        // changed.
        let globalMemoryEnabled = (UserDefaults.standard.object(forKey: "memory.global.enabled") as? Bool) ?? true

        // [T-memory-enabled-new-session-bug DIAG] Trace what we read from
        // UserDefaults and what we bind, so a live repro shows whether the
        // global default is reaching createSession.
        let rawObj = UserDefaults.standard.object(forKey: "memory.global.enabled")
        memDiagLogger.info("[MemDiag] createSession sid=\(session.id.prefix(8)) rawDefaults=\(String(describing: rawObj)) resolved=\(globalMemoryEnabled) → bind memory_enabled=\(globalMemoryEnabled ? 1 : 0)")

        let sql = "INSERT INTO sessions (id, title, model_id, created_at, updated_at, source, memory_enabled, persona_id, parent_session_id, parent_tool_use_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
        var stmt: OpaquePointer?
        var inserted = false
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (session.id as NSString).utf8String, -1, nil)
            bindOptionalText(stmt, index: 2, value: session.title)
            sqlite3_bind_text(stmt, 3, (session.modelId as NSString).utf8String, -1, nil)
            sqlite3_bind_double(stmt, 4, now.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 5, now.timeIntervalSince1970)
            bindOptionalText(stmt, index: 6, value: source)
            sqlite3_bind_int(stmt, 7, globalMemoryEnabled ? 1 : 0)
            bindOptionalText(stmt, index: 8, value: pid)
            bindOptionalText(stmt, index: 9, value: parentSessionId)
            bindOptionalText(stmt, index: 10, value: parentToolUseId)
            let rc = sqlite3_step(stmt)
            memDiagLogger.info("[MemDiag] createSession INSERT step rc=\(rc) (101=DONE) sid=\(session.id.prefix(8))")
            // [S1] The step result is load-bearing now: a failed INSERT must
            // not yield a session object. Anything other than DONE means no
            // row was written.
            inserted = (rc == SQLITE_DONE)
            if !inserted {
                logger.error("[S1] createSession INSERT step failed sid=\(session.id.prefix(8)) rc=\(rc): \(String(cString: sqlite3_errmsg(db)))")
            }
        } else {
            memDiagLogger.error("[MemDiag] createSession prepare FAILED sid=\(session.id.prefix(8))")
            logger.error("[S1] createSession prepare FAILED sid=\(session.id.prefix(8)): \(String(cString: sqlite3_errmsg(db)))")
        }
        sqlite3_finalize(stmt)
        guard inserted else { return nil }

        // Deliberately NOT marking the Session dirty here. A freshly-created
        // session has no messages yet — it's a placeholder the user may never
        // actually use. Syncing it to iCloud would leak ghost "New Chat /
        // No messages yet" rows to every signed-in device, visible forever
        // since we don't auto-delete empty sessions.
        //
        // iCloud upload is instead triggered by:
        //   - appendMessages() — marks Session dirty when the first message lands
        //   - updateSessionTitle() / toggleSessionPin() — explicit user intent
        //   - deleteSession() — tombstone upload
        // This way, only sessions with actual content or explicit user intent
        // propagate across devices.
        return session
    }

    // MARK: - part_flags (message preview bitmask)

    /// [T-ios-listsessions-part-flags] Bit positions in `messages.part_flags`.
    /// Only text/toolUse are tracked — those are the only types listSessions'
    /// preview picker cares about. mediaRef/toolResult intentionally set no bit
    /// (a user row with only toolResult parts stays flag 0, exactly matching the
    /// old `LIKE '%"type":"text"%'` filter that excluded tool_result-only rows).
    static let partFlagHasText: Int = 1      // bit0
    static let partFlagHasToolUse: Int = 2   // bit1

    /// Compute the part_flags bitmask from a decoded `[ContentPart]` (Swift
    /// write paths). Zero-cost: the caller is already iterating the parts.
    static func partFlags(for parts: [ContentPart]) -> Int {
        var flags = 0
        for part in parts {
            switch part {
            case .text(let s):
                // Match the old SQL: the LIKE only fired on the presence of a
                // text part, regardless of emptiness. Keep that (an empty text
                // part still set the bit under LIKE), so preview selection is
                // byte-for-byte identical.
                _ = s
                flags |= partFlagHasText
            case .toolUse:
                flags |= partFlagHasToolUse
            case .mediaRef, .toolResult:
                break
            }
        }
        return flags
    }

    /// Compute part_flags from a raw parts_json string (restore/backfill
    /// paths only have the JSON, not a decoded array). Uses the SAME
    /// substring test the old listSessions LIKE patterns used, so the derived
    /// flags exactly reproduce the previous behavior — including the JSON-key-
    /// order robustness of matching just `"type":"text"` / `"type":"toolUse"`.
    static func partFlags(fromPartsJSON json: String) -> Int {
        var flags = 0
        if json.contains("\"type\":\"text\"") { flags |= partFlagHasText }
        if json.contains("\"type\":\"toolUse\"") { flags |= partFlagHasToolUse }
        return flags
    }

    /// SQL expression that computes part_flags for a row in a pure-SQL
    /// INSERT…SELECT (the two remote-backfill paths). `col` is the qualified
    /// parts_json column reference (e.g. "rm.parts_json"). Mirrors
    /// `partFlags(fromPartsJSON:)` exactly, so SQL-inserted rows match Swift-
    /// inserted rows.
    static func partFlagsSQLExpr(_ col: String) -> String {
        "((CASE WHEN \(col) LIKE '%\"type\":\"text\"%' THEN \(partFlagHasText) ELSE 0 END) "
        + "| (CASE WHEN \(col) LIKE '%\"type\":\"toolUse\"%' THEN \(partFlagHasToolUse) ELSE 0 END))"
    }

    /// Total session count via a bare `COUNT(*)` — ~1ms even on a 100k-message
    /// DB, versus `listSessions().count` which runs 4 un-indexable
    /// `parts_json LIKE '%…%'` subqueries per session (~0.5s cold on a large
    /// DB). Callers that only need the number MUST use this: on the
    /// serialized ChatStore actor a full listSessions() head-of-line-blocks
    /// loadSession, which was the ~3s session-open stall
    /// [T-ios-session-coldload-listsessions-block].
    func sessionCount() -> Int {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM sessions", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    /// [S32] All live session ids, for pruning badge state that outlived its
    /// session. Read-only, no schema change. Separate from the existing
    /// `allSessionIds() -> [String]` (which returns [] when the query
    /// cannot even prepare): this one returns nil in that case, so callers
    /// can treat nil as "unknown" and prune nothing, never as "no
    /// sessions" — an empty set on a not-ready DB would wipe every dot.
    /// Empty ids (NULL/blank rows — see the
    /// [T-ios-listsessions-cstring-trap] note below) are skipped, so a
    /// dirty row can never wipe real dots. Uses the safe `colText`
    /// reader, not `String(cString:)`.
    func existingSessionIds() -> Set<String>? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT id FROM sessions", -1, &stmt, nil) == SQLITE_OK else { return nil }
        var ids: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = Self.colText(stmt, 0)
            guard !id.isEmpty else { continue }
            ids.insert(id)
        }
        return ids
    }

    // MARK: - Safe column readers

    // [T-ios-listsessions-cstring-trap] `String(cString:)` traps the process on a
    // NULL pointer, and `sqlite3_column_text` legitimately returns NULL for a
    // SQL NULL. The `sessions` schema declares `id TEXT PRIMARY KEY` — and in
    // SQLite a non-INTEGER PRIMARY KEY does NOT imply NOT NULL (a long-standing
    // documented quirk), so a single row with a NULL id is enough to abort the
    // app. That is the 09:13:09 / 09:14:15 crash loop: `refreshSessionList` ran
    // on every launch, hit the same dirty row, and SIGABRT'd before the UI came
    // up, so the user could never reach a screen to fix it.
    //
    // `String(decoding:as:)` is used rather than `String(cString:)` because it
    // also cannot trap on malformed UTF-8 — it substitutes U+FFFD. A corrupted
    // byte sequence in a TEXT column therefore degrades to a visibly-mangled
    // title instead of taking the process down.

    /// Non-optional TEXT column → String. NULL / invalid UTF-8 degrade to a
    /// (possibly empty) String instead of trapping.
    private static func colText(_ stmt: OpaquePointer?, _ col: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, col) else { return "" }
        let len = Int(sqlite3_column_bytes(stmt, col))
        guard len > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
    }

    /// Nullable TEXT column → String?. Distinguishes SQL NULL (nil) from an
    /// empty string, matching the previous `.map { String(cString: $0) }` shape.
    private static func colTextOpt(_ stmt: OpaquePointer?, _ col: Int32) -> String? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, col) else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, col))
        guard len > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
    }

    /// ［persona］按人设列会话。personaId 为 nil 时用当前人设；
    /// 老数据（persona_id 为 NULL）视为默认人设。
    func listSessions(personaId: String? = nil) -> [ChatSession] {
        // ［persona］人设过滤 key，本函数内多处用。
        let pid = personaId ?? PersonaStore.currentID()
        // ─── crash triage (sqlite3MutexMisuseAssert in column_text) ───
        // Capture the calling context whenever this enters so we can match
        // mid-flight invocations (App Intents EntityQuery, restore,
        // SwiftUI body) against the actor's serial expectation. A
        // mutex-misuse trap in sqlite3_column_text usually means the stmt
        // is being stepped on a different thread than it was prepared on,
        // OR the db handle is being touched while another op is mid-step.
        // Both should be impossible inside a single actor method, so any
        // weirdness in this log narrows down the breach.
        #if DEBUG
        let qLabel = String(cString: __dispatch_queue_get_label(nil))
        let tDesc = Thread.current.description
        let isMain = Thread.isMainThread
        storeLogger.info("[ChatStore.listSessions] ENTER queue='\(qLabel)' isMain=\(isMain) thread=\(tDesc.prefix(80))")
        defer {
            storeLogger.info("[ChatStore.listSessions] EXIT queue='\(qLabel)'")
        }
        #endif
        // [T-ios-listsessions-cache] Return the cached list verbatim when no
        // list-affecting mutation has fired since it was built — same array,
        // same preview Strings, zero new allocations. This is the fix for the
        // hundreds-of-MB StringStorage growth from redundant listSessions()
        // calls (proven via malloc_history).
        // ［persona］缓存按人设 key。
        if let cached = sessionListCache[pid] {
            return cached
        }
        // Session-list preview policy:
        //   1. Latest assistant text part that came AFTER the latest user
        //      text message. This way an in-flight user prompt (or the
        //      streaming phase, where no assistant text has landed yet)
        //      shows the user's own prompt instead of the previous turn's
        //      assistant reply; once the current turn's assistant text
        //      falls out of streaming and hits the DB it takes over.
        //      Mid-turn text responses in multi-tool agent loops also land
        //      here, so the row updates per turn.
        //   2. Falls back to the latest user text message.
        //
        // tool_result rows share role='user' but their parts_json has no
        // `.text` part, so the LIKE filter excludes them from the user-text
        // subquery — the cutoff "later than latest user text" therefore
        // correctly ignores tool_result sort_order values.
        //
        // LIKE pattern note: we match only `"type":"text"` and NOT
        // `"type":"text","value":"…"`. Swift's JSONEncoder serializes
        // KeyedEncodingContainer entries in an unspecified (effectively
        // hash-bucket) order, so the actual JSON often comes out as
        // `{"value":"…","type":"text"}` — the keys are NOT guaranteed to be
        // in declaration order. A `"type":"text","value":"%` pattern would
        // silently miss most rows (which is how this regressed: only some
        // legacy rows happened to have type-first ordering and showed a
        // preview, while newer rows fell back to "No messages yet").
        // Assistant-side preview row: prefer the most recent assistant message
        // that has SOMETHING displayable — either a text part OR a tool_use part.
        // Without the `toolUse` clause, sessions whose last assistant turn is
        // mid-tool-call (no text yet) fall through to the user-text fallback,
        // which makes the row look stale; for brand-new sessions where the user
        // never typed text (e.g. forked / cloud-imported) it shows "No messages
        // yet" even while a tool is actively running. The extractor below knows
        // how to summarize a tool_use when no text part exists.
        // [T-ios-listsessions-part-flags] The filter is now the integer
        // `part_flags` bitmask instead of `parts_json LIKE '%…%'` scans:
        //     assistant preview row = latest with (text OR toolUse) → flags & 3
        //     user preview row      = latest with text              → flags & 1
        // This exactly reproduces the old LIKE conditions (backfilled +
        // maintained on every write), and crucially still excludes
        // tool_result-only user rows (they carry neither bit) — the invariant
        // the "later than latest user text" cutoff relied on.
        //
        // The 4-correlated-subquery SHAPE is kept deliberately: measured on the
        // real 100k-message / 1772-session DB, swapping LIKE→mask took it from
        // ~523ms to ~30-58ms (9×), each subquery a fast indexed
        // `SEARCH … USING idx_msg_sess_role_sort (session_id=? AND role=?)`.
        // A window-function CTE (方案1) was tried and REJECTED: it materializes
        // every assistant/user row across the whole table (MATERIALIZE asst),
        // clocking ~1100ms — 20× slower than the indexed subqueries here.
        let asstMask = Self.partFlagHasText | Self.partFlagHasToolUse   // 3
        let userMask = Self.partFlagHasText                            // 1
        // ［persona］人设过滤：persona_id 对上，或老数据（NULL）且要的是默认人设。
        let sql = """
            SELECT s.id, s.title, s.model_id, s.created_at, s.updated_at, s.category,
                   (SELECT m.parts_json FROM messages m
                     WHERE m.session_id = s.id
                       AND m.role = 'assistant'
                       AND (m.part_flags & \(asstMask)) != 0
                     ORDER BY m.sort_order DESC LIMIT 1),
                   (SELECT m.parts_json FROM messages m
                     WHERE m.session_id = s.id
                       AND m.role = 'user'
                       AND (m.part_flags & \(userMask)) != 0
                     ORDER BY m.sort_order DESC LIMIT 1),
                   s.source, s.last_synced_at,
                   s.remote_origin_device_id, s.pinned_at,
                   -- sort_order of the picked assistant/user rows, so the Swift
                   -- layer can prefer whichever is genuinely newer.
                   (SELECT m.sort_order FROM messages m
                     WHERE m.session_id = s.id
                       AND m.role = 'assistant'
                       AND (m.part_flags & \(asstMask)) != 0
                     ORDER BY m.sort_order DESC LIMIT 1),
                   (SELECT m.sort_order FROM messages m
                     WHERE m.session_id = s.id
                       AND m.role = 'user'
                       AND (m.part_flags & \(userMask)) != 0
                     ORDER BY m.sort_order DESC LIMIT 1),
                   -- Appended LAST on purpose: the decode below reads columns
                   -- by index, so a new column goes at the end to leave every
                   -- existing index untouched.
                   s.folder_id,
                   s.persona_id,
                   -- [batch7][T-p1-delegate-task] Child-session linkage.
                   -- Appended LAST so every existing column index stays put.
                   s.parent_session_id,
                   s.parent_tool_use_id
            FROM sessions s
            WHERE (s.persona_id IS ?1 OR (s.persona_id IS NULL AND ?2 = '\(PersonaStore.defaultPersonaID)'))
            ORDER BY s.updated_at DESC
            """
            // Note: `remote_tombstoned_at` column still exists on the
            // table for legacy rows but is no longer consulted. Peer-side
            // SessionV2 deletes are now applied as hard deletes (the row
            // and all its children leave SQLite outright) — see
            // ChatStore.deleteSessionLocalOnly.
        var stmt: OpaquePointer?
        var sessions: [ChatSession] = []
        // Count of unusable rows dropped this pass (NULL/empty primary key).
        // Logged once after the loop rather than per row so a systematically
        // corrupt table can't itself become a logging flood.
        var skippedRows = 0

        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (pid as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (pid as NSString).utf8String, -1, nil)
            while sqlite3_step(stmt) == SQLITE_ROW {
                // A row whose primary key is NULL/empty can't be opened, deleted
                // or synced by id — it is unusable rather than merely odd. Skip
                // it (loudly) instead of surfacing a session that breaks every
                // later lookup. This is the guard that breaks the crash loop.
                let id = Self.colText(stmt, 0)
                guard !id.isEmpty else {
                    skippedRows += 1
                    continue
                }
                let title = Self.colTextOpt(stmt, 1)
                let modelId = Self.colText(stmt, 2)
                let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
                let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
                let category = Self.colTextOpt(stmt, 5)
                // Latest assistant text (preferred) → latest user text (fallback).
                let assistantRaw = Self.colTextOpt(stmt, 6)
                let userRaw = Self.colTextOpt(stmt, 7)
                let assistantText = assistantRaw.flatMap { extractTextFromPartsJSON($0) }
                let userText = userRaw.flatMap { extractTextFromPartsJSON($0) }
                // sort_order of each picked row (columns 12/13). Prefer whichever
                // is genuinely newer: assistant wins when its row is at least as
                // recent (covers mid-tool-call previews); the user message wins
                // only when the user just sent something the assistant hasn't
                // answered yet (assistant row is from an earlier turn). This
                // replaces the dropped SQL pivot clause and is robust to
                // sort_order re-ranking from restores.
                let asstSortOrder: Int? = sqlite3_column_type(stmt, 12) != SQLITE_NULL
                    ? Int(sqlite3_column_int64(stmt, 12)) : nil
                let userSortOrder: Int? = sqlite3_column_type(stmt, 13) != SQLITE_NULL
                    ? Int(sqlite3_column_int64(stmt, 13)) : nil
                let lastMessage: String? = {
                    switch (assistantText, userText) {
                    case let (a?, u?):
                        // Both present — newer sort_order wins; tie → assistant.
                        if let ao = asstSortOrder, let uo = userSortOrder, uo > ao { return u }
                        return a
                    case let (a?, nil): return a
                    case let (nil, u?): return u
                    default: return nil
                    }
                }()
                // [LastMsgDiag removed — T-ios-session-list-equatable-jank]
                // This per-session diagnostic logged one (or two) lines for
                // EVERY session on EVERY listSessions() call — ~2900 lines for a
                // single session-list rebuild on this user's device, ~73% of the
                // whole log. The NSLog volume + daily-file writes were themselves
                // a measurable Debug-build drag on the very session-switch path
                // being profiled, and drowned out every other signal. Dropped;
                // the last-message extractor logic above is unchanged.
                let source = Self.colTextOpt(stmt, 8)
                let lastSyncedAt: Date? = sqlite3_column_type(stmt, 9) != SQLITE_NULL
                    ? Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9)) : nil
                let remoteDeviceId = Self.colTextOpt(stmt, 10)
                let pinnedAt: Date? = sqlite3_column_type(stmt, 11) != SQLITE_NULL
                    ? Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11)) : nil
                let folderId = Self.colTextOpt(stmt, 14)
                let personaId = Self.colTextOpt(stmt, 15)
                // [batch7][T-p1-delegate-task] Child-session linkage.
                let parentSessionId = Self.colTextOpt(stmt, 16)
                let parentToolUseId = Self.colTextOpt(stmt, 17)

                var row = ChatSession(
                    id: id, title: title, category: category, modelId: modelId,
                    createdAt: createdAt, updatedAt: updatedAt, lastMessage: lastMessage,
                    source: source, lastSyncedAt: lastSyncedAt,
                    remoteDeviceId: remoteDeviceId, pinnedAt: pinnedAt,
                    folderId: folderId, personaId: personaId
                )
                row.parentSessionId = parentSessionId
                row.parentToolUseId = parentToolUseId
                sessions.append(row)
            }
        } else {
            // Never silently return [] again: a failed prepare here used to
            // leave the chat list permanently empty with no trace in the log.
            storeLogger.error("[ChatStore.listSessions] prepare FAILED: \(String(cString: sqlite3_errmsg(db))) — returning empty list")
        }
        sqlite3_finalize(stmt)

        if skippedRows > 0 {
            storeLogger.error("[ChatStore.listSessions] skipped \(skippedRows) unusable session row(s) with NULL/empty id — see T-ios-listsessions-cstring-trap")
        }

        // [T-ios-listsessions-cache] Store the freshly-built list; subsequent
        // calls return this same array until a mutation invalidates it.
        // ［persona］按人设 key 存。
        sessionListCache[pid] = sessions

        return sessions
    }


    /// Ordered, pre-compiled markdown-stripping regexes for session previews.
    ///
    /// Previously these ran as a chain of `String.replacingOccurrences(of:…,
    /// options: .regularExpression)` calls. Each such call re-compiles the
    /// pattern *and* bridges `String → NSString` afresh; when `listSessions()`
    /// runs on a background cooperative queue over hundreds of messages whose
    /// text contains non-BMP characters (emoji like ⚡❌✅), Foundation could
    /// corrupt the temporary-NSString freelist and crash inside
    /// `NSString substringWithRange` / `_xzm_xzone_malloc`.
    ///
    /// Extract plain text preview from a parts_json string.
    /// [T-sessions-cli-truncate] Full-text extraction for minis-sessions-cli
    /// `messages` (loadMessagePage). Unlike extractTextFromPartsJSON (the
    /// 100-char single-part plain-text PREVIEW helper for the session list),
    /// this joins EVERY text part, keeps markdown intact, and applies no
    /// length cap — the caller enforces the documented 1000 / 50000 (--full)
    /// ceiling and sets the "truncated" flag. System-reminder and
    /// attachment-marker noise is still stripped; media-only and mid-tool
    /// messages keep the same placeholder fallbacks as the preview path.
    private func extractFullTextFromPartsJSON(_ json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let parts = try? JSONDecoder().decode([ContentPart].self, from: data) else { return nil }
        var texts: [String] = []
        var hasMedia = false
        var toolUses: [ToolUse] = []
        var toolResults: [ToolResult] = []
        for part in parts {
            switch part {
            case .mediaRef:
                hasMedia = true
            case .toolUse(let tu):
                toolUses.append(tu)
            case .toolResult(let tr):
                toolResults.append(tr)
            case .text(var t) where !t.isEmpty:
                t = RawMessage.stripSystemReminders(t)
                if let start = t.range(of: "<user-attached-files>") {
                    let end = t.range(of: "</user-attached-files>")
                    let endBound = end?.upperBound ?? t.endIndex
                    t = String(t[t.startIndex..<start.lowerBound] + t[endBound...])
                }
                t = RawMessage.stripAttachmentMarkers(t)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty else { continue }
                texts.append(t)
            default:
                continue
            }
        }
        if !texts.isEmpty { return texts.joined(separator: "\n\n") }
        if hasMedia { return "[Image]" }
        if !toolUses.isEmpty {
            return toolUses.map { summarizeToolUse($0) }.joined(separator: ", ")
        }
        if !toolResults.isEmpty {
            return toolResults.map { tr in
                let preview = tr.output.prefix(200)
                return "[Tool result: \(preview)]"
            }.joined(separator: "\n")
        }
        return nil
    }

    private func extractTextFromPartsJSON(_ json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let parts = try? JSONDecoder().decode([ContentPart].self, from: data) else { return nil }
        var hasMedia = false
        var lastToolUse: ToolUse?
        var lastTextPreview: String?
        for part in parts {
            switch part {
            case .mediaRef:
                hasMedia = true
            case .toolUse(let tu):
                lastToolUse = tu
                continue
            case .text(var t) where !t.isEmpty:
                t = RawMessage.stripSystemReminders(t)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty else { continue }
                if let start = t.range(of: "<user-attached-files>") {
                    let end = t.range(of: "</user-attached-files>")
                    let endBound = end?.upperBound ?? t.endIndex
                    t = String(t[t.startIndex..<start.lowerBound] + t[endBound...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                t = RawMessage.stripAttachmentMarkers(t)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty else { continue }
                let clean = MarkdownStripper.plainText(t)
                    .trimmingCharacters(in: .whitespaces)
                guard !clean.isEmpty else { continue }
                lastTextPreview = String(clean.prefix(100))
            default:
                continue
            }
        }
        // When tool_use parts follow text, prefer the tool summary — it
        // reflects the most recent activity (the text is the preamble the
        // model emitted before invoking tools).
        if let tu = lastToolUse { return summarizeToolUse(tu) }
        if let text = lastTextPreview { return text }
        if hasMedia { return "[Image]" }
        return nil
    }

    /// Build a short preview string for a tool_use block. Used by the session
    /// list when an assistant turn is mid-tool-call and has no text part yet.
    /// Strategy: prefer `input.tool_title` if the model included one, otherwise
    /// pick the most meaningful argument per known tool family, else fall back
    /// to the bare tool name. Output is capped at 100 chars to match the text
    /// preview ceiling.
    private func summarizeToolUse(_ tu: ToolUse) -> String {
        let input: [String: Any] = {
            guard let d = tu.input.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
            else { return [:] }
            return obj
        }()

        func str(_ key: String) -> String? {
            guard let v = input[key] as? String else { return nil }
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        func cap(_ s: String, _ n: Int = 100) -> String {
            return s.count > n ? String(s.prefix(n)) + "…" : s
        }

        if let title = str("tool_title") {
            return cap(title)
        }

        switch tu.name {
        case "shell_execute":
            if let cmd = str("command") { return cap("$ " + cmd) }
        case "file_read":
            if let p = str("path") { return cap("Reading " + p) }
        case "file_write":
            if let p = str("path") { return cap("Writing " + p) }
        case "file_edit":
            if let p = str("path") { return cap("Editing " + p) }
        case "read_image":
            if let p = str("path") { return cap("Reading image " + p) }
        case "browser_use":
            let action = str("action") ?? "browse"
            if let url = str("url") { return cap("\(action) \(url)") }
            return cap("browser_use \(action)")
        case "memory_write":
            if let content = str("content") { return cap("memory_write: " + content) }
        case "memory_get":
            if let kw = input["keywords"] as? [Any] {
                let joined = kw.compactMap { $0 as? String }.joined(separator: ", ")
                if !joined.isEmpty { return cap("memory_get: " + joined) }
            }
            if let kw = str("keywords") { return cap("memory_get: " + kw) }
        default:
            break
        }

        return cap("🔧 " + tu.name)
    }

    /// Search sessions by keyword across title and message text content.
    /// Returns matching sessions with a snippet of the first matching message (if matched in messages).
    struct SearchResult {
        let session: ChatSession
        /// The matched text snippet from messages, or nil if only title matched.
        let matchSnippet: String?
        /// Whether the title matched the query.
        let titleMatched: Bool
    }

    func searchSessions(query: String) -> [SearchResult] {
        guard !query.isEmpty else { return [] }
        let likePattern = "%\(query)%"
        // [AUD2-05] One row per (session, MATCHING message) instead of a
        // GROUP BY s.id. The old shape kept a session whenever ANY parts_json
        // matched — including rows the chat never renders (`<system-reminder>`,
        // a `<silent/>` pulse reply, an `<agent_callback>` envelope) — and the
        // snippet then leaked that same XML. Grouping in Swift lets us both
        // filter those matches out and pick the snippet from the latest message
        // that actually renders. The LEFT JOIN preserves title-only matches
        // (their message columns come back NULL).
        let sql = """
            SELECT s.id, s.title, s.model_id, s.created_at, s.updated_at, s.category,
                   m.parts_json, m.sort_order
            FROM sessions s
            LEFT JOIN messages m ON m.session_id = s.id AND m.parts_json LIKE ?
            WHERE s.title LIKE ? OR m.parts_json LIKE ?
            ORDER BY s.updated_at DESC, m.sort_order DESC
            """
        var stmt: OpaquePointer?
        /// Accumulated state for one session, in first-seen (= updated_at DESC) order.
        struct Acc {
            var title: String?
            var modelId: String
            var createdAt: Date
            var updatedAt: Date
            var category: String?
            var titleMatched: Bool
            var matchedVisible: Bool = false
            var snippet: String?
        }
        var acc: [String: Acc] = [:]
        var order: [String] = []
        let lowerQuery = query.lowercased()

        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (likePattern as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (likePattern as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 3, (likePattern as NSString).utf8String, -1, nil)

            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = String(cString: sqlite3_column_text(stmt, 0))
                let title = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
                let modelId = String(cString: sqlite3_column_text(stmt, 2))
                let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
                let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
                let category = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
                let partsJSON = sqlite3_column_text(stmt, 6).map { String(cString: $0) }

                if acc[id] == nil {
                    order.append(id)
                    acc[id] = Acc(
                        title: title,
                        modelId: modelId,
                        createdAt: createdAt,
                        updatedAt: updatedAt,
                        category: category,
                        titleMatched: title?.lowercased().contains(lowerQuery) == true
                    )
                }

                // Title-only match: the LEFT JOIN left the message columns NULL.
                guard let partsJSON else { continue }
                // [AUD2-05] Hidden-only messages are never rendered, so they
                // must neither keep the session in the results nor supply the
                // snippet. Rows arrive in sort_order DESC, so the first
                // surviving match is the newest visible one.
                guard !Self.isHiddenOnlyPartsJSON(partsJSON) else { continue }
                acc[id]?.matchedVisible = true
                if acc[id]?.snippet == nil, let snippet = extractTextFromPartsJSON(partsJSON) {
                    acc[id]?.snippet = snippet
                }
            }
        }
        sqlite3_finalize(stmt)

        var results: [SearchResult] = []
        for id in order {
            guard let a = acc[id], a.titleMatched || a.matchedVisible else { continue }
            let session = ChatSession(
                id: id, title: a.title, category: a.category, modelId: a.modelId,
                createdAt: a.createdAt, updatedAt: a.updatedAt, lastMessage: a.snippet
            )
            results.append(SearchResult(session: session, matchSnippet: a.snippet, titleMatched: a.titleMatched))
        }
        return results
    }

    /// [AUD2-05] True when a message's parts carry nothing the chat renders:
    /// every text block is an internal directive (`<system-reminder>`,
    /// `<silent/>`, `<agent_callback>`) and there is no media or tool content.
    /// Such rows are invisible in the UI, so search must ignore them — both as
    /// a match and as a snippet source.
    private static func isHiddenOnlyPartsJSON(_ json: String) -> Bool {
        guard let data = json.data(using: .utf8),
              let parts = try? JSONDecoder().decode([ContentPart].self, from: data),
              !parts.isEmpty else { return false }
        var sawRenderable = false
        for part in parts {
            switch part {
            case .mediaRef(_), .toolUse(_), .toolResult(_):
                sawRenderable = true
            case .text(let t):
                if !isHiddenDirectiveText(t) { sawRenderable = true }
            }
        }
        return !sawRenderable
    }

    /// A single text block that is entirely an internal directive.
    private static func isHiddenDirectiveText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if trimmed.hasPrefix("<system-reminder>") && trimmed.hasSuffix("</system-reminder>") { return true }
        if trimmed.range(of: #"^<silent\s*/?>$"#, options: .regularExpression) != nil { return true }
        if trimmed.hasPrefix("<agent_callback") && trimmed.hasSuffix("</agent_callback>") { return true }
        return false
    }

    // MARK: - Sessions Get Tool

    /// Lightweight session metadata for the minis-sessions-cli offload.
    struct SessionMeta {
        let id: String
        let title: String?
        let preview: String?
        let source: String?
        let startedAt: Date
        let lastActive: Date
        let messageCount: Int
    }

    /// Query sessions with optional filtering by IDs and keywords, ordered by updatedAt DESC.
    func querySessionsMeta(sessionIds: [String]? = nil, keywords: [String]? = nil, limit: Int = 100, startDate: Date? = nil, endDate: Date? = nil) -> [SessionMeta] {
        var conditions: [String] = []
        var bindings: [(Int32, String)] = []
        var doubleBindings: [(Int32, Double)] = []
        var bindIndex: Int32 = 1

        // Filter by session IDs
        if let ids = sessionIds, !ids.isEmpty {
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            conditions.append("s.id IN (\(placeholders))")
            for id in ids {
                bindings.append((bindIndex, id))
                bindIndex += 1
            }
        }

        // Filter by date range
        if let start = startDate {
            conditions.append("s.updated_at >= ?")
            doubleBindings.append((bindIndex, start.timeIntervalSince1970))
            bindIndex += 1
        }
        if let end = endDate {
            conditions.append("s.updated_at <= ?")
            doubleBindings.append((bindIndex, end.timeIntervalSince1970))
            bindIndex += 1
        }

        // Filter by keywords (AND: all keywords must match in title or message content)
        if let kws = keywords, !kws.isEmpty {
            for kw in kws {
                let pattern = "%\(kw)%"
                conditions.append("(s.title LIKE ? OR EXISTS (SELECT 1 FROM messages m WHERE m.session_id = s.id AND m.parts_json LIKE ?))")
                bindings.append((bindIndex, pattern))
                bindIndex += 1
                bindings.append((bindIndex, pattern))
                bindIndex += 1
            }
        }

        let whereClause = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        let sql = """
            SELECT s.id, s.title,
                   (SELECT m2.parts_json FROM messages m2
                    WHERE m2.session_id = s.id AND m2.role = 'user'
                    ORDER BY m2.sort_order ASC LIMIT 1) AS first_user_msg,
                   s.source, s.created_at, s.updated_at,
                   (SELECT COUNT(*) FROM messages m3 WHERE m3.session_id = s.id) AS msg_count
            FROM sessions s
            \(whereClause)
            ORDER BY s.updated_at DESC
            LIMIT ?
        """

        var stmt: OpaquePointer?
        var results: [SessionMeta] = []

        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            for (idx, value) in bindings {
                sqlite3_bind_text(stmt, idx, (value as NSString).utf8String, -1, nil)
            }
            for (idx, value) in doubleBindings {
                sqlite3_bind_double(stmt, idx, value)
            }
            sqlite3_bind_int(stmt, bindIndex, Int32(limit))

            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = String(cString: sqlite3_column_text(stmt, 0))
                let title = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
                let firstUserPartsJSON = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
                let source = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
                let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
                let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
                let msgCount = Int(sqlite3_column_int(stmt, 6))

                let preview = firstUserPartsJSON.flatMap { extractTextFromPartsJSON($0) }
                let previewTruncated = preview.map { String($0.prefix(60)) }

                results.append(SessionMeta(
                    id: id, title: title, preview: previewTruncated, source: source,
                    startedAt: createdAt, lastActive: updatedAt, messageCount: msgCount
                ))
            }
        }
        sqlite3_finalize(stmt)
        return results
    }

    /// Search messages across sessions, returning up to `limit` matching messages with keyword-context snippets (max 600 chars each).
    func searchMessages(sessionIds: [String]? = nil, keywords: [String], limit: Int = 50, startDate: Date? = nil, endDate: Date? = nil) -> [(sessionId: String, sessionTitle: String?, messageId: String, role: String, createdAt: Date, snippet: String)] {
        guard !keywords.isEmpty else { return [] }

        var conditions: [String] = ["m.parts_json LIKE ?"]
        var bindings: [(Int32, String)] = []
        var doubleBindings: [(Int32, Double)] = []
        var bindIndex: Int32 = 1

        // First keyword for initial filter
        bindings.append((bindIndex, "%\(keywords[0])%"))
        bindIndex += 1

        // Additional keyword conditions
        for kw in keywords.dropFirst() {
            conditions.append("m.parts_json LIKE ?")
            bindings.append((bindIndex, "%\(kw)%"))
            bindIndex += 1
        }

        if let ids = sessionIds, !ids.isEmpty {
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            conditions.append("m.session_id IN (\(placeholders))")
            for id in ids {
                bindings.append((bindIndex, id))
                bindIndex += 1
            }
        }

        // Filter by date range
        if let start = startDate {
            conditions.append("m.created_at >= ?")
            doubleBindings.append((bindIndex, start.timeIntervalSince1970))
            bindIndex += 1
        }
        if let end = endDate {
            conditions.append("m.created_at <= ?")
            doubleBindings.append((bindIndex, end.timeIntervalSince1970))
            bindIndex += 1
        }

        let whereClause = conditions.joined(separator: " AND ")
        // [T-search-cli-title] LEFT JOIN sessions so each hit can report its
        // owning session's title to minis-sessions-cli — otherwise the CLI
        // user sees only session_id values and can't tell which conversation
        // a hit belongs to. LEFT JOIN (not INNER) so a stray message whose
        // session row is missing still surfaces with sessionTitle=nil rather
        // than vanishing from the result set.
        let sql = """
            SELECT m.session_id, s.title, m.id, m.role, m.created_at, m.parts_json
            FROM messages m
            LEFT JOIN sessions s ON s.id = m.session_id
            WHERE \(whereClause)
            ORDER BY m.created_at DESC
            LIMIT ?
        """

        var stmt: OpaquePointer?
        var results: [(sessionId: String, sessionTitle: String?, messageId: String, role: String, createdAt: Date, snippet: String)] = []

        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            for (idx, value) in bindings {
                sqlite3_bind_text(stmt, idx, (value as NSString).utf8String, -1, nil)
            }
            for (idx, value) in doubleBindings {
                sqlite3_bind_double(stmt, idx, value)
            }
            // Over-fetch to compensate for rows filtered out due to empty text extraction
            sqlite3_bind_int(stmt, bindIndex, Int32(limit * 3))

            while sqlite3_step(stmt) == SQLITE_ROW {
                let sessionId = String(cString: sqlite3_column_text(stmt, 0))
                let sessionTitle: String? = {
                    guard sqlite3_column_type(stmt, 1) != SQLITE_NULL else { return nil }
                    let s = String(cString: sqlite3_column_text(stmt, 1))
                    return s.isEmpty ? nil : s
                }()
                let messageId = String(cString: sqlite3_column_text(stmt, 2))
                let role = String(cString: sqlite3_column_text(stmt, 3))
                let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
                let partsJSON = String(cString: sqlite3_column_text(stmt, 5))

                let fullText = extractTextFromPartsJSON(partsJSON) ?? ""
                // Skip messages where keyword matched in non-text parts (tool_use JSON, etc.)
                guard !fullText.isEmpty else { continue }
                let snippet = Self.keywordSnippet(from: fullText, keywords: keywords, maxLength: 600)
                guard !snippet.isEmpty else { continue }

                results.append((sessionId: sessionId, sessionTitle: sessionTitle, messageId: messageId, role: role, createdAt: createdAt, snippet: snippet))
                if results.count >= limit { break }
            }
        }
        sqlite3_finalize(stmt)
        return results
    }

    /// Extract a snippet around the first keyword match, up to maxLength characters.
    private static func keywordSnippet(from text: String, keywords: [String], maxLength: Int) -> String {
        guard !text.isEmpty else { return "" }
        let lower = text.lowercased()

        // Find earliest keyword match position
        var earliest = text.count
        for kw in keywords {
            if let range = lower.range(of: kw.lowercased()) {
                let pos = text.distance(from: text.startIndex, to: range.lowerBound)
                earliest = min(earliest, pos)
            }
        }

        if earliest == text.count {
            // No match found in extracted text, return head
            return String(text.prefix(maxLength))
        }

        // Center snippet around the match
        let halfWindow = maxLength / 2
        let start = max(0, earliest - halfWindow)
        let startIdx = text.index(text.startIndex, offsetBy: start)
        let endIdx = text.index(startIdx, offsetBy: min(maxLength, text.distance(from: startIdx, to: text.endIndex)))
        var snippet = String(text[startIdx..<endIdx])
        if start > 0 { snippet = "…" + snippet }
        if endIdx < text.endIndex { snippet += "…" }
        return snippet
    }

    /// Load a page of messages for a session, ordered by sort_order ASC.
    /// `maxChars` caps each message's text length; if truncated, `truncated`
    /// is true so callers can append a sentinel like "…[truncated]".
    /// [T-sessions-cli-messages-date-filter] (GH#200) `startDate`/`endDate` are
    /// an inclusive `created_at` range, mirroring `searchMessages` above (which
    /// already supported it — only this messages path did not, so the CLI's
    /// documented `--start/--end` silently returned the whole session).
    /// Both default to nil, so every existing caller keeps its behavior.
    func loadMessagePage(sessionId: String, offset: Int = 0, limit: Int = 20, maxChars: Int = 1000,
                         startDate: Date? = nil, endDate: Date? = nil) -> [(messageId: String, role: String, createdAt: Date, text: String, truncated: Bool)] {
        // Date predicates are appended BEFORE the LIMIT/OFFSET binds, so the
        // bind indices shift — hence the running `bindIndex` instead of the
        // previous hardcoded 1/2/3.
        var conditions = ["session_id = ?"]
        var doubleBindings: [(Int32, Double)] = []
        var bindIndex: Int32 = 2
        if let startDate {
            conditions.append("created_at >= ?")
            doubleBindings.append((bindIndex, startDate.timeIntervalSince1970))
            bindIndex += 1
        }
        if let endDate {
            conditions.append("created_at <= ?")
            doubleBindings.append((bindIndex, endDate.timeIntervalSince1970))
            bindIndex += 1
        }
        let sql = """
            SELECT id, role, created_at, parts_json
            FROM messages WHERE \(conditions.joined(separator: " AND "))
            ORDER BY sort_order ASC, created_at ASC
            LIMIT ? OFFSET ?
        """
        var stmt: OpaquePointer?
        var results: [(messageId: String, role: String, createdAt: Date, text: String, truncated: Bool)] = []

        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            for (idx, value) in doubleBindings {
                sqlite3_bind_double(stmt, idx, value)
            }
            sqlite3_bind_int(stmt, bindIndex, Int32(limit))
            sqlite3_bind_int(stmt, bindIndex + 1, Int32(offset))

            while sqlite3_step(stmt) == SQLITE_ROW {
                let messageId = String(cString: sqlite3_column_text(stmt, 0))
                let role = String(cString: sqlite3_column_text(stmt, 1))
                let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
                let partsJSON = String(cString: sqlite3_column_text(stmt, 3))

                // [T-sessions-cli-truncate] Must NOT go through
                // extractTextFromPartsJSON — that's the session-LIST preview
                // helper: it hard-caps at 100 chars, keeps only the FIRST text
                // part, and strips markdown, so the CLI's documented 1000 /
                // 50000 (--full) caps never applied and every exported message
                // came out as a 100-char preview.
                let fullText = extractFullTextFromPartsJSON(partsJSON) ?? ""
                guard !fullText.isEmpty else { continue }
                let truncated = fullText.count > maxChars
                let text = truncated ? String(fullText.prefix(maxChars)) : fullText

                results.append((messageId: messageId, role: role, createdAt: createdAt, text: text, truncated: truncated))
            }
        }
        sqlite3_finalize(stmt)
        return results
    }

    /// Get total message count for a session.
    ///
    /// [T-sessions-cli-messages-date-filter] (GH#200) Takes the same optional
    /// range as `loadMessagePage` so a filtered query reports the count WITHIN
    /// the range. Without this the CLI would page against a `total` describing
    /// the whole session — the caller would think there were more pages of
    /// in-range messages than exist. Both default to nil (unfiltered).
    func messageCount(sessionId: String, startDate: Date? = nil, endDate: Date? = nil) -> Int {
        var conditions = ["session_id = ?"]
        var doubleBindings: [(Int32, Double)] = []
        var bindIndex: Int32 = 2
        if let startDate {
            conditions.append("created_at >= ?")
            doubleBindings.append((bindIndex, startDate.timeIntervalSince1970))
            bindIndex += 1
        }
        if let endDate {
            conditions.append("created_at <= ?")
            doubleBindings.append((bindIndex, endDate.timeIntervalSince1970))
            bindIndex += 1
        }
        let sql = "SELECT COUNT(*) FROM messages WHERE \(conditions.joined(separator: " AND "))"
        var stmt: OpaquePointer?
        var count = 0
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            for (idx, value) in doubleBindings {
                sqlite3_bind_double(stmt, idx, value)
            }
            if sqlite3_step(stmt) == SQLITE_ROW {
                count = Int(sqlite3_column_int(stmt, 0))
            }
        }
        sqlite3_finalize(stmt)
        return count
    }

    func getSession(_ id: String) -> ChatSession? {
        let sql = "SELECT id, title, model_id, created_at, updated_at, category, source, pinned_at, folder_id, meta_updated_at, parent_session_id, parent_tool_use_id FROM sessions WHERE id = ?"
        var stmt: OpaquePointer?
        var session: ChatSession?

        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil)
            if sqlite3_step(stmt) == SQLITE_ROW {
                let title = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
                let modelId = String(cString: sqlite3_column_text(stmt, 2))
                let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
                let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
                let category = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
                let source = sqlite3_column_text(stmt, 6).map { String(cString: $0) }
                let pinnedAt: Date? = sqlite3_column_type(stmt, 7) != SQLITE_NULL
                    ? Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7)) : nil
                let folderId = sqlite3_column_text(stmt, 8).map { String(cString: $0) }
                // [batch6b / W3A-08] Metadata clock (nil on pre-column rows).
                let metaUpdatedAt: Date? = sqlite3_column_type(stmt, 9) != SQLITE_NULL
                    ? Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9)) : nil

                // [batch7][T-p1-delegate-task] Child-session linkage.
                let parentSessionId = sqlite3_column_text(stmt, 10).map { String(cString: $0) }
                let parentToolUseId = sqlite3_column_text(stmt, 11).map { String(cString: $0) }
                session = ChatSession(
                    id: id, title: title, category: category, modelId: modelId,
                    createdAt: createdAt, updatedAt: updatedAt, source: source,
                    pinnedAt: pinnedAt, folderId: folderId, metaUpdatedAt: metaUpdatedAt
                )
                session?.parentSessionId = parentSessionId
                session?.parentToolUseId = parentToolUseId
            }
        }
        sqlite3_finalize(stmt)

        return session
    }

    func updateSessionModelId(_ id: String, modelId: String) {
        invalidateSessionListCache()
        // [batch6b / W3A-08] Re-binding the model is a metadata edit.
        let sql = "UPDATE sessions SET model_id = ?, meta_updated_at = ? WHERE id = ?"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (modelId as NSString).utf8String, -1, nil)
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            sqlite3_bind_text(stmt, 3, (id as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    /// [AUD2-06] Longest accepted session title. The sidebar row clips to a
    /// single line anyway; capping at the source keeps a pasted wall of text
    /// out of the store and out of every list/search payload.
    static let maxSessionTitleLength = 120

    func updateSessionTitle(_ id: String, title: String, category: String? = nil) {
        // [AUD2-06] Normalise at the single write choke point so no caller
        // (edit sheet, CLI bridge, title generation, fork) can persist a blank
        // or unbounded title. The list row only falls back on nil
        // (`title ?? "New Chat"`), so an empty string used to render as a bare
        // gap; trimming here also stops whitespace-only titles.
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let capped = String(trimmed.prefix(Self.maxSessionTitleLength))
        let safeTitle = capped.isEmpty ? AppLocalized("New Chat") : capped
        invalidateSessionListCache()
        // [batch6b / W3A-08] A rename also bumps the LWW metadata clock.
        let sql = "UPDATE sessions SET title = ?, category = COALESCE(?, category), updated_at = ?, meta_updated_at = ? WHERE id = ?"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            let now = Date().timeIntervalSince1970
            sqlite3_bind_text(stmt, 1, (safeTitle as NSString).utf8String, -1, nil)
            bindOptionalText(stmt, index: 2, value: category)
            sqlite3_bind_double(stmt, 3, now)
            sqlite3_bind_double(stmt, 4, now)
            sqlite3_bind_text(stmt, 5, (id as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        NotificationCenter.default.post(name: .sessionDidUpdate, object: id)
    }

    /// Toggle pin state for a session. Returns the new pinned state.
    @discardableResult
    func toggleSessionPin(_ id: String) -> Bool {
        invalidateSessionListCache()
        // Check current pin state
        var isPinned = false
        let checkSql = "SELECT pinned_at FROM sessions WHERE id = ?"
        var checkStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, checkSql, -1, &checkStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(checkStmt, 1, (id as NSString).utf8String, -1, nil)
            if sqlite3_step(checkStmt) == SQLITE_ROW {
                isPinned = sqlite3_column_type(checkStmt, 0) != SQLITE_NULL
            }
        }
        sqlite3_finalize(checkStmt)

        let newPinned = !isPinned
        // [batch6b / W3A-08] Pin/unpin is a metadata edit — bump the LWW clock.
        let sql = "UPDATE sessions SET pinned_at = ?, meta_updated_at = ? WHERE id = ?"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            if newPinned {
                sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
            } else {
                sqlite3_bind_null(stmt, 1)
            }
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            sqlite3_bind_text(stmt, 3, (id as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        return newPinned
    }

    /// Set an exact pin timestamp (nil clears the pin). Fork/duplicate use
    /// this so the copy inherits the source session's pin — toggleSessionPin
    /// can't express that (it flips the state and stamps "now").
    func setSessionPinnedAt(_ pinnedAt: Date?, forSession id: String) {
        invalidateSessionListCache()
        // [batch6b / W3A-08] Metadata edit — bump the LWW clock too.
        let sql = "UPDATE sessions SET pinned_at = ?, meta_updated_at = ? WHERE id = ?"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            if let pinnedAt {
                sqlite3_bind_double(stmt, 1, pinnedAt.timeIntervalSince1970)
            } else {
                sqlite3_bind_null(stmt, 1)
            }
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            sqlite3_bind_text(stmt, 3, (id as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    // MARK: - Folders

    /// All folders, most recently updated first.
    func listFolders() -> [ChatFolder] {
        let sql = """
            SELECT id, name, icon, color, origin, sort_index, created_at, updated_at, pinned_at, description
            FROM folders ORDER BY updated_at DESC
            """
        var stmt: OpaquePointer?
        var folders: [ChatFolder] = []
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = Self.colText(stmt, 0)
                // Same guard as listSessions: a row with no primary key can't be
                // opened, moved into, or synced by id — skip rather than surface.
                guard !id.isEmpty else { continue }
                let pinnedAt: Date? = sqlite3_column_type(stmt, 8) != SQLITE_NULL
                    ? Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8)) : nil
                folders.append(ChatFolder(
                    id: id,
                    name: Self.colText(stmt, 1),
                    icon: Self.colTextOpt(stmt, 2),
                    color: Self.colTextOpt(stmt, 3),
                    origin: Self.colTextOpt(stmt, 4) ?? "manual",
                    sortIndex: Int(sqlite3_column_int64(stmt, 5)),
                    pinnedAt: pinnedAt,
                    desc: Self.colTextOpt(stmt, 9),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6)),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))
                ))
            }
        }
        sqlite3_finalize(stmt)
        return folders
    }

    /// Create a folder and return it. `id` is a fresh UUID. `desc` is the
    /// one-sentence auto-grouping context, capped at 100 characters.
    @discardableResult
    func createFolder(name: String, icon: String? = nil, color: String? = nil, origin: String = "manual", desc: String? = nil) -> ChatFolder {
        let cappedDesc = desc.flatMap { d -> String? in
            let t = d.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : String(t.prefix(100))
        }
        let folder = ChatFolder(name: name, icon: icon, color: color, origin: origin, desc: cappedDesc)
        let sql = """
            INSERT INTO folders (id, name, icon, color, origin, sort_index, description, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (folder.id as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (folder.name as NSString).utf8String, -1, nil)
            if let icon = folder.icon {
                sqlite3_bind_text(stmt, 3, (icon as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            if let color = folder.color {
                sqlite3_bind_text(stmt, 4, (color as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 4)
            }
            sqlite3_bind_text(stmt, 5, (folder.origin as NSString).utf8String, -1, nil)
            sqlite3_bind_int64(stmt, 6, Int64(folder.sortIndex))
            bindOptionalText(stmt, index: 7, value: folder.desc)
            sqlite3_bind_double(stmt, 8, folder.createdAt.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 9, folder.updatedAt.timeIntervalSince1970)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        return folder
    }

    /// Rename a folder and (optionally) update its description. Field edits
    /// only — the UUID key is what keeps members untouched and lets the
    /// change merge as LWW fields rather than delete+create+migrate across
    /// devices. `desc: nil` leaves the stored description alone; an empty
    /// string clears it.
    func renameFolder(_ id: String, name: String, desc: String? = nil) {
        let cappedDesc = desc.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100)) }
        let sql = cappedDesc != nil
            ? "UPDATE folders SET name = ?, description = ?, updated_at = ? WHERE id = ?"
            : "UPDATE folders SET name = ?, updated_at = ? WHERE id = ?"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (name as NSString).utf8String, -1, nil)
            if let d = cappedDesc {
                if d.isEmpty {
                    sqlite3_bind_null(stmt, 2)
                } else {
                    sqlite3_bind_text(stmt, 2, (d as NSString).utf8String, -1, nil)
                }
                sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
                sqlite3_bind_text(stmt, 4, (id as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                sqlite3_bind_text(stmt, 3, (id as NSString).utf8String, -1, nil)
            }
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    /// Toggle a folder's pin. Mirrors toggleSessionPin; also bumps
    /// updated_at so the change rides FolderV2's LWW cleanly.
    @discardableResult
    func toggleFolderPin(_ id: String) -> Bool {
        invalidateSessionListCache()
        var isPinned = false
        var checkStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT pinned_at FROM folders WHERE id = ?", -1, &checkStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(checkStmt, 1, (id as NSString).utf8String, -1, nil)
            if sqlite3_step(checkStmt) == SQLITE_ROW {
                isPinned = sqlite3_column_type(checkStmt, 0) != SQLITE_NULL
            }
        }
        sqlite3_finalize(checkStmt)

        let newPinned = !isPinned
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE folders SET pinned_at = ?, updated_at = ? WHERE id = ?", -1, &stmt, nil) == SQLITE_OK {
            if newPinned {
                sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
            } else {
                sqlite3_bind_null(stmt, 1)
            }
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            sqlite3_bind_text(stmt, 3, (id as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        return newPinned
    }

    /// Dissolve a folder: delete the folder row and clear its members'
    /// `folder_id`. **No session is deleted.** Returns the ids of the sessions
    /// that were moved back to ungrouped.
    ///
    /// The same clearing runs when a peer's FolderV2 tombstone arrives, so
    /// "folder deleted" always means "members become ungrouped", never
    /// "members are deleted".
    @discardableResult
    func dissolveFolder(_ id: String) -> [String] {
        invalidateSessionListCache()
        let memberIds = sessionIdsInFolder(id)

        var stmt: OpaquePointer?
        let clearSql = "UPDATE sessions SET folder_id = NULL WHERE folder_id = ?"
        if sqlite3_prepare_v2(db, clearSql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)

        stmt = nil
        let deleteSql = "DELETE FROM folders WHERE id = ?"
        if sqlite3_prepare_v2(db, deleteSql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)

        // Each freed session needs its own push — folder_id lives on SessionV2.
        for sid in memberIds {
        }
        return memberIds
    }

    /// Session ids belonging to `folderId`, most recently updated first.
    func sessionIdsInFolder(_ folderId: String) -> [String] {
        let sql = "SELECT id FROM sessions WHERE folder_id = ? ORDER BY updated_at DESC"
        var stmt: OpaquePointer?
        var ids: [String] = []
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (folderId as NSString).utf8String, -1, nil)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = Self.colText(stmt, 0)
                if !id.isEmpty { ids.append(id) }
            }
        }
        sqlite3_finalize(stmt)
        return ids
    }

    /// Move sessions into `folderId`, or out of any folder when it is nil.
    func setFolder(_ folderId: String?, forSessions sessionIds: [String]) {
        guard !sessionIds.isEmpty else { return }
        invalidateSessionListCache()
        // [batch6b / W3A-08] Filing/unfiling sessions is a metadata edit.
        let sql = "UPDATE sessions SET folder_id = ?, meta_updated_at = ? WHERE id = ?"
        for sid in sessionIds {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                if let folderId {
                    sqlite3_bind_text(stmt, 1, (folderId as NSString).utf8String, -1, nil)
                } else {
                    sqlite3_bind_null(stmt, 1)
                }
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                sqlite3_bind_text(stmt, 3, (sid as NSString).utf8String, -1, nil)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    /// Set a session's folder only if it is currently ungrouped. Returns true
    /// if the write happened.
    ///
    /// This is the automatic-grouping write path: a user who has already filed
    /// a session by hand must never have that overridden by the sub-model's
    /// guess, and the check has to be part of the same statement rather than a
    /// read-then-write in the caller.
    @discardableResult
    func setFolderIfUnfiled(_ folderId: String, forSession sessionId: String) -> Bool {
        invalidateSessionListCache()
        let sql = "UPDATE sessions SET folder_id = ?, meta_updated_at = ? WHERE id = ? AND folder_id IS NULL"
        var changed = false
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (folderId as NSString).utf8String, -1, nil)
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            sqlite3_bind_text(stmt, 3, (sessionId as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
            changed = sqlite3_changes(db) > 0
        }
        sqlite3_finalize(stmt)
        if changed {
        }
        return changed
    }

    /// Resolve a folder *name* to a folder, for the sub-model paths that emit
    /// names rather than ids.
    ///
    /// Matching is trimmed and case-insensitive so a model answering "work"
    /// still finds "Work". Because duplicate names are allowed by design, this
    /// can match several folders; the most recently *active* one wins — active
    /// meaning the folder with the newest member session, NOT the newest
    /// `folders.updated_at` (which only tracks renames, so a long-abandoned
    /// folder renamed yesterday would otherwise beat one in daily use).
    func findFolderByName(_ name: String) -> ChatFolder? {
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        let matches = listFolders().filter {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == needle
        }
        guard matches.count > 1 else { return matches.first }

        let activity = folderLastActivity()
        return matches.max { a, b in
            let aKey = activity[a.id]
            let bKey = activity[b.id]
            switch (aKey, bKey) {
            case let (x?, y?): return x < y
            // A folder with any member outranks an empty one.
            case (nil, _?): return true
            case (_?, nil): return false
            // Both empty — fall back to the older folder, which is more likely
            // to be the one the user thinks of as "the" folder by that name.
            case (nil, nil): return a.createdAt > b.createdAt
            }
        }
    }

    /// folderId → newest member `updated_at`. Folders with no members are absent.
    func folderLastActivity() -> [String: Date] {
        let sql = """
            SELECT folder_id, MAX(updated_at) FROM sessions
            WHERE folder_id IS NOT NULL GROUP BY folder_id
            """
        var stmt: OpaquePointer?
        var out: [String: Date] = [:]
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let fid = Self.colText(stmt, 0)
                guard !fid.isEmpty else { continue }
                out[fid] = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Upsert a folder row: LWW by updatedAt against the local row;
    /// missing locally → insert. Used by the backup importer to restore folders.
    func applyRemoteFolder(_ f: ChatFolder) {
        var localUpdatedAt: Double?
        var checkStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT updated_at FROM folders WHERE id = ?", -1, &checkStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(checkStmt, 1, (f.id as NSString).utf8String, -1, nil)
            if sqlite3_step(checkStmt) == SQLITE_ROW {
                localUpdatedAt = sqlite3_column_double(checkStmt, 0)
            }
        }
        sqlite3_finalize(checkStmt)

        if let localTs = localUpdatedAt, localTs >= f.updatedAt.timeIntervalSince1970 {
            storeLogger.info("[Restore] applyRemoteFolder SKIP (local newer/equal): id=\(f.id.prefix(8))")
            return
        }
        invalidateSessionListCache()
        let sql = """
            INSERT INTO folders (id, name, icon, color, origin, sort_index, pinned_at, description, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, icon = excluded.icon, color = excluded.color,
                origin = excluded.origin, sort_index = excluded.sort_index,
                pinned_at = excluded.pinned_at,
                description = excluded.description,
                updated_at = excluded.updated_at
            """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (f.id as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (f.name as NSString).utf8String, -1, nil)
            bindOptionalText(stmt, index: 3, value: f.icon)
            bindOptionalText(stmt, index: 4, value: f.color)
            sqlite3_bind_text(stmt, 5, (f.origin as NSString).utf8String, -1, nil)
            sqlite3_bind_int64(stmt, 6, Int64(f.sortIndex))
            if let pinTs = f.pinnedAt {
                sqlite3_bind_double(stmt, 7, pinTs.timeIntervalSince1970)
            } else {
                sqlite3_bind_null(stmt, 7)
            }
            bindOptionalText(stmt, index: 8, value: f.desc)
            sqlite3_bind_double(stmt, 9, f.createdAt.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 10, f.updatedAt.timeIntervalSince1970)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        storeLogger.info("[Restore] applyRemoteFolder APPLIED: id=\(f.id.prefix(8)) name=\(f.name)")
    }


    /// Fetch one folder (sync builder path).
    func getFolder(_ id: String) -> ChatFolder? {
        listFolders().first(where: { $0.id == id })
    }

    func getMemoryEnabled(sessionId: String) -> Bool {
        // [batch9 11-28 醒醒] 纯全局：这个开关不再按会话走。
        // 原来先读会话行、行不存在才落全局默认，结果是「A 会话关了，
        // 切到 B 会话又开着」，同一个开关在不同会话里值不一样，用户
        // 以为没记住。现在只认 memory.global.enabled；sessionId 参数
        // 留着是为了不动调用方。
        _ = sessionId
        return (UserDefaults.standard.object(forKey: "memory.global.enabled") as? Bool) ?? true
    }

    func setMemoryEnabled(sessionId: String, enabled: Bool) {
        // [batch9] 真值写全局。会话行 memory_enabled 也照旧写一份——
        // 会话导出/导入和存量会话的列表展示还要这个字段，只是它不再是
        // 判断依据（读只读全局）。
        _ = sessionId
        UserDefaults.standard.set(enabled, forKey: "memory.global.enabled")
        let sql = "UPDATE sessions SET memory_enabled = ?, meta_updated_at = ? WHERE id = ?"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int(stmt, 1, enabled ? 1 : 0)
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            sqlite3_bind_text(stmt, 3, (sessionId as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    /// ［persona］查会话归属的人设。Fail closed：prepare 失败或行缺失返回 nil，
    /// 绝不默认回退——调用方必须显式处理未知人设。
    /// 唯一例外：行存在但 persona_id 为 NULL（人设功能之前建的老会话），按
    /// 已定设计归默认人设（listSessions 的 NULL→default 规则同款）。NULL
    /// 列不是“查不到”，而是“老数据”；把它也返回 nil 会让全部老会话丢掉
    /// 记忆读写与身份注入，所以这里显式保留映射，不算 fail-open。
    func personaId(for sessionId: String) -> String? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "SELECT persona_id FROM sessions WHERE id = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return nil
        }
        return Self.colTextOpt(stmt, 0) ?? PersonaStore.defaultPersonaID
    }

    /// [T-persona-delete-confirm] 删除人设的确认弹窗要写清会被级联删掉的
    /// 会话条数。查询条件与 deleteSessions(forPersonaId:) 完全一致（含老数据
    /// NULL 归默认人设），只读，不动任何会话。
    func sessionCount(forPersonaId personaId: String) -> Int {
        var stmt: OpaquePointer?
        // 与 deleteSessions 对齐：它跳过 id 为空的坏行，这里也不把坏行算进条数。
        let sql = "SELECT id FROM sessions WHERE (persona_id IS ?1 OR (persona_id IS NULL AND ?2 = '\(PersonaStore.defaultPersonaID)')) AND id IS NOT NULL AND id <> ''"
        var ids = Set<String>()
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (personaId as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (personaId as NSString).utf8String, -1, nil)
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) {
                    let id = String(cString: c)
                    if !id.isEmpty { ids.insert(id) }
                }
            }
        }
        sqlite3_finalize(stmt)
        // [redo-948 #12] deleteSession 会递归级联删掉子会话（子会话的 persona_id
        // 可能为空或属别人设，不在上面的查询里）。计数必须把会被一起删掉的
        // 那些也算上，否则确认框的 N 比实际删除少。
        var pending = Array(ids)
        while let parent = pending.popLast() {
            for child in childSessionIds(of: parent) where ids.insert(child).inserted {
                pending.append(child)
            }
        }
        return ids.count
    }

    /// ［persona］删人设时级联删它的全部会话（对标 Kelivo
    /// deleteConversationsForAssistant）。走 deleteSession 保证
    /// 云删除队列、tombstone 等副作用一致。
    ///
    /// [batch9c / E2] async：删行前先在主线程做统一的运行时收尾（定时任务 /
    /// 子 agent / 浏览器池 / 会话文件）——历史上这里只删 DB 行，删人设后其
    /// 会话的定时任务仍在后台空跑（audit E2）。
    func deleteSessions(forPersonaId personaId: String) async {
        var stmt: OpaquePointer?
        // 老数据 NULL 视为默认人设，一并归属。
        let sql = "SELECT id FROM sessions WHERE persona_id IS ?1 OR (persona_id IS NULL AND ?2 = '\(PersonaStore.defaultPersonaID)')"
        var ids: [String] = []
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (personaId as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (personaId as NSString).utf8String, -1, nil)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = Self.colText(stmt, 0)
                if !id.isEmpty { ids.append(id) }
            }
        }
        sqlite3_finalize(stmt)
        // 先统一收尾（与手动删除路径同一条），再逐行删。
        await MainActor.run {
            for id in ids {
                SessionTeardown.tearDownRuntime(sessionId: id, reason: "persona deleted")
            }
        }
        for id in ids {
            deleteSession(id)
        }
    }

    /// Returns true only when this session's own row was deleted. A child
    /// failure is logged but does not flip the parent's result: the parent
    /// row is what the list shows, and a failed child leaves an invisible
    /// orphan row rather than a visible one.
    @discardableResult
    func deleteSession(_ id: String) -> Bool {
        invalidateSessionListCache()
        // [batch7][T-p1-delegate-task] Cascade to child (sub agent) sessions
        // FIRST — they are reachable only through this parent, so an orphaned
        // child would be invisible (home list filters them out) yet still
        // occupy storage and sync. Each goes through the full funnel below
        // (local rows).
        for childId in childSessionIds(of: id) {
            let childOk = deleteSession(childId)
            if !childOk {
                logger.error("[DELETE] child session delete failed id=\(childId.prefix(8)) parent=\(id.prefix(8))")
            }
        }

        return deleteSessionLocalRowsOnly(id)

    }

    /// Hard-delete a session and its children locally.
    /// Used by the backup importer when overwrite mode replaces a session.
    /// Returns true only when this session's own row was deleted.
    @discardableResult
    func deleteSessionLocalOnly(_ id: String) -> Bool {
        // [batch7][T-p1-delegate-task] Mirror the cascade locally.
        for childId in childSessionIds(of: id) {
            let childOk = deleteSessionLocalOnly(childId)
            if !childOk {
                logger.error("[DELETE] child session local-only delete failed id=\(childId.prefix(8)) parent=\(id.prefix(8))")
            }
        }
        return deleteSessionLocalRowsOnly(id)
    }

    /// [batch7][T-p1-delegate-task] Ids of the hidden child sessions of
    /// `parentId` — the one query every delete path uses to expand a
    /// user's selection to what really goes away.
    func childSessionIds(of parentId: String) -> [String] {
        // [redo-948 #5-fix] 和根查询一样过滤空 id：坏数据下 `id` 为空的行
        // 计数会多算一条，而 deleteSession 那边跳过空 id 的行，两边对不上。
        let sql = "SELECT id FROM sessions WHERE parent_session_id = ? AND id IS NOT NULL AND id <> ''"
        var stmt: OpaquePointer?
        var ids: [String] = []
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (parentId as NSString).utf8String, -1, nil)
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) {
                    let id = String(cString: c)
                    if !id.isEmpty { ids.append(id) }
                }
            }
        }
        sqlite3_finalize(stmt)
        return ids
    }

    /// True if a session row exists locally. Lightweight existence check
    /// for inbound delete handlers — they need to know whether to log a
    /// real deletion or a no-op.
    func sessionExists(id: String) -> Bool {
        let sql = "SELECT 1 FROM sessions WHERE id = ? LIMIT 1"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    /// [S7] Returns true only when the sessions-row DELETE actually landed.
    /// The UI removes the row optimistically before awaiting this call, so
    /// a silent false here is what used to resurrect a "deleted" session
    /// on the next refresh with no error anywhere.
    /// Precondition: callers must NOT wrap deleteSession /
    /// deleteSessionLocalOnly in an outer transaction. This function owns
    /// the transaction when autocommit is on (BEGIN/COMMIT/ROLLBACK itself);
    /// called inside an outer transaction it skips all three, and
    /// deleteSessionMedia would then run before the outer COMMIT — files
    /// deleted for a session whose row delete may still roll back. No
    /// caller does this today (ContentView, SessionsOffloadBridge,
    /// DebugRPCProviderChat, BackupImporter all call it with no open
    /// transaction); keep it that way. The debug assertion below enforces it.
    @discardableResult
    private func deleteSessionLocalRowsOnly(_ id: String) -> Bool {
        // [T-ios-listsessions-cache] Invalidate here (the low-level row delete)
        // so ALL callers are covered — deleteSession AND deleteSessionLocalOnly.
        invalidateSessionListCache()
        // [FK reorder] Child rows go FIRST. `messages.session_id` and
        // `compact_markers.session_id` both carry a declared FK to
        // `sessions(id)` with no ON DELETE CASCADE, and `PRAGMA
        // foreign_keys=ON` is set, so deleting the parent row while any child
        // row exists fails with SQLITE_CONSTRAINT — every real conversation
        // (any messages at all) could never be deleted, which is exactly the
        // user-reported "Couldn't delete this conversation" failure. The old
        // row-first order (S7) was meant to keep a failed delete clean, but
        // with FK enforcement it made the delete fail deterministically
        // instead. The row DELETE below is still the success gate: if it
        // fails, we log and return false and the UI restores the row and
        // tells the user.
        // [batch16-P1] The reorder is atomic: the child deletes and the row
        // DELETE run inside ONE transaction (nested-safe, same pattern as
        // appendMessages — BEGIN/COMMIT/ROLLBACK only when this call owns
        // the transaction). If any step fails we roll back and return false,
        // so the session stays whole — the old S7 guarantee, restored. A
        // child failure is reported as a child failure, not misblamed on
        // the row DELETE later. deleteSessionMedia is filesystem-only and
        // cannot be rolled back, so it runs only AFTER a successful COMMIT,
        // never before the gate.
        let ownsTransaction = sqlite3_get_autocommit(db) != 0
        // [batch16-P1] Enforce the no-outer-transaction precondition (see the
        // doc comment): in debug, a wrapped call fails loudly here instead of
        // silently running the media delete ahead of an outer COMMIT. In
        // release the nested-safe fallback below is unchanged.
        assert(ownsTransaction, "[DELETE] deleteSessionLocalRowsOnly must not be called inside an outer transaction")
        // [batch16-P1] A failed BEGIN must abort the delete: without it the
        // DELETEs below would run one-by-one in autocommit and atomicity
        // would silently dissolve. No ROLLBACK here — a failed BEGIN leaves
        // no transaction open.
        if ownsTransaction, !execChecked("BEGIN TRANSACTION") {
            logger.error("[DELETE] BEGIN failed id=\(id.prefix(8)): \(String(cString: sqlite3_errmsg(db))) — aborting delete, session kept whole")
            return false
        }

        if !deleteMessages(sessionId: id) {
            if ownsTransaction { exec("ROLLBACK") }
            logger.error("[DELETE] deleteMessages failed id=\(id.prefix(8)) — aborting delete, session kept whole")
            return false
        }
        if !deleteCompactMarkers(sessionId: id) {
            if ownsTransaction { exec("ROLLBACK") }
            logger.error("[DELETE] deleteCompactMarkers failed id=\(id.prefix(8)) — aborting delete, session kept whole")
            return false
        }

        let sql = "DELETE FROM sessions WHERE id = ?"
        var stmt: OpaquePointer?
        var rowDeleted = false
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil)
            let stepRc = sqlite3_step(stmt)
            // [AUD2-09] The delete used to drop a failed step on the floor. The
            // sidebar removes the row optimistically before this runs, so a
            // failed DELETE left the session in the store with nothing in the
            // logs — the row simply reappeared on the next refresh. Surface it.
            if stepRc != SQLITE_DONE {
                logger.error("[DELETE] sessions row delete failed id=\(id.prefix(8)) rc=\(stepRc): \(String(cString: sqlite3_errmsg(db)))")
            } else {
                rowDeleted = true
            }
        } else {
            logger.error("[DELETE] sessions delete prepare failed id=\(id.prefix(8)): \(String(cString: sqlite3_errmsg(db)))")
        }
        sqlite3_finalize(stmt)
        guard rowDeleted else {
            if ownsTransaction { exec("ROLLBACK") }
            return false
        }

        // [batch16-P1] A failed COMMIT must abort the delete: the transaction
        // stays open, so the row is still there and the media must NOT be
        // deleted, and the UI must NOT be told success. Roll back (best
        // effort) so the leaked transaction cannot poison later writes —
        // with autocommit off, appendMessages and other delete paths would
        // think they are inside an outer transaction, skip BEGIN/COMMIT,
        // and pile uncommitted writes into the leaked transaction.
        if ownsTransaction {
            if !execChecked("COMMIT") {
                logger.error("[DELETE] COMMIT failed id=\(id.prefix(8)): \(String(cString: sqlite3_errmsg(db))) — rolling back, session kept whole")
                if !execChecked("ROLLBACK") {
                    logger.error("[DELETE] ROLLBACK after failed COMMIT also failed id=\(id.prefix(8)): \(String(cString: sqlite3_errmsg(db))) — transaction left open, later writes may be affected")
                }
                return false
            }
        }

        // Files cannot be rolled back: media runs only now that the DB
        // delete has committed (see the function comment above).
        deleteSessionMedia(id)

        // [T-ios-session-paused-badge] Drop any badge state for a deleted session
        // so a stale "paused" badge can't linger in the persisted store.
        Task { @MainActor in SessionBadgeStore.shared.clearAll(for: id) }
        // [T-ios-delete-session-live-activity] All delete funnels (swipe /
        // long-press / batch / RPC) converge here, so
        // this is the single place that guarantees a deleted conversation never
        // stays visible in the Dynamic Island / Lock Screen. Order matters:
        // setInactive first so the tracker (and any snapshot rebuild) no longer
        // contains the session, then let the Live Activity manager end or trim
        // the on-screen activity.
        Task { @MainActor in
            SessionActivityTracker.shared.setInactive(id, source: "sessionDeleted")
            AgentLiveActivityManager.shared.handleSessionDeleted(id)
        }
        return true
    }

    // MARK: - Message CRUD

    /// [batch2 / W1A-02] Returns the number of rows actually inserted (1 on
    /// success, 0 when the write failed), so callers can surface the failure
    /// instead of believing the message landed.
    @discardableResult
    func appendMessage(_ message: RawMessage) -> Int {
        appendMessages([message])
    }

    /// Batch-insert multiple messages in a single SQLite transaction.
    /// This reduces disk I/O by coalescing multiple writes into one fsync.
    ///
    /// [batch2 / W1A-02, W3A-05] Returns the number of rows actually inserted.
    /// All-or-nothing when we own the transaction: any failed row rolls the
    /// whole batch back and returns 0. Rows that did not land are never
    /// recorded (the old code recorded failed rows too, so downstream
    /// consumers chased messages that exist nowhere).
    @discardableResult
    func appendMessages(_ messages: [RawMessage]) -> Int {
        invalidateSessionListCache()
        guard !messages.isEmpty else { return 0 }
        // Drop assistant messages that carry no content the model could echo back —
        // a stream that aborts before producing any text or tool_use leaves an
        // assistant row with empty parts. On the next turn DeepSeek/OpenAI-compat
        // servers reject that history with `400 content or tool_calls must be set`.
        let messages = messages.filter { msg in
            guard msg.role == .assistant else { return true }
            // [batch3 / W1A-01] Error carriers are empty by design — the reload
            // path renders the banner from their error_info, and dropping them
            // is exactly what silently killed every persisted early failure.
            if msg.errorInfo != nil { return true }
            return msg.parts.contains { part in
                switch part {
                case .text(let s): return !s.isEmpty
                case .toolUse, .toolResult, .mediaRef: return true
                }
            }
        }
        guard !messages.isEmpty else {
            logger.info("[Store] appendMessages: all messages dropped after empty-assistant filter")
            return 0
        }
        let dbOK = (db != nil)
        let firstSid = messages.first?.sessionId.prefix(8) ?? "?"
        logger.info("[Store] appendMessages enter count=\(messages.count) dbOpen=\(dbOK) sid=\(firstSid)")

        let sql = """
            INSERT INTO messages (id, session_id, role, parts_json, created_at, token_usage, sort_order, reasoning_content, stream_interrupt_count, updated_at, error_info, part_flags, model_id, model_display_name, provider_type, provider_instance_id, interrupted)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """

        // [batch2 / W3A-05] Only own a transaction when we're not already inside
        // one — a nested BEGIN errors out and our COMMIT would then swallow the
        // caller's outer transaction.
        let ownsTransaction = sqlite3_get_autocommit(db) != 0
        if ownsTransaction { exec("BEGIN TRANSACTION") }

        var touchedSessions = Set<String>()
        var insertedCount = 0
        var failedCount = 0
        for message in messages {
            var rowInserted = false
            let sortOrder = nextSortOrder(sessionId: message.sessionId)

            let partsJSON: String
            do {
                let data = try JSONEncoder().encode(message.parts)
                partsJSON = String(data: data, encoding: .utf8) ?? "[]"
            } catch {
                logger.error("Failed to encode message parts: \(error)")
                failedCount += 1
                continue
            }
            // [T-ios-listsessions-part-flags] derived from the parts we just encoded.
            let partFlags = Self.partFlags(for: message.parts)

            let usageJSON: String?
            if let usage = message.tokenUsage {
                usageJSON = (try? JSONEncoder().encode(usage)).flatMap { String(data: $0, encoding: .utf8) }
            } else {
                usageJSON = nil
            }

            var stmt: OpaquePointer?
            let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            if prepRC == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, (message.id as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 2, (message.sessionId as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 3, (message.role.rawValue as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 4, (partsJSON as NSString).utf8String, -1, nil)
                sqlite3_bind_double(stmt, 5, message.createdAt.timeIntervalSince1970)
                bindOptionalText(stmt, index: 6, value: usageJSON)
                sqlite3_bind_int64(stmt, 7, Int64(sortOrder))
                bindOptionalText(stmt, index: 8, value: message.reasoningContent)
                sqlite3_bind_int64(stmt, 9, Int64(message.streamInterruptCount))
                sqlite3_bind_double(stmt, 10, message.createdAt.timeIntervalSince1970)
                bindOptionalText(stmt, index: 11, value: message.errorInfo)  // [T-error-persist-ios]
                sqlite3_bind_int64(stmt, 12, Int64(partFlags))  // [T-ios-listsessions-part-flags]
                // [T-token-attribution-snapshot] Written from the message the
                // caller built, which carries the model that actually served
                // the turn. Never re-read from the session here — failover can
                // already have repointed it.
                bindOptionalText(stmt, index: 13, value: message.modelId)
                bindOptionalText(stmt, index: 14, value: message.modelDisplayName)
                bindOptionalText(stmt, index: 15, value: message.providerType)
                bindOptionalText(stmt, index: 16, value: message.providerInstanceId)
                sqlite3_bind_int(stmt, 17, Int32(message.interrupted ?? 0))
                let stepRC = sqlite3_step(stmt)
                if stepRC != SQLITE_DONE {
                    let errMsg = String(cString: sqlite3_errmsg(db))
                    logger.error("[Store] INSERT step failed rc=\(stepRC) sid=\(message.sessionId.prefix(8)) mid=\(message.id.prefix(8)) so=\(sortOrder) err=\(errMsg)")
                } else {
                    logger.info("[Store] INSERT ok sid=\(message.sessionId.prefix(8)) mid=\(message.id.prefix(8)) so=\(sortOrder) role=\(message.role.rawValue)")
                    rowInserted = true
                }
            } else {
                let errMsg = String(cString: sqlite3_errmsg(db))
                logger.error("[Store] INSERT prepare failed rc=\(prepRC) sid=\(message.sessionId.prefix(8)) err=\(errMsg)")
            }
            sqlite3_finalize(stmt)

            // [batch2 / W3A-05] Only rows that actually landed get counted
            // and touch their session — a failed row must not.
            if rowInserted {
                insertedCount += 1
                touchedSessions.insert(message.sessionId)
            } else {
                failedCount += 1
            }
        }

        // [batch2 / W1A-02, W3A-05] All-or-nothing when we own the transaction:
        // one failed row rolls the batch back and callers get 0, so a message
        // is never reported written when it isn't. Inside an outer transaction
        // we can't roll back alone — report the partial loudly instead.
        if ownsTransaction, failedCount > 0 {
            exec("ROLLBACK")
            logger.error("[Store] appendMessages ROLLBACK count=\(messages.count) failed=\(failedCount) sid=\(firstSid) — nothing persisted")
            return 0
        }
        if !ownsTransaction, failedCount > 0 {
            logger.error("[Store] appendMessages PARTIAL inside outer transaction count=\(messages.count) inserted=\(insertedCount) failed=\(failedCount) sid=\(firstSid)")
        }

        // Touch sessions once per session
        for sessionId in touchedSessions {
            touchSession(sessionId)
        }

        if ownsTransaction { exec("COMMIT") }

        // Prune oldest messages if any session exceeds the threshold
        for sessionId in touchedSessions {
            pruneOldMessages(sessionId: sessionId)
        }

        // Post notifications after commit
        for sessionId in touchedSessions {
            NotificationCenter.default.post(name: .sessionDidUpdate, object: sessionId)
        }

        return insertedCount
    }

    /// Diagnostic helper: returns (count, maxSortOrder) for a session. Used to detect
    /// silent write failures where appendMessage returns but the DB row never lands.
    func sessionWriteStats(sessionId: String) -> (count: Int, maxSortOrder: Int) {
        let sql = "SELECT COUNT(*), COALESCE(MAX(sort_order), -1) FROM messages WHERE session_id = ?"
        var stmt: OpaquePointer?
        var count = 0
        var maxSo = -1
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            if sqlite3_step(stmt) == SQLITE_ROW {
                count = Int(sqlite3_column_int64(stmt, 0))
                maxSo = Int(sqlite3_column_int64(stmt, 1))
            }
        }
        sqlite3_finalize(stmt)
        return (count, maxSo)
    }

    func loadMessages(sessionId: String) -> [RawMessage] {
        let totalStart = CFAbsoluteTimeGetCurrent()
        let sql = """
            SELECT id, session_id, role, parts_json, created_at, token_usage, reasoning_content, stream_interrupt_count, sort_order, error_info, model_id, model_display_name, provider_type, provider_instance_id, interrupted
            FROM messages WHERE session_id = ? ORDER BY sort_order ASC, created_at ASC, id ASC
        """
        var stmt: OpaquePointer?
        var messages: [RawMessage] = []
        var jsonDecodeTime: Double = 0

        let prepareResult = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        if prepareResult == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)

            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = String(cString: sqlite3_column_text(stmt, 0))
                let sessId = String(cString: sqlite3_column_text(stmt, 1))
                let roleStr = String(cString: sqlite3_column_text(stmt, 2))
                let partsStr = String(cString: sqlite3_column_text(stmt, 3))
                let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
                let usageStr = sqlite3_column_text(stmt, 5).map { String(cString: $0) }

                guard let role = MessageRole(rawValue: roleStr) else { continue }

                let decodeStart = CFAbsoluteTimeGetCurrent()
                let parts: [ContentPart]
                if let data = partsStr.data(using: .utf8) {
                    parts = (try? JSONDecoder().decode([ContentPart].self, from: data)) ?? []
                } else {
                    parts = []
                }

                let tokenUsage: StoredTokenUsage?
                if let usageData = usageStr?.data(using: .utf8) {
                    tokenUsage = try? JSONDecoder().decode(StoredTokenUsage.self, from: usageData)
                } else {
                    tokenUsage = nil
                }
                jsonDecodeTime += CFAbsoluteTimeGetCurrent() - decodeStart

                let reasoningContent = sqlite3_column_text(stmt, 6).map { String(cString: $0) }

                let streamInterruptCount = Int(sqlite3_column_int64(stmt, 7))
                let sortOrder = Int(sqlite3_column_int64(stmt, 8))
                let errorInfo = sqlite3_column_text(stmt, 9).map { String(cString: $0) }  // [T-error-persist-ios]
                var msg = RawMessage(
                    id: id, sessionId: sessId, role: role, parts: parts,
                    createdAt: createdAt, tokenUsage: tokenUsage,
                    reasoningContent: reasoningContent,
                    streamInterruptCount: streamInterruptCount
                )
                msg.sortOrder = sortOrder
                msg.errorInfo = errorInfo
                // [T-token-attribution-snapshot] Hydrated because backup export
                // serializes RawMessage straight through — dropping these here
                // would silently strip attribution from every exported package.
                msg.modelId = sqlite3_column_text(stmt, 10).map { String(cString: $0) }
                msg.modelDisplayName = sqlite3_column_text(stmt, 11).map { String(cString: $0) }
                msg.providerType = sqlite3_column_text(stmt, 12).map { String(cString: $0) }
                msg.providerInstanceId = sqlite3_column_text(stmt, 13).map { String(cString: $0) }
                msg.interrupted = Int(sqlite3_column_int(stmt, 14))
                messages.append(msg)
            }
        } else {
            let errMsg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
            logger.error("[ChatStore.loadMessages] sqlite3_prepare_v2 FAILED for session \(sessionId): \(errMsg) (code=\(prepareResult))")
            // Fallback: try simpler query without newer migration columns
            sqlite3_finalize(stmt)
            stmt = nil
            let fallbackSql = """
                SELECT id, session_id, role, parts_json, created_at, token_usage
                FROM messages WHERE session_id = ? ORDER BY sort_order ASC, created_at ASC, id ASC
            """
            if sqlite3_prepare_v2(db, fallbackSql, -1, &stmt, nil) == SQLITE_OK {
                logger.info("[ChatStore.loadMessages] Fallback query succeeded for session \(sessionId)")
                sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = String(cString: sqlite3_column_text(stmt, 0))
                    let sessId = String(cString: sqlite3_column_text(stmt, 1))
                    let roleStr = String(cString: sqlite3_column_text(stmt, 2))
                    let partsStr = String(cString: sqlite3_column_text(stmt, 3))
                    let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
                    let usageStr = sqlite3_column_text(stmt, 5).map { String(cString: $0) }

                    guard let role = MessageRole(rawValue: roleStr) else { continue }

                    let decodeStart = CFAbsoluteTimeGetCurrent()
                    let parts: [ContentPart]
                    if let data = partsStr.data(using: .utf8) {
                        parts = (try? JSONDecoder().decode([ContentPart].self, from: data)) ?? []
                    } else {
                        parts = []
                    }
                    let tokenUsage: StoredTokenUsage?
                    if let usageData = usageStr?.data(using: .utf8) {
                        tokenUsage = try? JSONDecoder().decode(StoredTokenUsage.self, from: usageData)
                    } else {
                        tokenUsage = nil
                    }
                    jsonDecodeTime += CFAbsoluteTimeGetCurrent() - decodeStart

                    messages.append(RawMessage(
                        id: id, sessionId: sessId, role: role, parts: parts,
                        createdAt: createdAt, tokenUsage: tokenUsage,
                        reasoningContent: nil,
                        streamInterruptCount: 0
                    ))
                }
            } else {
                let fallbackErr = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
                logger.error("[ChatStore.loadMessages] Fallback query ALSO FAILED for session \(sessionId): \(fallbackErr)")
            }
        }
        sqlite3_finalize(stmt)

        let totalElapsed = (CFAbsoluteTimeGetCurrent() - totalStart) * 1000
        let jsonElapsed = jsonDecodeTime * 1000
        // Only report loads that are actually slow. This fired on every
        // loadMessages regardless of duration, and the overwhelming majority are
        // a few milliseconds — noise that buries the outliers worth seeing.
        if totalElapsed > 20 {
            logger.info("[ChatStore.loadMessages] \(sessionId) — \(messages.count) messages in \(String(format: "%.1f", totalElapsed))ms (JSON decode: \(String(format: "%.1f", jsonElapsed))ms, SQL+IO: \(String(format: "%.1f", totalElapsed - jsonElapsed))ms)")
        }

        // DIAG: Detect sortOrder anomalies (duplicates, gaps). Small cost — O(n) scan.
        // loadMessages doesn't populate sortOrder on RawMessage, so re-query it.
        var sortOrders: [Int] = []
        let soSql = "SELECT sort_order FROM messages WHERE session_id = ? ORDER BY sort_order ASC, created_at ASC, id ASC"
        var soStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, soSql, -1, &soStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(soStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            while sqlite3_step(soStmt) == SQLITE_ROW {
                sortOrders.append(Int(sqlite3_column_int64(soStmt, 0)))
            }
        }
        sqlite3_finalize(soStmt)
        if !sortOrders.isEmpty {
            let uniq = Set(sortOrders)
            let dupCount = sortOrders.count - uniq.count
            let minSo = sortOrders.first!
            let maxSo = sortOrders.last!
            let expectedIfDense = maxSo - minSo + 1
            let gaps = expectedIfDense - sortOrders.count
            if dupCount > 0 || gaps > 0 {
                // Count duplicates per sortOrder value
                var counts: [Int: Int] = [:]
                for so in sortOrders { counts[so, default: 0] += 1 }
                let dupSamples = counts.filter { $0.value > 1 }.sorted(by: { $0.key < $1.key }).prefix(20)
                let dupStr = dupSamples.map { "\($0.key)×\($0.value)" }.joined(separator: ",")
                logger.error("[SortOrder] ANOMALY sid=\(sessionId.prefix(8)) count=\(sortOrders.count) uniq=\(uniq.count) dup=\(dupCount) min=\(minSo) max=\(maxSo) gaps=\(gaps)")
                logger.error("[SortOrder] duplicates (first 20): \(dupStr)")
                // Dump first 15 and last 5 sortOrder values to see structure
                let headSO = sortOrders.prefix(15).map(String.init).joined(separator: ",")
                let tailSO = sortOrders.suffix(5).map(String.init).joined(separator: ",")
                logger.error("[SortOrder] head 15: \(headSO)")
                logger.error("[SortOrder] tail 5:  \(tailSO)")
            }
            // The healthy branch used to log an "[SortOrder] OK …" line on every
            // loadMessages — 6,628 lines in a single day (2026-08-11), the
            // largest single source of log noise. The ANOMALY branch above is
            // what carries signal: duplicates and gaps are real data problems.
        }

        return messages
    }

    /// [T-ios-session-paused-badge-hardkill] Returns the set of session ids whose
    /// agent loop was left interrupted, derived purely from the persisted message
    /// tail — so it survives a hard kill (jetsam/SIGKILL) where the background-
    /// task expiry handler never ran to push the `.paused` badge.
    ///
    /// Lightweight: fetches ONLY the last message row per session (one query with
    /// a correlated max(sort_order) subquery), not the full history. Applies the
    /// SAME predicate as `AIChatViewModel.loadSession`'s interrupted-agent-loop
    /// detection (kept in sync intentionally):
    ///   - last row is a user message of ALL toolResult parts (tools ran, the
    ///     next model call never happened), OR
    ///   - last row is the synthetic "Continue" stop message, OR
    ///   - last row is an assistant message containing a toolUse (model asked for
    ///     tools that never executed).
    func interruptedSessionIds() -> Set<String> {
        Set(interruptedSessionsWithTailDate().keys)
    }

    /// [T-ios-group-pause-badge-reconcile-stamp] Same scan as
    /// `interruptedSessionIds`, but each id carries the `created_at` of the
    /// interrupted tail message — i.e. WHEN the session was left hanging.
    ///
    /// The badge store needs this because reconcile is the only writer that can
    /// see a session's paused state without having witnessed the interruption:
    /// after a hard kill (or on the first launch after the freshness window
    /// shipped) it restores the marker for sessions interrupted arbitrarily long
    /// ago. Stamping those `Date()` declares a days-old pause "just happened",
    /// which is exactly what kept stale badges lighting their group cards. The
    /// tail's own timestamp is the real entry time and is already in the row we
    /// read, so recovering it costs one extra column, not another query.
    func interruptedSessionsWithTailDate() -> [String: Date] {
        // Last row per session = the message with the maximum (sort_order,
        // created_at, id) ordering used everywhere else. Correlated subquery on
        // sort_order is enough in practice; ties are vanishingly rare and a
        // mis-pick there only changes a transient badge, never data.
        // [redo-948 #6] 也要读 interrupted：后台被杀时落盘的是纯文本草稿行，
        // 没有任何 toolUse，只按 parts 判会把「没答完」当成已完成，列表就没
        // 暂停徽标。这一列和 loadSession 的 lastEntry.isInterrupted 是同一份标记。
        let sql = """
            SELECT m.session_id, m.role, m.parts_json, m.created_at, m.interrupted
            FROM messages m
            WHERE m.sort_order = (
                SELECT MAX(m2.sort_order) FROM messages m2 WHERE m2.session_id = m.session_id
            )
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            let err = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
            logger.error("[ChatStore.interruptedSessionIds] prepare failed: \(err)")
            return [:]
        }

        var result: [String: Date] = [:]
        // A session can have >1 row sharing the max sort_order (tie); take the
        // last one seen, mirroring the ASC ordering's final element.
        var lastBySession: [String: (role: MessageRole, parts: [ContentPart], createdAt: Double, interrupted: Int)] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let sid = String(cString: sqlite3_column_text(stmt, 0))
            let roleStr = String(cString: sqlite3_column_text(stmt, 1))
            let partsStr = String(cString: sqlite3_column_text(stmt, 2))
            let createdAt = sqlite3_column_double(stmt, 3)
            let interrupted = Int(sqlite3_column_int(stmt, 4))
            guard let role = MessageRole(rawValue: roleStr) else { continue }
            let parts: [ContentPart] = partsStr.data(using: .utf8)
                .flatMap { try? JSONDecoder().decode([ContentPart].self, from: $0) } ?? []
            lastBySession[sid] = (role, parts, createdAt, interrupted)
        }

        for (sid, entry) in lastBySession {
            if Self.isInterruptedTail(role: entry.role, parts: entry.parts, interrupted: entry.interrupted) {
                // created_at of 0 (or a garbage row) would read as 1970 and make
                // the badge permanently stale rather than permanently fresh —
                // the safe direction, but still wrong, so fall back to "now" and
                // let the normal window govern it.
                result[sid] = entry.createdAt > 0
                    ? Date(timeIntervalSince1970: entry.createdAt)
                    : Date()
            }
        }
        logger.info("[ChatStore.interruptedSessionIds] scanned \(lastBySession.count) sessions → \(result.count) interrupted")
        return result
    }

    /// [T-ios-session-paused-badge-hardkill] The interrupted-tail predicate,
    /// factored out so it stays identical to `loadSession`'s inline logic. Keep
    /// the two in sync if either changes.
    /// [redo-948 #6] 只回答「这条会话的尾行看起来是不是没答完」，专门给列表
    /// 暂停徽标用。**刻意不采用 `recheckCanResumeFromHistory` 里那条
    /// `isUnansweredUserTurn`**：它对任何普通 user 尾行都成立（恒真），抄过来
    /// 等于给每条「用户说了话、还没等到回复」的会话都挂暂停徽标。
    ///
    /// 徽标与自动续写是两套判定，别混：
    /// - 徽标（这里）：只看持久化的尾行形态，进程死了也还能算出来；
    /// - 自动续写：只认进程内的挂起分类 `isBackgroundSuspensionError`
    ///   （后台时长 + 本轮有产出 + 连接类错误码）。列表对账只写徽标状态，
    ///   不触发任何续写。
    static func isInterruptedTail(role: MessageRole, parts: [ContentPart], interrupted: Int = 0) -> Bool {
        if role == .user {
            let allToolResults = !parts.isEmpty && parts.allSatisfy {
                if case .toolResult = $0 { return true }; return false
            }
            let isContinueMessage = parts.count == 1 && {
                if case .text(let t) = parts.first,
                   t.contains("The user stopped the previous response") {
                    return true
                }
                return false
            }()
            return allToolResults || isContinueMessage
        } else if role == .assistant {
            // [redo-948 #6] 后台中断时落盘的草稿是纯文本行、没有 toolUse，
            // 光看 parts 会漏。interrupted 列跟 loadSession 的
            // lastEntry.isInterrupted 是同一份标记。
            if interrupted != 0 { return true }
            return parts.contains {
                if case .toolUse = $0 { return true }; return false
            }
        }
        return false
    }

    /// [S10] Returns true only when the DELETE step actually ran
    /// (prepare + step both OK). A row count is the wrong signal for a
    /// whole-session clear — an empty chat deletes zero rows and that is
    /// success, not failure — so callers that need to know "did the write
    /// land" check this Bool, not a count. (Contrast
    /// deleteMessagesByIds, where the caller knows the rows exist and a
    /// zero count means the delete missed.)
    @discardableResult
    func deleteMessages(sessionId: String) -> Bool {
        invalidateSessionListCache()
        // Mark every message dirty for cloud deletion BEFORE the DELETE so other
        // devices remove them on next sync. Without this, Clear Chat wipes
        // locally but iCloud re-hydrates the rows on the next pull.
        let selSql = "SELECT id FROM messages WHERE session_id = ?"
        var selStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, selSql, -1, &selStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(selStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            while sqlite3_step(selStmt) == SQLITE_ROW {
                let msgId = String(cString: sqlite3_column_text(selStmt, 0))
            }
        }
        sqlite3_finalize(selStmt)

        let sql = "DELETE FROM messages WHERE session_id = ?"
        var stmt: OpaquePointer?
        var deleted = false
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            let rc = sqlite3_step(stmt)
            deleted = (rc == SQLITE_DONE)
            if !deleted {
                logger.error("[S10] deleteMessages step failed sid=\(sessionId.prefix(8)) rc=\(rc): \(String(cString: sqlite3_errmsg(db)))")
            }
        } else {
            logger.error("[S10] deleteMessages prepare failed sid=\(sessionId.prefix(8)): \(String(cString: sqlite3_errmsg(db)))")
        }
        sqlite3_finalize(stmt)
        return deleted
    }

    /// Delete specific message rows by id (local-initiated).
    /// [T-ios-retry-db-drift 09-27] retry() rolls failed entries back from
    /// agentHistory (the failed assistant + orphaned tool_result carriers);
    /// their DB rows must go with them. The truncation paths
    /// (retryFromMessage / edit / deleteFromMessage) pass
    /// `keepCount = agentHistory.count` to deleteMessagesAfter and trust
    /// agentHistory:DB == 1:1 — rows left behind by retry() made every later
    /// truncation cut one row too early, and the "extra" rows (usually the
    /// most recent AI turns) vanished after the next reload.
    /// propagates to other devices instead of being re-hydrated by sync.
    /// [S10/S11] Returns the number of rows actually deleted, so callers
    /// can tell a failed delete (0 rows) from a landed one instead of
    /// assuming the detached write succeeded.
    @discardableResult
    func deleteMessagesByIds(sessionId: String, ids: [String]) -> Int {
        guard !ids.isEmpty else { return 0 }
        invalidateSessionListCache()
        for id in ids {
        }
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        let sql = "DELETE FROM messages WHERE session_id = ? AND id IN (\(placeholders))"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            for (i, id) in ids.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 2), (id as NSString).utf8String, -1, nil)
            }
            sqlite3_step(stmt)
        }
        let changes = Int(sqlite3_changes(db))
        sqlite3_finalize(stmt)
        logger.info("[DeleteByIds] sid=\(sessionId.prefix(8)) requested=\(ids.count) deleted=\(changes) ids=\(ids.map { $0.prefix(8) }.joined(separator: ","))")
        return changes
    }

    /// [T-ios-rerun-from-tool-block-position] Rewrite a single message row's
    /// parts in place. Used by retryFromToolBlock's sub-message cut: when the
    /// re-run anchor is a tool_use that is NOT the first block of its assistant
    /// turn, we keep the earlier blocks and must persist the trimmed parts back
    /// to that exact row (deleteMessagesAfter only drops whole rows after the
    /// boundary; it does not rewrite a kept row). Mirrors appendMessage's
    /// parts_json encoding.
    func updateMessageParts(messageId: String, parts: [ContentPart]) {
        invalidateSessionListCache()
        let partsJSON: String
        do {
            let data = try JSONEncoder().encode(parts)
            partsJSON = String(data: data, encoding: .utf8) ?? "[]"
        } catch {
            logger.error("[updateMessageParts] encode failed id=\(messageId.prefix(8)): \(error)")
            return
        }
        // [T-ios-listsessions-part-flags] keep the bitmask in lockstep with parts_json.
        let partFlags = Self.partFlags(for: parts)
        let sql = "UPDATE messages SET parts_json = ?, updated_at = ?, part_flags = ? WHERE id = ?"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (partsJSON as NSString).utf8String, -1, nil)
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            sqlite3_bind_int64(stmt, 3, Int64(partFlags))
            sqlite3_bind_text(stmt, 4, (messageId as NSString).utf8String, -1, nil)
            let rc = sqlite3_step(stmt)
            logger.info("[updateMessageParts] id=\(messageId.prefix(8)) parts=\(parts.count) stepRC=\(rc)")
        }
        sqlite3_finalize(stmt)
        // Mark dirty so the rewritten row syncs to iCloud.
    }

    /// [T-bka-interrupted-draft] Update a mid-stream flushed draft in place.
    /// Called every few seconds while text streams and again on background /
    /// expiry. `interrupted` stays non-zero until the turn completes, so a
    /// process kill leaves a recoverable row instead of nothing.
    func updateMessageDraft(messageId: String, parts: [ContentPart],
                            reasoningContent: String?, interrupted: Int) {
        invalidateSessionListCache()
        let partsJSON: String
        do {
            let data = try JSONEncoder().encode(parts)
            partsJSON = String(data: data, encoding: .utf8) ?? "[]"
        } catch {
            logger.error("[DraftFlush] encode failed id=\(messageId.prefix(8)): \(error)")
            return
        }
        let partFlags = Self.partFlags(for: parts)
        let sql = "UPDATE messages SET parts_json = ?, reasoning_content = ?, interrupted = ?, part_flags = ?, updated_at = ? WHERE id = ?"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (partsJSON as NSString).utf8String, -1, nil)
            bindOptionalText(stmt, index: 2, value: reasoningContent)
            sqlite3_bind_int(stmt, 3, Int32(interrupted))
            sqlite3_bind_int64(stmt, 4, Int64(partFlags))
            sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)
            sqlite3_bind_text(stmt, 6, (messageId as NSString).utf8String, -1, nil)
            let rc = sqlite3_step(stmt)
            logger.debug("[DraftFlush] id=\(messageId.prefix(8)) parts=\(parts.count) interrupted=\(interrupted) stepRC=\(rc)")
        }
        sqlite3_finalize(stmt)
    }

    /// [T-bka-interrupted-draft] Turn a flushed draft row into the final answer
    /// in place: parts / usage / reasoning / retry count, and interrupted=0.
    /// Keeping the row id (and sort_order) is what prevents a duplicate bubble
    /// and keeps the reply before any queued user row.
    func finalizeMessageDraft(messageId: String, parts: [ContentPart],
                              reasoningContent: String?, streamInterruptCount: Int,
                              tokenUsage: StoredTokenUsage?, errorInfo: String?,
                              interrupted: Int) {
        invalidateSessionListCache()
        let partsJSON: String
        do {
            let data = try JSONEncoder().encode(parts)
            partsJSON = String(data: data, encoding: .utf8) ?? "[]"
        } catch {
            logger.error("[DraftFlush] final encode failed id=\(messageId.prefix(8)): \(error)")
            return
        }
        let usageJSON: String? = {
            guard let tokenUsage else { return nil }
            guard let data = try? JSONEncoder().encode(tokenUsage) else { return nil }
            return String(data: data, encoding: .utf8)
        }()
        let partFlags = Self.partFlags(for: parts)
        let sql = """
            UPDATE messages SET parts_json = ?, reasoning_content = ?, stream_interrupt_count = ?,
                   token_usage = ?, error_info = ?, interrupted = ?, part_flags = ?, updated_at = ?
            WHERE id = ?
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (partsJSON as NSString).utf8String, -1, nil)
            bindOptionalText(stmt, index: 2, value: reasoningContent)
            sqlite3_bind_int(stmt, 3, Int32(streamInterruptCount))
            bindOptionalText(stmt, index: 4, value: usageJSON)
            bindOptionalText(stmt, index: 5, value: errorInfo)
            sqlite3_bind_int(stmt, 6, Int32(interrupted))
            sqlite3_bind_int64(stmt, 7, Int64(partFlags))
            sqlite3_bind_double(stmt, 8, Date().timeIntervalSince1970)
            sqlite3_bind_text(stmt, 9, (messageId as NSString).utf8String, -1, nil)
            let rc = sqlite3_step(stmt)
            logger.info("[DraftFlush] FINAL id=\(messageId.prefix(8)) parts=\(parts.count) stepRC=\(rc)")
        }
        sqlite3_finalize(stmt)
    }

    /// [audit-C8/C9] If `url` lives under `Library/MinisChat/minis/<sid>/...`,
    /// return the session id plus every file beneath it as paths relative to
    /// the session dir (a single file yields one entry; a directory yields
    /// its whole tree). Returns nil when the URL is outside every session
    /// dir — those files have no chat/DB references to scrub — or when it
    /// does not exist. Must be called BEFORE the item is deleted: a deleted
    /// directory cannot be enumerated afterwards.
    static func sessionFilesForDeletion(at url: URL) -> (sessionId: String, relativePaths: Set<String>)? {
        let fm = FileManager.default
        guard let lib = fm.urls(for: .libraryDirectory, in: .userDomainMask).first else { return nil }
        let base = lib.appendingPathComponent("MinisChat/minis", isDirectory: true).standardized.path
        let std = url.standardized.path
        guard std.hasPrefix(base + "/") else { return nil }
        let remainder = String(std.dropFirst(base.count + 1))
        let components = remainder.split(separator: "/")
        guard let sid = components.first else { return nil }
        let sessionId = String(sid)
        let sessionDir = lib.appendingPathComponent("MinisChat/minis/\(sessionId)", isDirectory: true)
        let sessionStd = sessionDir.standardized.path
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: std, isDirectory: &isDir) else { return nil }
        var paths = Set<String>()
        if isDir.boolValue {
            guard let enumerator = fm.enumerator(at: URL(fileURLWithPath: std), includingPropertiesForKeys: [.isDirectoryKey], options: []) else { return nil }
            for case let fileURL as URL in enumerator {
                let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey])
                guard values?.isDirectory == false else { continue }
                let rel = fileURL.standardized.path
                guard rel.hasPrefix(sessionStd + "/") else { continue }
                paths.insert(String(rel.dropFirst(sessionStd.count + 1)))
            }
        } else {
            guard std.hasPrefix(sessionStd + "/") else { return nil }
            paths.insert(String(std.dropFirst(sessionStd.count + 1)))
        }
        return (sessionId, paths)
    }

    /// [audit-C8/C9] Scrub references to deleted files from one session's
    /// persisted messages, and report how many rows were rewritten.
    ///
    /// A deleted file leaves three structured references behind: `<file
    /// path="..."/>` elements inside `<user-attached-files>` XML in user
    /// text parts, `.mediaRef` parts whose `relativePath` / `linuxPath`
    /// points at the file, and media refs nested inside `.toolResult`
    /// parts — `tr.mediaRef` (screenshot actions, re-sent to the model on
    /// reload) and `tr.snapshot.mediaRef` (browser-screenshot image).
    /// All render as ghost tiles on reload and are re-sent to the model
    /// verbatim, so every affected row is rewritten via
    /// `updateMessageParts`. Callers pass the paths relative to the
    /// session dir (see `sessionFilesForDeletion`); matching is by the
    /// Linux path (`/var/minis/<rel>`) for XML entries and by both the
    /// Linux path and the minis-relative path (`<sid>/<rel>`) for media refs.
    /// Free-text mentions of a path (e.g. an @-mention pasted into the
    /// prompt) are not structured references and are intentionally untouched.
    ///
    /// - Returns: the number of message rows rewritten (0 when nothing
    ///   referenced the deleted files).
    @discardableResult
    func purgeDeletedFileReferences(sessionId: String, sessionRelativePaths: Set<String>) -> Int {
        guard !sessionRelativePaths.isEmpty else { return 0 }
        let linuxPaths = Set(sessionRelativePaths.map { "/var/minis/" + $0 })
        let relPaths = Set(sessionRelativePaths.map { sessionId + "/" + $0 })
        // Nil out a ref pointing at a deleted file, else return it as-is.
        // Mirrors the matching in this function's top-level mediaRef path
        // and the nested walk in rewritingSessionMediaPaths.
        func scrubRef(_ ref: MediaRef?) -> MediaRef? {
            guard let ref else { return nil }
            if relPaths.contains(ref.relativePath)
                || (ref.linuxPath.map { linuxPaths.contains($0) } ?? false) {
                return nil
            }
            return ref
        }
        func scrubSnapshot(_ snap: ToolSnapshot?) -> ToolSnapshot? {
            guard let snap else { return nil }
            let mediaRef = scrubRef(snap.mediaRef)
            guard mediaRef != snap.mediaRef else { return snap }
            return ToolSnapshot(type: snap.type, text: snap.text,
                                mediaRef: mediaRef, duration: snap.duration)
        }
        var rewritten = 0
        for msg in loadMessages(sessionId: sessionId) {
            var parts = msg.parts
            var changed = false
            // Drop mediaRef parts pointing at a deleted file.
            let beforeCount = parts.count
            parts.removeAll { part in
                guard case .mediaRef(let ref) = part else { return false }
                return relPaths.contains(ref.relativePath)
                    || (ref.linuxPath.map { linuxPaths.contains($0) } ?? false)
            }
            if parts.count != beforeCount { changed = true }
            // Strip <file> elements for deleted files out of the XML block.
            for i in parts.indices {
                guard case .text(let s) = parts[i], s.contains("<user-attached-files>") else { continue }
                if let scrubbed = Self.stripDeletedFiles(fromAttachedFilesXML: s, linuxPaths: linuxPaths), scrubbed != s {
                    parts[i] = .text(scrubbed)
                    changed = true
                }
            }
            // Scrub refs nested in tool results: a screenshot action
            // persists its image as tr.mediaRef (re-sent to the model on
            // reload) and a browser screenshot as tr.snapshot.mediaRef.
            // Drop the matching ref (nil); the rest of the result — output
            // text, success, pageURL, status — stays, so the part itself
            // is never removed.
            for i in parts.indices {
                guard case .toolResult(let tr) = parts[i] else { continue }
                let newMediaRef = scrubRef(tr.mediaRef)
                let newSnapshot = scrubSnapshot(tr.snapshot)
                guard newMediaRef != tr.mediaRef || newSnapshot != tr.snapshot else { continue }
                parts[i] = .toolResult(ToolResult(
                    toolUseId: tr.toolUseId,
                    output: tr.output,
                    success: tr.success,
                    mediaRef: newMediaRef,
                    snapshot: newSnapshot,
                    pageURL: tr.pageURL,
                    status: tr.status
                ))
                changed = true
            }
            guard changed else { continue }
            // Never persist a part-less row: a message that was only a media
            // ref keeps a single empty text part so reload still yields a row.
            if parts.isEmpty { parts = [.text("")] }
            updateMessageParts(messageId: msg.id, parts: parts)
            rewritten += 1
        }
        if rewritten > 0 {
            logger.info("[purgeDeletedFileReferences] session=\(sessionId.prefix(8)) rows=\(rewritten) files=\(sessionRelativePaths.count)")
        }
        return rewritten
    }

    /// Remove `<file path="..."/>` elements whose path is in `linuxPaths`
    /// from a `<user-attached-files>` block, and drop the whole block when
    /// no `<file>` entries remain. Also handles the legacy `- path: ...`
    /// YAML lines (removing the entry's `size:` / `modified:` lines with
    /// it). Returns nil when the text holds no such block, and the input
    /// unchanged when nothing in the block matches.
    static func stripDeletedFiles(fromAttachedFilesXML text: String, linuxPaths: Set<String>) -> String? {
        guard let openRange = text.range(of: "<user-attached-files>") else { return nil }
        let closeTag = "</user-attached-files>"
        let body: String
        let endBound: String.Index
        let hasClose: Bool
        if let closeRange = text.range(of: closeTag) {
            body = String(text[openRange.upperBound..<closeRange.lowerBound])
            endBound = closeRange.upperBound
            hasClose = true
        } else {
            body = String(text[openRange.upperBound...])
            endBound = text.endIndex
            hasClose = false
        }
        var newBody = body
        if body.contains("<file ") {
            let pattern = #"<file\s+path="([^"]*)"(?:\s+url="[^"]*")?(?:\s+size="[^"]*")?(?:\s+modified="[^"]*")?\s*/>"#
            guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
            let nsBody = body as NSString
            let matches = re.matches(in: body, range: NSRange(location: 0, length: nsBody.length))
            var mutable = body
            for match in matches.reversed() {
                let pathRange = match.range(at: 1)
                guard pathRange.location != NSNotFound else { continue }
                guard linuxPaths.contains(nsBody.substring(with: pathRange)) else { continue }
                var removeRange = match.range
                // Swallow one trailing newline so no blank line is left behind.
                let end = removeRange.location + removeRange.length
                if end < (mutable as NSString).length, (mutable as NSString).character(at: end) == 0x0A {
                    removeRange.length += 1
                }
                mutable = (mutable as NSString).replacingCharacters(in: removeRange, with: "")
            }
            newBody = mutable
        } else if body.contains("- path: ") {
            // Legacy YAML format: "- path: X" lines with following size: / modified: lines.
            var out: [String] = []
            let lines = body.components(separatedBy: "\n")
            var i = 0
            while i < lines.count {
                let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("- path: "),
                   linuxPaths.contains(String(trimmed.dropFirst("- path: ".count))) {
                    i += 1
                    while i < lines.count {
                        let t = lines[i].trimmingCharacters(in: .whitespaces)
                        if t.hasPrefix("size: ") || t.hasPrefix("modified: ") { i += 1 } else { break }
                    }
                    continue
                }
                out.append(lines[i])
                i += 1
            }
            newBody = out.joined(separator: "\n")
        }
        // No entries left — drop the whole block.
        if !newBody.contains("<file ") && !newBody.contains("- path: ") {
            let head = String(text[..<openRange.lowerBound])
            let tail = String(text[endBound...])
            return (head + tail).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var result = String(text[..<openRange.lowerBound]) + "<user-attached-files>" + newBody
        if hasClose { result += closeTag }
        result += String(text[endBound...])
        return result
    }

    /// [F7] Load one message row's parts, for the offload stub write-back.
    /// Returns nil when the row does not exist or its parts cannot be decoded.
    /// Mirrors replaceTextPartContainingCode's SELECT pattern.
    func loadMessageParts(messageId: String) -> [ContentPart]? {
        let selectSQL = "SELECT parts_json FROM messages WHERE id = ? LIMIT 1"
        var selectStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, selectSQL, -1, &selectStmt, nil) == SQLITE_OK else {
            sqlite3_finalize(selectStmt)
            return nil
        }
        sqlite3_bind_text(selectStmt, 1, (messageId as NSString).utf8String, -1, nil)
        defer { sqlite3_finalize(selectStmt) }
        guard sqlite3_step(selectStmt) == SQLITE_ROW,
              let pointer = sqlite3_column_text(selectStmt, 0),
              let data = String(cString: pointer).data(using: .utf8),
              let parts = try? JSONDecoder().decode([ContentPart].self, from: data) else {
            return nil
        }
        return parts
    }

    /// [B28 R10] Replace one fenced code block in the row's persisted text parts.
    /// This keeps an edit made in the fullscreen editor durable across reload.
    func replaceTextPartContainingCode(messageId: String, oldCode: String, newCode: String) -> Bool {
        guard oldCode != newCode else { return false }
        let selectSQL = "SELECT parts_json FROM messages WHERE id = ? LIMIT 1"
        var selectStmt: OpaquePointer?
        var parts: [ContentPart] = []
        guard sqlite3_prepare_v2(db, selectSQL, -1, &selectStmt, nil) == SQLITE_OK else {
            sqlite3_finalize(selectStmt)
            return false
        }
        sqlite3_bind_text(selectStmt, 1, (messageId as NSString).utf8String, -1, nil)
        defer { sqlite3_finalize(selectStmt) }
        if sqlite3_step(selectStmt) == SQLITE_ROW,
           let pointer = sqlite3_column_text(selectStmt, 0),
           let text = String(cString: pointer).data(using: .utf8) {
            parts = (try? JSONDecoder().decode([ContentPart].self, from: text)) ?? []
        } else {
            return false
        }

        var updatedParts = parts
        var changed = false
        for index in parts.indices {
            if case .text(let text) = parts[index],
               let updated = ChatMarkdownSegmenter.replacingCode(in: text, oldCode: oldCode, newCode: newCode),
               updated != text {
                updatedParts[index] = .text(updated)
                changed = true
                break
            }
        }
        guard changed else { return false }
        updateMessageParts(messageId: messageId, parts: updatedParts)
        return true
    }

    /// [B28 R10] Same replacement, scoped to one UI message's raw rows.
    /// A UI bubble can be folded from several `messages` rows (assistant turns
    /// with continuation blocks), and `ChatMessage` only carries the first
    /// row id — so when that row does not hold the fenced block, retry across
    /// the inclusive `sort_order` range the bubble was built from. Scoped by
    /// range on purpose: a whole-DB sweep could rewrite an identical snippet
    /// living in a different message, which is silent user-data corruption.
    /// Returns how many rows were rewritten.
    @discardableResult
    func replaceCodeInSortRange(sessionId: String, range: ClosedRange<Int>,
                                oldCode: String, newCode: String) -> Int {
        guard oldCode != newCode else { return 0 }
        let selectSQL = "SELECT id, parts_json FROM messages "
            + "WHERE session_id = ? AND sort_order >= ? AND sort_order <= ? "
            + "ORDER BY sort_order ASC"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, selectSQL, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return 0
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
        sqlite3_bind_int64(stmt, 2, Int64(range.lowerBound))
        sqlite3_bind_int64(stmt, 3, Int64(range.upperBound))

        var written = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idPtr = sqlite3_column_text(stmt, 0),
                  let partsPtr = sqlite3_column_text(stmt, 1),
                  let data = String(cString: partsPtr).data(using: .utf8) else { continue }
            let rowId = String(cString: idPtr)
            var parts = (try? JSONDecoder().decode([ContentPart].self, from: data)) ?? []
            var changed = false
            for index in parts.indices {
                if case .text(let text) = parts[index],
                   let updated = ChatMarkdownSegmenter.replacingCode(in: text, oldCode: oldCode, newCode: newCode),
                   updated != text {
                    parts[index] = .text(updated)
                    changed = true
                    break
                }
            }
            guard changed else { continue }
            updateMessageParts(messageId: rowId, parts: parts)
            written += 1
        }
        return written
    }

    /// Delete all message rows AFTER the first `keepCount` rows (ordered by
    /// sort_order). Callers pass `agentHistory.count` meaning "keep the first N
    /// rows"; they do NOT pass a sort_order value.
    ///
    /// [T-19-chat-content-lost-34328] This used to treat `keepCount` directly as
    /// the sort_order cutoff (`DELETE WHERE sort_order >= keepCount`). That is
    /// only correct when sort_order is dense and 0-based (0..count-1). After a
    /// prune drops the oldest rows, min(sort_order) > 0 and the live range
    /// shifts right, so `keepCount` (a row COUNT) no longer equals
    /// `max(sort_order)+1`. A real session hit this: keepCount=2048 while
    /// maxSortOrder=2703 → the old `>= 2048` predicate nuked 656 still-live
    /// recent messages (count 2048→1392) — silent user-data loss on resend/edit.
    ///
    /// Fix: resolve the ACTUAL boundary sort_order = the sort_order of the
    /// keepCount-th row (ascending, 1-based), then delete strictly AFTER it.
    /// This is correct regardless of whether sort_order is dense or shifted.
    func deleteMessagesAfter(sessionId: String, keepCount: Int) {
        invalidateSessionListCache()
        // DIAG: snapshot state before delete
        let beforeStats = sessionWriteStats(sessionId: sessionId)
        logger.warning("[EditSync] [DeleteAfter] ENTER sid=\(sessionId.prefix(8)) keepCount=\(keepCount) — before: count=\(beforeStats.count) maxSortOrder=\(beforeStats.maxSortOrder)")

        // keepCount <= 0 → keep nothing: delete every row. Use a boundary of
        // Int64.min so `sort_order > boundary` matches all rows.
        // Otherwise resolve the keepCount-th row's sort_order (OFFSET keepCount-1,
        // ascending). If there are <= keepCount rows, the SELECT returns no row
        // and we delete nothing.
        var boundarySortOrder: Int64? = nil  // nil → no row to delete after; keep all
        var deleteAll = false
        if keepCount <= 0 {
            deleteAll = true
        } else {
            // ORDER BY must match loadMessages / the repair canonical order
            // (sort_order ASC, created_at ASC, id ASC). sort_order CAN have
            // duplicates between repairs (remote-merge races; the prune path
            // even documents itself as "immune to sort_order duplicates"), so a
            // single-key sort could pick a different keepCount-th row than the
            // one the caller counted in agentHistory. Tie-breaking on
            // (created_at, id) keeps the boundary row identical to the caller's
            // view. The DELETE below still filters on `sort_order >`, so if the
            // boundary row shares its sort_order with later rows those rows are
            // NOT deleted — i.e. duplicates make truncation conservative (keep
            // more), never destructive.
            let boundarySql = """
                SELECT sort_order FROM messages
                WHERE session_id = ?
                ORDER BY sort_order ASC, created_at ASC, id ASC
                LIMIT 1 OFFSET ?
                """
            var bStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, boundarySql, -1, &bStmt, nil) == SQLITE_OK {
                sqlite3_bind_text(bStmt, 1, (sessionId as NSString).utf8String, -1, nil)
                sqlite3_bind_int64(bStmt, 2, Int64(keepCount - 1))
                if sqlite3_step(bStmt) == SQLITE_ROW {
                    boundarySortOrder = sqlite3_column_int64(bStmt, 0)
                }
            }
            sqlite3_finalize(bStmt)
            // No keepCount-th row exists (session has <= keepCount rows): nothing
            // is after the kept set, so there is nothing to delete.
            if boundarySortOrder == nil {
                logger.warning("[EditSync] [DeleteAfter] DONE sid=\(sessionId.prefix(8)) keepCount=\(keepCount) — session has \(beforeStats.count) rows (<= keepCount), nothing to delete")
                return
            }
        }

        // Collect the ids of the messages about to be deleted (for the log below) before deleting locally.
        let selectSql = deleteAll
            ? "SELECT id FROM messages WHERE session_id = ?"
            : "SELECT id FROM messages WHERE session_id = ? AND sort_order > ?"
        var selectStmt: OpaquePointer?
        var toDelete: [String] = []
        if sqlite3_prepare_v2(db, selectSql, -1, &selectStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(selectStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            if let boundary = boundarySortOrder {
                sqlite3_bind_int64(selectStmt, 2, boundary)
            }
            while sqlite3_step(selectStmt) == SQLITE_ROW {
                let msgId = String(cString: sqlite3_column_text(selectStmt, 0))
                toDelete.append(msgId)
                logger.warning("[EditSync] deleting Message id=\(msgId.prefix(8))")
            }
        }
        sqlite3_finalize(selectStmt)

        let sql = deleteAll
            ? "DELETE FROM messages WHERE session_id = ?"
            : "DELETE FROM messages WHERE session_id = ? AND sort_order > ?"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            if let boundary = boundarySortOrder {
                sqlite3_bind_int64(stmt, 2, boundary)
            }
            sqlite3_step(stmt)
        }
        let deletedRows = Int(sqlite3_changes(db))
        sqlite3_finalize(stmt)

        let afterStats = sessionWriteStats(sessionId: sessionId)
        let boundaryDesc = deleteAll ? "ALL" : String(boundarySortOrder ?? -1)
        logger.warning("[EditSync] [DeleteAfter] DONE sid=\(sessionId.prefix(8)) keepCount=\(keepCount) boundarySortOrder=\(boundaryDesc) deletedRows=\(deletedRows) toDeleteMarked=\(toDelete.count) — after: count=\(afterStats.count) maxSortOrder=\(afterStats.maxSortOrder)")
        if deletedRows > 0 {
            let idSample = toDelete.prefix(10).map { String($0.prefix(8)) }.joined(separator: ",")
            logger.warning("[EditSync] [DeleteAfter] deleted msg ids (first 10): \(idSample)")
        }
    }

    /// [T-chat-truncate-by-id 10-19] ID-anchored truncation.
    ///
    /// `deleteMessagesAfter(keepCount:)` infers the cut from a ROW COUNT and
    /// assumes `agentHistory`'s persisted entries map 1:1 onto DB rows in the
    /// same order. That assumption breaks in `loadMessages`, which does
    /// `guard let role = MessageRole(rawValue:) else { continue }` — an
    /// unparseable role drops the row from agentHistory while leaving it in the
    /// DB, so the count comes up short and the DELETE cuts too early (silent
    /// user-data loss). Restore merges and sort_order gaps break it the other way.
    ///
    /// Anchor on the message id instead: the caller already holds the dbRowId
    /// of the row it means to cut at, so resolve that row's sort_order once and
    /// delete strictly after it. Ordering matches `loadMessages`
    /// (sort_order, created_at, id), expanded into a plain comparison so it
    /// works on every SQLite build (no row-value dependency).
    ///
    /// `inclusive == false` → keep the anchor row, drop everything after it.
    /// `inclusive == true`  → drop the anchor row too.
    func deleteMessagesAfterId(sessionId: String, anchorId: String, inclusive: Bool = false) {
        invalidateSessionListCache()

        // Resolve the anchor row's ordering tuple.
        var sortOrder: Int64?
        var createdAt: Double = 0
        var anchorResolved = false
        let anchorSql = "SELECT sort_order, created_at FROM messages WHERE session_id = ? AND id = ? LIMIT 1"
        var anchorStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, anchorSql, -1, &anchorStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(anchorStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            sqlite3_bind_text(anchorStmt, 2, (anchorId as NSString).utf8String, -1, nil)
            if sqlite3_step(anchorStmt) == SQLITE_ROW {
                sortOrder = sqlite3_column_int64(anchorStmt, 0)
                createdAt = sqlite3_column_double(anchorStmt, 1)
                anchorResolved = true
            }
        }
        sqlite3_finalize(anchorStmt)
        guard anchorResolved, let anchorSortOrder = sortOrder else {
            // The anchor row is gone (already deleted / never persisted). Do
            // NOT guess — a wrong guess deletes live history. Report and stop;
            // the caller decides whether that is fatal.
            logger.error("[TruncateById] anchor id=\(anchorId.prefix(8)) not found in sid=\(sessionId.prefix(8)) — no rows deleted")
            return
        }

        let op = inclusive ? ">=" : ">"
        let predicate = """
            session_id = ? AND (
                sort_order \(op) ? OR
                (sort_order = ? AND created_at \(op) ?) OR
                (sort_order = ? AND created_at = ? AND id \(op) ?)
            )
            """
        let selectSql = "SELECT id FROM messages WHERE \(predicate)"
        var selectStmt: OpaquePointer?
        var toDelete: [String] = []
        if sqlite3_prepare_v2(db, selectSql, -1, &selectStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(selectStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            sqlite3_bind_int64(selectStmt, 2, anchorSortOrder)
            sqlite3_bind_int64(selectStmt, 3, anchorSortOrder)
            sqlite3_bind_double(selectStmt, 4, createdAt)
            sqlite3_bind_int64(selectStmt, 5, anchorSortOrder)
            sqlite3_bind_double(selectStmt, 6, createdAt)
            sqlite3_bind_text(selectStmt, 7, (anchorId as NSString).utf8String, -1, nil)
            while sqlite3_step(selectStmt) == SQLITE_ROW {
                toDelete.append(String(cString: sqlite3_column_text(selectStmt, 0)))
            }
        }
        sqlite3_finalize(selectStmt)

        guard !toDelete.isEmpty else {
            logger.info("[TruncateById] sid=\(sessionId.prefix(8)) anchor=\(anchorId.prefix(8)) inclusive=\(inclusive) — nothing after the anchor")
            return
        }
        for id in toDelete {
        }

        let deleteSql = "DELETE FROM messages WHERE \(predicate)"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, deleteSql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            sqlite3_bind_int64(stmt, 2, anchorSortOrder)
            sqlite3_bind_int64(stmt, 3, anchorSortOrder)
            sqlite3_bind_double(stmt, 4, createdAt)
            sqlite3_bind_int64(stmt, 5, anchorSortOrder)
            sqlite3_bind_double(stmt, 6, createdAt)
            sqlite3_bind_text(stmt, 7, (anchorId as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        logger.warning("[TruncateById] sid=\(sessionId.prefix(8)) anchor=\(anchorId.prefix(8)) inclusive=\(inclusive) deleted=\(Int(sqlite3_changes(db))) marked=\(toDelete.count)")
    }

    // MARK: - Single-row / range deletion

    /// Delete exactly the DB rows backing one UI message.
    ///
    /// A UI assistant bubble can be backed by SEVERAL raw rows: the agent loop
    /// appends a continuation row each iteration (text, then tool_use, then
    /// tool_result carriers), and `loadMessages` merges them back into one
    /// bubble via `sourceSortOrder ... lastSourceSortOrder`. Deleting only the
    /// first row would leave the tool_use/tool_result carriers orphaned — a
    /// hard 400 from every provider on the next turn.
    ///
    /// So the unit of deletion is the sort_order RANGE the bubble covers, not a
    /// single id. Callers pass the range captured from the UI message before it
    /// was removed from the array.
    ///
    /// Returns the number of rows actually deleted.
    @discardableResult
    func deleteMessagesInSortRange(sessionId: String, fromSortOrder: Int, throughSortOrder: Int) -> Int {
        invalidateSessionListCache()
        guard throughSortOrder >= fromSortOrder else {
            logger.error("[DeleteRange] invalid range \(fromSortOrder)...\(throughSortOrder) sid=\(sessionId.prefix(8)) — nothing deleted")
            return 0
        }

        // Collect the ids first so every removal gets a cloud tombstone. Without
        // this the rows come back on the next sync pull.
        var toDelete: [String] = []
        let selectSql = "SELECT id FROM messages WHERE session_id = ? AND sort_order >= ? AND sort_order <= ?"
        var selectStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, selectSql, -1, &selectStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(selectStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            sqlite3_bind_int64(selectStmt, 2, Int64(fromSortOrder))
            sqlite3_bind_int64(selectStmt, 3, Int64(throughSortOrder))
            while sqlite3_step(selectStmt) == SQLITE_ROW {
                toDelete.append(String(cString: sqlite3_column_text(selectStmt, 0)))
            }
        }
        sqlite3_finalize(selectStmt)
        guard !toDelete.isEmpty else {
            logger.info("[DeleteRange] sid=\(sessionId.prefix(8)) range=\(fromSortOrder)...\(throughSortOrder) — no rows")
            return 0
        }
        for id in toDelete {
        }

        let sql = "DELETE FROM messages WHERE session_id = ? AND sort_order >= ? AND sort_order <= ?"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            sqlite3_bind_int64(stmt, 2, Int64(fromSortOrder))
            sqlite3_bind_int64(stmt, 3, Int64(throughSortOrder))
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        let deleted = Int(sqlite3_changes(db))
        logger.warning("[DeleteRange] sid=\(sessionId.prefix(8)) range=\(fromSortOrder)...\(throughSortOrder) ids=\(toDelete.count) deleted=\(deleted)")
        return deleted
    }

    // MARK: - Media File Management

    /// Save media data to disk, return a MediaRef.
    /// Files are saved to `Library/MinisChat/minis/<sessionId>/<subdir>/<fileId>.<ext>`.
    ///
    /// [batch2 / W3A-01] Throws when the write fails. The old version logged
    /// the error and still returned a ref, so chat showed broken images
    /// for files that exist nowhere.
    func saveMedia(
        data: Data, mimeType: String, sessionId: String,
        originalFileName: String? = nil, subdir: String = "attachments",
        linuxPath: String? = nil
    ) throws -> MediaRef {
        let fileId = UUID().uuidString
        let ext = Self.fileExtension(for: mimeType)

        let relativePath = "\(sessionId)/\(subdir)/\(fileId).\(ext)"
        let fileURL = minisBaseURL.appendingPathComponent(relativePath)

        let dirURL = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            try data.write(to: fileURL)
        } catch {
            logger.error("[Media] saveMedia FAILED session=\(sessionId.prefix(8)) mime=\(mimeType) bytes=\(data.count) err=\(error)")
            throw error
        }

        let ref = MediaRef(
            id: fileId,
            relativePath: relativePath,
            mimeType: mimeType,
            originalFileName: originalFileName,
            linuxPath: linuxPath
        )

        return ref
    }

    /// Resolve the on-disk URL for a MediaRef.
    func mediaFileURL(for ref: MediaRef) -> URL {
        minisBaseURL.appendingPathComponent(ref.relativePath)
    }

    // MARK: - [B28 R21] 登记已有文件（不复制字节）

    /// 文件已经在 minis 目录里了（工具产物、用户原件），只需要一张"引用"，
    /// 不要再写一份字节。这是这次统一的根：一份实体 + 一条引用。
    ///
    /// - 相对路径必须落在 `minisBaseURL` 之内，否则抛错（外部文件请先 copy 进来）。
    /// - 同一个文件反复登记，返回的 ref 是同一个（id 由相对路径派生，稳定），
    ///   所以 UI 不会因为"又登记了一次"而重新加载图片。
    func registerExistingMedia(
        at fileURL: URL, mimeType: String, sessionId: String,
        originalFileName: String? = nil, linuxPath: String? = nil
    ) throws -> MediaRef {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            throw NSError(domain: "ChatStore.Media", code: 404,
                          userInfo: [NSLocalizedDescriptionKey: "media file not found: \(fileURL.path)"])
        }

        let base = minisBaseURL.standardizedFileURL.path
        let full = fileURL.standardizedFileURL.path
        guard full.hasPrefix(base + "/") else {
            throw NSError(domain: "ChatStore.Media", code: 400,
                          userInfo: [NSLocalizedDescriptionKey: "media file is outside the session store: \(full)"])
        }
        let relativePath = String(full.dropFirst(base.count + 1))

        // id 由相对路径派生：同一文件 = 同一 id，重复登记不会让 UI 以为换了图。
        let fileId = Self.stableMediaId(for: relativePath)

        let ref = MediaRef(
            id: fileId,
            relativePath: relativePath,
            mimeType: mimeType,
            originalFileName: originalFileName ?? fileURL.lastPathComponent,
            linuxPath: linuxPath
        )

        // iCloud：新设备要能按这条 ref 把文件拉下来。历史上漏过这一步，
        // 结果 ref 有了、文件没同步，图是空白。
        if let range = relativePath.range(of: "/") {
            let subdirAndFile = String(relativePath[range.upperBound...])
        }

        return ref
    }

    /// 相对路径 → 稳定 id。FNV-1a 32 位，够用且不引依赖。
    static func stableMediaId(for relativePath: String) -> String {
        var hash: UInt32 = 2166136261
        for byte in relativePath.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16777619
        }
        return String(hash, radix: 16)
    }

    /// `/var/minis/attachments/uploads/x.jpg` → `<sid>/attachments/uploads/x.jpg`。
    /// iSH 里看到的 /var/minis 就是这个 session 目录的挂载，所以两者一一对应。
    func mediaURL(forLinuxPath linuxPath: String, sessionId: String) -> URL? {
        let prefix = "/var/minis/"
        guard linuxPath.hasPrefix(prefix) else { return nil }
        let tail = String(linuxPath.dropFirst(prefix.count))
        guard !tail.isEmpty, !tail.contains("..") else { return nil }
        return minisBaseURL.appendingPathComponent("\(sessionId)/\(tail)")
    }

    /// 从文件扩展名推 MIME。登记已有文件时用，比沿用调用方的 mime 更准
    /// （用户发的可能是 PNG，模型版却是 JPEG，两者不能混为一谈）。
    static func mimeType(forFileExtension ext: String) -> String {
        switch ext.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "heic": return "image/heic"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "tiff", "tif": return "image/tiff"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "m4a": return "audio/m4a"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "pdf": return "application/pdf"
        default: return "application/octet-stream"
        }
    }

    /// 这个文件是不是已经在这个 session 的目录里了（工具产物就地登记用）。
    func isInsideSessionStore(_ fileURL: URL) -> Bool {
        let base = minisBaseURL.standardizedFileURL.path
        let full = fileURL.standardizedFileURL.path
        return full.hasPrefix(base + "/")
    }

    /// Load media data from a MediaRef.
    func loadMediaData(_ ref: MediaRef) -> Data? {
        let url = mediaFileURL(for: ref)
        return try? Data(contentsOf: url)
    }

    /// [B28 R21] 清掉没人引用的临时媒体。
    ///
    /// 只碰 `browser/` 和 `images/` 两个子目录——用户上传的原件（attachments/）
    /// 永不自动删，那是她的东西。判据是双保险：
    ///   1. 没有任何一条消息的 parts_json 提到这个文件名；
    ///   2. 文件本身超过 keepDays 天没动过。
    /// 两个条件同时满足才删，宁可留一点垃圾，也不删正在用的图。
    @discardableResult
    func pruneUnreferencedMedia(sessionId: String, keepDays: Int = 7) -> (deleted: Int, bytes: Int) {
        let fm = FileManager.default
        let sessionDir = minisBaseURL.appendingPathComponent(sessionId)

        // 1. 收齐所有消息正文里出现过的文件名
        var referenced = Set<String>()
        let sql = "SELECT parts_json FROM messages WHERE session_id = ?"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) {
                    let json = String(cString: c)
                    for name in Self.fileNamesMentioned(inJSON: json) {
                        referenced.insert(name)
                    }
                }
            }
        }
        sqlite3_finalize(stmt)

        // 2. 扫两个临时目录
        let cutoff = Date().addingTimeInterval(-Double(keepDays) * 86_400)
        var deleted = 0
        var bytes = 0
        // attachments/ 只清"直接躺着的旧 UUID 文件"（历史遗留的压缩版），
        // uploads/ 是原件目录，整目录跳过。
        for subdir in ["browser", "images", "attachments"] {
            let dir = sessionDir.appendingPathComponent(subdir)
            guard let entries = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey]
            ) else { continue }
            for url in entries {
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { continue }
                guard !referenced.contains(url.lastPathComponent) else { continue }
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let modified = values?.contentModificationDate ?? .distantPast
                // 附件目录给更长的宽限期：宁可多留几天，也不删刚发的图。
                let grace = subdir == "attachments" ? Double(keepDays * 4) : Double(keepDays)
                let limit = Date().addingTimeInterval(-grace * 86_400)
                guard modified < limit else { continue }
                let size = values?.fileSize ?? 0
                if (try? fm.removeItem(at: url)) != nil {
                    deleted += 1
                    bytes += size
                }
            }
        }
        if deleted > 0 {
            logger.info("[Media] pruned \(deleted) unreferenced files (\(bytes) bytes) session=\(sessionId.prefix(8))")
        }
        return (deleted, bytes)
    }

    /// 每个会话每天最多清一次，别每次开会话都扫目录。
    func pruneIfDue(sessionId: String) {
        let key = "media.prune.last.\(sessionId)"
        let now = Date().timeIntervalSince1970
        guard now - UserDefaults.standard.double(forKey: key) > 86_400 else { return }
        UserDefaults.standard.set(now, forKey: key)
        pruneUnreferencedMedia(sessionId: sessionId)
    }

    /// 从 parts_json 里挑出所有像文件名的片段（"xxx/yyy.jpg" 的 yyy 部分）。
    /// 不做完整 JSON 解析：这里只要"保守地多收"，收多了只是不删，安全。
    static func fileNamesMentioned(inJSON json: String) -> [String] {
        var names: [String] = []
        let separators = CharacterSet(charactersIn: "/\"\\, ")
        for token in json.components(separatedBy: separators) {
            guard let dot = token.lastIndex(of: ".") else { continue }
            let ext = token[token.index(after: dot)...].lowercased()
            guard ["jpg", "jpeg", "png", "heic", "gif", "webp", "tiff", "mp4", "mov", "pdf"].contains(ext) else { continue }
            let name = String(token)
            if name.count > 4, !name.hasPrefix("{"), !name.hasPrefix("[") {
                names.append(name)
            }
        }
        return names
    }

    /// Delete all media for a session.
    func deleteSessionMedia(_ sessionId: String) {
        let fm = FileManager.default

        for subdir in ["browser", "attachments", "images"] {
            let dirURL = minisBaseURL.appendingPathComponent("\(sessionId)/\(subdir)")
            if fm.fileExists(atPath: dirURL.path) {
                try? fm.removeItem(at: dirURL)
            }
        }
    }

    // MARK: - Media duplication (session copy)

    /// [AUD2-04] Physically copy `sourceSessionId`'s media tree (browser /
    /// attachments / images) into `destinationSessionId`'s, returning how many
    /// files were copied.
    ///
    /// Copying the rows alone is not enough: `MediaRef.relativePath` is
    /// `"<sessionId>/<subdir>/<fileId>.<ext>"` and resolves through
    /// `minisBaseURL` with the originating session id baked in (see
    /// `saveMedia`). Messages duplicated with their ORIGINAL refs kept rendering
    /// only as long as the original session's directory lived — deleting it
    /// (locally, or an iCloud delete on another device) blanked every image in
    /// the copy. The caller repoints the copied messages at this new directory
    /// with `rewritingSessionMediaPaths(in:from:to:)`.
    @discardableResult
    func duplicateSessionMedia(from sourceSessionId: String, to destinationSessionId: String) -> Int {
        let fm = FileManager.default
        var copied = 0
        // Same subdir set deleteSessionMedia(_:) tears down.
        for subdir in ["browser", "attachments", "images"] {
            let srcDir = minisBaseURL.appendingPathComponent("\(sourceSessionId)/\(subdir)", isDirectory: true)
            guard fm.fileExists(atPath: srcDir.path) else { continue }
            let dstDir = minisBaseURL.appendingPathComponent("\(destinationSessionId)/\(subdir)", isDirectory: true)
            do {
                try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
                for name in try fm.contentsOfDirectory(atPath: srcDir.path) {
                    let src = srcDir.appendingPathComponent(name)
                    let dst = dstDir.appendingPathComponent(name)
                    try? fm.removeItem(at: dst)
                    try fm.copyItem(at: src, to: dst)
                    // The dirty record saveMedia would have written, so the
                    // copy's files reach iCloud like any other session's media.
                    copied += 1
                }
            } catch {
                logger.error("[Duplicate] media copy failed \(sourceSessionId.prefix(8))→\(destinationSessionId.prefix(8)) subdir=\(subdir): \(error)")
            }
        }
        if copied > 0 {
            logger.info("[Duplicate] copied \(copied) media file(s) \(sourceSessionId.prefix(8))→\(destinationSessionId.prefix(8))")
        }
        return copied
    }

    /// [AUD2-04] Repoint every MediaRef in `parts` that lives under
    /// `sourceSessionId` at `destinationSessionId` instead. Pure: file ids and
    /// everything else are preserved, only the leading session folder changes,
    /// mirroring the `saveMedia` path scheme. Refs that do not start with the
    /// source folder (legacy absolute paths) are returned untouched.
    static func rewritingSessionMediaPaths(in parts: [ContentPart],
                                           from sourceSessionId: String,
                                           to destinationSessionId: String) -> [ContentPart] {
        func rewrite(_ ref: MediaRef?) -> MediaRef? {
            guard let ref else { return nil }
            let prefix = sourceSessionId + "/"
            guard ref.relativePath.hasPrefix(prefix) else { return ref }
            return MediaRef(
                id: ref.id,
                relativePath: destinationSessionId + "/" + String(ref.relativePath.dropFirst(prefix.count)),
                mimeType: ref.mimeType,
                originalFileName: ref.originalFileName,
                linuxPath: ref.linuxPath
            )
        }
        func rewriteSnapshot(_ snap: ToolSnapshot?) -> ToolSnapshot? {
            guard let snap else { return nil }
            return ToolSnapshot(type: snap.type, text: snap.text,
                                mediaRef: rewrite(snap.mediaRef), duration: snap.duration)
        }
        return parts.map { part in
            switch part {
            case .text(_), .toolUse(_):
                return part
            case .mediaRef(let ref):
                guard let newRef = rewrite(ref) else { return part }
                return .mediaRef(newRef)
            case .toolResult(let tr):
                return .toolResult(ToolResult(
                    toolUseId: tr.toolUseId,
                    output: tr.output,
                    success: tr.success,
                    mediaRef: rewrite(tr.mediaRef),
                    snapshot: rewriteSnapshot(tr.snapshot),
                    pageURL: tr.pageURL,
                    status: tr.status
                ))
            }
        }
    }

    /// Returns a closure that resolves a MediaRef to a file URL.
    func mediaFileURLResolver() -> (MediaRef) -> URL {
        let minis = minisBaseURL
        return { ref in
            minis.appendingPathComponent(ref.relativePath)
        }
    }

    // MARK: - Compact Markers

    /// Insert a compact marker after a successful compaction.
    func insertCompactMarker(_ marker: CompactMarker) {
        let sql = """
            INSERT INTO compact_markers (id, session_id, summary, first_kept_sort_order, compacted_count, created_at, ui_boundary_sort_order, boundary_message_id, first_kept_message_id, last_compacted_message_id, version)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (marker.id as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (marker.sessionId as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 3, (marker.summary as NSString).utf8String, -1, nil)
            sqlite3_bind_int64(stmt, 4, Int64(marker.firstKeptSortOrder))
            sqlite3_bind_int64(stmt, 5, Int64(marker.compactedCount))
            sqlite3_bind_double(stmt, 6, marker.createdAt.timeIntervalSince1970)
            if let uiBoundary = marker.uiBoundarySortOrder {
                sqlite3_bind_int64(stmt, 7, Int64(uiBoundary))
            } else {
                sqlite3_bind_null(stmt, 7)
            }
            if let bmId = marker.boundaryMessageId {
                sqlite3_bind_text(stmt, 8, (bmId as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 8)
            }
            if let fkmId = marker.firstKeptMessageId {
                sqlite3_bind_text(stmt, 9, (fkmId as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 9)
            }
            if let lcmId = marker.lastCompactedMessageId {
                sqlite3_bind_text(stmt, 10, (lcmId as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(stmt, 10)
            }
            sqlite3_bind_int64(stmt, 11, Int64(marker.version))
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    /// Rewrite an existing compact marker in place (same id). Used by Phase 2.5
    /// self-heal when the original `lastCompactedMessageId` no longer resolves
    /// in the current rawMessages — we recompute the anchor by createdAt,
    /// upgrade the marker to v2, and persist so subsequent loads / agent sends
    /// find the corrected id directly.
    ///
    /// Implementation: DELETE + INSERT in
    /// the same code path so all columns (including legacy migrations) flow
    /// through one INSERT.
    func updateCompactMarker(_ marker: CompactMarker) {
        let delSql = "DELETE FROM compact_markers WHERE id = ?"
        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, delSql, -1, &delStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(delStmt, 1, (marker.id as NSString).utf8String, -1, nil)
            sqlite3_step(delStmt)
        }
        sqlite3_finalize(delStmt)
        insertCompactMarker(marker)
    }



    /// Extra session fields (memory_enabled, model_binding).
    func getSessionExtras(_ sessionId: String) -> (memoryEnabled: Bool, modelBinding: String?) {
        let sql = "SELECT memory_enabled, model_binding FROM sessions WHERE id = ?"
        var stmt: OpaquePointer?
        var memoryEnabled = true
        var modelBinding: String?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            if sqlite3_step(stmt) == SQLITE_ROW {
                memoryEnabled = sqlite3_column_int(stmt, 0) != 0
                modelBinding = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            }
        }
        sqlite3_finalize(stmt)
        return (memoryEnabled, modelBinding)
    }

    /// Return the most recent compact marker for a session, or nil if none.
    func latestCompactMarker(sessionId: String) -> CompactMarker? {
        let sql = """
            SELECT id, session_id, summary, first_kept_sort_order, compacted_count, created_at, ui_boundary_sort_order, boundary_message_id, first_kept_message_id, last_compacted_message_id, version
            FROM compact_markers WHERE session_id = ? ORDER BY created_at DESC LIMIT 1
        """
        var stmt: OpaquePointer?
        var marker: CompactMarker?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            if sqlite3_step(stmt) == SQLITE_ROW {
                marker = readCompactMarker(from: stmt)
            }
        }
        sqlite3_finalize(stmt)
        return marker
    }


    /// [T-error-persist-ios] Persist (or clear) the device-local error string on a
    /// single message. Lightweight UPDATE so the agent loop can write the error the
    /// instant it's set on the in-memory ChatMessage, without re-serializing the whole
    /// message. Pass nil to clear (e.g. a successful retry). Returns true if a row was
    /// updated. error_info is device-local and never leaves the device.
    @discardableResult
    func updateMessageErrorInfo(messageId: String, errorInfo: String?) -> Bool {
        // [batch3 / W1A-17] Role guard: error_info belongs to assistant rows
        // only, so a stale/wrong id now updates nothing (and reports false)
        // instead of painting a ghost banner on an unrelated row.
        let sql = "UPDATE messages SET error_info = ? WHERE id = ? AND role = 'assistant'"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        // Normalize empty/whitespace → NULL so a stray "" never persists (the UI
        // gates the error banner on `error != nil`, not emptiness, so an empty
        // string would render a blank banner). [T-error-persist-ios]
        let normalized = errorInfo?.trimmingCharacters(in: .whitespacesAndNewlines)
        bindOptionalText(stmt, index: 1, value: (normalized?.isEmpty == false) ? normalized : nil)
        sqlite3_bind_text(stmt, 2, (messageId as NSString).utf8String, -1, nil)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        return sqlite3_changes(db) > 0
    }

    /// [T-ios-stale-error-banner] 把一个会话里所有落盘的 error_info 一次清掉。
    /// 单行清法只够应付「最后一条」，更早的 carrier 行会带着旧错误留在库里，
    /// 下次加载又把红条变回来。这里只动 assistant 行，和 updateMessageErrorInfo 同口径。
    @discardableResult
    func clearAllErrorInfo(sessionId: String) -> Bool {
        let sql = "UPDATE messages SET error_info = NULL WHERE session_id = ? AND role = 'assistant' AND error_info IS NOT NULL"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        return true
    }

    /// Look up the parent sessionId for a message id, or nil if not found.
    /// Read-only — used by debug RPCs that re-mark individual messages dirty.
    func messageSessionId(id: String) -> String? {
        let sql = "SELECT session_id FROM messages WHERE id = ? LIMIT 1"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let cstr = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: cstr)
    }

    /// Return all compact markers for a session, ordered by created_at ascending.
    /// Read-only — used by debug RPCs to inspect sync state.


    /// All currently-tombstoned session ids (the backup exporter skips these).
    func tombstonedSessionIds() -> [String] {
        let sql = "SELECT id FROM sessions WHERE remote_tombstoned_at IS NOT NULL"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        var ids: [String] = []
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return ids }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cstr = sqlite3_column_text(stmt, 0) {
                ids.append(String(cString: cstr))
            }
        }
        return ids
    }


    /// Returns every locally-stored session id (for §3.6.0 scenario E
    /// fullFetch reconciliation).
    func allSessionIds() -> [String] {
        let sql = "SELECT id FROM sessions"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        var ids: [String] = []
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return ids }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cstr = sqlite3_column_text(stmt, 0) {
                ids.append(String(cString: cstr))
            }
        }
        return ids
    }

    func compactMarkers(sessionId: String) -> [CompactMarker] {
        let sql = """
            SELECT id, session_id, summary, first_kept_sort_order, compacted_count, created_at, ui_boundary_sort_order, boundary_message_id, first_kept_message_id, last_compacted_message_id, version
            FROM compact_markers WHERE session_id = ? ORDER BY created_at ASC
        """
        var stmt: OpaquePointer?
        var markers: [CompactMarker] = []
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            while sqlite3_step(stmt) == SQLITE_ROW {
                markers.append(readCompactMarker(from: stmt))
            }
        }
        sqlite3_finalize(stmt)
        return markers
    }

    /// Return the second-most-recent compact marker (the one before the latest).
    func previousCompactMarker(sessionId: String) -> CompactMarker? {
        let sql = """
            SELECT id, session_id, summary, first_kept_sort_order, compacted_count, created_at, ui_boundary_sort_order, boundary_message_id, first_kept_message_id, last_compacted_message_id, version
            FROM compact_markers WHERE session_id = ? ORDER BY created_at DESC LIMIT 1 OFFSET 1
        """
        var stmt: OpaquePointer?
        var marker: CompactMarker?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            if sqlite3_step(stmt) == SQLITE_ROW {
                marker = readCompactMarker(from: stmt)
            }
        }
        sqlite3_finalize(stmt)
        return marker
    }

    /// Delete a single compact marker by id (for revert-compact). Returns
    /// true if a row was actually deleted.
    @discardableResult
    func deleteCompactMarker(id: String) -> Bool {
        return deleteLocalCompactMarker(id: id)
    }

    /// Local-only marker deletion — does NOT enqueue a cloud tombstone. Used
    /// by the sync hydrator when a remote device's revert tombstone arrives;
    /// re-marking it dirty here would bounce the deletion back to the cloud.
    @discardableResult
    func deleteLocalCompactMarker(id: String) -> Bool {
        let sql = "DELETE FROM compact_markers WHERE id = ?"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        let removed = sqlite3_changes(db) > 0
        if removed {
            storeLogger.info("[ChatStore] deleteLocalCompactMarker: removed '\(id.prefix(8))' from local compact_markers")
        }
        return removed
    }

    /// Delete all compact markers for a session.
    /// [S10] Same contract as deleteMessages: returns true only when the
    /// DELETE step actually ran. A row count would be the wrong signal —
    /// a session with no markers deletes zero rows and that is success.
    @discardableResult
    func deleteCompactMarkers(sessionId: String) -> Bool {
        // Mark every marker dirty for cloud deletion BEFORE the DELETE so iCloud
        // doesn't repopulate them. Mirrors the messages-side fix in
        // deleteMessages — required for Clear Chat to actually clear.
        let selSql = "SELECT id FROM compact_markers WHERE session_id = ?"
        var selStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, selSql, -1, &selStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(selStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            while sqlite3_step(selStmt) == SQLITE_ROW {
                let cmId = String(cString: sqlite3_column_text(selStmt, 0))
            }
        }
        sqlite3_finalize(selStmt)

        let sql = "DELETE FROM compact_markers WHERE session_id = ?"
        var stmt: OpaquePointer?
        var deleted = false
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            let rc = sqlite3_step(stmt)
            deleted = (rc == SQLITE_DONE)
            if !deleted {
                logger.error("[S10] deleteCompactMarkers step failed sid=\(sessionId.prefix(8)) rc=\(rc): \(String(cString: sqlite3_errmsg(db)))")
            }
        } else {
            logger.error("[S10] deleteCompactMarkers prepare failed sid=\(sessionId.prefix(8)): \(String(cString: sqlite3_errmsg(db)))")
        }
        sqlite3_finalize(stmt)
        return deleted
    }

    // MARK: - WebApp Shortcuts

    /// All shortcuts, newest first. Inlined here (rather than in a sibling
    /// file) so it can read the actor-private `db` and `bindOptionalText`
    /// helpers without widening their visibility.
    func listWebAppShortcuts() -> [WebAppShortcut] {
        let sql = """
            SELECT id, html_path, path_scope, scope_context, title,
                   icon_ref, icon_cache_path, created_at, source_session_id
              FROM webapp_shortcuts
             ORDER BY created_at DESC
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        var out: [WebAppShortcut] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let row = decodeWebAppShortcutRow(stmt) {
                out.append(row)
            }
        }
        return out
    }

    /// Lookup by id. Returns nil if the row was removed (manually deleted
    /// in-app or pruned because the source session no longer exists).
    func webAppShortcut(id: String) -> WebAppShortcut? {
        let sql = """
            SELECT id, html_path, path_scope, scope_context, title,
                   icon_ref, icon_cache_path, created_at, source_session_id
              FROM webapp_shortcuts
             WHERE id = ?
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeWebAppShortcutRow(stmt)
    }

    /// Insert or replace by id. Last-write-wins semantics — the home-screen
    /// tile only references id so this is the safe operation. Old icon
    /// bitmaps at a previous `iconCachePath` should be cleaned up by the
    /// caller before invoking this; the row simply records the new pointer.
    func saveWebAppShortcut(_ shortcut: WebAppShortcut) {
        let sql = """
            INSERT OR REPLACE INTO webapp_shortcuts
                (id, html_path, path_scope, scope_context, title,
                 icon_ref, icon_cache_path, created_at, source_session_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            logger.error("saveWebAppShortcut prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            return
        }
        sqlite3_bind_text(stmt, 1, (shortcut.id as NSString).utf8String, -1, nil)
        sqlite3_bind_text(stmt, 2, (shortcut.htmlPath as NSString).utf8String, -1, nil)
        sqlite3_bind_text(stmt, 3, (shortcut.pathScope.rawValue as NSString).utf8String, -1, nil)
        bindOptionalText(stmt, index: 4, value: shortcut.scopeContext)
        sqlite3_bind_text(stmt, 5, (shortcut.title as NSString).utf8String, -1, nil)
        sqlite3_bind_text(stmt, 6, (shortcut.iconRef.encoded as NSString).utf8String, -1, nil)
        bindOptionalText(stmt, index: 7, value: shortcut.iconCachePath)
        sqlite3_bind_double(stmt, 8, shortcut.createdAt.timeIntervalSince1970)
        bindOptionalText(stmt, index: 9, value: shortcut.sourceSessionId)
        if sqlite3_step(stmt) != SQLITE_DONE {
            logger.error("saveWebAppShortcut step failed: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    /// Delete by id. Caller is responsible for removing any cached icon
    /// bitmap from `Library/WebAppIconCache/`.
    func deleteWebAppShortcut(id: String) {
        let sql = "DELETE FROM webapp_shortcuts WHERE id = ?"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil)
        _ = sqlite3_step(stmt)
    }

    private func decodeWebAppShortcutRow(_ stmt: OpaquePointer?) -> WebAppShortcut? {
        guard let stmt else { return nil }
        guard let cId = sqlite3_column_text(stmt, 0),
              let cHtml = sqlite3_column_text(stmt, 1),
              let cScope = sqlite3_column_text(stmt, 2),
              let cTitle = sqlite3_column_text(stmt, 4),
              let cIcon = sqlite3_column_text(stmt, 5)
        else { return nil }
        let scopeStr = String(cString: cScope)
        guard let scope = WebAppPathScope(rawValue: scopeStr) else {
            logger.warning("decodeWebAppShortcutRow: unknown scope=\(scopeStr) — dropping")
            return nil
        }
        let scopeCtx = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
        let iconCache = sqlite3_column_text(stmt, 6).map { String(cString: $0) }
        let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))
        let srcSession = sqlite3_column_text(stmt, 8).map { String(cString: $0) }
        return WebAppShortcut(
            id: String(cString: cId),
            htmlPath: String(cString: cHtml),
            pathScope: scope,
            scopeContext: scopeCtx,
            title: String(cString: cTitle),
            iconRef: WebAppIconRef(encoded: String(cString: cIcon)),
            iconCachePath: iconCache,
            createdAt: createdAt,
            sourceSessionId: srcSession
        )
    }

    /// Maximum messages per session. Oldest messages beyond this limit are
    /// deleted after each appendMessages call.
    private static let pruneThreshold = 2048

    /// Delete the oldest messages when a session exceeds `pruneThreshold`.
    ///
    /// Safety rules:
    /// - Only runs when message count strictly exceeds the threshold.
    /// - Uses `DELETE ... WHERE id IN (SELECT id ... LIMIT N)` to delete an
    ///   exact number of rows, immune to duplicate sort_order values.
    /// - Never deletes more than `totalCount - pruneThreshold` rows.
    /// - Verifies the count-to-delete is positive and less than totalCount
    ///   (always keeps at least `pruneThreshold` messages).
    /// - Marks every pruned row dirty (op=delete) before deleting, like
    ///   `deleteMessages` — otherwise the deletion never syncs and iCloud
    ///   re-hydrates the rows on the next pull.
    func pruneOldMessages(sessionId: String) {
        // 1. Count total messages
        var countStmt: OpaquePointer?
        let countSql = "SELECT COUNT(*) FROM messages WHERE session_id = ?"
        guard sqlite3_prepare_v2(db, countSql, -1, &countStmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(countStmt, 1, (sessionId as NSString).utf8String, -1, nil)
        guard sqlite3_step(countStmt) == SQLITE_ROW else {
            sqlite3_finalize(countStmt)
            return
        }
        let totalCount = Int(sqlite3_column_int64(countStmt, 0))
        sqlite3_finalize(countStmt)

        // Phase A: DO NOT call deleteOldCompactMarkers here. Compact markers are
        // append-only archive and must survive appendMessages. Old markers are only
        // removed when the session itself is deleted (deleteSession path).

        guard totalCount > Self.pruneThreshold else { return }

        let deleteCount = totalCount - Self.pruneThreshold

        // 2. Safety: deleteCount must be positive and must keep at least pruneThreshold rows
        guard deleteCount > 0 && deleteCount < totalCount else {
            logger.warning("[Prune] Unexpected deleteCount=\(deleteCount) total=\(totalCount) — skipping")
            return
        }

        // 2.5 Mark the rows about to be pruned dirty for cloud deletion BEFORE
        // the DELETE (mirrors deleteMessages). Uses the exact same selection
        // as the DELETE below — id ASC is the final tiebreaker, so the id set
        // is deterministic and identical.
        let markSql = """
            SELECT id FROM messages WHERE session_id = ?
            ORDER BY sort_order ASC, created_at ASC, id ASC
            LIMIT ?
        """
        var markStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, markSql, -1, &markStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(markStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            sqlite3_bind_int64(markStmt, 2, Int64(deleteCount))
            while sqlite3_step(markStmt) == SQLITE_ROW {
                let msgId = String(cString: sqlite3_column_text(markStmt, 0))
            }
        }
        sqlite3_finalize(markStmt)

        // 3. Delete exactly deleteCount oldest rows by id (immune to sort_order duplicates)
        let delSql = """
            DELETE FROM messages WHERE id IN (
                SELECT id FROM messages WHERE session_id = ?
                ORDER BY sort_order ASC, created_at ASC, id ASC
                LIMIT ?
            )
        """
        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, delSql, -1, &delStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(delStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            sqlite3_bind_int64(delStmt, 2, Int64(deleteCount))
            sqlite3_step(delStmt)
        }
        sqlite3_finalize(delStmt)

        let deleted = Int(sqlite3_changes(db))
        logger.info("[Prune] session \(sessionId.prefix(8)): deleted \(deleted) oldest messages (was \(totalCount), threshold \(Self.pruneThreshold))")
    }

    /// Delete all compact markers except the latest one.
    private func deleteOldCompactMarkers(sessionId: String) {
        let sql = """
            DELETE FROM compact_markers WHERE session_id = ? AND id != (
                SELECT id FROM compact_markers WHERE session_id = ? ORDER BY created_at DESC LIMIT 1
            )
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (sessionId as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    // MARK: - Session Repair (Phase A)

    /// Return value for session repair operations.
    struct RepairReport {
        var sortOrderFixed: Int = 0
        var markersUpgraded: Int = 0
        var hadAnomaly: Bool { sortOrderFixed > 0 || markersUpgraded > 0 }
    }

    /// Cheap anomaly check: returns true if the session has duplicate sort_orders
    /// OR any compact marker lacks `first_kept_message_id`. Used to skip expensive
    /// repair when the session is already healthy.
    private func sessionNeedsRepair(sessionId: String) -> Bool {
        // 1. sortOrder duplicates
        let dupSql = "SELECT COUNT(*), COUNT(DISTINCT sort_order) FROM messages WHERE session_id = ?"
        var dupStmt: OpaquePointer?
        var hasDup = false
        if sqlite3_prepare_v2(db, dupSql, -1, &dupStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(dupStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            if sqlite3_step(dupStmt) == SQLITE_ROW {
                let total = sqlite3_column_int64(dupStmt, 0)
                let unique = sqlite3_column_int64(dupStmt, 1)
                if total != unique { hasDup = true }
            }
        }
        sqlite3_finalize(dupStmt)
        if hasDup { return true }

        // 2. any marker without first_kept_message_id AND without last_compacted_message_id.
        // compactAll markers intentionally have first_kept_message_id = NULL (and a non-null
        // last_compacted_message_id) — they must NOT be treated as legacy/needing repair, or
        // step 3 below would overwrite them with a bogus message id from past-the-end sortOrder.
        let markerSql = "SELECT 1 FROM compact_markers WHERE session_id = ? AND first_kept_message_id IS NULL AND last_compacted_message_id IS NULL LIMIT 1"
        var mStmt: OpaquePointer?
        var hasLegacyMarker = false
        if sqlite3_prepare_v2(db, markerSql, -1, &mStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(mStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            hasLegacyMarker = sqlite3_step(mStmt) == SQLITE_ROW
        }
        sqlite3_finalize(mStmt)
        if hasLegacyMarker { return true }

        // 3. rank inversion: dense 0..n-1 expected by canonical (created_at, id) order.
        // Catches the case where a remote merge inserted with a hint integer that
        // didn't match local rank (legacy data from pre-fix builds), or where any
        // other pathway left holes/out-of-order rows.
        let invSql = """
            SELECT 1 FROM (
              SELECT sort_order,
                     ROW_NUMBER() OVER (ORDER BY created_at ASC, id ASC) - 1 AS expected
              FROM messages WHERE session_id = ?
            ) WHERE sort_order != expected LIMIT 1
        """
        var invStmt: OpaquePointer?
        var hasInversion = false
        if sqlite3_prepare_v2(db, invSql, -1, &invStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(invStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            hasInversion = sqlite3_step(invStmt) == SQLITE_ROW
        }
        sqlite3_finalize(invStmt)
        return hasInversion
    }

    /// Perform a session repair: rewrite sort_orders to a stable dense sequence and
    /// upgrade legacy compact markers (nil first_kept_message_id) by looking up the
    /// corresponding row via legacy firstKeptSortOrder.
    ///
    /// Safe to call unconditionally — no-op if session is already healthy.
    /// Wraps everything in a single transaction.
    @discardableResult
    func repairSession(sessionId: String) -> RepairReport {
        invalidateSessionListCache()
        var report = RepairReport()

        exec("BEGIN TRANSACTION")

        // Step 1: reload messages by a stable composite key to drive sortOrder rewrite.
        // Order by (created_at, id) ignoring the current sort_order entirely — this gives
        // us a canonical sequence independent of any existing duplicates.
        let selectSql = "SELECT id, sort_order FROM messages WHERE session_id = ? ORDER BY created_at ASC, id ASC"
        var rows: [(id: String, oldSortOrder: Int)] = []
        var selStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, selectSql, -1, &selStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(selStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            while sqlite3_step(selStmt) == SQLITE_ROW {
                let idC = sqlite3_column_text(selStmt, 0).map { String(cString: $0) } ?? ""
                let so = Int(sqlite3_column_int64(selStmt, 1))
                rows.append((id: idC, oldSortOrder: so))
            }
        }
        sqlite3_finalize(selStmt)

        // Step 2: compute new sortOrders and update any that changed.
        // We assign 0..n-1 dense, using the canonical (created_at, id) order.
        let updateSql = "UPDATE messages SET sort_order = ? WHERE id = ?"
        var updStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, updateSql, -1, &updStmt, nil) == SQLITE_OK {
            for (newSO, row) in rows.enumerated() where row.oldSortOrder != newSO {
                sqlite3_reset(updStmt)
                sqlite3_bind_int(updStmt, 1, Int32(newSO))
                sqlite3_bind_text(updStmt, 2, (row.id as NSString).utf8String, -1, nil)
                sqlite3_step(updStmt)
                report.sortOrderFixed += 1
            }
        }
        sqlite3_finalize(updStmt)

        // Step 3: upgrade legacy markers. Build a (oldSortOrder -> id) map first, then
        // find each nil-firstKeptMessageId marker and fill it in using firstKeptSortOrder.
        // NOTE: this lookup uses the NEW sortOrder (we just rewrote it), so we build
        // the map from the rewritten enumeration.
        var newSoToId: [Int: String] = [:]
        for (newSO, row) in rows.enumerated() { newSoToId[newSO] = row.id }
        // But legacy markers were written with OLD sortOrders. If rewrites happened,
        // the legacy firstKeptSortOrder may no longer point to anything sensible.
        // Strategy: try (a) newSO map, then (b) find old row whose OLD sort_order == legacy value.
        // Because step 2 just changed the sort_orders, approach (b) needs to query the
        // pre-update state — but we've already committed in memory. Instead, use the
        // original `rows` list: row index i now corresponds to new sort_order i. Find
        // any row where row.oldSortOrder == legacy value as a second-chance lookup.
        var oldSoToId: [Int: String] = [:]
        for row in rows { oldSoToId[row.oldSortOrder] = row.id }  // last write wins on dup

        // Only true legacy markers (no id-based fields at all) are upgraded.
        // compactAll markers (first_kept_message_id NULL but last_compacted_message_id set)
        // are intentional — leave them alone.
        let markerSelSql = "SELECT id, first_kept_sort_order FROM compact_markers WHERE session_id = ? AND first_kept_message_id IS NULL AND last_compacted_message_id IS NULL"
        var mSelStmt: OpaquePointer?
        var legacyMarkers: [(id: String, firstKeptSortOrder: Int)] = []
        if sqlite3_prepare_v2(db, markerSelSql, -1, &mSelStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(mSelStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            while sqlite3_step(mSelStmt) == SQLITE_ROW {
                let mid = sqlite3_column_text(mSelStmt, 0).map { String(cString: $0) } ?? ""
                let fkso = Int(sqlite3_column_int64(mSelStmt, 1))
                legacyMarkers.append((id: mid, firstKeptSortOrder: fkso))
            }
        }
        sqlite3_finalize(mSelStmt)

        let mUpdSql = "UPDATE compact_markers SET first_kept_message_id = ? WHERE id = ?"
        var mUpdStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, mUpdSql, -1, &mUpdStmt, nil) == SQLITE_OK {
            for lm in legacyMarkers {
                // Try new map first (post-rewrite), then old map (pre-rewrite).
                let resolved = newSoToId[lm.firstKeptSortOrder] ?? oldSoToId[lm.firstKeptSortOrder]
                guard let fkmId = resolved else {
                    logger.warning("[Repair] marker id=\(lm.id.prefix(8)) firstKeptSortOrder=\(lm.firstKeptSortOrder) has no matching row — cannot upgrade")
                    continue
                }
                sqlite3_reset(mUpdStmt)
                sqlite3_bind_text(mUpdStmt, 1, (fkmId as NSString).utf8String, -1, nil)
                sqlite3_bind_text(mUpdStmt, 2, (lm.id as NSString).utf8String, -1, nil)
                sqlite3_step(mUpdStmt)
                report.markersUpgraded += 1
                // Mark marker as dirty so the upgraded field propagates to iCloud.
            }
        }
        sqlite3_finalize(mUpdStmt)

        exec("COMMIT")

        if report.hadAnomaly {
            logger.warning("[Repair] session=\(sessionId.prefix(8)) sortOrderFixed=\(report.sortOrderFixed) markersUpgraded=\(report.markersUpgraded) totalRows=\(rows.count)")
        }
        return report
    }

    /// Cheap-check-then-repair. Safe to call on every session open; the check
    /// is a single SQL per session.
    @discardableResult
    func repairSessionIfNeeded(sessionId: String) -> RepairReport {
        guard sessionNeedsRepair(sessionId: sessionId) else { return RepairReport() }
        return repairSession(sessionId: sessionId)
    }

    /// Read a CompactMarker from a prepared statement at current row.
    /// Column order: id(0), session_id(1), summary(2), first_kept_sort_order(3),
    /// compacted_count(4), created_at(5), ui_boundary_sort_order(6),
    /// boundary_message_id(7), first_kept_message_id(8), last_compacted_message_id(9),
    /// version(10).
    private func readCompactMarker(from stmt: OpaquePointer?) -> CompactMarker {
        let uiBoundary: Int? = sqlite3_column_type(stmt, 6) != SQLITE_NULL
            ? Int(sqlite3_column_int64(stmt, 6))
            : nil
        let bmId: String? = sqlite3_column_type(stmt, 7) != SQLITE_NULL
            ? String(cString: sqlite3_column_text(stmt, 7))
            : nil
        let fkmId: String? = sqlite3_column_type(stmt, 8) != SQLITE_NULL
            ? String(cString: sqlite3_column_text(stmt, 8))
            : nil
        let lcmId: String? = sqlite3_column_type(stmt, 9) != SQLITE_NULL
            ? String(cString: sqlite3_column_text(stmt, 9))
            : nil
        // version may be absent on rows written before the column was added —
        // ALTER TABLE ... DEFAULT 1 covers the SQL side, but defensive fallback
        // here keeps tests and tooling happy.
        let version: Int = sqlite3_column_type(stmt, 10) != SQLITE_NULL
            ? Int(sqlite3_column_int64(stmt, 10))
            : 1
        return CompactMarker(
            id: String(cString: sqlite3_column_text(stmt, 0)),
            sessionId: String(cString: sqlite3_column_text(stmt, 1)),
            summary: String(cString: sqlite3_column_text(stmt, 2)),
            firstKeptSortOrder: Int(sqlite3_column_int64(stmt, 3)),
            compactedCount: Int(sqlite3_column_int64(stmt, 4)),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5)),
            uiBoundarySortOrder: uiBoundary,
            boundaryMessageId: bmId,
            firstKeptMessageId: fkmId,
            lastCompactedMessageId: lcmId,
            version: version
        )
    }

    // MARK: - Usage Statistics

    /// A single usage record from a message with token usage data.
    struct UsageRecord {
        let modelId: String
        let sessionId: String
        let date: Date
        let usage: StoredTokenUsage
        /// [T-token-attribution-snapshot] Display name captured at write time.
        /// Non-nil only when `hasSnapshot` — and then it is the only reliable
        /// name for a model whose provider has since been deleted.
        let modelDisplayName: String?
        /// `ProviderType` rawValue captured at write time.
        let providerType: String?
        /// True when this row carries a per-message snapshot. False means the
        /// model was inferred from the session's CURRENT model and may be
        /// wrong; the UI must present it as an estimate.
        let hasSnapshot: Bool
    }

    /// Fetch all messages that have token usage, joined with their session's model_id.
    /// [T-ios-usage-orphan-rows GH#168] LEFT JOIN, not INNER JOIN.
    ///
    /// The Usage page is built entirely from this query, so any row it drops is
    /// silently missing from the user's reported totals. With an INNER JOIN, a
    /// message whose `sessions` row is gone — deleted, orphaned by a failed
    /// sync/migration, or never written — vanished from the totals even though
    /// its `token_usage` is still sitting in the table. The tokens were really
    /// billed by the provider, so the page under-reported with no way to tell.
    ///
    /// LEFT JOIN keeps those rows; `model_id` then comes back NULL, which
    /// `UsageStatsView` already handles (unknown ids fall back to the raw id
    /// for the display name and to the "Other" provider group).
    ///
    /// This does NOT recover usage from sessions the user deleted outright —
    /// `deleteSession` removes the message rows themselves (:2960). It only
    /// stops orphaned-but-present rows from being discarded.
    func fetchUsageStats() -> [UsageRecord] {
        // [T-token-attribution-snapshot] Prefer the per-message snapshot; fall
        // back to the session's model only for rows written before it existed.
        // `s.model_id` alone is what caused a session's whole history to be
        // re-attributed on every model switch — it is a mutable column and the
        // join has no time dimension. `has_snapshot` travels with the row so
        // the UI can label fallback rows as estimates instead of passing them
        // off as measurements.
        let sql = """
            SELECT COALESCE(m.model_id, s.model_id), m.token_usage, m.created_at, m.session_id,
                   m.model_display_name, m.provider_type, (m.model_id IS NOT NULL)
            FROM messages m LEFT JOIN sessions s ON m.session_id = s.id
            WHERE m.token_usage IS NOT NULL
        """
        var stmt: OpaquePointer?
        var records: [UsageRecord] = []

        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                // `model_id` is NULL for an orphaned message (no sessions row).
                // sqlite3_column_text returns a NULL pointer there, and
                // String(cString:) on NULL is undefined behaviour — so the
                // LEFT JOIN above REQUIRES this guarded read, not the bare
                // String(cString:) the INNER JOIN could get away with.
                let modelId = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                guard let usagePtr = sqlite3_column_text(stmt, 1) else { continue }
                let usageStr = String(cString: usagePtr)
                let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
                let sessionId = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
                let displayName = sqlite3_column_text(stmt, 4).map { String(cString: $0) }
                let providerType = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
                let hasSnapshot = sqlite3_column_int(stmt, 6) != 0

                guard let usageData = usageStr.data(using: .utf8),
                      let usage = try? JSONDecoder().decode(StoredTokenUsage.self, from: usageData) else {
                    continue
                }

                records.append(UsageRecord(
                    modelId: modelId, sessionId: sessionId,
                    date: createdAt, usage: usage,
                    modelDisplayName: displayName, providerType: providerType,
                    hasSnapshot: hasSnapshot
                ))
            }
        }
        sqlite3_finalize(stmt)
        return records
    }

    /// Return the model_id most frequently used (by message count with token usage) since `date`.
    func fetchMostUsedModelId(since date: Date) -> String? {
        // [T-token-attribution-snapshot] Same fix as fetchUsageStats: group by
        // the per-message snapshot where present. Grouping purely on
        // `s.model_id` made "most used" follow whatever each session currently
        // points at rather than what actually ran.
        let sql = """
            SELECT COALESCE(m.model_id, s.model_id) AS mid, COUNT(*) as cnt
            FROM messages m JOIN sessions s ON m.session_id = s.id
            WHERE m.created_at >= ? AND m.token_usage IS NOT NULL
            GROUP BY mid
            ORDER BY cnt DESC
            LIMIT 1
        """
        var stmt: OpaquePointer?
        var result: String?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_double(stmt, 1, date.timeIntervalSince1970)
            if sqlite3_step(stmt) == SQLITE_ROW,
               let cStr = sqlite3_column_text(stmt, 0) {
                result = String(cString: cStr)
            }
        }
        sqlite3_finalize(stmt)
        return result
    }

    // MARK: - Private Helpers

    private func nextSortOrder(sessionId: String) -> Int {
        let sql = "SELECT COALESCE(MAX(sort_order), -1) + 1 FROM messages WHERE session_id = ?"
        var stmt: OpaquePointer?
        var order = 0
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            if sqlite3_step(stmt) == SQLITE_ROW {
                order = Int(sqlite3_column_int64(stmt, 0))
            }
        }
        sqlite3_finalize(stmt)
        return order
    }

    private func touchSession(_ sessionId: String) {
        invalidateSessionListCache()
        let sql = "UPDATE sessions SET updated_at = ? WHERE id = ?"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
            sqlite3_bind_text(stmt, 2, (sessionId as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, index: Int32, value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, (value as NSString).utf8String, -1, nil)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    static func fileExtension(for mimeType: String) -> String {
        switch mimeType.lowercased() {
        case "image/jpeg": return "jpg"
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "application/pdf": return "pdf"
        case "text/plain": return "txt"
        case "text/html": return "html"
        case "application/json": return "json"
        default: return "bin"
        }
    }
}

// MARK: - Anthropic Conversion

extension Array where Element == ContentPart {
    /// Convert to Anthropic MessageParameter.Message.Content,
    /// loading media files as base64 via the store.
    func toAnthropicContent(store: ChatStore) async -> MessageParameter.Message.Content {
        var objects: [MessageParameter.Message.Content.ContentObject] = []

        for part in self {
            switch part {
            case .text(let s):
                objects.append(.text(s))

            case .mediaRef(let ref):
                if let data = await store.loadMediaData(ref) {
                    let base64 = data.base64EncodedString()
                    let mediaType = anthropicMediaType(for: ref.mimeType)
                    objects.append(.image(.init(type: .base64, mediaType: mediaType, data: base64)))
                }

            case .toolUse(let tu):
                let input = parseJSONToDynamicContent(tu.input)
                objects.append(.toolUse(tu.toolUseId, tu.name, input))

            case .toolResult(let tr):
                objects.append(.toolResult(tr.toolUseId, tr.output, isError: !tr.success))
            }
        }

        if objects.count == 1, case .text(let s) = objects[0] {
            return .text(s)
        }
        return .list(objects)
    }
}

private func anthropicMediaType(for mimeType: String) -> MessageParameter.Message.Content.ImageSource.MediaType {
    switch mimeType.lowercased() {
    case "image/png": return .png
    case "image/gif": return .gif
    case "image/webp": return .webp
    default: return .jpeg
    }
}

/// Convert JSON string to Anthropic's DynamicContent input format.
private func parseJSONToDynamicContent(_ json: String) -> MessageResponse.Content.Input {
    guard let data = json.data(using: .utf8),
          let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return ["input": .string(json)]
    }
    var result: MessageResponse.Content.Input = [:]
    for (key, value) in dict {
        if let v = dynamicContentValue(value) {
            result[key] = v
        }
    }
    return result
}

/// Recursive scalar/collection mapping for `parseJSONToDynamicContent`,
/// mirroring the R3-053 fix in AnthropicAgentProvider: nested objects and
/// arrays are converted recursively, decimals keep their fractional part,
/// NSNull maps to .null — values are no longer silently dropped (nested)
/// or truncated (decimals forced through `intValue`).
private func dynamicContentValue(_ value: Any) -> MessageResponse.Content.DynamicContent? {
    if let s = value as? String {
        return .string(s)
    }
    if let n = value as? NSNumber {
        if CFBooleanGetTypeID() == CFGetTypeID(n) {
            return .bool(n.boolValue)
        }
        // Keep decimals as doubles; whole numbers as integers.
        let d = n.doubleValue
        if d == d.rounded(), !d.isInfinite, abs(d) < Double(Int.max) {
            return .integer(n.intValue)
        }
        return .double(d)
    }
    if let dict = value as? [String: Any] {
        var out: [String: MessageResponse.Content.DynamicContent] = [:]
        for (k, v) in dict {
            if let cv = dynamicContentValue(v) { out[k] = cv }
        }
        return .dictionary(out)
    }
    if let arr = value as? [Any] {
        return .array(arr.compactMap { dynamicContentValue($0) })
    }
    if value is NSNull {
        return .null
    }
    return nil
}

private func parseJSONToDict(_ json: String) -> [String: Any] {
    guard let data = json.data(using: .utf8),
          let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return [:]
    }
    return dict
}

// MARK: - Gemini Conversion

extension Array where Element == ContentPart {
    /// Convert to Gemini parts array [[String: Any]],
    /// loading media files as base64 via the store.
    func toGeminiParts(store: ChatStore) async -> [[String: Any]] {
        var parts: [[String: Any]] = []

        for part in self {
            switch part {
            case .text(let s):
                parts.append(["text": s])

            case .mediaRef(let ref):
                if let data = await store.loadMediaData(ref) {
                    let base64 = data.base64EncodedString()
                    parts.append([
                        "inlineData": [
                            "mimeType": ref.mimeType,
                            "data": base64,
                        ]
                    ])
                }

            case .toolUse(let tu):
                let args = parseJSONToDict(tu.input)
                parts.append(GeminiConversation.functionCallPart(
                    name: tu.name, args: args
                ))

            case .toolResult(let tr):
                var response: [String: Any] = [
                    "output": tr.output,
                    "success": tr.success,
                ]
                if let ref = tr.mediaRef, let data = await store.loadMediaData(ref) {
                    response["image_base64"] = data.base64EncodedString()
                    response["image_mime_type"] = ref.mimeType
                }
                parts.append(GeminiConversation.functionResponsePart(
                    name: "", response: response
                ))
            }
        }

        return parts
    }
}

// MARK: - UI Conversion

extension RawMessage {
    /// Convert to ChatMessage for UI display.
    /// Images render from file URL — no base64 loading needed.
    func toChatMessage(mediaResolver: (MediaRef) -> URL, showThinking: Bool = true) -> ChatMessage {
        let uiRole: ChatMessageRole = role == .user ? .user : .assistant

        // Build display content from parts
        var textContent = ""
        var blocks: [AssistantBlock] = []
        var userAttachments: [AttachmentMeta] = []

        // ISO8601 parser for attachment metadata
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]

        /// Track the last known browser URL across tool blocks so actions like
        /// get_readable (which don't carry a url arg) can inherit it.
        var lastBrowserURL: String?

        for part in parts {
            switch part {
            case .text(let s):
                if role == .assistant {
                    let visible = Self.stripSystemReminders(s)
                    if !visible.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        // [T-ios-longmsg-cell-split] Split a very long reply into
                        // several text blocks instead of one enormous cell.
                        //
                        // A contiguous assistant reply used to become exactly ONE
                        // `.text` block no matter how long, and the message list
                        // gives each block its own cell — so a 9156-char answer
                        // became a single 20615pt cell backed by one UITextView.
                        // Field log from the render-collapse report shows exactly
                        // that shape: `blocks=288` markdown blocks all inside one
                        // AssistantBlock, and `visibleCells=1` for the whole
                        // 50559pt list while dragging.
                        //
                        // Splitting keeps EVERY character — this is not a clip.
                        // It only changes how many cells carry them, which bounds
                        // each UITextView/CALayer and lets UICollectionView
                        // recycle off-screen parts (the same reasoning as
                        // PaginatedMarkdownView, whose fence-aware splitter is
                        // reused here rather than reimplemented).
                        //
                        // Load-time only, on purpose: this is the DB path, so a
                        // message is split once it is finished and persisted.
                        // The streaming path builds its blocks in memory and is
                        // untouched, which is what keeps split points from
                        // shifting under a growing message.
                        for segment in Self.splitLongAssistantText(visible) {
                            blocks.append(AssistantBlock(kind: .text, content: segment))
                        }
                    }
                }
                // Extract structured attachment metadata from <user-attached-files> XML
                // and strip it from user-visible display text
                var displayStr = s
                if role == .user, s.contains("<user-attached-files>") {
                    let openTag = "<user-attached-files>"
                    let closeTag = "</user-attached-files>"
                    if let range = s.range(of: openTag) {
                        let endBound: String.Index
                        if let endRange = s.range(of: closeTag) {
                            endBound = endRange.upperBound
                            let body = String(s[range.upperBound..<endRange.lowerBound])

                            if body.contains("<file ") {
                                // New XML format: <file path="..." url="..." size="..." modified="..." />
                                let filePattern = try? NSRegularExpression(
                                    pattern: #"<file\s+path="([^"]*)"(?:\s+url="([^"]*)")?(?:\s+size="([^"]*)")?(?:\s+modified="([^"]*)")?\s*/>"#
                                )
                                let nsBody = body as NSString
                                let matches = filePattern?.matches(in: body, range: NSRange(location: 0, length: nsBody.length)) ?? []
                                for match in matches {
                                    let path = match.range(at: 1).location != NSNotFound ? nsBody.substring(with: match.range(at: 1)) : ""
                                    let sizeStr = match.range(at: 3).location != NSNotFound ? nsBody.substring(with: match.range(at: 3)) : "0"
                                    let modStr = match.range(at: 4).location != NSNotFound ? nsBody.substring(with: match.range(at: 4)) : ""
                                    if !path.isEmpty {
                                        userAttachments.append(AttachmentMeta(
                                            path: path,
                                            size: Int(sizeStr) ?? 0,
                                            modified: isoFormatter.date(from: modStr) ?? self.createdAt
                                        ))
                                    }
                                }
                            } else {
                                // Legacy YAML format: - path: ...
                                var currentPath: String?
                                var currentSize: Int?
                                var currentModified: Date?
                                for line in body.components(separatedBy: "\n") {
                                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                                    if trimmed.hasPrefix("- path: ") {
                                        if let path = currentPath {
                                            userAttachments.append(AttachmentMeta(
                                                path: path,
                                                size: currentSize ?? 0,
                                                modified: currentModified ?? self.createdAt
                                            ))
                                        }
                                        currentPath = String(trimmed.dropFirst("- path: ".count))
                                        currentSize = nil
                                        currentModified = nil
                                    } else if trimmed.hasPrefix("size: ") {
                                        currentSize = Int(trimmed.dropFirst("size: ".count))
                                    } else if trimmed.hasPrefix("modified: ") {
                                        currentModified = isoFormatter.date(from: String(trimmed.dropFirst("modified: ".count)))
                                    }
                                }
                                if let path = currentPath {
                                    userAttachments.append(AttachmentMeta(
                                        path: path,
                                        size: currentSize ?? 0,
                                        modified: currentModified ?? self.createdAt
                                    ))
                                }
                            }
                        } else {
                            // No closing tag — strip from opening tag to end
                            endBound = s.endIndex
                        }
                        displayStr = String(s[s.startIndex..<range.lowerBound] + s[endBound...])
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                // Strip model-facing attachment markers from user-visible text.
                // These are generated in AIChatViewModel when building the LLM payload
                // (`[attached image: /var/minis/...]` next to inline image data, and
                // `[image omitted to save context — ...]` when eviction replaces
                // image bytes with a text placeholder). The UI already renders the
                // real attachments via `msg.attachments` parsed from the
                // <user-attached-files> XML above, so leaving these markers in the
                // display string produces the duplicated raw-path text users see
                // after reloading history.
                if role == .user && !displayStr.isEmpty {
                    displayStr = Self.stripSystemReminders(displayStr)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if role == .user && !displayStr.isEmpty {
                    displayStr = Self.stripAttachmentMarkers(displayStr)
                }
                if !displayStr.isEmpty {
                    if !textContent.isEmpty { textContent += "\n" }
                    textContent += displayStr
                }

            case .mediaRef(let ref):
                let fileURL = mediaResolver(ref)
                if role == .user {
                    // Legacy: skip mediaRef for user messages — attachment metadata
                    // comes from <user-attached-files> XML which has the correct paths.
                    // Old sessions stored both YAML/XML + mediaRef (with different filenames), causing duplicates.
                } else {
                    let block = AssistantBlock(kind: .text, content: "")
                    block.imageFilePath = fileURL.path
                    blocks.append(block)
                }

            case .toolUse(let tu):
                let kind: AssistantBlockKind
                let content: String
                switch tu.name {
                case "shell_execute":
                    let cmd = extractCommandFromJSON(tu.input)
                    kind = .shellTool(command: cmd)
                    content = "$ \(cmd)"
                case "file_read":
                    let path = extractStringParam("path", from: tu.input)
                    kind = .fileReadTool(path: path)
                    content = "Reading \(path)..."
                case "file_write":
                    let path = extractStringParam("path", from: tu.input)
                    kind = .fileWriteTool(path: path)
                    content = "Writing \(path)..."
                case "file_edit":
                    let path = extractStringParam("path", from: tu.input)
                    kind = .fileEditTool(path: path)
                    content = "Editing \(path)..."
                case "browser_use":
                    let action = extractStringParam("action", from: tu.input)
                    kind = .browserTool(action: action)
                    content = "Browser: \(action)"
                    // Restore browserURL from args or inherit from preceding browser block
                    let argURL = extractStringParam("url", from: tu.input)
                    if !argURL.isEmpty {
                        lastBrowserURL = argURL
                    }
                case "read_image":
                    let path = extractStringParam("path", from: tu.input)
                    kind = .readImageTool(path: path)
                    content = "Reading image \(path)..."
                case "memory_write", "memory_get":
                    kind = .memoryTool(action: tu.name)
                    content = tu.name == "memory_write" ? "Writing memory..." : "Reading memory..."
                case "ask_user_input_v0", "askUser":
                    kind = .askUserTool
                    content = "向用户提问…"
                case SubAgentDefinition.toolName:
                    // [batch7][AUD-B7-3] Restore the persisted sub agent block
                    // as a delegate card, not a shell block — otherwise every
                    // historical run came back looking like a terminal.
                    kind = .delegateTool(title: tu.description ?? "")
                    content = "Delegating..."
                default:
                    kind = .shellTool(command: tu.name)
                    content = tu.name
                }
                // Seed as .running so applyToolResults (called when the paired
                // tool_result user message is processed) can recognize this block as
                // "not yet finalized". loadSession finalizes any blocks still left in
                // .running / .streaming after all messages are processed — those are
                // orphaned tool_uses (app killed / run cancelled before the result
                // was persisted) and are marked .cancelled.
                let block = AssistantBlock(kind: kind, content: content, toolStatus: .running, toolUseId: tu.toolUseId)
                block.toolSummary = tu.description
                block.toolInputArgs = tu.input
                // Restore browserURL: use arg URL or inherit from last browser block
                if case .browserTool = kind {
                    block.browserURL = lastBrowserURL
                }
                blocks.append(block)

            case .toolResult(let tr):
                // Match this result to its preceding toolUse block and update it.
                if let blockIdx = blocks.lastIndex(where: { $0.toolUseId == tr.toolUseId }) {
                    blocks[blockIdx].content = tr.output
                    // Prefer the explicit persisted status (distinguishes cancelled from failed);
                    // fall back to the success bool for rows written before the status field existed.
                    switch tr.status {
                    case "cancelled": blocks[blockIdx].toolStatus = .cancelled
                    case "failed":    blocks[blockIdx].toolStatus = .failed(message: "")
                    case "success":   blocks[blockIdx].toolStatus = .success
                    default:          blocks[blockIdx].toolStatus = tr.success ? .success : .failed(message: "")
                    }
                    // Restore screenshot image from persisted mediaRef
                    let ref = tr.mediaRef ?? tr.snapshot?.mediaRef
                    if let ref {
                        blocks[blockIdx].imageFilePath = mediaResolver(ref).path
                    }
                    // Restore browserURL from persisted pageURL
                    if let pageURL = tr.pageURL, !pageURL.isEmpty {
                        blocks[blockIdx].browserURL = pageURL
                        lastBrowserURL = pageURL
                    }
                } else {
                    if !textContent.isEmpty { textContent += "\n" }
                    textContent += tr.output
                }
            }
        }

        // Prepend thinking block if reasoning content was stored and thinking display is enabled
        if showThinking, role == .assistant, let rc = reasoningContent, !rc.isEmpty {
            blocks.insert(AssistantBlock(kind: .thinking, content: rc), at: 0)
        }

        // [10-20 醒醒] 把 DB 时间带到 UI 层——时间胶囊靠它。
        let msg = ChatMessage(role: uiRole, content: textContent, blocks: blocks, createdAt: createdAt)
        // Deduplicate attachments by path
        var seenPaths = Set<String>()
        msg.attachments = userAttachments.filter { seenPaths.insert($0.path).inserted }
        if let usage = tokenUsage {
            msg.usage = TokenUsage(
                inputTokens: usage.inputTokens,
                outputTokens: usage.outputTokens,
                cacheCreationTokens: usage.cacheCreationTokens,
                cacheReadTokens: usage.cacheReadTokens,
                thinkingTokens: usage.thinkingTokens,
                latestContextTokens: usage.latestContextTokens ?? 0
            )
        }
        msg.streamInterruptCount = streamInterruptCount
        // [T-bka-interrupted-draft] A flushed mid-stream draft stays flagged so
        // reload can keep it and offer Resume; 2 = background-caused.
        if let interrupted, interrupted != 0 {
            msg.wasInterrupted = true
            msg.interruptedByBackground = (interrupted == 2)
        }
        // [T-error-persist-ios] Restore the persisted error indicator so a failed
        // past turn still shows its error after session reload / app restart.
        // Treat empty/whitespace as no-error (UI gates on `error != nil`, so an
        // empty string would show a blank banner).
        if let e = errorInfo, !e.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            msg.error = e
        }
        return msg
    }

    /// Strip model-facing attachment markers from user display text.
    /// Removes `[attached <kind>: ...]` (image / file / audio / video / …)
    /// and `[image omitted to save context — ...]` tokens produced by the
    /// send/compaction paths for the LLM; the UI surfaces real attachments
    /// via `msg.attachments` parsed from the <user-attached-files> XML, so
    /// these tokens are pure noise to the user.
    fileprivate static func stripAttachmentMarkers(_ s: String) -> String {
        let patterns = [
            #"\[attached [A-Za-z]+:[^\]]*\]"#,
            #"\[image omitted to save context[^\]]*\]"#,
        ]
        var out = s
        for p in patterns {
            if let re = try? NSRegularExpression(pattern: p) {
                let range = NSRange(out.startIndex..., in: out)
                out = re.stringByReplacingMatches(in: out, range: range, withTemplate: "")
            }
        }
        // Collapse blank lines left behind and trim surrounding whitespace.
        let lines = out.components(separatedBy: "\n")
        var cleaned: [String] = []
        var lastBlank = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let blank = trimmed.isEmpty
            if blank && lastBlank { continue }
            cleaned.append(line)
            lastBlank = blank
        }
        return cleaned.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Remove `<system-reminder>...</system-reminder>` segments from display text
    /// before display. Markers are kept in agentHistory so the model still sees them
    /// on resume/continue, but they should never surface in the chat bubble.
    /// [T-ios-longmsg-cell-split] Split an over-long assistant reply into
    /// paragraph-aligned segments so no single cell has to back an enormous
    /// CALayer. Returns `[text]` unchanged for normal replies.
    ///
    /// Thresholds come from measurement, not taste. The reported collapse
    /// carried 9156 chars in one block and measured 20615.3pt on the reporter's
    /// @3x device (61846px) and 20711.5pt when reproduced on an iPhone 11
    /// (41423px). Splitting at 4000 chars puts that message into ~3 cells of
    /// roughly 5-7K pt each — comfortably under any per-layer limit and, more
    /// importantly, small enough that the list stops being one giant cell
    /// (`visibleCells=1` in the field log) and can recycle normally.
    ///
    /// `splitMarkdownIntoSegments` is reused verbatim from
    /// `PaginatedMarkdownView` (T-markdown-preview-paginate), which solved the
    /// same CALayer problem for document preview in May. It is fence-aware, so
    /// a fenced code block is never cut in half, and each returned segment
    /// parses independently under cmark.
    ///
    /// Known limitation: a single markdown TABLE longer than the threshold
    /// still lands in one segment, because the splitter only breaks at blank
    /// lines outside fences and table rows carry none. Tables therefore stay
    /// exactly as they render today — no better, no worse.
    static func splitLongAssistantText(_ text: String) -> [String] {
        guard text.count > longTextSplitThreshold else { return [text] }
        let segments = splitMarkdownIntoSegments(text, targetSize: longTextSegmentTarget)
        // Defensive: never let splitting lose or empty out content. If the
        // splitter returns nothing usable, keep the original single block —
        // a too-tall cell is far better than a vanished reply.
        let rejoinedCount = segments.reduce(0) { $0 + $1.count }
        guard !segments.isEmpty, rejoinedCount >= text.count / 2 else { return [text] }
        return segments
    }

    /// Replies longer than this are split. Below it, behaviour is byte-identical
    /// to before (one block, one cell).
    private static let longTextSplitThreshold = 4000
    /// Target size per segment; the splitter overshoots to the next paragraph
    /// break, and never cuts inside a fenced code block.
    private static let longTextSegmentTarget = 4000

    static func stripSystemReminders(_ text: String) -> String {
        guard text.contains("<system-reminder>") else { return text }
        let pattern = "<system-reminder>[\\s\\S]*?</system-reminder>"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let ns = text as NSString
        let stripped = regex.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: ns.length), withTemplate: ""
        )
        return stripped
    }
}

// MARK: - AgentMessage Conversion

extension RawMessage {
    /// Convert to an AgentMessage for rebuilding agent history on session load.
    func toAgentMessage(mediaResolver: (MediaRef) -> URL) -> AgentMessage {
        let agentRole: AgentMessage.Role = role == .user ? .user : .assistant
        var agentParts: [AgentContentPart] = []

        for part in parts {
            switch part {
            case .text(let s):
                agentParts.append(.text(s))
            case .mediaRef(let ref):
                if let data = try? Data(contentsOf: mediaResolver(ref)) {
                    // [IMG-2a] History reload now goes through the same
                    // unified preparation as the send paths. Previously the
                    // stored bytes were inlined untouched with the recorded
                    // mimeType — so an image that entered history
                    // oversize/mislabelled (e.g. HEIC bytes labelled
                    // image/jpeg) re-failed EVERY request for the rest of
                    // the session, with no resend path to ever fix it.
                    // Preparing at load makes stored history self-healing:
                    // the label is sniffed from the bytes, payloads are
                    // capped, and an image that can't be made compliant is
                    // dropped to a text note (path kept) instead of
                    // poisoning the session again.
                    if let prepared = ImagePayloadPrep.preparedForContext(data) {
                        agentParts.append(.imageData(data: prepared.data, mimeType: prepared.mimeType, linuxPath: ref.linuxPath))
                    } else if let path = ref.linuxPath {
                        agentParts.append(.text("[image at \(path) could not be loaded into context — view it with read_image if needed]"))
                    }
                }
            case .toolUse(let tu):
                let input = parseJSONToDict(tu.input)
                agentParts.append(.toolUse(id: tu.toolUseId, name: tu.name, input: input))
            case .toolResult(let tr):
                var imgData: Data? = nil
                var imgMime: String? = nil
                if let ref = tr.mediaRef {
                    let fileURL = mediaResolver(ref)
                    if let data = try? Data(contentsOf: fileURL) {
                        // Same unified preparation (sniffed label + caps);
                        // an unpreparable tool image is dropped while its
                        // text output survives.
                        if let prepared = ImagePayloadPrep.preparedForContext(data) {
                            imgData = prepared.data
                            imgMime = prepared.mimeType
                        }
                    }
                }
                agentParts.append(.toolResult(id: tr.toolUseId, name: "", content: tr.output, isError: !tr.success, imageData: imgData, imageMimeType: imgMime, imageLinuxPath: tr.mediaRef?.linuxPath))
            }
        }

        var msg = AgentMessage(role: agentRole, parts: agentParts)
        msg.reasoningContent = reasoningContent
        // [T-bka-interrupted-draft] Carry the flushed-draft flag into history so
        // recheckCanResumeFromHistory sees it and Resume works after reload.
        if let interrupted, interrupted != 0 {
            msg.isInterrupted = true
            msg.interruptedByBackground = (interrupted == 2)
        }
        return msg
    }
}


// MARK: - Backup Restore (docs/backup-restore-design.md §8)

/// Restore-side writes for the backup importer (docs/backup-restore-design.md §8.3).
///
/// Dedicated restore-side writes. They differ from a plain local write in
/// three ways:
///
///  1. **`remote_origin_device_id`** — restored data is THIS device's data;
///     it must be indistinguishable from locally-authored rows, so this
///     column stays NULL.
///  2. **Deletion tombstones** — a record whose id was recently deleted
///     locally is still restorable on explicit user request: otherwise the
///     user would get a "success" report with rows missing.
///  3. **Running sessions** — a running agent loop owns its message list.
///     A restore must not silently skip it; the importer refuses to touch a
///     running session up front and reports it instead.
///
/// Everything here is "last-writer-wins by updated_at", matching §8.2's Merge
/// semantics (§8.3).
extension ChatStore {

    enum RestoreOutcome {
        case inserted
        case updated
        /// Local copy is newer — Merge mode keeps it (§8.2).
        case skippedLocalNewer
        /// Parent session missing, so the row would dangle.
        case skippedNoParent
        /// [S2] The UPDATE/INSERT itself failed (prepare or step error) —
        /// no row was written, so the importer must not count this record
        /// as imported or updated.
        case failed
    }

    // MARK: - Sessions

    /// Upsert a session as locally-authored data.
    ///
    /// LWW on `updated_at`, so re-running a restore is a no-op and a newer local
    /// edit survives.
    ///
    /// `overwrite` (Fix 2, overwrite restore mode) bypasses the LWW guard: the
    /// wipe step has already deleted every session the package does not carry,
    /// so for a session the package DOES carry the package's copy is the one
    /// that must stand, even when the local copy is newer.
    func restoreSession(_ session: ChatSession,
                        memoryEnabled: Bool,
                        modelBinding: String?,
                        overwrite: Bool = false) -> RestoreOutcome {
        invalidateSessionListCache()

        let incoming = session.updatedAt.timeIntervalSince1970
        var localUpdatedAt: Double?
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT updated_at FROM sessions WHERE id = ?", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (session.id as NSString).utf8String, -1, nil)
            if sqlite3_step(stmt) == SQLITE_ROW {
                localUpdatedAt = sqlite3_column_double(stmt, 0)
            }
        }
        sqlite3_finalize(stmt)

        if let local = localUpdatedAt {
            guard overwrite || incoming > local else { return .skippedLocalNewer }
            let sql = """
                UPDATE sessions SET title = ?, category = ?, model_id = ?, updated_at = ?,
                                    memory_enabled = ?, model_binding = ?, pinned_at = ?, folder_id = ?,
                                    persona_id = COALESCE(?, persona_id)
                WHERE id = ?
                """
            var up: OpaquePointer?
            var updated = false
            if sqlite3_prepare_v2(db, sql, -1, &up, nil) == SQLITE_OK {
                bindText(up, 1, session.title)
                bindText(up, 2, session.category)
                sqlite3_bind_text(up, 3, (session.modelId as NSString).utf8String, -1, nil)
                sqlite3_bind_double(up, 4, incoming)
                sqlite3_bind_int(up, 5, memoryEnabled ? 1 : 0)
                bindText(up, 6, modelBinding)
                if let p = session.pinnedAt { sqlite3_bind_double(up, 7, p.timeIntervalSince1970) }
                else { sqlite3_bind_null(up, 7) }
                bindText(up, 8, session.folderId)
                // ［persona］The package's persona stands (it is newer, or
                // overwrite mode). COALESCE keeps the local value when the
                // package carries none (old package): nil means "unknown",
                // never clobber a known local attribution with it.
                bindText(up, 9, session.personaId)
                sqlite3_bind_text(up, 10, (session.id as NSString).utf8String, -1, nil)
                // [S2] The step result is the outcome: a failed UPDATE must
                // not report `.updated` (contrast `restoreMessage`, which
                // already checks).
                let rc = sqlite3_step(up)
                updated = (rc == SQLITE_DONE)
                if !updated {
                    logger.error("[S2] restoreSession UPDATE failed id=\(session.id.prefix(8)) rc=\(rc): \(String(cString: sqlite3_errmsg(db)))")
                }
            } else {
                logger.error("[S2] restoreSession UPDATE prepare failed id=\(session.id.prefix(8)): \(String(cString: sqlite3_errmsg(db)))")
            }
            sqlite3_finalize(up)
            return updated ? .updated : .failed
        }

        // NOTE: remote_origin_device_id is intentionally omitted from the column
        // list so it defaults to NULL — see the type doc above.
        // ［persona］persona_id IS written from the package's ChatSession:
        // dropping it made every restored session a default-persona session,
        // so its later memory_write calls landed in personas/default/.
        // NULL only when the package carries none (old package); listSessions
        // treats NULL as the default persona (see the NULL→default rule).
        let sql = """
            INSERT INTO sessions (id, title, category, model_id, created_at, updated_at,
                                  memory_enabled, model_binding, pinned_at, folder_id, persona_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        var ins: OpaquePointer?
        var inserted = false
        if sqlite3_prepare_v2(db, sql, -1, &ins, nil) == SQLITE_OK {
            sqlite3_bind_text(ins, 1, (session.id as NSString).utf8String, -1, nil)
            bindText(ins, 2, session.title)
            bindText(ins, 3, session.category)
            sqlite3_bind_text(ins, 4, (session.modelId as NSString).utf8String, -1, nil)
            sqlite3_bind_double(ins, 5, session.createdAt.timeIntervalSince1970)
            sqlite3_bind_double(ins, 6, incoming)
            sqlite3_bind_int(ins, 7, memoryEnabled ? 1 : 0)
            bindText(ins, 8, modelBinding)
            if let p = session.pinnedAt { sqlite3_bind_double(ins, 9, p.timeIntervalSince1970) }
            else { sqlite3_bind_null(ins, 9) }
            bindText(ins, 10, session.folderId)
            bindText(ins, 11, session.personaId)
            // [S2] Same rule as the UPDATE path: a failed INSERT must not
            // report `.inserted`.
            let rc = sqlite3_step(ins)
            inserted = (rc == SQLITE_DONE)
            if !inserted {
                logger.error("[S2] restoreSession INSERT failed id=\(session.id.prefix(8)) rc=\(rc): \(String(cString: sqlite3_errmsg(db)))")
            }
        } else {
            logger.error("[S2] restoreSession INSERT prepare failed id=\(session.id.prefix(8)): \(String(cString: sqlite3_errmsg(db)))")
        }
        sqlite3_finalize(ins)
        return inserted ? .inserted : .failed
    }

    // MARK: - Messages

    /// Upsert one message, preserving its id and its ORIGINAL `sort_order`.
    ///
    /// The append path (`appendMessages`) can't be used: it re-derives
    /// `sort_order` from the local tail and bumps the session's `updated_at` to
    /// now, which would both reorder a restored transcript and destroy the
    /// timestamps the session LWW depends on.
    ///
    /// `overwrite` (Fix 2) bypasses the LWW guard, same as `restoreSession`:
    /// in overwrite mode the package's copy stands even when the local copy
    /// is newer.
    func restoreMessage(id: String, sessionId: String, role: String, partsJson: String,
                        createdAt: Date, tokenUsageJson: String?, sortOrder: Int,
                        reasoningContent: String?, streamInterruptCount: Int,
                        updatedAt: Date,
                        // [T-token-attribution-snapshot] Carried through backup
                        // restore so a restored package keeps its attribution.
                        // nil for packages written before the fields existed.
                        modelId: String? = nil, modelDisplayName: String? = nil,
                        providerType: String? = nil, providerInstanceId: String? = nil,
                        errorInfo: String? = nil,
                        // [redo-948 #9] 未写完的草稿行靠这一列保命：不恢复它，
                        // 备份还原后草稿变「已完成」，Resume 入口直接消失。
                        // 老包没有这个字段，默认 0 兼容。
                        interrupted: Int = 0,
                        overwrite: Bool = false) -> RestoreOutcome {
        var exists = false
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT id FROM sessions WHERE id = ?", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            exists = sqlite3_step(stmt) == SQLITE_ROW
        }
        sqlite3_finalize(stmt)
        guard exists else { return .skippedNoParent }

        var localUpdated: Double?
        var chk: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT updated_at FROM messages WHERE id = ?", -1, &chk, nil) == SQLITE_OK {
            sqlite3_bind_text(chk, 1, (id as NSString).utf8String, -1, nil)
            if sqlite3_step(chk) == SQLITE_ROW {
                localUpdated = sqlite3_column_double(chk, 0)
            }
        }
        sqlite3_finalize(chk)

        let incoming = updatedAt.timeIntervalSince1970
        if let local = localUpdated, !overwrite, incoming <= local { return .skippedLocalNewer }

        // part_flags is a derived column the list query uses for previews; it is
        // computed from parts_json by the same SQL expression the sync backfill
        // uses, so restored rows behave identically in listSessions.
        let sql = """
            INSERT OR REPLACE INTO messages
              (id, session_id, role, parts_json, created_at, token_usage, sort_order,
               reasoning_content, stream_interrupt_count, updated_at, part_flags,
               model_id, model_display_name, provider_type, provider_instance_id, error_info,
               interrupted)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, \(Self.partFlagsSQLExpr("?4")), ?, ?, ?, ?, ?, ?)
            """
        var ins: OpaquePointer?
        var outcome: RestoreOutcome = localUpdated == nil ? .inserted : .updated
        if sqlite3_prepare_v2(db, sql, -1, &ins, nil) == SQLITE_OK {
            sqlite3_bind_text(ins, 1, (id as NSString).utf8String, -1, nil)
            sqlite3_bind_text(ins, 2, (sessionId as NSString).utf8String, -1, nil)
            sqlite3_bind_text(ins, 3, (role as NSString).utf8String, -1, nil)
            sqlite3_bind_text(ins, 4, (partsJson as NSString).utf8String, -1, nil)
            sqlite3_bind_double(ins, 5, createdAt.timeIntervalSince1970)
            bindText(ins, 6, tokenUsageJson)
            sqlite3_bind_int(ins, 7, Int32(sortOrder))
            bindText(ins, 8, reasoningContent)
            sqlite3_bind_int(ins, 9, Int32(streamInterruptCount))
            sqlite3_bind_double(ins, 10, incoming)
            bindText(ins, 11, modelId)
            bindText(ins, 12, modelDisplayName)
            bindText(ins, 13, providerType)
            bindText(ins, 14, providerInstanceId)
            bindText(ins, 15, errorInfo)
            sqlite3_bind_int(ins, 16, Int32(interrupted))
            if sqlite3_step(ins) != SQLITE_DONE {
                logger.warning("[Restore] message insert failed id=\(id.prefix(8)): \(String(cString: sqlite3_errmsg(db)))")
                outcome = .skippedNoParent
            }
        }
        sqlite3_finalize(ins)
        return outcome
    }

    // MARK: - Compact markers

    /// Markers are immutable, so presence alone decides — no LWW needed.
    ///
    /// Delegates the write to `insertCompactMarker` rather than re-deriving its
    /// column list: that table has eleven columns including four legacy
    /// migration fields, and a hand-written copy here would silently rot the
    /// next time one is added.
    func restoreCompactMarker(_ marker: CompactMarker) -> RestoreOutcome {
        var parentExists = false
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT id FROM sessions WHERE id = ?", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (marker.sessionId as NSString).utf8String, -1, nil)
            parentExists = sqlite3_step(stmt) == SQLITE_ROW
        }
        sqlite3_finalize(stmt)
        guard parentExists else { return .skippedNoParent }

        var exists = false
        var chk: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT id FROM compact_markers WHERE id = ?", -1, &chk, nil) == SQLITE_OK {
            sqlite3_bind_text(chk, 1, (marker.id as NSString).utf8String, -1, nil)
            exists = sqlite3_step(chk) == SQLITE_ROW
        }
        sqlite3_finalize(chk)
        if exists { return .skippedLocalNewer }

        insertCompactMarker(marker)
        return .inserted
    }


    /// True when a session is mid agent-loop. The importer refuses to write into
    /// one rather than silently skipping it the way the sync path does.
    nonisolated func isSessionRunning(_ sessionId: String) -> Bool {
        SessionActivityTracker.isActiveThreadSafe(sessionId)
    }

    // MARK: - Helpers

    private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, idx, (value as NSString).utf8String, -1, nil)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

}

// MARK: - JSON Helpers for UI Conversion

private func extractCommandFromJSON(_ json: String) -> String {
    extractStringParam("command", from: json)
}

private func extractStringParam(_ key: String, from json: String) -> String {
    guard let data = json.data(using: .utf8),
          let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let value = dict[key] as? String else {
        return ""
    }
    return value
}
