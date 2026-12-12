// Standalone（CI 里真跑）：
//   swiftc -O -o /tmp/mr ../../iSH/MetaReconcileCore.swift MetaReconcileCoreTests.swift
//   /tmp/mr
//
// 为什么不用 XCTest：CI 的 XCTest bundle 链接不了 device-only 的原生依赖
// （lame/ffmpeg/rclone/ish 只有真机切片），`build-for-testing` 只编译不执行，
// 断言一条都没跑过。这里只依赖 Foundation + SQLite3，编成可执行文件真跑。
//
// 用 @main 而不是顶层语句：swiftc 多文件编译时，顶层代码只允许出现在
// 名为 main.swift 的文件里，而这个名字会跟别的东西撞。
//
// 覆盖三处容易出错的地方：
//   1. 只删「登记有、磁盘没有」的行，真文件一条不动；悬空软链和空目录都保留；
//   2. 事务结果都查：BEGIN 失败 / COMMIT 失败时如实报没清，不谎报计划数；
//   3. 返回值是实际删掉的条数（sqlite3_changes 累加），不是计划数。

import Foundation
import SQLite3

@main
struct MetaReconcileCoreTests {

    static var failures = 0

    static func check(_ label: String, _ actual: Bool, _ expected: Bool = true) {
        if actual == expected { print("  OK \(label)") }
        else { print("  FAIL \(label) — expected \(expected), got \(actual)"); failures += 1 }
    }

    static func checkEq<T: Equatable>(_ label: String, _ actual: T, _ expected: T) {
        if actual == expected { print("  OK \(label)") }
        else { print("  FAIL \(label) — expected \(expected), got \(actual)"); failures += 1 }
    }

    static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    // MARK: - 夹具

    /// 造一份真 meta.db + data/ 树，返回 (metaDBPath, dataRoot)。
    static func makeFixture(_ name: String) -> (meta: String, data: String) {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("meta-reconcile-\(name)-\(UUID().uuidString)", isDirectory: true)
        let data = root.appendingPathComponent("data", isDirectory: true)
        try? FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let meta = root.appendingPathComponent("meta.db").path

        var db: OpaquePointer?
        guard sqlite3_open_v2(meta, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            print("  FAIL cannot create \(meta)")
            failures += 1
            return (meta, data.path)
        }
        sqlite3_exec(db, "CREATE TABLE stats (inode integer primary key, stat blob)", nil, nil, nil)
        sqlite3_exec(db, "CREATE TABLE paths (path blob primary key, inode integer references stats(inode))", nil, nil, nil)
        sqlite3_close(db)
        return (meta, data.path)
    }

    /// 往某份 meta.db 里登记一条路径，返回 inode。`inode` 传 0 时新分配。
    @discardableResult
    static func register(_ meta: String, _ path: String, inode: Int64 = 0) -> Int64 {
        var db: OpaquePointer?
        guard sqlite3_open_v2(meta, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 3000)

        var assigned = inode
        if assigned == 0 {
            var statStmt: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO stats (stat) VALUES (?)", -1, &statStmt, nil)
            let blob = [UInt8](repeating: 0, count: 16)
            sqlite3_bind_blob(statStmt, 1, blob, 16, transient)
            sqlite3_step(statStmt)
            sqlite3_finalize(statStmt)
            assigned = sqlite3_last_insert_rowid(db)
        } else {
            var statStmt: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO stats (inode, stat) VALUES (?, ?)", -1, &statStmt, nil)
            sqlite3_bind_int64(statStmt, 1, assigned)
            let blob = [UInt8](repeating: 0, count: 16)
            sqlite3_bind_blob(statStmt, 2, blob, 16, transient)
            sqlite3_step(statStmt)
            sqlite3_finalize(statStmt)
        }

        var pStmt: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO paths (path, inode) VALUES (?, ?)", -1, &pStmt, nil)
        let bytes = Array(path.utf8)
        sqlite3_bind_blob(pStmt, 1, bytes, Int32(bytes.count), transient)
        sqlite3_bind_int64(pStmt, 2, assigned)
        sqlite3_step(pStmt)
        sqlite3_finalize(pStmt)
        return assigned
    }

    static func isRegistered(_ meta: String, _ path: String) -> Bool {
        var db: OpaquePointer?
        guard sqlite3_open_v2(meta, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return false }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT 1 FROM paths WHERE path = ?", -1, &stmt, nil)
        let bytes = Array(path.utf8)
        sqlite3_bind_blob(stmt, 1, bytes, Int32(bytes.count), transient)
        let found = sqlite3_step(stmt) == SQLITE_ROW
        sqlite3_finalize(stmt)
        return found
    }

