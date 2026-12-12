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
                exitCode: Int?, output: String? = nil, correlationId: String? = nil,
                approval: String? = nil) {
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
        if let approval { entry["approval"] = approval }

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

    /// 某人自己账本的最近 N 条。
    ///
    /// `personaId == nil` 返回空数组——不是隔离区的内容。隔离区是给没有归属
    /// 的记录用的，只让设置页的显式入口读（`quarantineRecent`），任何会话
    /// 的配置读取都不许拿到。以前 nil 会被消毒成隔离区目录，等于谁都能看。
    func recent(personaId: String?, limit: Int = 200) -> [String] {
        guard let personaId, !personaId.isEmpty else { return [] }
        let resolved = ShellAuditStoreCore.sanitizePersonaId(personaId)
        guard resolved != ShellAuditStoreCore.quarantinePersonaId else { return [] }
        guard let url = fileURL(personaId: resolved),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        return lines.suffix(limit).map(String.init)
    }

    /// 某人当月账本文件路径（能导出）。别人的路径拿不到；nil 也不给路径。
    func currentFilePath(personaId: String?) -> String? {
        guard let personaId, !personaId.isEmpty else { return nil }
        let resolved = ShellAuditStoreCore.sanitizePersonaId(personaId)
        guard resolved != ShellAuditStoreCore.quarantinePersonaId else { return nil }
        return fileURL(personaId: resolved)?.path
    }

    /// 隔离区内容（没有归属的记录）。
    ///
    /// 只给设置页的显式入口读——「她自己在设置里看一眼这些没人认领的账」。
    /// 不进任何 `ConfigRegistry` reader，会话里的 AI 读不到。
    func quarantineRecent(limit: Int = 200) -> [String] {
        guard let url = fileURL(personaId: ShellAuditStoreCore.quarantinePersonaId),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        return lines.suffix(limit).map(String.init)
    }

    /// 隔离区当月文件路径，给设置页的「导出」用。
    var quarantineFilePath: String? {
        fileURL(personaId: ShellAuditStoreCore.quarantinePersonaId)?.path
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

    // MARK: - 放行标记（把两条记录合成一条）

    /// 关卡放行了一条「先问」档命令，但执行结果要在执行路径才记。
    /// 以前两处各记一条（askApproved + executed），同一条命令两行，对不上账。
    ///
    /// 现在关卡只留一个标记，执行路径写**一行**时带上「怎么放行的」：
    ///   "sessionGrant" —— 这一次会话里点过「不再问」
    ///   "userApproved" —— 用户当场点了同意
    /// 标记只在内存里、带过期，消费一次就删（同一条命令重复执行不会串）。
    private struct ApprovalMark {
        let tag: String
        let at: Date
    }
    private let approvalLock = NSLock()
    /// 一个键挂一**队**标记，不是一格。
    ///
    /// 同一个会话里同一条命令可能并发跑两次（AI 一轮里连发两次同一个工具调用），
    /// 两次都过「先问」关卡就留两个标记。用单格会互相覆盖：第一条执行取走标记、
    /// 第二条拿到 nil，明明批过却记成没批。用队列，来几个放几个、取一个少一个。
    private var approvalMarks: [String: [ApprovalMark]] = [:]
    /// 两分钟没被消费就作废：关卡放行后执行路径可能根本没走到（工具被别的
    /// 关卡拦下、参数解析失败），不能一直挂着。
    private let approvalMarkTTL: TimeInterval = 120

    /// 标记的键。
    ///
    /// 命令两侧统一 trim：关卡拿到的是去掉首尾空白的版本，执行路径拿到的是
    /// 原样（可能带尾随换行）——不 trim 的话两边算出不同的键，标记永远取不到。
    private func approvalKey(sessionId: String, command: String) -> String {
        let normalizedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(sessionId)\u{0}\(normalizedCommand)"
    }

    /// 关卡放行时调一下，记下「怎么放行的」。
    func noteApproval(sessionId: String, command: String, tag: String) {
        approvalLock.lock(); defer { approvalLock.unlock() }
        let now = Date()
        // 顺手清过期项：这张表最多几条，清一遍很便宜。
        approvalMarks = approvalMarks.compactMapValues { marks in
            let alive = marks.filter { now.timeIntervalSince($0.at) < approvalMarkTTL }
            return alive.isEmpty ? nil : alive
        }
        approvalMarks[approvalKey(sessionId: sessionId, command: command), default: []]
            .append(ApprovalMark(tag: tag, at: now))
    }

    /// 执行路径取一次（消费掉）。没有标记返回 nil——说明这条命令没经过「先问」。
    func takeApprovalTag(sessionId: String, command: String) -> String? {
        approvalLock.lock(); defer { approvalLock.unlock() }
        let key = approvalKey(sessionId: sessionId, command: command)
        guard var marks = approvalMarks[key], !marks.isEmpty else { return nil }
        var mark = marks.removeFirst()
        if marks.isEmpty {
            approvalMarks.removeValue(forKey: key)
        } else {
            approvalMarks[key] = marks
        }
        // 最老的那个过期了也算没有——不能拿一个两分钟前的批准去放行现在的命令。
        guard Date().timeIntervalSince(mark.at) < approvalMarkTTL else { return nil }
        return mark.tag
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
        // [P2] sessions 为空也必须往下走。
        //
        // 以前这里 `guard !sessions.isEmpty else { return }` 直接返回，
        // 于是「旧文件里一行 session 字段都没有」的情况永远不会被处理——
        // 那份文件就永远平铺在 shell-audit/ 根下，谁也读不到（读路径已经按人
        // 分了），但也永远没人清。查不到 session 的行本来就该封存进隔离区，
        // 那条路不需要任何 session 名单。
        var personaBySession: [String: String] = [:]
        for sid in sessions {
            if let pid = await ChatStore.shared.personaId(for: sid) {
                personaBySession[sid] = pid
            }
        }
        return await Task.detached(priority: .utility) {
            // 走共享的入口函数：测试调的也是它，不会出现「测试绕开了生产那段 guard」。
            ShellAuditStoreCore.migrateLegacy(base: base, personaBySession: personaBySession)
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
