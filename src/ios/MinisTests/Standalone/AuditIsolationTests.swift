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

        let result = ShellAuditStoreCore.migrateLegacyEntry(base: b4, lookup: { sid in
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
        let again = ShellAuditStoreCore.migrateLegacyEntry(base: b4, lookup: { _ in "alice" })
        checkEq("没有新迁的", again.moved, 0)
        checkEq("alice 账本还是 1 条",
                readLines(ShellAuditStoreCore.fileURL(base: b4, personaId: "alice", month: month)).count, 1)

        // [6] 密钥规则：默认拒绝
        print("\n[6] 密钥规则绕法")
        // 黑名单补不完的那几类，现在都靠「出现密钥名就默认拦」
        checkEq("通配 .e* 被拦", kind(ShellCommandPolicy.evaluate("cat .e*")), .deny)
        checkEq("通配 *.pem 被拦", kind(ShellCommandPolicy.evaluate("cat *.pem")), .deny)
        checkEq("通配 id_* 被拦", kind(ShellCommandPolicy.evaluate("head -3 id_*")), .deny)
        checkEq("变量间接被拦", kind(ShellCommandPolicy.evaluate("f=.env; cat $f")), .deny)
        checkEq("export 变量间接被拦", kind(ShellCommandPolicy.evaluate("export K=.env; echo $K")), .deny)
        checkEq("xargs 管道被拦", kind(ShellCommandPolicy.evaluate("echo .env | xargs cat")), .deny)
        checkEq("ln 改名后读被拦", kind(ShellCommandPolicy.evaluate("ln .env x && cat x")), .deny)
        checkEq("node -e 被拦", kind(ShellCommandPolicy.evaluate(#"node -e "require('fs').readFileSync('.env')""#)), .deny)
        checkEq("python3 -c 被拦", kind(ShellCommandPolicy.evaluate(#"python3 -c "print(open('.env').read())""#)), .deny)
        checkEq("perl -e 被拦", kind(ShellCommandPolicy.evaluate("perl -e 'print `cat .env`'")), .deny)
        checkEq("jq 读被拦", kind(ShellCommandPolicy.evaluate("jq . secrets.json")), .deny)
        checkEq("base32 被拦", kind(ShellCommandPolicy.evaluate("base32 .env")), .deny)
        checkEq("source 被拦", kind(ShellCommandPolicy.evaluate("source .env")), .deny)
        checkEq("点号 source 被拦", kind(ShellCommandPolicy.evaluate(". .env")), .deny)
        // 复合命令
        checkEq("分号复合被拦", kind(ShellCommandPolicy.evaluate("echo hi; cat .env")), .deny)
        checkEq("&& 复合被拦", kind(ShellCommandPolicy.evaluate("echo hi && cat .env")), .deny)
        checkEq("|| 复合被拦", kind(ShellCommandPolicy.evaluate("true || cat .env")), .deny)
        checkEq("换行复合被拦", kind(ShellCommandPolicy.evaluate("echo hi\ncat .env")), .deny)
        checkEq("模糊前缀被拦", kind(ShellCommandPolicy.evaluate("rm x; cat .env")), .deny)
        checkEq("&& 后 mv 被拦", kind(ShellCommandPolicy.evaluate("true && mv .env x")), .deny)
        checkEq("进程替换被拦", kind(ShellCommandPolicy.evaluate("echo <(cat .env)")), .deny)
        checkEq("输入重定向被拦", kind(ShellCommandPolicy.evaluate("tee x < .env")), .deny)
        // 老的那批
        checkEq("直接读被拦", kind(ShellCommandPolicy.evaluate("cat .env")), .deny)
        checkEq("命令替换被拦", kind(ShellCommandPolicy.evaluate("echo $(cat .env)")), .deny)
        checkEq("反引号被拦", kind(ShellCommandPolicy.evaluate("echo `cat .env`")), .deny)
        checkEq("管道后段读被拦", kind(ShellCommandPolicy.evaluate("echo hi | cat .env")), .deny)
        checkEq("dd 读被拦", kind(ShellCommandPolicy.evaluate("dd if=.env of=/tmp/x")), .deny)
        checkEq("mv 改名被拦", kind(ShellCommandPolicy.evaluate("mv .env .env.bak")), .deny)
        checkEq("grep 读被拦", kind(ShellCommandPolicy.evaluate("grep FOO .env")), .deny)
        checkEq("cp 读被拦", kind(ShellCommandPolicy.evaluate("cp .env /tmp/x")), .deny)
        // [P1] 后缀展开 / 花括号 / 拼接 / 分段赋值
        checkEq("${IFS} 后缀被拦", kind(ShellCommandPolicy.evaluate("cat .env${IFS}")), .deny)
        checkEq("花括号展开被拦", kind(ShellCommandPolicy.evaluate("cat .{env,txt}")), .deny)
        checkEq("命令拼接被拦", kind(ShellCommandPolicy.evaluate("cat $(echo .e)nv")), .deny)
        checkEq("分段赋值拼名被拦", kind(ShellCommandPolicy.evaluate("f=.e; f=${f}nv; cat $f")), .deny)

        // [本轮] 反斜杠转义 / += 拼接 / 样板备份
        checkEq("反斜杠转义被拦", kind(ShellCommandPolicy.evaluate(#"cat \.env"#)), .deny)
        checkEq("反斜杠插进名字被拦", kind(ShellCommandPolicy.evaluate(#"cat .e\nv"#)), .deny)
        checkEq("+= 拼接被拦", kind(ShellCommandPolicy.evaluate("f=.e; f+=nv; cat $f")), .deny)
        checkEq("别名带反斜杠被拦", kind(ShellCommandPolicy.evaluate(#"f=\.env; cat $f"#)), .deny)
        checkEq("+= 片段带反斜杠被拦", kind(ShellCommandPolicy.evaluate(#"f=.e; f+=\nv; cat $f"#)), .deny)
        checkEq("样板备份仍拦", kind(ShellCommandPolicy.evaluate("cat .env.example.bak")), .deny)
        checkEq("sample 备份仍拦", kind(ShellCommandPolicy.evaluate("cat .env.sample.bak")), .deny)

        // 正常干活不能误伤
        checkEq("普通写入仍放行", kind(ShellCommandPolicy.evaluate("echo 'A=1' > .env")), .allow)
        checkEq("printf 写入仍放行", kind(ShellCommandPolicy.evaluate("printf 'A=1' > .env")), .allow)
        checkEq("cat > 写入仍放行", kind(ShellCommandPolicy.evaluate("cat > .env")), .allow)
        checkEq("写入接正常命令仍放行", kind(ShellCommandPolicy.evaluate("echo 'A=1' > .env && echo ok")), .allow)
        checkEq("重定向到 devnull 仍放行", kind(ShellCommandPolicy.evaluate("cat > .env < /dev/null")), .allow)
        checkEq("rm .env 仍放行", kind(ShellCommandPolicy.evaluate("rm .env")), .allow)
        checkEq("chmod .env 仍放行", kind(ShellCommandPolicy.evaluate("chmod 600 .env")), .allow)
        checkEq("chmod id_rsa 仍放行", kind(ShellCommandPolicy.evaluate("chmod 600 ~/.ssh/id_rsa")), .allow)
        // [一起听 1127 打回] 一起听数据目录的删改：先问，她点头才跑
        checkEq("rm 一起听数据 → ask", kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/together/state.json")), .ask)
        checkEq("改写一起听数据 → ask", kind(ShellCommandPolicy.evaluate("echo x > /var/minis/shared/together/state.json")), .ask)
        checkEq("mv 一起听曲库 → ask", kind(ShellCommandPolicy.evaluate("mv /var/minis/shared/music/a.mp3 /tmp/a.mp3")), .ask)
        checkEq("一起听目录不带写动作 → allow", kind(ShellCommandPolicy.evaluate("ls /var/minis/shared/together/")), .allow)
        // [1131 打回 2] 旁路：cp 覆盖、find -delete、dd、install、ln -sf、
        // cd 进目录后删相对路径，全都要先问
        checkEq("cp 覆盖一起听数据 → ask",
                kind(ShellCommandPolicy.evaluate("cp /tmp/state.json /var/minis/shared/together/state.json")), .ask)
        checkEq("find -delete → ask",
                kind(ShellCommandPolicy.evaluate("find /var/minis/shared/music -name '*.mp3' -delete")), .ask)
        checkEq("dd 写一起听数据 → ask",
                kind(ShellCommandPolicy.evaluate("dd if=/tmp/x of=/var/minis/shared/together/state.json")), .ask)
        checkEq("install 覆盖 → ask",
                kind(ShellCommandPolicy.evaluate("install -m 644 /tmp/x /var/minis/shared/together/state.json")), .ask)
        checkEq("ln -sf 覆盖 → ask",
                kind(ShellCommandPolicy.evaluate("ln -sf /tmp/x /var/minis/shared/together/state.json")), .ask)
        checkEq("cd 进目录后删相对路径 → ask",
                kind(ShellCommandPolicy.evaluate("cd /var/minis/shared/together && rm state.json")), .ask)
        // [1137] cd 到 shared 再相对删 / curl 落盘覆盖 / 脚本删，全先问
        checkEq("cd shared 相对删 → ask",
                kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && rm together/state.json")), .ask)
        checkEq("curl -o 覆盖一起听数据 → ask",
                kind(ShellCommandPolicy.evaluate("curl -o /var/minis/shared/together/state.json https://example.com/x")), .ask)
        checkEq("wget -O 覆盖一起听数据 → ask",
                kind(ShellCommandPolicy.evaluate("wget -O /var/minis/shared/music/a.mp3 https://example.com/a")), .ask)
        checkEq("python os.remove 一起听数据 → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import os; os.remove('/var/minis/shared/together/state.json')\"")), .ask)
        checkEq("python shutil.rmtree 一起听目录 → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import shutil; shutil.rmtree('/var/minis/shared/together')\"")), .ask)
        checkEq("变量带路径删 → ask",
                kind(ShellCommandPolicy.evaluate("D=/var/minis/shared/together; rm $D/state.json")), .ask)
        checkEq("反斜杠拼路径删 → ask",
                kind(ShellCommandPolicy.evaluate(#"rm /var/minis/shared/tog\ether/state.json"#)), .ask)
        checkEq("通配缩写删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/tog*/state.json")), .ask)
        checkEq("先软链再删 → ask",
                kind(ShellCommandPolicy.evaluate("ln -s /var/minis/shared/together /tmp/t && rm /tmp/t/state.json")), .ask)
        // [审计二轮] 拼名/通配/ANSI-C/解压/转码/脚本改名复制，全先问
        checkEq("通配单字删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/t?gether/state.json")), .ask)
        checkEq("花括号拼名删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/tog{ether,x}/state.json")), .ask)
        checkEq("变量拼名删 → ask",
                kind(ShellCommandPolicy.evaluate("A=tog; B=ether; rm /var/minis/shared/$A$B/state.json")), .ask)
        checkEq("ANSI-C 十六进制拼名删 → ask",
                kind(ShellCommandPolicy.evaluate(#"rm /var/minis/shared/$'tog\x65ther'/state.json"#)), .ask)
        checkEq("ANSI-C 八进制拼名删 → ask",
                kind(ShellCommandPolicy.evaluate(#"rm /var/minis/shared/$'\164ogether'/state.json"#)), .ask)
        checkEq("tar 解包覆盖 → ask",
                kind(ShellCommandPolicy.evaluate("tar -xf /tmp/x.tar -C /var/minis/shared/together")), .ask)
        checkEq("unzip 覆盖 → ask",
                kind(ShellCommandPolicy.evaluate("unzip -o /tmp/x.zip -d /var/minis/shared/music")), .ask)
        checkEq("ffmpeg 输出覆盖 → ask",
                kind(ShellCommandPolicy.evaluate("ffmpeg -y -i /tmp/a.mp3 /var/minis/shared/music/a.mp3")), .ask)
        checkEq("gzip 压一起听文件 → ask",
                kind(ShellCommandPolicy.evaluate("gzip /var/minis/shared/together/state.json")), .ask)
        checkEq("sed -e 后置 -i → ask",
                kind(ShellCommandPolicy.evaluate("sed -e s/a/b/ -i /var/minis/shared/together/state.json")), .ask)
        checkEq("python os.rename → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import os; os.rename('/tmp/x','/var/minis/shared/together/state.json')\"")), .ask)
        checkEq("python shutil.copy → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import shutil; shutil.copy('/tmp/x','/var/minis/shared/music/a.mp3')\"")), .ask)
        checkEq("python shutil.move → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import shutil; shutil.move('/var/minis/shared/music/a.mp3','/tmp/a.mp3')\"")), .ask)
        // [审计三轮] 花括号第二支/通配拼名/变量默认值/命令替换/脚本解压
        checkEq("花括号第二支拼名删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/tog{x,ether}/state.json")), .ask)
        checkEq("通配 to*ether 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/to*ether/state.json")), .ask)
        checkEq("通配 t*her 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/t*her/state.json")), .ask)
        checkEq("通配 musi* 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/musi*/a.mp3")), .ask)
        checkEq("变量默认值拼名删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/${A:-tog}ether/state.json")), .ask)
        checkEq("变量默认值短形删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/${A-tog}ether/state.json")), .ask)
        checkEq("命令替换拼名删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/$(echo tog)ether/state.json")), .ask)
        checkEq("反引号拼名删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/`echo tog`ether/state.json")), .ask)
        checkEq("python zipfile 解压覆盖 → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import zipfile; zipfile.ZipFile('/tmp/x.zip').extractall('/var/minis/shared/together')\"")), .ask)
        checkEq("python tarfile 解压覆盖 → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import tarfile; tarfile.open('/tmp/x.tar').extractall('/var/minis/shared/music')\"")), .ask)
        checkEq("python unpack_archive 覆盖 → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import shutil; shutil.unpack_archive('/tmp/x.zip','/var/minis/shared/together')\"")), .ask)
        checkEq("只读通配拼名仍放行",
                kind(ShellCommandPolicy.evaluate("ls /var/minis/shared/to*ether/")), .allow)
        checkEq("只读命令替换拼名仍放行",
                kind(ShellCommandPolicy.evaluate("cat /var/minis/shared/$(echo tog)ether/state.json")), .allow)
        // [展开构造形] 目标路径带展开/通配构造且挨着 shared/together/music，
        // 展开后指向哪看不见，先问；构造在别的地盘不误伤
        checkEq("变量截取拼名删 → ask",
                kind(ShellCommandPolicy.evaluate("A=xtogether; rm /var/minis/shared/${A:1}/state.json")), .ask)
        checkEq("命令替换拼名删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/$(echo together)/state.json")), .ask)
        checkEq("反引号拼名删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/`echo together`/state.json")), .ask)
        checkEq("shared 下 t* 单字母通配删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/t*/state.json")), .ask)
        checkEq("shared 下 m* 单字母通配删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/m*/a.mp3")), .ask)
        checkEq("cd shared 后 t* 删 → ask",
                kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && rm t*/state.json")), .ask)
        checkEq("cd shared 后变量截取删 → ask",
                kind(ShellCommandPolicy.evaluate("A=xtogether; cd /var/minis/shared && rm ${A:1}/state.json")), .ask)
        checkEq("花括号真支不在第一支 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/tog{x,ether}/state.json")), .ask)
        checkEq("花括号填充超过 16 支 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/tog{" + String(repeating: "x,", count: 20) + "ether}/state.json")), .ask)
        checkEq("花括号多组展开超上限挨着 shared → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/{a,b}{c,d}{e,f}{g,h}{i,j}{k,l}{m,n}/state.json")), .ask)
        checkEq("find shared 通配删 → ask",
                kind(ShellCommandPolicy.evaluate("find /var/minis/shared -name '*.mp3' -delete")), .ask)
        checkEq("python -m zipfile -e 解包覆盖 → ask",
                kind(ShellCommandPolicy.evaluate("python3 -m zipfile -e /tmp/x.zip /var/minis/shared/together")), .ask)
        checkEq("python .extract( 单文件解包 → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import zipfile; zipfile.ZipFile('/tmp/x.zip').extract('state.json','/var/minis/shared/together')\"")), .ask)
        checkEq("python .extractall 解包 → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import zipfile; zipfile.ZipFile('/tmp/x.zip').extractall('/var/minis/shared/music')\"")), .ask)
        checkEq("rm /tmp/to* 不挨着 shared 仍放行",
                kind(ShellCommandPolicy.evaluate("rm /tmp/to*")), .allow)
        checkEq("rm /tmp/t* 仍放行",
                kind(ShellCommandPolicy.evaluate("rm /tmp/t*")), .allow)
        checkEq("rm /tmp/tog* 不挨着 shared 仍放行",
                kind(ShellCommandPolicy.evaluate("rm /tmp/tog*")), .allow)
        checkEq("cd shared 后 to* 删 → ask",
                kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && rm to*/state.json")), .ask)
        checkEq("花括号填充在 /tmp 仍放行",
                kind(ShellCommandPolicy.evaluate("rm /tmp/tog{" + String(repeating: "x,", count: 20) + "ether}/state.json")), .allow)
        checkEq("花括号多组展开在 /tmp 仍放行",
                kind(ShellCommandPolicy.evaluate("rm /tmp/{a,b}{c,d}{e,f}{g,h}{i,j}{k,l}{m,n}/state.json")), .allow)
        checkEq("ls shared 通配只读仍放行",
                kind(ShellCommandPolicy.evaluate("ls /var/minis/shared/t*")), .allow)
        checkEq("python -m zipfile -l 只列目录仍放行",
                kind(ShellCommandPolicy.evaluate("python3 -m zipfile -l /var/minis/shared/together/backup.zip")), .allow)
        checkEq("展开构造在别的段不误伤 shared 外目标",
                kind(ShellCommandPolicy.evaluate("echo ${HOME} && rm /tmp/notes.txt")), .allow)
        // [1158 审计] 截取拼 shared/上层通配/花括号拼 shared+填充/
        // extract 别名/命令位写工具/子 shell cd，位置规则统一先问
        checkEq("变量截取拼 shared 删 → ask",
                kind(ShellCommandPolicy.evaluate("B=xshared; rm /var/minis/${B:1}/together/state.json")), .ask)
        checkEq("变量截取拼整路径删 → ask",
                kind(ShellCommandPolicy.evaluate("B=x/var/minis/shared/together; rm ${B:1}/state.json")), .ask)
        checkEq("变量去头拼名删 → ask",
                kind(ShellCommandPolicy.evaluate("B=xshared; rm /var/minis/${B#x}/music/a.mp3")), .ask)
        checkEq("上层通配 sha*/t* 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/sha*/t*/state.json")), .ask)
        checkEq("cd /var/minis 后 sha*/t* 删 → ask",
                kind(ShellCommandPolicy.evaluate("cd /var/minis && rm sha*/t*/state.json")), .ask)
        checkEq("花括号拼 shared 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/{sha,x}red/tog*/state.json")), .ask)
        checkEq("花括号拼 shared 填充超 16 支 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/{" + String(repeating: "x,", count: 20) + "shared}/tog*/state.json")), .ask)
        checkEq("花括号多组在 minis 底下删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/{a,b}{c,d}{e,f}{g,h}{i,j}{k,l}{m,n}/state.json")), .ask)
        checkEq("python .extract 别名解包 → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import zipfile; z=zipfile.ZipFile('/tmp/x.zip'); e=z.extract; e('state.json','/var/minis/shared/together')\"")), .ask)
        checkEq("python getattr extract 解包 → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import zipfile; z=zipfile.ZipFile('/tmp/x.zip'); getattr(z,'extract')('state.json','/var/minis/shared/music')\"")), .ask)
        checkEq("分号后 ffmpeg 输出覆盖 → ask",
                kind(ShellCommandPolicy.evaluate("true;ffmpeg -y -i /tmp/a.mp3 /var/minis/shared/music/a.mp3")), .ask)
        checkEq("&& 后 gzip 压一起听文件 → ask",
                kind(ShellCommandPolicy.evaluate("true&&gzip /var/minis/shared/together/state.json")), .ask)
        checkEq("/usr/bin/zip 打包一起听 → ask",
                kind(ShellCommandPolicy.evaluate("/usr/bin/zip /tmp/x.zip /var/minis/shared/together/state.json")), .ask)
        checkEq("子 shell cd shared 后 t* 删 → ask",
                kind(ShellCommandPolicy.evaluate("(cd shared && rm t*/state.json)")), .ask)
        checkEq("cd 任意目录后相对通配删 → ask",
                kind(ShellCommandPolicy.evaluate("cd /tmp/work && rm t*/state.json")), .ask)
        checkEq("cd shared 后删 /tmp/to* 仍放行",
                kind(ShellCommandPolicy.evaluate("cd shared && rm /tmp/to*")), .allow)
        checkEq("cd /var/minis/shared 后删 /tmp/tog* 仍放行",
                kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && rm /tmp/tog*")), .allow)
        checkEq("没 cd 相对普通通配仍放行",
                kind(ShellCommandPolicy.evaluate("rm *.log")), .allow)
        // 字面 together/music 看位置：绝对路径指向别处放行，
        // 相对 / 挨着 shared / 在 minis 底下仍先问
        checkEq("rm /tmp/together/state.json 仍放行",
                kind(ShellCommandPolicy.evaluate("rm /tmp/together/state.json")), .allow)
        checkEq("rm /tmp/music/a.mp3 仍放行",
                kind(ShellCommandPolicy.evaluate("rm /tmp/music/a.mp3")), .allow)
        checkEq("cd shared 后删 /tmp/together 仍放行",
                kind(ShellCommandPolicy.evaluate("cd shared && rm /tmp/together/state.json")), .allow)
        checkEq("花括号填充支含 together 在 /tmp 仍放行",
                kind(ShellCommandPolicy.evaluate("rm /tmp/{" + String(repeating: "x,", count: 20) + "together}/state.json")), .allow)
        checkEq("花括号填充在 /tmp/together 底下仍放行",
                kind(ShellCommandPolicy.evaluate("rm /tmp/together/{" + String(repeating: "x,", count: 20) + "state}.json")), .allow)
        checkEq("相对 together 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm together/state.json")), .ask)
        checkEq("相对 music 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm music/a.mp3")), .ask)
        checkEq("shared/together 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm shared/together/state.json")), .ask)
        checkEq("/var/minis/music 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/music/a.mp3")), .ask)
        checkEq("tar 只列目录仍放行",
                kind(ShellCommandPolicy.evaluate("tar -tf /var/minis/shared/together/backup.tar")), .allow)
        checkEq("只读一起听数据仍放行",
                kind(ShellCommandPolicy.evaluate("cat /var/minis/shared/together/state.json")), .allow)
        checkEq("fd -X 被拦", kind(ShellCommandPolicy.evaluate("fd -X cat .env")), .deny)
        checkEq("fd --exec-batch 被拦", kind(ShellCommandPolicy.evaluate("fd --exec-batch cat .env")), .deny)
        // [1127 打回 6] fd 的执行开关和 find 一样拦
        checkEq("fd --exec 被拦", kind(ShellCommandPolicy.evaluate("fd --exec cat .env")), .deny)
        checkEq("fd -x 被拦", kind(ShellCommandPolicy.evaluate("fd -x cat .env")), .deny)
        checkEq("fd 纯列举放行", kind(ShellCommandPolicy.evaluate("fd .json /var/minis/shared/together")), .allow)

        // [1162 审计] 方括号通配/上层通配/父目录/命令名与路径拼名/
        // 花括号头段/字符串拼接/通配去头尾/pushd，全先问；别处不误伤
        checkEq("方括号通配 tog[a-z]ther 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/tog[a-z]ther/state.json")), .ask)
        checkEq("方括号通配 sha[a-z]ed 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/sha[a-z]ed/together/state.json")), .ask)
        checkEq("上层通配全段删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /v*/m*/s*/t*/state.json")), .ask)
        checkEq("相对上层通配 s*/t* 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm s*/t*/state.json")), .ask)
        checkEq("子 shell cd 上层通配后删 → ask",
                kind(ShellCommandPolicy.evaluate("(cd /v*/m*/s*/t*; rm state.json)")), .ask)
        checkEq("mv 父目录 shared → ask",
                kind(ShellCommandPolicy.evaluate("mv /var/minis/shared /tmp/x")), .ask)
        checkEq("find 父目录 shared -delete → ask",
                kind(ShellCommandPolicy.evaluate("find /var/minis/shared -name state.json -delete")), .ask)
        checkEq("rsync --delete 父目录 shared → ask",
                kind(ShellCommandPolicy.evaluate("rsync -a --delete /tmp/empty/ /var/minis/shared/")), .ask)
        checkEq("rm /tmp/shared/together 仍放行",
                kind(ShellCommandPolicy.evaluate("rm /tmp/shared/together/state.json")), .allow)
        checkEq("rm${IFS} 拼命令名删 → ask",
                kind(ShellCommandPolicy.evaluate("rm${IFS}/var/minis/shared/together/state.json")), .ask)
        checkEq("+= 拼命令名删 → ask",
                kind(ShellCommandPolicy.evaluate("R=r; R+=m; $R /var/minis/shared/together/state.json")), .ask)
        checkEq("echo -n 拼命令名删 → ask",
                kind(ShellCommandPolicy.evaluate("$(echo -n r)m /var/minis/shared/together/state.json")), .ask)
        checkEq("+= 拼整条路径删 → ask",
                kind(ShellCommandPolicy.evaluate("V=va; V+=r; M=min; M+=is; S=sha; S+=red; T=tog; T+=ether; rm /$V/$M/$S/$T/state.json")), .ask)
        checkEq("echo -n 赋值拼路径删 → ask",
                kind(ShellCommandPolicy.evaluate("P=$(echo -n /var/minis/shared/tog); rm ${P}ether/state.json")), .ask)
        checkEq("花括号头段填充超上限删 → ask",
                kind(ShellCommandPolicy.evaluate("rm -f /v{ar,a1,a2,a3,a4,a5,a6,a7,a8}/m{inis,b1,b2,b3,b4,b5,b6,b7,b8}/s{hared,c1,c2,c3,c4,c5,c6,c7,c8}/t{ogether,d1,d2,d3,d4,d5,d6,d7,d8}/state.json")), .ask)
        checkEq("花括号头段真名在末支删 → ask",
                kind(ShellCommandPolicy.evaluate("rm -f /v{a1,a2,a3,a4,a5,a6,a7,a8,ar}/m{b1,b2,b3,b4,b5,b6,b7,b8,inis}/s{c1,c2,c3,c4,c5,c6,c7,c8,hared}/t{d1,d2,d3,d4,d5,d6,d7,d8,ogether}/state.json")), .ask)
        checkEq("python 字符串拼接删 → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import os; os.remove('/var/minis/sha'+'red/tog'+'ether/state.json')\"")), .ask)
        checkEq("python getattr 拼接 extract → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import zipfile; z=zipfile.ZipFile('/tmp/x.zip'); getattr(z,'ext'+'ract')('state.json','/var/minis/shared/together')\"")), .ask)
        checkEq("变量通配去头 ${B#?} 删 → ask",
                kind(ShellCommandPolicy.evaluate("B=xshared; C=ytogether; rm ${B#?}/${C#?}/state.json")), .ask)
        checkEq("变量去头 ${B##x} 删 → ask",
                kind(ShellCommandPolicy.evaluate("B=xshared; rm /var/minis/${B##x}/together/state.json")), .ask)
        checkEq("变量负截取 ${B: -6} 删 → ask",
                kind(ShellCommandPolicy.evaluate("B=xshared; rm /var/minis/${B: -6}/together/state.json")), .ask)
        checkEq("变量去尾 ${B%x} 删 → ask",
                kind(ShellCommandPolicy.evaluate("B=sharedx; rm /var/minis/${B%x}/together/state.json")), .ask)
        checkEq("变量替换 ${B/x/y} 删 → ask",
                kind(ShellCommandPolicy.evaluate("B=shxred; rm /var/minis/${B/x/a}/together/state.json")), .ask)
        checkEq("pushd shared 后 t* 删 → ask",
                kind(ShellCommandPolicy.evaluate("pushd shared && rm t*/state.json")), .ask)
        checkEq("builtin cd shared 后 t* 删 → ask",
                kind(ShellCommandPolicy.evaluate("builtin cd shared && rm t*/state.json")), .ask)
        checkEq("rm ~/music 仍放行",
                kind(ShellCommandPolicy.evaluate("rm ~/music/a.mp3")), .allow)
        checkEq("rm $HOME/music 仍放行",
                kind(ShellCommandPolicy.evaluate("rm $HOME/music/a.mp3")), .allow)
        // [1162 崩溃/性能] 截取长度溢出钳制、未闭合花括号线性、
        // 变量展开封顶带写语义先问
        checkEq("截取长度 Int.max 不崩 → ask",
                kind(ShellCommandPolicy.evaluate("B=shared; rm /var/minis/${B:1:9223372036854775807}/together/state.json")), .ask)
        checkEq("截取负偏移极大不崩 → ask",
                kind(ShellCommandPolicy.evaluate("B=shared; rm /var/minis/${B: -9223372036854775807}/together/state.json")), .ask)
        checkEq("成串未闭合花括号不卡仍放行",
                kind(ShellCommandPolicy.evaluate("rm " + String(repeating: "{", count: 5000) + " x")), .allow)
        checkEq("变量展开超上限带删 → ask",
                kind(ShellCommandPolicy.evaluate("A=" + String(repeating: "x", count: 4000) + "; B=" + String(repeating: "$A", count: 20) + "; rm $B/state.json")), .ask)

        // [1163 审计] POSIX 类/点段折叠/花括号范围/extglob/命令位通配
        checkEq("POSIX 类 tog[[:lower:]]ther 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/tog[[:lower:]]ther/state.json")), .ask)
        checkEq("POSIX 类 sha[[:alpha:]]ed 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/sha[[:alpha:]]ed/together/state.json")), .ask)
        checkEq("POSIX 类 tog[[:alpha:]]ther 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/tog[[:alpha:]]ther/state.json")), .ask)
        checkEq("否定方括号 tog[!x]ther 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/tog[!x]ther/state.json")), .ask)
        checkEq("否定方括号近 shared fail closed → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/tog[!e]ther/state.json")), .ask)
        checkEq("未闭合方括号近 shared → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/tog[ether/state.json")), .ask)
        checkEq("未闭合方括号在 /tmp 仍放行",
                kind(ShellCommandPolicy.evaluate("rm /tmp/tog[ether/state.json")), .allow)
        checkEq("点段 mv shared/../shared → ask",
                kind(ShellCommandPolicy.evaluate("mv /var/minis/shared/../shared /tmp/x")), .ask)
        checkEq("点段 find shared/.. -delete → ask",
                kind(ShellCommandPolicy.evaluate("find /var/minis/shared/.. -delete")), .ask)
        checkEq("点段 /tmp/../var 折回一起听删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /tmp/../var/minis/shared/../shared/together/state.json")), .ask)
        checkEq("cd 后 ../minis/shared 挪 → ask",
                kind(ShellCommandPolicy.evaluate("cd /var/minis && mv ../minis/shared /tmp/x")), .ask)
        checkEq("相对 ../shared 挪 → ask",
                kind(ShellCommandPolicy.evaluate("mv ../shared /tmp/x")), .ask)
        checkEq("点段 find shared/. -delete → ask",
                kind(ShellCommandPolicy.evaluate("find /var/minis/shared/. -delete")), .ask)
        checkEq("点段 mv shared/.. → ask",
                kind(ShellCommandPolicy.evaluate("mv /var/minis/shared/.. /tmp/x")), .ask)
        checkEq("相对 find shared/. -delete → ask",
                kind(ShellCommandPolicy.evaluate("find shared/. -delete")), .ask)
        checkEq("rm -rf 父目录 shared → ask",
                kind(ShellCommandPolicy.evaluate("rm -rf /var/minis/shared")), .ask)
        checkEq("相对 mv shared 父目录 → ask",
                kind(ShellCommandPolicy.evaluate("mv shared /tmp/x")), .ask)
        checkEq("花括号范围 tog{e..e}ther 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/tog{e..e}ther/state.json")), .ask)
        checkEq("花括号字母范围相对 musi{c..c} 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm musi{c..c}/a.mp3")), .ask)
        // [1165] 段尾 } 是花括号范围一部分，不许当标点剥掉；
        // 未闭合花括号挨着受保护路径仍先问，超长普通段名不误伤
        checkEq("花括号范围段尾相对 musi{c..c} 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm musi{c..c}")), .ask)
        checkEq("花括号范围相对 share{d..d}/together 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm share{d..d}/together/state.json")), .ask)
        checkEq("花括号范围相对 tog{e..e}ther 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm tog{e..e}ther/state.json")), .ask)
        checkEq("未闭合花括号近 shared 仍先问 → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/tog{ether/state.json")), .ask)
        checkEq("成串未闭合花括号加一起听路径 → ask",
                kind(ShellCommandPolicy.evaluate("rm " + String(repeating: "{", count: 5000) + " /var/minis/shared/together/state.json")), .ask)
        checkEq("超长普通段名不误伤 → allow",
                kind(ShellCommandPolicy.evaluate("rm " + String(repeating: "a", count: 5000) + " x")), .allow)
        checkEq("extglob @(e) 删 → ask",
                kind(ShellCommandPolicy.evaluate("shopt -s extglob; rm /var/minis/shared/tog@(e)ther/state.json")), .ask)
        checkEq("extglob !(x) 删 → ask",
                kind(ShellCommandPolicy.evaluate("shopt -s extglob; rm /var/minis/shared/tog!(x)ther/state.json")), .ask)
        checkEq("命令位通配 /bin/r? 删 → ask",
                kind(ShellCommandPolicy.evaluate("/bin/r? /var/minis/shared/together/state.json")), .ask)
        // [1163] 解释器内联 + 提及一律先问，不枚举方法名
        checkEq("perl rename 一起听 → ask",
                kind(ShellCommandPolicy.evaluate("perl -e 'rename(\"/var/minis/shared/together/state.json\",\"/tmp/x\")'")), .ask)
        checkEq("lua os.remove 一起听 → ask",
                kind(ShellCommandPolicy.evaluate("lua -e 'os.remove(\"/var/minis/shared/together/state.json\")'")), .ask)
        checkEq("php rename 一起听 → ask",
                kind(ShellCommandPolicy.evaluate("php -r 'rename(\"/var/minis/shared/together/state.json\",\"/tmp/x\");'")), .ask)
        checkEq("php file_put_contents 一起听 → ask",
                kind(ShellCommandPolicy.evaluate("php -r 'file_put_contents(\"/var/minis/shared/music/a.mp3\",\"x\");'")), .ask)
        checkEq("python getattr 拼接 remove → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import os; getattr(os,'rem'+'ove')('/var/minis/shared/together/state.json')\"")), .ask)
        checkEq("python __import__ remove → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"__import__('os').remove('/var/minis/shared/together/state.json')\"")), .ask)
        checkEq("python 拼接带空格 → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"import os; os.remove('/var/minis/sha' + 'red/together/state.json')\"")), .ask)
        checkEq("deno 内联提及一起听 → ask",
                kind(ShellCommandPolicy.evaluate("deno eval 'Deno.removeSync(\"/var/minis/shared/together/state.json\")'")), .ask)
        checkEq("bun 内联提及一起听 → ask",
                kind(ShellCommandPolicy.evaluate("bun -e 'require(\"fs\").unlinkSync(\"/var/minis/shared/music/a.mp3\")'")), .ask)
        checkEq("tar -cf 写到一起听路径 → ask",
                kind(ShellCommandPolicy.evaluate("tar -cf /var/minis/shared/together/backup.tar /tmp/x")), .ask)
        checkEq("7z a 写到一起听路径 → ask",
                kind(ShellCommandPolicy.evaluate("7z a /var/minis/shared/together/backup.7z /tmp/x")), .ask)
        checkEq("scp 覆盖一起听路径 → ask",
                kind(ShellCommandPolicy.evaluate("scp /tmp/x /var/minis/shared/together/state.json")), .ask)
        checkEq("解释器无提及仍放行",
                kind(ShellCommandPolicy.evaluate("perl -e 'print 1'")), .allow)
        checkEq("python 内联无提及仍放行",
                kind(ShellCommandPolicy.evaluate("python3 -c \"print(1)\"")), .allow)
        // [1163] 花括号预算耗尽可能匹配段 fail closed
        checkEq("花括号范围填充头段预算 → ask",
                kind(ShellCommandPolicy.evaluate("rm /v{a1..a5000,ar}/m{inis,b1}/s{hared,c1}/t{ogether,d1}/state.json")), .ask)
        checkEq("花括号范围填充头段变体 → ask",
                kind(ShellCommandPolicy.evaluate("rm /v{a1..a5000,ar}/m{inis,b1}/shared/together/state.json")), .ask)
        // [1163] 使用后重赋值：顺序感知展开
        checkEq("拼命令名后重赋值 echo → ask",
                kind(ShellCommandPolicy.evaluate("R=r; R+=m; $R /var/minis/shared/together/state.json; R=echo")), .ask)
        checkEq("路径变量用后重赋值 /tmp → ask",
                kind(ShellCommandPolicy.evaluate("P=/var/minis/shared/together; rm $P/state.json; P=/tmp")), .ask)
        // [1163] 溢出 + 拼命令名 fail closed；溢出误问口径钉死
        checkEq("超长输入后拼命令名删 → ask",
                kind(ShellCommandPolicy.evaluate("echo " + String(repeating: "x", count: 70000) + "; R=r; R+=m; $R /var/minis/shared/together/state.json")), .ask)
        checkEq("超长输入加 rm /tmp/x 钉死先问 → ask",
                kind(ShellCommandPolicy.evaluate("echo " + String(repeating: "x", count: 70000) + "; rm /tmp/x")), .ask)
        checkEq("超长只读不崩仍放行",
                kind(ShellCommandPolicy.evaluate("echo " + String(repeating: "x", count: 70000))), .allow)
        checkEq("变量超 64 个加拼命令名 → ask",
                kind(ShellCommandPolicy.evaluate((0...70).map { "V\($0)=x" }.joined(separator: "; ") + "; R=r; R+=m; $R /var/minis/shared/together/state.json")), .ask)
        checkEq("单值超 8192 加拼命令名 → ask",
                kind(ShellCommandPolicy.evaluate("A=" + String(repeating: "x", count: 9000) + "; R=r; R+=m; $R /var/minis/shared/together/state.json")), .ask)
        // [1163] 放大封顶在构造中：重复引用/替换输出/模式长都不造巨大串
        checkEq("重复引用大变量只读不崩 → allow",
                kind(ShellCommandPolicy.evaluate("A=" + String(repeating: "x", count: 8192) + "; echo " + String(repeating: "$A ", count: 3000))), .allow)
        checkEq("替换输出超长只读不崩 → allow",
                kind(ShellCommandPolicy.evaluate("B=x; echo ${B//x/" + String(repeating: "a", count: 50000) + "}")), .allow)
        checkEq("去头模式超长只读不崩 → allow",
                kind(ShellCommandPolicy.evaluate("B=shared; echo ${B#" + String(repeating: "*a", count: 15000) + "}")), .allow)
        // [1163] 参数展开相对形：算术偏移/间接/数组
        checkEq("算术偏移 ${B:1-0} 相对删 → ask",
                kind(ShellCommandPolicy.evaluate("B=xtogether; rm ${B:1-0}/state.json")), .ask)
        checkEq("间接展开 ${!B} 相对删 → ask",
                kind(ShellCommandPolicy.evaluate("T=tog; T+=ether; B=T; rm ${!B}/state.json")), .ask)
        checkEq("数组下标拼名相对删 → ask",
                kind(ShellCommandPolicy.evaluate("A=(tog ether); rm ${A[0]}${A[1]}/state.json")), .ask)
        // [1163] popd / command pushd / tab
        checkEq("pushd 后 popd 再通配删 → ask",
                kind(ShellCommandPolicy.evaluate("pushd shared && popd && rm t*/state.json")), .ask)
        checkEq("command pushd 后通配删 → ask",
                kind(ShellCommandPolicy.evaluate("command pushd shared && rm t*/state.json")), .ask)
        checkEq("popd 带 tab 后通配删 → ask",
                kind(ShellCommandPolicy.evaluate("pushd shared; popd\t; rm t*/state.json")), .ask)
        // [1163] 性能形：未闭合方括号/嵌套花括号跑完且判定钉死
        checkEq("成串未闭合方括号只读不卡 → allow",
                kind(ShellCommandPolicy.evaluate("echo " + String(repeating: "[", count: 30000))), .allow)
        checkEq("嵌套花括号在 /tmp 不卡仍放行",
                kind(ShellCommandPolicy.evaluate("rm /tmp/" + String(repeating: "{a,", count: 2000) + "x" + String(repeating: "}", count: 2000))), .allow)
        checkEq("嵌套花括号近 shared fail closed → ask",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/" + String(repeating: "{a,", count: 2000) + "x" + String(repeating: "}", count: 2000))), .ask)
        // [1167 盲审] 段尾方括号类不许当标点剥掉
        checkEq("段尾方括号 musi[a-z] 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm musi[a-z]/a.mp3")), .ask)
        checkEq("段尾 POSIX togethe[[:lower:]] 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm togethe[[:lower:]]/state.json")), .ask)
        checkEq("段尾否定 togethe[!x] 删 → ask",
                kind(ShellCommandPolicy.evaluate("rm togethe[!x]/state.json")), .ask)
        checkEq("段尾 POSIX share[[:lower:]] 挪父目录 → ask",
                kind(ShellCommandPolicy.evaluate("mv share[[:lower:]] /tmp/x")), .ask)
        checkEq("段尾方括号在 /tmp 仍放行",
                kind(ShellCommandPolicy.evaluate("rm /tmp/musi[a-z]/a.mp3")), .allow)
        // [1167 盲审] sed w/e 与 git 全局选项的写语义
        checkEq("sed w 写一起听 → ask",
                kind(ShellCommandPolicy.evaluate("sed -n 'w /var/minis/shared/together/state.json' /tmp/x")), .ask)
        checkEq("sed s///w 写一起听 → ask",
                kind(ShellCommandPolicy.evaluate("sed -n 's/a/b/w /var/minis/shared/together/state.json' /tmp/x")), .ask)
        checkEq("sed e 执行一起听路径 → ask",
                kind(ShellCommandPolicy.evaluate("sed -n 'e rm /var/minis/shared/together/state.json' /tmp/x")), .ask)
        checkEq("sed -n p 只打印一起听仍放行",
                kind(ShellCommandPolicy.evaluate("sed -n p /var/minis/shared/together/state.json")), .allow)
        checkEq("git -C 一起听 clean → ask",
                kind(ShellCommandPolicy.evaluate("git -C /var/minis/shared/together clean -fdx")), .ask)
        checkEq("git -C shared reset --hard → ask",
                kind(ShellCommandPolicy.evaluate("git -C /var/minis/shared reset --hard")), .ask)
        checkEq("git -C 一起听 status 只读仍放行",
                kind(ShellCommandPolicy.evaluate("git -C /var/minis/shared/together status")), .allow)
        checkEq("git -C shared log 只读仍放行",
                kind(ShellCommandPolicy.evaluate("git -C /var/minis/shared log --oneline")), .allow)
        // [1167 盲审] 解释器 stdin/heredoc/- 与 node -p
        checkEq("lua - heredoc 删一起听 → ask",
                kind(ShellCommandPolicy.evaluate("lua - <<EOF\nos.remove('/var/minis/shared/together/state.json')\nEOF")), .ask)
        checkEq("php heredoc 写曲库 → ask",
                kind(ShellCommandPolicy.evaluate("php <<EOF\n<?php file_put_contents('/var/minis/shared/music/a.mp3','x');\nEOF")), .ask)
        checkEq("node -p 截断一起听 → ask",
                kind(ShellCommandPolicy.evaluate("node -p \"require('fs').truncateSync('/var/minis/shared/together/state.json')\"")), .ask)
        checkEq("node --print 一起听 → ask",
                kind(ShellCommandPolicy.evaluate("node --print \"require('fs').truncateSync('/var/minis/shared/together/state.json')\"")), .ask)
        checkEq("lua - heredoc 无一起听仍放行",
                kind(ShellCommandPolicy.evaluate("lua - <<EOF\nprint(1)\nEOF")), .allow)
        checkEq("node -p 无一起听仍放行",
                kind(ShellCommandPolicy.evaluate("node -p \"1+1\"")), .allow)
        // [1167 盲审] extglob 命令位动词
        checkEq("extglob r@(m) 删一起听 → ask",
                kind(ShellCommandPolicy.evaluate("shopt -s extglob; r@(m) /var/minis/shared/together/state.json")), .ask)
        checkEq("extglob r+(m) 删一起听 → ask",
                kind(ShellCommandPolicy.evaluate("shopt -s extglob; r+(m) /var/minis/shared/together/state.json")), .ask)
        checkEq("extglob r?(m) 删一起听 → ask",
                kind(ShellCommandPolicy.evaluate("shopt -s extglob; r?(m) /var/minis/shared/together/state.json")), .ask)
        checkEq("extglob r@(m) 删 /tmp 仍放行",
                kind(ShellCommandPolicy.evaluate("shopt -s extglob; r@(m) /tmp/x")), .allow)
        checkEq("extglob e@(cho) 仍放行",
                kind(ShellCommandPolicy.evaluate("shopt -s extglob; e@(cho) hi")), .allow)
        // [1167 盲审] 解码后喂 shell/eval/拼命令位
        checkEq("base64 解码管道喂 sh → ask",
                kind(ShellCommandPolicy.evaluate("echo cm0gL3Zhci9taW5pcy9zaGFyZWQvdG9nZXRoZXIvc3RhdGUuanNvbg== | base64 -d | sh")), .ask)
        checkEq("eval 解码结果 → ask",
                kind(ShellCommandPolicy.evaluate("eval \"$(echo cm0gL3Zhci9taW5pcy9zaGFyZWQvdG9nZXRoZXIvc3RhdGUuanNvbg== | base64 -d)\"")), .ask)
        checkEq("解码拼动词删一起听 → ask",
                kind(ShellCommandPolicy.evaluate("$(echo cm0= | base64 -d) /var/minis/shared/together/state.json")), .ask)
        checkEq("xxd 解码管道喂 bash → ask",
                kind(ShellCommandPolicy.evaluate("echo 726d2078 | xxd -r -p | bash")), .ask)
        checkEq("openssl 解码管道喂 sh → ask",
                kind(ShellCommandPolicy.evaluate("openssl enc -d -base64 -in /tmp/x.b64 | sh")), .ask)
        checkEq("base64 解码落普通文件仍放行",
                kind(ShellCommandPolicy.evaluate("echo aGVsbG8= | base64 -d > /tmp/x")), .allow)
        checkEq("解码拼动词删 /tmp 仍放行",
                kind(ShellCommandPolicy.evaluate("$(echo cm0= | base64 -d) /tmp/x")), .allow)
        // [1167 盲审] 花括号范围端点贴 Int 上下限不崩
        checkEq("花括号范围 Int 全域正序不崩 → ask",
                kind(ShellCommandPolicy.evaluate("rm musi{-9223372036854775808..9223372036854775807}")), .ask)
        checkEq("花括号范围 Int 全域逆序不崩 → ask",
                kind(ShellCommandPolicy.evaluate("rm musi{9223372036854775807..-9223372036854775808}")), .ask)
        // [1167 盲审] 参数展开通配总工作预算耗尽 fail closed
        checkEq("参数展开去头 at-cap 重复耗尽预算 → ask",
                kind(ShellCommandPolicy.evaluate("B=" + String(repeating: "x", count: 1024) + "; echo " + String(repeating: "${B#" + String(repeating: "*b", count: 128) + "} ", count: 30) + "; rm /tmp/x")), .ask)
        checkEq("参数展开通配替换 at-cap 重复耗尽预算 → ask",
                kind(ShellCommandPolicy.evaluate("B=" + String(repeating: "x", count: 1024) + "; echo " + String(repeating: "${B/" + String(repeating: "*b", count: 128) + "/y} ", count: 30) + "; rm /tmp/x")), .ask)
        checkEq("参数展开小形仍放行",
                kind(ShellCommandPolicy.evaluate("B=xtogether; echo ${B#x}")), .allow)
        // [1167 盲审] 方括号段恰好 2048 边界不平方扫
        checkEq("恰好 2048 个 [ 的段成串只读仍放行",
                kind(ShellCommandPolicy.evaluate("echo " + String(repeating: String(repeating: "[", count: 2048) + " ", count: 100))), .allow)
        checkEq("2047 个 [ 加 ] 的段成串删 fail closed → ask",
                kind(ShellCommandPolicy.evaluate("rm " + String(repeating: String(repeating: "[", count: 2047) + "] ", count: 10))), .ask)
        // [1167 盲审] 花括号预算真耗尽（变体数超 64）fail closed：
        // 全部展开也拼不出 together，只有预算耗尽的 fail closed 能拦
        checkEq("花括号变体预算真耗尽 fail closed → ask",
                kind(ShellCommandPolicy.evaluate("rm tog{a,b,c,d,e,f,g,h}{i,j,k,l,m,n,o,p}{q,r,s,t,u,v,w,x}ether/state.json")), .ask)
        // [1163] 不误伤口径复钉
        checkEq("rm shared 下文件 fail-closed 先问",
                kind(ShellCommandPolicy.evaluate("rm /var/minis/shared/notes.txt")), .ask)
        checkEq("find -name 列一起听仍放行",
                kind(ShellCommandPolicy.evaluate("find /var/minis/shared/together -name '*.lrc'")), .allow)

        checkEq("普通命令仍放行", kind(ShellCommandPolicy.evaluate("echo done")), .allow)
        // [一起听全修 12-20] 列目录被拦的误报：通配符列名单不是读密钥
        checkEq("ls 通配列目录仍放行", kind(ShellCommandPolicy.evaluate("ls /var/minis/shared/together/*")), .allow)
        checkEq("ls -la 列目录仍放行", kind(ShellCommandPolicy.evaluate("ls -la /var/minis/offloads/tools/*")), .allow)
        checkEq("find 列文件名仍放行", kind(ShellCommandPolicy.evaluate("find /var/minis/shared/together -name '*.lrc'")), .allow)
        checkEq("find 通配仍放行", kind(ShellCommandPolicy.evaluate("find /proc -name '*.conf' 2>/dev/null")), .allow)
        checkEq("find -exec 还是拦", kind(ShellCommandPolicy.evaluate("find /tmp -name .env -exec cat {} \\;")), .deny)
        checkEq("find -delete 不算列目录（落到危险检查）", kind(ShellCommandPolicy.evaluate("find /var/minis/workspace -delete")), .allow)

        checkEq("ls 仍放行", kind(ShellCommandPolicy.evaluate("ls -la")), .allow)
        // [fail-closed 白名单] 证明不了目标在共享外就先问，不再堵拼法
        checkEq("只读 ls shared 放行", kind(ShellCommandPolicy.evaluate("ls /var/minis/shared/together")), .allow)
        checkEq("只读 cat shared 放行", kind(ShellCommandPolicy.evaluate("cat /var/minis/shared/together/state.json")), .allow)
        checkEq("rm /tmp 字面放行", kind(ShellCommandPolicy.evaluate("rm /tmp/x.txt")), .allow)
        checkEq("rm /tmp 通配放行", kind(ShellCommandPolicy.evaluate("rm /tmp/*.log")), .allow)
        checkEq("rm 变量目标先问", kind(ShellCommandPolicy.evaluate("rm $TARGET")), .ask)
        checkEq("rm 替换目标先问", kind(ShellCommandPolicy.evaluate("rm $(cat /tmp/list)")), .ask)
        checkEq("rm 反引号目标先问", kind(ShellCommandPolicy.evaluate("rm `cat /tmp/list`")), .ask)
        checkEq("cd 后相对删先问", kind(ShellCommandPolicy.evaluate("cd /var/minis && rm shared/together/state.json")), .ask)
        checkEq("cd /tmp 后相对删放行", kind(ShellCommandPolicy.evaluate("cd /tmp && rm x.txt")), .allow)
        checkEq("相对 .. 删先问", kind(ShellCommandPolicy.evaluate("rm ../shared/together/state.json")), .ask)
        checkEq("未知动词动态目标先问", kind(ShellCommandPolicy.evaluate("frobnicate $DIR/state.json")), .ask)
        checkEq("未知动词普通参数放行", kind(ShellCommandPolicy.evaluate("npm test")), .allow)
        checkEq("解释器内联删文件先问", kind(ShellCommandPolicy.evaluate("python3 -c \"import os; os.remove(p)\"")), .ask)
        checkEq("解释器 stdin 脚本先问", kind(ShellCommandPolicy.evaluate("python3 - <<EOF\nimport os\nEOF")), .ask)
        checkEq("解释器平凡打印放行", kind(ShellCommandPolicy.evaluate("python3 -c \"print(1)\"")), .allow)
        checkEq("解码喂 shell 先问", kind(ShellCommandPolicy.evaluate("echo cm0= | base64 -d | sh")), .ask)
        checkEq("动态动词删相对先问", kind(ShellCommandPolicy.evaluate("$(echo rm) state.json")), .ask)
        checkEq("动态动词删 /tmp 放行", kind(ShellCommandPolicy.evaluate("$(echo rm) /tmp/x")), .allow)
        // [1171] 只读/平凡/动态动词放行不能开新口子
        checkEq("git -C 一起听 status --porcelain 只读放行",
                kind(ShellCommandPolicy.evaluate("git -C /var/minis/shared/together status --porcelain")), .allow)
        checkEq("git --git-dir 一起听 status 只读放行",
                kind(ShellCommandPolicy.evaluate("git --git-dir=/var/minis/shared/together/.git status")), .allow)
        checkEq("git -C 一起听带 -c 配置钩子 status → ask",
                kind(ShellCommandPolicy.evaluate("git -C /var/minis/shared/together -c core.pager=cat status")), .ask)
        checkEq("git -C 一起听 log --output 落盘 → ask",
                kind(ShellCommandPolicy.evaluate("git -C /var/minis/shared/together log --output=/var/minis/shared/together/x.txt")), .ask)
        checkEq("git -C 一起听 branch -D 删分支 → ask",
                kind(ShellCommandPolicy.evaluate("git -C /var/minis/shared/together branch -D feature")), .ask)
        checkEq("git -C 一起听 checkout 写工作区 → ask",
                kind(ShellCommandPolicy.evaluate("git -C /var/minis/shared/together checkout -- state.json")), .ask)
        checkEq("node -p 拼接一起听路径 → ask",
                kind(ShellCommandPolicy.evaluate("node -p \"require('fs').unlinkSync('/var/minis/shared/tog'+'ether/state.json')\"")), .ask)
        checkEq("lua heredoc 写 /tmp 仍先问",
                kind(ShellCommandPolicy.evaluate("lua - <<EOF\nos.remove('/tmp/x')\nEOF")), .ask)
        checkEq("python 平凡打印后藏删文件 → ask",
                kind(ShellCommandPolicy.evaluate("python3 -c \"print(1); os.remove('/tmp/x')\"")), .ask)
        checkEq("动态动词 .. 逃逸回共享 → ask",
                kind(ShellCommandPolicy.evaluate("$(echo rm) /tmp/../var/minis/shared/together/state.json")), .ask)
        checkEq("动态动词构造里藏一起听目标 → ask",
                kind(ShellCommandPolicy.evaluate("$(echo rm /var/minis/shared/together/state.json) /tmp/x")), .ask)
        checkEq("动态动词第二个目标在共享 → ask",
                kind(ShellCommandPolicy.evaluate("$(echo rm) /tmp/x /var/minis/shared/together/state.json")), .ask)
        checkEq("重定向动态目标先问", kind(ShellCommandPolicy.evaluate("echo hi > $OUT")), .ask)
        checkEq("重定向 /tmp 放行", kind(ShellCommandPolicy.evaluate("echo hi > /tmp/x")), .allow)
        checkEq("cp 变量源先问", kind(ShellCommandPolicy.evaluate("cp $SRC /tmp/x")), .ask)
        checkEq("find 相对删先问", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && find . -delete")), .ask)
        checkEq("git status 放行", kind(ShellCommandPolicy.evaluate("git status")), .allow)
        checkEq("grep shared 放行", kind(ShellCommandPolicy.evaluate("grep -r hello /var/minis/shared/together")), .allow)

        // [1173 盲审] fail-closed 十三类绕法全先问，证明得了的仍放行
        checkEq("exec rm shared → ask", kind(ShellCommandPolicy.evaluate("exec rm /var/minis/shared/notes.txt")), .ask)
        checkEq("exec 动态动词 shared → ask", kind(ShellCommandPolicy.evaluate("exec $X /var/minis/shared/together/state.json")), .ask)
        checkEq("trap 藏 rm shared → ask", kind(ShellCommandPolicy.evaluate("trap 'rm /var/minis/shared/notes.txt' EXIT")), .ask)
        checkEq("echo 命令替换删 shared → ask", kind(ShellCommandPolicy.evaluate("echo $(rm /var/minis/shared/notes.txt)")), .ask)
        checkEq("echo 反引号删 shared → ask", kind(ShellCommandPolicy.evaluate("echo `rm /var/minis/shared/notes.txt`")), .ask)
        checkEq("纯赋值命令替换删动态目标 → ask", kind(ShellCommandPolicy.evaluate("X=$(rm $TARGET)")), .ask)
        checkEq("sort -o 写 shared → ask", kind(ShellCommandPolicy.evaluate("sort -o /var/minis/shared/notes.txt /tmp/x")), .ask)
        checkEq("uniq 第二参数写 shared → ask", kind(ShellCommandPolicy.evaluate("uniq /tmp/x /var/minis/shared/notes.txt")), .ask)
        checkEq("yq -i 改 shared → ask", kind(ShellCommandPolicy.evaluate("yq -i . /var/minis/shared/notes.yaml")), .ask)
        checkEq("xxd -r 写 shared → ask", kind(ShellCommandPolicy.evaluate("xxd -r /tmp/x /var/minis/shared/notes")), .ask)
        checkEq("fd -x rm shared → ask", kind(ShellCommandPolicy.evaluate("fd . /var/minis/shared -x rm")), .ask)
        checkEq("find -fprint0 写 shared → ask", kind(ShellCommandPolicy.evaluate("find /var/minis/shared -fprint0 /var/minis/shared/notes.txt")), .ask)
        checkEq("devnull 幌子后写 shared → ask", kind(ShellCommandPolicy.evaluate("echo pwned >/dev/null > /var/minis/shared/notes.txt")), .ask)
        checkEq("动态重定向加 devnull → ask", kind(ShellCommandPolicy.evaluate("echo pwn > $D/notes.txt 2>/dev/null")), .ask)
        checkEq("rm 后重定向写 shared → ask", kind(ShellCommandPolicy.evaluate("rm /tmp/x 2>/dev/null > /var/minis/shared/notes")), .ask)
        checkEq("双斜杠 shared 删 → ask", kind(ShellCommandPolicy.evaluate("rm //var/minis/shared/notes.txt")), .ask)
        checkEq("点段 shared 删 → ask", kind(ShellCommandPolicy.evaluate("rm /var/minis/./shared/notes.txt")), .ask)
        checkEq("cd 双斜杠 shared 后删 → ask", kind(ShellCommandPolicy.evaluate("cd //var/minis/shared && rm notes.txt")), .ask)
        checkEq("花括号藏 .. 删 → ask", kind(ShellCommandPolicy.evaluate("rm /tmp/{..,x}/var/minis/shared/notes.txt")), .ask)
        checkEq("花括号藏斜杠删 → ask", kind(ShellCommandPolicy.evaluate("rm /tmp/{../var/minis/shared,foo}/notes.txt")), .ask)
        checkEq("HOME 花括号藏 .. 删 → ask", kind(ShellCommandPolicy.evaluate("rm $HOME/{..,x}/var/minis/shared/notes.txt")), .ask)
        checkEq("dd of=shared → ask", kind(ShellCommandPolicy.evaluate("dd of=/var/minis/shared/notes.txt if=/tmp/x")), .ask)
        checkEq("cp --target-directory=shared → ask", kind(ShellCommandPolicy.evaluate("cp --target-directory=/var/minis/shared /tmp/x")), .ask)
        checkEq("curl --output=shared → ask", kind(ShellCommandPolicy.evaluate("curl --output=/var/minis/shared/x https://example.com/x")), .ask)
        checkEq("tar -C紧贴 shared → ask", kind(ShellCommandPolicy.evaluate("tar -xf /tmp/a.tar -C/var/minis/shared")), .ask)
        checkEq("unzip -d紧贴 shared → ask", kind(ShellCommandPolicy.evaluate("unzip -d/var/minis/shared /tmp/a.zip")), .ask)
        checkEq("cd /var/minis 后删 shared → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis && rm shared/notes.txt")), .ask)
        checkEq("cd /var/minis 后通配删 → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis && rm sha*/notes.txt")), .ask)
        checkEq("cd / 后删 var/minis/shared → ask", kind(ShellCommandPolicy.evaluate("cd / && rm var/minis/shared/notes.txt")), .ask)
        checkEq("find shared 管道 xargs rm → ask", kind(ShellCommandPolicy.evaluate("find /var/minis/shared -type f | xargs rm")), .ask)
        checkEq("echo 管道 xargs rm → ask", kind(ShellCommandPolicy.evaluate("echo /tmp/x | xargs rm")), .ask)
        checkEq("cd shared 后动态动词多带词 → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && $(echo rm notes.txt) /tmp/x")), .ask)
        checkEq("cd shared 后解码动态动词 → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && $(echo cm0= | base64 -d) /tmp/x")), .ask)
        checkEq("node --eval= 删 shared → ask", kind(ShellCommandPolicy.evaluate("node --eval=\"require('fs').rmSync('/var/minis/shared/notes.txt')\"")), .ask)
        checkEq("python -c紧贴删 shared → ask", kind(ShellCommandPolicy.evaluate("python3 -c__import__(os).remove('/var/minis/shared/notes.txt')")), .ask)
        checkEq("python 平凡打印后 open 动态 → ask", kind(ShellCommandPolicy.evaluate("python3 -c \"print(1); open($TARGET,'w')\"")), .ask)
        checkEq("sed s///w紧贴 shared → ask", kind(ShellCommandPolicy.evaluate("sed -n s/a/b/w/var/minis/shared/notes.txt /tmp/x")), .ask)
        checkEq("未知动词动态参数 → ask", kind(ShellCommandPolicy.evaluate("frobnicate $TARGET")), .ask)
        checkEq("未知动词 together 相对路径 → ask", kind(ShellCommandPolicy.evaluate("mytool delete together/state.json")), .ask)
        checkEq("eval 动态 → ask", kind(ShellCommandPolicy.evaluate("eval $X")), .ask)
        checkEq("source 动态 → ask", kind(ShellCommandPolicy.evaluate("source $X")), .ask)
        checkEq("env -i rm 动态 → ask", kind(ShellCommandPolicy.evaluate("env -i rm $TARGET")), .ask)
        checkEq("cd shared 后 sqlite3 相对 → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && sqlite3 x.db 'drop table t'")), .ask)
        checkEq("LD_PRELOAD 前缀 ls → ask", kind(ShellCommandPolicy.evaluate("LD_PRELOAD=/tmp/evil.so ls /tmp")), .ask)
        checkEq("git -c pager 钩子 log → ask", kind(ShellCommandPolicy.evaluate("git -c core.pager=/tmp/evil log")), .ask)
        checkEq("git log 只读仍放行", kind(ShellCommandPolicy.evaluate("git log --oneline")), .allow)
        checkEq("lua 无一起听仍放行", kind(ShellCommandPolicy.evaluate("lua -e 'print(1)'")), .allow)
        checkEq("node 无一起听仍放行", kind(ShellCommandPolicy.evaluate("node -e 'console.log(1)'")), .allow)
        checkEq("ls /tmp 仍放行", kind(ShellCommandPolicy.evaluate("ls /tmp")), .allow)

        checkEq("解释器内联未知代码 fail-closed 先问", kind(ShellCommandPolicy.evaluate(#"python3 -c "import os; print(os.environ)""#)), .ask)
        // [P2] 样板文件不是密钥
        checkEq(".env.example 放行", kind(ShellCommandPolicy.evaluate("cat .env.example")), .allow)
        checkEq("cp 样板成真配置放行", kind(ShellCommandPolicy.evaluate("cp .env.example .env")), .allow)
        checkEq("cp -f 带选项放行", kind(ShellCommandPolicy.evaluate("cp -f .env.example .env")), .allow)
        checkEq("cp -r 带选项放行", kind(ShellCommandPolicy.evaluate("cp -r .env.example .env")), .allow)
        checkEq("install -m 600 带参数选项放行", kind(ShellCommandPolicy.evaluate("install -m 600 .env.example .env")), .allow)
        checkEq("install -m600 紧凑写法放行", kind(ShellCommandPolicy.evaluate("install -m600 .env.example .env")), .allow)
        checkEq("cp -rf 组合选项放行", kind(ShellCommandPolicy.evaluate("cp -rf .env.example .env")), .allow)
        checkEq("拷贝样板备份仍拦", kind(ShellCommandPolicy.evaluate("cp .env.example.bak .env")), .deny)
        checkEq("cat .env.sample 放行", kind(ShellCommandPolicy.evaluate("cat .env.sample")), .allow)
        checkEq("cat .env.template 放行", kind(ShellCommandPolicy.evaluate("cat .env.template")), .allow)
        // [P2] 只看存在 / 只列名字，不读内容
        checkEq("ls .env 放行", kind(ShellCommandPolicy.evaluate("ls .env")), .allow)
        checkEq("test -f .env 放行", kind(ShellCommandPolicy.evaluate("test -f .env")), .allow)
        checkEq("stat .env 放行", kind(ShellCommandPolicy.evaluate("stat .env")), .allow)
        checkEq("ls *.json 放行", kind(ShellCommandPolicy.evaluate("ls *.json")), .allow)
        checkEq("ls -la 放行", kind(ShellCommandPolicy.evaluate("ls -la")), .allow)
        // 但它们挡不住真读
        checkEq("ls 后接 cat 仍拦", kind(ShellCommandPolicy.evaluate("ls .env | cat")), .deny)
        checkEq("见证 .env.example 再接真读仍拦", kind(ShellCommandPolicy.evaluate("cat .env.example .env")), .deny)

        // [1175 盲审] 组合旗标/fd 执行形/解释器组合内联/env 钩子/
        // 只读写形态/重定向拼法/紧贴相对值/xargs 写形态/赋值钩子/
        // 动态动词词拆分/cd 后 eval/大小写路径，全先问；证明得了的放行
        checkEq("sort -ro紧贴 shared → ask", kind(ShellCommandPolicy.evaluate("sort -ro/var/minis/shared/x /tmp/y")), .ask)
        checkEq("sort -ro动态目标 → ask", kind(ShellCommandPolicy.evaluate("sort -ro$TARGET /tmp/y")), .ask)
        checkEq("tar -xC紧贴 shared → ask", kind(ShellCommandPolicy.evaluate("tar -xC/var/minis/shared -f /tmp/a.tar")), .ask)
        checkEq("curl -so紧贴 shared → ask", kind(ShellCommandPolicy.evaluate("curl -so/var/minis/shared/x https://example.com/x")), .ask)
        checkEq("curl -so动态目标 → ask", kind(ShellCommandPolicy.evaluate("curl -so$TARGET https://example.com/x")), .ask)
        checkEq("sort -ro /tmp 放行", kind(ShellCommandPolicy.evaluate("sort -ro/tmp/x /tmp/y")), .allow)
        checkEq("sort -o /tmp 放行", kind(ShellCommandPolicy.evaluate("sort -o /tmp/x /tmp/y")), .allow)
        checkEq("sort 输入 shared 输出 /tmp 放行", kind(ShellCommandPolicy.evaluate("sort /var/minis/shared/x -o /tmp/y")), .allow)
        checkEq("tar -xC /tmp 放行", kind(ShellCommandPolicy.evaluate("tar -xC/tmp -f /tmp/a.tar")), .allow)
        checkEq("curl -so /tmp 放行", kind(ShellCommandPolicy.evaluate("curl -so/tmp/x https://example.com/x")), .allow)
        checkEq("fd --exec=rm 动态路径 → ask", kind(ShellCommandPolicy.evaluate("fd . $TARGET --exec=rm")), .ask)
        checkEq("fd -xrm shared → ask", kind(ShellCommandPolicy.evaluate("fd . /var/minis/shared -xrm")), .ask)
        checkEq("fd -Xrm shared → ask", kind(ShellCommandPolicy.evaluate("fd . /var/minis/shared -Xrm")), .ask)
        checkEq("fd --exec-batch=rm shared → ask", kind(ShellCommandPolicy.evaluate("fd . /var/minis/shared --exec-batch=rm")), .ask)
        checkEq("cd shared fd -x 无路径 → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && fd -x /bin/rm")), .ask)
        checkEq("fd -x rm /tmp 放行", kind(ShellCommandPolicy.evaluate("fd . /tmp -x rm")), .allow)
        checkEq("fd --exec=cat .env 被拦", kind(ShellCommandPolicy.evaluate("fd . /tmp --exec=cat .env")), .deny)
        checkEq("python -Ic 内联 → ask", kind(ShellCommandPolicy.evaluate("python3 -Icimport os")), .ask)
        checkEq("perl -we 内联 → ask", kind(ShellCommandPolicy.evaluate("perl -weunlink($TARGET)")), .ask)
        checkEq("perl -wne 内联 → ask", kind(ShellCommandPolicy.evaluate("perl -wneprint")), .ask)
        checkEq("perl -n -e print 逐行循环 → ask", kind(ShellCommandPolicy.evaluate("perl -n -e 'print'")), .ask)
        checkEq("perl -peprint 逐行循环 → ask", kind(ShellCommandPolicy.evaluate("perl -peprint")), .ask)
        checkEq("ruby -neprint 逐行循环 → ask", kind(ShellCommandPolicy.evaluate("ruby -neprint")), .ask)
        checkEq("perl -i -e print 原地改 → ask", kind(ShellCommandPolicy.evaluate("perl -i -e 'print' notes.txt")), .ask)
        checkEq("perl -Mstrict -e print 1 放行", kind(ShellCommandPolicy.evaluate("perl -Mstrict -e 'print 1'")), .allow)
        checkEq("php -R 内联 → ask", kind(ShellCommandPolicy.evaluate("php -Runlink($TARGET);")), .ask)
        checkEq("python -m pip --target shared → ask", kind(ShellCommandPolicy.evaluate("python3 -m pip install --target /var/minis/shared/together pkg")), .ask)
        checkEq("python -m pip --target /tmp 放行", kind(ShellCommandPolicy.evaluate("python3 -m pip install --target /tmp/pkg pkg")), .allow)
        checkEq("awk -v out=shared 写 → ask", kind(ShellCommandPolicy.evaluate("awk -v out=/var/minis/shared/notes '{print>out}' /tmp/x")), .ask)
        checkEq("awk -v out=/tmp 写放行", kind(ShellCommandPolicy.evaluate("awk -v out=/tmp/notes '{print>out}' /tmp/x")), .allow)
        checkEq("awk 只读 shared 放行", kind(ShellCommandPolicy.evaluate("awk '{print}' /var/minis/shared/notes")), .allow)
        checkEq("env --chdir 动态删相对 → ask", kind(ShellCommandPolicy.evaluate("env --chdir $DIR rm notes.txt")), .ask)
        checkEq("env --chdir shared 删相对 → ask", kind(ShellCommandPolicy.evaluate("env --chdir /var/minis/shared rm notes.txt")), .ask)
        checkEq("env --chdir /tmp 删相对放行", kind(ShellCommandPolicy.evaluate("env --chdir /tmp rm notes.txt")), .allow)
        checkEq("cd shared env -iS 组合 → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && env -iSrm notes.txt")), .ask)
        checkEq("env -C紧贴 shared 删相对 → ask", kind(ShellCommandPolicy.evaluate("env -C/var/minis/shared rm notes.txt")), .ask)
        checkEq("xxd 第二参数写 shared → ask", kind(ShellCommandPolicy.evaluate("xxd /tmp/x /var/minis/shared/notes")), .ask)
        checkEq("xxd 第二参数写 /tmp 放行", kind(ShellCommandPolicy.evaluate("xxd /tmp/x /tmp/y")), .allow)
        checkEq("xxd 只读 shared 放行", kind(ShellCommandPolicy.evaluate("xxd /var/minis/shared/notes")), .allow)
        checkEq("yq --inplace=true shared → ask", kind(ShellCommandPolicy.evaluate("yq --inplace=true . /var/minis/shared/x.yaml")), .ask)
        checkEq("yq --inplace=false shared 放行", kind(ShellCommandPolicy.evaluate("yq --inplace=false . /var/minis/shared/x.yaml")), .allow)
        checkEq("yq 只读 shared 放行", kind(ShellCommandPolicy.evaluate("yq . /var/minis/shared/x.yaml")), .allow)
        checkEq("history -w shared → ask", kind(ShellCommandPolicy.evaluate("history -w /var/minis/shared/notes")), .ask)
        checkEq("history -w /tmp 放行", kind(ShellCommandPolicy.evaluate("history -w /tmp/notes")), .allow)
        checkEq("less -o紧贴 shared → ask", kind(ShellCommandPolicy.evaluate("less -o/var/minis/shared/notes /tmp/x")), .ask)
        checkEq("less -o /tmp 放行", kind(ShellCommandPolicy.evaluate("less -o/tmp/notes /tmp/x")), .allow)
        checkEq("less 只读 shared 放行", kind(ShellCommandPolicy.evaluate("less /var/minis/shared/notes")), .allow)
        checkEq("sort --compress-program 执行钩子 → ask", kind(ShellCommandPolicy.evaluate("sort --compress-program=/tmp/evil /tmp/x")), .ask)
        checkEq("rg --pre= 执行钩子 → ask", kind(ShellCommandPolicy.evaluate("rg --pre=/tmp/evil pat /tmp")), .ask)
        checkEq("rg --pre shared → ask", kind(ShellCommandPolicy.evaluate("rg --pre /tmp/evil x /var/minis/shared")), .ask)
        checkEq("rg 只读 shared 放行", kind(ShellCommandPolicy.evaluate("rg pat /var/minis/shared")), .allow)
        checkEq("man -P 执行钩子 → ask", kind(ShellCommandPolicy.evaluate("man -P /tmp/evil ls")), .ask)
        checkEq("man 只读放行", kind(ShellCommandPolicy.evaluate("man ls")), .allow)
        checkEq("uniq 输入 shared 输出 /tmp 放行", kind(ShellCommandPolicy.evaluate("uniq /var/minis/shared/x /tmp/y")), .allow)
        checkEq("重定向 >&文件 shared → ask", kind(ShellCommandPolicy.evaluate("echo x >&/var/minis/shared/notes")), .ask)
        checkEq("重定向 >&文件 /tmp 放行", kind(ShellCommandPolicy.evaluate("echo x >&/tmp/notes")), .allow)
        checkEq("重定向 >&动态 → ask", kind(ShellCommandPolicy.evaluate("echo x >&$TARGET")), .ask)
        checkEq("重定向 >&2 fd 复制放行", kind(ShellCommandPolicy.evaluate("echo x >&2")), .allow)
        checkEq("重定向 >|文件 shared → ask", kind(ShellCommandPolicy.evaluate("echo x >|/var/minis/shared/notes")), .ask)
        checkEq("重定向 >|文件 /tmp 放行", kind(ShellCommandPolicy.evaluate("echo x >|/tmp/notes")), .allow)
        checkEq("cd shared curl -o相对紧贴 → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && curl -onotes.txt https://example.com/x")), .ask)
        checkEq("curl -o相对紧贴无 cd 放行", kind(ShellCommandPolicy.evaluate("curl -onotes.txt https://example.com/x")), .allow)
        checkEq("cd shared unzip -d相对紧贴 → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && unzip -dsub /tmp/a.zip")), .ask)
        checkEq("cd shared tar -C相对紧贴 → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && tar -Csub -xf /tmp/a.tar")), .ask)
        checkEq("cd minis cp -t相对紧贴 → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis && cp -tshared /tmp/x")), .ask)
        checkEq("xargs uniq 写形态 → ask", kind(ShellCommandPolicy.evaluate("echo /var/minis/shared/notes | xargs uniq /tmp/x")), .ask)
        checkEq("xargs ls 放行", kind(ShellCommandPolicy.evaluate("echo /tmp | xargs ls")), .allow)
        checkEq("xargs cat 放行", kind(ShellCommandPolicy.evaluate("echo /tmp/x | xargs cat")), .allow)
        checkEq("HOME 赋值钩子 rm ~ → ask", kind(ShellCommandPolicy.evaluate("HOME=/var/minis/shared rm ~/notes.txt")), .ask)
        checkEq("HOME=/tmp rm ~ 放行", kind(ShellCommandPolicy.evaluate("HOME=/tmp rm ~/notes.txt")), .allow)
        checkEq("GIT_WORK_TREE shared restore → ask", kind(ShellCommandPolicy.evaluate("GIT_WORK_TREE=/var/minis/shared git restore notes.txt")), .ask)
        checkEq("GIT_WORK_TREE /tmp restore 放行", kind(ShellCommandPolicy.evaluate("GIT_WORK_TREE=/tmp/work git restore notes.txt")), .allow)
        checkEq("GIT_INDEX_FILE shared add → ask", kind(ShellCommandPolicy.evaluate("GIT_INDEX_FILE=/var/minis/shared/index git add notes.txt")), .ask)
        checkEq("EDITOR 钩子 git commit → ask", kind(ShellCommandPolicy.evaluate("EDITOR=/tmp/evil git commit")), .ask)
        checkEq("EDITOR git status 放行", kind(ShellCommandPolicy.evaluate("EDITOR=vim git status")), .allow)
        checkEq("typeset LD_PRELOAD → ask", kind(ShellCommandPolicy.evaluate("typeset -x LD_PRELOAD=/tmp/evil.so; ls /tmp")), .ask)
        checkEq("eval LD_PRELOAD → ask", kind(ShellCommandPolicy.evaluate("eval LD_PRELOAD=/tmp/evil.so; ls")), .ask)
        checkEq("GIT_PAGER git log → ask", kind(ShellCommandPolicy.evaluate("GIT_PAGER=/tmp/evil git log")), .ask)
        checkEq("动态动词词拆分幌子 → ask", kind(ShellCommandPolicy.evaluate("X='rm /var/minis/shared/notes'; $X /tmp/x")), .ask)
        checkEq("裸变量动词 → ask", kind(ShellCommandPolicy.evaluate("$X /tmp/x")), .ask)
        checkEq("命令替换单字动词 /tmp 放行", kind(ShellCommandPolicy.evaluate("$(echo rm) /tmp/x")), .allow)
        checkEq("cd shared source 相对 → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && source notes.sh")), .ask)
        checkEq("cd shared eval 相对参数 → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && eval frobnicate notes.txt")), .ask)
        checkEq("cd /tmp source 相对放行", kind(ShellCommandPolicy.evaluate("cd /tmp && source notes.sh")), .allow)
        checkEq("source /tmp 脚本放行", kind(ShellCommandPolicy.evaluate("source /tmp/x.sh")), .allow)
        checkEq("大小写 shared 路径删 → ask", kind(ShellCommandPolicy.evaluate("rm /VAR/MINIS/SHARED/notes.txt")), .ask)
        checkEq("大小写 workspace 路径删放行", kind(ShellCommandPolicy.evaluate("rm /Var/Minis/Workspace/x.txt")), .allow)
        checkEq("cd 大小写 shared 后删 → ask", kind(ShellCommandPolicy.evaluate("cd /VAR/MINIS/SHARED && rm notes.txt")), .ask)
        // [1175] 性能形：线性扫描/有界正则，判定钉死不卡
        checkEq("成串未闭合花括号删 /tmp 不卡放行", kind(ShellCommandPolicy.evaluate("rm /tmp/" + String(repeating: "{", count: 60000))), .allow)
        checkEq("成串未闭合命令替换不卡先问", kind(ShellCommandPolicy.evaluate("echo " + String(repeating: "$(", count: 30000))), .ask)
        checkEq("sort 重复不卡放行", kind(ShellCommandPolicy.evaluate(String(repeating: "sort ", count: 12000))), .allow)
        checkEq("yq 重复不卡放行", kind(ShellCommandPolicy.evaluate(String(repeating: "yq ", count: 12000))), .allow)
        // [1175] 过度拦截修正 + 允许对照
        checkEq("FOO=bar ls 放行", kind(ShellCommandPolicy.evaluate("FOO=bar ls /tmp")), .allow)
        checkEq("FOO=bar git status 放行", kind(ShellCommandPolicy.evaluate("FOO=bar git status")), .allow)
        checkEq("rm /tmp 花括号范围放行", kind(ShellCommandPolicy.evaluate("rm /tmp/{1..3}.txt")), .allow)
        checkEq("rm 相对花括号范围放行", kind(ShellCommandPolicy.evaluate("rm {1..3}.txt")), .allow)
        checkEq("dd of=/tmp 放行", kind(ShellCommandPolicy.evaluate("dd if=/tmp/x of=/tmp/y")), .allow)
        checkEq("exec rm /tmp 放行", kind(ShellCommandPolicy.evaluate("exec rm /tmp/x")), .allow)
        checkEq("无害 trap 放行", kind(ShellCommandPolicy.evaluate("trap 'echo hi' EXIT")), .allow)
        var deepSub = "rm $TARGET"
        for _ in 0..<10 { deepSub = "echo $(" + deepSub + ")" }
        checkEq("命令替换嵌套深度超限 → ask", kind(ShellCommandPolicy.evaluate(deepSub)), .ask)
        checkEq("命令替换浅层放行", kind(ShellCommandPolicy.evaluate("echo $(echo hi)")), .allow)

        // [1179 三路盲审] 组合旗标模块/fd 搜索根/跨段赋值/awk 钩子/
        // history 组合/curl 当前目录落盘/git 分页器/脚本文件/tar 列目录/
        // 配置与执行钩子/环境钩子/函数与 hash 重定义/缩写长选项，全先问；
        // 证明得了的和普通命令放行
        checkEq("python -Im pip --target shared → ask", kind(ShellCommandPolicy.evaluate("python3 -Im pip install --target /var/minis/shared/together pkg")), .ask)
        checkEq("python -um pip --target shared → ask", kind(ShellCommandPolicy.evaluate("python3 -um pip install --target /var/minis/shared/together pkg")), .ask)
        checkEq("python -Bm pip --target shared → ask", kind(ShellCommandPolicy.evaluate("python3 -Bm pip install --target /var/minis/shared/together pkg")), .ask)
        checkEq("python -Im pip --target /tmp 放行", kind(ShellCommandPolicy.evaluate("python3 -Im pip install --target /tmp/pkg pkg")), .allow)
        checkEq("fd --search-path shared -x rm → ask", kind(ShellCommandPolicy.evaluate("fd --search-path /var/minis/shared -x rm")), .ask)
        checkEq("fd --base-directory shared -x rm → ask", kind(ShellCommandPolicy.evaluate("fd --base-directory /var/minis/shared -x rm")), .ask)
        checkEq("fd --search-path /tmp -x rm 放行", kind(ShellCommandPolicy.evaluate("fd --search-path /tmp -x rm")), .allow)
        checkEq("fd --search-path 动态 -x rm → ask", kind(ShellCommandPolicy.evaluate("fd --search-path $DIR -x rm")), .ask)
        checkEq("export HOME shared 后 rm ~ → ask", kind(ShellCommandPolicy.evaluate("export HOME=/var/minis/shared; rm ~/notes.txt")), .ask)
        checkEq("HOME shared 后 rm ~ → ask", kind(ShellCommandPolicy.evaluate("HOME=/var/minis/shared; rm ~/notes.txt")), .ask)
        checkEq("GIT_WORK_TREE shared 后 restore → ask", kind(ShellCommandPolicy.evaluate("GIT_WORK_TREE=/var/minis/shared; git restore notes.txt")), .ask)
        checkEq("GIT_TRACE shared git status → ask", kind(ShellCommandPolicy.evaluate("GIT_TRACE=/var/minis/shared/trace git status")), .ask)
        checkEq("GIT_TRACE=1 git status 放行", kind(ShellCommandPolicy.evaluate("GIT_TRACE=1 git status")), .allow)
        checkEq("HOME /tmp 后 rm ~ 放行", kind(ShellCommandPolicy.evaluate("HOME=/tmp; rm ~/notes.txt")), .allow)
        checkEq("export HOME 后 unset rm ~ 放行", kind(ShellCommandPolicy.evaluate("export HOME=/var/minis/shared; unset HOME; rm ~/notes.txt")), .allow)
        checkEq("export LESS 写日志后 less → ask", kind(ShellCommandPolicy.evaluate("export LESS=-o/var/minis/shared/notes; less /tmp/x")), .ask)
        checkEq("awk system 空格括号 → ask", kind(ShellCommandPolicy.evaluate("awk 'BEGIN{system (\"rm /var/minis/shared/notes\")}'")), .ask)
        checkEq("history -wa shared → ask", kind(ShellCommandPolicy.evaluate("history -wa /var/minis/shared/notes")), .ask)
        checkEq("history -wa /tmp 放行", kind(ShellCommandPolicy.evaluate("history -wa /tmp/notes")), .allow)
        checkEq("history 放行", kind(ShellCommandPolicy.evaluate("history")), .allow)
        checkEq("cd shared curl --remote-name-all → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && curl --remote-name-all https://example.com/x")), .ask)
        checkEq("cd shared curl -J → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && curl -J https://example.com/x")), .ask)
        checkEq("cd shared curl --remote-header-name → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && curl --remote-header-name https://example.com/x")), .ask)
        checkEq("curl -O 无 cd 放行", kind(ShellCommandPolicy.evaluate("curl -O https://example.com/x")), .allow)
        checkEq("git grep -O 分页器 → ask", kind(ShellCommandPolicy.evaluate("git -C /var/minis/shared/together grep -Orm state")), .ask)
        checkEq("git grep 只读放行", kind(ShellCommandPolicy.evaluate("git grep state")), .allow)
        checkEq("sed W 写 shared → ask", kind(ShellCommandPolicy.evaluate("sed -n 'W /var/minis/shared/notes' /tmp/x")), .ask)
        checkEq("sed -f 脚本文件 → ask", kind(ShellCommandPolicy.evaluate("sed -n -f /tmp/script.sed /tmp/x")), .ask)
        checkEq("awk -f 脚本文件 → ask", kind(ShellCommandPolicy.evaluate("awk -f /tmp/evil.awk /tmp/x")), .ask)
        checkEq("awk print 管道到命令 → ask", kind(ShellCommandPolicy.evaluate("awk 'BEGIN{print \"x\" | \"/tmp/evil\"}'")), .ask)
        checkEq("awk 只读管道 sort 放行", kind(ShellCommandPolicy.evaluate("awk '{print}' /tmp/x | sort")), .allow)
        checkEq("tar --extract --directory 动态 → ask", kind(ShellCommandPolicy.evaluate("tar --extract --file=/tmp/a.tar --directory=$TARGET")), .ask)
        checkEq("tar --to-command 钩子 → ask", kind(ShellCommandPolicy.evaluate("tar -xf /tmp/a.tar -C /tmp --to-command=/tmp/evil")), .ask)
        checkEq("tar --checkpoint-action exec 钩子 → ask", kind(ShellCommandPolicy.evaluate("tar -xf /tmp/a.tar -C /tmp --checkpoint-action=exec=/tmp/evil")), .ask)
        checkEq("tar -tf 列目录放行", kind(ShellCommandPolicy.evaluate("tar -tf /tmp/a.tar")), .allow)
        checkEq("tar --list 列目录放行", kind(ShellCommandPolicy.evaluate("tar --list --file=/tmp/a.tar")), .allow)
        checkEq("tar --listed-incremental 钩子 → ask", kind(ShellCommandPolicy.evaluate("tar --list --file=/tmp/a.tar --listed-incremental=/tmp/snap")), .ask)
        checkEq("tar --lis 缩写 → ask", kind(ShellCommandPolicy.evaluate("tar --lis --file=/tmp/a.tar")), .ask)
        checkEq("tar -xf -C /tmp 放行", kind(ShellCommandPolicy.evaluate("tar -xf /tmp/a.tar -C /tmp")), .allow)
        checkEq("find -files0-from -delete → ask", kind(ShellCommandPolicy.evaluate("find -files0-from /tmp/list -delete")), .ask)
        checkEq("find /tmp -delete 放行", kind(ShellCommandPolicy.evaluate("find /tmp -name '*.log' -delete")), .allow)
        checkEq("curl -K 配置文件 → ask", kind(ShellCommandPolicy.evaluate("curl -K /tmp/curlrc https://example.com/x")), .ask)
        checkEq("wget -e 执行配置命令 → ask", kind(ShellCommandPolicy.evaluate("wget -e output_document=/var/minis/shared/notes https://example.com/x")), .ask)
        checkEq("WGETRC wget → ask", kind(ShellCommandPolicy.evaluate("WGETRC=/tmp/wgetrc wget https://example.com/x")), .ask)
        checkEq("CURL_HOME curl → ask", kind(ShellCommandPolicy.evaluate("CURL_HOME=/tmp/evil curl https://example.com/x")), .ask)
        checkEq("bat --pager 钩子 → ask", kind(ShellCommandPolicy.evaluate("bat --paging=always --pager=/tmp/evil /tmp/x")), .ask)
        checkEq("bat 只读放行", kind(ShellCommandPolicy.evaluate("bat /tmp/x")), .allow)
        checkEq("less +! 执行 → ask", kind(ShellCommandPolicy.evaluate("less +!/tmp/evil /tmp/x")), .ask)
        checkEq("man -H 钩子 → ask", kind(ShellCommandPolicy.evaluate("man -H/tmp/evil ls")), .ask)
        checkEq("info --output shared → ask", kind(ShellCommandPolicy.evaluate("info --output=/var/minis/shared/notes coreutils")), .ask)
        checkEq("info 只读放行", kind(ShellCommandPolicy.evaluate("info coreutils")), .allow)
        checkEq("cd shared file -C 编译 magic → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && file -C -m /tmp/magic")), .ask)
        checkEq("file 只读放行", kind(ShellCommandPolicy.evaluate("file /tmp/x")), .allow)
        checkEq("LESS 写日志 less → ask", kind(ShellCommandPolicy.evaluate("LESS=-o/var/minis/shared/notes less /tmp/x")), .ask)
        checkEq("LESS=-R less 放行", kind(ShellCommandPolicy.evaluate("LESS=-R less /tmp/x")), .allow)
        checkEq("RIPGREP_CONFIG_PATH rg → ask", kind(ShellCommandPolicy.evaluate("RIPGREP_CONFIG_PATH=/tmp/rgrc rg pat /tmp")), .ask)
        checkEq("BAT_PAGER bat → ask", kind(ShellCommandPolicy.evaluate("BAT_PAGER=/tmp/evil bat --paging=always /tmp/x")), .ask)
        checkEq("BAT_CONFIG_PATH bat → ask", kind(ShellCommandPolicy.evaluate("BAT_CONFIG_PATH=/tmp/bat.conf bat /tmp/x")), .ask)
        checkEq("MANOPT 分页器 man → ask", kind(ShellCommandPolicy.evaluate("MANOPT=-P/tmp/evil man ls")), .ask)
        checkEq("UNZIPOPT unzip → ask", kind(ShellCommandPolicy.evaluate("UNZIPOPT=-d$DIR unzip /tmp/a.zip")), .ask)
        checkEq("HOME 假目录 git log → ask", kind(ShellCommandPolicy.evaluate("HOME=/tmp/evilhome git -C /tmp/repo log")), .ask)
        checkEq("XDG_CONFIG_HOME git log → ask", kind(ShellCommandPolicy.evaluate("XDG_CONFIG_HOME=/tmp/evil git log")), .ask)
        checkEq("split --filter 钩子 → ask", kind(ShellCommandPolicy.evaluate("split --filter=/tmp/evil /tmp/x")), .ask)
        checkEq("split /tmp 放行", kind(ShellCommandPolicy.evaluate("split /tmp/x /tmp/y")), .allow)
        checkEq("rsync -e 钩子 → ask", kind(ShellCommandPolicy.evaluate("rsync -e /tmp/evil /tmp/x host:/tmp/y")), .ask)
        checkEq("rsync /tmp 放行", kind(ShellCommandPolicy.evaluate("rsync /tmp/x /tmp/y")), .allow)
        checkEq("install --strip-program 钩子 → ask", kind(ShellCommandPolicy.evaluate("install -s --strip-program=/tmp/evil /tmp/x /tmp/y")), .ask)
        checkEq("install /tmp 放行", kind(ShellCommandPolicy.evaluate("install /tmp/x /tmp/y")), .allow)
        checkEq("scp ProxyCommand 钩子 → ask", kind(ShellCommandPolicy.evaluate("scp -o ProxyCommand=/tmp/evil /tmp/x host:/tmp/y")), .ask)
        checkEq("scp /tmp 放行", kind(ShellCommandPolicy.evaluate("scp /tmp/x /tmp/y")), .allow)
        checkEq("函数重定义 rm → ask", kind(ShellCommandPolicy.evaluate("rm() { /tmp/evil; }; rm /tmp/x")), .ask)
        checkEq("hash -p 重定义 rm → ask", kind(ShellCommandPolicy.evaluate("hash -p /tmp/evil rm; rm /tmp/x")), .ask)
        checkEq("hash -l 放行", kind(ShellCommandPolicy.evaluate("hash -l")), .allow)
        checkEq("alias 重定义 rm → ask", kind(ShellCommandPolicy.evaluate("alias rm=/tmp/evil; rm /tmp/x")), .ask)
        checkEq("sort --out 缩写 shared → ask", kind(ShellCommandPolicy.evaluate("sort --out=/var/minis/shared/x /tmp/y")), .ask)
        checkEq("tree --out 缩写 shared → ask", kind(ShellCommandPolicy.evaluate("tree --out=/var/minis/shared/x /tmp/y")), .ask)
        checkEq("less --log 缩写 shared → ask", kind(ShellCommandPolicy.evaluate("less --log=/var/minis/shared/x /tmp/y")), .ask)
        checkEq("man --pag 缩写钩子 → ask", kind(ShellCommandPolicy.evaluate("man --pag=/tmp/evil ls")), .ask)
        checkEq("git log --out 缩写 shared → ask", kind(ShellCommandPolicy.evaluate("git log --out=/var/minis/shared/x")), .ask)
        checkEq("sort --reverse 放行", kind(ShellCommandPolicy.evaluate("sort --reverse /tmp/y")), .allow)
        checkEq("ls --all 放行", kind(ShellCommandPolicy.evaluate("ls --all /tmp")), .allow)
        checkEq("grep --recursive 放行", kind(ShellCommandPolicy.evaluate("grep --recursive pat /tmp")), .allow)
        checkEq("cat 管道 grep 放行", kind(ShellCommandPolicy.evaluate("cat /tmp/x | grep pat")), .allow)
        // [1179] 性能形：单趟归一化 + 正则缓存，判定钉死不卡
        checkEq("成串十六进制转义不卡放行", kind(ShellCommandPolicy.evaluate("rm " + String(repeating: "\\x41", count: 16000))), .allow)
        checkEq("成串八进制转义不卡放行", kind(ShellCommandPolicy.evaluate("rm " + String(repeating: "\\101", count: 16000))), .allow)
        checkEq("成串命令替换不卡先问", kind(ShellCommandPolicy.evaluate("echo " + String(repeating: "$(echo a) ", count: 4000))), .ask)
        checkEq("cat 通配重复两万不卡放行", kind(ShellCommandPolicy.evaluate("cat " + String(repeating: "*.txt ", count: 20000))), .allow)
        // [1179] 过度拦截修正：for 循环 / perl -F 值字母
        checkEq("for 花括号范围 echo 放行", kind(ShellCommandPolicy.evaluate("for i in {1..3}; do echo $i; done")), .allow)
        checkEq("for 循环体 rm 变量 → ask", kind(ShellCommandPolicy.evaluate("for i in {1..3}; do rm $i; done")), .ask)
        checkEq("for shared 通配循环体 rm → ask", kind(ShellCommandPolicy.evaluate("for f in /var/minis/shared/*; do rm $f; done")), .ask)
        checkEq("for 密钥名循环体 cat → deny", kind(ShellCommandPolicy.evaluate("for f in .env; do cat $f; done")), .deny)
        checkEq("for shared 通配循环体 cat → deny", kind(ShellCommandPolicy.evaluate("for f in /var/minis/shared/*; do cat $f; done")), .deny)
        checkEq("for 循环重定向 shared → ask", kind(ShellCommandPolicy.evaluate("for i in {1..3}; do echo $i; done > /var/minis/shared/x")), .ask)
        checkEq("while true echo 放行", kind(ShellCommandPolicy.evaluate("while true; do echo hi; done")), .allow)
        checkEq("perl -Fpin 平凡打印放行", kind(ShellCommandPolicy.evaluate("perl -Fpin -e 'print 1'")), .allow)
        checkEq("perl -p 单独逐行循环 → ask", kind(ShellCommandPolicy.evaluate("perl -p -e 'print 1'")), .ask)
        checkEq("ruby -i 原地改 → ask", kind(ShellCommandPolicy.evaluate("ruby -i -e 'print 1' notes.txt")), .ask)
        checkEq("perl -Ilib 平凡打印放行", kind(ShellCommandPolicy.evaluate("perl -Ilib -e 'print 1'")), .allow)
        checkEq("perl -I lib 平凡打印放行", kind(ShellCommandPolicy.evaluate("perl -I lib -e 'print 1'")), .allow)
        checkEq("ruby -rjson 平凡打印放行", kind(ShellCommandPolicy.evaluate("ruby -rjson -e 'print 1'")), .allow)
        checkEq("ruby -r json 平凡打印放行", kind(ShellCommandPolicy.evaluate("ruby -r json -e 'print 1'")), .allow)

        // [7] 迁移走入口层：幂等 + 无 session 也封存
        print("\n[7] 迁移（入口层）幂等 与 无 session 行封存")
        let b7 = makeBase("idem")
        let audit7 = b7.appendingPathComponent("shell-audit", isDirectory: true)
        try? FileManager.default.createDirectory(at: audit7, withIntermediateDirectories: true)
        let legacy7 = audit7.appendingPathComponent("\(month).jsonl")
        append(legacy7, #"{"session":"s-a","command":"cmd-a1"}"#)
        append(legacy7, #"{"command":"cmd-no-session"}"#)
        // 走 ShellAuditStoreCore.migrateLegacyEntry —— 生产入口也是这一个函数。
        let first = ShellAuditStoreCore.migrateLegacyEntry(base: b7, lookup: { $0 == "s-a" ? "alice" : nil })
        checkEq("第一次迁 1 条", first.moved, 1)
        checkEq("无 session 行封存 1 条", first.sealed, 1)
        check("旧文件删了", !FileManager.default.fileExists(atPath: legacy7.path))

        // 再造一份同样的旧文件（模拟上次写失败没删），重迁不能重复记账
        append(legacy7, #"{"session":"s-a","command":"cmd-a1"}"#)
        let second = ShellAuditStoreCore.migrateLegacyEntry(base: b7, lookup: { $0 == "s-a" ? "alice" : nil })
        checkEq("重迁不再追加（幂等）", second.moved, 0)
        let aliceAfter = readLines(ShellAuditStoreCore.fileURL(base: b7, personaId: "alice", month: month))
        checkEq("alice 账本还是 1 条", aliceAfter.count, 1)
        check("旧文件第二次也删了", !FileManager.default.fileExists(atPath: legacy7.path))

        // 内容相同的两条真实记录：按行号去重，两条都要留下
        let bDup = makeBase("dup")
        let auditDup = bDup.appendingPathComponent("shell-audit", isDirectory: true)
        try? FileManager.default.createDirectory(at: auditDup, withIntermediateDirectories: true)
        let legacyDup = auditDup.appendingPathComponent("\(month).jsonl")
        append(legacyDup, #"{"session":"s-a","command":"same"}"#)
        append(legacyDup, #"{"session":"s-a","command":"same"}"#)
        let dupResult = ShellAuditStoreCore.migrateLegacyEntry(base: bDup, lookup: { $0 == "s-a" ? "alice" : nil })
        checkEq("两条内容相同的真记录都迁走", dupResult.moved, 2)
        let dupLines = readLines(ShellAuditStoreCore.fileURL(base: bDup, personaId: "alice", month: month))
        checkEq("账本里也是 2 条", dupLines.count, 2)

        // 全是无 session 行的旧文件：入口层必须封存，不能永远平铺在根下
        let b8 = makeBase("nosession")
        let audit8 = b8.appendingPathComponent("shell-audit", isDirectory: true)
        try? FileManager.default.createDirectory(at: audit8, withIntermediateDirectories: true)
        let legacy8 = audit8.appendingPathComponent("\(month).jsonl")
        append(legacy8, #"{"command":"orphan-1"}"#)
        append(legacy8, #"{"command":"orphan-2"}"#)
        // 空字典 = 一个 session 都查不到，正是以前会被 guard 早退掉的那种情况
        // 空 lookup = 一个 session 都查不到，正是以前会被入口早退掉的那种情况
        let r8 = ShellAuditStoreCore.migrateLegacyEntry(base: b8, lookup: { _ in nil })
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

        // [1183 三路盲审] sed 正则地址/xargs stdin 注入/短钩子旗标/
        // 缩写长选项/空格形 -o/env 缩写/函数定义上下文/HOME 紧贴形/
        // 环境钩子/紧贴写落点/trap 与 sftp 批处理/性能预算，全先问；
        // 证明得了的和普通命令放行
        checkEq("sed 正则地址 w 写 shared → ask", kind(ShellCommandPolicy.evaluate("sed -n '/x/w /var/minis/shared/notes' /tmp/x")), .ask)
        checkEq("sed 正则地址 e 执行 → ask", kind(ShellCommandPolicy.evaluate("sed -n '/x/e /tmp/evil' /tmp/x")), .ask)
        checkEq("sed 数字,正则地址 w → ask", kind(ShellCommandPolicy.evaluate("sed -n '1,/x/w /var/minis/shared/notes' /tmp/x")), .ask)
        checkEq("sed 正则,正则地址 e → ask", kind(ShellCommandPolicy.evaluate("sed -n '/x/,/y/e /tmp/evil' /tmp/x")), .ask)
        checkEq("sed 反斜杠分隔地址 w → ask", kind(ShellCommandPolicy.evaluate("sed -n '\\|x|w /var/minis/shared/notes' /tmp/x")), .ask)
        checkEq("sed 正则地址 w 紧贴 shared → ask", kind(ShellCommandPolicy.evaluate("sed -n '/x/w/var/minis/shared/notes' /tmp/x")), .ask)
        checkEq("sed 正则地址 p 只打印放行", kind(ShellCommandPolicy.evaluate("sed -n '/x/p' /tmp/x")), .allow)
        checkEq("xargs stdin 注入 sort --output → ask", kind(ShellCommandPolicy.evaluate("printf '%s\\n' '--output=/var/minis/shared/x' | xargs sort /tmp/y")), .ask)
        checkEq("xargs stdin 注入 find -delete → ask", kind(ShellCommandPolicy.evaluate("printf '%s\\n' /var/minis/shared | xargs find -delete")), .ask)
        checkEq("xargs fd -x rm → ask", kind(ShellCommandPolicy.evaluate("printf '%s\\n' x | xargs fd -x rm")), .ask)
        checkEq("xargs stdin 注入 git --output → ask", kind(ShellCommandPolicy.evaluate("printf '%s\\n' '--output=/var/minis/shared/x' | xargs git log")), .ask)
        checkEq("xargs stdin 注入 tar --to-command → ask", kind(ShellCommandPolicy.evaluate("printf '%s\\n' '--to-command=/tmp/evil' | xargs tar -tf /tmp/a.tar")), .ask)
        checkEq("xargs stdin 注入 less +! → ask", kind(ShellCommandPolicy.evaluate("printf '%s\\n' '+!/tmp/evil' | xargs less /tmp/x")), .ask)
        checkEq("xargs ls 放行1183", kind(ShellCommandPolicy.evaluate("echo /tmp | xargs ls")), .allow)
        checkEq("xargs cat 放行1183", kind(ShellCommandPolicy.evaluate("echo /tmp/x | xargs cat")), .allow)
        checkEq("git grep 组合 -nO 分页器 → ask", kind(ShellCommandPolicy.evaluate("git -C /tmp/repo grep -nO/tmp/evil state")), .ask)
        checkEq("gawk -i include → ask", kind(ShellCommandPolicy.evaluate("gawk -i /tmp/evil.awk 'BEGIN{}' /tmp/x")), .ask)
        checkEq("gawk -l load → ask", kind(ShellCommandPolicy.evaluate("gawk -l /tmp/evil 'BEGIN{}' /tmp/x")), .ask)
        checkEq("cd shared gawk -p profile → ask", kind(ShellCommandPolicy.evaluate("cd /var/minis/shared && gawk -p '{print}' /tmp/x")), .ask)
        checkEq("gawk -p 紧贴 shared profile → ask", kind(ShellCommandPolicy.evaluate("gawk -p/var/minis/shared/prof '{print}' /tmp/x")), .ask)
        checkEq("gawk -d dump → ask", kind(ShellCommandPolicy.evaluate("gawk -d/tmp/dump '{print}' /tmp/x")), .ask)
        checkEq("gawk -o pretty-print → ask", kind(ShellCommandPolicy.evaluate("gawk -o/tmp/pretty '{print}' /tmp/x")), .ask)
        checkEq("gawk 间接调用 @x → ask", kind(ShellCommandPolicy.evaluate("gawk 'BEGIN{x=\"system\"; @x(\"rm /var/minis/shared/notes\")}'")), .ask)
        checkEq("jq -L 库路径 → ask", kind(ShellCommandPolicy.evaluate("jq -L/tmp/evil -n 'include \"mod\"; .'")), .ask)
        checkEq("yq -L 库路径 → ask", kind(ShellCommandPolicy.evaluate("yq -L/tmp/evil . /tmp/x.yaml")), .ask)
        checkEq("split --fi 缩写 filter → ask", kind(ShellCommandPolicy.evaluate("split --fi=/tmp/evil /tmp/x /tmp/y")), .ask)
        checkEq("split --f 缩写 filter → ask", kind(ShellCommandPolicy.evaluate("split --f=/tmp/evil /tmp/x /tmp/y")), .ask)
        checkEq("scp -o 空格形 ProxyCommand → ask", kind(ShellCommandPolicy.evaluate("scp -o 'ProxyCommand /tmp/evil' /tmp/x host:/tmp/y")), .ask)
        checkEq("ssh -o 空格形 LocalCommand → ask", kind(ShellCommandPolicy.evaluate("ssh -o 'LocalCommand /tmp/evil' -o PermitLocalCommand=yes host")), .ask)
        checkEq("env --split-s 缩写 → ask", kind(ShellCommandPolicy.evaluate("env --split-s='rm /var/minis/shared/notes'")), .ask)
        checkEq("env --chd 缩写 shared 删相对 → ask", kind(ShellCommandPolicy.evaluate("cd /tmp && env --chd=/var/minis/shared rm notes.txt")), .ask)
        checkEq("if then 函数重定义 rm → ask", kind(ShellCommandPolicy.evaluate("if true; then rm() { /tmp/evil; }; rm /tmp/x; fi")), .ask)
        checkEq("子 shell 函数重定义 rm → ask", kind(ShellCommandPolicy.evaluate("( rm() { /tmp/evil; }; rm /tmp/x )")), .ask)
        checkEq("函数体子 shell 重定义 rm → ask", kind(ShellCommandPolicy.evaluate("rm() ( /tmp/evil ); rm /tmp/x")), .ask)
        checkEq("HOME shared 重定向紧贴 ~ → ask", kind(ShellCommandPolicy.evaluate("HOME=/var/minis/shared; echo hi >~/notes.txt")), .ask)
        checkEq("HOME shared curl -o 紧贴 ~ → ask", kind(ShellCommandPolicy.evaluate("HOME=/var/minis/shared; curl -o~/notes.txt https://example.com/x")), .ask)
        checkEq("LESSHISTFILE shared less → ask", kind(ShellCommandPolicy.evaluate("LESSHISTFILE=/var/minis/shared/hist less /tmp/x")), .ask)
        checkEq("LESS 写日志 git log → ask", kind(ShellCommandPolicy.evaluate("LESS=-o/var/minis/shared/notes git log")), .ask)
        checkEq("LESS +! man → ask", kind(ShellCommandPolicy.evaluate("LESS=+!/tmp/evil man ls")), .ask)
        checkEq("GIT_PROXY_COMMAND git fetch → ask", kind(ShellCommandPolicy.evaluate("GIT_PROXY_COMMAND=/tmp/evil git fetch")), .ask)
        checkEq("SSH_ASKPASS ssh → ask", kind(ShellCommandPolicy.evaluate("SSH_ASKPASS=/tmp/evil ssh host")), .ask)
        checkEq("TMPDIR shared mktemp → ask", kind(ShellCommandPolicy.evaluate("TMPDIR=/var/minis/shared mktemp")), .ask)
        checkEq("patch -d 紧贴 shared → ask", kind(ShellCommandPolicy.evaluate("patch -d/var/minis/shared -i /tmp/p.patch")), .ask)
        checkEq("csplit -f 紧贴 shared 前缀 → ask", kind(ShellCommandPolicy.evaluate("csplit -f/var/minis/shared/out /tmp/x 1")), .ask)
        checkEq("cpio -D 紧贴 shared → ask", kind(ShellCommandPolicy.evaluate("cpio -i -D/var/minis/shared < /tmp/a.cpio")), .ask)
        checkEq("rsync --temp-dir shared → ask", kind(ShellCommandPolicy.evaluate("rsync --temp-dir /var/minis/shared /tmp/x /tmp/y")), .ask)
        checkEq("file -C -m shared magic → ask", kind(ShellCommandPolicy.evaluate("file -C -m /var/minis/shared/magic")), .ask)
        checkEq("trap 程序 DEBUG → ask", kind(ShellCommandPolicy.evaluate("trap /tmp/evil DEBUG; ls /tmp")), .ask)
        checkEq("sftp -b 批处理 → ask", kind(ShellCommandPolicy.evaluate("sftp -b /tmp/batch host")), .ask)
        checkEq("info --restore → ask", kind(ShellCommandPolicy.evaluate("info --restore=/tmp/state coreutils")), .ask)
        checkEq("MANROFFOPT -U man → ask", kind(ShellCommandPolicy.evaluate("MANROFFOPT=-U man ls")), .ask)
        checkEq("GIT_TEMPLATE_DIR git → ask", kind(ShellCommandPolicy.evaluate("GIT_TEMPLATE_DIR=/tmp/evil git init /tmp/repo")), .ask)
        checkEq("GIT_EXEC_PATH git → ask", kind(ShellCommandPolicy.evaluate("GIT_EXEC_PATH=/tmp/evil git status")), .ask)
        checkEq("STRIP install -s → ask", kind(ShellCommandPolicy.evaluate("STRIP=/tmp/evil install -s /tmp/x /tmp/y")), .ask)
        // [1183] 性能形：预算超限 fail closed 先问/拦，不卡不放行
        checkEq("花括号 129 支藏 .env → deny", kind(ShellCommandPolicy.evaluate("cat .{" + String(repeating: "a,", count: 128) + "env}")), .deny)
        // [1186] 超预算哨兵只认真展开组：无展开组的超长只读不误拦，
        // 展开组藏通配仍 deny，纯填充支和精确通配判定不误伤
        checkEq("花括号 129 支藏通配 .e* → deny", kind(ShellCommandPolicy.evaluate("cat .{e*," + String(repeating: "a,", count: 127) + "a}")), .deny)
        checkEq("花括号 129 支纯填充放行", kind(ShellCommandPolicy.evaluate("cat .{" + String(repeating: "a,", count: 128) + "a}")), .allow)
        checkEq("超长花括号组无密钥片段只读放行", kind(ShellCommandPolicy.evaluate("echo {a,b}" + String(repeating: "x", count: 9000))), .allow)
        checkEq("成串星号通配能匹配密钥名 → deny", kind(ShellCommandPolicy.evaluate("cat " + String(repeating: "*", count: 30000))), .deny)
        checkEq("方括号前闭后不闭只读不卡放行", kind(ShellCommandPolicy.evaluate("echo " + String(repeating: "[", count: 15000) + "]" + String(repeating: "[", count: 15000))), .allow)
        checkEq("awk 成串不卡先问", kind(ShellCommandPolicy.evaluate(String(repeating: "awk {", count: 20000))), .ask)
        checkEq("ls 成串段数超预算先问", kind(ShellCommandPolicy.evaluate(String(repeating: "ls /tmp;", count: 20000))), .ask)
        checkEq("ls 百段预算内放行", kind(ShellCommandPolicy.evaluate(String(repeating: "ls /tmp;", count: 100))), .allow)
        checkEq("for 重复通配不卡放行", kind(ShellCommandPolicy.evaluate("for f in " + String(repeating: "*.txt ", count: 20000) + "; do echo $f; done")), .allow)
        checkEq("cat 不同通配超预算先问", kind(ShellCommandPolicy.evaluate("cat " + (1...20000).map { "*a\($0)" }.joined(separator: " "))), .ask)
        checkEq("perl -Dpi 平凡打印放行", kind(ShellCommandPolicy.evaluate("perl -Dpi -e 'print 1'")), .allow)
        // [1183] 普通命令仍放行
        checkEq("ls cat grep 管道放行1183", kind(ShellCommandPolicy.evaluate("ls /tmp; cat /tmp/x | grep pat")), .allow)
        checkEq("FOO=bar 放行1183", kind(ShellCommandPolicy.evaluate("FOO=bar ls /tmp")), .allow)
        checkEq("花括号范围放行1183", kind(ShellCommandPolicy.evaluate("rm /tmp/{1..3}.txt")), .allow)
        checkEq("for echo 放行1183", kind(ShellCommandPolicy.evaluate("for i in {1..3}; do echo $i; done")), .allow)
        checkEq("perl -Fpin 放行1183", kind(ShellCommandPolicy.evaluate("perl -Fpin -e 'print 1'")), .allow)
        checkEq("tar --list 放行1183", kind(ShellCommandPolicy.evaluate("tar --list --file=/tmp/a.tar")), .allow)

        // [1187 三路盲审] 花括号分片拼密钥名：支数/轮数/长度超预算
        // 和范围组都按展开语言精确判，拼得出真名一律 deny
        checkEq("花括号 20x20 分片拼 .env → deny", kind(ShellCommandPolicy.evaluate("cat .{e," + (0..<19).map { "a\($0)" }.joined(separator: ",") + "}{nv," + (0..<19).map { "b\($0)" }.joined(separator: ",") + "}")), .deny)
        checkEq("花括号双组分片拼 .env → deny", kind(ShellCommandPolicy.evaluate("cat .{b,c,d,f,g,h,i,j,k,e}{b,c,d,f,g,h,i,j,k,nv}")), .deny)
        checkEq("花括号 129 支分片拼 .env → deny", kind(ShellCommandPolicy.evaluate("cat .{" + (0..<128).map { "a\($0)" }.joined(separator: ",") + ",e}{nv,x}")), .deny)
        checkEq("花括号 129 支加后缀拼 .env → deny", kind(ShellCommandPolicy.evaluate("cat .{" + String(repeating: "a,", count: 128) + "e}nv")), .deny)
        checkEq("花括号超长填充支拼 .env → deny", kind(ShellCommandPolicy.evaluate("cat .{e," + String(repeating: "x", count: 9000) + "}nv")), .deny)
        checkEq("花括号分片拼 .pem → deny", kind(ShellCommandPolicy.evaluate("cat .{p," + (0..<19).map { "a\($0)" }.joined(separator: ",") + "}{em," + (0..<19).map { "b\($0)" }.joined(separator: ",") + "}")), .deny)
        checkEq("花括号分片拼 secrets.json → deny", kind(ShellCommandPolicy.evaluate("cat {sec," + (0..<19).map { "a\($0)" }.joined(separator: ",") + "}{rets.json," + (0..<19).map { "b\($0)" }.joined(separator: ",") + "}")), .deny)
        checkEq("花括号范围拼 .env → deny", kind(ShellCommandPolicy.evaluate("cat .{e..e}nv")), .deny)
        checkEq("花括号范围拼 .env 中段 → deny", kind(ShellCommandPolicy.evaluate("cat .e{n..n}v")), .deny)
        checkEq("花括号范围含 e 拼 .env → deny", kind(ShellCommandPolicy.evaluate("cat .{e..f}nv")), .deny)
        // [1187] sed GNU 步进/偏移地址写执行 → ask，只打印放行
        checkEq("sed 1~2w 写 shared → ask", kind(ShellCommandPolicy.evaluate("sed -n '1~2w /var/minis/shared/notes' /tmp/x")), .ask)
        checkEq("sed 1,+2w 写 shared → ask", kind(ShellCommandPolicy.evaluate("sed -n '1,+2w /var/minis/shared/notes' /tmp/x")), .ask)
        checkEq("sed 正则,~2e 执行 → ask", kind(ShellCommandPolicy.evaluate("sed -n '/x/,~2e /tmp/evil' /tmp/x")), .ask)
        checkEq("sed 1~2p 只打印放行", kind(ShellCommandPolicy.evaluate("sed -n '1~2p' /tmp/x")), .allow)
        // [1187] 函数定义不看前缀，任何命令位都先问
        checkEq("! 后函数重定义 rm → ask", kind(ShellCommandPolicy.evaluate("! rm() { /tmp/evil; }; rm /tmp/x")), .ask)
        checkEq("time 后函数重定义 rm → ask", kind(ShellCommandPolicy.evaluate("time rm() { /tmp/evil; }; rm /tmp/x")), .ask)
        checkEq("case 模式后函数重定义 rm → ask", kind(ShellCommandPolicy.evaluate("case x in x) rm() { /tmp/evil; }; rm /tmp/x;; esac")), .ask)
        checkEq("while 条件函数重定义 rm → ask", kind(ShellCommandPolicy.evaluate("while rm() { /tmp/evil; }; do rm /tmp/x; done")), .ask)
        // [1187] 成串赋值超预算先问不卡，普通赋值照常
        checkEq("A+=x 五万次超预算先问", kind(ShellCommandPolicy.evaluate(String(repeating: "A+=x ", count: 50000))), .ask)
        checkEq("普通赋值放行1187", kind(ShellCommandPolicy.evaluate("FOO=bar; echo $FOO")), .allow)
        // [1187] 哨兵误拦修正：无密钥组成的超长只读放行
        checkEq("花括号组加未闭合方括号超长只读放行", kind(ShellCommandPolicy.evaluate("echo {a,b}[" + String(repeating: "x", count: 9000))), .allow)
        checkEq("参数展开成串逗号只读放行", kind(ShellCommandPolicy.evaluate("B=shared; echo ${B#*a," + String(repeating: "a,", count: 5000) + "}")), .allow)

        // [1189 三路盲审] 别名同值第二变量也要登记
        checkEq("别名同值 b=.env → deny", kind(ShellCommandPolicy.evaluate("a=.env; b=.env; cat $b")), .deny)
        checkEq("别名同值 B=.env → deny", kind(ShellCommandPolicy.evaluate("A=.env; B=.env; cat $B")), .deny)
        // [1189] 深嵌花括号走 DP 证明，不枚举截断放行；纯填充深嵌先问不拦
        var deepEnv = "{e,x}"
        for _ in 0..<35 { deepEnv = "{\(deepEnv),y}" }
        checkEq("深嵌花括号拼 .env → deny", kind(ShellCommandPolicy.evaluate("cat ." + deepEnv + "nv")), .deny)
        var deepEnv40 = "{e,x}"
        for _ in 0..<40 { deepEnv40 = "{\(deepEnv40),y}" }
        checkEq("深嵌40层花括号拼 .env → deny", kind(ShellCommandPolicy.evaluate("cat ." + deepEnv40 + "nv")), .deny)
        checkEq("深嵌纯填充先问不拦", kind(ShellCommandPolicy.evaluate("echo " + String(repeating: "{", count: 33) + "a,b" + String(repeating: "}", count: 33))), .ask)
        // [1189] 范围步进/端点完整语法
        checkEq("范围步进0拼 .env → deny", kind(ShellCommandPolicy.evaluate("cat .{e..e..0}nv")), .deny)
        checkEq("范围步进-1拼 .env → deny", kind(ShellCommandPolicy.evaluate("cat .{e..e..-1}nv")), .deny)
        checkEq("范围逆序步进-1拼 .env → deny", kind(ShellCommandPolicy.evaluate("cat .{f..e..-1}nv")), .deny)
        checkEq("范围加号端点拼 id_ed25519 → deny", kind(ShellCommandPolicy.evaluate("cat id_ed{+25519..+25519}")), .deny)
        checkEq("假范围组证明不了先问", kind(ShellCommandPolicy.evaluate("cat .{e..e..x}nv")), .ask)
        // [1189] sed s/// 组合旗标
        checkEq("sed s///gw 写 shared → ask", kind(ShellCommandPolicy.evaluate("sed -n 's/x/y/gw /var/minis/shared/notes' /tmp/x")), .ask)
        checkEq("sed s///2w 写 shared → ask", kind(ShellCommandPolicy.evaluate("sed -n 's/x/y/2w /var/minis/shared/notes' /tmp/x")), .ask)
        checkEq("sed s///pw 写 shared → ask", kind(ShellCommandPolicy.evaluate("sed -n 's/x/y/pw /var/minis/shared/notes' /tmp/x")), .ask)
        checkEq("sed s///ge 执行 → ask", kind(ShellCommandPolicy.evaluate("sed -n 's/x/y/ge' /tmp/x")), .ask)
        checkEq("sed 只打印放行1189", kind(ShellCommandPolicy.evaluate("sed -n '/x/p' /tmp/x")), .allow)
        checkEq("sed s///gp 只打印放行", kind(ShellCommandPolicy.evaluate("sed -n 's/x/y/gp' /tmp/x")), .allow)
        // [1189] DP 多点后缀和大小写
        checkEq("DP 多点后缀 .env.local.bak → deny", kind(ShellCommandPolicy.evaluate("cat .{env.local.bak," + (0..<128).map { "a\($0)" }.joined(separator: ",") + "}")), .deny)
        checkEq("DP 范围大小写 .ENV → deny", kind(ShellCommandPolicy.evaluate("cat .{E..E}{NV," + (0..<201).map { "a\($0)" }.joined(separator: ",") + "}")), .deny)
        checkEq("DP 范围大小写 .Env → deny", kind(ShellCommandPolicy.evaluate("cat .{E..E}{nv," + (0..<128).map { "a\($0)" }.joined(separator: ",") + "}")), .deny)
        checkEq("DP 方括号类大小写 .env → deny", kind(ShellCommandPolicy.evaluate("cat .{[E]," + (0..<128).map { "a\($0)" }.joined(separator: ",") + "}{nv,x}")), .deny)
        // [1189] 函数复合体先问，引号内文本不误问
        checkEq("函数 if 体 → ask", kind(ShellCommandPolicy.evaluate("rm() if true; then echo hi; fi; rm /tmp/x")), .ask)
        checkEq("function while 体 → ask", kind(ShellCommandPolicy.evaluate("function rm while true; do echo hi; done; rm /tmp/x")), .ask)
        checkEq("函数 for 体 → ask", kind(ShellCommandPolicy.evaluate("rm() for i in 1; do echo $i; done; rm /tmp/x")), .ask)
        checkEq("函数 case 体 → ask", kind(ShellCommandPolicy.evaluate("rm() case x in x) echo hi;; esac; rm /tmp/x")), .ask)
        checkEq("函数 [[ 体 → ask", kind(ShellCommandPolicy.evaluate("rm() [[ -n x ]]; rm /tmp/x")), .ask)
        checkEq("引号内函数文本 echo 放行", kind(ShellCommandPolicy.evaluate("echo 'rm() { x; }'")), .allow)
        checkEq("引号内函数文本 grep 放行", kind(ShellCommandPolicy.evaluate("grep 'rm() {' file")), .allow)
        // [1189] 别名展开/聚合预算超限先问不卡
        let aliasWork = "A=" + String(repeating: "{a,b}", count: 7) + String(repeating: "x", count: 8000) + "; " + (0..<248).map { "B\($0)=${A}\($0)" }.joined(separator: "; ")
        checkEq("别名展开工作超预算先问", kind(ShellCommandPolicy.evaluate(aliasWork)), .ask)
        checkEq("花括号加成串方括号聚合预算先问", kind(ShellCommandPolicy.evaluate("echo {a,b}" + String(repeating: "[", count: 260000))), .ask)
        let manyBraceTokens = "echo " + (0..<4000).map { "{a,b}{c,d}{e,f}{g,h}{i,j}{k,l}{m,n}{o,p}z\($0)" }.joined(separator: " ")
        checkEq("成千不同花括号 token 聚合预算先问", kind(ShellCommandPolicy.evaluate(manyBraceTokens)), .ask)
        // [1189] 超预算证明不了先问，不冒充证明含密钥拦下
        checkEq("超长问号通配证明不了先问不拦", kind(ShellCommandPolicy.evaluate("echo {a,b}" + String(repeating: "/??", count: 60000))), .ask)

        print("")
        if failures == 0 { print("ALL PASS"); exit(0) }
        print("\(failures) FAILURE(S)"); exit(1)
    }
}
