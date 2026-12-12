import Foundation
import SQLite3

/// meta.db（iSH 的文件登记表）跟 data/ 实际文件的对账。
///
/// 为什么单独一个文件、不依赖 App 图：CI 里 XCTest bundle 链接不了 device-only
/// 的原生依赖（lame/ffmpeg/rclone/ish 只有真机切片），所以 `build-for-testing`
/// 只编译不执行。这里只 import Foundation + SQLite3，就能用
/// `swift MetaReconcileCore.swift MetaReconcileCoreTests.swift` 在 CI 里真跑断言。
/// RootfsManager 调用的是同一份代码，不是抄的参考实现。
///
/// 边界（死规矩）：只删 meta.db 里的登记行，从不删真实文件。
enum MetaReconcileCore {

    // MARK: - 结果

    struct Outcome {
        /// 扫过多少条登记行。
        var scanned = 0
        /// 实际删掉的条数（按 sqlite3_changes 累加，不是计划数）。
        var pruned = 0
        /// 整批放弃（没有删任何一条）。
        var aborted = false
        var abortedReason: String?
        var prunedPaths: [String] = []
    }

    /// 一条登记行算不算「死的」：登记表里有、data/ 下确实没有。
    ///
    /// 只把 ENOENT / ENOTDIR 当「没有」——EACCES、EIO 之类是读不到，不是不存在。
    /// 宁可留一条死条目，也不能因为读不到就把真文件的登记删掉。
    static func isDeadEntry(linuxPath: String, dataRoot: String) -> Bool {
        if shouldSkip(linuxPath) { return false }
        var st = stat()
        // lstat 不跟随软链：软链本身在就算存在。目标没了是另一回事——
        // 悬空软链在 guest 里照样 stat 得到（读内容才失败），不是死条目。
        if lstat(dataRoot + linuxPath, &st) == 0 { return false }
        return errno == ENOENT || errno == ENOTDIR
    }

    /// 不参与对账的前缀。这些路径的登记本来就不对应 data/ 下的实体，
    /// 拿去对账会把整棵树误判成死条目。
    static func shouldSkip(_ path: String) -> Bool {
        if path == "/" || path.isEmpty { return true }
        for prefix in skippedPrefixes {
            if path == prefix || path.hasPrefix(prefix + "/") { return true }
        }
        return false
    }

    static let skippedPrefixes: [String] = [
        // 内核 mount / mknod 出来的
        "/proc", "/sys", "/dev",
        // 会话级路由目录：由 MinisFsRouter 在路径翻译层指向 host 目录
        "/var/minis/offloads", "/var/minis/attachments",
        "/var/minis/workspace", "/var/minis/browser",
        // 用户挂的外部文件夹
        "/var/minis/mounts",
        // 六个 bind mount 的挂载点：内容在 host 持久目录里，登记由挂载流程重建
        "/var/minis/memory", "/var/minis/skills", "/var/minis/shared",
        "/var/minis/mcp-servers", "/var/minis/stickers", "/var/minis/personas",
        // 文件级 bind mount：启动时内核才把 /etc/resolv.conf 指到 host 文件
        "/etc/resolv.conf",
    ]

