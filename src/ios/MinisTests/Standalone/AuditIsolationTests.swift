import Foundation

// MARK: - 审计账本按人隔离 + 密钥绕法的断言（CI 里真跑）
//
// 为什么单独一个可执行文件：XCTest 那份在 CI 里只编译不执行（原生依赖只有
// 真机切片，模拟器链接不了）。这两件事都跟记忆隔离有关，必须真跑。
//
// 覆盖：
//   1. 两个人设各记一条，各自只能读到自己的；
//   2. persona id 里的 `..`、`/` 不能越出自己目录；
//   3. 认不出人设的记录进隔离区，不进任何人的账本；
//   4. 旧全局账本迁移：查得到人设的迁过去，查不到的封存，不发给任何人；
//   5. 密钥规则的绕法：命令替换、反引号、管道后段读、dd、mv。

@main
struct AuditIsolationTests {

    static var failures = 0

    static func check(_ name: String, _ condition: Bool) {
        if condition { print("  OK \(name)") }
        else { print("  FAIL \(name)"); failures += 1 }
    }

    /// 三档判定的比较：`deny`/`ask` 带关联值，不能直接和枚举做等值比较。
    enum Kind: String { case allow, ask, deny }

    static func kind(_ d: ShellPolicyDecision) -> Kind {
        switch d {
        case .allow: return .allow
        case .ask: return .ask
        case .deny: return .deny
        }
    }

    static func checkEq<T: Equatable>(_ name: String, _ a: T, _ b: T) {
        if a == b { print("  OK \(name)") }
        else { print("  FAIL \(name) — expected \(b), got \(a)"); failures += 1 }
    }

    // MARK: - 夹具

