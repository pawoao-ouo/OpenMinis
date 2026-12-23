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
        // 总长封顶：超大输入不让各层正则无界扫，带写语义与否都先问（fail closed）。
        if normalized.count > 262144 {
            return .ask(reason: "命令过长，先确认再跑")
        }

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
        // 单趟线性：旧写法 while contains("  ") 反复整串替换，
        // 成串空格直接平方级。语义不变：续行/换行/引号/tab/多空格归一。
        var out = ""
        out.reserveCapacity(min(command.count, 65536))
        var prevSpace = true
        var idx = command.startIndex
        while idx < command.endIndex {
            let ch = command[idx]
            let next = command.index(after: idx)
            if ch == "\\", next < command.endIndex, command[next] == "\n" {
                if !prevSpace { out.append(" "); prevSpace = true }
                idx = command.index(after: next)
                continue
            }
            switch ch {
            case "\n":
                if !prevSpace { out.append(" ") }
                out.append("; ")
                prevSpace = true
            case "\"", "'":
                break
            case " ", "\t", "\r":
                if !prevSpace { out.append(" "); prevSpace = true }
            default:
                out.append(ch)
                prevSpace = false
            }
            idx = next
        }
        return out.trimmingCharacters(in: .whitespaces)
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
        // 结尾补 `$` 和 `{`：`cat .env${IFS}` 里 .env 后面紧跟 $，
        // 以前不命中，变量展开就绕过去了。
        // 结尾字符集里的 `.` 是给「改名/备份」留的：`.env.example.bak`
        // 后面跟的是点，旧字符集不认，于是整条命令在正则这步就漏了。
        #"(^|[/\s(\[{=:,])\.env(\.[\w-]+)?($|[\s;|&>*?\[)}`${.])"#,
        #"\.pem($|[\s;|&>`${])"#,
        #"\.key($|[\s;|&>`${])"#,
        #"\.p12($|[\s;|&>`${])"#,
        #"\.pfx($|[\s;|&>`${])"#,
        #"\.keystore($|[\s;|&>`${])"#,
        #"(^|[/\s])id_(rsa|dsa|ecdsa|ed25519)($|[\s;|&>`${])"#,
        #"(^|[/\s])\.netrc($|[\s;|&>`${])"#,
        #"credentials\.json"#,
        #"\.aws/credentials"#,
        #"\.ssh/id_"#,
        #"mobileprovision"#,
        #"(^|[/\s(\[{=:,])secrets?\.(ya?ml|json|toml)($|[\s;|&>*?\[`${])"#,
        #"etc/shadow"#,
        #"\.config/gh/hosts\.ya?ml"#,
        #"\.docker/config\.json"#,
        #"(^|[/\s])\.npmrc($|[\s;|&>`${])"#,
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
            pattern: #"(?:^|[;&|(\s])(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)(\+?)=([^\s;&|)]+)"#) else { return names }
        // 先把反斜杠转义还原掉再收集别名。
        //
        // `f=\.env; cat $f` 里，值在文本上是 `\.env`，直接判命中不了名字规则，
        // 别名就登记不上；可 shell 真正赋给 f 的是 `.env`。
        // `f=.e; f+=\nv` 同理，追加片段 `\nv` 还原成 `nv` 才拼得出 `.env`。
        let plain = unescapeBackslashes(command)
        let range = NSRange(plain.startIndex..<plain.endIndex, in: plain)

        // 按出现顺序累积求值，不是逐条独立看。
        //
        // 逐条独立看的话 `f=.e; f=${f}nv; cat $f` 三条都不像密钥名：
        // `.e` 不是、`${f}nv` 也不是，但拼起来就是 `.env`。
        // 这里维护一张变量表，赋值时把右边里的变量按当前值展开，
        // 拼出的结果再判是不是密钥名。
        var values: [String: String] = [:]
        for m in re.matches(in: plain, options: [], range: range) {
            guard let nameRange = Range(m.range(at: 1), in: plain),
                  let opRange = Range(m.range(at: 2), in: plain),
                  let valueRange = Range(m.range(at: 3), in: plain) else { continue }
            let name = String(plain[nameRange])
            let isAppend = !plain[opRange].isEmpty
            let rawValue = String(plain[valueRange])
            let fragment = resolveVariables(in: stripBenignTemplates(rawValue), values: values)
            // `+=` 是追加：`f=.e; f+=nv` 拼出 `.env`。
            // 只认 `=` 的话，第二条会被当成把 f 重新赋成 `nv`，
            // 于是两条单看都不像密钥名，拼起来的那个真名就漏了。
            var resolved = isAppend ? ((values[name] ?? "") + fragment) : fragment
            if resolved.count > 16384 { resolved = String(resolved.prefix(16384)) }
            values[name] = resolved
            if firstMatch(secretNamePatterns, in: resolved) != nil
                || globMatchesSecretName(resolved)
                || expandedCandidates(resolved).contains(where: {
                    firstMatch(secretNamePatterns, in: $0) != nil && $0 != resolved
                }) {
                names.insert(name)
            }
        }
        return names
    }

    /// 把 `$name` / `${name} / ${name}x` 按已知值展开。
    /// 未知变量保留原样（不猜），展开后最多再走两轮，防止自引用打成死循环。
    static func resolveVariables(in text: String, values: [String: String]) -> String {
        var current = text
        for _ in 0..<3 {
            guard let re = try? NSRegularExpression(pattern: #"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?"#) else { return current }
            let range = NSRange(current.startIndex..<current.endIndex, in: current)
            let matches = re.matches(in: current, options: [], range: range)
            if matches.isEmpty { return current }
            var rebuilt = ""
            var cursor = current.startIndex
            var progressed = false
            for m in matches {
                guard let full = Range(m.range, in: current),
                      let nameRange = Range(m.range(at: 1), in: current) else { continue }
                rebuilt += String(current[cursor..<full.lowerBound])
                let name = String(current[nameRange])
                if let known = values[name] {
                    // 构造中封顶：先估长再拼，不把巨大串造出来再截。
                    if rebuilt.count + known.count > 16384 {
                        return String(rebuilt.prefix(16384))
                    }
                    rebuilt += known
                    progressed = true
                } else {
                    rebuilt += String(current[full])
                }
                cursor = full.upperBound
            }
            rebuilt += String(current[cursor...])
            // 展开封顶：自引用拼名不能把字符串撑爆
            if rebuilt.count > 16384 { return String(rebuilt.prefix(16384)) }
            current = rebuilt
            if !progressed { return current }
        }
        return current
    }

    /// 这一段有没有提到密钥文件（名字、通配、或已知别名变量）。
    /// 命中返回命中的那个东西，用来给拦下的理由。
    /// 去掉 shell 的反斜杠转义：`\.env` → `.env`、`.e\nv` → `.env`。
    ///
    /// 反斜杠在 shell 里就是「下一个字符照字面算」，所以 `cat \.env` 读的
    /// 就是 `.env`。判定前必须先还原，否则一条 `\` 就能让所有名字规则失效。
    static func unescapeBackslashes(_ text: String) -> String {
        var out = ""
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "\\" {
                let next = text.index(after: idx)
                if next < text.endIndex {
                    out.append(text[next])
                    idx = text.index(after: next)
                    continue
                }
            }
            out.append(ch)
            idx = text.index(after: idx)
        }
        return out
    }

    /// `.env.example` / `.sample` / `.template` 是给人抄的样板，不含真值。
    /// 把它们当成「提到了密钥名」是误伤——`cp .env.example .env` 是标准动作。
    /// 判定前先把这几类整段剥掉，别的地方不受影响。
    ///
    /// 后缀后面必须是空白、分隔符或结尾。`cat .env.example.bak` 不能被剥：
    /// 它是样板文件的一份**备份**，可能已经被人填进了真值。
    /// 只剥 `.env.example` 本身，不剥它的衍生物。
    private static let benignTemplatePattern = #"\.env\.(example|sample|template|dist)(?=$|[\s;|&()<>\]}])"#

    private static func stripBenignTemplates(_ text: String) -> String {
        guard let re = try? NSRegularExpression(pattern: benignTemplatePattern, options: [.caseInsensitive]) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return re.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: " ")
    }

    /// 「只看存在、不读内容」的命令：`ls .env`、`test -f .env`、`stat .env`。
    /// 这类不泄露值，降成放行。注意 `ls` 后面接的要是自己的参数——
    /// `ls .env | xargs cat` 会在切段后的后段被管道判定接住。
    /// `find` 只列名（-name/-iname/-path/-type）也算列名字；带 -exec/-execdir/-ok/-delete/-fprint 就不算，
    /// 那是执行或写盘。列出 `shared/together/*` 这类目录名单不是读密钥。
    private static let metadataCommandPrefixes = ["ls ", "test ", "[ ", "stat ", "du ", "df ", "file ", "find ", "fd "]
    private static let metadataCommandPattern = #"^\[?\s*(ls|test|stat|du|df|file|find|fd)\b"#

    static func secretReference(in segment: String, aliases: Set<String>) -> String? {
        // 先还原反斜杠转义：`cat \.env` 读的就是 `.env`。
        // 必须放在所有匹配之前，否则一个 `\` 就能让所有名字规则失效。
        let unescaped = unescapeBackslashes(segment)
        // 样板文件先剥掉：`.env.example` 不是密钥。
        let text = stripBenignTemplates(unescaped)
        if let hit = firstMatch(secretNamePatterns, in: text) { return hit }
        // 命令拼接先整段还原：`cat $(echo .e)nv` 里的替换横跨 token 边界，
        // 先切 token 就永远拼不回来。还原后再切。
        for restored in substituteLiteralCommandSubstitutions(text) {
            for token in restored.split(whereSeparator: { " \t;|&()<>".contains($0) }) {
                let t = String(token)
                for candidate in expandedCandidates(t) {
                    if globMatchesSecretName(candidate) { return candidate }
                    if firstMatch(secretNamePatterns, in: candidate) != nil { return candidate }
                }
            }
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
        // `cp .env.example .env` 是标准动作：拿样板生成真配置，写的是目标文件，
        // 源文件是样板不含真值。它不以写命令开头，单独认。
        if isCopyFromTemplate(trimmed) { return true }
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

    /// `cp .env.example .env` / `install .env.sample .env`：从样板拷成真配置。
    /// 源是样板（不含真值），目标是密钥文件，算纯写。
    private static func isCopyFromTemplate(_ segment: String) -> Bool {
        // 允许选项：`cp -f .env.example .env` 是标准动作，不能因为多了个 -f 就误拦。
        // 选项可以带参数：`install -m 600 .env.example .env` 里 `-m 600` 是
        // 两段。先试「带参数选项」，再试「纯开关选项」，两个都不行就不认。
        let optionAware = #"^(cp|install)\s+(?:(?:-\S+\s+\S+)\s+|(?:-\S+)\s+)*([^-\s]\S*)\s+([^\s]+)$"#
        guard let re = try? NSRegularExpression(pattern: optionAware) else { return false }
        let range = NSRange(segment.startIndex..<segment.endIndex, in: segment)
        guard let m = re.firstMatch(in: segment, options: [], range: range),
              let srcRange = Range(m.range(at: 2), in: segment),
              let dstRange = Range(m.range(at: 3), in: segment) else { return false }
        let source = String(segment[srcRange])
        let dest = String(segment[dstRange])
        guard let benign = try? NSRegularExpression(pattern: benignTemplatePattern, options: [.caseInsensitive]) else { return false }
        let sourceRange = NSRange(source.startIndex..<source.endIndex, in: source)
        guard benign.firstMatch(in: source, options: [], range: sourceRange) != nil else { return false }
        return firstMatch(secretNamePatterns, in: dest) != nil || globMatchesSecretName(dest)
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

    /// 这一段是不是「只看存在 / 只列名字」——不读内容。
    ///
    /// `ls .env`、`test -f .env`、`stat .env`、`ls *.json` 都算。
    /// 段里带管道或命令替换就不算了：`ls .env | xargs cat` 的读取在后段，
    /// 但 `ls $(cat .env)` 是当场读，不能放。
    private static func isMetadataOnly(_ segment: String) -> Bool {
        let trimmed = segment.trimmingCharacters(in: .whitespaces)
        guard let re = try? NSRegularExpression(pattern: metadataCommandPattern) else { return false }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard re.firstMatch(in: trimmed, options: [], range: range) != nil else { return false }
        // 带命令替换/反引号/进程替换/管道 → 不是纯看
        if trimmed.contains("$(") || trimmed.contains("`") { return false }
        if trimmed.contains("<(") || trimmed.contains(">(") { return false }
        if trimmed.contains("|") { return false }
        // 带输入重定向读内容 → 不是纯看
        if !redirectSources(trimmed).isEmpty { return false }
        // find/fd 列名可以，但 -exec / -ok / -delete / -fprintf 那些是执行或写盘，
        // 不能当"只看存在"。
        if firstMatch([#"(?:^|\s)(?:-(exec|execdir|ok|okdir|delete|fprint|fprintf|fls)\b)"#], in: trimmed) != nil {
            return false
        }
        if fdExecForm(trimmed.split(separator: " ").map(String.init)) {
            return false
        }
        return true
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
    /// 把命令里的「拼接」还原成可能的真实文件名。
    ///
    /// 覆盖三种拼法：
    ///   · 花括号展开：`cat .{env,txt}` → `.env` / `.txt`
    ///   · 命令替换拼名字：`cat $(echo .e)nv` → `.env`
    ///   · 分段赋值拼名字：`f=.e; f=${f}nv; cat $f` → `.env`
    /// 前两种在这里还原；第三种走 secretAliasNames 的累积求值。
    static func expandedCandidates(_ token: String) -> [String] {
        if token.count > 8192 { return [token] }
        var out = [token]
        // 花括号展开：逐个 {} 组替换成每个候选项
        var changed = true
        var guardCount = 0
        while changed && guardCount < 8 {
            changed = false
            guardCount += 1
            for current in out {
                guard let open = current.firstIndex(of: "{"),
                      let comma = current[open...].firstIndex(of: ","),
                      let close = current[open...].firstIndex(of: "}") else { continue }
                let prefix = String(current[current.startIndex..<open])
                let suffix = String(current[current.index(after: close)...])
                let body = String(current[current.index(after: open)..<close])
                let options = body.split(separator: ",").map(String.init)
                guard options.count >= 2 else { continue }
                // 支数封顶：填充支不能把候选表撑爆
                if out.count + options.count > 128 { return [token] }
                out.removeAll { $0 == current }
                for option in options {
                    out.append(prefix + option + suffix)
                }
                changed = true
                break
            }
        }
        // 命令替换：`$(echo .e)` / `` `echo .e` `` 这种「只输出一段字面量」的，
        // 直接把那段字面量填回去。复杂替换不猜，后面的 ask 兜底。
        var results: [String] = []
        for candidate in out {
            results.append(contentsOf: substituteLiteralCommandSubstitutions(candidate))
        }
        return results
    }

    /// `$(echo X)` → `X`，`` `echo X` `` → `X`。
    /// 只处理内部是 printf/echo 且有输出的简单形态，别的不动。
    static func substituteLiteralCommandSubstitutions(_ token: String) -> [String] {
        var results = [token]
        var guardCount = 0
        while guardCount < 6 {
            guardCount += 1
            var progressed = false
            for current in results {
                // $(echo ...) / `echo ...`
                if let r = firstLiteralSubstitution(in: current) {
                    results.removeAll { $0 == current }
                    results.append(String(current[current.startIndex..<r.range.lowerBound])
                                   + r.literal
                                   + String(current[r.range.upperBound...]))
                    progressed = true
                    break
                }
            }
            if !progressed { break }
        }
        return results
    }

    private struct LiteralSubstitution {
        let range: Range<String.Index>
        let literal: String
    }

    private static func firstLiteralSubstitution(in text: String) -> LiteralSubstitution? {
        guard let re = try? NSRegularExpression(
            pattern: #"\$\(\s*(?:echo|printf)\s+['"]?([^'"')\s]+)['"]?\s*\)|`\s*(?:echo|printf)\s+([^`]+?)\s*`"#) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let m = re.firstMatch(in: text, options: [], range: range),
              let full = Range(m.range, in: text) else { return nil }
        let literal: String
        if m.range(at: 1).location != NSNotFound, let r = Range(m.range(at: 1), in: text) {
            literal = String(text[r])
        } else if m.range(at: 2).location != NSNotFound, let r = Range(m.range(at: 2), in: text) {
            literal = String(text[r])
        } else {
            return nil
        }
        // 只替换「纯字面量」：里面还有变量或管道就不猜。
        if literal.contains("$") || literal.contains("|") { return nil }
        return LiteralSubstitution(range: full, literal: literal)
    }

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
            // 只看存在/列出名字，不读内容：`ls .env`、`test -f .env`、`stat .env`。
            // 这类不泄露值，放行。`ls *.json` 同理——列个名字不是读。
            if isMetadataOnly(segment) { continue }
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
        // 组合旗标也算内联：python3 -Ic代码、perl -we代码、php -R代码。
        return firstMatch([#"(^|\s)-[A-Za-z]*[ecE](\s|\S)"#,
                           #"\bphp\b[^;|&]{0,256}\s-[A-Za-z]*[RBEF]"#],
                          in: segment) != nil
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
        (#"\bdd\b.{0,512}\bof=/dev/(disk|rdisk|sda|hda)"#, "往裸设备写"),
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
        (#"\bgit\s+push\b.{0,512}(--force\b|--force-with-lease\b|\s-f\b)"#, "强制推送"),
        (#"\bgit\s+reset\s+--hard\b"#, "硬重置丢弃改动"),
        (#"\bgit\s+clean\s+-[a-zA-Z]*[fF][a-zA-Z]*[dD]"#, "清掉未跟踪文件"),
        (#"\b(shutdown|reboot|halt|poweroff)\b"#, "关机/重启"),
        (#"\bkill\s+-9\s+-1\b|\bpkill\s+-9\b"#, "强杀全部进程"),
        (#"\blaunchctl\b"#, "改系统服务"),
        (#"\bdefaults\s+write\b"#, "改系统配置"),
        (#"\bchmod\s+(-R\s+)?777\s+/"#, "把根目录改成 777"),
        (#"\bchown\b.{0,512}\s/(\s|$)"#, "改根目录属主"),
        (#"\b(curl|wget)\b.{0,512}\|\s*(sudo\s+)?(sh|bash)\b"#, "下载后直接执行"),
        (#"https?://[^\s|;]+\s*\|\s*(sudo\s+)?(sh|bash)\b"#, "下载后直接执行"),
        (#"\bapk\s+(del|remove)\s+(musl|busybox|alpine-base)\b"#, "删掉系统底座"),
        (#"\btruncate\s+-s\s*0\b"#, "清空文件内容"),
        (#"\bmv\b.{0,512}\s/(\s|$)"#, "移动整个根目录"),
    ]

    /// [1127 打回 5] 一起听的数据文件（state.json / 曲库 / 歌词）正门都有确认：
    /// AI 删歌/删歌单走 together_delete 弹审批；shell 直接 rm/mv/改写就是绕过。
    /// 碰到这些路径的删改一律降成「先问」，她点头才跑。
    private static let togetherDataPaths = #"(/var/minis/(shared/)?(together|music)(/|\s|;|&|'|"|`|\)|\]|\}|,|:|$)|(^|[\s=:'"(])shared/(together|music)(/|\s|;|&|'|"|`|\)|\]|\}|,|:|$))"#

    /// 命令归一到「拼名也认得出」：解 ANSI-C 转义（$'tog\x65ther'、
    /// $'\164ogether'），展开简单变量赋值拼名（A=tog;B=ether;rm $A$B/x），
    /// 去掉引号/花括号/方括号/逗号（tog{ether,x}、[t]ogether、'tog'ether
    /// 都拼回 together），再去反斜杠。只用于一起听提及判定，不改原命令。
    static func togetherNormalized(_ command: String) -> String {
        var s = command
        var inputOverflow = false
        if s.count > 65536 {
            s = String(s.prefix(65536))
            inputOverflow = true
        }
        // ANSI-C / printf 式转义：\xNN 十六进制、\NNN 八进制
        if let re = try? NSRegularExpression(pattern: #"\\x([0-9a-fA-F]{2})"#) {
            for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
                if let r = Range(m.range, in: s), let vr = Range(m.range(at: 1), in: s),
                   let v = UInt8(s[vr], radix: 16) {
                    s.replaceSubrange(r, with: String(UnicodeScalar(v)))
                }
            }
        }
        if let re = try? NSRegularExpression(pattern: #"\\([0-7]{3})"#) {
            for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
                if let r = Range(m.range, in: s), let vr = Range(m.range(at: 1), in: s),
                   let v = UInt8(s[vr], radix: 8), v >= 0x20, v < 0x7f {
                    s.replaceSubrange(r, with: String(UnicodeScalar(v)))
                }
            }
        }
        // 命令替换拼名：$(echo tog)ether / `echo tog`ether / $(printf tog)
        // echo/printf 的开关（-n/-e）不是输出，printf 的格式串也不是：
        // $(echo -n r)m 拼的是 rm，$(printf %s r) 同理，
        // P=$(echo -n /var/minis/shared/tog) 的值也靠这步先还原。
        for pattern in [#"\$\(\s*(echo|printf)\s+([^)]*)\)"#, #"`\s*(echo|printf)\s+([^`]*)`"#] {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
                guard let full = Range(m.range, in: s),
                      let nameRange = Range(m.range(at: 1), in: s),
                      let innerRange = Range(m.range(at: 2), in: s) else { continue }
                var words = s[innerRange].split(separator: " ").map(String.init)
                    .filter { !$0.hasPrefix("-") }
                if s[nameRange] == "printf", let first = words.first, first.contains("%") {
                    words = Array(words.dropFirst())
                }
                s.replaceSubrange(full, with: words.joined(separator: " "))
            }
        }
        // ${IFS}/$IFS 是词分隔符：rm${IFS}/var/... 就是 rm /var/...
        s = s.replacingOccurrences(of: "${IFS}", with: " ")
        if let re = try? NSRegularExpression(pattern: #"\$IFS(?![A-Za-z0-9_])"#) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s),
                                            withTemplate: " ")
        }
        // 变量默认值拼名：${A:-tog}ether / ${A-tog} / ${A:=tog} / ${A:+tog}
        if let re = try? NSRegularExpression(pattern: #"\$\{[A-Za-z_][A-Za-z0-9_]*:?[-=+]([^}]*)\}"#) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1")
        }
        // 简单变量赋值展开：NAME=value / NAME+=value 按出现顺序累积
        // （R=r; R+=m 拼出 rm，V=va; V+=r 拼出 var），$NAME / ${NAME} 代回，
        // 迭代几轮认 A=tog B=$Aether 这类链式拼名。
        // 封顶：最多处理 64 个变量、单值 8192 字、展开总长 32768 字；
        // 超限就停展开并在末尾留一起听路径标记，带写语义时判定层先问，
        // 不挂不崩。
        var vars: [String: String] = [:]
        var varOrder: [String] = []
        var substitutionOverflow = inputOverflow
        // 参数展开通配的总工作预算：模式封顶 × 值封顶 × 逐长度 DP
        // 单次就能上亿格，重复展开更甚。跨长度/跨展开累计收费
        // （模式长 × 候选长），耗尽就溢出标记 fail closed。
        var globWorkBudget = 4000000
        if let re = try? NSRegularExpression(pattern: #"(?:^|[;|&\s])(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)(\+?)=([^\s;|&]+)"#) {
            for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
                guard let kr = Range(m.range(at: 1), in: s),
                      let opr = Range(m.range(at: 2), in: s),
                      let vr = Range(m.range(at: 3), in: s) else { continue }
                let name = String(s[kr])
                if vars[name] == nil {
                    if varOrder.count >= 64 { substitutionOverflow = true; continue }
                    varOrder.append(name)
                }
                var fragment = String(s[vr])
                if fragment.count > 8193 {
                    fragment = String(fragment.prefix(8193))
                    substitutionOverflow = true
                }
                vars[name] = s[opr].isEmpty ? fragment : ((vars[name] ?? "") + fragment)
                if let v = vars[name], v.count > 8192 {
                    vars[name] = String(v.prefix(8192))
                    substitutionOverflow = true
                }
            }
        }
        for _ in 0..<5 where !vars.isEmpty {
            var changed = false
            for k in varOrder {
                guard let v = vars[k] else { continue }
                if s.count > 32768 { substitutionOverflow = true; break }
                // 参数展开拼名：${B:1}/${B: -6} 截取、${B#?}/${B##x}/
                // ${B%x}/${B%%x*} 去头尾（通配）、${B/x/y} 替换、${#B} 长度，
                // 值已知就先算出来再认（B=xshared; rm /var/minis/${B#?}/together）。
                if s.contains("${\(k)") || s.contains("${#\(k)}") {
                    let forms: [(String, (NSTextCheckingResult, String) -> String?)] = [
                        ("\\$\\{" + k + ":\\s*(-?[0-9]+)(?:\\s*:\\s*(-?[0-9]+))?\\s*\\}", { m, text in
                            guard let or_ = Range(m.range(at: 1), in: text),
                                  let offRaw = Int(text[or_]) else { return nil }
                            // 先钳制再做加法：${B:1:9223372036854775807}
                            // 直接 start+len 会 Int 溢出崩掉。
                            let chars = Array(v)
                            let n = chars.count
                            let off = max(-n, min(n, offRaw))
                            let start = off < 0 ? n + off : off
                            var end = n
                            if m.range(at: 2).location != NSNotFound,
                               let lr = Range(m.range(at: 2), in: text),
                               let lenRaw = Int(text[lr]) {
                                let len = max(-n, min(n, lenRaw))
                                end = len < 0 ? max(start, n + len)
                                              : min(n, start + len)
                            }
                            return String(chars[start..<end])
                        }),
                        ("\\$\\{" + k + "(#{1,2}|%{1,2})([^}]*)\\}", { m, text in
                            guard let sr = Range(m.range(at: 1), in: text),
                                  let pr = Range(m.range(at: 2), in: text) else { return nil }
                            let op = String(text[sr])
                            let pat = String(text[pr])
                            if pat.isEmpty { return v }
                            // 通配模式封顶：超长模式不进 DP，溢出标记 fail closed。
                            if pat.count > 256 { substitutionOverflow = true; return v }
                            let chars = Array(v)
                            let limit = min(chars.count, 1024)
                            if op.hasPrefix("#") {
                                let lengths = op.count == 1
                                    ? Array(0...limit)
                                    : Array((max(0, chars.count - limit)...chars.count).reversed())
                                for len in lengths {
                                    let cost = pat.count * (len + 1)
                                    if cost > globWorkBudget {
                                        globWorkBudget = 0
                                        substitutionOverflow = true
                                        return v
                                    }
                                    globWorkBudget -= cost
                                    if Self.globPatternMatches(pat, String(chars[..<len])) {
                                        return String(chars[len...])
                                    }
                                }
                                return v
                            }
                            let lengths = op.count == 1
                                ? Array(0...limit)
                                : Array((max(0, chars.count - limit)...chars.count).reversed())
                            for len in lengths {
                                let cost = pat.count * (len + 1)
                                if cost > globWorkBudget {
                                    globWorkBudget = 0
                                    substitutionOverflow = true
                                    return v
                                }
                                globWorkBudget -= cost
                                if Self.globPatternMatches(pat, String(chars[(chars.count - len)...])) {
                                    return String(chars[..<(chars.count - len)])
                                }
                            }
                            return v
                        }),
                        ("\\$\\{" + k + "(//?)([^}/]*)/([^}]*)\\}", { m, text in
                            guard let opr = Range(m.range(at: 1), in: text),
                                  let fr = Range(m.range(at: 2), in: text),
                                  let tr = Range(m.range(at: 3), in: text) else { return nil }
                            let from = String(text[fr])
                            let to = String(text[tr])
                            if from.isEmpty { return v }
                            // 模式/替换串封顶，构造前先判，不造巨大输出。
                            if from.count > 256 || to.count > 8192 {
                                substitutionOverflow = true; return v
                            }
                            if from.contains("*") || from.contains("?") || from.contains("[") {
                                // 通配替换：找第一个能匹配 from 的子串换掉
                                let chars = Array(v)
                                guard chars.count <= 1024 else { return v }
                                var out = ""
                                var idx = 0
                                var replaced = false
                                while idx < chars.count {
                                    var matchedLen: Int? = nil
                                    if !replaced || text[opr] == "//" {
                                        for len in 1...min(64, chars.count - idx) {
                                            let cost = from.count * (len + 1)
                                            if cost > globWorkBudget {
                                                globWorkBudget = 0
                                                substitutionOverflow = true
                                                return v
                                            }
                                            globWorkBudget -= cost
                                            if Self.globPatternMatches(from, String(chars[idx..<(idx + len)])) {
                                                matchedLen = len
                                                break
                                            }
                                        }
                                    }
                                    if let len = matchedLen {
                                        if out.count + to.count > 32768 {
                                            substitutionOverflow = true; return v
                                        }
                                        out += to
                                        idx += len
                                        replaced = true
                                    } else {
                                        out.append(chars[idx])
                                        idx += 1
                                    }
                                }
                                return out
                            }
                            if v.count > globWorkBudget {
                                globWorkBudget = 0
                                substitutionOverflow = true
                                return v
                            }
                            globWorkBudget -= v.count
                            if text[opr] == "//" {
                                let occ = v.components(separatedBy: from).count - 1
                                if v.count + occ * max(0, to.count - from.count) > 32768 {
                                    substitutionOverflow = true; return v
                                }
                                return v.replacingOccurrences(of: from, with: to)
                            }
                            guard let r = v.range(of: from) else { return v }
                            return v.replacingCharacters(in: r, with: to)
                        }),
                        ("\\$\\{#" + k + "\\}", { _, _ in "\(v.count)" }),
                    ]
                    for (pattern, build) in forms {
                        guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
                        for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
                            if let r = Range(m.range, in: s), let out = build(m, s) {
                                s.replaceSubrange(r, with: out)
                                changed = true
                            }
                        }
                        if s.count > 32768 { substitutionOverflow = true; break }
                    }
                }
                if substitutionOverflow { break }
                if s.contains("${\(k)}") {
                    let placeholder = "${\(k)}"
                    let occ = s.components(separatedBy: placeholder).count - 1
                    if s.count + occ * max(0, v.count - placeholder.count) > 32768 {
                        substitutionOverflow = true; break
                    }
                    s = s.replacingOccurrences(of: placeholder, with: v)
                    changed = true
                }
                if s.contains("$\(k)"),
                   let re = try? NSRegularExpression(pattern: "\\$" + k + "(?![A-Za-z0-9_])") {
                    let allMatches = re.matches(in: s, range: NSRange(s.startIndex..., in: s))
                    if s.count + allMatches.count * v.count > 32768 {
                        substitutionOverflow = true; break
                    }
                    for m in allMatches.reversed() {
                        if let r = Range(m.range, in: s) {
                            s.replaceSubrange(r, with: v)
                            changed = true
                        }
                    }
                }
                if s.count > 32768 { substitutionOverflow = true; break }
            }
            if substitutionOverflow || !changed { break }
        }
        if substitutionOverflow {
            if s.count > 32768 { s = String(s.prefix(32768)) }
            s += " /var/minis/shared/together "
        }
        // 字符串拼接：'sha'+'red'（引号已被 normalize 去掉）拼回 shared，
        // getattr(z,'ext'+'ract') 拼回 extract。赋值 += 上面已处理完，
        // 这里只拼词字符之间的 +。
        if let re = try? NSRegularExpression(pattern: #"([A-Za-z0-9_/])\s*\+\s*([A-Za-z0-9_/])"#) {
            for _ in 0..<8 {
                let joined = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s),
                                                         withTemplate: "$1$2")
                if joined == s { break }
                s = joined
            }
        }
        // 花括号展开全部支：tog{x,ether} 两支都拼出来逐支认，空格拼接
        s = Self.braceExpanded(s)
        for ch in ["\\", "'", "\"", "`", "{", "}", "[", "]", ",", "$"] {
            s = s.replacingOccurrences(of: ch, with: "")
        }
        return s
    }

    /// 花括号全支展开，支间空格拼接供提及判定逐支认。封顶防爆炸：
    /// 变体超过 64 个或展开总长超过 16384 就停，原文返回（花括号构造
    /// 还在，展开构造判定层按位置决定问不问），不逐组指数展开。
    static func braceExpanded(_ s: String) -> String {
        if s.count > 16384 { return s }
        var variants = [s]
        var work = 0
        while variants.contains(where: { firstBraceGroup($0) != nil }) {
            var next: [String] = []
            for v in variants {
                guard let (range, branches) = firstBraceGroup(v) else {
                    next.append(v)
                    continue
                }
                for branch in branches {
                    var nv = v
                    nv.replaceSubrange(range, with: branch)
                    work += nv.count
                    if next.count >= 64 || work > 16384 { return s }
                    next.append(nv)
                }
            }
            variants = next
        }
        return variants.joined(separator: " ")
    }

    /// 文本里有没有 shared / minis 这一截路径（together/music
    /// 字面段走 literalMention 的位置判定，不在这里一刀切）。
    private static func isNearShared(_ text: String) -> Bool {
        firstMatch([#"(^|[/\s=:'"])(shared|minis)([/\s;|&'"`)\]}]|$)"#],
                   in: text) != nil
    }

    /// 剥路径 token 两端的标点（, : ` ] } ;），但段尾的 } 只在
    /// 花括号不配平（多出闭合）时才剥：musi{c..c}、share{d..d}
    /// 这类段尾 } 是花括号范围的一部分，剥掉就认不出展开名；
    /// together}（命令组收尾）那种多出的 } 照剥。段尾的 ] 同理：
    /// musi[a-z]、togethe[[:lower:]]、togethe[!x] 的段尾 ] 是
    /// 方括号类的闭合，剥掉就认不出通配名；只有多出的 ] 才剥。
    /// POSIX 类 [:lower:] 里的 ] 是类名的一部分，不算闭合外层；
    /// 类首的 ]（[]a]）是字面成员，也不算闭合。
    private static func trimPathPunct(_ text: String, extra: String = "") -> String {
        var t = Substring(text)
        while let first = t.first, ",:`]}".contains(first) || extra.contains(first) {
            t = t.dropFirst()
        }
        var braceBalance = 0
        for ch in t {
            if ch == "{" { braceBalance += 1 }
            if ch == "}" { braceBalance -= 1 }
        }
        // 方括号配平：多出的 ] 记负数，配平或未闭合都不剥段尾 ]。
        var bracketBalance = 0
        let chars = Array(t)
        var i = 0
        var inClass = false
        while i < chars.count {
            if inClass {
                if chars[i] == "[", i + 1 < chars.count, chars[i + 1] == ":" {
                    var k = i + 2
                    while k + 1 < chars.count && !(chars[k] == ":" && chars[k + 1] == "]") {
                        k += 1
                    }
                    if k + 1 < chars.count { i = k + 2; continue }
                }
                if chars[i] == "]" { inClass = false }
                i += 1
                continue
            }
            switch chars[i] {
            case "[":
                inClass = true
                i += 1
                if i < chars.count && (chars[i] == "!" || chars[i] == "^") { i += 1 }
                if i < chars.count && chars[i] == "]" { i += 1 }
                continue
            case "]":
                bracketBalance -= 1
            default:
                break
            }
            i += 1
        }
        while let last = t.last {
            if ",:`".contains(last) || extra.contains(last) {
                t = t.dropLast()
            } else if last == "]", bracketBalance < 0 {
                t = t.dropLast()
                bracketBalance += 1
            } else if last == "}", braceBalance < 0 {
                t = t.dropLast()
                braceBalance += 1
            } else {
                break
            }
        }
        return String(t)
    }

    /// 字面 together/music 段也要看位置，和通配同一规矩：
    /// 相对路径、挨着 shared/minis、在 /var/minis 底下才算提到；
    /// 绝对路径指向别处（rm /tmp/together/state.json、
    /// rm /tmp/music/a.mp3）不误伤。cd 过之后相对段照样算，
    /// 绝对路径指向别处 cd 过也不例外（token 本身已带位置）。
    private static func literalMention(_ normalized: String) -> Bool {
        let tokens = normalized.split(whereSeparator: { " \t;|&'\"()<>".contains($0) })
        for rawToken in tokens {
            var token = trimPathPunct(String(rawToken))
            if token.contains("://") { continue }
            if token.hasPrefix("~") { continue }
            if let eq = token.firstIndex(of: "=") {
                token = String(token[token.index(after: eq)...])
            }
            let parts = token.split(separator: "/", omittingEmptySubsequences: false)
                .map { trimPathPunct(String($0)) }
            let segs = parts.filter { !$0.isEmpty }
            if let first = segs.first, first == "HOME" || first == "$HOME" || first == "${HOME}" {
                continue
            }
            // 绝对路径只认锚在 /var/minis 底下的：/tmp/shared/together、
            // /tmp/together、~/music 都不是一起听数据，不误伤。
            if token.hasPrefix("/") {
                guard segs.count >= 2, segs[0] == "var", segs[1] == "minis" else { continue }
            }
            for seg in parts where seg == "together" || seg == "music" {
                return true
            }
        }
        return false
    }

    /// 花括号展开超限时看位置：构造落在 /var/minis 底下、挨着
    /// shared/minis、或是相对路径拼 together/music/shared，
    /// 才算提到；绝对路径指向别处（/tmp 填充支）放行。
    private static func braceOverflowMention(_ command: String) -> Bool {
        let tokens = command.split(whereSeparator: { " \t;|&'\"()<>".contains($0) })
        for rawToken in tokens where rawToken.contains("{") {
            var token = String(rawToken)
            if token.hasPrefix("~") { continue }
            if let eq = token.firstIndex(of: "=") {
                token = String(token[token.index(after: eq)...])
            }
            if token.hasPrefix("/") {
                // 绝对路径只认锚在 /var/minis 底下的（含 v{ar,...}/m{inis,...}
                // 这类头段花括号），/tmp 填充支放行。
                let segs = token.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                var budget = 1024
                if segs.count >= 2,
                   segmentCanMatch(segs[0], "var", budget: &budget),
                   segmentCanMatch(segs[1], "minis", budget: &budget) {
                    return true
                }
                continue
            }
            let lower = token.lowercased()
            if ["together", "music", "shared", "minis", "tog", "ether", "musi"]
                .contains(where: { lower.contains($0) }) { return true }
        }
        return false
    }

    private static func mentionPatternsMatch(_ normalized: String) -> Bool {
        if firstMatch([togetherDataPaths], in: normalized) != nil { return true }
        if literalMention(normalized) { return true }
        // 通配拼名：tog* / to*ether / t*her / musi* / t?gether 这类，
        // 字面字母是 together/music 的子序列且带 ?/*，就能匹配到真目录。
        // 但要看位置：挨着 shared/minis、或相对路径（当前目录不明，
        // 可能已 cd 进 shared）才算提到；绝对路径指向别处
        // （rm /tmp/to*、rm /tmp/tog*）不误伤。
        let tokens = normalized.split(whereSeparator: { " \t;|&'\"()<>".contains($0) })
        for rawToken in tokens where rawToken.contains("*") || rawToken.contains("?") {
            var token = String(rawToken)
            if token.contains("://") { continue }
            // NAME=/tmp/to*、--output=/tmp/to*：等号后面才是路径
            if let eq = token.firstIndex(of: "=") {
                token = String(token[token.index(after: eq)...])
            }
            if token.hasPrefix("~") { continue }
            let parts = token.split(separator: "/", omittingEmptySubsequences: false)
            let segs = parts.map(String.init).filter { !$0.isEmpty }
            if let first = segs.first, first == "HOME" || first == "$HOME" || first == "${HOME}" {
                continue
            }
            // 绝对路径只认锚在 /var/minis 底下的，/tmp/shared/tog* 指向别处
            if token.hasPrefix("/") {
                var budget = 1024
                guard segs.count >= 2,
                      segmentCanMatch(segs[0], "var", budget: &budget),
                      segmentCanMatch(segs[1], "minis", budget: &budget) else { continue }
            }
            for seg in parts
            where seg.contains("*") || seg.contains("?") {
                let letters = seg.filter { $0.isLetter }
                guard letters.count >= 2 else { continue }
                for target in ["together", "music"] {
                    var rest = Substring(target)
                    var ok = true
                    for ch in letters {
                        guard let pos = rest.firstIndex(of: ch) else { ok = false; break }
                        rest = rest[rest.index(after: pos)...]
                    }
                    if ok { return true }
                }
            }
        }
        return false
    }

    /// 第一个花括号组（{a,b,c}）的位置和各支；没有带逗号的组回 nil。
    /// 单趟扫描 + 栈：每个逗号只记给当时栈顶那一层，总量线性。
    /// 旧写法每个 { 都往后扫到尾，成串未闭合 { 直接平方级卡死。
    private static func firstBraceGroup(_ s: String) -> (Range<String.Index>, [String])? {
        let chars = Array(s)
        var stack: [(start: Int, commas: [Int])] = []
        var i = 0
        while i < chars.count {
            switch chars[i] {
            case "{":
                stack.append((start: i, commas: []))
            case ",":
                if !stack.isEmpty {
                    stack[stack.count - 1].commas.append(i)
                }
            case "}":
                if let frame = stack.popLast(), !frame.commas.isEmpty {
                    var branches: [String] = []
                    var prev = frame.start + 1
                    for comma in frame.commas {
                        branches.append(String(chars[prev..<comma]))
                        prev = comma + 1
                    }
                    branches.append(String(chars[prev..<i]))
                    let lo = s.index(s.startIndex, offsetBy: frame.start)
                    let hi = s.index(s.startIndex, offsetBy: i + 1)
                    return (lo..<hi, branches)
                }
            default:
                break
            }
            i += 1
        }
        return nil
    }

    /// 通配模式最少匹配几个字：* 算 0，? / 方括号类 / 字面各算 1。
    /// 超过 cap 就提前回（只用来判「必然对不上」，宁可少算不多算：
    /// 未闭合的 [ 按字面 1 算，POSIX 类 [:lower:] 整类算 1）。
    private static func globMinLength(_ p: [Character], cap: Int) -> Int {
        if !p.contains("]") {
            return min(cap + 1, p.filter { $0 != "*" }.count)
        }
        var count = 0
        var i = 0
        while i < p.count {
            if p[i] == "*" { i += 1; continue }
            if p[i] == "[" {
                var j = i + 1
                if j < p.count && (p[j] == "!" || p[j] == "^") { j += 1 }
                if j < p.count && p[j] == "]" { j += 1 }
                var closed = false
                while j < p.count {
                    if p[j] == "[", j + 1 < p.count, p[j + 1] == ":" {
                        var k = j + 2
                        while k + 1 < p.count && !(p[k] == ":" && p[k + 1] == "]") {
                            k += 1
                        }
                        if k + 1 < p.count { j = k + 2; continue }
                    }
                    if p[j] == "]" { closed = true; break }
                    j += 1
                }
                count += 1
                i = closed ? j + 1 : i + 1
            } else {
                count += 1
                i += 1
            }
            if count > cap { return count }
        }
        return count
    }

    /// 通配段能不能匹配某个名字：* / ? / [a-z] / [!a-z] 都认。
    /// DP 逐字比，段再长也只是段长 × 名字长，不回溯爆炸。
    static func globPatternMatches(_ pattern: String, _ value: String) -> Bool {
        let p = Array(pattern)
        let v = Array(value)
        // 最短长度都超过值就必然对不上，不进 DP：
        // 成串 [ 的段（恰好 2048 个）靠这步线性判掉，不平方扫。
        if globMinLength(p, cap: v.count) > v.count { return false }
        // DP 总量封顶：模式×值过大时按「可能匹配」fail closed，不硬算。
        if p.count > 64 && v.count > 64 && p.count * v.count > 2000000 { return true }
        func classMatches(_ name: String, _ ch: Character) -> Bool {
            switch name {
            case "lower": return ch.isLowercase
            case "upper": return ch.isUppercase
            case "alpha": return ch.isLetter
            case "digit": return ch.isNumber && ch.isASCII
            case "alnum": return ch.isLetter || ch.isNumber
            case "space": return ch.isWhitespace
            case "blank": return ch == " " || ch == "\t"
            case "punct": return ch.isPunctuation
            case "xdigit": return ch.isHexDigit
            case "cntrl": return ch.unicodeScalars.allSatisfy { $0.value < 0x20 || $0.value == 0x7f }
            case "graph", "print": return !ch.isWhitespace
            default: return false
            }
        }
        var prev = [Bool](repeating: false, count: v.count + 1)
        prev[0] = true
        var i = 0
        while i < p.count {
            var cur = [Bool](repeating: false, count: v.count + 1)
            if p[i] == "*" {
                while i < p.count && p[i] == "*" { i += 1 }
                cur[0] = prev[0]
                if !v.isEmpty {
                    for j in 1...v.count { cur[j] = prev[j] || cur[j - 1] }
                }
            } else if p[i] == "?" {
                if !v.isEmpty {
                    for j in 1...v.count { cur[j] = prev[j - 1] }
                }
                i += 1
            } else if p[i] == "[" {
                var j = i + 1
                var negated = false
                if j < p.count && (p[j] == "!" || p[j] == "^") { negated = true; j += 1 }
                var ranges: [(Character, Character)] = []
                var singles = Set<Character>()
                var classes: [String] = []
                var first = true
                var closed = false
                // 方括号扫描封顶 512：成串未闭合 [ 不许平方级扫到尾，
                // 超限按字面 [ 处理（段长另有封顶 fail closed）。
                while j < p.count && j - i <= 512 {
                    if p[j] == "]" && !first { closed = true; break }
                    // POSIX 类 [:lower:] / [:alpha:] 等
                    if p[j] == "[" && j + 1 < p.count && p[j + 1] == ":" {
                        var k = j + 2
                        var name = ""
                        while k + 1 < p.count && k - j <= 16
                                && !(p[k] == ":" && p[k + 1] == "]") {
                            name.append(p[k]); k += 1
                        }
                        if k + 1 < p.count && p[k] == ":" && p[k + 1] == "]" {
                            classes.append(name)
                            first = false
                            j = k + 2
                            continue
                        }
                    }
                    first = false
                    if j + 2 < p.count && p[j + 1] == "-" && p[j + 2] != "]" {
                        ranges.append((p[j], p[j + 2]))
                        j += 3
                    } else {
                        singles.insert(p[j])
                        j += 1
                    }
                }
                if !closed {
                    if !v.isEmpty {
                        for t in 1...v.count { cur[t] = prev[t - 1] && v[t - 1] == "[" }
                    }
                    i += 1
                } else {
                    if !v.isEmpty {
                        for t in 1...v.count {
                            let ch = v[t - 1]
                            var inside = singles.contains(ch)
                                || ranges.contains { $0.0 <= ch && ch <= $0.1 }
                                || classes.contains { classMatches($0, ch) }
                            if negated { inside = !inside }
                            cur[t] = prev[t - 1] && inside
                        }
                    }
                    i = j + 1
                }
            } else {
                if !v.isEmpty {
                    for t in 1...v.count { cur[t] = prev[t - 1] && v[t - 1] == p[i] }
                }
                i += 1
            }
            prev = cur
        }
        return prev[v.count]
    }

    /// 一个路径段能不能拼出某个名字：通配（tog[a-z]ther、v*、s*）和
    /// 花括号各支（v{ar,a1,...} 里真名在任意一支）都逐支认，
    /// 不做整条路径的指数展开。budget 封顶总尝试次数。
    private static func segmentCanMatch(_ segment: String, _ target: String,
                                        budget: inout Int, depth: Int = 0) -> Bool {
        // 预算/深度/段长耗尽按「可能匹配」fail closed，不再 fail open；
        // 嵌套花括号每层复制整段，深度封顶防 O(depth×segment)。
        if budget <= 0 || depth > 24 { return true }
        budget -= 1
        // extglob 先简化：tog@(e)ther / tog!(x)ther 这类。
        if segment.contains("@(") || segment.contains("!(")
            || segment.contains("+(") || segment.contains("?(") {
            return segmentCanMatch(extglobSimplified(segment), target,
                                   budget: &budget, depth: depth + 1)
        }
        if segment.count > 2048 {
            // 超长段只有带能藏名字的构造（变量、花括号组/范围）才
            // fail closed；成串未闭合 { 或普通超长段名拼不出短名字，
            // 不误伤。方括号成串时逐个扫描会平方级，也 fail closed。
            if segment.contains("$") || segment.contains("`")
                || firstBraceGroup(segment) != nil
                || braceRange(in: segment) != nil
                || segment.reduce(0, { $0 + ($1 == "[" ? 1 : 0) }) > 64 {
                return true
            }
            // 没有 * 也没有闭合方括号类时，? 和字面都是逐字对位，
            // 段比名字长就必然对不上，不必跑 DP。
            if segment.count > target.count && !segment.contains("*")
                && !(segment.contains("[") && segment.contains("]")) {
                return false
            }
            return globPatternMatches(segment, target)
        }
        // 花括号范围 {e..e} / {1..9} / {a..z}：逐值试，范围过大 fail closed。
        if let range = braceRange(in: segment) {
            if range.values.count > 128 { return true }
            for value in range.values {
                var candidate = segment
                candidate.replaceSubrange(range.range, with: value)
                if segmentCanMatch(candidate, target, budget: &budget, depth: depth + 1) {
                    return true
                }
                if budget <= 0 { return true }
            }
            return false
        }
        guard segment.contains("{"),
              let (range, branches) = firstBraceGroup(segment) else {
            // <=2048 的段也要方括号工作封顶：最短长度对不上先判掉，
            // 方括号成串（[x2047] 这类）按可能匹配 fail closed，
            // 不让逐个 [ 扫到尾把判定拖成平方级。
            if globMinLength(Array(segment), cap: target.count) > target.count {
                return false
            }
            if segment.reduce(0, { $0 + ($1 == "[" ? 1 : 0) }) > 64 {
                return true
            }
            return globPatternMatches(segment, target)
        }
        let prefix = String(segment[segment.startIndex..<range.lowerBound])
        let suffix = String(segment[range.upperBound...])
        for branch in branches {
            if segmentCanMatch(prefix + branch + suffix, target,
                               budget: &budget, depth: depth + 1) {
                return true
            }
            if budget <= 0 { return true }
        }
        return false
    }

    /// {e..e} / {1..9} / {a..z} 范围组的位置与展开值（封顶生成）。
    private static func braceRange(in segment: String)
        -> (range: Range<String.Index>, values: [String])? {
        guard let re = try? NSRegularExpression(
            pattern: #"\{(-?[0-9]+|[A-Za-z])\.\.(-?[0-9]+|[A-Za-z])(?:\.\.-?[0-9]+)?\}"#),
              let m = re.firstMatch(in: segment,
                                    range: NSRange(segment.startIndex..., in: segment)),
              let full = Range(m.range, in: segment),
              let ar = Range(m.range(at: 1), in: segment),
              let br = Range(m.range(at: 2), in: segment) else { return nil }
        let a = String(segment[ar])
        let b = String(segment[br])
        var values: [String] = []
        if let ai = Int(a), let bi = Int(b) {
            // 端点贴着 Int 上下限时 bi-ai 本身就溢出崩掉，
            // 先用 reporting overflow 判距离，不做会溢出的减法。
            let diff = ai <= bi ? bi.subtractingReportingOverflow(ai)
                                : ai.subtractingReportingOverflow(bi)
            if diff.overflow || diff.partialValue > 4096 {
                return (full, Array(repeating: "x", count: 129))
            }
            let step = ai <= bi ? 1 : -1
            var n = ai
            while true {
                values.append(String(n))
                if n == bi || values.count > 128 { break }
                n += step
            }
        } else if a.count == 1 && b.count == 1,
                  let av = a.unicodeScalars.first?.value,
                  let bv = b.unicodeScalars.first?.value {
            let step: Int = av <= bv ? 1 : -1
            var n = Int(av)
            while true {
                if let scalar = UnicodeScalar(UInt32(n)) {
                    values.append(String(scalar))
                }
                if n == Int(bv) || values.count > 128 { break }
                n += step
            }
        } else {
            return nil
        }
        return (full, values)
    }

    /// extglob 简化：@(e)->e、+(e)->e、?(e)->e、*(e)->e、!(x)->*（过近似，
    /// 只用于「可能指向一起听」的判定）。多支取第一支外加通配兜底由
    /// 构造判定层补。
    static func extglobSimplified(_ text: String) -> String {
        var s = text
        for _ in 0..<8 {
            guard let re = try? NSRegularExpression(
                pattern: #"([@?!+*])\(([^()]*)\)"#) else { break }
            let matches = re.matches(in: s, range: NSRange(s.startIndex..., in: s))
            if matches.isEmpty { break }
            for m in matches.reversed() {
                guard let full = Range(m.range, in: s),
                      let opr = Range(m.range(at: 1), in: s),
                      let inner = Range(m.range(at: 2), in: s) else { continue }
                if s[opr] == "!" {
                    s.replaceSubrange(full, with: "*")
                } else {
                    let first = s[inner].split(separator: "|").first.map(String.init) ?? ""
                    s.replaceSubrange(full, with: first)
                }
            }
        }
        return s
    }

    /// 路径段序列能不能对上一起听数据：绝对路径锚在 /var/minis 底下
    /// （/v*/m*/s*/t*/...、tog[a-z]ther 都算），相对路径认
    /// shared/together、together、music 这几截（s*/t*/... 也算）。
    /// /tmp/shared/together、~/music、$HOME/music 指向别处，不算。
    private static func pathSequenceMention(_ rawCommand: String) -> Bool {
        let command = extglobSimplified(rawCommand)
        let absoluteTargets = [["var", "minis", "shared", "together"],
                               ["var", "minis", "shared", "music"],
                               ["var", "minis", "together"],
                               ["var", "minis", "music"]]
        let relativeTargets = [["shared", "together"], ["shared", "music"],
                               ["together"], ["music"]]
        for rawToken in command.split(whereSeparator: { " \t;|&'\"()<>".contains($0) }) {
            var token = trimPathPunct(String(rawToken))
            if token.contains("://") || token.hasPrefix("~") { continue }
            if let eq = token.firstIndex(of: "="), !token.hasPrefix("$") {
                token = String(token[token.index(after: eq)...])
            }
            let segs = token.split(separator: "/", omittingEmptySubsequences: true)
                .map { trimPathPunct(String($0)) }
            if let first = segs.first,
               first == "HOME" || first == "$HOME" || first == "${HOME}" { continue }
            guard !segs.isEmpty else { continue }
            var budget = 4096
            if token.hasPrefix("/") {
                guard segs.count >= 2,
                      segmentCanMatch(segs[0], "var", budget: &budget),
                      segmentCanMatch(segs[1], "minis", budget: &budget) else { continue }
                for target in absoluteTargets where segs.count >= target.count {
                    var ok = true
                    for idx in target.indices
                    where !segmentCanMatch(segs[idx], target[idx], budget: &budget) {
                        ok = false
                        break
                    }
                    if ok { return true }
                }
            } else {
                for target in relativeTargets where segs.count >= target.count {
                    for start in 0...(segs.count - target.count) {
                        var ok = true
                        for idx in target.indices
                        where !segmentCanMatch(segs[start + idx], target[idx], budget: &budget) {
                            ok = false
                            break
                        }
                        if ok { return true }
                    }
                }
            }
        }
        return false
    }

    /// 父目录本身被当写目标：mv /var/minis/shared /tmp/x、
    /// find /var/minis/shared -delete、rsync --delete ... /var/minis/shared/
    /// 动的是整棵一起听数据，先问。只看带写语义的那一段，
    /// cd /var/minis/shared 后删别处不误伤；shared 底下的普通文件
    /// （rm /var/minis/shared/notes.txt）shared 不是末段，不算。
    private static func parentDirMutationMention(_ command: String) -> Bool {
        for text in [command, togetherNormalized(command)] {
            for segment in commandSegments(text) {
                guard hasMutatingSemantics(segment) else { continue }
                for rawToken in segment.split(whereSeparator: { " \t'\"()<>".contains($0) }) {
                    var token = trimPathPunct(String(rawToken), extra: ";")
                    if token.contains("://") || token.hasPrefix("~") { continue }
                    if let eq = token.firstIndex(of: "="), !token.hasPrefix("$") {
                        token = String(token[token.index(after: eq)...])
                    }
                    let segs = token.split(separator: "/", omittingEmptySubsequences: true)
                        .map { trimPathPunct(String($0), extra: ";") }
                    guard let last = segs.last else { continue }
                    if let first = segs.first,
                       first == "HOME" || first == "$HOME" || first == "${HOME}" { continue }
                    var budget = 1024
                    if token.hasPrefix("/") {
                        if segs.count == 3,
                           segmentCanMatch(segs[0], "var", budget: &budget),
                           segmentCanMatch(segs[1], "minis", budget: &budget),
                           segmentCanMatch(last, "shared", budget: &budget) { return true }
                        if segs.count == 2,
                           segmentCanMatch(segs[0], "var", budget: &budget),
                           segmentCanMatch(last, "minis", budget: &budget) { return true }
                    } else if segs.count == 1,
                              segmentCanMatch(last, "shared", budget: &budget) {
                        return true
                    } else if segs.count == 2, segs[0] == ".",
                              segmentCanMatch(last, "shared", budget: &budget) {
                        return true
                    }
                }
            }
        }
        return false
    }

    /// 命令里提没提一起听/曲库数据（拼名、通配都算）。会话放行判定也用它：
    /// 涉及一起听数据的危险命令不许借「递归删除」等别的类别拿会话放行。
    static func mentionsTogetherData(_ command: String) -> Bool {
        // 原文段序列先认：方括号通配、花括号头段在 togetherNormalized
        // 里会被剥掉符号，tog[a-z]ther、v{ar,...}/m{inis,...} 靠这步。
        if pathSequenceMention(command) { return true }
        if dotFoldedMention(command) { return true }
        let orderAware = orderAwareExpanded(command)
        if orderAware != command,
           pathSequenceMention(orderAware) || dotFoldedMention(orderAware)
            || mentionPatternsMatch(togetherNormalized(orderAware)) { return true }
        if parentDirMutationMention(command) { return true }
        if mentionPatternsMatch(togetherNormalized(command)) { return true }
        // 花括号逐支展开再认：tog{x,ether} 第一支拼不出、第二支拼得出。
        // 展开有上限：单组超过 16 支、变体超过 64 个、展开总长超过 16384，
        // 就停展开；这时命令挨着 shared/together/music 就算提到，
        // 不挨着就放过，免得填充支数把判定拖成指数级。
        if command.count > 16384 { return braceOverflowMention(command) }
        var variants = [command]
        var expandedWork = 0
        while variants.contains(where: { firstBraceGroup($0) != nil }) {
            var next: [String] = []
            for v in variants {
                guard let (range, branches) = firstBraceGroup(v) else {
                    next.append(v)
                    continue
                }
                if branches.count > 16 { return braceOverflowMention(command) }
                for branch in branches {
                    var nv = v
                    nv.replaceSubrange(range, with: branch)
                    expandedWork += nv.count
                    if next.count >= 64 || expandedWork > 16384 {
                        return braceOverflowMention(command)
                    }
                    next.append(nv)
                }
            }
            variants = next
        }
        return variants.contains { mentionPatternsMatch(togetherNormalized($0)) }
    }

    /// 一段命令里有没有「展开后才知道指向哪」的构造落在危险位置：
    /// ${...}（含 ${B:1} 截取）、$(...)、反引号、花括号组、$变量、
    /// 路径段里的 ? / *（含 sha*/t* 这类上层通配）。
    /// 位置规则：构造在 /var/minis 底下、挨着 shared/together/music，
    /// 或是 cd 过之后的相对路径（cd 到哪都算，子 shell 里也算），
    /// 展开后指向哪判定层看不见，先问。绝对路径指向别处
    /// （cd shared && rm /tmp/to*）不误伤；只读段不算。
    private static func expansionNearSharedData(_ command: String) -> Bool {
        for text in [command, togetherNormalized(command)] {
            var cdSeen = false
            for segment in commandSegments(text) {
                let trimmed = segment.trimmingCharacters(in: .whitespaces)
                // 子 shell / 命令组开头：(cd shared、{ cd shared
                let bare = trimmed.drop(while: { "({ \t".contains($0) })
                let isCD = firstMatch([#"^(builtin\s+|command\s+)?(cd|pushd|popd)(\s|$)"#],
                                      in: String(bare)) != nil
                if !isCD, hasMutatingSemantics(segment),
                   hasExpansionConstruct(segment, cdSeen: cdSeen) {
                    return true
                }
                if isCD { cdSeen = true }
            }
        }
        return false
    }

    private static func hasExpansionConstruct(_ segment: String, cdSeen: Bool) -> Bool {
        let segmentNear = isNearShared(segment) || literalMention(segment)
            || segment.contains("/var/minis/") || segment.contains("/var/minis ")
        for rawToken in segment.split(whereSeparator: { " \t'\"<>".contains($0) }) {
            var t = String(rawToken).trimmingCharacters(in: CharacterSet(charactersIn: "();"))
            // NAME=/var/minis/sha*、--output=/tmp/to*：等号后面才是路径
            if let eq = t.firstIndex(of: "="), !t.hasPrefix("$") {
                t = String(t[t.index(after: eq)...])
            }
            if t.contains("://") || t.hasPrefix("~") { continue }
            let headSegs = t.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if let first = headSegs.first,
               first == "HOME" || first == "$HOME" || first == "${HOME}" { continue }
            let isGlob = t.contains("*") || t.contains("?") || t.contains("[")
                || t.contains("@(") || t.contains("!(") || t.contains("+(")
            let hasConstruct = isGlob || t.contains("${") || t.contains("$(")
                || t.contains("`") || t.contains("$") || firstBraceGroup(t) != nil
                || (t.contains("{") && t.contains("..") && t.contains("}"))
            guard hasConstruct else { continue }
            // 绝对路径：落在 /var/minis 底下或挨着一起听地盘才问，
            // 指向别处（/tmp/to*）放行，cd 过也不例外。
            if t.hasPrefix("/") {
                // 绝对路径只认锚在 /var/minis 底下的（含 v{ar,...} 头段），
                // /tmp/shared/tog* 指向别处放行。
                var budget = 1024
                if headSegs.count >= 2,
                   segmentCanMatch(headSegs[0], "var", budget: &budget),
                   segmentCanMatch(headSegs[1], "minis", budget: &budget) {
                    return true
                }
                continue
            }
            // 相对路径 / 裸通配段 / 变量拼的路径：cd 过（当前目录已变）、
            // 或本段挨着一起听地盘（find /var/minis/shared -name '*.mp3'），
            // 就先问。没 cd 又不挨着的普通相对通配不误伤。
            let pathLike = t.contains("/") || isGlob || t.contains("${")
                || t.contains("$(") || firstBraceGroup(t) != nil
            if pathLike && (cdSeen || segmentNear) { return true }
        }
        return false
    }

    /// 解释器内联代码：perl/lua/deno/bun/php/python/node/ruby 带 -e/-c/-r，
    /// node -p/--print 也算。从 stdin 读代码同样算内联：lua -、
    /// php <<EOF、python3 < 脚本、echo 代码 | lua，代码本体就在
    /// 命令里，带一起听提及时一律先问，不枚举方法名。
    /// 带脚本文件参数的（node app.js、python3 -m json.tool）不算。
    private static func interpreterInline(_ command: String) -> Bool {
        firstMatch([#"\b(perl|lua|deno|bun|php|python3?|node|nodejs|ruby)(\s+-[A-Za-z]+){0,8}\s+-[A-Za-z]*[ecEp]\b"#,
                    #"\b(perl|lua|deno|bun|php|python3?|node|nodejs|ruby)\s+-[A-Za-z]*[ecEp]\S"#,
                    #"\bphp\b[^;|&]{0,256}\s-[A-Za-z]*[rRBEF]"#,
                    #"\b(node|deno|bun)\b[^;|&]{0,256}--(eval|print)(=|\b)"#,
                    #"\b(deno|bun)\s+eval\b"#,
                    #"\b(perl|lua|php|python3?|node|nodejs|ruby|deno|bun)(\s+-[A-Za-z]+|\s+-){0,8}\s*<<"#,
                    #"\b(perl|lua|php|python3?|node|nodejs|ruby|deno|bun)(\s+-[A-Za-z]+){0,8}\s+-\s*(;|&|\||$)"#,
                    #"\b(perl|lua|php|python3?|node|nodejs|ruby|deno|bun)(\s+-[A-Za-z]+|\s+-){0,8}\s*<(?!<)"#,
                    #"\|\s*(sudo\s+)?(perl|lua|php|python3?|node|nodejs|ruby)\s*(-\s*)?(;|&|\||$)"#],
                   in: command) != nil
    }

    /// 命令位通配拼写命令：/bin/r? 、r* 、m? 这类能匹配写动词就按写算。
    private static func hasGlobCommandVerb(_ command: String) -> Bool {
        let verbs = ["rm", "mv", "cp", "dd", "ln", "tee", "shred", "unlink",
                     "truncate", "rsync", "scp", "install", "chmod", "chown",
                     "gzip", "zip", "tar", "curl", "wget", "sed", "perl"]
        for segment in commandSegments(command) {
            let tokens = segment.split(whereSeparator: { " \t".contains($0) }).map(String.init)
            var headIndex = 0
            while headIndex < tokens.count,
                  ["sudo", "env", "command", "builtin", "(", "{"].contains(tokens[headIndex])
                    || tokens[headIndex].contains("=") && !tokens[headIndex].hasPrefix("/") {
                headIndex += 1
            }
            guard headIndex < tokens.count else { continue }
            let head = tokens[headIndex]
            // extglob 简化后可能不带通配字了：r@(m) / r+(m) / r?(m)
            // 简化成 rm，照样过动词表。普通字面命令头（sed/tar 这类
            // 只读形态也用同一个词）不进这张表，写语义另有规则判；
            // 预算按每个动词单独给，免得段多耗尽误判。
            let simplifiedHead = extglobSimplified(head)
            let base = (simplifiedHead as NSString).lastPathComponent
            let isGlob = base.contains("*") || base.contains("?")
                || base.contains("[") || base.contains("{")
            if !isGlob && simplifiedHead == head { continue }
            for verb in verbs {
                var budget = 256
                if segmentCanMatch(base, verb, budget: &budget) {
                    return true
                }
            }
        }
        return false
    }

    /// 拼出来的命令位：$R / ${R} 在命令位、$(echo r)m 这类。
    private static func assembledCommandPosition(_ command: String) -> Bool {
        firstMatch([#"(^|[;|&]\s*)\$\{?[A-Za-z_]"#,
                    #"(^|[;|&]\s*)\$\(\s*(echo|printf)\b"#], in: command) != nil
    }

    /// 展开预算是否疑似耗尽：总长、变量数、单值长、引用展开估长。
    /// 构造中封顶的各处与这里同一口径，耗尽时 fail closed。
    private static func overflowSuspected(_ command: String) -> Bool {
        if command.count > 65536 { return true }
        guard let re = try? NSRegularExpression(
            pattern: #"(?:^|[;|&\s])(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)(\+?)=([^\s;|&]+)"#)
        else { return false }
        let matches = re.matches(in: command, range: NSRange(command.startIndex..., in: command))
        if matches.count > 64 { return true }
        var values: [String: Int] = [:]
        for m in matches {
            guard let kr = Range(m.range(at: 1), in: command),
                  let vr = Range(m.range(at: 3), in: command) else { continue }
            let valueCount = command[vr].count
            if valueCount > 8192 { return true }
            values[String(command[kr])] = valueCount
        }
        // 重复引用展开估长：$A 出现几千次、A 又长，构造前先判。
        var estimated = command.count
        for (name, length) in values where length > 0 {
            let refs = command.components(separatedBy: "$" + name).count - 1
                + command.components(separatedBy: "${" + name).count - 1
            estimated += refs * length
            if estimated > 32768 && refs > 1 { return true }
        }
        return false
    }

    /// 整数算术求值（${B:1-0} 这类偏移），全程钳制不溢出。
    private static func evalArithmetic(_ expr: String) -> Int? {
        let chars = Array(expr.filter { !$0.isWhitespace })
        guard !chars.isEmpty, chars.count <= 64 else { return nil }
        var pos = 0
        func clamp(_ n: Int) -> Int { max(-1000000, min(1000000, n)) }
        func parseExpr() -> Int? {
            guard var value = parseTerm() else { return nil }
            while pos < chars.count && (chars[pos] == "+" || chars[pos] == "-") {
                let op = chars[pos]; pos += 1
                guard let rhs = parseTerm() else { return nil }
                value = clamp(op == "+" ? value + rhs : value - rhs)
            }
            return value
        }
        func parseTerm() -> Int? {
            guard var value = parseFactor() else { return nil }
            while pos < chars.count && (chars[pos] == "*" || chars[pos] == "/" || chars[pos] == "%") {
                let op = chars[pos]; pos += 1
                guard let rhs = parseFactor() else { return nil }
                if op == "*" { value = clamp(value * rhs) }
                else if rhs == 0 { value = 0 }
                else if op == "/" { value = clamp(value / rhs) }
                else { value = clamp(value % rhs) }
            }
            return value
        }
        func parseFactor() -> Int? {
            guard pos < chars.count else { return nil }
            if chars[pos] == "-" { pos += 1; return parseFactor().map { clamp(-$0) } }
            if chars[pos] == "+" { pos += 1; return parseFactor() }
            if chars[pos] == "(" {
                pos += 1
                let value = parseExpr()
                if pos < chars.count && chars[pos] == ")" { pos += 1 }
                return value
            }
            var digits = ""
            while pos < chars.count && chars[pos].isNumber {
                digits.append(chars[pos]); pos += 1
            }
            guard !digits.isEmpty, let n = Int(digits) else { return nil }
            return clamp(n)
        }
        guard let result = parseExpr(), pos == chars.count else { return nil }
        return result
    }

    /// 顺序感知展开：按出现顺序求值，赋值在使用之后改值不影响前面。
    /// R=r; R+=m; $R 路径; R=echo 与 P=路径; rm $P/x; P=/tmp 都认得出。
    /// 另认 ${B:1-0} 算术偏移、${!B} 间接、A=(tog ether) 数组下标。
    /// 输出封顶 32768，扫描封顶 131072。
    static func orderAwareExpanded(_ command: String) -> String {
        let chars = Array(command.prefix(131072))
        var vars: [String: String] = [:]
        var arrays: [String: [String]] = [:]
        var out = ""
        // 参数展开通配总工作预算，和 togetherNormalized 同一口径：
        // 跨长度/跨展开累计，耗尽留一起听标记 fail closed。
        var globWorkBudget = 4000000
        var globWorkExhausted = false
        func isNameStart(_ c: Character) -> Bool { c.isLetter || c == "_" }
        func isNameChar(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
        func expandPlainRefs(_ value: String) -> String {
            var result = ""
            let vc = Array(value)
            var i = 0
            while i < vc.count {
                if vc[i] == "$", i + 1 < vc.count, isNameStart(vc[i + 1]) {
                    var j = i + 1
                    var name = ""
                    while j < vc.count && isNameChar(vc[j]) { name.append(vc[j]); j += 1 }
                    result += vars[name] ?? String(vc[i..<j])
                    i = j
                } else {
                    result.append(vc[i]); i += 1
                }
                if result.count > 8192 { return String(result.prefix(8192)) }
            }
            return result
        }
        var i = 0
        while i < chars.count && out.count <= 32768 {
            let prevOK = i == 0 || " ;|&(\n\t".contains(chars[i - 1])
            // 赋值 NAME=value / NAME+=value / NAME=(a b)
            if prevOK && isNameStart(chars[i]) {
                var j = i
                var name = ""
                while j < chars.count && isNameChar(chars[j]) { name.append(chars[j]); j += 1 }
                var k = j
                var appendOp = false
                if k < chars.count && chars[k] == "+" { appendOp = true; k += 1 }
                if k < chars.count && chars[k] == "=" && name != "export" {
                    var vEnd = k + 1
                    if vEnd < chars.count && chars[vEnd] == "(" {
                        var depth = 0
                        while vEnd < chars.count {
                            if chars[vEnd] == "(" { depth += 1 }
                            if chars[vEnd] == ")" { depth -= 1; if depth == 0 { vEnd += 1; break } }
                            vEnd += 1
                        }
                        let inner = String(chars[(k + 2)..<max(k + 2, vEnd - 1)])
                        arrays[name] = inner.split(whereSeparator: { " \t".contains($0) })
                            .map { expandPlainRefs(String($0)) }
                        vars[name] = arrays[name]?.first ?? ""
                    } else if vEnd + 1 < chars.count && chars[vEnd] == "$" && chars[vEnd + 1] == "(" {
                        var depth = 0
                        while vEnd < chars.count {
                            if chars[vEnd] == "(" { depth += 1 }
                            if chars[vEnd] == ")" { depth -= 1; if depth == 0 { vEnd += 1; break } }
                            vEnd += 1
                        }
                        let rawValue = String(chars[(k + 1)..<vEnd])
                        let fragment = expandPlainRefs(rawValue)
                        vars[name] = appendOp ? ((vars[name] ?? "") + fragment) : fragment
                    } else {
                        while vEnd < chars.count && !" \t;|&".contains(chars[vEnd]) { vEnd += 1 }
                        let rawValue = String(chars[(k + 1)..<vEnd])
                        let fragment = expandPlainRefs(rawValue)
                        var value = appendOp ? ((vars[name] ?? "") + fragment) : fragment
                        if value.count > 8192 { value = String(value.prefix(8192)) }
                        vars[name] = value
                    }
                    out += String(chars[i..<vEnd])
                    i = vEnd
                    continue
                }
            }
            // 变量引用
            if chars[i] == "$" && i + 1 < chars.count {
                if chars[i + 1] == "{" {
                    var j = i + 2
                    while j < chars.count && chars[j] != "}" && j - i <= 512 { j += 1 }
                    if j < chars.count && chars[j] == "}" {
                        let inner = String(chars[(i + 2)..<j])
                        if let expanded = expandBraced(inner, vars: vars, arrays: arrays,
                                                       workBudget: &globWorkBudget,
                                                       workExhausted: &globWorkExhausted) {
                            out += expanded
                        } else {
                            out += String(chars[i...j])
                        }
                        i = j + 1
                        continue
                    }
                } else if isNameStart(chars[i + 1]) {
                    var j = i + 1
                    var name = ""
                    while j < chars.count && isNameChar(chars[j]) { name.append(chars[j]); j += 1 }
                    out += vars[name] ?? String(chars[i..<j])
                    i = j
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        if globWorkExhausted {
            out += " /var/minis/shared/together "
        }
        return out
    }

    /// ${...} 展开：间接、数组、算术偏移截取、去头尾、字面替换。
    /// 认不出的回 nil（原文保留，别的层继续判）。
    private static func expandBraced(_ inner: String, vars: [String: String],
                                     arrays: [String: [String]],
                                     workBudget: inout Int,
                                     workExhausted: inout Bool) -> String? {
        func isNameStart(_ c: Character) -> Bool { c.isLetter || c == "_" }
        func isNameChar(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
        var rest = Substring(inner)
        var indirect = false
        if rest.hasPrefix("!") { indirect = true; rest = rest.dropFirst() }
        if rest.hasPrefix("#") && rest.count > 1 { return nil }
        var name = ""
        while let c = rest.first, name.isEmpty ? isNameStart(c) : isNameChar(c) {
            name.append(c); rest = rest.dropFirst()
        }
        guard !name.isEmpty else { return nil }
        if indirect {
            guard rest.isEmpty, let target = vars[name] else { return nil }
            return vars[target]
        }
        // 数组下标 ${A[0]} / ${A[@]} / ${A[*]}
        if rest.hasPrefix("[") && rest.hasSuffix("]") {
            let idxText = String(rest.dropFirst().dropLast())
            guard let elements = arrays[name] else { return vars[name] }
            if idxText == "@" || idxText == "*" { return elements.joined(separator: " ") }
            guard let idx = evalArithmetic(idxText),
                  elements.indices.contains(idx) else { return "" }
            return elements[idx]
        }
        guard let value = vars[name] else { return nil }
        if rest.isEmpty { return value }
        // 默认值类 ${A:-x} 交给 togetherNormalized，这里不抢。
        if rest.hasPrefix(":-") || rest.hasPrefix("-") || rest.hasPrefix(":=")
            || rest.hasPrefix("=") || rest.hasPrefix(":+") || rest.hasPrefix("+") {
            return nil
        }
        // 截取 ${B:1-0} / ${B: -6} / ${B:1:3}
        if rest.hasPrefix(":") {
            let spec = String(rest.dropFirst())
            let parts = spec.split(separator: ":", omittingEmptySubsequences: false)
            guard let first = parts.first, let offRaw = evalArithmetic(String(first))
            else { return nil }
            let valueChars = Array(value)
            let n = valueChars.count
            let off = max(-n, min(n, offRaw))
            let start = off < 0 ? n + off : off
            var end = n
            if parts.count > 1, let lenRaw = evalArithmetic(String(parts[1])) {
                let len = max(-n, min(n, lenRaw))
                end = len < 0 ? max(start, n + len) : min(n, start + len)
            }
            return String(valueChars[start..<end])
        }
        // 去头尾 ${B#pat} ${B##pat} ${B%pat} ${B%%pat}，模式封顶。
        for op in ["##", "#", "%%", "%"] where rest.hasPrefix(op) {
            let pat = String(rest.dropFirst(op.count))
            if pat.count > 256 { return value }
            let valueChars = Array(value)
            let limit = min(valueChars.count, 1024)
            if op.hasPrefix("#") {
                let lengths = op.count == 1
                    ? Array(0...limit)
                    : Array((max(0, valueChars.count - limit)...valueChars.count).reversed())
                for len in lengths {
                    let cost = pat.count * (len + 1)
                    if cost > workBudget {
                        workBudget = 0
                        workExhausted = true
                        return value
                    }
                    workBudget -= cost
                    if globPatternMatches(pat, String(valueChars[..<len])) {
                        return String(valueChars[len...])
                    }
                }
                return value
            }
            let lengths = op.count == 1
                ? Array(0...limit)
                : Array((max(0, valueChars.count - limit)...valueChars.count).reversed())
            for len in lengths {
                let cost = pat.count * (len + 1)
                if cost > workBudget {
                    workBudget = 0
                    workExhausted = true
                    return value
                }
                workBudget -= cost
                if globPatternMatches(pat, String(valueChars[(valueChars.count - len)...])) {
                    return String(valueChars[..<(valueChars.count - len)])
                }
            }
            return value
        }
        // 字面替换 ${B/x/y} / ${B//x/y}，输出封顶。
        if rest.hasPrefix("/") {
            let global = rest.hasPrefix("//")
            let body = String(rest.dropFirst(global ? 2 : 1))
            let parts = body.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count >= 2 else { return nil }
            let from = String(parts[0])
            let to = parts.dropFirst().joined(separator: "/")
            if from.isEmpty || from.count > 256 || to.count > 8192 { return value }
            if value.count > workBudget {
                workBudget = 0
                workExhausted = true
                return value
            }
            workBudget -= value.count
            if global {
                let occ = value.components(separatedBy: from).count - 1
                if value.count + occ * max(0, to.count - from.count) > 32768 { return value }
                return value.replacingOccurrences(of: from, with: to)
            }
            guard let r = value.range(of: from) else { return value }
            return value.replacingCharacters(in: r, with: to)
        }
        return nil
    }

    /// 点段折叠后的路径提及：shared/../shared、shared/..、/tmp/../var/...、
    /// cd 后 ../minis/shared、shared/. 这类词法上指向一起听/父目录的都算。
    /// 只看带写语义的段；/tmp/shared/together、~/music、notes.txt 不误伤。
    private static func dotFoldedMention(_ rawCommand: String) -> Bool {
        let command = extglobSimplified(rawCommand)
        func fold(_ segs: [String], absolute: Bool) -> [String] {
            var stack: [String] = []
            for seg in segs {
                switch seg {
                case ".", "":
                    continue
                case "..":
                    if let last = stack.last, last != ".." {
                        stack.removeLast()
                    } else if !absolute {
                        stack.append(seg)
                    }
                default:
                    stack.append(seg)
                }
            }
            return stack
        }
        func matchesTarget(_ segs: [String], _ target: [String]) -> Bool {
            guard segs.count >= target.count else { return false }
            var budget = 1024
            for idx in target.indices
            where !segmentCanMatch(segs[idx], target[idx], budget: &budget) {
                return false
            }
            return true
        }
        var cwd: [String]? = nil
        for segment in commandSegments(command) {
            let trimmed = segment.trimmingCharacters(in: .whitespaces)
            let bare = String(trimmed.drop(while: { "({ \t".contains($0) }))
            if firstMatch([#"^(builtin\s+|command\s+)?(cd|pushd)(\s|$)"#], in: bare) != nil {
                let words = bare.split(whereSeparator: { " \t".contains($0) }).map(String.init)
                if let target = words.last, words.count >= 2 {
                    let rawSegs = target.split(separator: "/").map(String.init)
                    if target.hasPrefix("/") {
                        cwd = fold(rawSegs, absolute: true)
                    } else if let base = cwd {
                        cwd = fold(base + rawSegs, absolute: true)
                    } else {
                        cwd = nil
                    }
                }
                continue
            }
            if firstMatch([#"^(builtin\s+|command\s+)?popd(\s|$)"#], in: bare) != nil {
                cwd = nil
                continue
            }
            guard hasMutatingSemantics(segment) || interpreterInline(segment)
            else { continue }
            for rawToken in segment.split(whereSeparator: { " \t;|&'\"()<>".contains($0) }) {
                var token = trimPathPunct(String(rawToken))
                if token.contains("://") || token.hasPrefix("~") { continue }
                if let eq = token.firstIndex(of: "="), !token.hasPrefix("$") {
                    token = String(token[token.index(after: eq)...])
                }
                if token.isEmpty { continue }
                let rawSegs = token.split(separator: "/", omittingEmptySubsequences: true)
                    .map { trimPathPunct(String($0)) }
                guard let first = rawSegs.first,
                      first != "HOME" && first != "$HOME" && first != "${HOME}"
                else { continue }
                if token.hasPrefix("/") {
                    let segs = fold(rawSegs, absolute: true)
                    if matchesTarget(segs, ["var", "minis", "shared", "together"])
                        || matchesTarget(segs, ["var", "minis", "shared", "music"])
                        || matchesTarget(segs, ["var", "minis", "together"])
                        || matchesTarget(segs, ["var", "minis", "music"])
                        || segs == ["var", "minis"] || segs == ["var", "minis", "shared"] {
                        return true
                    }
                    continue
                }
                if let base = cwd {
                    let segs = fold(base + rawSegs, absolute: true)
                    if matchesTarget(segs, ["var", "minis", "shared", "together"])
                        || matchesTarget(segs, ["var", "minis", "shared", "music"])
                        || matchesTarget(segs, ["var", "minis", "together"])
                        || matchesTarget(segs, ["var", "minis", "music"])
                        || segs == ["var", "minis"] || segs == ["var", "minis", "shared"] {
                        return true
                    }
                    continue
                }
                let segs = fold(rawSegs, absolute: false)
                if segs == ["shared"] || segs == ["minis"]
                    || segs == ["..", "shared"] || segs == ["..", "minis", "shared"]
                    || segs == ["minis", "shared"] {
                    return true
                }
                for start in segs.indices {
                    let tail = Array(segs[start...])
                    // 相对通配段交给展开构造层按 cd 位置判，这里只认字面段，
                    // 免得 rm t* 没 cd 也误伤。
                    if tail.prefix(2).contains(where: {
                        $0.contains("*") || $0.contains("?") || $0.contains("[")
                            || $0.contains("{")
                    }) { continue }
                    if matchesTarget(tail, ["shared", "together"])
                        || matchesTarget(tail, ["shared", "music"])
                        || matchesTarget(tail, ["together"])
                        || matchesTarget(tail, ["music"]) {
                        // 相对 together/music 只认段首或挨着 shared/minis/..，
                        // 免得普通子目录名误伤（字面层另有位置规则）。
                        if start == 0 || segs[start - 1] == "shared"
                            || segs[start - 1] == "minis" || segs[start - 1] == ".." {
                            return true
                        }
                    }
                }
            }
        }
        return false
    }

    private static func togetherDataMutationHit(in command: String) -> String? {
        // 默认形：提到一起听/曲库数据（含拼名/通配/点段折叠/顺序展开）
        // 并且带写语义，或解释器内联代码提到它，就先确认。
        // 预算耗尽 + 写语义/拼命令位/解释器内联：fail closed 先问，
        // 哪怕字面写动词被拼名藏起来了。只读不带这些的放行。
        let normalized = togetherNormalized(command)
        let orderAware = orderAwareExpanded(command)
        let mutating = hasMutatingSemantics(normalized)
            || hasMutatingSemantics(command)
            || hasMutatingSemantics(orderAware)
        let mention = mentionsTogetherData(command)
            || pathSequenceMention(orderAware)
            || dotFoldedMention(orderAware)
            || mentionPatternsMatch(togetherNormalized(orderAware))
        // 解码后喂 shell/eval：解出来的就是一段没法静态看的命令，
        // 不管字面提没提一起听都先问（和下载后直接执行同一口径）。
        // 解码只落普通文件、不进 shell 的不算。
        if decodeFeedsShell(command) {
            return "解码后直接执行"
        }
        if mention && (mutating || interpreterInline(command)
                        || interpreterInline(orderAware)) {
            return "删改一起听数据"
        }
        // 解码拼命令位：$(echo cm0= | base64 -d) 一起听路径，
        // 动词是解出来的，字面写语义看不见，提到一起听就先问。
        if mention && decodePresent(command)
            && (assembledCommandPosition(command)
                || firstMatch([#"(^|[;|&]\s*)`[^`]*\b(base64|base32|xxd|openssl)\b"#],
                              in: command) != nil) {
            return "删改一起听数据"
        }
        if expansionNearSharedData(command) && mutating {
            return "删改一起听数据"
        }
        if overflowSuspected(command)
            && (mutating || assembledCommandPosition(command)
                || interpreterInline(command)) {
            return "删改一起听数据"
        }
        // Fail-closed 白名单层：证明不了目标在共享外就先问
        if let hit = failClosedHit(in: command) { return hit }
        return nil
    }

// MARK: - Fail-closed 白名单层（学 Claude Code/Codex/Continue 的口径）
    //
    // 不再逐个堵拼法。自动放行只有两种能证明的形态：
    //   1. 只读动词白名单（ls/cat/grep/find 列举/git status…），且没有写重定向；
    //   2. 写命令的每个目标都是字面路径，且能证明落在共享目录外
    //      （/tmp、workspace、offloads、$HOME 下，或无 cd 的相对字面名）。
    // 变量/替换/通配/花括号/解码/解释器内联/cd 后相对路径/未知动词带动态目标，
    // 只要证明不了目标在共享外，就先问。通配和花括号若字面前缀已是共享外的
    // 绝对目录，展开跨不过 `/`，算能证明；`$` 展开能拼出 `../`，不算。
    private static let readOnlyVerbs: Set<String> = [
        "ls", "cat", "head", "tail", "grep", "egrep", "fgrep", "rg", "wc",
        "sort", "uniq", "cut", "tr", "pwd", "echo", "printf", "test", "[",
        "stat", "file", "du", "df", "which", "type", "date", "whoami",
        "hostname", "uname", "env", "printenv", "basename", "dirname",
        "realpath", "readlink", "md5sum", "sha256sum", "shasum", "xxd",
        "od", "strings", "jq", "yq", "diff", "cmp", "comm", "column",
        "true", "false", "sleep", "seq", "yes", "tac", "rev", "fold",
        "expand", "nl", "paste", "join", "look", "id", "groups", "ps",
        "top", "free", "uptime", "history", "alias", "declare", "local",
        "export", "readonly", "typeset", "shift", "set", "shopt", "umask", "jobs",
        "fg", "bg", "wait", "kill", "return", "break", "continue",
        "exit", "command", "builtin", "hash", "help", "man",
        "info", "apropos", "whatis", "less", "more", "most", "bat",
        "tree", "exa", "eza", "locate", "whereis", "getconf",
        "locale", "tty", "stty", "tput", "clear", "reset", "cal", "bc",
        "expr", "factor",
    ]
    private static let mutatingVerbs: Set<String> = [
        "rm", "rmdir", "mv", "cp", "dd", "install", "ln", "truncate",
        "tee", "shred", "unlink", "touch", "mkdir", "rsync", "scp",
        "sftp", "patch", "chmod", "chown", "chgrp", "curl", "wget",
        "tar", "unzip", "zip", "7z", "ditto", "cpio", "ffmpeg", "gzip",
        "gunzip", "bzip2", "bunzip2", "xz", "unxz", "sed", "perl",
        "awk", "gawk", "mawk", "find", "xargs", "git", "openssl",
        "base64", "base32", "xxd", "split", "csplit", "mkfifo",
        "mknod", "rename", "link", "symlink", "fallocate",
    ]
    private static let interpreterVerbs: Set<String> = [
        "python", "python3", "node", "nodejs", "ruby", "perl", "php",
        "lua", "deno", "bun", "osascript", "sh", "bash", "zsh", "dash",
        "ksh", "fish", "pwsh", "powershell",
    ]
    /// 赋值前缀里能塞执行钩子的变量名：带了就不是只读证明。
    private static let dangerousAssignmentKeys: Set<String> = [
        "PATH", "IFS", "ENV", "BASH_ENV", "ZDOTDIR", "SHELLOPTS", "BASHOPTS",
        "GIT_PAGER", "PAGER", "GIT_EXTERNAL_DIFF", "GIT_SSH", "GIT_SSH_COMMAND",
        "PYTHONPATH", "PYTHONSTARTUP", "NODE_OPTIONS", "RUBYOPT", "PERL5OPT",
        "PERL5LIB", "TAR_OPTIONS", "LESSOPEN", "LESSCLOSE", "MANPAGER",
    ]

    private static func isDangerousAssignmentKey(_ key: String) -> Bool {
        dangerousAssignmentKeys.contains(key)
            || key.hasPrefix("LD_") || key.hasPrefix("DYLD_")
            || key.hasPrefix("GIT_CONFIG")
    }

    private static func assignmentKey(_ t: String) -> String? {
        guard let eq = t.firstIndex(of: "=") else { return nil }
        let key = String(t[..<eq])
        guard let first = key.first, first.isLetter || first == "_",
              key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" })
        else { return nil }
        return key
    }

    /// 大小写不敏感文件系统上 /VAR/MINIS/SHARED 就是共享目录，
    /// 路径比较一律先小写化。
    private static func lowerPath(_ t: String) -> String {
        normalizedLiteralPath(t).lowercased()
    }

    private static func isProtectedSegment(_ seg: String) -> Bool {
        ["together", "music", "shared", "minis"].contains(seg.lowercased())
    }

    /// 组合短旗标扫描：-ro值 / -xC目录 / -we代码 这类，旗标字母
    /// 不一定在第一位。带值字母后面的整段是它的值，不再当旗标看
    /// （sort -k键 里的 o 不是 -o，perl -M模块 里的 e 不是 -e）。
    private static func shortFlagPresent(_ args: [String],
                                         flags: Set<Character>,
                                         valueLetters: Set<Character>) -> Bool {
        var i = 0
        while i < args.count {
            let a = args[i]; i += 1
            guard a.hasPrefix("-"), !a.hasPrefix("--"), a.count > 1 else { continue }
            let chars = Array(a.dropFirst())
            var pos = 0
            while pos < chars.count {
                let ch = chars[pos]
                if flags.contains(ch) { return true }
                if valueLetters.contains(ch) {
                    if pos == chars.count - 1 { i += 1 }
                    break
                }
                pos += 1
            }
        }
        return false
    }

    /// 位置参数收集：跳过带值选项的值（-o 值 / -ovalue / --output 值），
    /// 重定向运算符和它的目标不算位置参数。
    private static func positionalArgs(_ args: [String],
                                       valueLetters: Set<Character>,
                                       valueLongOptions: Set<String>) -> [String] {
        var out: [String] = []
        var i = 0
        var afterTerminator = false
        while i < args.count {
            let a = args[i]; i += 1
            if afterTerminator { out.append(a); continue }
            if a == "--" { afterTerminator = true; continue }
            if [">", ">>", "2>", "1>", "&>", ">&", "<", "<<", "<<<"].contains(a) {
                i += 1; continue
            }
            if a.hasPrefix(">") || a.hasPrefix("<") || a.hasPrefix("&>") { continue }
            if a.hasPrefix("--") {
                if !a.contains("="), valueLongOptions.contains(a) { i += 1 }
                continue
            }
            if a.hasPrefix("-"), a.count > 1 {
                let chars = Array(a.dropFirst())
                var pos = 0
                while pos < chars.count {
                    if valueLetters.contains(chars[pos]) {
                        if pos == chars.count - 1 { i += 1 }
                        break
                    }
                    pos += 1
                }
                continue
            }
            out.append(a)
        }
        return out
    }

    /// fd 的执行形态：--exec / --exec=命令 / --exec-batch[=命令] /
    /// -x / -x命令 / -X / -X命令 / 组合旗标里的 x/X。
    private static func fdExecForm(_ args: [String]) -> Bool {
        var i = 0
        while i < args.count {
            let a = args[i]; i += 1
            if a == "--exec" || a == "--exec-batch"
                || a.hasPrefix("--exec=") || a.hasPrefix("--exec-batch=") {
                return true
            }
            guard a.hasPrefix("-"), !a.hasPrefix("--"), a.count > 1 else { continue }
            let chars = Array(a.dropFirst())
            var pos = 0
            while pos < chars.count {
                let ch = chars[pos]
                if ch == "x" || ch == "X" { return true }
                if ["e", "t", "d", "E", "S", "j"].contains(ch) {
                    if pos == chars.count - 1 { i += 1 }
                    break
                }
                pos += 1
            }
        }
        return false
    }

    /// fd 执行开关之前的搜索位置参数（第一个是模式，第二个起是路径）。
    private static func fdSearchPaths(_ args: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]; i += 1
            if a == "--exec" || a == "--exec-batch"
                || a.hasPrefix("--exec=") || a.hasPrefix("--exec-batch=") { break }
            if a.hasPrefix("--") {
                if !a.contains("="),
                   ["--extension", "--type", "--max-depth", "--exclude",
                    "--size", "--threads", "--changed-within",
                    "--changed-before", "--owner"].contains(a) { i += 1 }
                continue
            }
            if a.hasPrefix("-"), a.count > 1 {
                let chars = Array(a.dropFirst())
                var pos = 0
                var stop = false
                while pos < chars.count {
                    let ch = chars[pos]
                    if ch == "x" || ch == "X" { stop = true; break }
                    if ["e", "t", "d", "E", "S", "j"].contains(ch) {
                        if pos == chars.count - 1 { i += 1 }
                        break
                    }
                    pos += 1
                }
                if stop { break }
                continue
            }
            out.append(a)
        }
        return out
    }

    /// fd/find 执行开关后面真正跑的命令参数（不含命令本身和 {} 占位）：
    /// fd . /tmp -x rm /共享 和 find /tmp -exec rm /共享 {} 都靠这步。
    private static func execCommandArgs(_ args: [String], verb: String) -> [String] {
        var i = 0
        while i < args.count {
            let a = args[i]; i += 1
            var command: String? = nil
            if verb == "fd" {
                if a == "--exec" || a == "--exec-batch" {
                    if i < args.count { command = args[i]; i += 1 }
                } else if a.hasPrefix("--exec=") {
                    command = String(a.dropFirst("--exec=".count))
                } else if a.hasPrefix("--exec-batch=") {
                    command = String(a.dropFirst("--exec-batch=".count))
                } else if a.hasPrefix("-"), !a.hasPrefix("--"), a.count > 1 {
                    let chars = Array(a.dropFirst())
                    var pos = 0
                    while pos < chars.count {
                        let ch = chars[pos]
                        if ch == "x" || ch == "X" {
                            let rest = pos + 1 < chars.count
                                ? String(chars[(pos + 1)...]) : ""
                            if rest.isEmpty {
                                if i < args.count { command = args[i]; i += 1 }
                            } else { command = rest }
                            break
                        }
                        if ["e", "t", "d", "E", "S", "j"].contains(ch) {
                            if pos == chars.count - 1 { i += 1 }
                            break
                        }
                        pos += 1
                    }
                }
            } else if ["-exec", "-execdir", "-ok", "-okdir"].contains(a) {
                if i < args.count { command = args[i]; i += 1 }
            }
            if command != nil {
                var rest: [String] = []
                while i < args.count {
                    let t = args[i]; i += 1
                    if t == ";" || t == "\\;" || t == "+" { break }
                    if t != "{}" { rest.append(t) }
                }
                return rest
            }
        }
        return []
    }

    /// 只读动词的执行钩子形态：rg --pre、man -P、sort --compress-program、
    /// awk system()。跑的是外部程序，目标在共享外也证明不了，先问。
    private static func execHookForm(verb: String, args: [String]) -> Bool {
        switch verb {
        case "rg":
            return args.contains { $0 == "--pre" || $0.hasPrefix("--pre=") }
        case "man":
            return shortFlagPresent(args, flags: ["P"], valueLetters: ["M", "S", "s"])
                || args.contains { $0 == "--pager" || $0.hasPrefix("--pager=") }
        case "sort":
            return args.contains {
                $0 == "--compress-program" || $0.hasPrefix("--compress-program=")
            }
        case "awk", "gawk", "mawk":
            return args.contains { $0.contains("system(") || $0.contains("getline") }
        default:
            return false
        }
    }

    /// 字面路径归一：`//var/minis/./shared` 和 `/var/minis/shared` 是同一个
    /// 地方，判定前先把空段和 `.` 段压掉（`..` 留着，它是逃逸信号）。
    private static func normalizedLiteralPath(_ t: String) -> String {
        let absolute = t.hasPrefix("/")
        let segs = t.split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init).filter { $0 != "." }
        if segs.isEmpty { return absolute ? "/" : "." }
        return (absolute ? "/" : "") + segs.joined(separator: "/")
    }

    /// 花括号组里藏 `..` 或 `/`：展开能跨目录（`/tmp/{..,x}/var/...`），
    /// 字面前缀再安全也证明不了。
    private static func braceContentRisky(_ t: String) -> Bool {
        // 单趟栈扫描：旧写法每个 { 都往后扫到配对 }，成串未闭合 {
        // 直接平方级。栈里每层记「这一组里见过 / 或逃逸 ..」，
        // 内层闭合时把标记传给外层。{1..3} / {a..z} 是范围展开，
        // 不是逃逸，不标记。
        let chars = Array(t)
        var stack: [Bool] = []
        var idx = 0
        while idx < chars.count {
            let ch = chars[idx]
            switch ch {
            case "{":
                stack.append(false)
            case "}":
                if let risky = stack.popLast(), risky { return true }
            case "/":
                if !stack.isEmpty { stack[stack.count - 1] = true }
            case ".":
                if !stack.isEmpty, idx + 1 < chars.count, chars[idx + 1] == "." {
                    let before: Character? = idx > 0 ? chars[idx - 1] : nil
                    let after: Character? = idx + 2 < chars.count ? chars[idx + 2] : nil
                    var isRange = false
                    if let before = before, let after = after {
                        isRange = (before.isNumber || before.isLetter)
                            && (after.isNumber || after.isLetter)
                    }
                    if !isRange { stack[stack.count - 1] = true }
                }
            default:
                break
            }
            idx += 1
        }
        return false
    }

    /// token 是不是动态构造（展开后才知道真值）。
    private static func hasDynamicConstruct(_ t: String) -> Bool {
        t.contains("$") || t.contains("`") || t.contains("<(")
            || t.contains(">(") || t.contains("*") || t.contains("?")
            || t.contains("[") || t.contains("{") || t.contains("~")
            || t.contains("\\")
    }

    /// 动态 token 能不能证明落在共享外：字面前缀是共享外的绝对目录，
    /// 且动态部分只是通配/花括号（跨不过 `/`），或 $HOME/~/ 开头。
    private static func dynamicProvenOutside(_ t: String) -> Bool {
        if braceContentRisky(t) { return false }
        if t.hasPrefix("$HOME/") || t.hasPrefix("~/") || t == "~" {
            let rest = t.dropFirst(t.hasPrefix("$HOME/") ? 6 : (t == "~" ? 1 : 2))
            return !rest.contains("$") && !rest.contains("`")
                && !rest.split(separator: "/").contains("..")
        }
        let n = lowerPath(t)
        let safePrefixes = ["/tmp/", "/var/tmp/", "/var/minis/workspace/",
                            "/var/minis/offloads/"]
        guard n == "/dev/null"
                || safePrefixes.contains(where: { n.hasPrefix($0) })
        else { return false }
        // $ 与反引号能拼出 ../ 逃逸，不算证明；通配/花括号跨不过 /
        return !n.contains("$") && !n.contains("`") && !n.contains("<(")
            && !n.split(separator: "/").contains("..")
    }

    /// 字面路径能不能证明在共享外。
    private static func literalProvenOutside(_ t: String, cdSeen: Bool) -> Bool {
        let n = lowerPath(t)
        if n.hasPrefix("/") {
            // 共享目录本身、它的祖先、以及 /var/minis 底下除
            // workspace/offloads 外的地方，都证明不了在共享外。
            if n == "/" || n == "/var" || n == "/var/minis" { return false }
            if n.hasPrefix("/var/minis/"),
               n != "/var/minis/workspace",
               !n.hasPrefix("/var/minis/workspace/"),
               n != "/var/minis/offloads",
               !n.hasPrefix("/var/minis/offloads/") {
                return false
            }
            return !n.split(separator: "/").contains("..")
        }
        // 相对字面名：没 cd 过就落在默认工作区；带 .. 或指向
        // together/music/shared/minis 段就证明不了。
        if cdSeen { return false }
        let segs = n.split(separator: "/").map(String.init)
        if segs.contains("..") { return false }
        if segs.contains(where: { isProtectedSegment($0) }) {
            return false
        }
        return true
    }

    /// 写目标能不能证明在共享外（字面/动态统一口径）。
    private static func targetProvenOutside(_ t: String, cdSeen: Bool) -> Bool {
        if t.hasPrefix("http://") || t.hasPrefix("https://")
            || t.hasPrefix("ftp://") || t == "-" { return true }
        if hasDynamicConstruct(t) {
            if dynamicProvenOutside(t) { return true }
            // 相对通配/花括号且没 cd：落在默认工作区，跨不过 /
            if !cdSeen, !t.hasPrefix("/"), !t.contains("$"),
               !t.contains("`"),
               !t.split(separator: "/").contains(".."),
               !braceContentRisky(t),
               !t.split(separator: "/").contains(where: {
                   isProtectedSegment(String($0))
               }) { return true }
            return false
        }
        return literalProvenOutside(t, cdSeen: cdSeen)
    }

    /// 段内分词：`$(...)` / `${...}` / 反引号里的空格不拆，
    /// 不然 `$(echo rm) /tmp/x` 的动词会被拆成 `$(echo` + `rm)`，
    /// 目标判定就把 `rm)` 当成目标误问。普通括号不算深度，
    /// 子 shell `(cd ...; rm ...)` 仍按段判。
    private static func failClosedTokens(_ seg: String) -> [String] {
        var tokens: [String] = []
        var cur = ""
        var depth = 0
        var inBacktick = false
        var i = seg.startIndex
        while i < seg.endIndex {
            let ch = seg[i]
            let next = seg.index(after: i)
            if ch == "`" {
                inBacktick.toggle()
                cur.append(ch); i = next; continue
            }
            if !inBacktick, ch == "$", next < seg.endIndex,
               seg[next] == "(" || seg[next] == "{" {
                depth += 1
                cur.append(ch); cur.append(seg[next])
                i = seg.index(after: next); continue
            }
            if !inBacktick, depth > 0, ch == ")" || ch == "}" {
                depth -= 1
                cur.append(ch); i = next; continue
            }
            if ch == " ", depth == 0, !inBacktick {
                if !cur.isEmpty { tokens.append(cur); cur = "" }
                i = next; continue
            }
            cur.append(ch); i = next
        }
        if !cur.isEmpty { tokens.append(cur) }
        return tokens
    }

    /// 段里命令替换/进程替换的内层命令：`$(...)`、反引号、`<()`、`>()`。
    /// 只读动词和纯赋值也不能对内层视而不见，内层先按同一口径判。
    private static func substitutionInners(_ seg: String) -> [String] {
        // 单趟栈扫描：旧写法每个 $( 都往后扫配对 )，成串未闭合
        // $( 直接平方级。内层总数/总长封顶，超了返回一个证明不了
        // 的合成内层 fail closed，不造巨大字符串表。
        let chars = Array(seg)
        var inners: [String] = []
        var totalInnerChars = 0
        // 栈元素：(内层起始下标, 是不是命令/进程替换；普通括号记 -1 起始)
        var stack: [(start: Int, isSub: Bool)] = []
        var backtickStart: Int? = nil
        var idx = 0
        while idx < chars.count {
            let ch = chars[idx]
            if ch == "`" {
                if let start = backtickStart {
                    let inner = String(chars[start..<idx])
                    totalInnerChars += inner.count
                    if inners.count >= 64 || totalInnerChars > 16384 {
                        return ["frobnicate $TARGET"]
                    }
                    inners.append(inner)
                    backtickStart = nil
                } else {
                    backtickStart = idx + 1
                }
                idx += 1
                continue
            }
            if backtickStart == nil {
                if (ch == "$" || ch == "<" || ch == ">"),
                   idx + 1 < chars.count, chars[idx + 1] == "(" {
                    stack.append((start: idx + 2, isSub: true))
                    idx += 2
                    continue
                }
                if ch == "(" {
                    stack.append((start: -1, isSub: false))
                    idx += 1
                    continue
                }
                if ch == ")" {
                    if let top = stack.popLast(), top.isSub {
                        let inner = String(chars[top.start..<idx])
                        totalInnerChars += inner.count
                        if inners.count >= 64 || totalInnerChars > 16384 {
                            return ["frobnicate $TARGET"]
                        }
                        inners.append(inner)
                    }
                    idx += 1
                    continue
                }
            }
            idx += 1
        }
        // 未闭合的替换：把最早那个的内层（封顶截断）交回去判，
        // 里面藏的写动作不能因为没闭合就视而不见。
        if let open = stack.first(where: { $0.isSub }) {
            let end = min(chars.count, open.start + 4096)
            if end > open.start {
                inners.append(String(chars[open.start..<end]))
            } else {
                inners.append("frobnicate $TARGET")
            }
        } else if let start = backtickStart {
            let end = min(chars.count, start + 4096)
            if end > start {
                inners.append(String(chars[start..<end]))
            }
        }
        return inners
    }

    /// 写重定向的每个目标逐个收集：`>/dev/null > /var/minis/shared/x`
    /// 里 /dev/null 是幌子，第二个目标才是真落盘处。fd 复制（>&2、
    /// 2>&1）和进程替换 >() 不算写文件。
    private static func redirectTargets(_ seg: String) -> [String] {
        var targets: [String] = []
        var depth = 0
        var inBacktick = false
        var i = seg.startIndex
        while i < seg.endIndex {
            let ch = seg[i]
            let next = seg.index(after: i)
            if ch == "`" { inBacktick.toggle(); i = next; continue }
            if !inBacktick, ch == "$", next < seg.endIndex,
               seg[next] == "(" || seg[next] == "{" {
                depth += 1; i = seg.index(after: next); continue
            }
            if !inBacktick, depth > 0, ch == ")" || ch == "}" {
                depth -= 1; i = next; continue
            }
            if !inBacktick, depth == 0, ch == ">" {
                // 进程替换 >(cmd) 不是重定向
                if next < seg.endIndex, seg[next] == "(" {
                    i = next; continue
                }
                var j = next
                if j < seg.endIndex, seg[j] == ">" { j = seg.index(after: j) }
                // >|文件 是强制覆盖重定向，| 不是管道
                if j < seg.endIndex, seg[j] == "|" { j = seg.index(after: j) }
                while j < seg.endIndex, seg[j] == " " { j = seg.index(after: j) }
                if j < seg.endIndex, seg[j] == "&" {
                    // >&2 / >&- 是 fd 复制，不落文件；
                    // >&文件 是 stdout+stderr 一起落盘，& 后面就是目标。
                    let afterAmp = seg.index(after: j)
                    if afterAmp < seg.endIndex,
                       seg[afterAmp].isNumber || seg[afterAmp] == "-" {
                        i = afterAmp; continue
                    }
                    j = afterAmp
                    while j < seg.endIndex, seg[j] == " " {
                        j = seg.index(after: j)
                    }
                }
                var target = ""
                while j < seg.endIndex,
                      !" ;|&<>".contains(seg[j]) {
                    target.append(seg[j]); j = seg.index(after: j)
                }
                if !target.isEmpty { targets.append(target) }
                i = j; continue
            }
            i = next
        }
        return targets
    }

    /// 只读动词的写形态：sort -o / uniq 第二个位置参数 / yq -i /
    /// xxd -r / tree -o / jq -i，带了就不是只读。
    private static func readOnlyWriteForm(verb: String, args: [String]) -> Bool {
        switch verb {
        case "sort":
            return shortFlagPresent(args, flags: ["o", "T"],
                                    valueLetters: ["k", "t", "S"])
                || args.contains {
                    $0 == "--output" || $0.hasPrefix("--output=")
                        || $0 == "--temporary-directory"
                        || $0.hasPrefix("--temporary-directory=")
                }
        case "tree":
            return shortFlagPresent(args, flags: ["o"],
                                    valueLetters: ["L", "P", "I"])
                || args.contains { $0 == "--output" || $0.hasPrefix("--output=") }
        case "uniq":
            return positionalArgs(args, valueLetters: ["f", "s", "w"],
                                  valueLongOptions: ["--skip-fields",
                                                     "--skip-chars",
                                                     "--check-chars"]).count >= 2
        case "yq", "jq":
            return shortFlagPresent(args, flags: ["i"],
                                    valueLetters: ["p", "o", "f", "L"])
                || args.contains { a in
                    a == "--inplace" || a == "--in-place"
                        || ((a.hasPrefix("--inplace=")
                                || a.hasPrefix("--in-place="))
                            && !a.hasSuffix("=false") && !a.hasSuffix("=0"))
                }
        case "xxd":
            // 第二个位置参数就是输出文件，不带 -r 也落盘。
            return shortFlagPresent(args, flags: ["r"],
                                    valueLetters: ["l", "s", "c", "g", "o"])
                || positionalArgs(args, valueLetters: ["l", "s", "c", "g", "o"],
                                  valueLongOptions: []).count >= 2
        case "history":
            return shortFlagPresent(args, flags: ["w", "a"],
                                    valueLetters: ["r", "n"])
        case "less", "more", "most":
            return shortFlagPresent(args, flags: ["o", "O"],
                                    valueLetters: ["p", "x", "j", "z", "y", "b", "h"])
                || args.contains {
                    $0 == "--log-file" || $0.hasPrefix("--log-file=")
                }
        default:
            return false
        }
    }

    /// 写命令的目标收集：位置参数、key=value 的值（dd of=、
    /// --target-directory=、--output=）、紧贴选项的值（tar -C/路径、
    /// unzip -d/路径、curl -o/路径）、带值选项的下一个 token、
    /// 以及每个写重定向目标。模式/数值类选项值不是目标，跳过。
    private static func extractTargets(verb: String, args: [String],
                                       redirectTargets: [String]) -> [String] {
        var targetValueOptions: Set<String> = [
            "-o", "-O", "-C", "-t", "--output", "--target-directory",
            "--directory", "--file", "-fprint", "-fprint0", "-fprintf", "-fls",
            "--target", "--prefix", "--root", "--log-file",
            "--temporary-directory",
        ]
        var skipValueOptions: Set<String> = ["--reference"]
        if verb == "sort" {
            skipValueOptions.formUnion(["-k", "--key", "--separator", "-S",
                                        "--buffer-size"])
            targetValueOptions.insert("-T")
        }
        if verb == "tree" { skipValueOptions.formUnion(["-L", "-P", "-I"]) }
        if verb == "history" {
            targetValueOptions.formUnion(["-w", "-a"])
            skipValueOptions.formUnion(["-r", "-n"])
        }
        if ["less", "more", "most"].contains(verb) {
            skipValueOptions.formUnion(["-p", "-x", "-j", "-z", "-y", "-b", "-h"])
        }
        if verb == "xxd" {
            // xxd 的 -o 是偏移量不是输出文件，输出是第二个位置参数。
            targetValueOptions.remove("-o")
            skipValueOptions.formUnion(["-l", "-s", "-c", "-g", "-o"])
        }
        if verb == "yq" || verb == "jq" {
            // yq 的 -o 是输出格式不是文件。
            targetValueOptions.remove("-o")
            skipValueOptions.formUnion(["-p", "-o", "-f", "-L",
                                        "--output-format", "--from-file"])
        }
        if ["awk", "gawk", "mawk"].contains(verb) {
            skipValueOptions.formUnion(["-F", "--field-separator", "-v", "--assign"])
        }
        if ["install", "mkdir"].contains(verb) {
            skipValueOptions.formUnion(["-m", "--mode"])
        }
        if verb == "git" { skipValueOptions.formUnion(["-m", "--message"]) }
        if verb == "curl" { skipValueOptions.formUnion(["-m", "--max-time"]) }
        if verb == "head" || verb == "tail" {
            skipValueOptions.formUnion(["-n", "--lines"])
        }
        if verb == "uniq" {
            skipValueOptions.formUnion(["-f", "--skip-fields", "-s",
                                        "--skip-chars", "-w", "--check-chars"])
        }
        if verb == "find" || verb == "fd" {
            skipValueOptions.formUnion([
                "-name", "-iname", "-path", "-ipath", "-regex", "-iregex",
                "-type", "-maxdepth", "-mindepth", "-mtime", "-mmin", "-size",
                "-perm", "-user", "-group", "-newer", "-links", "-inum",
                "-printf",
            ])
        }
        if ["unzip", "zip", "7z"].contains(verb) { targetValueOptions.insert("-d") }
        if verb == "tar" { targetValueOptions.formUnion(["-f", "-T"]) }
        if verb == "sed" || verb == "awk" { targetValueOptions.insert("-f") }
        if verb == "sort" {
            targetValueOptions.remove("-t"); skipValueOptions.insert("-t")
        }
        if verb == "find" || verb == "fd" {
            targetValueOptions.remove("-t")
            skipValueOptions.formUnion(["-t", "-e", "--extension", "--type"])
        }
        if verb == "curl" || verb == "wget" {
            skipValueOptions.formUnion([
                "-H", "--header", "-X", "--request", "-u", "--user",
                "-A", "--user-agent", "-e", "--referer",
                "-d", "--data", "--data-raw", "--data-binary",
            ])
        }
        // 单字母带值选项按动词区分：目标字母的值是落盘目标，
        // 跳过字母的值是模式/数值。组合旗标逐字母扫，
        // -ro值 / -xC目录 / -so值 / -onotes.txt 都认。
        let targetLetters: Set<Character> = Set(
            targetValueOptions.filter { $0.count == 2 && $0.hasPrefix("-") }
                .compactMap { $0.last })
        let skipLetters: Set<Character> = Set(
            skipValueOptions.filter { $0.count == 2 && $0.hasPrefix("-") }
                .compactMap { $0.last })
        var targets: [String] = []
        var positionals: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            i += 1
            // 重定向运算符和它的目标单独收集，这里不重复算位置参数
            if [">", ">>", "2>", "1>", "&>", ">&", "<", "<<", "<<<"].contains(a) {
                i += 1; continue
            }
            if a.hasPrefix("<") { continue }
            if a.hasPrefix(">") || a.hasPrefix("&>") { continue }
            if a.count > 2, a.first?.isNumber == true, a.contains(">") { continue }
            if a == "--" { continue }
            // key=value：等号后面才是目标（dd of=/路径、--output=/路径）
            if let eq = a.firstIndex(of: "=") {
                let key = String(a[..<eq])
                let value = String(a[a.index(after: eq)...])
                let keyLike = !key.isEmpty && key.allSatisfy {
                    $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-"
                } && (key.first?.isLetter == true || key.hasPrefix("-"))
                if keyLike {
                    // awk -v out=路径 / --assign out=路径：等号右边才是落点
                    if ["awk", "gawk", "mawk"].contains(verb),
                       key == "--assign" || key == "-v" {
                        if let innerEq = value.firstIndex(of: "=") {
                            let rhs = String(value[value.index(after: innerEq)...])
                            if rhs.contains("/") || rhs.contains("$")
                                || rhs.hasPrefix("~") {
                                targets.append(rhs)
                            }
                        }
                        continue
                    }
                    let targetKeys = ["of", "-o", "-O", "--output",
                                      "--target-directory", "--file",
                                      "--directory", "--target", "--prefix",
                                      "--root", "--log-file",
                                      "--temporary-directory"]
                    if !value.isEmpty,
                       value.contains("/") || value.contains("$")
                        || value.contains("`") || value.hasPrefix("~")
                        || targetKeys.contains(key) {
                        targets.append(value)
                    }
                    continue
                }
            }
            if a.hasPrefix("-"), a.count > 1 {
                if targetValueOptions.contains(a) {
                    if i < args.count { targets.append(args[i]); i += 1 }
                    continue
                }
                if skipValueOptions.contains(a) {
                    // awk -v out=路径：值里等号右边是落点，不能当模式跳过
                    if ["awk", "gawk", "mawk"].contains(verb), a == "-v",
                       i < args.count {
                        let value = args[i]
                        if let innerEq = value.firstIndex(of: "=") {
                            let rhs = String(value[value.index(after: innerEq)...])
                            if rhs.contains("/") || rhs.contains("$")
                                || rhs.hasPrefix("~") {
                                targets.append(rhs)
                            }
                        }
                    }
                    i += 1; continue
                }
                if a.hasPrefix("--") { continue }
                let chars = Array(a.dropFirst())
                var pos = 0
                while pos < chars.count {
                    let ch = chars[pos]
                    if targetLetters.contains(ch) {
                        var value = pos + 1 < chars.count
                            ? String(chars[(pos + 1)...]) : ""
                        if value.hasPrefix("=") {
                            value = String(value.dropFirst())
                        }
                        if value.isEmpty {
                            if i < args.count {
                                targets.append(args[i]); i += 1
                            }
                        } else {
                            targets.append(value)
                        }
                        break
                    }
                    if skipLetters.contains(ch) {
                        var value = pos + 1 < chars.count
                            ? String(chars[(pos + 1)...]) : ""
                        if value.hasPrefix("=") {
                            value = String(value.dropFirst())
                        }
                        if value.isEmpty, i < args.count {
                            value = args[i]; i += 1
                        }
                        if ["awk", "gawk", "mawk"].contains(verb), ch == "v",
                           let innerEq = value.firstIndex(of: "=") {
                            let rhs = String(value[value.index(after: innerEq)...])
                            if rhs.contains("/") || rhs.contains("$")
                                || rhs.hasPrefix("~") {
                                targets.append(rhs)
                            }
                        }
                        break
                    }
                    pos += 1
                }
                continue
            }
            positionals.append(a)
        }
        // 位置参数是不是落盘目标按动词分：sort/tree/less/history 的
        // 位置参数是输入（读），落盘走选项；uniq/xxd 第二个位置
        // 参数是输出；yq/jq 原地改时过滤器后面的是文件；awk 的
        // 位置参数是程序和输入，落点走 -v 赋值和重定向；
        // find 的目标是谓词前的搜索路径，fd 的是模式后面的路径，
        // 两者执行开关后面跑的命令参数也算目标。
        switch verb {
        case "sort", "tree", "history", "less", "more", "most",
             "awk", "gawk", "mawk":
            break
        case "uniq", "xxd":
            targets.append(contentsOf: positionals.dropFirst())
        case "yq", "jq":
            if readOnlyWriteForm(verb: verb, args: args) {
                targets.append(contentsOf: positionals.dropFirst())
            }
        case "find":
            var searchPaths: [String] = []
            for a in args {
                if ["-H", "-L", "-P"].contains(a) { continue }
                if a.hasPrefix("-") { break }
                searchPaths.append(a)
            }
            targets.append(contentsOf: searchPaths)
            targets.append(contentsOf: execCommandArgs(args, verb: verb))
        case "fd":
            targets.append(contentsOf: fdSearchPaths(args).dropFirst())
            targets.append(contentsOf: execCommandArgs(args, verb: verb))
        default:
            targets.append(contentsOf: positionals)
        }
        for t in redirectTargets where lowerPath(t) != "/dev/null" {
            targets.append(t)
        }
        return targets
    }

    private static func failClosedHit(in command: String,
                                      cdSeen initialCdSeen: Bool = false,
                                      depth: Int = 0) -> String? {
        // 按 ; && || | & 切段（管道每段单独判，数据流写重定向在段内看）；
        // `$(...)` / `${...}` / 反引号里面的分隔符不切，
        // 不然 `$(echo cm0= | base64 -d) /tmp/x` 会被管道拆成两段误问。
        var segments: [String] = []
        var cur = ""
        var segDepth = 0
        var inBacktick = false
        var i = command.startIndex
        while i < command.endIndex {
            let ch = command[i]
            let next = command.index(after: i)
            if ch == "`" {
                inBacktick.toggle()
                cur.append(ch); i = next; continue
            }
            if !inBacktick, ch == "$", next < command.endIndex,
               command[next] == "(" || command[next] == "{" {
                segDepth += 1
                cur.append(ch); cur.append(command[next])
                i = command.index(after: next); continue
            }
            if !inBacktick, segDepth > 0, ch == ")" || ch == "}" {
                segDepth -= 1
                cur.append(ch); i = next; continue
            }
            if segDepth == 0, !inBacktick,
               ch == ";" || ch == "|" || ch == "&" || ch == "\n" {
                segments.append(cur); cur = ""
                if next < command.endIndex, command[next] == ch {
                    i = command.index(after: next)
                } else { i = next }
                continue
            }
            cur.append(ch); i = next
        }
        segments.append(cur)

        var cdSeen = initialCdSeen
        for segIndex in segments.indices {
            let rawSeg = segments[segIndex]
            let seg = rawSeg.trimmingCharacters(in: .whitespaces)
            guard !seg.isEmpty else { continue }
            // 命令替换内层先判：echo $(rm 共享) / X=$(rm $TARGET)
            // 不能因为外层只读或纯赋值就放行。
            if depth < 8 {
                for inner in substitutionInners(seg) {
                    if failClosedHit(in: inner, cdSeen: cdSeen,
                                     depth: depth + 1) != nil {
                        return "删改一起听数据"
                    }
                }
            } else if !substitutionInners(seg).isEmpty {
                return "删改一起听数据"
            }
            var tokens = failClosedTokens(seg)
            // 去掉段首括号/花括号/取反（下标推进，不逐个 removeFirst）
            var start = 0
            while start < tokens.count,
                  ["(", "{", "!", "time", "nohup"].contains(tokens[start]) {
                start += 1
            }
            if start > 0 { tokens = Array(tokens.dropFirst(start)) }
            guard !tokens.isEmpty else { continue }
            // 纯赋值段不执行东西（危险变量除外：它给后面的命令塞钩子）
            if tokens.allSatisfy({ assignmentKey($0) != nil }) {
                if tokens.contains(where: {
                    assignmentKey($0).map(isDangerousAssignmentKey) == true
                }) { return "删改一起听数据" }
                continue
            }
            // 跳过赋值前缀与 sudo/command/builtin/env/exec/xargs 包装
            // （含它们自己的选项：env -i、exec -a 名字、xargs -0/-I{}）
            var idx = 0
            var assignmentKeys: [String] = []
            var assignmentPairs: [(String, String)] = []
            var xargsSeen = false
            while idx < tokens.count {
                let t = tokens[idx]
                if let key = assignmentKey(t), !t.hasPrefix("/") {
                    assignmentKeys.append(key)
                    assignmentPairs.append(
                        (key, String(t.dropFirst(key.count + 1))))
                    idx += 1; continue
                }
                if ["sudo", "command", "builtin", "env", "exec", "xargs",
                    "nice", "stdbuf"].contains(t) {
                    if t == "xargs" { xargsSeen = true }
                    idx += 1
                    // 包装自己的选项（按包装区分带值选项，
                    // command -p 的 -p 是旗标、sudo -p 才带值）
                    let valueOptions: Set<String>
                    switch t {
                    case "sudo": valueOptions = ["-u", "-g", "-h", "-p", "-C",
                                                 "-T", "-D", "--chdir"]
                    case "env": valueOptions = ["-u", "-C", "--unset", "--chdir"]
                    case "exec": valueOptions = ["-a"]
                    case "xargs": valueOptions = ["-a", "-n", "-P", "-I", "-i",
                                                  "-d", "-E", "-s", "-L", "-l",
                                                  "--arg-file", "--max-args",
                                                  "--max-procs", "--replace",
                                                  "--delimiter", "--eof",
                                                  "--max-chars"]
                    case "nice": valueOptions = ["-n", "--adjustment"]
                    default: valueOptions = []
                    }
                    while idx < tokens.count {
                        let o = tokens[idx]
                        if o == "--" { idx += 1; break }
                        if assignmentKey(o) != nil { break }
                        guard o.hasPrefix("-"), o.count > 1 else { break }
                        // env -S 把整条命令塞在选项值里，证明不了就先问；
                        // 组合形 -iS命令 同样，S 不一定在第一位。
                        if t == "env", o.hasPrefix("--split-string") {
                            return "删改一起听数据"
                        }
                        // env/sudo/exec 的组合短选项逐字母扫：
                        // env -iC目录、env -C目录、sudo -D目录、
                        // exec -a名字，带值字母后面整段是值。
                        if ["env", "sudo", "exec"].contains(t),
                           o.hasPrefix("-"), !o.hasPrefix("--"), o.count > 1 {
                            let valueLetters: Set<Character> =
                                t == "env" ? ["u", "C"]
                                : t == "sudo" ? ["u", "g", "h", "p", "C", "T", "D"]
                                : ["a"]
                            let chars = Array(o.dropFirst())
                            var pos = 0
                            var consumedNext = false
                            while pos < chars.count {
                                let ch = chars[pos]
                                if t == "env", ch == "S" {
                                    return "删改一起听数据"
                                }
                                if valueLetters.contains(ch) {
                                    var value = pos + 1 < chars.count
                                        ? String(chars[(pos + 1)...]) : ""
                                    if value.hasPrefix("=") {
                                        value = String(value.dropFirst())
                                    }
                                    if value.isEmpty, idx + 1 < tokens.count {
                                        value = tokens[idx + 1]
                                        consumedNext = true
                                    }
                                    if (t == "env" && ch == "C")
                                        || (t == "sudo" && ch == "D") {
                                        cdSeen = !(value.hasPrefix("/")
                                            && !hasDynamicConstruct(value)
                                            && literalProvenOutside(value, cdSeen: true)
                                            && lowerPath(value) != "/var/minis")
                                    }
                                    break
                                }
                                pos += 1
                            }
                            idx += consumedNext ? 2 : 1
                            continue
                        }
                        // --chdir=目录 改了后续相对路径的落点
                        if o.hasPrefix("--chdir=") {
                            let dest = String(o.dropFirst("--chdir=".count))
                            cdSeen = !(dest.hasPrefix("/")
                                && !hasDynamicConstruct(dest)
                                && literalProvenOutside(dest, cdSeen: true)
                                && lowerPath(dest) != "/var/minis")
                            idx += 1; continue
                        }
                        if valueOptions.contains(o) {
                            // --chdir 目录（空格形）和 -C 目录一样
                            // 改了后续相对路径的落点。
                            if o == "--chdir" {
                                if idx + 1 < tokens.count {
                                    let dest = tokens[idx + 1]
                                    cdSeen = !(dest.hasPrefix("/")
                                        && !hasDynamicConstruct(dest)
                                        && literalProvenOutside(dest, cdSeen: true)
                                        && lowerPath(dest) != "/var/minis")
                                } else { cdSeen = true }
                            }
                            idx += 2; continue
                        }
                        idx += 1
                    }
                    continue
                }
                break
            }
            guard idx < tokens.count else { continue }
            let verbToken = tokens[idx]
            let verb = (verbToken as NSString).lastPathComponent.lowercased()
            let args = Array(tokens.dropFirst(idx + 1))
            // 赋值前缀能塞 GIT_PAGER / LD_PRELOAD 这类执行钩子，
            // 危险键直接先问；良性赋值不拦，钩子类下面按类判。
            if assignmentKeys.contains(where: isDangerousAssignmentKey) {
                return "删改一起听数据"
            }

            if ["cd", "pushd", "popd", "chdir"].contains(verb) {
                // cd 到共享外的字面绝对目录，后续相对路径仍可证明；
                // cd 到共享/一起听/曲库、共享的祖先（/、/var、/var/minis）、
                // 相对或动态目录，后续相对路径证明不了。
                if let dest = args.first(where: { !$0.hasPrefix("-") }),
                   dest.hasPrefix("/"), !hasDynamicConstruct(dest),
                   !dest.split(separator: "/").contains("..") {
                    let n = lowerPath(dest)
                    let unproven = n == "/" || n == "/var" || n == "/var/minis"
                        || n == "/var/minis/shared"
                        || n.hasPrefix("/var/minis/shared/")
                        || n == "/var/minis/together"
                        || n.hasPrefix("/var/minis/together/")
                        || n == "/var/minis/music"
                        || n.hasPrefix("/var/minis/music/")
                    cdSeen = unproven
                } else {
                    cdSeen = true
                }
                continue
            }

            let redirects = redirectTargets(seg)
            let hasWriteRedirect = redirects.contains {
                lowerPath($0) != "/dev/null"
            }
            // 赋值前缀的执行钩子按类判：危险键（LD_PRELOAD/GIT_PAGER
            // 这类）上面已拦；HOME 改了 ~/ 的落点，GIT_WORK_TREE /
            // GIT_DIR / GIT_INDEX_FILE 改了 git 的落点，EDITOR 改了
            // git commit 跑的程序。良性赋值（FOO=bar ls）不拦。
            func assignmentValue(_ key: String) -> String? {
                assignmentPairs.last(where: { $0.0 == key })?.1
            }
            if let home = assignmentValue("HOME"),
               !targetProvenOutside(home, cdSeen: true) {
                let usesHome = args.contains {
                    $0.hasPrefix("~/") || $0 == "~"
                        || $0.contains("$HOME") || $0.contains("${HOME}")
                }
                let writes = mutatingVerbs.contains(verb) || hasWriteRedirect
                    || readOnlyWriteForm(verb: verb, args: args)
                    || !readOnlyVerbs.contains(verb)
                if usesHome, writes { return "删改一起听数据" }
            }
            for key in ["GIT_WORK_TREE", "GIT_DIR", "GIT_INDEX_FILE",
                        "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR"] {
                if let value = assignmentValue(key),
                   !targetProvenOutside(value, cdSeen: true) {
                    return "删改一起听数据"
                }
            }
            if ["EDITOR", "VISUAL", "GIT_EDITOR", "GIT_SEQUENCE_EDITOR",
                "GIT_ASKPASS", "SSH_ASKPASS"].contains(where: {
                    assignmentValue($0) != nil
                }),
               verb == "git" || verb == "crontab" {
                let sub = args.first(where: { !$0.hasPrefix("-") }) ?? ""
                if verb == "crontab"
                    || ["commit", "rebase", "merge", "cherry-pick", "revert",
                        "am", "apply", "tag"].contains(sub) {
                    return "删改一起听数据"
                }
            }
            if execHookForm(verb: verb, args: args) {
                return "删改一起听数据"
            }
            // trap/eval/source 不是只读：参数里藏写动作、动态目标或
            // 共享路径就先问；纯字面无害形态放行。
            if ["trap", "eval", "source", "."].contains(verb) {
                let risky = args.contains { a in
                    hasDynamicConstruct(a) && !dynamicProvenOutside(a)
                        || lowerPath(a).hasPrefix("/var/minis/shared")
                        || a.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" })
                            .contains(where: { isProtectedSegment(String($0)) })
                } || hasMutatingSemantics(seg)
                // eval LD_PRELOAD=... 这类赋值钩子藏在参数里，
                // 不走赋值前缀那条检查，这里单独认。
                let dangerousAssign = args.contains { a in
                    assignmentKey(a).map(isDangerousAssignmentKey) == true
                        || ["LD_PRELOAD=", "LD_LIBRARY_PATH=", "DYLD_",
                            "GIT_PAGER=", "PAGER="].contains(where: {
                                a.contains($0)
                            })
                }
                // cd 进共享后 source/eval 相对路径，落点证明不了。
                let cdRelative = cdSeen && (
                    ((verb == "source" || verb == ".")
                        && args.contains {
                            !$0.hasPrefix("-") && !$0.hasPrefix("/")
                                && !$0.hasPrefix("~")
                        })
                    || (verb == "eval" && args.dropFirst().contains {
                        !$0.hasPrefix("-") && !$0.hasPrefix("/")
                            && !$0.hasPrefix("~") && !$0.contains("://")
                    }))
                if risky || hasWriteRedirect || dangerousAssign || cdRelative {
                    return "删改一起听数据"
                }
                continue
            }
            // 只读白名单：无写重定向、无写形态。良性赋值前缀不拦，
            // 危险键和赋值钩子上面已判。
            if readOnlyVerbs.contains(verb), !hasDynamicConstruct(verbToken) {
                if verb == "export" || verb == "declare" || verb == "local"
                    || verb == "readonly" || verb == "typeset" {
                    if args.contains(where: { a in
                        assignmentKey(a).map(isDangerousAssignmentKey) == true
                            || isDangerousAssignmentKey(a)
                    }) { return "删改一起听数据" }
                }
                // xargs 的目标在 stdin 里：只读动词的写形态
                // （uniq/xxd 第二位置参数、sort -o、yq -i）落点
                // 证明不了，先问；xargs ls/cat 这类纯读放行。
                if xargsSeen,
                   readOnlyWriteForm(verb: verb, args: args)
                    || verb == "uniq" || verb == "xxd" {
                    return "删改一起听数据"
                }
                if !hasWriteRedirect, !readOnlyWriteForm(verb: verb, args: args) {
                    continue
                }
            }
            if verb == "git", !hasWriteRedirect {
                // 全局选项在子命令前面：-C 目录 / --git-dir 目录的值
                // 不是子命令，要跳过再看子命令。-c / --config-env /
                // --exec-path 能塞 pager/fsmonitor/外部程序这类执行钩子，
                // 带了就不算只读证明，直接先问。
                var j = 0
                var gitHookOption = false
                while j < args.count {
                    let a = args[j]
                    if a == "-C" || a == "--git-dir" || a == "--work-tree"
                        || a == "--namespace" || a == "--super-prefix" {
                        j += 2; continue
                    }
                    if a.hasPrefix("--git-dir=") || a.hasPrefix("--work-tree=")
                        || a.hasPrefix("--namespace=")
                        || a.hasPrefix("--super-prefix=")
                        || (a.hasPrefix("-C") && a.count > 2) {
                        j += 1; continue
                    }
                    if a == "-c" || a == "--config-env" || a == "--exec-path" {
                        gitHookOption = true; j += 2; continue
                    }
                    if a.hasPrefix("--config-env=") || a.hasPrefix("--exec-path=")
                        || (a.hasPrefix("-c") && a.count > 2) {
                        gitHookOption = true; j += 1; continue
                    }
                    if a.hasPrefix("-"), a.count > 1 { j += 1; continue }
                    break
                }
                if gitHookOption { return "删改一起听数据" }
                let sub = j < args.count ? args[j] : ""
                let rest = j + 1 < args.count ? Array(args.dropFirst(j + 1)) : []
                // --output 落盘、--ext-diff/--textconv 跑外部程序，都不是只读
                let gitWriteArg = rest.contains {
                    $0 == "--output" || $0.hasPrefix("--output=")
                        || $0 == "--ext-diff" || $0 == "--textconv"
                        || $0.hasPrefix("--open-files-in-pager")
                }
                if !gitWriteArg {
                    let readOnlySub = ["status", "log", "diff", "show",
                                       "rev-parse", "ls-files", "describe",
                                       "blame", "cat-file", "rev-list",
                                       "shortlog", "name-rev", "merge-base",
                                       "ls-tree", "grep"].contains(sub)
                        || (sub == "branch" && rest.allSatisfy({
                            ["-a", "-r", "-v", "-vv", "--list",
                             "--show-current", "--all", "--remotes",
                             "--verbose"].contains($0) }))
                        || (sub == "tag" && rest.allSatisfy({
                            ["-l", "--list", "-n"].contains($0)
                                || $0.hasPrefix("-n") }))
                        || (sub == "remote" && (rest.isEmpty || rest == ["-v"]
                            || rest == ["--verbose"] || rest.first == "show"
                            || rest.first == "get-url"))
                    if readOnlySub {
                        continue
                    }
                }
            }
            if verb == "tar", args.contains(where: { $0.contains("t") && $0.hasPrefix("-") }),
               !hasWriteRedirect { continue }
            if verb == "find" || verb == "fd" {
                let destructive = (verb == "fd" && fdExecForm(args))
                    || args.contains(where: {
                        ["-delete", "-exec", "-execdir", "-ok", "-okdir",
                         "-fprint", "-fprint0", "-fprintf", "-fls"].contains($0)
                    })
                if !destructive, !hasWriteRedirect { continue }
                // 破坏形态没写搜索路径就是当前目录：cd 过证明不了
                // （cd shared && fd -x /bin/rm 的 /bin/rm 是执行命令，
                // 不是搜索路径）。
                if destructive, cdSeen {
                    if verb == "fd", fdSearchPaths(args).count < 2 {
                        return "删改一起听数据"
                    }
                    if verb == "find",
                       !args.contains(where: { !$0.hasPrefix("-") }) {
                        return "删改一起听数据"
                    }
                }
            }
            if verb == "sed", !hasWriteRedirect,
               !shortFlagPresent(args, flags: ["i"], valueLetters: ["e", "f"]),
               !args.contains(where: { $0 == "--in-place" || $0.hasPrefix("--in-place=") }) {
                // sed 只打印；w/e 写命令（含 s/a/b/w/路径紧贴形）不是只读
                if firstMatch([#"(?:^|\s)(?:[0-9]+(?:,[0-9]+)?|\$)?[we](?:\s+|/)\S"#,
                               #"s(.)[^;|&]{0,256}\1[^;|&]{0,256}\1[we](?:\s|/|$)"#],
                              in: seg) == nil {
                    continue
                }
            }

            // 解释器：内联代码/stdin 脚本证明不了就先问；
            // 纯打印/算术的平凡代码放行，跑字面脚本文件且目标在共享外放行。
            if interpreterVerbs.contains(verb) {
                let inlineFlags = ["-c", "-e", "-p", "--eval", "--print",
                                   "eval", "-r", "-"]
                let heredocToken = args.first(where: { $0.contains("<<") })
                // 内联旗标逐字母扫组合形：python3 -Ic代码、
                // perl -we代码 / -wne代码、php -R代码、ruby -pe代码，
                // 内联字母不一定在第一位。带值字母（-m 模块、-M 模块、
                // node -r 模块、php -d 配置）后面的整段是值，不算内联。
                var attachedCode: [String] = []
                var attachedFlagTokens: Set<String> = []
                // perl/ruby 的 -n/-p 是逐行循环（print 会回显输入行）、
                // -i 是原地改文件：带了就不许走平凡打印/算术豁免。
                // 只认短旗标组合里内联/带值字母之前的字母，值里面的
                // 字母不算（如 perl -Mstrict 的 i 是模块名的一部分）。
                var loopOrInPlaceFlag = false
                let loopLetters: Set<Character> =
                    ["perl", "ruby"].contains(verb) ? ["n", "p", "i"] : []
                var inlineFlagPresent = args.contains(where: {
                    inlineFlags.contains($0)
                })
                let inlineLetters: Set<Character>
                let valueLetters: Set<Character>
                switch verb {
                case "python", "python3":
                    inlineLetters = ["c"]; valueLetters = ["m", "W", "X"]
                case "node", "nodejs", "deno", "bun":
                    inlineLetters = ["e", "p"]; valueLetters = ["r"]
                case "ruby":
                    inlineLetters = ["e"]; valueLetters = ["r", "I", "K", "C"]
                case "perl":
                    inlineLetters = ["e", "E"]; valueLetters = ["M", "I", "x"]
                case "php":
                    inlineLetters = ["r", "R", "B", "E", "F"]
                    valueLetters = ["d", "c", "f", "z"]
                case "lua":
                    inlineLetters = ["e"]; valueLetters = ["l"]
                case "osascript":
                    inlineLetters = ["e"]; valueLetters = ["l"]
                default:
                    inlineLetters = ["c"]; valueLetters = ["o"]
                }
                for a in args {
                    if a.hasPrefix("--eval=") {
                        attachedCode.append(String(a.dropFirst("--eval=".count)))
                        attachedFlagTokens.insert(a)
                        inlineFlagPresent = true
                    } else if a.hasPrefix("--print=") {
                        attachedCode.append(String(a.dropFirst("--print=".count)))
                        attachedFlagTokens.insert(a)
                        inlineFlagPresent = true
                    } else if a.hasPrefix("-"), !a.hasPrefix("--"), a.count > 1 {
                        let chars = Array(a.dropFirst())
                        var pos = 0
                        while pos < chars.count {
                            let ch = chars[pos]
                            if loopLetters.contains(ch) {
                                loopOrInPlaceFlag = true
                            }
                            if inlineLetters.contains(ch) {
                                inlineFlagPresent = true
                                attachedFlagTokens.insert(a)
                                let rest = pos + 1 < chars.count
                                    ? String(chars[(pos + 1)...]) : ""
                                if !rest.isEmpty {
                                    attachedCode.append(rest)
                                }
                                break
                            }
                            if valueLetters.contains(ch) { break }
                            pos += 1
                        }
                    }
                }
                let isInline = inlineFlagPresent
                    || !attachedCode.isEmpty
                    || heredocToken != nil
                    || args.contains(where: { $0.hasPrefix("-") && $0.contains("i")
                        && ["perl", "ruby"].contains(verb) })
                if isInline {
                    var codeParts = attachedCode + args.filter { a in
                        !inlineFlags.contains(a) && !a.contains("<<")
                            && !attachedFlagTokens.contains(a)
                            && !(a.hasPrefix("-") && a.count > 1
                                && a.dropFirst().allSatisfy { $0.isLetter })
                    }
                    // heredoc 正文在后续段里（换行已被规范化成 ;）：
                    // 把定界符之前的段拼回来一起判，正文里藏写动作
                    // 或一起听提及就不是平凡代码。
                    if let heredocToken = heredocToken {
                        var delimiter = ""
                        if heredocToken == "<<" || heredocToken == "<<-" {
                            if let pos = args.firstIndex(of: heredocToken),
                               pos + 1 < args.count {
                                delimiter = args[pos + 1]
                                codeParts.removeAll { $0 == delimiter }
                            }
                        } else if let range = heredocToken.range(of: "<<") {
                            delimiter = String(heredocToken[range.upperBound...])
                            if delimiter.hasPrefix("-") {
                                delimiter = String(delimiter.dropFirst())
                            }
                        }
                        var body: [String] = []
                        for later in segments.dropFirst(segIndex + 1) {
                            let piece = later.trimmingCharacters(in: .whitespaces)
                            if !delimiter.isEmpty, piece == delimiter { break }
                            body.append(piece)
                        }
                        if !body.isEmpty {
                            codeParts.append(body.joined(separator: "; "))
                        }
                    }
                    let code = codeParts.joined(separator: " ")
                        .trimmingCharacters(in: .whitespaces)
                    let lowered = code.lowercased()
                    let pureArithmetic = firstMatch(
                        [#"^[0-9][0-9\s+\-*/%().]*$"#], in: code) != nil
                    let trivialPrint = firstMatch(
                        [#"^(print|console\.log|echo|printf)\b[^;|&]{0,512}$"#],
                        in: code) != nil
                        && !["/", "import", "require", "os.", "sys", "open",
                             "process", "environ", "getenv", "eval", "exec",
                             "__", "getattr", "remove", "unlink", "rename",
                             "write", "system", "popen", "subprocess", "fs.",
                             "deno", "io.", "dofile", "loadstring", "loadfile",
                             "file", "truncate", "rmdir", "mkdir", "chmod",
                             "chown", "symlink"].contains(where: {
                                 lowered.contains($0)
                             })
                    let mentionsData = ["together", "music", "shared", "minis"]
                        .contains(where: { lowered.contains($0) })
                    if (pureArithmetic || trivialPrint),
                       !loopOrInPlaceFlag, !mentionsData,
                       !hasWriteRedirect {
                        continue
                    }
                    // 其余内联代码：提及一起听、带写语义、或未知代码，
                    // 都证明不了目标在共享外，先问（fail closed）。
                    return "删改一起听数据"
                }
                // -m 模块执行：pip install --target 共享、venv 共享
                // 这类落点走目标判定；zipfile -l 只列目录放行。
                var moduleName: String? = nil
                var moduleRest: [String] = []
                for (pos, a) in args.enumerated() {
                    if a == "-m", pos + 1 < args.count {
                        moduleName = args[pos + 1]
                        moduleRest = Array(args.dropFirst(pos + 2))
                        break
                    }
                    if a.hasPrefix("-m"), a.count > 2,
                       ["python", "python3"].contains(verb) {
                        moduleName = String(a.dropFirst(2))
                        moduleRest = Array(args.dropFirst(pos + 1))
                        break
                    }
                }
                if let moduleName = moduleName {
                    if xargsSeen { return "删改一起听数据" }
                    let listOnly = moduleName == "zipfile"
                        && moduleRest.contains(where: {
                            $0 == "-l" || $0 == "--list"
                        })
                    if !listOnly {
                        let moduleTargets = extractTargets(
                            verb: verb, args: moduleRest,
                            redirectTargets: redirects)
                        for t in moduleTargets
                        where !targetProvenOutside(t, cdSeen: cdSeen) {
                            return "删改一起听数据"
                        }
                    }
                    continue
                }
                if xargsSeen { return "删改一起听数据" }
                // 跑脚本文件：脚本路径动态、在共享内、或 cd 后相对路径就先问
                var scriptArgs = args
                if (verb == "deno" || verb == "bun"),
                   scriptArgs.first == "run" {
                    scriptArgs = Array(scriptArgs.dropFirst())
                }
                if let script = scriptArgs.first(where: { !$0.hasPrefix("-") }) {
                    if hasDynamicConstruct(script), !dynamicProvenOutside(script) {
                        return "删改一起听数据"
                    }
                    let n = lowerPath(script)
                    if n.hasPrefix("/var/minis/shared")
                        || n.hasPrefix("/var/minis/together")
                        || n.hasPrefix("/var/minis/music") {
                        return "删改一起听数据"
                    }
                    if script.split(separator: "/").contains(where: {
                        isProtectedSegment(String($0))
                    }) { return "删改一起听数据" }
                    if cdSeen, !script.hasPrefix("/") { return "删改一起听数据" }
                }
                continue
            }

            let isMutating = mutatingVerbs.contains(verb) || hasWriteRedirect
                || hasMutatingSemantics(seg)
                || readOnlyWriteForm(verb: verb, args: args)
            let verbDynamic = hasDynamicConstruct(verbToken)
            // 未知动词：没有动态参数、没有共享痕迹、没 cd 后相对参数
            // 就放行（npm/swift 这类正常干活）；其余证明不了，先问。
            if !isMutating, !verbDynamic {
                if xargsSeen, !readOnlyVerbs.contains(verb) {
                    return "删改一起听数据"
                }
                // 动词本身藏着一起听路径或写调用（如内联代码被 ; 切开后
                // 的 open(...)/os.system(...) 段）也算证明不了。
                let verbLowered = verbToken.lowercased()
                let verbRisky = lowerPath(verbToken)
                        .hasPrefix("/var/minis/shared")
                    || verbLowered.contains("/minis/shared/")
                    || (verbToken.contains("(")
                        && ["open", "system", "popen", "subprocess", "exec",
                            "eval", "write", "remove", "unlink", "rmtree",
                            "truncate", "writefile", "rename", "rmdir",
                            "mkdir", "chmod", "chown", "symlink", "extract",
                            "copy", "move", "delete", "spawn", "fork",
                            "load", "import"].contains(where: {
                                verbLowered.contains($0)
                            }))
                let risky = verbRisky || args.contains { a in
                    if hasDynamicConstruct(a), !dynamicProvenOutside(a) {
                        return true
                    }
                    if lowerPath(a).hasPrefix("/var/minis/shared") {
                        return true
                    }
                    if a.split(whereSeparator: {
                        !$0.isLetter && !$0.isNumber && $0 != "_"
                    }).contains(where: { isProtectedSegment(String($0)) }) {
                        return true
                    }
                    if cdSeen, !a.hasPrefix("-"), !a.hasPrefix("/"),
                       !a.hasPrefix("~"), !a.hasPrefix("$HOME"),
                       !a.contains("://"), a != "-" {
                        return true
                    }
                    return false
                }
                if risky { return "删改一起听数据" }
                continue
            }

            // 写命令 / 动态动词：每个目标都要能证明在共享外。
            // xargs 的目标在 stdin 里，证明不了，先问。
            if xargsSeen { return "删改一起听数据" }
            // 落点是当前目录的写形态：cd 过证明不了。
            if cdSeen {
                if verb == "wget",
                   !args.contains(where: {
                       $0 == "-O" || $0.hasPrefix("-O")
                           || $0 == "--output-document"
                           || $0.hasPrefix("--output-document=")
                   }) { return "删改一起听数据" }
                if verb == "curl",
                   shortFlagPresent(args, flags: ["O"],
                                    valueLetters: ["o", "H", "X", "u", "A", "e", "d", "m"])
                    || args.contains("--remote-name") {
                    return "删改一起听数据"
                }
                if verb == "unzip",
                   !shortFlagPresent(args, flags: ["d"], valueLetters: []) {
                    return "删改一起听数据"
                }
                if verb == "tar",
                   shortFlagPresent(args, flags: ["x"], valueLetters: ["f", "C", "T"])
                    || args.contains("--extract"),
                   !shortFlagPresent(args, flags: ["C"], valueLetters: ["f", "T"]),
                   !args.contains(where: {
                       $0 == "--directory" || $0.hasPrefix("--directory=")
                   }) { return "删改一起听数据" }
            }
            let targets = extractTargets(verb: verb, args: args,
                                         redirectTargets: redirects)
            if verbDynamic {
                // 动词本身是拼出来的：cd 后、构造里多带词、或目标不是
                // 全共享外字面绝对路径，都证明不了。
                if cdSeen { return "删改一起听数据" }
                // 裸变量动词 $X 会词拆分：X='rm /共享' 时后面的
                // /tmp/x 只是幌子，证明不了，先问。
                if verbToken.contains("$"), !verbToken.contains("$(") {
                    return "删改一起听数据"
                }
                // 命令替换动词只认单字 echo/printf 和解码拼动词两种
                // 已证明形态，$(cat 文件) 这类结果能拆成多词，先问。
                if verbToken.contains("$(") || verbToken.contains("`") {
                    for inner in substitutionInners(verbToken) {
                        let words = inner.split(separator: " ").map(String.init)
                        let echoShape = (words.first == "echo"
                            || words.first == "printf") && words.count <= 2
                        let decodeShape = ["base64", "base32", "xxd", "openssl"]
                            .contains(where: { inner.contains($0) })
                        if !echoShape, !decodeShape {
                            return "删改一起听数据"
                        }
                    }
                }
                let verbLowered = verbToken.lowercased()
                let verbMentionsData = ["/var/minis", "minis/shared",
                                        "shared/together", "shared/music",
                                        " together/", " music/",
                                        "(together/", "(music/"].contains(where: {
                                            verbLowered.contains($0)
                                        })
                // $(echo rm notes.txt)：替换结果多带一个目标词，
                // 后面的 /tmp/x 只是幌子。
                var echoExtraWords = false
                for inner in substitutionInners(verbToken) {
                    let words = inner.split(separator: " ").map(String.init)
                        .filter { !$0.hasPrefix("-") }
                    if (words.first == "echo" || words.first == "printf"),
                       words.count > 2,
                       !inner.contains("|"), !inner.contains(";"),
                       !inner.contains("&") {
                        echoExtraWords = true
                    }
                }
                let allOutside = !verbMentionsData && !echoExtraWords
                    && !targets.isEmpty
                    && targets.allSatisfy {
                        ($0.hasPrefix("/")
                            && literalProvenOutside($0, cdSeen: true))
                            || dynamicProvenOutside($0)
                    }
                if !allOutside { return "删改一起听数据" }
                continue
            }
            if targets.isEmpty {
                // find/fd 破坏形态没写路径就是当前目录，cd 过证明不了
                if (verb == "find" || verb == "fd"), cdSeen {
                    return "删改一起听数据"
                }
                continue
            }
            for t in targets {
                if !targetProvenOutside(t, cdSeen: cdSeen) {
                    return "删改一起听数据"
                }
            }
        }
        return nil
    }

    /// 命令里有没有解码动作：base64/base32 -d、xxd -r、openssl enc -d。
    private static func decodePresent(_ command: String) -> Bool {
        firstMatch([#"\b(base64|base32)\b[^;|&]{0,256}(\s-[a-zA-Z]*[dD]\b|\s--decode\b)"#,
                    #"\bxxd\b[^;|&]{0,256}\s-[a-zA-Z]*r\b"#,
                    #"\bopenssl\b[^;|&]{0,256}\s-d\b"#], in: command) != nil
    }

    /// 解码结果有没有进 shell 执行：管道喂 sh/bash、eval、sh -c、
    /// source 进程替换。只解码落文件/打印的不算。
    private static func decodeFeedsShell(_ command: String) -> Bool {
        guard decodePresent(command) else { return false }
        return firstMatch([#"\|\s*(sudo\s+)?(sh|bash|zsh|dash|ksh|fish)\b"#,
                           #"\beval\b"#,
                           #"\b(sh|bash|zsh|dash|ksh)\s+-c\b"#,
                           #"(^|[\s;|&])(source|\.)\s*<\("#,
                           #"\b(sh|bash|zsh|dash)\s+<\("#], in: command) != nil
    }

    private static let mutatingPatterns: [String] = [
            // 删除 / 移动 / 复制覆盖 / 落盘安装 / 链接覆盖 / 截断
            #"\b(rm|rmdir|mv|cp|dd|install|ln|truncate|tee|shred|unlink|touch|rsync|scp|sftp|patch)\b"#,
            // find/fd 的执行或删除
            #"(?:^|\s)(?:-(exec|execdir|ok|okdir|delete|fprint0|fprint|fprintf|fls)\b|--(exec|exec-batch)(=|\b)|-[HILpaFsiul]*[xX]\S*)"#,
            // 原地编辑：-i 在参数串任意位置（sed -e ... -i 也算）
            #"\b(sed|perl)\b[^;|&]{0,256}\s-[a-zA-Z]*i\b"#,
            #"\b(sed|perl)\b[^;|&]{0,256}--in-place"#,
            #"\bperl\s+-pi"#,
            // sed 写文件/执行命令：w file、e cmd、s/a/b/w file 都算写，
            // sed -n p 只打印不算（-e 的 e 前面是 -，不在这条里）
            #"\bsed\b[^;|&]{0,256}(?:^|\s)(?:[0-9]+(?:,[0-9]+)?|\$)?[we]\s+\S"#,
            #"\bsed\b[^;|&]{0,256}s(.)[^;|&]{0,256}\1[^;|&]{0,256}\1[we](?:\b|/)"#,
            // git 全局选项在子命令前面：git -C 目录 clean/reset 也算写，
            // git status/log 只读不算
            #"\bgit\b(?:\s+-[Cc]\s+\S+|\s+--git-dir(?:=\S+|\s+\S+)|\s+--work-tree(?:=\S+|\s+\S+)|\s+-[a-zA-Z]+){0,16}\s+(?:(?:clean|reset|checkout|restore|rm|mv)\b|stash\s+(?:pop|apply|drop|clear|push)\b)"#,
            // 重定向写
            #">\s*[^\s;|&]*"#,
            // 下载落盘覆盖
            #"\b(curl|wget)\b.{0,512}(\s-[a-zA-Z]*[oO]\b|--output)"#,
            // 解压覆盖 / 打包写：tar 解包、unzip、7z 解、ditto 复制
            #"\btar\b[^;|&]{0,256}(\s-[a-zA-Z]*[xc]|\s[xc][a-zA-Z]*\b|--extract|--create)"#,
            #"\b(unzip|ditto|cpio)\b"#,
            #"\b7z\b[^;|&]{0,256}\s[xeau]\b"#,
            // python -m zipfile -e 解包覆盖（-l 只列目录不算）
            #"\bpython3?\b[^;|&]{0,256}-m\s+zipfile\b[^;|&]{0,256}(\s-e\b|--extract\b)"#,
            // 转码/压缩输出：ffmpeg 总写输出文件，gzip/bzip2/xz 压完删原文件。
            // 命令位才算，backup.zip 这类文件名里的 zip 不算。
            #"(^|[\s;|&(]|/)(ffmpeg|gzip|gunzip|bzip2|bunzip2|xz|unxz|zip)(?=[\s;|&]|$)"#,
            // 脚本里写/删/改名/复制/解包（.extract( 单文件解包也算）
            #"\b(python3?|node|ruby|php)\b.{0,512}(write|open\s*\(|writeFile|os\.(remove|unlink|rename|replace|rmdir)|shutil\.(rmtree|copy|copy2|copyfile|move|copymode|copystat|unpack_archive)|\.(unlink|rename|replace|extract|extractall)\s*\(|rmSync|unlinkSync|renameSync|copyFile|cpSync|FileUtils\.(mv|cp|rm)|File\.(delete|write|rename))"#,
            // 脚本解压覆盖：zipfile/tarfile extractall、unpack_archive
            #"\b(extractall|unpack_archive)\b"#,
            // .extract 别名：e = z.extract; e(...) / getattr(z, 'extract')(...)
            #"\.extract(all)?(?![\w.])"#,
            #"getattr\s*\([^)]*['"]?extract"#,
            #"\bchmod\b"#,
            #"\bchown\b"#,
            // sed w/e 紧贴路径：w/路径、e/路径
            #"\bsed\b[^;|&]{0,256}(?:^|\s)(?:[0-9]+(?:,[0-9]+)?|\$)?[we]/\S"#,
            // 只读动词的写形态：sort -o、yq/jq -i、tree -o
            #"\b(sort|tree)\b[^;|&]{0,256}(\s-[a-zA-Z]*o\b|\s-o\S|--output)"#,
            #"\b(yq|jq)\b[^;|&]{0,256}(\s-[a-zA-Z]*i\b|\s-i\S|--in-?place)"#,
        ]
    /// 写语义正则只编译一次：每段重编二十来条是纯浪费。
    private static let mutatingRegexes: [NSRegularExpression] =
        mutatingPatterns.compactMap {
            try? NSRegularExpression(pattern: $0, options: [.caseInsensitive])
        }

    private static func hasMutatingSemantics(_ command: String) -> Bool {
        let range = NSRange(command.startIndex..<command.endIndex, in: command)
        for re in mutatingRegexes {
            if re.firstMatch(in: command, options: [], range: range) != nil {
                return true
            }
        }
        return hasGlobCommandVerb(command)
    }

    private static func dangerHit(in command: String) -> String? {
        if let hit = togetherDataMutationHit(in: command) { return hit }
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