    static func statsCount(_ meta: String) -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(meta, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return -1 }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT count(*) FROM stats", -1, &stmt, nil)
        let n = sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : -1
        sqlite3_finalize(stmt)
        return n
    }

    static func makeFile(_ dataRoot: String, _ linuxPath: String) {
        let url = URL(fileURLWithPath: dataRoot).appendingPathComponent(String(linuxPath.dropFirst()))
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8))
    }

    static func makeDirectory(_ dataRoot: String, _ linuxPath: String) {
        let url = URL(fileURLWithPath: dataRoot).appendingPathComponent(String(linuxPath.dropFirst()))
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    // MARK: - 入口

    static func main() {
        print("MetaReconcileCore standalone")

        // [1] 只清真死的，真文件一条不动
        print("\n[1] 只清「登记有、磁盘没有」")
        let (meta, data) = makeFixture("basic")
        makeDirectory(data, "/root")
        makeFile(data, "/etc/passwd")
        register(meta, "/root")
        register(meta, "/etc/passwd")
        register(meta, "/root/.ssh")     // 真机那条：登记了，磁盘上没有
        register(meta, "/gone/deeper")

        var outcome = MetaReconcileCore.reconcile(metaDBPath: meta, dataRoot: data)
        checkEq("扫过的条数", outcome.scanned, 4)
        checkEq("实际删掉 2 条", outcome.pruned, 2)
        check("真实目录的登记还在", isRegistered(meta, "/root"))
        check("真实文件的登记还在", isRegistered(meta, "/etc/passwd"))
        check("死条目 /root/.ssh 已清", !isRegistered(meta, "/root/.ssh"))
        check("死条目 /gone/deeper 已清", !isRegistered(meta, "/gone/deeper"))

        // [2] 悬空软链保留
        print("\n[2] 指向不存在目标的软链要保留")
        makeDirectory(data, "/srv")
        let dangling = URL(fileURLWithPath: data).appendingPathComponent("srv/dangling")
        try? FileManager.default.createSymbolicLink(atPath: dangling.path,
                                                    withDestinationPath: "/nonexistent/target")
        register(meta, "/srv/dangling")
        outcome = MetaReconcileCore.reconcile(metaDBPath: meta, dataRoot: data)
        checkEq("悬空软链不算死条目", outcome.pruned, 0)
        check("悬空软链的登记还在", isRegistered(meta, "/srv/dangling"))

        // [3] 空目录保留
        print("\n[3] 空目录要保留")
        makeDirectory(data, "/var/empty")
        register(meta, "/var/empty")
        outcome = MetaReconcileCore.reconcile(metaDBPath: meta, dataRoot: data)
        checkEq("空目录不算死条目", outcome.pruned, 0)
        check("空目录的登记还在", isRegistered(meta, "/var/empty"))

        // [4] 共享 inode 的 stats 不误删
        print("\n[4] 共享 inode 的 stats 不能删")
        makeDirectory(data, "/hard")
        makeFile(data, "/hard/live")
        let sharedInode: Int64 = 7000
        register(meta, "/hard/live", inode: sharedInode)
        register(meta, "/hard/dead", inode: sharedInode)
        let beforeStats = statsCount(meta)
        outcome = MetaReconcileCore.reconcile(metaDBPath: meta, dataRoot: data)
        checkEq("只删死的那条", outcome.pruned, 1)
        check("活的那条还在", isRegistered(meta, "/hard/live"))
        checkEq("共享 inode 的 stats 行保留", statsCount(meta), beforeStats)

        // [5] 跳过前缀豁免
        print("\n[5] 路由目录 / 挂载点 / resolv.conf 豁免")
        for p in ["/var/minis/offloads/a.txt", "/var/minis/memory/personas/me/SOUL.md",
                  "/proc/self", "/etc/resolv.conf", "/var/minis/mounts/x/y"] {
            register(meta, p)
        }
        outcome = MetaReconcileCore.reconcile(metaDBPath: meta, dataRoot: data)
        checkEq("豁免路径一条都没删", outcome.pruned, 0)
        check("/var/minis/offloads/a.txt 还在", isRegistered(meta, "/var/minis/offloads/a.txt"))
        check("/etc/resolv.conf 还在", isRegistered(meta, "/etc/resolv.conf"))

        // [6] 大半个表对不上 → 整批放弃
        print("\n[6] 超过一半对不上时整批放弃")
        let ab = makeFixture("abort")
        for i in 0..<300 { register(ab.meta, "/missing/\(i)") }
        let abOutcome = MetaReconcileCore.reconcile(metaDBPath: ab.meta, dataRoot: ab.data)
        checkEq("一条都没删", abOutcome.pruned, 0)
        check("标记为整批放弃", abOutcome.aborted)
        check("放弃理由有说明", !(abOutcome.abortedReason ?? "").isEmpty)

        // [7] 返回值是实际条数
        print("\n[7] 返回值是实际删掉的条数，不是计划数")
        let cn = makeFixture("count")
        register(cn.meta, "/only/dead")
        register(cn.meta, "/also/dead")
        register(cn.meta, "/real/one")
        makeDirectory(cn.data, "/real/one")
        let cnOutcome = MetaReconcileCore.reconcile(metaDBPath: cn.meta, dataRoot: cn.data)
        checkEq("删了 2 条", cnOutcome.pruned, 2)
        checkEq("删掉的路径列表长度对得上", cnOutcome.prunedPaths.count, 2)
        check("没有标记放弃", !cnOutcome.aborted)

        // [8] BEGIN 失败 → 如实报没清
        print("\n[8] meta.db 被独占时 BEGIN 失败 → 如实报没清")
        let lk = makeFixture("lock")
        for i in 0..<5 { register(lk.meta, "/lock/dead/\(i)") }
        var lockDB: OpaquePointer?
        sqlite3_open_v2(lk.meta, &lockDB, SQLITE_OPEN_READWRITE, nil)
        // 拿 RESERVED 锁（BEGIN IMMEDIATE）：别的连接还能读，但写事务拿不到锁。
        // 用 EXCLUSIVE 的话连读都读不了，测的就不是「BEGIN 失败」而是「读失败」了。
        sqlite3_exec(lockDB, "BEGIN IMMEDIATE", nil, nil, nil)
        let lkOutcome = MetaReconcileCore.reconcile(metaDBPath: lk.meta, dataRoot: lk.data)
        sqlite3_exec(lockDB, "COMMIT", nil, nil, nil)
        sqlite3_close(lockDB)
        checkEq("锁住时一条都没删", lkOutcome.pruned, 0)
        check("标记为放弃，不谎报清掉了", lkOutcome.aborted)
        check("放弃理由说清了是 BEGIN", (lkOutcome.abortedReason ?? "").contains("BEGIN"))

        // [9] 单条自愈
        print("\n[9] 单条自愈只动真死的")
        let hl = makeFixture("heal")
        makeDirectory(hl.data, "/heal")
        makeDirectory(hl.data, "/heal/ok")   // 磁盘上真的有，才谈得上「不动」
        register(hl.meta, "/heal/ok")
        register(hl.meta, "/heal/dead")
        check("磁盘上有 → 不动",
              MetaReconcileCore.healIfDead(metaDBPath: hl.meta, dataRoot: hl.data, linuxPath: "/heal/ok") == false)
        check("/heal/ok 登记还在", isRegistered(hl.meta, "/heal/ok"))
        check("磁盘上没有 → 当场清掉",
              MetaReconcileCore.healIfDead(metaDBPath: hl.meta, dataRoot: hl.data, linuxPath: "/heal/dead") == true)
        check("/heal/dead 登记已清", !isRegistered(hl.meta, "/heal/dead"))
        check("再自愈一次返回 false（已经干净）",
              MetaReconcileCore.healIfDead(metaDBPath: hl.meta, dataRoot: hl.data, linuxPath: "/heal/dead") == false)

        // [10] 症状识别与路径提取
        print("\n[10] 客人报错识别 + 路径提取")
        check("File exists 认得出",
              MetaReconcileCore.looksLikeDeadEntrySymptom("mkdir: can't create directory '/root/.ssh': File exists"))
        check("No such file 认得出",
              MetaReconcileCore.looksLikeDeadEntrySymptom("rm: can't remove '/root/.ssh': No such file or directory"))
        check("正常输出不误报",
              MetaReconcileCore.looksLikeDeadEntrySymptom("total 0\ndrwxr-xr-x 1 root root 0 .") == false)

        let fromOutput = MetaReconcileCore.pathsFromSymptomOutput(
            "mkdir: can't create directory '/root/.ssh': File exists\n" +
            "rm: can't remove '/var/minis/x': No such file or directory")
        check("从报错里抓到两条路径", fromOutput.count == 2)
        check("抓到 /root/.ssh", fromOutput.contains("/root/.ssh"))
        check("抓到 /var/minis/x", fromOutput.contains("/var/minis/x"))

        let candidates = MetaReconcileCore.candidatePaths(in: "mkdir -p /root/.ssh && rm -rf ./tmp/x")
        check("抓到了绝对路径", candidates.contains("/root/.ssh"))
        check("相对路径按工作目录展开", candidates.contains("/root/tmp/x"))
        check("选项不算路径", candidates.contains("-p") == false)

        print("")
        if failures == 0 {
            print("ALL PASS")
            exit(0)
        } else {
            print("\(failures) FAILURE(S)")
            exit(1)
        }
    }
}
