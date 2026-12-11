import XCTest
import SQLite3
@testable import Minis

/// [T-ish-meta-dead-entry-reconcile] 登记表（meta.db）跟 data/ 实际文件的对账。
///
/// 真机现象：登记表记着 /root/.ssh 存在、磁盘上没了，guest 里建目录报
/// File exists、删报 No such file or directory，模型只能绕路。
/// 这些用例用临时目录造一份真 meta.db + data/ 树，验四件事：
///   1. 只清「登记表有、磁盘没有」的行，真实文件的登记一条不动；
///   2. 孤儿 stats 行跟着清，还被引用的 stats 不动；
///   3. 挂载点软链（data/ 下是 symlink）不算死条目；
///   4. 半个登记表都对不上时整批放弃，一条不删。
final class ISHMetaReconcileTests: XCTestCase {

    private var root: URL!
    private var dataRoot: URL!
    private var metaDBPath: String!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meta-reconcile-\(UUID().uuidString)", isDirectory: true)
        dataRoot = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        metaDBPath = root.appendingPathComponent("meta.db").path
        XCTAssertEqual(sqlite3_open_v2(metaDBPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        XCTAssertEqual(dbExec("CREATE TABLE stats (inode integer primary key, stat blob)"), SQLITE_OK)
        XCTAssertEqual(dbExec("CREATE TABLE paths (path blob primary key, inode integer references stats(inode))"), SQLITE_OK)
    }

    override func tearDownWithError() throws {
        sqlite3_close(db)
        db = nil
        try? FileManager.default.removeItem(at: root)
    }

    private var db: OpaquePointer?

    /// 让 SQLite 自己拷一份 blob。bind 的临时数组出了作用域就没了，
    /// 用默认的 static 语义会读到已释放内存。
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    @discardableResult
    private func dbExec(_ sql: String) -> Int32 {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    /// 登记一条路径；`inode` 传 0 时让 SQLite 自己分配 stats 行。
    private func register(_ path: String, inode: Int64 = 0) {
        let bytes = Array(path.utf8)
        if inode == 0 {
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO stats (stat) VALUES (?)", -1, &stmt, nil)
            sqlite3_bind_blob(stmt, 1, [UInt8](repeating: 0, count: 16), 16, Self.transient)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            let assigned = sqlite3_last_insert_rowid(db)
            var pstmt: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO paths (path, inode) VALUES (?, ?)", -1, &pstmt, nil)
            sqlite3_bind_blob(pstmt, 1, bytes, Int32(bytes.count), Self.transient)
            sqlite3_bind_int64(pstmt, 2, assigned)
            sqlite3_step(pstmt)
            sqlite3_finalize(pstmt)
        } else {
            var pstmt: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO paths (path, inode) VALUES (?, ?)", -1, &pstmt, nil)
            sqlite3_bind_blob(pstmt, 1, bytes, Int32(bytes.count), Self.transient)
            sqlite3_bind_int64(pstmt, 2, inode)
            sqlite3_step(pstmt)
            sqlite3_finalize(pstmt)
        }
    }

    private func makeFile(_ linuxPath: String) throws {
        let url = dataRoot.appendingPathComponent(String(linuxPath.dropFirst()))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8)))
    }

    private func makeDirectory(_ linuxPath: String) throws {
        let url = dataRoot.appendingPathComponent(String(linuxPath.dropFirst()))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// 直接读 meta.db，确认某条路径还在不在登记表里。
    private func isRegistered(_ path: String) -> Bool {
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT 1 FROM paths WHERE path = ?", -1, &stmt, nil), SQLITE_OK)
        let bytes = Array(path.utf8)
        sqlite3_bind_blob(stmt, 1, bytes, Int32(bytes.count), Self.transient)
        let found = sqlite3_step(stmt) == SQLITE_ROW
        sqlite3_finalize(stmt)
        return found
    }

    private func statsCount() -> Int {
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT count(*) FROM stats", -1, &stmt, nil), SQLITE_OK)
        let n = sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : -1
        sqlite3_finalize(stmt)
        return n
    }

    // MARK: - 用例

    func testPrunesDeadEntryAndKeepsRealOnes() throws {
        try makeDirectory("/root")
        try makeFile("/etc/passwd")
        register("/root")
        register("/etc/passwd")
        register("/root/.ssh")     // 登记了，磁盘上没这个目录 —— 真机那条
        register("/gone/deeper")   // 整棵都不在

        let pruned = RootfsManager.shared.reconcileFakefsDeadEntries(metaDBPath: metaDBPath, dataRoot: dataRoot.path)

        XCTAssertEqual(pruned, 2)
        XCTAssertTrue(isRegistered("/root"), "真实目录的登记不许动")
        XCTAssertTrue(isRegistered("/etc/passwd"), "真实文件的登记不许动")
        XCTAssertFalse(isRegistered("/root/.ssh"))
        XCTAssertFalse(isRegistered("/gone/deeper"))
    }

    func testOrphanStatsDroppedButSharedInodeKept() throws {
        try makeDirectory("/root")
        register("/root")
        // 同一个 inode 两条路径：一条死一条活（硬链接场景）
        register("/hard/live", inode: 7)
        register("/hard/dead", inode: 7)
        try makeDirectory("/hard")
        try makeFile("/hard/live")

        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO stats (inode, stat) VALUES (7, ?)", -1, &stmt, nil), SQLITE_OK)
        sqlite3_bind_blob(stmt, 1, [UInt8](repeating: 0, count: 16), 16, Self.transient)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)

        let before = statsCount()
        let pruned = RootfsManager.shared.reconcileFakefsDeadEntries(metaDBPath: metaDBPath, dataRoot: dataRoot.path)

        XCTAssertEqual(pruned, 1)
        XCTAssertFalse(isRegistered("/hard/dead"))
        XCTAssertTrue(isRegistered("/hard/live"))
        XCTAssertEqual(statsCount(), before, "共享 inode 的 stats 行还在被引用，不能删")
    }

    func testSymlinkIsNotDead() throws {
        // data/ 下的软链：链本身在就算存在，不能跟着目标判。
        // 目标在别的卷、或此刻读不到，跟随会误判成死条目。
        let hostDir = root.appendingPathComponent("host-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: hostDir, withIntermediateDirectories: true)
        try makeDirectory("/srv")
        let link = dataRoot.appendingPathComponent("srv/host")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: hostDir)
        register("/srv/host")

        let pruned = RootfsManager.shared.reconcileFakefsDeadEntries(metaDBPath: metaDBPath, dataRoot: dataRoot.path)
        XCTAssertEqual(pruned, 0)
        XCTAssertTrue(isRegistered("/srv/host"))
    }

    func testDanglingSymlinkIsKept() throws {
        // 指向不存在目标的软链：lstat 成功就算存在。悬空软链在 guest 里照样
        // stat 得到（只是读内容失败），不是「登记有、磁盘没有」，不能清。
        try makeDirectory("/srv")
        let link = dataRoot.appendingPathComponent("srv/dangling")
        try FileManager.default.createSymbolicLink(atPath: link.path,
                                                   withDestinationPath: "/nonexistent/target")
        register("/srv/dangling")

        let pruned = RootfsManager.shared.reconcileFakefsDeadEntries(metaDBPath: metaDBPath, dataRoot: dataRoot.path)
        XCTAssertEqual(pruned, 0, "悬空软链不是死条目")
        XCTAssertTrue(isRegistered("/srv/dangling"))
    }

    func testEmptyDirectoryIsKept() throws {
        // 空目录磁盘上有，登记就该留。真机上的死条目是「磁盘上没有」，
        // 不是「里面没东西」——这两件事不能混。
        try makeDirectory("/var/empty")
        register("/var/empty")

        let pruned = RootfsManager.shared.reconcileFakefsDeadEntries(metaDBPath: metaDBPath, dataRoot: dataRoot.path)
        XCTAssertEqual(pruned, 0, "空目录不是死条目")
        XCTAssertTrue(isRegistered("/var/empty"))
    }

    func testRouterBucketsAreExempt() throws {
        // 会话级目录由 MinisFsRouter 在翻译层指向 host 目录，data/ 下没有实体，
        // 不能当死条目清掉
        for p in ["/var/minis/offloads", "/var/minis/attachments",
                  "/var/minis/workspace", "/var/minis/browser",
                  "/var/minis/offloads/a.txt"] {
            register(p)
        }
        let pruned = RootfsManager.shared.reconcileFakefsDeadEntries(metaDBPath: metaDBPath, dataRoot: dataRoot.path)
        XCTAssertEqual(pruned, 0)
        XCTAssertTrue(isRegistered("/var/minis/offloads/a.txt"))
    }

    func testAbortsWhenMostEntriesLookDead() throws {
        // data/ 装了一半的极端情况：不能把整个登记表清空
        for i in 0..<300 { register("/missing/\(i)") }
        let pruned = RootfsManager.shared.reconcileFakefsDeadEntries(metaDBPath: metaDBPath, dataRoot: dataRoot.path)
        XCTAssertEqual(pruned, 0, "超过一半对不上时必须整批放弃")
        XCTAssertTrue(isRegistered("/missing/0"))
    }

    func testMissingMetaDBOrDataIsNoOp() {
        let pruned = RootfsManager.shared.reconcileFakefsDeadEntries(
            metaDBPath: root.appendingPathComponent("nope.db").path,
            dataRoot: dataRoot.path)
        XCTAssertEqual(pruned, 0)
    }

    func testSingleEntryHealHelper() throws {
        try makeDirectory("/root")
        XCTAssertFalse(RootfsManager.isDeadMetaEntry(linuxPath: "/root", dataRoot: dataRoot.path))
        XCTAssertTrue(RootfsManager.isDeadMetaEntry(linuxPath: "/root/.ssh", dataRoot: dataRoot.path))
        // 跳过前缀永远不算死条目
        XCTAssertFalse(RootfsManager.isDeadMetaEntry(linuxPath: "/var/minis/offloads/x", dataRoot: dataRoot.path))
        XCTAssertFalse(RootfsManager.isDeadMetaEntry(linuxPath: "/proc/self", dataRoot: dataRoot.path))
    }
}