    // MARK: - SQLite 辅助

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func openRW(_ path: String) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return nil
        }
        // 挂载流程 / 别的线程可能正握着 meta.db。等一会儿，别立刻失败。
        sqlite3_busy_timeout(db, 3000)
        return db
    }

    private static func bindPath(_ stmt: OpaquePointer, _ index: Int32, _ path: String) {
        let utf8 = Array(path.utf8)
        sqlite3_bind_blob(stmt, index, utf8, Int32(utf8.count), transient)
    }

    private static func readPath(_ stmt: OpaquePointer, _ column: Int32) -> String? {
        guard let blob = sqlite3_column_blob(stmt, column) else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, column))
        guard len > 0 else { return nil }
        return String(bytes: UnsafeRawBufferPointer(start: blob, count: len), encoding: .utf8)
    }

    /// 删一条登记行 + 清掉没人再引用的 stat 行。调用方负责事务。
    /// 返回 sqlite3_changes：真的删掉了才 > 0。
    private static func deleteRow(db: OpaquePointer, path: String, inode: Int64) -> Int {
        var pathStmt: OpaquePointer?
        var statStmt: OpaquePointer?
        defer {
            if let pathStmt { sqlite3_finalize(pathStmt) }
            if let statStmt { sqlite3_finalize(statStmt) }
        }
        guard sqlite3_prepare_v2(db, "DELETE FROM paths WHERE path = ?", -1, &pathStmt, nil) == SQLITE_OK,
              let pathStmt else { return 0 }
        bindPath(pathStmt, 1, path)
        let stepRC = sqlite3_step(pathStmt)
        guard stepRC == SQLITE_DONE else { return 0 }
        let removed = Int(sqlite3_changes(db))
        guard removed > 0 else { return 0 }

        // meta.db 没有外键级联，stats 得自己收。还被别的路径引用的不动。
        if sqlite3_prepare_v2(db,
            "DELETE FROM stats WHERE inode = ? AND NOT EXISTS (SELECT 1 FROM paths WHERE inode = stats.inode)",
            -1, &statStmt, nil) == SQLITE_OK, let statStmt {
            sqlite3_bind_int64(statStmt, 1, inode)
            sqlite3_step(statStmt)
        }
        return removed
    }

    // MARK: - 整表对账（启动前）

    /// 扫一遍 meta.db，删掉所有死条目。内核启动之前跑（此刻没有别的连接占着）。
    static func reconcile(metaDBPath: String, dataRoot: String,
                          log: (String) -> Void = { _ in }) -> Outcome {
        var outcome = Outcome()
        let fm = FileManager.default
        guard fm.fileExists(atPath: metaDBPath), fm.fileExists(atPath: dataRoot) else {
            log("[Reconcile] skipped — meta.db or data/ missing")
            return outcome
        }
        guard let db = openRW(metaDBPath) else {
            outcome.aborted = true
            outcome.abortedReason = "cannot open meta.db"
            log("[Reconcile] cannot open meta.db")
            return outcome
        }
        defer { sqlite3_close(db) }

        // 先把死条目收齐，再一次性处理。读语句必须在开写事务前关掉：
        // SQLite 不允许一个写事务跟一条还开着的读语句并存。
        var dead: [(path: String, inode: Int64)] = []
        var selectStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT path, inode FROM paths", -1, &selectStmt, nil) == SQLITE_OK,
              let selectStmt else {
            outcome.aborted = true
            outcome.abortedReason = "cannot read paths"
            log("[Reconcile] cannot read paths")
            return outcome
        }
        var stepRC: Int32 = SQLITE_ROW
        while stepRC == SQLITE_ROW {
            stepRC = sqlite3_step(selectStmt)
            if stepRC != SQLITE_ROW { break }
            outcome.scanned += 1
            guard let path = readPath(selectStmt, 0) else { continue }
            let inode = sqlite3_column_int64(selectStmt, 1)
            if isDeadEntry(linuxPath: path, dataRoot: dataRoot) {
                dead.append((path, inode))
            }
        }
        sqlite3_finalize(selectStmt)
        // 读的时候被锁住（busy_timeout 等过了还是拿不到）不能当成「没有死条目」——
        // 那等于把「没看清」报成「很干净」。如实说整批放弃。
        guard stepRC == SQLITE_DONE else {
            outcome.aborted = true
            outcome.abortedReason = "read failed rc=\(stepRC)"
            log("[Reconcile] ABORT — reading paths failed rc=\(stepRC); nothing pruned")
            return outcome
        }

        guard !dead.isEmpty else {
            log("[Reconcile] \(outcome.scanned) entries, no dead entries")
            return outcome
        }

        // 安全阀：半个登记表都对不上，多半是 data/ 装了一半或路径算错了，
        // 不是「散落的死条目」。这种情况一条都不删。
        if dead.count > 100 && dead.count * 2 > outcome.scanned {
            outcome.aborted = true
            outcome.abortedReason = "\(dead.count)/\(outcome.scanned) look dead"
            log("[Reconcile] ABORT — \(dead.count)/\(outcome.scanned) entries look dead; refusing to prune (data tree may be incomplete)")
            return outcome
        }

        let beginRC = sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        guard beginRC == SQLITE_OK else {
            outcome.aborted = true
            outcome.abortedReason = "BEGIN failed (\(beginRC))"
            log("[Reconcile] ABORT — BEGIN IMMEDIATE failed rc=\(beginRC); nothing pruned")
            return outcome
        }

        var failure: String?
        for entry in dead {
            let removed = deleteRow(db: db, path: entry.path, inode: entry.inode)
            if removed > 0 {
                outcome.pruned += removed
                outcome.prunedPaths.append(entry.path)
            }
        }

        let commitRC = sqlite3_exec(db, "COMMIT", nil, nil, nil)
        if commitRC != SQLITE_OK {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            failure = "COMMIT failed (\(commitRC))"
            outcome.pruned = 0
            outcome.prunedPaths = []
            outcome.aborted = true
            outcome.abortedReason = failure
            log("[Reconcile] ABORT — COMMIT failed rc=\(commitRC); rolled back, nothing pruned")
            return outcome
        }

        let sample = outcome.prunedPaths.prefix(40).joined(separator: ", ")
        let more = outcome.prunedPaths.count > 40 ? " …" : ""
        log("[Reconcile] pruned \(outcome.pruned) dead entries of \(outcome.scanned): \(sample)\(more)")
        return outcome
    }

    // MARK: - 单条自愈（撞上不一致时）

    /// 这条路径在登记表里有、磁盘上没有 → 当场删掉那条登记，返回 true。
    /// 客人命令撞上 File exists / No such file 时走这条路，不必等下次重启。
    static func healIfDead(metaDBPath: String, dataRoot: String,
                           linuxPath: String, log: (String) -> Void = { _ in }) -> Bool {
        guard !shouldSkip(linuxPath), !linuxPath.isEmpty else { return false }
        guard let db = openRW(metaDBPath) else { return false }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT inode FROM paths WHERE path = ?", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { return false }
        bindPath(stmt, 1, linuxPath)
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            sqlite3_finalize(stmt)
            return false
        }
        let inode = sqlite3_column_int64(stmt, 0)
        sqlite3_finalize(stmt)

        // 磁盘上有就别动——只有真死才自愈。
        guard isDeadEntry(linuxPath: linuxPath, dataRoot: dataRoot) else { return false }

        let beginRC = sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        guard beginRC == SQLITE_OK else {
            log("[Reconcile] heal skipped — BEGIN failed rc=\(beginRC) for \(linuxPath)")
            return false
        }
        let removed = deleteRow(db: db, path: linuxPath, inode: inode)
        guard removed > 0 else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return false
        }
        let commitRC = sqlite3_exec(db, "COMMIT", nil, nil, nil)
        guard commitRC == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            log("[Reconcile] heal aborted — COMMIT failed rc=\(commitRC) for \(linuxPath)")
            return false
        }
        log("[Reconcile] healed dead entry \(linuxPath) (registered, missing on disk)")
        return true
    }

    // MARK: - 客人命令撞上不一致的识别

    /// 输出里有没有「登记表跟磁盘打架」的典型症状。
    static func looksLikeDeadEntrySymptom(_ output: String) -> Bool {
        let lower = output.lowercased()
        // busybox 的文案：mkdir: can't create directory 'x': File exists
        //                 rm: can't remove 'x': No such file or directory
        //                 ln: ...: File exists / Not a directory
        let needles = [
            "file exists",
            "no such file or directory",
            "not a directory",
            "directory not empty",
        ]
        return needles.contains { lower.contains($0) }
    }

    /// 从命令的失败输出里直接抓路径。
    ///
    /// busybox 把路径放在单引号里，这是最准的来源——比回头去解析命令本身
    /// 可靠得多（引号、变量、相对路径都不用猜）：
    ///   mkdir: can't create directory '/root/.ssh': File exists
    ///   rm: can't remove '/root/.ssh': No such file or directory
    static func pathsFromSymptomOutput(_ output: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let text = String(line)
            guard looksLikeDeadEntrySymptom(text) else { continue }
            // 只认 `'/…'` 这种「引号紧跟斜杠」的片段。
            // 不能随便配对单引号：busybox 的文案是 `can't`，那个撇号会被当成
            // 开引号，把后面整段吞掉（实测过：一条都抓不出来）。
            var searchStart = text.startIndex
            while let open = text[searchStart...].range(of: "'/") {
                // open.upperBound 已经指向 '/' 之后的那一格——再多 index(after:)
                // 会吃掉路径的第一个字符（曾经真吃过：'/root/.ssh' 变成 '/oot/.ssh'）。
                let pathBodyStart = open.upperBound
                guard let close = text[pathBodyStart...].firstIndex(of: "'") else { break }
                let candidate = "/" + String(text[pathBodyStart..<close])
                if !seen.contains(candidate) {
                    seen.insert(candidate)
                    result.append(candidate)
                }
                searchStart = text.index(after: close)
            }
        }
        return result
    }

    /// 从一条命令里挑出可能要跟登记表核对的路径。
    ///
    /// 故意抓宽一点：多抓几个候选没有代价——`healIfDead` 只对「登记有、磁盘没有」
    /// 的动手，磁盘上真有的路径碰都不碰。抓窄了反而漏掉真死的那条。
    static func candidatePaths(in command: String, workingDirectory: String = "/root") -> [String] {
        var result: [String] = []
        var seen = Set<String>()

        // 按 shell 的空白切，去掉引号和常见重定向符号。
        let tokens = command
            .replacingOccurrences(of: "\"", with: " ")
            .replacingOccurrences(of: "'", with: " ")
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == ";" || $0 == "|" || $0 == "&" })
            .map(String.init)

        func add(_ raw: String) {
            var p = raw.trimmingCharacters(in: .whitespaces)
            // 重定向和管道留下的残渣
            p = p.trimmingCharacters(in: CharacterSet(charactersIn: "<>(){}\\"))
            guard !p.isEmpty, p != "/", !p.hasPrefix("-") else { return }
            // 变量、通配符这些不是路径，跳过
            if p.contains("$") || p.contains("*") || p.contains("?") { return }
            // 裸名字也算：`mkdir foo` 是相对 /root 的路径。宁可多抓几个候选——
            // healIfDead 只对「登记有、磁盘没有」的动手，多抓不会误伤。
            guard !p.isEmpty else { return }
            let absolute: String
            if p.hasPrefix("/") {
                absolute = p
            } else {
                absolute = (workingDirectory as NSString).appendingPathComponent(p)
            }
            // 归一化 .. 和重复斜杠，别把 /root/../etc 当成 /root/etc 之外的东西
            let normalized = (absolute as NSString).standardizingPath
            guard normalized.hasPrefix("/"), !seen.contains(normalized) else { return }
            seen.insert(normalized)
            result.append(normalized)
        }

        for token in tokens {
            add(token)
            // `mkdir a b c` 这类，每个参数都是一个候选
        }
        return result
    }
}
