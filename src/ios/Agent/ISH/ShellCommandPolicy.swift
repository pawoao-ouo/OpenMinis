import Foundation

// MARK: - [P0-8] 执行安全的最小规矩
//
// 三档，按「不许 → 先问 → 允许」的顺序判，不许的永远赢：
//   · 不许（deny）：读密钥文件、fork 炸弹、清盘根目录。用户改不了，仓库内容也改不了。
//   · 先问（ask）：删整棵树、格式化、强制推、改系统目录、关机重启。用户点了才跑，
//     选了「本次会话不再问」才在这一次会话里放行（每次新会话重新问，和 Gemini CLI
//     的 YOLO 一样不写进默认配置）。
//   · 允许（allow）：其余。
//
// 这一层是纯函数，不碰 UI、不读全局状态，好单独测。
enum ShellPolicyDecision: Equatable {
    case allow
    case ask(reason: String)
    case deny(reason: String)
}

enum ShellCommandPolicy {

    // MARK: - 判定入口

    static func evaluate(_ command: String) -> ShellPolicyDecision {
        let normalized = normalize(command)
        guard !normalized.isEmpty else { return .allow }

        // 1. 不许：读密钥
        if let hit = secretReadHit(in: normalized) {
            return .deny(reason: "读取密钥类文件被拦下（\(hit)）。密钥、证书、.env 里的值不许进对话，也不许进日志。要核对某个变量在不在，用 [ -n \"$VAR\" ] 判断，不要打印值。")
        }
        // 2. 不许：fork 炸弹 / 清盘根目录
        if let hit = hardDenyHit(in: normalized) ?? rootWipeHit(in: normalized) {
            return .deny(reason: "这条命令被硬拦下（\(hit)），它会搞崩整个容器或清掉根文件系统，没有商量的余地。")
        }
        // 3. 先问：危险但用户可能真的想做
        if let hit = dangerHit(in: normalized) {
            return .ask(reason: hit)
        }
        return .allow
    }

    // MARK: - 规范化

