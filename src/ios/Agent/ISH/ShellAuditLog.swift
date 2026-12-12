import CryptoKit
import Foundation

// MARK: - [P1-2] 命令审计记录
//
// 只追加，不修改，一条一行 JSON（JSONL）。记的是「谁、在哪个会话、跑了什么、
// 批没批、退出码多少、输出摘要」。
//
// 和 ShellCommandRingBuffer 的分工：那个只留最近 10 条，是给崩溃报告做上下文用的，
// 转一圈就没了；这里是能翻、能导出、能事后对账的账本。
//
// 密钥不进账本：命令和输出摘要都先过 ShellCommandPolicy.redactSecrets。
// 输出只存哈希 + 前 200 字，正文不落地——账本是查「跑过什么」，不是备份输出。
//
// 账本记什么、不记什么（说清楚，不假装完整）：
//   · 记：AI 通过 shell_execute 跑的命令——关卡判定（deny/askDenied）和执行结果
//     （executed，带退出码和输出摘要），一条命令一行，不再重复记两行。
//   · 记：bash 路径记**原脚本**，不记 base64 包装串。
//   · 不记：OnDemandBash 自己跑的内部命令（探测 bash 在不在、apk add bash）。
//     那是维护动作，不是 AI 的操作，而且和 bash 路径的审计会重复。
//   · 不记：native offload 命令（apple-*、minis-config 等）。它们不走 App 的
//     命令执行器，是在 guest 进程里由内核原生 handler 直接执行的，这一层
//     看不到——但它走自己的权限体系和 ConfigRegistry 的调用方人设校验。
//   · 不记：交互终端里用户自己敲的命令。那是她自己，不是 AI。
//   · 不记：MCP 工具内部再发起的请求（minis-mcp-cli 那一层只记到调用本身）。
//
// ［persona］按人分文件：<Documents>/shell-audit/<personaId>/YYYY-MM.jsonl。
// 以前所有人写同一个文件，`shell.audit.recent` 任何会话都能读到别人的命令和
// 输出摘要——那是内容，不是元数据，串过去就是记忆隔离漏了。现在读写都必须带
// personaId，认不出人设的记录落进隔离区（__unattributed__），谁都不读。
final class ShellAuditLog {

    static let shared = ShellAuditLog()

    enum Decision: String {
        case executed        // 放行并执行了
        case denied          // 规矩拦下，没执行
        case askApproved     // 危险命令，用户点了同意
        case askDenied       // 危险命令，用户拒绝或超时
    }

    private let queue = DispatchQueue(label: "com.openminis.shell.audit", qos: .utility)
    private let lock = NSLock()
    /// 缓存的键是「persona + 月份」，跨月或换人都不能复用。
    private var cachedURLs: [String: URL] = [:]

    private init() {}

    // MARK: - 写

    /// 记一条。`personaId` 必传：调用方必须从会话解析出人设，
    /// 解析不到就传 nil，记录会进隔离区，不进任何人的账本。
    ///
    /// `correlationId` 用来把「审批放行」和「执行结果」两条串起来（同一条命令
    /// 走完关卡又跑完，会有两条记录）；传 nil 就是单条。
    func record(personaId: String?, sessionId: String, command: String, decision: Decision,
                exitCode: Int?, output: String? = nil, correlationId: String? = nil) {
        let safeCommand = ShellCommandPolicy.redactSecrets(command)
        let summary = output.map { text -> String in
            let redacted = ShellCommandPolicy.redactSecrets(text)
            return String(redacted.prefix(200))
        }
        let hash = output.map { text -> String in
            let digest = SHA256.hash(data: Data(text.utf8))
            return digest.map { String(format: "%02x", $0) }.joined().prefix(16).description
        }

        let resolvedPersona = ShellAuditStoreCore.sanitizePersonaId(personaId)
        var entry: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "session": sessionId,
            "persona": resolvedPersona,
            "decision": decision.rawValue,
            "command": String(safeCommand.prefix(1000)),
        ]
        if let exitCode { entry["exitCode"] = exitCode }
        if let summary, !summary.isEmpty { entry["outputHead"] = summary }
        if let hash { entry["outputSHA256Prefix"] = hash }
        if let correlationId { entry["correlationId"] = correlationId }

