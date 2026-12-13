import Foundation

// MARK: - 审计账本的按人分文件（纯逻辑，可独立编译）
//
// 为什么单独一个文件：CI 里的 XCTest bundle 链接不了 device-only 的原生依赖，
// `build-for-testing` 只编译不执行，断言一条都没跑过。这里只依赖 Foundation，
// 能编成独立可执行文件真跑。
//
// 为什么必须按人分：审计账本记的是「谁跑了什么命令、输出摘要是什么」。
// 那是内容，不是元数据。一个人的命令和输出摘要串到另一个人眼前，就是记忆
// 隔离漏了。所以账本按 persona 分目录，读写都只碰自己那一个。
//
// 边界：
//   · persona id 会被拼进路径，必须消毒——`../me` 这种能越出自己目录的
//     一律压平，绝不把它当路径片段用。
//   · 认不出人设的记录不丢，但也不进任何人的账本，落进隔离区
//     （`__unattributed__`）。隔离区谁都不读，只在导出时由她自己看。
enum ShellAuditStoreCore {

    /// 认不出人设的记录落这里。名字带双下划线，不会和真实 persona id 撞
    /// （真实 id 是 UUID 或 `me`/`default` 这种）。
    static let quarantinePersonaId = "__unattributed__"

    /// 旧版全局账本（平铺在 shell-audit/ 根下）迁移过来的、查不到人设的那些。
    /// 单独一个文件名，和隔离区里新记的分开，一眼能看出是历史遗留。
    static let legacySealedFileName = "legacy-unattributed.jsonl"

    // MARK: - 路径