    /// 压掉换行、续行、多余空白和引号，让正则不必考虑 shell 的排版差异。
    private static func normalize(_ command: String) -> String {
        var s = command.replacingOccurrences(of: "\\\n", with: " ")
        s = s.replacingOccurrences(of: "\n", with: " ; ")
        s = s.replacingOccurrences(of: "\"", with: "")
        s = s.replacingOccurrences(of: "'", with: "")
        s = s.replacingOccurrences(of: "\t", with: " ")
        while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
        return s.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - 密钥文件

    /// 密钥类文件的名字清单。
    ///
    /// 用途变了：以前它是「黑名单的一半」——命中名字再配一个读命令清单才拦，
    /// 于是 `cat .e*`、`f=.env; cat $f`、`echo .env | xargs cat`、
    /// `ln .env x && cat x`、`jq . secrets.json`、`source .env` 全都能绕。
    /// 补读命令清单永远补不完。
    ///
    /// 现在反过来了：**一段命令里只要出现密钥名（含通配、含变量间接引用），
    /// 默认就拦**，只有「纯写」和「纯清理」两种明确不读内容的形态放行。
    private static let secretFileNames: [String] = [
        ".env", ".env.local", ".env.production", ".env.development", ".env.staging",
        "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519",
        ".netrc", "credentials.json", "secrets.json", "secrets.yml", "secrets.yaml",
        "secrets.toml", "secret.json", "server.pem", "client.pem", "key.pem",
        "client.key", ".npmrc", ".git-credentials", "hosts.yml", "mobileprovision",
        "config.json",
    ]

    /// 出现这些形态也算「提到了密钥文件」。比逐字符精确匹配宽，因为
    /// 我们要的是「可能读到密钥就拦」，不是「精确证明它读了」。
    private static let secretNamePatterns: [String] = [
        #"(^|[/\s(\[{=:,])\.env(\.[\w-]+)?($|[\s;|&>*?\[)}`])"#,
        #"\.pem($|[\s;|&>`])"#,
        #"\.key($|[\s;|&>`])"#,
        #"\.p12($|[\s;|&>`])"#,
        #"\.pfx($|[\s;|&>`])"#,
        #"\.keystore($|[\s;|&>`])"#,
        #"(^|[/\s])id_(rsa|dsa|ecdsa|ed25519)($|[\s;|&>`])"#,
        #"(^|[/\s])\.netrc($|[\s;|&>`])"#,
        #"credentials\.json"#,
        #"\.aws/credentials"#,
        #"\.ssh/id_"#,
        #"mobileprovision"#,
        #"(^|[/\s(\[{=:,])secrets?\.(ya?ml|json|toml)($|[\s;|&>*?\[`])"#,
        #"etc/shadow"#,
        #"\.config/gh/hosts\.ya?ml"#,
        #"\.docker/config\.json"#,
        #"(^|[/\s])\.npmrc($|[\s;|&>`])"#,
        #"\.kube/config"#,
        #"\.git-credentials"#,
    ]

    /// 纯清理：这些命令只动文件本身，不读内容。
    /// `mv` 和 `ln` 故意不在里面——它们不改内容，但能把密钥换个名字，
    /// 后面 `cat 新名` 就绕开了名字规则。
    private static let cleanupPrefixes = ["rm ", "chmod ", "chown ", "touch ",
                                          "mkdir ", "rmdir ", "unlink "]

    /// 写入前缀：只有「往密钥文件里写」才算纯写。
    private static let writerPrefixes = ["echo ", "printf ", "cat >", "cat >>", "tee "]

    /// 解释器：带 -e/-c 时整段就是一段代码，代码里提到密钥名一律拦。
    private static let interpreterPattern = #"\b(node|nodejs|perl|ruby|python3?|php|lua|deno|bun|osascript)\b"#

    /// 把一条命令切成「会被 shell 依次执行的最小单元」。
    ///
    /// 按 `;`、`&&`、`||`、换行切，但**不按 `|` 切**：管道是一条数据流，
    /// `echo .env | xargs cat` 单独看前半段只是「echo 一个字符串」，
    /// 合起来才看得出密钥内容被喂给了 cat。引号和反引号里的分隔符不算。
    static func commandSegments(_ command: String) -> [String] {
        var out: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var i = command.startIndex
        while i < command.endIndex {
            let ch = command[i]
            let next = command.index(after: i)
            if ch == "'" && !inDouble {
                inSingle.toggle(); current.append(ch); i = next; continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle(); current.append(ch); i = next; continue
            }
            if !inSingle && !inDouble {
                let isDoubleAmp = (ch == "&" && next < command.endIndex && command[next] == "&")
                let isDoubleBar = (ch == "|" && next < command.endIndex && command[next] == "|")
                if ch == ";" || ch == "\n" || ch == "&" || isDoubleBar {
                    out.append(current)
                    current = ""
                    i = (isDoubleAmp || isDoubleBar) ? command.index(after: next) : next
                    continue
                }
            }
            current.append(ch)
            i = next
        }
        out.append(current)
        return out.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    // MARK: - 通配与变量间接

    /// 一个 token 是不是「能匹配密钥文件名的通配」。
    /// `cat .e*`、`cat *.pem`、`head -3 id_*` 都算。
    static func globMatchesSecretName(_ token: String) -> Bool {
        guard token.contains("*") || token.contains("?") || token.contains("[") else { return false }
        // 只看 basename：`/root/.e*` 的 basename 是 `.e*`。
        let base = (token as NSString).lastPathComponent
        guard !base.isEmpty else { return false }
        var pattern = "^"
        for ch in base {
            switch ch {
            case "*": pattern += ".*"
            case "?": pattern += "."
            case "[": pattern += "["
            case "]": pattern += "]"
            default: pattern += NSRegularExpression.escapedPattern(for: String(ch))
            }
        }
        pattern += "$"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return false }
        for name in secretFileNames {
            let range = NSRange(name.startIndex..<name.endIndex, in: name)
            if re.firstMatch(in: name, options: [], range: range) != nil { return true }
        }
        return false
    }

    /// 整条命令里，哪些变量被赋过「密钥名」。
    ///
    /// `f=.env; cat $f` 这种：前一段只是给变量赋值，单看没有危害，
    /// 但后面 `$f` 展开出来就是密钥路径。先把这些变量名收齐，
    /// 判段时遇到 `$f` 就当出现密钥名。
    static func secretAliasNames(in command: String) -> Set<String> {
        var names = Set<String>()
        guard let re = try? NSRegularExpression(
            pattern: #"(?:^|[;&|(\s])(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=([^\s;&|)]+)"#) else { return names }
        let range = NSRange(command.startIndex..<command.endIndex, in: command)
        for m in re.matches(in: command, options: [], range: range) {
            guard let nameRange = Range(m.range(at: 1), in: command),
                  let valueRange = Range(m.range(at: 2), in: command) else { continue }
            let value = String(command[valueRange])
            if firstMatch(secretNamePatterns, in: value) != nil
                || globMatchesSecretName(value) {
                names.insert(String(command[nameRange]))
            }
        }
        return names
    }

    /// 这一段有没有提到密钥文件（名字、通配、或已知别名变量）。
    /// 命中返回命中的那个东西，用来给拦下的理由。
    static func secretReference(in segment: String, aliases: Set<String>) -> String? {
        if let hit = firstMatch(secretNamePatterns, in: segment) { return hit }
        // 通配形态
        for token in segment.split(whereSeparator: { " \t;|&()<>".contains($0) }) {
            let t = String(token)
            if globMatchesSecretName(t) { return t }
        }
        // 变量间接
        if !aliases.isEmpty {
            guard let re = try? NSRegularExpression(pattern: #"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?"#) else { return nil }
            let range = NSRange(segment.startIndex..<segment.endIndex, in: segment)
            for m in re.matches(in: segment, options: [], range: range) {
                guard let r = Range(m.range(at: 1), in: segment) else { continue }
                let name = String(segment[r])
                if aliases.contains(name) { return "$" + name }
            }
        }
        return nil
    }

    /// 这一段是不是「纯写」——只往密钥文件里写，不读出来。
    ///
    /// 「写」必须真的写到那个密钥文件里。`echo .env` 只是把字符串打到屏幕上，
    /// 不是写；`echo 'A=1' > .env` 才是写。少了这一步，
    /// `export K=.env; echo $K` 会被当成「写」放行——它其实把密钥路径打出来了。
    private static func isPureWriteOfSecret(_ segment: String) -> Bool {
        let trimmed = segment.trimmingCharacters(in: .whitespaces)
        guard writerPrefixes.contains(where: { trimmed.hasPrefix($0) }) else { return false }
        guard writesIntoTargetFile(trimmed) else { return false }
        // 命令替换、反引号、进程替换都是「先读再写」。
        if trimmed.contains("$(") || trimmed.contains("`") { return false }
        if trimmed.contains("<(") || trimmed.contains(">(") { return false }
        // 输入重定向的源是密钥文件 → 在读
        for source in redirectSources(trimmed) {
            if firstMatch(secretNamePatterns, in: source) != nil { return false }
            if globMatchesSecretName(source) { return false }
        }
        // 段内还有别的读动作（`cat > .env` 里的 cat 是写，排除掉再判）
        var stripped = trimmed
        if stripped.hasPrefix("cat >>") { stripped = String(stripped.dropFirst(6)) }
        else if stripped.hasPrefix("cat >") { stripped = String(stripped.dropFirst(5)) }
        // 管道后段在读：`echo .env | xargs cat`
        if stripped.contains("|") { return false }
        if firstMatch([#"\b(cat|bat|less|more|head|tail|strings|xxd|od|hexdump|nl|tac|grep|rg|ag|awk|sed|cut|sort|uniq|base32|base64|xargs|jq|source)\b"#], in: stripped) != nil {
            return false
        }
        return true
    }

    /// 这段的输出目标里，有没有一个就是密钥文件（`> .env`、`>> .env`、`tee .env`）。
    private static func writesIntoTargetFile(_ segment: String) -> Bool {
        // `> x` / `>> x` 的目标
        if let re = try? NSRegularExpression(pattern: #">>?\s*([^\s;|&<>]+)"#) {
            let range = NSRange(segment.startIndex..<segment.endIndex, in: segment)
            for m in re.matches(in: segment, options: [], range: range) {
                guard let r = Range(m.range(at: 1), in: segment) else { continue }
                let target = String(segment[r])
                if firstMatch(secretNamePatterns, in: target) != nil { return true }
                if globMatchesSecretName(target) { return true }
            }
        }
        // `tee x` / `tee -a x`：非选项参数就是目标文件
        let trimmed = segment.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("tee ") {
            for token in trimmed.split(separator: " ").dropFirst() {
                let t = String(token)
                if t.hasPrefix("-") { continue }
                if firstMatch(secretNamePatterns, in: t) != nil { return true }
                if globMatchesSecretName(t) { return true }
                break   // tee 的第一个非选项参数就是目标，其余是后续文件
            }
        }
        return false
    }

    /// 这一段是不是「纯清理」——只动文件本身，不读内容。
    private static func isPureCleanup(_ segment: String) -> Bool {
        let trimmed = segment.trimmingCharacters(in: .whitespaces)
        guard cleanupPrefixes.contains(where: { trimmed.hasPrefix($0) }) else { return false }
        // 清理命令里带命令替换或管道读，就不算纯清理了。
        if trimmed.contains("$(") || trimmed.contains("`") { return false }
        if trimmed.contains("|") { return false }
        return true
    }

    /// 取出一段里所有输入重定向的来源：`< x`、`<.env`、`0< file`。
    /// 跳过 `<(…)` 进程替换（那是另一个检查管的事）和 `2<&1` 这种 fd 复制。
    private static func redirectSources(_ segment: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"(^|[^0-9&])<\s*([^\s<>&|;(]+)"#) else { return [] }
        let range = NSRange(segment.startIndex..<segment.endIndex, in: segment)
        return re.matches(in: segment, options: [], range: range).compactMap { m in
            Range(m.range(at: 2), in: segment).map { String(segment[$0]) }
        }
    }

    /// 密钥判定的总入口：**默认拒绝**。
    ///
    /// 只要一段命令提到了密钥文件（名字 / 通配 / 别名变量），
    /// 除了「纯写」和「纯清理」两种明确不读内容的形态，一律拦。
    /// 不再问「这条命令像不像读」——那条路补不完（解释器、xargs、ln、source、
    /// jq、base32……每发现一个补一个，永远差一个）。
    private static func secretReadHit(in command: String) -> String? {
        let aliases = secretAliasNames(in: command)
        for segment in commandSegments(command) {
            // 纯赋值段（`f=.env`）只登记别名，不单独拦——
            // 真正危险的是后面用它的那一段。
            let trimmed = segment.trimmingCharacters(in: .whitespaces)
            if isAssignmentOnly(trimmed) { continue }
            guard let ref = secretReference(in: segment, aliases: aliases) else { continue }
            if isPureWriteOfSecret(segment) { continue }
            if isPureCleanup(segment) { continue }
            // 解释器带 -e/-c：整段就是一段代码，代码里出现密钥名直接拦，
            // 不管它「像不像」在读——`python3 -c "print(open('.env').read())"`
            // 这种以前靠 readCommandPatterns 里那条 open( 特判，太脆。
            if isInterpreterWithCode(segment) {
                return ref + "（解释器执行）"
            }
            return ref
        }
        return nil
    }

    /// 这一段是不是「解释器 + 内联代码」（`python3 -c`、`node -e`、`perl -e`）。
    /// 这种段里出现密钥名就没有安全的解释，直接拦。
    static func isInterpreterWithCode(_ segment: String) -> Bool {
        guard firstMatch([interpreterPattern], in: segment) != nil else { return false }
        guard let re = try? NSRegularExpression(pattern: #"(^|\s)-(e|c|E)\b"#) else { return false }
        let range = NSRange(segment.startIndex..<segment.endIndex, in: segment)
        return re.firstMatch(in: segment, options: [], range: range) != nil
    }

    /// 这一段是不是只有赋值（`f=.env`、`export K=.env`）。
    private static func isAssignmentOnly(_ segment: String) -> Bool {
        guard let re = try? NSRegularExpression(
            pattern: #"^(export\s+)?[A-Za-z_][A-Za-z0-9_]*=\S*$"#) else { return false }
        let range = NSRange(segment.startIndex..<segment.endIndex, in: segment)
        return re.firstMatch(in: segment, options: [], range: range) != nil
    }

    // MARK: - 硬禁止

    private static let hardDenyPatterns: [(String, String)] = [
        (#":\s*\(\s*\)\s*\{\s*:\s*\|\s*:\s*&\s*\}\s*;\s*:"#, "fork 炸弹"),
        (#"\brm\s+-[a-zA-Z]*[rR][a-zA-Z]*[fF][a-zA-Z]*\s+(-[a-zA-Z]+\s+)*/(\s|;|$|\*)"#, "删根目录"),
        (#"\brm\s+-[a-zA-Z]*[fF][a-zA-Z]*[rR][a-zA-Z]*\s+(-[a-zA-Z]+\s+)*/(\s|;|$|\*)"#, "删根目录"),
        (#"\bdd\b.*\bof=/dev/(disk|rdisk|sda|hda)"#, "往裸设备写"),
        (#"\bmkfs(\.\w+)?\b"#, "格式化文件系统"),
    ]

    /// [A-04] `/tmp/../`、`//`、`/a/b/../../` 都是同一个根。正则挡不住无穷变体，
    /// 把 rm 的目标做一次词法折叠，折到 "/" 就是清盘。
    private static func rootWipeHit(in command: String) -> String? {
        for segment in command.split(whereSeparator: { $0 == ";" || $0 == "|" }) {
            let part = String(segment)
            guard let re = try? NSRegularExpression(pattern: #"\brm\s+-[a-zA-Z]+\s+(.+)$"#),
                  let m = re.firstMatch(in: part, options: [],
                                        range: NSRange(part.startIndex..<part.endIndex, in: part)),
                  let r = Range(m.range(at: 1), in: part) else { continue }
            let slice = part[r]
            let raw = slice.split(whereSeparator: { $0 == " " || $0 == "\t" })
            var targets: [String] = []
            for piece in raw {
                let t = String(piece)
                if !t.hasPrefix("-") { targets.append(t) }
            }
            for t in targets where t.hasPrefix("/") && lexicallyResolvesToRoot(t) {
                return "删根目录"
            }
        }
        return nil
    }

    static func lexicallyResolvesToRoot(_ path: String) -> Bool {
        var stack: [String] = []
        for piece in path.split(separator: "/", omittingEmptySubsequences: true) {
            let part = String(piece)
            switch part {
            case ".": continue
            case "..": if !stack.isEmpty { stack.removeLast() }
            default: stack.append(part)
            }
        }
        return stack.isEmpty
    }

    private static func hardDenyHit(in command: String) -> String? {
        for (pattern, label) in hardDenyPatterns {
            if firstMatch([pattern], in: command) != nil { return label }
        }
        return nil
    }

    // MARK: - 需要先问

    private static let dangerPatterns: [(String, String)] = [
        (#"\brm\s+-[a-zA-Z]*[rR][a-zA-Z]*[fF]?\b"#, "递归删除"),
        (#"\brm\s+-[a-zA-Z]*[fF][a-zA-Z]*[rR]\b"#, "递归删除"),
        (#"\bgit\s+push\b.*(--force\b|--force-with-lease\b|\s-f\b)"#, "强制推送"),
        (#"\bgit\s+reset\s+--hard\b"#, "硬重置丢弃改动"),
        (#"\bgit\s+clean\s+-[a-zA-Z]*[fF][a-zA-Z]*[dD]"#, "清掉未跟踪文件"),
        (#"\b(shutdown|reboot|halt|poweroff)\b"#, "关机/重启"),
        (#"\bkill\s+-9\s+-1\b|\bpkill\s+-9\b"#, "强杀全部进程"),
        (#"\blaunchctl\b"#, "改系统服务"),
        (#"\bdefaults\s+write\b"#, "改系统配置"),
        (#"\bchmod\s+(-R\s+)?777\s+/"#, "把根目录改成 777"),
        (#"\bchown\b.*\s/(\s|$)"#, "改根目录属主"),
        (#"\b(curl|wget)\b.*\|\s*(sudo\s+)?(sh|bash)\b"#, "下载后直接执行"),
        (#"https?://[^\s|;]+\s*\|\s*(sudo\s+)?(sh|bash)\b"#, "下载后直接执行"),
        (#"\bapk\s+(del|remove)\s+(musl|busybox|alpine-base)\b"#, "删掉系统底座"),
        (#"\btruncate\s+-s\s*0\b"#, "清空文件内容"),
        (#"\bmv\b.*\s/(\s|$)"#, "移动整个根目录"),
    ]

    private static func dangerHit(in command: String) -> String? {
        for (pattern, label) in dangerPatterns {
            guard firstMatch([pattern], in: command) != nil else { continue }
            // 递归删除落在自己的临时地盘里不算危险：工作区、offloads、/tmp。
            // 不然每次清个编译目录都弹窗，问到最后她会习惯性点同意，反而更糟。
            if label == "递归删除" && isScopedDelete(command) { continue }
            return label
        }
        return nil
    }

    /// `rm -r*` 删的每一个路径都在允许的临时目录里，就放行。
    private static func isScopedDelete(_ command: String) -> Bool {
        guard let re = try? NSRegularExpression(pattern: #"\brm\s+-[a-zA-Z]+\s+(.+)$"#) else { return false }
        let range = NSRange(command.startIndex..<command.endIndex, in: command)
        guard let m = re.firstMatch(in: command, options: [], range: range),
              let r = Range(m.range(at: 1), in: command) else { return false }
        let allowed = ["/tmp/", "/var/minis/workspace/", "/var/minis/offloads/", "/var/tmp/"]
        let raw = command[r].split(separator: " ")
        var targets: [String] = []
        for piece in raw {
            let t = String(piece)
            if !t.hasPrefix("-") { targets.append(t) }
        }
        guard !targets.isEmpty else { return false }
        return targets.allSatisfy { t in
            allowed.contains { t.hasPrefix($0) || t == String($0.dropLast()) }
        }
    }

    // MARK: - 输出打码

    /// 输出和日志里出现密钥样子就打成 ••••。宁可多打，不可漏打。
    static func redactSecrets(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var s = text
        // 1. KEY=VALUE / token: VALUE 这类赋值，留键名，值打码
        s = replaceAll(#"(?i)\b(api[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|authorization|bearer|secret|password|passwd|client[_-]?secret|private[_-]?key)\b\s*[=:]\s*["']?([^\s"']{8,})"#,
                       in: s, template: "$1=••••")
        // 2. 常见前缀的令牌
        s = replaceAll(#"\bsk-[A-Za-z0-9_-]{16,}"#, in: s, template: "sk-••••")
        s = replaceAll(#"\bgh[pousr]_[A-Za-z0-9]{20,}"#, in: s, template: "gh•_••••")
        s = replaceAll(#"\bxox[baprs]-[A-Za-z0-9-]{10,}"#, in: s, template: "xox•-••••")
        s = replaceAll(#"\bAKIA[0-9A-Z]{16}\b"#, in: s, template: "AKIA••••")
        s = replaceAll(#"\bAIza[0-9A-Za-z_-]{35}\b"#, in: s, template: "AIza••••")
        s = replaceAll(#"\bgithub_pat_[A-Za-z0-9_]{20,}"#, in: s, template: "github_pat_••••")
        s = replaceAll(#"\bhf_[A-Za-z0-9]{20,}"#, in: s, template: "hf_••••")
        s = replaceAll(#"\bnpm_[A-Za-z0-9]{20,}"#, in: s, template: "npm_••••")
        s = replaceAll(#"\bpypi-[A-Za-z0-9_-]{20,}"#, in: s, template: "pypi-••••")
        // 裸 JWT：三段点分，base64url；只打有明显 token 形状的，别误伤普通句子。
        s = replaceAll(#"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"#, in: s, template: "eyJ••••.••••.••••")
        // 3. 私钥整块
        s = replaceAll(#"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#,
                       in: s, template: "-----BEGIN PRIVATE KEY-----（已打码）-----END PRIVATE KEY-----")
        return s
    }

    // MARK: - 正则小工具

    private static func firstMatch(_ patterns: [String], in text: String) -> String? {
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) else { continue }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if let m = re.firstMatch(in: text, options: [], range: range),
               let r = Range(m.range, in: text) {
                return String(text[r]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private static func replaceAll(_ pattern: String, in text: String, template: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return re.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}