        queue.async { [weak self] in
            guard let self, let url = self.fileURL(personaId: resolvedPersona) else { return }
            guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
            let line = data + Data([0x0A])
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: url, options: .atomic)
            }
        }
    }

    // MARK: - 读

    /// 某人自己账本的最近 N 条。`personaId` 必传；传 nil 读隔离区——
    /// 隔离区只给「她自己在设置里看」，不给任何会话。
    func recent(personaId: String?, limit: Int = 200) -> [String] {
        let resolved = ShellAuditStoreCore.sanitizePersonaId(personaId)
        guard let url = fileURL(personaId: resolved),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        return lines.suffix(limit).map(String.init)
    }

    /// 某人当月账本文件路径（能导出）。别人的路径拿不到。
    func currentFilePath(personaId: String?) -> String? {
        fileURL(personaId: ShellAuditStoreCore.sanitizePersonaId(personaId))?.path
    }

    /// 全部人设目录（只给设置页列清单用，不读内容）。
    func personaDirectories() -> [String] {
        guard let base = documentsBase() else { return [] }
        let auditDir = base.appendingPathComponent("shell-audit", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: auditDir.path) else { return [] }
        var dirs: [String] = []
        for name in names {
            var isDir: ObjCBool = false
            let full = auditDir.appendingPathComponent(name).path
            if FileManager.default.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue {
                dirs.append(name)
            }
        }
        return dirs.sorted()
    }

    // MARK: - 会话 → 人设

    /// 从会话解析人设。解析不到返回 nil（调用方按 fail-closed 处理）。
    ///
    /// 两条来源都要问：内存里的缓存先问（快，且刚开过的会话一定有），
    /// 再问数据库（冷启动、历史会话）。都不认就不猜——绝不退到「全局当前人设」，
    /// 那等于把一条命令记到别人账上。
    @MainActor
    static func resolvePersonaId(sessionId: String,
                                 cached: String? = nil) async -> String? {
        if let cached, !cached.isEmpty { return cached }
        if let hit = PersonaStore.personaId(forSessionId: sessionId), !hit.isEmpty { return hit }
        if let hit = await ChatStore.shared.personaId(for: sessionId), !hit.isEmpty { return hit }
        return nil
    }

    // MARK: - 旧账迁移

    /// 启动时调一次：把旧版平铺的 `shell-audit/YYYY-MM.jsonl` 按人拆开。
    ///
    /// 查得到人设的迁进对应目录；查不到的封存到隔离区，不发给任何人。
    /// 旧文件只有在全部内容都落好之后才删；写失败就整份留着，下次再迁。
    @discardableResult
    func migrateLegacyIfNeeded() async -> ShellAuditStoreCore.MigrationResult {
        guard let base = documentsBase() else { return ShellAuditStoreCore.MigrationResult() }
        // 先把旧文件里出现过的 session 收集出来，再逐个查人设。
        // 查库是 actor 调用（异步），纯逻辑那层只吃一个同步 lookup 闭包，
        // 这样它还能在 CI 里编成可执行文件真跑。
        // 读旧文件和拆账都是纯文件活，丢到后台做——账本可能有几十兆，
        // 在启动链上同步读会把界面卡住。
        let sessions = await Task.detached(priority: .utility) {
            ShellAuditStoreCore.legacySessionIds(base: base)
        }.value
        guard !sessions.isEmpty else { return ShellAuditStoreCore.MigrationResult() }
        var personaBySession: [String: String] = [:]
        for sid in sessions {
            if let pid = await ChatStore.shared.personaId(for: sid) {
                personaBySession[sid] = pid
            }
        }
        return await Task.detached(priority: .utility) {
            ShellAuditStoreCore.migrateLegacyFlatFiles(base: base,
                                                       lookup: { personaBySession[$0] })
        }.value
    }

    // MARK: - 文件

    private func documentsBase() -> URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    /// <Documents>/shell-audit/<personaId>/YYYY-MM.jsonl，按月切。
    private func fileURL(personaId: String) -> URL? {
        guard let base = documentsBase() else { return nil }
        let month = ShellAuditStoreCore.monthString(for: Date())
        let key = "\(personaId)|\(month)"
        lock.lock()
        if let cached = cachedURLs[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let dir = ShellAuditStoreCore.personaDirectory(base: base, personaId: personaId)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(month).jsonl")

        lock.lock()
        // 只留当前月份的缓存，跨月不记旧账。
        cachedURLs = cachedURLs.filter { $0.key.hasSuffix("|\(month)") }
        cachedURLs[key] = url
        lock.unlock()
        return url
    }
}