    /// 把 persona id 消毒成可以安全当目录名的一节。
    ///
    /// 只留字母数字和 `._-`，其余一律换成 `_`；`.` 和 `..` 直接判成隔离区。
    /// 不做这一步的话，一个 id 里带 `/` 或 `..` 就能读写别人的账本——
    /// 那正是这次要堵的东西。
    static func sanitizePersonaId(_ raw: String?) -> String {
        guard let raw else { return quarantinePersonaId }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return quarantinePersonaId }
        // 任何可能被当成路径分隔或越级的东西，出现就不认这条 id，
        // 不去「修补」它——修补出来的名字可能是另一个真实人设的名字。
        if trimmed.contains("/") || trimmed.contains("\\") || trimmed.contains("..") {
            return quarantinePersonaId
        }
        var out = ""
        for ch in trimmed {
            if ch.isLetter || ch.isNumber || ch == "." || ch == "_" || ch == "-" {
                out.append(ch)
            } else {
                out.append("_")
            }
        }
        guard !out.isEmpty, out != ".", out != ".." else { return quarantinePersonaId }
        return out
    }

    /// 某个人设的账本目录：<base>/shell-audit/<personaId>/
    static func personaDirectory(base: URL, personaId: String?) -> URL {
        base.appendingPathComponent("shell-audit", isDirectory: true)
            .appendingPathComponent(sanitizePersonaId(personaId), isDirectory: true)
    }

    /// 某人某月的账本文件：<base>/shell-audit/<personaId>/YYYY-MM.jsonl
    static func fileURL(base: URL, personaId: String?, month: String) -> URL {
        personaDirectory(base: base, personaId: personaId)
            .appendingPathComponent("\(month).jsonl")
    }

    /// 月份串。单独拎出来是为了测试能指定月份，不依赖「现在」。
    static func monthString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        return formatter.string(from: date)
    }

    // MARK: - 一行记录的归属

    struct RoutedLine {
        let personaId: String
        let line: String
    }

    /// 给一条 JSON 行定归属：优先用行里已经记了的 persona，没有就按 session 回查。
    ///
    /// `lookup` 是「session → persona」的解析函数。查不到就进隔离区——
    /// 绝不退回去猜一个「默认人设」，那等于把别人的东西塞给她。
    static func routeLine(_ line: String, lookup: (String) -> String?) -> RoutedLine {
        guard let data = line.data(using: .utf8),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            // 解析不了的行也进隔离区：不丢，但不给任何人。
            return RoutedLine(personaId: quarantinePersonaId, line: line)
        }
        // 行里已经有人设就直接用（新版写出来的行都带）。
        if let pid = obj["persona"] as? String, !pid.isEmpty {
            let clean = sanitizePersonaId(pid)
            if clean != quarantinePersonaId {
                return RoutedLine(personaId: clean, line: line)
            }
        }
        // 旧行没有 persona 字段，按 session 回查。
        if let sid = obj["session"] as? String, !sid.isEmpty, let pid = lookup(sid) {
            let clean = sanitizePersonaId(pid)
            if clean != quarantinePersonaId {
                // 补上 persona 字段，迁过去以后也自证归属。
                obj["persona"] = clean
                if let out = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
                   let text = String(data: out, encoding: .utf8) {
                    return RoutedLine(personaId: clean, line: text)
                }
            }
        }
        // 封存的行也补一个 persona 字段，写明「无归属」——封进隔离区以后
        // 一眼能看出这是历史遗留、不是某个人的账。没有 session 字段的行
        // 也走这条路，所以它们不会永远平铺在根目录下。
        obj["persona"] = quarantinePersonaId
        if let out = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
           let text = String(data: out, encoding: .utf8) {
            return RoutedLine(personaId: quarantinePersonaId, line: text)
        }
        return RoutedLine(personaId: quarantinePersonaId, line: line)
    }

    // MARK: - 旧账迁移

    struct MigrationResult {
        /// 迁到各人设目录的行数。
        var moved = 0
        /// 查不到人设、封存进隔离区的行数。
        var sealed = 0
        /// 分不清月份、只按「文件所在月份」归档的（当前实现里不出现，
        /// 留着是为了让调用方知道有没有这类情况）。
        var unparsable = 0
        /// 涉及的人设目录（去重，便于汇报）。
        var personas: Set<String> = []
        /// 处理失败的旧文件（读不了 / 写不了）。
        var failedFiles: [String] = []

        var summary: String {
            "moved \(moved) line(s) into \(personas.count) persona dir(s); sealed \(sealed) line(s) as unattributed"
        }
    }

    /// 迁移标记：shell-audit/.migrated/<源文件名>.lines，一行一个已迁走的行号。
    ///
    /// 放在 shell-audit 下的点目录里，不会被当成月度账本扫到。
    private static func markerURL(base: URL, source: String, fileManager: FileManager) -> URL? {
        let dir = base.appendingPathComponent("shell-audit/.migrated", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(source).lines")
    }

    /// 这份旧文件里已经迁过哪些行号。
    static func migratedLineNumbers(base: URL, source: String,
                                    fileManager: FileManager = .default) -> Set<Int> {
        guard let url = markerURL(base: base, source: source, fileManager: fileManager),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var out = Set<Int>()
        for token in text.split(whereSeparator: { $0 == "\n" || $0 == " " }) {
            if let n = Int(token) { out.insert(n) }
        }
        return out
    }

    /// 记下这批迁走的行号（追加，不覆盖——上次迁的也要留着）。
    private static func markMigrated(base: URL, source: String, lineNumbers: [Int],
                                     fileManager: FileManager = .default) {
        guard !lineNumbers.isEmpty,
              let url = markerURL(base: base, source: source, fileManager: fileManager) else { return }
        let payload = lineNumbers.map(String.init).joined(separator: "\n") + "\n"
        if fileManager.fileExists(atPath: url.path) {
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(payload.utf8))
        } else {
            try? payload.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// 扫一遍旧版平铺文件，把里面出现过的 session 都收集出来。
    /// 迁移前要先拿这份名单去查人设（查库是异步的，纯逻辑这层不该碰）。
    static func legacySessionIds(base: URL, fileManager: FileManager = .default) -> Set<String> {
        var ids = Set<String>()
        let auditDir = base.appendingPathComponent("shell-audit", isDirectory: true)
        guard let contents = try? fileManager.contentsOfDirectory(atPath: auditDir.path) else { return ids }
        for name in contents where name.hasSuffix(".jsonl") {
            let full = auditDir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: full.path, isDirectory: &isDir), !isDir.boolValue,
                  let text = try? String(contentsOf: full, encoding: .utf8) else { continue }
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let data = String(rawLine).data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let sid = obj["session"] as? String, !sid.isEmpty else { continue }
                ids.insert(sid)
            }
        }
        return ids
    }

    /// 迁移的**入口**。生产代码和测试都走这里，不各走各的。
    ///
    /// 以前入口在 ShellAuditLog 里，带一句 `guard !sessions.isEmpty else { return }`：
    /// 旧文件里一行 session 都没有时直接返回，那份文件就永远平铺在根下。
    /// 那个早退只在入口存在，直调 `migrateLegacyFlatFiles` 的测试根本碰不到——
    /// 所以这里把「收 session → 查人设 → 拆账」整条收成一个函数，
    /// 测试调它，就等于调生产入口。
    ///
    /// `personaBySession` 可以传空字典：查不到任何会话也要往下走，
    /// 因为无 session 的行本来就该封存。
    static func migrateLegacyEntry(base: URL,
                                   lookup: (String) -> String?,
                                   fileManager: FileManager = .default) -> MigrationResult {
        // 先收旧文件里出现过的 session，再逐条问人设，最后拆账。
        // 这三步都在这里，测试调的这一个函数就是生产入口走的那一段——
        // 以前「收 session」和「是否早退」在 ShellAuditLog 里，测试碰不到。
        let sessions = legacySessionIds(base: base, fileManager: fileManager)
        var personaBySession: [String: String] = [:]
        for sid in sessions {
            if let pid = lookup(sid) { personaBySession[sid] = pid }
        }
        // sessions 为空也照样往下走：无 session 的行要封存，不能永远平铺在根下。
        return migrateLegacyFlatFiles(base: base, lookup: { personaBySession[$0] },
                                      fileManager: fileManager)
    }

    /// 把旧版平铺的 `<base>/shell-audit/YYYY-MM.jsonl` 按人拆开。
    ///
    /// 只读旧文件、只追加到新位置，旧文件处理完就删——删之前先把它的内容
    /// 全部落好，任何一条写失败就不删这个文件，整份留着，宁可下次再迁。
    ///
    /// 返回的计数是要写进汇报的，所以「计划数」和「实际数」分开记：
    /// 只报真的写进去的。
    static func migrateLegacyFlatFiles(base: URL,
                                       lookup: (String) -> String?,
                                       fileManager: FileManager = .default) -> MigrationResult {
        var result = MigrationResult()
        let auditDir = base.appendingPathComponent("shell-audit", isDirectory: true)
        guard let contents = try? fileManager.contentsOfDirectory(atPath: auditDir.path) else {
            return result
        }
        // 只看根下的 .jsonl，且不碰已经是目录的（那是新结构）。
        let legacyFiles = contents.filter { name in
            guard name.hasSuffix(".jsonl") else { return false }
            var isDir: ObjCBool = false
            let full = auditDir.appendingPathComponent(name).path
            return fileManager.fileExists(atPath: full, isDirectory: &isDir) && !isDir.boolValue
        }.sorted()

        for name in legacyFiles {
            let url = auditDir.appendingPathComponent(name)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                result.failedFiles.append(name)
                continue
            }
            // 月份从文件名取；取不出来就按「现在」——但这种情况不该出现，
            // 记一笔让调用方知道。
            let month = name.hasSuffix(".jsonl") ? String(name.dropLast(".jsonl".count)) : ""
            let monthOK = month.range(of: #"^\d{4}-\d{2}$"#, options: .regularExpression) != nil
            let targetMonth = monthOK ? month : monthString(for: Date())
            if !monthOK { result.unparsable += 1 }

            // 桶里存「这一行在**非空行序列**里的序号 + 行内容」。
            //
            // 注意：这里不是文件绝对行号，是跳过空行之后的序号
            // （`split(omittingEmptySubsequences: true)` 之后再 enumerated）。
            // 幂等只要求「同一份文件、同样的内容 → 同样的键」，这个口径满足：
            // 旧文件内容不变，序号就不变。中间插空行也一样跳过后对齐。
            //
            // 但不能用「桶内下标」：三个桶各有一条时下标都是 0，而迁移标记
            // 按源文件记——第二个桶就会被判成「这行迁过了」跳过，只迁走第一条。
            // CI 上就是这么红的（expected 2, got 1），本地只测单桶没抓到。
            var buckets: [String: [(lineNumber: Int, line: String)]] = [:]
            var sawAnyLine = false
            for (lineNumber, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: true).enumerated() {
                sawAnyLine = true
                let routed = routeLine(String(rawLine), lookup: lookup)
                buckets[routed.personaId, default: []].append((lineNumber, routed.line))
            }
            // 全是空行/坏行也要处理：routeLine 会把它们全归到隔离区，
            // 所以不会出现「一个桶都没有」的情况。真没有内容的文件直接删。

            // 先全部写成功，再删旧文件。
            var writeFailed = false
            for (pid, lines) in buckets {
                let dest: URL
                if pid == quarantinePersonaId {
                    dest = personaDirectory(base: base, personaId: quarantinePersonaId)
                        .appendingPathComponent(legacySealedFileName)
                } else {
                    dest = fileURL(base: base, personaId: pid, month: targetMonth)
                }
                do {
                    try fileManager.createDirectory(at: dest.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
                    // [P3-1 幂等键] 上次迁到一半失败、旧文件还在，重迁时已经写进去的
                    // 行会被再追加一遍。
                    //
                    // 不能用「整行文本」做去重键：旧账里两条一模一样的命令是真记录
                    // （同一分钟跑了两遍），按文本去重会把后一条吃掉——那是丢账。
                    // 用「源文件 + 行号」做键：同一行只迁一次，内容相同的不同行
                    // 各迁各的。已经迁过的行号记在账本目录下的迁移标记文件里。
                    let doneLines = migratedLineNumbers(base: base, source: name, fileManager: fileManager)
                    var pending: [String] = []
                    var newLineNumbers: [Int] = []
                    for entry in lines {
                        if doneLines.contains(entry.lineNumber) { continue }
                        pending.append(entry.line)
                        newLineNumbers.append(entry.lineNumber)
                    }
                    if pending.isEmpty { continue }

                    let payload = pending.joined(separator: "\n") + "\n"
                    if fileManager.fileExists(atPath: dest.path) {
                        let handle = try FileHandle(forWritingTo: dest)
                        defer { try? handle.close() }
                        _ = try handle.seekToEnd()
                        try handle.write(contentsOf: Data(payload.utf8))
                    } else {
                        try payload.write(to: dest, atomically: true, encoding: .utf8)
                    }
                    if pid == quarantinePersonaId {
                        result.sealed += pending.count
                    } else {
                        result.moved += pending.count
                        result.personas.insert(pid)
                    }
                    // 记下这批已经迁走的行号。写失败会走 catch，不会记，
                    // 所以下次还会重试这些行。
                    markMigrated(base: base, source: name, lineNumbers: newLineNumbers, fileManager: fileManager)
                } catch {
                    writeFailed = true
                }
            }
            // 有任何一条没落好，旧文件留着——下次再迁，不能丢账。
            if !writeFailed {
                try? fileManager.removeItem(at: url)
            } else {
                result.failedFiles.append(name)
            }
            if !sawAnyLine { try? fileManager.removeItem(at: url) }
        }
        return result
    }
}