    static func makeBase(_ name: String) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("audit-iso-\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func append(_ url: URL, _ line: String) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    static func readLines(_ url: URL) -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    // MARK: - 入口

    static func main() {
        print("Audit isolation standalone")
        let month = "2026-12"

        // [1] 两个人设各一条，各自只读到自己的
        print("\n[1] 两个人设互不可见")
        let b1 = makeBase("two")
        let aliceURL = ShellAuditStoreCore.fileURL(base: b1, personaId: "alice", month: month)
        let bobURL = ShellAuditStoreCore.fileURL(base: b1, personaId: "bob", month: month)
        check("两个人的路径不同", aliceURL.path != bobURL.path)
        check("alice 路径里有自己的 id", aliceURL.path.contains("/alice/"))
        check("bob 路径里有自己的 id", bobURL.path.contains("/bob/"))

        append(aliceURL, #"{"persona":"alice","command":"ls /home/alice"}"#)
        append(bobURL, #"{"persona":"bob","command":"ls /home/bob"}"#)

        let aliceLines = readLines(aliceURL)
        let bobLines = readLines(bobURL)
        checkEq("alice 只有一条", aliceLines.count, 1)
        checkEq("bob 只有一条", bobLines.count, 1)
        check("alice 读不到 bob 的命令", !aliceLines.joined().contains("/home/bob"))
        check("bob 读不到 alice 的命令", !bobLines.joined().contains("/home/alice"))

        // [2] persona id 不能越出自己目录
        print("\n[2] 恶意 persona id 不能越级")
        checkEq("`..` 进隔离区",
                ShellAuditStoreCore.sanitizePersonaId(".."), ShellAuditStoreCore.quarantinePersonaId)
        checkEq("`.` 进隔离区",
                ShellAuditStoreCore.sanitizePersonaId("."), ShellAuditStoreCore.quarantinePersonaId)
        checkEq("含 `/` 的进隔离区",
                ShellAuditStoreCore.sanitizePersonaId("../me"), ShellAuditStoreCore.quarantinePersonaId)
        checkEq("含 `..` 的进隔离区",
                ShellAuditStoreCore.sanitizePersonaId("a..b"), ShellAuditStoreCore.quarantinePersonaId)
        checkEq("空串进隔离区",
                ShellAuditStoreCore.sanitizePersonaId(""), ShellAuditStoreCore.quarantinePersonaId)
        checkEq("nil 进隔离区",
                ShellAuditStoreCore.sanitizePersonaId(nil), ShellAuditStoreCore.quarantinePersonaId)
        let evil = ShellAuditStoreCore.fileURL(base: b1, personaId: "../me", month: month)
        check("恶意 id 的文件落在隔离区里，不在 shell-audit 根上",
              evil.path.contains("/\(ShellAuditStoreCore.quarantinePersonaId)/"))
        check("正常 UUID 原样保留",
              ShellAuditStoreCore.sanitizePersonaId("A1B2-C3D4_e5") == "A1B2-C3D4_e5")

        // [3] 认不出人设 → 隔离区，不进任何人的账本
        print("\n[3] 认不出人设的记录不进任何人的账本")
        let b3 = makeBase("quarantine")
        let routed = ShellAuditStoreCore.routeLine(#"{"session":"s-unknown","command":"cat secret"}"#,
                                                  lookup: { _ in nil })
        checkEq("落进隔离区", routed.personaId, ShellAuditStoreCore.quarantinePersonaId)
        let someone = ShellAuditStoreCore.fileURL(base: b3, personaId: "alice", month: month)
        check("alice 的账本没被写", readLines(someone).isEmpty)

        // [4] 旧账迁移
        print("\n[4] 旧全局账本按人拆开")
        let b4 = makeBase("migrate")
        let auditRoot = b4.appendingPathComponent("shell-audit", isDirectory: true)
        try? FileManager.default.createDirectory(at: auditRoot, withIntermediateDirectories: true)
        let legacy = auditRoot.appendingPathComponent("\(month).jsonl")
        // 三条：两条能查到人设，一条查不到
        append(legacy, #"{"session":"s-a","command":"cmd-a","decision":"executed"}"#)
        append(legacy, #"{"session":"s-b","command":"cmd-b","decision":"executed"}"#)
        append(legacy, #"{"session":"s-gone","command":"cmd-orphan","decision":"executed"}"#)

        let result = ShellAuditStoreCore.migrateLegacyFlatFiles(base: b4, lookup: { sid in
            switch sid {
            case "s-a": return "alice"
            case "s-b": return "bob"
            default: return nil
            }
        })
        checkEq("迁走 2 条", result.moved, 2)
        checkEq("封存 1 条", result.sealed, 1)
        checkEq("涉及 2 个人设", result.personas.count, 2)
        check("旧文件已删", !FileManager.default.fileExists(atPath: legacy.path))

        let migratedAlice = readLines(ShellAuditStoreCore.fileURL(base: b4, personaId: "alice", month: month))
        let migratedBob = readLines(ShellAuditStoreCore.fileURL(base: b4, personaId: "bob", month: month))
        checkEq("alice 拿到 1 条", migratedAlice.count, 1)
        checkEq("bob 拿到 1 条", migratedBob.count, 1)
        check("alice 拿到的是自己的", migratedAlice.joined().contains("cmd-a"))
        check("bob 拿到的是自己的", migratedBob.joined().contains("cmd-b"))
        check("alice 没拿到别人的", !migratedAlice.joined().contains("cmd-b"))
        check("迁移后补上了 persona 字段", migratedAlice.joined().contains("\"persona\""))

        // 查不到人设的那条：封存，不在任何人的账本里
        let sealedURL = ShellAuditStoreCore.personaDirectory(base: b4,
                                                             personaId: ShellAuditStoreCore.quarantinePersonaId)
            .appendingPathComponent(ShellAuditStoreCore.legacySealedFileName)
        let sealed = readLines(sealedURL)
        checkEq("封存 1 条", sealed.count, 1)
        check("封存的是查不到人设的那条", sealed.joined().contains("cmd-orphan"))
        check("alice 账本里没有孤儿", !migratedAlice.joined().contains("cmd-orphan"))
        check("bob 账本里没有孤儿", !migratedBob.joined().contains("cmd-orphan"))

        // [5] 重复迁移是幂等的（旧文件已经没了）
        print("\n[5] 再迁一次不重复记账")
        let again = ShellAuditStoreCore.migrateLegacyFlatFiles(base: b4, lookup: { _ in "alice" })
        checkEq("没有新迁的", again.moved, 0)
        checkEq("alice 账本还是 1 条",
                readLines(ShellAuditStoreCore.fileURL(base: b4, personaId: "alice", month: month)).count, 1)

        // [6] 密钥规则绕法（复合命令）
        print("\n[6] 密钥规则绕法")
        // 单段
        checkEq("直接读被拦", kind(ShellCommandPolicy.evaluate("cat .env")), .deny)
        checkEq("命令替换被拦", kind(ShellCommandPolicy.evaluate("echo $(cat .env)")), .deny)
        checkEq("反引号被拦", kind(ShellCommandPolicy.evaluate("echo `cat .env`")), .deny)
        checkEq("管道后段读被拦", kind(ShellCommandPolicy.evaluate("echo hi | cat .env")), .deny)
        checkEq("dd 读被拦", kind(ShellCommandPolicy.evaluate("dd if=.env of=/tmp/x")), .deny)
        checkEq("mv 改名被拦", kind(ShellCommandPolicy.evaluate("mv .env .env.bak")), .deny)
        // 分号
        checkEq("分号复合被拦", kind(ShellCommandPolicy.evaluate("echo hi; cat .env")), .deny)
        checkEq("分号三段被拦", kind(ShellCommandPolicy.evaluate("cat /tmp/a; echo b; cat .env")), .deny)
        // 与/或
        checkEq("&& 复合被拦", kind(ShellCommandPolicy.evaluate("echo hi && cat .env")), .deny)
        checkEq("|| 复合被拦", kind(ShellCommandPolicy.evaluate("true || cat .env")), .deny)
        checkEq("&& 后 mv 被拦", kind(ShellCommandPolicy.evaluate("true && mv .env x")), .deny)
        // 换行
        checkEq("换行复合被拦", kind(ShellCommandPolicy.evaluate("echo hi\ncat .env")), .deny)
        // 模糊前缀同病
        checkEq("rm 后接读被拦", kind(ShellCommandPolicy.evaluate("rm x; cat .env")), .deny)
        // 进程替换与输入重定向
        checkEq("进程替换被拦", kind(ShellCommandPolicy.evaluate("echo <(cat .env)")), .deny)
        checkEq("输入重定向被拦", kind(ShellCommandPolicy.evaluate("tee x < .env")), .deny)
        checkEq("输入重定向到临时文件被拦", kind(ShellCommandPolicy.evaluate("tee /tmp/node_env < .env")), .deny)
        // 正常读写不能误伤
        checkEq("普通写入仍放行", kind(ShellCommandPolicy.evaluate("echo 'A=1' > .env")), .allow)
        checkEq("printf 写入仍放行", kind(ShellCommandPolicy.evaluate("printf 'A=1' > .env")), .allow)
        checkEq("cat > 写入仍放行", kind(ShellCommandPolicy.evaluate("cat > .env")), .allow)
        checkEq("写入接正常命令仍放行", kind(ShellCommandPolicy.evaluate("echo 'A=1' > .env && echo ok")), .allow)
        checkEq("重定向到 devnull 仍放行", kind(ShellCommandPolicy.evaluate("cat > .env < /dev/null")), .allow)
        checkEq("chmod 仍放行", kind(ShellCommandPolicy.evaluate("chmod 600 ~/.ssh/id_rsa")), .allow)
        checkEq("rm .env 仍放行", kind(ShellCommandPolicy.evaluate("rm .env")), .allow)
        checkEq("普通命令仍放行", kind(ShellCommandPolicy.evaluate("echo done")), .allow)

        // [7] 旧账迁移幂等 + 无 session 行也封存
        print("\n[7] 迁移幂等 与 无 session 行封存")
        let b7 = makeBase("idem")
        let audit7 = b7.appendingPathComponent("shell-audit", isDirectory: true)
        try? FileManager.default.createDirectory(at: audit7, withIntermediateDirectories: true)
        let legacy7 = audit7.appendingPathComponent("\(month).jsonl")
        append(legacy7, #"{"session":"s-a","command":"cmd-a1"}"#)
        append(legacy7, #"{"command":"cmd-no-session"}"#)
        let first = ShellAuditStoreCore.migrateLegacyFlatFiles(base: b7, lookup: { _ in "alice" })
        checkEq("第一次迁 1 条", first.moved, 1)
        checkEq("无 session 行封存 1 条", first.sealed, 1)
        check("旧文件删了", !FileManager.default.fileExists(atPath: legacy7.path))

        // 再造一份同样的旧文件（模拟上次写失败没删），重迁不能重复记账
        append(legacy7, #"{"session":"s-a","command":"cmd-a1"}"#)
        let second = ShellAuditStoreCore.migrateLegacyFlatFiles(base: b7, lookup: { _ in "alice" })
        checkEq("重迁不再追加（幂等）", second.moved, 0)
        let aliceAfter = readLines(ShellAuditStoreCore.fileURL(base: b7, personaId: "alice", month: month))
        checkEq("alice 账本还是 1 条", aliceAfter.count, 1)
        check("旧文件第二次也删了", !FileManager.default.fileExists(atPath: legacy7.path))

        // 全是无 session 行的旧文件：必须封存，不能永远平铺在根下
        let b8 = makeBase("nosession")
        let audit8 = b8.appendingPathComponent("shell-audit", isDirectory: true)
        try? FileManager.default.createDirectory(at: audit8, withIntermediateDirectories: true)
        let legacy8 = audit8.appendingPathComponent("\(month).jsonl")
        append(legacy8, #"{"command":"orphan-1"}"#)
        append(legacy8, #"{"command":"orphan-2"}"#)
        let r8 = ShellAuditStoreCore.migrateLegacyFlatFiles(base: b8, lookup: { _ in nil })
        checkEq("两条都封存", r8.sealed, 2)
        checkEq("没有一条迁进人设", r8.moved, 0)
        check("平铺的旧文件已删", !FileManager.default.fileExists(atPath: legacy8.path))
        let sealed8 = readLines(ShellAuditStoreCore.personaDirectory(base: b8,
                                                                    personaId: ShellAuditStoreCore.quarantinePersonaId)
            .appendingPathComponent(ShellAuditStoreCore.legacySealedFileName))
        checkEq("封存文件里有 2 条", sealed8.count, 2)
        check("封存行带无归属标记", sealed8.allSatisfy { $0.contains(ShellAuditStoreCore.quarantinePersonaId) })

        // [8] 崩溃报告按人过滤：nil 只导出无归属的
        print("\n[8] 崩溃报告导出过滤")
        let entries = [
            ShellCommandEntry(index: 0, startedAt: Date(), command: "alice-cmd",
                              sessionId: "s1", personaId: "alice"),
            ShellCommandEntry(index: 1, startedAt: Date(), command: "bob-cmd",
                              sessionId: "s2", personaId: "bob"),
            ShellCommandEntry(index: 2, startedAt: Date(), command: "orphan-cmd",
                              sessionId: "s3", personaId: nil),
        ]
        let aliceOnly = ShellCommandEntryFilter.byPersona(entries, personaId: "alice")
        checkEq("alice 只拿到 1 条", aliceOnly.count, 1)
        check("alice 拿到的是自己的", aliceOnly.first?.command == "alice-cmd")
        let bobOnly = ShellCommandEntryFilter.byPersona(entries, personaId: "bob")
        checkEq("bob 只拿到 1 条", bobOnly.count, 1)
        check("bob 拿到的是自己的", bobOnly.first?.command == "bob-cmd")
        // 关键：nil 不能返回全部
        let nilOnly = ShellCommandEntryFilter.byPersona(entries, personaId: nil)
        checkEq("nil 只拿到无归属那 1 条", nilOnly.count, 1)
        check("nil 拿到的是无归属的那条", nilOnly.first?.command == "orphan-cmd")
        check("nil 没带出 alice 的命令", !nilOnly.contains { $0.command == "alice-cmd" })
        check("nil 没带出 bob 的命令", !nilOnly.contains { $0.command == "bob-cmd" })

        print("")
        if failures == 0 { print("ALL PASS"); exit(0) }
        print("\(failures) FAILURE(S)"); exit(1)
    }
}
