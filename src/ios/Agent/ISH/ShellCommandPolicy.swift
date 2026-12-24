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

    /// evaluate 级聚合工作预算：花括号解析/DP/展开/别名候选判定
    /// 共用一份，任一处耗尽就标 exceeded，上层 fail closed 先问，
    /// 不让成千上万个 token 各自重置预算把判定拖成平方级。
    private final class PolicyWorkBudget {
        private var remaining = 2_000_000
        private(set) var exceeded = false
        @discardableResult
        func charge(_ amount: Int) -> Bool {
            if exceeded { return false }
            if amount > remaining {
                exceeded = true
                return false
            }
            remaining -= amount
            return true
        }
    }

    // MARK: - 判定入口

    static func evaluate(_ command: String) -> ShellPolicyDecision {
        let normalized = normalize(command)
        guard !normalized.isEmpty else { return .allow }
        // 总长封顶：超大输入不让各层正则无界扫，带写语义与否都先问（fail closed）。
        if normalized.count > 262144 {
            return .ask(reason: "命令过长，先确认再跑")
        }
        // 段数/不同 token 数预算：成千上万段或不同通配逐段逐 token
        // 跑正则判定是平方级浪费，超预算 fail closed 先问，不硬扫。
        // 重复 token（cat *.txt 两万次）不同数只有几个，不误伤。
        var separatorCount = 0
        for ch in normalized where ch == ";" || ch == "|" || ch == "&" {
            separatorCount += 1
            if separatorCount > 1024 {
                return .ask(reason: "命令段数过多，先确认再跑")
            }
        }
        var distinctTokens = Set<String>()
        for token in normalized.split(separator: " ") {
            distinctTokens.insert(String(token))
            if distinctTokens.count > 8192 {
                return .ask(reason: "命令参数过多，先确认再跑")
            }
        }

        // 1. 不许：读密钥
        let budget = PolicyWorkBudget()
        let secretScan = secretReadHit(in: normalized, budget: budget)
        if let hit = secretScan.hit {
            return .deny(reason: "读取密钥类文件被拦下（\(hit)）。密钥、证书、.env 里的值不许进对话，也不许进日志。要核对某个变量在不在，用 [ -n \"$VAR\" ] 判断，不要打印值。")
        }
        // 2. 不许：fork 炸弹 / 清盘根目录
        if let hit = hardDenyHit(in: normalized) ?? rootWipeHit(in: normalized) {
            return .deny(reason: "这条命令被硬拦下（\(hit)），它会搞崩整个容器或清掉根文件系统，没有商量的余地。")
        }
        // 赋值次数/别名判定工作量超预算：证明不了就先问，不硬扫
        if secretScan.aliasOverBudget {
            return .ask(reason: "命令赋值过多，先确认再跑")
        }
        // 3. 先问：危险但用户可能真的想做
        if let hit = dangerHit(in: normalized, original: command) {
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
        regexCacheLock.lock()
        let cached = globSecretCache[base]
        regexCacheLock.unlock()
        if let cached = cached { return cached }
        let result = globMatchesSecretNameUncached(base)
        regexCacheLock.lock()
        if globSecretCache.count < 1024 { globSecretCache[base] = result }
        regexCacheLock.unlock()
        return result
    }

    private static func globMatchesSecretNameUncached(_ base: String) -> Bool {
        // 最短匹配长度都超过最长密钥名就必然对不上，线性判掉，
        // 不拿上万字的模式逐个名字进 DP（echo {a,b}[xxxx… 靠这步）。
        let maxNameLength = secretFileNames.map(\.count).max() ?? 0
        if globMinLength(Array(base), cap: maxNameLength) > maxNameLength {
            return false
        }
        // DP 通配匹配，不逐个不同 basename 编译正则
        // （cat *a1..*a20000 这类不同通配成串时编译本身就是瓶颈）。
        for name in secretFileNames where globPatternMatches(base, name) {
            return true
        }
        return false
    }

    /// 整条命令里，哪些变量被赋过「密钥名」。
    ///
    /// `f=.env; cat $f` 这种：前一段只是给变量赋值，单看没有危害，
    /// 但后面 `$f` 展开出来就是密钥路径。先把这些变量名收齐，
    /// 判段时遇到 `$f` 就当出现密钥名。
    static func secretAliasNames(in command: String) -> Set<String> {
        secretAliasScan(in: command, budget: PolicyWorkBudget()).names
    }

    /// 别名扫描带预算：赋值次数或判定工作量超限就停扫并标
    /// overBudget，上层 fail closed 先问，不让成串赋值平方级扫
    /// （`A+=x` 重复五万次：每轮拿上万字的值跑十八条密钥正则）。
    private static func secretAliasScan(in command: String,
                                        budget: PolicyWorkBudget)
        -> (names: Set<String>, overBudget: Bool) {
        var names = Set<String>()
        guard let re = cachedRegex(
             #"(?:^|[;&|(\s])(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)(\+?)=([^\s;&|)]+)"#) else { return (names, false) }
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
        // 每变量「值里可能提到密钥」的累积标记：追加时只看新片段
        // 和跨界窗口（旧值尾巴+新片段），不每轮整串重扫。
        // 旧值已带通配/花括号/密钥子串时标记常亮，跨界拼名不漏。
        var mayMention: [String: Bool] = [:]
        var checkedVerdicts: [String: Bool] = [:]
        var assignmentCount = 0
        var scanWork = 0
        var overBudget = false
        for m in re.matches(in: plain, options: [], range: range) {
            assignmentCount += 1
            if assignmentCount > 8192 {
                overBudget = true
                break
            }
            guard let nameRange = Range(m.range(at: 1), in: plain),
                  let opRange = Range(m.range(at: 2), in: plain),
                  let valueRange = Range(m.range(at: 3), in: plain) else { continue }
            let name = String(plain[nameRange])
            let isAppend = !plain[opRange].isEmpty
            let rawValue = String(plain[valueRange])
            let fragment = resolveVariables(in: stripBenignTemplates(rawValue), values: values)
            scanWork += fragment.count
                + (isAppend ? (values[name]?.count ?? 0) : 0)
            if scanWork > 4194304 {
                overBudget = true
                break
            }
            // `+=` 是追加：`f=.e; f+=nv` 拼出 `.env`。
            // 只认 `=` 的话，第二条会被当成把 f 重新赋成 `nv`，
            // 于是两条单看都不像密钥名，拼起来的那个真名就漏了。
            let oldValue = values[name] ?? ""
            var resolved: String
            if isAppend {
                // 已到封顶长度再追加，截断后的值不变，不重复拼大串
                resolved = oldValue.count >= 16384
                    ? oldValue : oldValue + fragment
            } else {
                resolved = fragment
            }
            if resolved.count > 16384 { resolved = String(resolved.prefix(16384)) }
            let unchanged = values[name] == resolved
            values[name] = resolved
            if isAppend {
                let window = String(oldValue.suffix(40)) + fragment
                mayMention[name] = (mayMention[name] ?? false)
                    || candidateMayMentionSecret(window)
            } else {
                mayMention[name] = candidateMayMentionSecret(fragment)
            }
            // 已登记为密钥别名的不再重判（登记不撤销，语义不变）；
            // 值没变/不可能提到密钥的值跳过正则。判过的值按值缓存
            // 结论，但缓存命中仍要给当前变量登记——a=.env; b=.env
            // 时 b 不能因为 a 判过就漏登记。
            if names.contains(name) || unchanged
                || !(mayMention[name] ?? false) {
                continue
            }
            if let verdict = checkedVerdicts[resolved] {
                if verdict { names.insert(name) }
                continue
            }
            scanWork += resolved.count
            if scanWork > 4194304 {
                overBudget = true
                break
            }
            // 展开候选的工作量先估后做：支数估算 × 值长计入聚合
            // 预算，超了先问，不把上百支长候选造出来再逐支跑正则。
            let braceGroups = resolved.reduce(0) { $0 + ($1 == "{" ? 1 : 0) }
            let expansionFactor = 1 << min(braceGroups, 7)
            if !budget.charge(resolved.count * expansionFactor + 64) {
                overBudget = true
                break
            }
            let expansion = expandedCandidatesChecked(resolved,
                                                      budget: budget)
            var verdict = firstMatch(secretNamePatterns, in: resolved) != nil
                || globMatchesSecretName(resolved)
            if !verdict {
                for candidate in expansion.candidates
                where candidate != resolved
                    && candidateMayMentionSecret(candidate) {
                    if !budget.charge(candidate.count * 8 + 64) {
                        overBudget = true
                        break
                    }
                    if globMatchesSecretName(candidate)
                        || firstMatch(secretNamePatterns,
                                      in: candidate) != nil {
                        verdict = true
                        break
                    }
                }
            }
            if expansion.unprovable { overBudget = true }
            if checkedVerdicts.count < 8192 {
                checkedVerdicts[resolved] = verdict
            }
            if verdict { names.insert(name) }
            if overBudget { break }
        }
        // for 循环绑定同样是别名：for f in .env; do cat $f; done
        // 里 $f 就是密钥路径，循环头本身不读、循环体照常判。
        if let re = cachedRegex(
            #"(?:^|[;&|(\s])for\s+([A-Za-z_][A-Za-z0-9_]*)\s+in\s+([^;]+)"#) {
            let range = NSRange(plain.startIndex..<plain.endIndex, in: plain)
            for m in re.matches(in: plain, options: [], range: range) {
                guard let nameRange = Range(m.range(at: 1), in: plain),
                      let wordsRange = Range(m.range(at: 2), in: plain)
                else { continue }
                let words = String(plain[wordsRange])
                // 重复词只判一次（for f in *.txt 重复两万次），
                // 不带密钥子串/通配的词直接跳过正则。
                var seenWords = Set<String>()
                var hit = false
                for token in words.split(whereSeparator: {
                    " \t|&()<>".contains($0)
                }) {
                    let t = stripBenignTemplates(String(token))
                    if seenWords.contains(t) { continue }
                    seenWords.insert(t)
                    if !candidateMayMentionSecret(t) { continue }
                    let braceGroups = t.reduce(0) {
                        $0 + ($1 == "{" ? 1 : 0)
                    }
                    if !budget.charge(t.count * (1 << min(braceGroups, 7))
                                      + 64) {
                        overBudget = true
                        break
                    }
                    let expansion = expandedCandidatesChecked(t,
                                                              budget: budget)
                    if expansion.unprovable { overBudget = true }
                    if firstMatch(secretNamePatterns, in: t) != nil
                        || globMatchesSecretName(t) {
                        hit = true
                        break
                    }
                    for candidate in expansion.candidates
                    where candidate != t
                        && candidateMayMentionSecret(candidate) {
                        if !budget.charge(candidate.count * 8 + 64) {
                            overBudget = true
                            break
                        }
                        if globMatchesSecretName(candidate)
                            || firstMatch(secretNamePatterns,
                                          in: candidate) != nil {
                            hit = true
                            break
                        }
                    }
                    if hit || overBudget { break }
                }
                if hit { names.insert(String(plain[nameRange])) }
            }
        }
        return (names, overBudget)
    }

    /// 把 `$name` / `${name} / ${name}x` 按已知值展开。
    /// 未知变量保留原样（不猜），展开后最多再走两轮，防止自引用打成死循环。
    static func resolveVariables(in text: String, values: [String: String]) -> String {
        var current = text
        for _ in 0..<3 {
            guard let re = cachedRegex(#"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?"#) else { return current }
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
        guard let re = cachedRegex(benignTemplatePattern, options: [.caseInsensitive]) else { return text }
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

    private static func secretReference(in segment: String,
                                aliases: Set<String>,
                                budget: PolicyWorkBudget)
        -> (hit: String?, unprovable: Bool) {
        // 先还原反斜杠转义：`cat \.env` 读的就是 `.env`。
        // 必须放在所有匹配之前，否则一个 `\` 就能让所有名字规则失效。
        let unescaped = unescapeBackslashes(segment)
        // 样板文件先剥掉：`.env.example` 不是密钥。
        let text = stripBenignTemplates(unescaped)
        if let hit = firstMatch(secretNamePatterns, in: text) {
            return (hit, false)
        }
        var unprovable = false
        // 命令拼接先整段还原：`cat $(echo .e)nv` 里的替换横跨 token 边界，
        // 先切 token 就永远拼不回来。还原后再切。
        // 同一 token 重复出现只判一次（cat *.txt 两万次），
        // 不带密钥子串也不带通配的候选直接跳过正则。
        var tokenMemo: [String: (hit: String?, unprovable: Bool)] = [:]
        for restored in substituteLiteralCommandSubstitutions(text) {
            for token in restored.split(whereSeparator: { " \t;|&()<>".contains($0) }) {
                let t = String(token)
                if let memo = tokenMemo[t] {
                    if let hit = memo.hit { return (hit, unprovable) }
                    if memo.unprovable { unprovable = true }
                    continue
                }
                var hit: String? = nil
                let expansion = expandedCandidatesChecked(t, budget: budget)
                var tokenUnprovable = expansion.unprovable
                for candidate in expansion.candidates {
                    if !candidateMayMentionSecret(candidate) { continue }
                    // 候选判定（通配 DP + 十八条正则）计入聚合预算，
                    // 耗尽后不再逐 token 硬扫，标证明不了先问。
                    if !budget.charge(candidate.count * 8 + 64) {
                        tokenUnprovable = true
                        break
                    }
                    if globMatchesSecretName(candidate) { hit = candidate; break }
                    if firstMatch(secretNamePatterns, in: candidate) != nil {
                        hit = candidate; break
                    }
                }
                if tokenMemo.count < 8192 {
                    tokenMemo[t] = (hit, tokenUnprovable)
                }
                if tokenUnprovable { unprovable = true }
                if let hit = hit { return (hit, unprovable) }
            }
        }
        // 变量间接
        if !aliases.isEmpty {
            guard let re = cachedRegex(#"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?"#) else {
                return (nil, unprovable)
            }
            let range = NSRange(segment.startIndex..<segment.endIndex, in: segment)
            for m in re.matches(in: segment, options: [], range: range) {
                guard let r = Range(m.range(at: 1), in: segment) else { continue }
                let name = String(segment[r])
                if aliases.contains(name) { return ("$" + name, unprovable) }
            }
        }
        return (nil, unprovable)
    }


    /// 候选 token 有没有可能提到密钥：带通配、或含密钥名字串才值得跑正则。
    private static func candidateMayMentionSecret(_ candidate: String) -> Bool {
        if candidate.contains("*") || candidate.contains("?")
            || candidate.contains("[") || candidate.contains("{") {
            return true
        }
        let lower = candidate.lowercased()
        return [".env", ".pem", ".key", ".p12", ".pfx", "keystore", "id_",
                "netrc", "credential", "secret", "shadow", "mobileprovision",
                "hosts.y", "config.json", "npmrc", "kube",
                "git-credentials"].contains(where: { lower.contains($0) })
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
        guard let re = cachedRegex(optionAware) else { return false }
        let range = NSRange(segment.startIndex..<segment.endIndex, in: segment)
        guard let m = re.firstMatch(in: segment, options: [], range: range),
              let srcRange = Range(m.range(at: 2), in: segment),
              let dstRange = Range(m.range(at: 3), in: segment) else { return false }
        let source = String(segment[srcRange])
        let dest = String(segment[dstRange])
        guard let benign = cachedRegex(benignTemplatePattern, options: [.caseInsensitive]) else { return false }
        let sourceRange = NSRange(source.startIndex..<source.endIndex, in: source)
        guard benign.firstMatch(in: source, options: [], range: sourceRange) != nil else { return false }
        return firstMatch(secretNamePatterns, in: dest) != nil || globMatchesSecretName(dest)
    }

    /// 这段的输出目标里，有没有一个就是密钥文件（`> .env`、`>> .env`、`tee .env`）。
    private static func writesIntoTargetFile(_ segment: String) -> Bool {
        // `> x` / `>> x` 的目标
        if let re = cachedRegex(#">>?\s*([^\s;|&<>]+)"#) {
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
        guard let re = cachedRegex(metadataCommandPattern) else { return false }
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
        var trimmed = segment.trimmingCharacters(in: .whitespaces)
        // 循环/条件体里的清理：do rm $f、then rm x 仍是纯清理。
        var strippedKeyword = true
        while strippedKeyword {
            strippedKeyword = false
            for keyword in ["do ", "then ", "else ", "{ "] {
                if trimmed.hasPrefix(keyword) {
                    trimmed = String(trimmed.dropFirst(keyword.count))
                        .trimmingCharacters(in: .whitespaces)
                    strippedKeyword = true
                }
            }
        }
        guard cleanupPrefixes.contains(where: { trimmed.hasPrefix($0) }) else { return false }
        // 清理命令里带命令替换或管道读，就不算纯清理了。
        if trimmed.contains("$(") || trimmed.contains("`") { return false }
        if trimmed.contains("|") { return false }
        return true
    }

    /// 取出一段里所有输入重定向的来源：`< x`、`<.env`、`0< file`。
    /// 跳过 `<(…)` 进程替换（那是另一个检查管的事）和 `2<&1` 这种 fd 复制。
    private static func redirectSources(_ segment: String) -> [String] {
        guard let re = cachedRegex(#"(^|[^0-9&])<\s*([^\s<>&|;(]+)"#) else { return [] }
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
    // MARK: - 花括号展开（精确判定，不靠片段猜）

    /// 花括号组语言的节点：字面段、通配单元、逗号组、范围组。
    /// `${...}` 参数展开、`$(...)` 命令替换、反引号是整段不透明字面，
    /// 里面的逗号和 `*` 不算展开组/通配（`echo ${B#*a,a,...}` 放行靠这条）。
    private struct BraceRangeSpec {
        var numeric: Bool
        var start: Int
        var end: Int
        var step: Int
        var width: Int
        var overflow: Bool
    }

    private indirect enum BraceElement {
        case literal(bytes: [UInt8], text: String)
        case star
        case question
        case globClass(negated: Bool, singles: Set<UInt8>,
                       ranges: [(UInt8, UInt8)], raw: String)
        case group([[BraceNode]])
        case range(BraceRangeSpec)
    }

    private struct BraceNode {
        let id: Int
        let element: BraceElement
    }

    private final class BraceParser {
        let bytes: [UInt8]
        let budget: PolicyWorkBudget
        var matchingBrace: [Int: Int] = [:]
        var opaqueEnd: [Int: Int] = [:]
        /// 每个逗号组的各支范围（深嵌 DP 用，单趟扫描顺手记下，
        /// 不为每层重扫整组）。
        var alternativesByOpen: [Int: [Range<Int>]] = [:]
        var nextID = 0
        var depthExceeded = false
        /// 像范围组（含 ..）却按 bash 语法解析不了的花括号组：
        /// 不许当字面放行，证明不了就先问。
        var unrecognizedRange = false

        init(_ token: String, budget: PolicyWorkBudget) {
            bytes = Array(token.utf8)
            self.budget = budget
            scan()
        }

        /// 单趟扫：配对花括号、标出不透明段（${}/$()/反引号），
        /// 不为每个 `{` 重扫到尾，成串花括号不平方级。
        private func scan() {
            var stack: [(open: Int, commas: [Int])] = []
            var i = 0
            while i < bytes.count {
                let b = bytes[i]
                if b == 36, i + 1 < bytes.count,
                   bytes[i + 1] == 123 || bytes[i + 1] == 40 {
                    let open = bytes[i + 1]
                    let close: UInt8 = open == 123 ? 125 : 41
                    var depth = 0
                    var j = i + 1
                    while j < bytes.count {
                        if bytes[j] == open { depth += 1 }
                        if bytes[j] == close {
                            depth -= 1
                            if depth == 0 { j += 1; break }
                        }
                        j += 1
                    }
                    opaqueEnd[i] = j
                    i = j
                    continue
                }
                if b == 96 {
                    var j = i + 1
                    while j < bytes.count, bytes[j] != 96 { j += 1 }
                    opaqueEnd[i] = min(j + 1, bytes.count)
                    i = opaqueEnd[i]!
                    continue
                }
                if b == 123 {
                    stack.append((open: i, commas: []))
                    // 花括号嵌套本身超过深度帽就标深嵌：外层没有
                    // 逗号的 {{{a,b}}} 也一样，不许当普通字面放行。
                    if stack.count > 32 { depthExceeded = true }
                }
                if b == 44, !stack.isEmpty {
                    stack[stack.count - 1].commas.append(i)
                }
                if b == 125, let frame = stack.popLast() {
                    matchingBrace[frame.open] = i
                    if !frame.commas.isEmpty {
                        var alternatives: [Range<Int>] = []
                        var start = frame.open + 1
                        for comma in frame.commas {
                            alternatives.append(start..<comma)
                            start = comma + 1
                        }
                        alternatives.append(start..<i)
                        alternativesByOpen[frame.open] = alternatives
                    }
                }
                i += 1
            }
        }

        private func makeNode(_ element: BraceElement) -> BraceNode {
            defer { nextID += 1 }
            return BraceNode(id: nextID, element: element)
        }

        func parseSequence(_ range: Range<Int>,
                                    depth: Int) -> [BraceNode] {
            var nodes: [BraceNode] = []
            var literal: [UInt8] = []
            func flush() {
                if !literal.isEmpty {
                    nodes.append(makeNode(.literal(
                        bytes: literal,
                        text: String(decoding: literal, as: UTF8.self))))
                    literal = []
                }
            }
            var i = range.lowerBound
            while i < range.upperBound {
                if budget.exceeded { break }
                if let end = opaqueEnd[i], end <= range.upperBound {
                    literal.append(contentsOf: bytes[i..<end])
                    i = end
                    continue
                }
                let b = bytes[i]
                if b == 123, let close = matchingBrace[i],
                   close < range.upperBound {
                    if depth >= 32 {
                        depthExceeded = true
                    } else if let node = parseGroup(open: i, close: close,
                                                     depth: depth) {
                        flush()
                        nodes.append(node)
                        i = close + 1
                        continue
                    }
                }
                if b == 42 {
                    flush(); nodes.append(makeNode(.star)); i += 1; continue
                }
                if b == 63 {
                    flush(); nodes.append(makeNode(.question)); i += 1; continue
                }
                if b == 91, let parsed = parseGlobClass(at: i,
                                                        limit: range.upperBound) {
                    flush()
                    nodes.append(makeNode(parsed.element))
                    i = parsed.end
                    continue
                }
                literal.append(b)
                i += 1
            }
            flush()
            return nodes
        }

        private func parseGroup(open: Int, close: Int,
                                         depth: Int) -> BraceNode? {
            // 顶层逗号切分（跳过嵌套组和不透明段）
            var parts: [Range<Int>] = []
            var partStart = open + 1
            var j = open + 1
            while j < close {
                if let end = opaqueEnd[j] { j = end; continue }
                if bytes[j] == 123, let nested = matchingBrace[j] {
                    j = nested + 1
                    continue
                }
                if bytes[j] == 44 {
                    parts.append(partStart..<j)
                    partStart = j + 1
                }
                j += 1
            }
            if !parts.isEmpty {
                parts.append(partStart..<close)
                let alternatives = parts.map {
                    parseSequence($0, depth: depth + 1)
                }
                return makeNode(.group(alternatives))
            }
            if let spec = parseRange(open + 1..<close) {
                return makeNode(.range(spec))
            }
            // 含 .. 却不是合法范围组：bash 可能展开也可能字面，
            // 证明不了就标出来走先问，不当字面放行。无逗号无 ..
            // 的 {abc} 是确定的字面，照常放行。
            var j2 = open + 1
            while j2 + 1 < close {
                if bytes[j2] == 46, bytes[j2 + 1] == 46 {
                    unrecognizedRange = true
                    break
                }
                j2 += 1
            }
            return nil
        }

        func parseRange(_ range: Range<Int>) -> BraceRangeSpec? {
            // 范围内容扫描计入聚合预算：深嵌的假范围组不许逐层
            // 重扫整段成平方级。
            if !budget.charge(range.count) { return nil }
            // 按 ".." 切分
            var parts: [Range<Int>] = []
            var start = range.lowerBound
            var i = range.lowerBound
            while i + 1 < range.upperBound {
                if bytes[i] == 46, bytes[i + 1] == 46 {
                    parts.append(start..<i)
                    i += 2
                    start = i
                } else {
                    i += 1
                }
            }
            parts.append(start..<range.upperBound)
            guard parts.count == 2 || parts.count == 3 else { return nil }
            var step = 1
            if parts.count == 3 {
                // bash 步进可以是 0、负数、带 + 号：方向由端点定，
                // 步进只取绝对值，0 按 1 算。超大步进钳到上限，
                // 不因溢出就当解析不了放行。
                var idx = parts[2].lowerBound
                if idx < parts[2].upperBound,
                   bytes[idx] == 43 || bytes[idx] == 45 {
                    idx += 1
                }
                guard idx < parts[2].upperBound,
                      bytes[idx..<parts[2].upperBound].allSatisfy({
                          $0 >= 48 && $0 <= 57
                      }) else { return nil }
                var magnitude = 0
                for byte in bytes[idx..<parts[2].upperBound] {
                    let digit = Int(byte - 48)
                    if magnitude > (Int.max - digit) / 10 {
                        magnitude = Int.max
                        break
                    }
                    magnitude = magnitude * 10 + digit
                }
                step = max(magnitude, 1)
            }
            func intPart(_ r: Range<Int>) -> (value: Int, width: Int,
                                               overflow: Bool)? {
                var idx = r.lowerBound
                var negative = false
                if idx < r.upperBound, bytes[idx] == 45 {
                    negative = true; idx += 1
                } else if idx < r.upperBound, bytes[idx] == 43 {
                    idx += 1
                }
                guard idx < r.upperBound else { return nil }
                let digits = bytes[idx..<r.upperBound]
                guard digits.allSatisfy({ $0 >= 48 && $0 <= 57 })
                else { return nil }
                let text = String(decoding: bytes[r], as: UTF8.self)
                let width = (digits.count > 1 && digits.first == 48)
                    ? digits.count : 0
                if let v = Int(text) {
                    return (v, width, false)
                }
                _ = negative
                return (0, width, true)
            }
            if let a = intPart(parts[0]), let b = intPart(parts[1]) {
                return BraceRangeSpec(numeric: true, start: a.value,
                                      end: b.value, step: step,
                                      width: max(a.width, b.width),
                                      overflow: a.overflow || b.overflow)
            }
            // 字符范围 {a..z} / {e..e}，标点端点也按字符范围
            // 过近似认（宁可多拦，不当字面放行）。
            guard parts[0].count == 1, parts[1].count == 1 else { return nil }
            let a = bytes[parts[0].lowerBound]
            let b = bytes[parts[1].lowerBound]
            func isRangeChar(_ x: UInt8) -> Bool {
                x >= 33 && x <= 126 && x != 46 && x != 123 && x != 125
            }
            guard isRangeChar(a), isRangeChar(b) else { return nil }
            return BraceRangeSpec(numeric: false, start: Int(a),
                                  end: Int(b), step: step, width: 0,
                                  overflow: false)
        }

        func parseGlobClass(at start: Int, limit: Int)
            -> (element: BraceElement, end: Int)? {
            var j = start + 1
            var negated = false
            if j < limit, bytes[j] == 33 || bytes[j] == 94 {
                negated = true; j += 1
            }
            var singles = Set<UInt8>()
            var ranges: [(UInt8, UInt8)] = []
            var first = true
            while j < limit, j - start <= 512 {
                if bytes[j] == 93, !first {
                    budget.charge(j - start + 1)
                    let raw = String(decoding: bytes[start...j],
                                     as: UTF8.self)
                    return (.globClass(negated: negated, singles: singles,
                                       ranges: ranges, raw: raw), j + 1)
                }
                // POSIX 类 [:lower:] 等：按字母数字宽松认（宁可多拦）
                if bytes[j] == 91, j + 1 < limit, bytes[j + 1] == 58 {
                    var k = j + 2
                    while k + 1 < limit, k - j <= 16,
                          !(bytes[k] == 58 && bytes[k + 1] == 93) {
                        k += 1
                    }
                    if k + 1 < limit, bytes[k] == 58, bytes[k + 1] == 93 {
                        ranges.append((48, 57))
                        ranges.append((65, 90))
                        ranges.append((97, 122))
                        first = false
                        j = k + 2
                        continue
                    }
                }
                if j + 2 < limit, bytes[j + 1] == 45, bytes[j + 2] != 93 {
                    ranges.append((bytes[j], bytes[j + 2]))
                    first = false
                    j += 3
                    continue
                }
                singles.insert(bytes[j])
                first = false
                j += 1
            }
            // 未闭合的 [ 每次扫满 512 也计入聚合预算：成串 [
            // 不许每个都扫 512 却不计数。
            budget.charge(min(j, limit) - start)
            return nil
        }

        func containsGroup(_ nodes: [BraceNode]) -> Bool {
            for node in nodes {
                switch node.element {
                case .group, .range:
                    return true
                default:
                    continue
                }
            }
            return false
        }

        func rangeCount(_ spec: BraceRangeSpec, cap: Int) -> Int {
            if spec.overflow { return cap + 1 }
            let (diff, overflowed) =
                spec.end.subtractingReportingOverflow(spec.start)
            if overflowed || diff == Int.min { return cap + 1 }
            let count = abs(diff) / spec.step + 1
            return min(count, cap + 1)
        }

        func expansionCount(_ nodes: [BraceNode], cap: Int) -> Int {
            var total = 1
            for node in nodes {
                let factor: Int
                switch node.element {
                case .group(let alternatives):
                    var sum = 0
                    for alt in alternatives {
                        sum += expansionCount(alt, cap: cap)
                        if sum > cap { return cap + 1 }
                    }
                    factor = max(sum, 1)
                case .range(let spec):
                    factor = rangeCount(spec, cap: cap)
                default:
                    factor = 1
                }
                total *= factor
                if total > cap { return cap + 1 }
            }
            return total
        }

        func rangeMembers(_ spec: BraceRangeSpec) -> [String] {
            var out: [String] = []
            if spec.numeric {
                var v = spec.start
                while out.count <= 128 {
                    if spec.width > 0 {
                        let sign = v < 0 ? "-" : ""
                        var digits = String(abs(v))
                        while digits.count < spec.width {
                            digits = "0" + digits
                        }
                        out.append(sign + digits)
                    } else {
                        out.append(String(v))
                    }
                    if v == spec.end { break }
                    let delta = spec.start <= spec.end
                        ? spec.step : -spec.step
                    let (next, overflowed) =
                        v.addingReportingOverflow(delta)
                    if overflowed { break }
                    v = next
                    if spec.start <= spec.end, v > spec.end { break }
                    if spec.start > spec.end, v < spec.end { break }
                }
            } else {
                var v = spec.start
                while out.count <= 128 {
                    out.append(String(decoding: [UInt8(v)], as: UTF8.self))
                    if v == spec.end { break }
                    let delta = spec.start <= spec.end
                        ? spec.step : -spec.step
                    let (next, overflowed) =
                        v.addingReportingOverflow(delta)
                    if overflowed { break }
                    v = next
                    if spec.start <= spec.end, v > spec.end { break }
                    if spec.start > spec.end, v < spec.end { break }
                }
            }
            return out
        }

        func enumerate(_ nodes: [BraceNode]) -> [String] {
            var out = [""]
            for node in nodes {
                let pieces: [String]
                switch node.element {
                case .literal(_, let text):
                    pieces = [text]
                case .star:
                    pieces = ["*"]
                case .question:
                    pieces = ["?"]
                case .globClass(_, _, _, let raw):
                    pieces = [raw]
                case .group(let alternatives):
                    pieces = alternatives.flatMap { enumerate($0) }
                case .range(let spec):
                    pieces = rangeMembers(spec)
                }
                var next: [String] = []
                for prefix in out {
                    for piece in pieces {
                        next.append(prefix + piece)
                        if next.count > 128 { return next }
                    }
                }
                out = next
            }
            return out
        }
    }

    // MARK: - 花括号语言是否含密钥名（组级 DP 精确判定）

    private enum BraceTargetMode {
        case basename          // 前缀为空或以 / 结尾，名字后不能再有字
        case basenameDotSuffix // .env 本身或 .env.<后缀>
        case anyPrefix         // 任意前缀以该后缀结尾（*.pem 一类）
        case substring         // 任意位置出现（credentials.json 一类）
    }

    private struct BraceSecretTarget {
        let text: String
        let bytes: [UInt8]
        let mode: BraceTargetMode
        /// 名字后紧跟这些字符时，普通密钥正则已经命中（终结符），
        /// DP 语言必须和普通正则同一口径，不能更窄。
        let terminators: Set<UInt8>
    }

    private static func braceTerminators(for name: String) -> Set<UInt8> {
        let text: String
        if name == ".env" {
            text = " \t;|&>*?[])}`${."
        } else if name.hasPrefix("secret") {
            text = " \t;|&>*?[`$ {"
        } else {
            text = " \t;|&>`${"
        }
        return Set(text.utf8)
    }

    private static let braceSecretTargets: [BraceSecretTarget] = {
        var targets: [BraceSecretTarget] = []
        for name in secretFileNames {
            targets.append(BraceSecretTarget(
                text: name, bytes: Array(name.utf8),
                mode: name == ".env" ? .basenameDotSuffix : .basename,
                terminators: braceTerminators(for: name)))
        }
        for name in ["secret.yml", "secret.yaml", "secret.toml"] {
            targets.append(BraceSecretTarget(
                text: name, bytes: Array(name.utf8), mode: .basename,
                terminators: braceTerminators(for: name)))
        }
        for suffix in [".pem", ".key", ".p12", ".pfx", ".keystore"] {
            targets.append(BraceSecretTarget(
                text: suffix, bytes: Array(suffix.utf8), mode: .anyPrefix,
                terminators: braceTerminators(for: suffix)))
        }
        for sub in ["credentials.json", "mobileprovision",
                    ".aws/credentials", ".ssh/id_", "etc/shadow",
                    ".config/gh/hosts.yml", ".config/gh/hosts.yaml",
                    ".docker/config.json", ".kube/config",
                    ".git-credentials"] {
            targets.append(BraceSecretTarget(
                text: sub, bytes: Array(sub.utf8), mode: .substring,
                terminators: braceTerminators(for: sub)))
        }
        return targets
    }()

    private enum BraceDPState: Hashable {
        case prefixReady
        case prefixNotReady
        case target(Int)
        case complete
        case suffixAfterDot
        case suffixWord
    }

    /// 对单个密钥名做 DP：花括号 token 的展开语言里有没有一个串
    /// 能（作为文件名/通配）命中这个密钥名。状态是「在目标名的
    /// 哪个位置」，支数再多也只按状态合并，不枚举展开。
    private final class BraceDPChecker {
        let target: BraceSecretTarget
        let budget: PolicyWorkBudget
        var memo: [String: Set<BraceDPState>] = [:]
        var work = 0
        var overWork = false

        init(target: BraceSecretTarget, budget: PolicyWorkBudget) {
            self.target = target
            self.budget = budget
        }

        private func lower(_ b: UInt8) -> UInt8 {
            (b >= 65 && b <= 90) ? b + 32 : b
        }

        private func isWord(_ b: UInt8) -> Bool {
            (b >= 48 && b <= 57) || (b >= 65 && b <= 90)
                || (b >= 97 && b <= 122) || b == 95 || b == 45 || b >= 128
        }

        /// 三种结局分开：证明含密钥 / 证明干净 / 证明不了。
        /// 超预算是证明不了（先问），不许冒充证明含密钥（拦）。
        func acceptsChecked(_ nodes: [BraceNode])
            -> (proven: Bool, unprovable: Bool) {
            let end = consumeSeq(nodes, .prefixReady)
            let proven = end.contains(.complete)
                || end.contains(.suffixAfterDot)
                || end.contains(.suffixWord)
            if proven { return (true, false) }
            return (false, overWork || budget.exceeded)
        }

        private func isAccepting(_ state: BraceDPState) -> Bool {
            state == .complete || state == .suffixAfterDot
                || state == .suffixWord
        }

        private func consumeSeq(_ nodes: [BraceNode],
                                _ state: BraceDPState) -> Set<BraceDPState> {
            var states: Set<BraceDPState> = [state]
            for node in nodes {
                var next: Set<BraceDPState> = []
                for s in states {
                    next.formUnion(consumeNode(node, s))
                }
                states = next
                if states.isEmpty || overWork { break }
            }
            return states
        }

        private func consumeNode(_ node: BraceNode,
                                 _ state: BraceDPState) -> Set<BraceDPState> {
            work += 1
            if work > 400000 || !budget.charge(64) {
                overWork = true
                return []
            }
            let key = "\(node.id)|\(state)"
            if let cached = memo[key] { return cached }
            let result: Set<BraceDPState>
            switch node.element {
            case .literal(let bytes, let text):
                result = consumeLiteral(bytes: bytes, text: text,
                                        state: state)
            case .star:
                result = consumeStar(state)
            case .question:
                result = consumeSingle(state: state,
                                       canMatch: { _ in true },
                                       canSlash: true, canNonSlash: true,
                                       canDot: true, canWord: true,
                                       canTerminator: true)
            case .globClass(let negated, let singles, let ranges, _):
                result = globClassTransition(negated: negated,
                                             singles: singles,
                                             ranges: ranges)[state] ?? []
            case .group(let alternatives):
                var union: Set<BraceDPState> = []
                for alt in alternatives {
                    union.formUnion(consumeSeq(alt, state))
                    if overWork { break }
                }
                result = union
            case .range(let spec):
                result = consumeRange(spec, state)
            }
            memo[key] = result
            return result
        }

        typealias Transition = [BraceDPState: Set<BraceDPState>]

        private var stateUniverse: [BraceDPState] {
            var states: [BraceDPState] = [.prefixReady, .prefixNotReady,
                                          .complete, .suffixAfterDot,
                                          .suffixWord]
            for k in 0..<target.bytes.count { states.append(.target(k)) }
            return states
        }

        private func transition(
            _ element: (BraceDPState) -> Set<BraceDPState>) -> Transition {
            var out: Transition = [:]
            for state in stateUniverse { out[state] = element(state) }
            return out
        }

        /// 方括号类对每个状态的转移。大小写不敏感：[E] 能对上
        /// 密钥名里的 e（普通正则和 APFS 都是大小写不敏感），
        /// [!E] 能生成 e 本身，两种都算能对上。
        private func globClassTransition(negated: Bool,
                                         singles: Set<UInt8>,
                                         ranges: [(UInt8, UInt8)])
            -> Transition {
            func rawMatch(_ b: UInt8) -> Bool {
                let inside = singles.contains(b)
                    || ranges.contains { b >= $0.0 && b <= $0.1 }
                return negated ? !inside : inside
            }
            func canMatch(_ b: UInt8) -> Bool {
                if rawMatch(b) { return true }
                if b >= 65 && b <= 90 { return rawMatch(b + 32) }
                if b >= 97 && b <= 122 { return rawMatch(b - 32) }
                return false
            }
            return transition { state in
                consumeSingle(
                    state: state, canMatch: canMatch,
                    canSlash: canMatch(47),
                    canNonSlash: negated || singles.contains { $0 != 47 }
                        || ranges.contains { $0.1 > 47 || $0.0 < 47 },
                    canDot: canMatch(46),
                    canWord: negated
                        || singles.contains { isWord($0) }
                        || ranges.contains {
                            ($0.0 <= 57 && $0.1 >= 48)
                                || ($0.0 <= 90 && $0.1 >= 65)
                                || ($0.0 <= 122 && $0.1 >= 97)
                        },
                    canTerminator: target.terminators.contains {
                        canMatch($0)
                    })
            }
        }

        /// 目标名之后紧跟的后缀按模式分类：空/点后缀/任意。
        private func suffixState(_ suffix: ArraySlice<UInt8>)
            -> BraceDPState? {
            if suffix.isEmpty { return .complete }
            if target.mode == .substring { return .complete }
            // 名字后第一个字符是终结符（含 .env 的点后缀起点，
            // .env.local.bak 里 .env 后跟点就已命中普通正则），
            // 后面再跟什么都不影响命中，落入吸收的已命中状态。
            if let first = suffix.first,
               target.terminators.contains(first) {
                return .suffixWord
            }
            return nil
        }

        private func boundaryOK(position: Int, literal: [UInt8],
                                state: BraceDPState) -> Bool {
            switch target.mode {
            case .anyPrefix, .substring:
                return true
            case .basename, .basenameDotSuffix:
                if position == 0 { return state == .prefixReady }
                return literal[position - 1] == 47
            }
        }

        private func consumeLiteral(bytes: [UInt8], text: String,
                                    state: BraceDPState) -> Set<BraceDPState> {
            let tb = target.bytes
            switch state {
            case .prefixReady, .prefixNotReady:
                var out: Set<BraceDPState> = []
                if bytes.isEmpty {
                    out.insert(state)
                } else {
                    out.insert(bytes.last == 47
                               ? .prefixReady : .prefixNotReady)
                }
                // 目标名整段出现在这段字面里
                if bytes.count >= tb.count {
                    for p in occurrences(of: tb, in: bytes, text: text)
                    where boundaryOK(position: p, literal: bytes,
                                     state: state) {
                        if let s = suffixState(bytes[(p + tb.count)...]) {
                            out.insert(s)
                        }
                    }
                }
                // 目标名前缀落在字面尾部，后面的节点接着拼
                let maxK = min(tb.count - 1, bytes.count)
                if maxK >= 1 {
                    for k in 1...maxK {
                        let p = bytes.count - k
                        guard boundaryOK(position: p, literal: bytes,
                                         state: state) else { continue }
                        var matches = true
                        for t in 0..<k
                        where lower(bytes[p + t]) != lower(tb[t]) {
                            matches = false
                            break
                        }
                        if matches { out.insert(.target(k)) }
                    }
                }
                return out
            case .target(let pos):
                let remaining = tb.count - pos
                if bytes.count <= remaining {
                    for t in bytes.indices
                    where lower(bytes[t]) != lower(tb[pos + t]) {
                        return []
                    }
                    return [bytes.count == remaining
                            ? .complete : .target(pos + bytes.count)]
                }
                for t in 0..<remaining
                where lower(bytes[t]) != lower(tb[pos + t]) {
                    return []
                }
                if let s = suffixState(bytes[remaining...]) { return [s] }
                return []
            case .complete:
                switch target.mode {
                case .substring:
                    return [.complete]
                case .basename, .anyPrefix:
                    return bytes.isEmpty ? [.complete] : []
                case .basenameDotSuffix:
                    if bytes.isEmpty { return [.complete] }
                    if let s = suffixState(bytes[...]) { return [s] }
                    return []
                }
            case .suffixAfterDot, .suffixWord:
                // 已命中普通正则，后续字符不撤销命中。
                return [.suffixWord]
            }
        }

        /// 目标名在字面段里的出现位置（大小写不敏感）。
        /// ASCII 走 NSString 的 C 搜索；非 ASCII 退回字节扫并计工作量。
        private func occurrences(of tb: [UInt8], in bytes: [UInt8],
                                 text: String) -> [Int] {
            budget.charge(bytes.count / 16 + 1)
            if bytes.allSatisfy({ $0 < 128 }) {
                let ns = text as NSString
                var positions: [Int] = []
                var searchRange = NSRange(location: 0, length: ns.length)
                while searchRange.location < ns.length {
                    let found = ns.range(of: target.text,
                                         options: .caseInsensitive,
                                         range: searchRange)
                    if found.location == NSNotFound { break }
                    positions.append(found.location)
                    searchRange = NSRange(
                        location: found.location + 1,
                        length: ns.length - found.location - 1)
                }
                return positions
            }
            work += bytes.count / 64 + 1
            if work > 400000 || budget.exceeded { overWork = true }
            var positions: [Int] = []
            guard bytes.count >= tb.count else { return positions }
            for p in 0...(bytes.count - tb.count)
            where lower(bytes[p]) == lower(tb[0]) {
                var matches = true
                for t in 1..<tb.count
                where lower(bytes[p + t]) != lower(tb[t]) {
                    matches = false
                    break
                }
                if matches { positions.append(p) }
            }
            return positions
        }

        private func consumeStar(_ state: BraceDPState) -> Set<BraceDPState> {
            let tb = target.bytes
            switch state {
            case .prefixReady:
                var out: Set<BraceDPState> = [.prefixReady, .prefixNotReady,
                                              .complete]
                for k in 0..<tb.count { out.insert(.target(k)) }
                if target.mode == .basenameDotSuffix {
                    out.insert(.suffixAfterDot)
                    out.insert(.suffixWord)
                }
                return out
            case .prefixNotReady:
                switch target.mode {
                case .basename, .basenameDotSuffix:
                    // * 不跨 /：只能生成普通字或以 / 收尾回到可起头状态
                    return [.prefixReady, .prefixNotReady]
                case .anyPrefix, .substring:
                    var out: Set<BraceDPState> = [.prefixReady,
                                                  .prefixNotReady, .complete]
                    for k in 0..<tb.count { out.insert(.target(k)) }
                    return out
                }
            case .target(let pos):
                var out: Set<BraceDPState> = [.complete]
                for k in pos..<tb.count { out.insert(.target(k)) }
                if target.mode == .basenameDotSuffix {
                    out.insert(.suffixAfterDot)
                    out.insert(.suffixWord)
                }
                return out
            case .complete:
                switch target.mode {
                case .basenameDotSuffix:
                    return [.complete, .suffixAfterDot, .suffixWord]
                case .basename, .anyPrefix, .substring:
                    return [.complete]
                }
            case .suffixAfterDot, .suffixWord:
                return [.suffixWord]
            }
        }

        private func consumeSingle(state: BraceDPState,
                                   canMatch: (UInt8) -> Bool,
                                   canSlash: Bool, canNonSlash: Bool,
                                   canDot: Bool,
                                   canWord: Bool,
                                   canTerminator: Bool) -> Set<BraceDPState> {
            let tb = target.bytes
            func afterFirst() -> BraceDPState {
                tb.count == 1 ? .complete : .target(1)
            }
            switch state {
            case .prefixReady:
                var out: Set<BraceDPState> = []
                if canSlash { out.insert(.prefixReady) }
                if canNonSlash { out.insert(.prefixNotReady) }
                if canMatch(tb[0]) { out.insert(afterFirst()) }
                return out
            case .prefixNotReady:
                var out: Set<BraceDPState> = []
                if canSlash { out.insert(.prefixReady) }
                if canNonSlash { out.insert(.prefixNotReady) }
                if target.mode == .anyPrefix || target.mode == .substring,
                   canMatch(tb[0]) {
                    out.insert(afterFirst())
                }
                return out
            case .target(let pos):
                guard canMatch(tb[pos]) else { return [] }
                return [pos + 1 == tb.count ? .complete : .target(pos + 1)]
            case .complete:
                if target.mode == .substring { return [.complete] }
                // 单字能生成终结符（.env 的点也算），就已命中。
                return canTerminator || canDot ? [.suffixWord] : []
            case .suffixAfterDot, .suffixWord:
                return [.suffixWord]
            }
        }

        private func rangeMember(_ spec: BraceRangeSpec,
                                 _ slice: ArraySlice<UInt8>) -> Bool {
            if !spec.numeric {
                guard slice.count == 1, let b = slice.first else {
                    return false
                }
                // 大小写不敏感：{E..E} 能拼出 .ENV，普通正则
                // 对 .ENV 一样拦，DP 不能按字节精确漏掉。
                var variants = [Int(b)]
                if b >= 65 && b <= 90 { variants.append(Int(b) + 32) }
                if b >= 97 && b <= 122 { variants.append(Int(b) - 32) }
                let lo = min(spec.start, spec.end)
                let hi = max(spec.start, spec.end)
                return variants.contains {
                    $0 >= lo && $0 <= hi
                        && abs($0 - spec.start) % spec.step == 0
                }
            }
            var idx = slice.startIndex
            if idx < slice.endIndex, slice[idx] == 45 { idx += 1 }
            let digits = slice[idx...]
            guard !digits.isEmpty,
                  digits.allSatisfy({ $0 >= 48 && $0 <= 57 })
            else { return false }
            if spec.overflow { return digits.count <= 19 }
            guard let v = Int(String(decoding: slice, as: UTF8.self))
            else { return false }
            let lo = min(spec.start, spec.end)
            let hi = max(spec.start, spec.end)
            guard v >= lo, v <= hi else { return false }
            let (diff, overflowed) =
                v.subtractingReportingOverflow(spec.start)
            // 差大到溢出时宁可多认（拦侧），不崩不漏
            if !overflowed, diff != Int.min,
               abs(diff) % spec.step != 0 { return false }
            if spec.width > 0 { return digits.count == spec.width }
            return digits.count == 1 || digits.first != 48
        }

        private func consumeRange(_ spec: BraceRangeSpec,
                                  _ state: BraceDPState) -> Set<BraceDPState> {
            let tb = target.bytes
            func matchFrom(_ pos: Int) -> Set<BraceDPState> {
                var out: Set<BraceDPState> = []
                guard pos < tb.count else { return out }
                for k in 1...(tb.count - pos)
                where rangeMember(spec, tb[pos..<(pos + k)]) {
                    out.insert(pos + k == tb.count
                               ? .complete : .target(pos + k))
                }
                return out
            }
            switch state {
            case .prefixReady:
                var out = matchFrom(0)
                out.insert(.prefixNotReady)
                return out
            case .prefixNotReady:
                var out: Set<BraceDPState> = [.prefixNotReady]
                if target.mode == .anyPrefix || target.mode == .substring {
                    out.formUnion(matchFrom(0))
                }
                return out
            case .target(let pos):
                return matchFrom(pos)
            case .complete:
                if target.mode == .substring { return [.complete] }
                // 范围能生成终结符字符时同样已命中。
                let terminatorHit = target.terminators.contains {
                    rangeMember(spec, [$0][...])
                }
                return terminatorHit ? [.suffixWord] : []
            case .suffixAfterDot, .suffixWord:
                return [.suffixWord]
            }
        }

        /// 深嵌花括号（超过节点解析深度帽）的 DP：直接在字节上
        /// 用显式栈算每段的转移关系，不递归、不枚举。嵌套再深
        /// 也能证明拼得出密钥名；预算耗尽则证明不了先问，
        /// 不当字面放行、也不冒充证明含密钥。
        func acceptsDeep(parser: BraceParser)
            -> (proven: Bool, unprovable: Bool) {
            let bytes = parser.bytes
            var sawUnrecognized = false
            func identity() -> Transition {
                var out: Transition = [:]
                for state in stateUniverse { out[state] = [state] }
                return out
            }
            func compose(_ first: Transition,
                         _ second: Transition) -> Transition {
                var out: Transition = [:]
                for (input, mids) in first {
                    var outputs: Set<BraceDPState> = []
                    for mid in mids {
                        outputs.formUnion(second[mid] ?? [])
                    }
                    out[input] = outputs
                }
                return out
            }
            func union(_ a: Transition, _ b: Transition) -> Transition {
                var out = a
                for (input, outputs) in b {
                    out[input, default: []].formUnion(outputs)
                }
                return out
            }
            struct Frame {
                var range: Range<Int>
                var pos: Int
                var rel: Transition
                var pendingAlts: [Range<Int>]? = nil
                var pendingIndex = 0
                var pendingUnion: Transition = [:]
                var pendingEnd = 0
            }
            var memo: [String: Transition] = [:]
            func memoKey(_ range: Range<Int>) -> String {
                "\(range.lowerBound)-\(range.upperBound)"
            }
            // 每帧按转移表大小计预算，深嵌到预算耗尽就先问，
            // 显式栈本身也不会无界涨。
            if !budget.charge(256) { return (false, true) }
            var stack: [Frame] = [Frame(range: 0..<bytes.count, pos: 0,
                                        rel: identity())]
            while !stack.isEmpty {
                if budget.exceeded { return (false, true) }
                var frame = stack[stack.count - 1]
                if let alts = frame.pendingAlts {
                    if frame.pendingIndex < alts.count {
                        let alt = alts[frame.pendingIndex]
                        frame.pendingIndex += 1
                        if let cached = memo[memoKey(alt)] {
                            frame.pendingUnion = union(frame.pendingUnion,
                                                       cached)
                            stack[stack.count - 1] = frame
                        } else {
                            stack[stack.count - 1] = frame
                            if !budget.charge(256) {
                                return (false, true)
                            }
                            stack.append(Frame(range: alt,
                                               pos: alt.lowerBound,
                                               rel: identity()))
                        }
                        continue
                    }
                    frame.rel = compose(frame.rel, frame.pendingUnion)
                    frame.pos = frame.pendingEnd
                    frame.pendingAlts = nil
                    frame.pendingUnion = [:]
                    stack[stack.count - 1] = frame
                    continue
                }
                if frame.pos >= frame.range.upperBound {
                    memo[memoKey(frame.range)] = frame.rel
                    let result = frame.rel
                    stack.removeLast()
                    if !stack.isEmpty,
                       stack[stack.count - 1].pendingAlts != nil {
                        var parent = stack[stack.count - 1]
                        parent.pendingUnion = union(parent.pendingUnion,
                                                    result)
                        stack[stack.count - 1] = parent
                    }
                    continue
                }
                let pos = frame.pos
                let limit = frame.range.upperBound
                var element: Transition? = nil
                var nextPos = pos + 1
                if let end = parser.opaqueEnd[pos], end <= limit {
                    let literal = Array(bytes[pos..<end])
                    let text = String(decoding: literal, as: UTF8.self)
                    element = transition {
                        consumeLiteral(bytes: literal, text: text,
                                       state: $0)
                    }
                    nextPos = end
                } else if bytes[pos] == 123,
                          let close = parser.matchingBrace[pos],
                          close < limit {
                    if let alts = parser.alternativesByOpen[pos] {
                        frame.pendingAlts = alts
                        frame.pendingIndex = 0
                        frame.pendingUnion = [:]
                        frame.pendingEnd = close + 1
                        stack[stack.count - 1] = frame
                        if !budget.charge(64) { return (false, true) }
                        continue
                    }
                    if let spec = parser.parseRange(pos + 1..<close) {
                        element = transition { consumeRange(spec, $0) }
                        nextPos = close + 1
                    } else {
                        var j = pos + 1
                        while j + 1 < close {
                            if bytes[j] == 46, bytes[j + 1] == 46 {
                                sawUnrecognized = true
                                break
                            }
                            j += 1
                        }
                        element = transition {
                            consumeLiteral(bytes: [123], text: "{",
                                           state: $0)
                        }
                        nextPos = pos + 1
                    }
                } else if bytes[pos] == 42 {
                    element = transition { consumeStar($0) }
                } else if bytes[pos] == 63 {
                    element = transition { state in
                        consumeSingle(state: state,
                                      canMatch: { _ in true },
                                      canSlash: true, canNonSlash: true,
                                      canDot: true, canWord: true,
                                      canTerminator: true)
                    }
                } else if bytes[pos] == 91,
                          let parsed = parser.parseGlobClass(at: pos,
                                                             limit: limit),
                          case .globClass(let negated, let singles,
                                          let ranges, _) = parsed.element {
                    element = globClassTransition(negated: negated,
                                                  singles: singles,
                                                  ranges: ranges)
                    nextPos = parsed.end
                } else {
                    var end = pos + 1
                    while end < limit {
                        if parser.opaqueEnd[end] != nil { break }
                        let b = bytes[end]
                        if b == 123 || b == 42 || b == 63 || b == 91 {
                            break
                        }
                        end += 1
                    }
                    let literal = Array(bytes[pos..<end])
                    let text = String(decoding: literal, as: UTF8.self)
                    element = transition {
                        consumeLiteral(bytes: literal, text: text,
                                       state: $0)
                    }
                    nextPos = end
                }
                guard let elementTransition = element else {
                    return (false, true)
                }
                if !budget.charge(64) { return (false, true) }
                frame.rel = compose(frame.rel, elementTransition)
                frame.pos = nextPos
                stack[stack.count - 1] = frame
            }
            let final = memo[memoKey(0..<bytes.count)] ?? [:]
            let outputs = final[.prefixReady] ?? []
            if outputs.contains(where: isAccepting) {
                return (true, false)
            }
            return (false, sawUnrecognized || budget.exceeded)
        }
    }

    /// 展开支数/长度超预算时，靠 DP 精确判这个 token 的展开语言
    /// 里到底有没有密钥名：纯填充支（{a,a,…×129}）判无、放行；
    /// 分片拼名（.{e,…}{nv,…}）、范围拼名（.{e..e}nv）判有、拦下。
    private static func braceMayExpandToSecretChecked(
        _ nodes: [BraceNode], budget: PolicyWorkBudget)
        -> (proven: Bool, unprovable: Bool) {
        var unprovable = false
        for target in braceSecretTargets {
            let verdict = BraceDPChecker(target: target, budget: budget)
                .acceptsChecked(nodes)
            if verdict.proven { return (true, false) }
            if verdict.unprovable { unprovable = true }
            if budget.exceeded { break }
        }
        return (false, unprovable)
    }

    private static func braceMayExpandDeepChecked(
        _ parser: BraceParser, budget: PolicyWorkBudget)
        -> (proven: Bool, unprovable: Bool) {
        var unprovable = false
        for target in braceSecretTargets {
            let verdict = BraceDPChecker(target: target, budget: budget)
                .acceptsDeep(parser: parser)
            if verdict.proven { return (true, false) }
            if verdict.unprovable { unprovable = true }
            if budget.exceeded { break }
        }
        return (false, unprovable)
    }

    static func expandedCandidates(_ token: String) -> [String] {
        expandedCandidatesChecked(token,
                                  budget: PolicyWorkBudget()).candidates
    }

    /// 花括号展开判定三结局：候选里有真密钥名（哨兵 .env）拦、
    /// 证明干净照常、证明不了（深嵌/假范围/预算耗尽）标
    /// unprovable 先问，不冒充任何一边。
    private static func expandedCandidatesChecked(
        _ token: String, budget: PolicyWorkBudget)
        -> (candidates: [String], unprovable: Bool) {
        // 命令替换先还原：$(echo .e){nv,x} 还原成 .e{nv,x} 再判展开
        let substituted = substituteLiteralCommandSubstitutions(token)
        let effective = substituted.first ?? token
        guard effective.contains("{") else { return (substituted, false) }
        if !budget.charge(effective.count + 64) {
            return ([effective], true)
        }
        let parser = BraceParser(effective, budget: budget)
        let nodes = parser.parseSequence(0..<parser.bytes.count, depth: 0)
        if budget.exceeded { return ([effective], true) }
        guard parser.containsGroup(nodes) || parser.depthExceeded
                || parser.unrecognizedRange else {
            return (substituted, false)
        }
        if !parser.depthExceeded, !parser.unrecognizedRange,
           effective.count <= 8192,
           parser.expansionCount(nodes, cap: 128) <= 128 {
            var seen = Set<String>()
            var out: [String] = []
            for candidate in parser.enumerate(nodes)
            where seen.insert(candidate).inserted {
                out.append(candidate)
            }
            let candidates = out.flatMap {
                substituteLiteralCommandSubstitutions($0)
            }
            let totalLength = candidates.reduce(0) { $0 + $1.count }
            if !budget.charge(totalLength) {
                return (candidates, true)
            }
            return (candidates, false)
        }
        // 不枚举：DP 精确判展开语言里有没有密钥名。深嵌走字节
        // DP（不递归），普通超支走节点 DP。证明有才给哨兵拦下；
        // 证明干净照原样返回不误伤只读；证明不了标 unprovable。
        let verdict = parser.depthExceeded
            ? braceMayExpandDeepChecked(parser, budget: budget)
            : braceMayExpandToSecretChecked(nodes, budget: budget)
        if verdict.proven { return ([".env"], false) }
        if verdict.unprovable || parser.depthExceeded
            || parser.unrecognizedRange {
            return ([effective], true)
        }
        return ([effective], false)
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
        guard let re = cachedRegex(
             #"\$\(\s*(?:echo|printf)\s+['"]?([^'"')\s]+)['"]?\s*\)|`\s*(?:echo|printf)\s+([^`]+?)\s*`"#) else { return nil }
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

    private static func secretReadHit(in command: String,
                                      budget: PolicyWorkBudget)
        -> (hit: String?, aliasOverBudget: Bool) {
        let scan = secretAliasScan(in: command, budget: budget)
        let aliases = scan.names
        var unprovable = scan.overBudget
        for segment in commandSegments(command) {
            // 纯赋值段（`f=.env`）只登记别名，不单独拦——
            // 真正危险的是后面用它的那一段。
            let trimmed = segment.trimmingCharacters(in: .whitespaces)
            if isAssignmentOnly(trimmed) { continue }
            // for 循环头只绑变量、不读内容（通配展开只是列名）：
            // for f in shared/* 本身不拦，循环体用 $f 时按别名判。
            // 带命令/进程替换的循环头当场就在跑，不豁免。
            if isForLoopHeader(trimmed) { continue }
            let reference = secretReference(in: segment,
                                            aliases: aliases,
                                            budget: budget)
            let exempt = isPureWriteOfSecret(segment)
                || isPureCleanup(segment)
                // 只看存在/列出名字，不读内容：`ls .env`、`test -f .env`、`stat .env`。
                // 这类不泄露值，放行。`ls *.json` 同理——列个名字不是读。
                || isMetadataOnly(segment)
            if reference.unprovable, !exempt { unprovable = true }
            guard let ref = reference.hit, !exempt else { continue }
            // 解释器带 -e/-c：整段就是一段代码，代码里出现密钥名直接拦，
            // 不管它「像不像」在读——`python3 -c "print(open('.env').read())"`
            // 这种以前靠 readCommandPatterns 里那条 open( 特判，太脆。
            if isInterpreterWithCode(segment) {
                return (ref + "（解释器执行）", unprovable)
            }
            return (ref, unprovable)
        }
        return (nil, unprovable)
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

    /// 这一段是不是只有 for 循环头（`for f in shared/*`）。
    private static func isForLoopHeader(_ segment: String) -> Bool {
        if segment.contains("$(") || segment.contains("`")
            || segment.contains("<(") || segment.contains(">(")
            || segment.contains("|") { return false }
        guard let re = cachedRegex(
            #"^for\s+[A-Za-z_][A-Za-z0-9_]*(\s+in(\s+\S.*)?)?$"#)
        else { return false }
        let range = NSRange(segment.startIndex..<segment.endIndex, in: segment)
        return re.firstMatch(in: segment, options: [], range: range) != nil
    }

    /// 这一段是不是只有赋值（`f=.env`、`export K=.env`）。
    private static func isAssignmentOnly(_ segment: String) -> Bool {
        guard let re = cachedRegex(
             #"^(export\s+)?[A-Za-z_][A-Za-z0-9_]*=\S*$"#) else { return false }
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
            guard let re = cachedRegex(#"\brm\s+-[a-zA-Z]+\s+(.+)$"#),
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
        // ANSI-C / printf 式转义 + 命令替换拼名，单趟线性拼结果：
        // 旧写法逐个匹配 replaceSubrange，成串转义/替换直接平方级。
        // 先一趟解 \xNN 十六进制、\NNN 八进制，
        // 再一趟把 $(echo tog)ether / `echo tog`ether / $(printf tog)
        // 还原（echo/printf 的开关 -n/-e 不是输出，printf 格式串也不是：
        // $(echo -n r)m 拼的是 rm，$(printf %s r) 同理）。
        if s.contains("\\") {
            if let re = cachedRegex(#"\\x([0-9a-fA-F]{2})|\\([0-7]{3})"#) {
                var out = ""
                out.reserveCapacity(s.count)
                var cursor = s.startIndex
                for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
                    guard let full = Range(m.range, in: s) else { continue }
                    out += s[cursor..<full.lowerBound]
                    var decoded: String? = nil
                    if m.range(at: 1).location != NSNotFound,
                       let vr = Range(m.range(at: 1), in: s),
                       let v = UInt8(s[vr], radix: 16) {
                        decoded = String(UnicodeScalar(v))
                    } else if m.range(at: 2).location != NSNotFound,
                              let vr = Range(m.range(at: 2), in: s),
                              let v = UInt8(s[vr], radix: 8),
                              v >= 0x20, v < 0x7f {
                        decoded = String(UnicodeScalar(v))
                    }
                    out += decoded ?? String(s[full])
                    cursor = full.upperBound
                }
                out += s[cursor...]
                s = out
            }
        }
        if s.contains("$(") || s.contains("`") {
            if let re = cachedRegex(
                #"\$\(\s*(echo|printf)\s+([^)]*)\)|`\s*(echo|printf)\s+([^`]*)`"#) {
                var out = ""
                out.reserveCapacity(s.count)
                var cursor = s.startIndex
                for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
                    guard let full = Range(m.range, in: s) else { continue }
                    let nameRange = m.range(at: 1).location != NSNotFound
                        ? Range(m.range(at: 1), in: s)
                        : Range(m.range(at: 3), in: s)
                    let innerRange = m.range(at: 2).location != NSNotFound
                        ? Range(m.range(at: 2), in: s)
                        : Range(m.range(at: 4), in: s)
                    guard let nameRange = nameRange,
                          let innerRange = innerRange else { continue }
                    out += s[cursor..<full.lowerBound]
                    var words = s[innerRange].split(separator: " ").map(String.init)
                        .filter { !$0.hasPrefix("-") }
                    if s[nameRange] == "printf", let first = words.first,
                       first.contains("%") {
                        words = Array(words.dropFirst())
                    }
                    out += words.joined(separator: " ")
                    cursor = full.upperBound
                }
                out += s[cursor...]
                s = out
            }
        }
        // ${IFS}/$IFS 是词分隔符：rm${IFS}/var/... 就是 rm /var/...
        s = s.replacingOccurrences(of: "${IFS}", with: " ")
        if let re = cachedRegex(#"\$IFS(?![A-Za-z0-9_])"#) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s),
                                            withTemplate: " ")
        }
        // 变量默认值拼名：${A:-tog}ether / ${A-tog} / ${A:=tog} / ${A:+tog}
        if let re = cachedRegex(#"\$\{[A-Za-z_][A-Za-z0-9_]*:?[-=+]([^}]*)\}"#) {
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
        if let re = cachedRegex(#"(?:^|[;|&\s])(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)(\+?)=([^\s;|&]+)"#) {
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
                        guard let re = cachedRegex(pattern) else { continue }
                        let formMatches = re.matches(
                            in: s, range: NSRange(s.startIndex..., in: s))
                        if formMatches.isEmpty { continue }
                        var built = ""
                        built.reserveCapacity(min(s.count, 32768))
                        var cursor = s.startIndex
                        for m in formMatches {
                            guard let r = Range(m.range, in: s) else { continue }
                            built += s[cursor..<r.lowerBound]
                            if let out = build(m, s) {
                                built += out
                                changed = true
                            } else {
                                built += s[r]
                            }
                            cursor = r.upperBound
                            if built.count > 32768 { break }
                        }
                        if cursor < s.endIndex { built += s[cursor...] }
                        s = built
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
                   let re = cachedRegex("\\$" + k + "(?![A-Za-z0-9_])") {
                    let allMatches = re.matches(in: s, range: NSRange(s.startIndex..., in: s))
                    if s.count + allMatches.count * v.count > 32768 {
                        substitutionOverflow = true; break
                    }
                    var built = ""
                    built.reserveCapacity(min(s.count + allMatches.count * v.count, 32768))
                    var cursor = s.startIndex
                    for m in allMatches {
                        guard let r = Range(m.range, in: s) else { continue }
                        built += s[cursor..<r.lowerBound]
                        built += v
                        cursor = r.upperBound
                    }
                    built += s[cursor...]
                    s = built
                    changed = true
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
        if let re = cachedRegex(#"([A-Za-z0-9_/])\s*\+\s*([A-Za-z0-9_/])"#) {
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
        guard let lastClose = p.lastIndex(of: "]") else {
            return min(cap + 1, p.filter { $0 != "*" }.count)
        }
        var count = 0
        var i = 0
        while i < p.count {
            // 最后一个 ] 之后再没有闭合的方括号类，剩下的全是
            // 字面（* 除外）一次数完：`[[…] [[…` 这种前闭后
            // 不闭的成串 [ 不许每个都扫到尾成平方级。
            if i > lastClose {
                for ch in p[i...] where ch != "*" {
                    count += 1
                    if count > cap { return count }
                }
                return count
            }
            if p[i] == "*" { i += 1; continue }
            if p[i] == "[" {
                var j = i + 1
                if j < p.count && (p[j] == "!" || p[j] == "^") { j += 1 }
                if j < p.count && p[j] == "]" { j += 1 }
                var closed = false
                while j < p.count {
                    if p[j] == "[", j + 1 < p.count, p[j + 1] == ":" {
                        // POSIX 类名封顶扫（lower/alpha 都很短），
                        // 成串 [: 不许每个都扫到尾。
                        var k = j + 2
                        while k + 1 < p.count && k - j <= 16
                                && !(p[k] == ":" && p[k + 1] == "]") {
                            k += 1
                        }
                        if k + 1 < p.count && p[k] == ":" && p[k + 1] == "]" {
                            j = k + 2; continue
                        }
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
        guard let re = cachedRegex(
             #"\{([+-]?[0-9]+|[A-Za-z])\.\.([+-]?[0-9]+|[A-Za-z])(?:\.\.[+-]?[0-9]+)?\}"#),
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
            guard let re = cachedRegex(#"([@?!+*])\(([^()]*)\)"#) else { break }
            let matches = re.matches(in: s, range: NSRange(s.startIndex..., in: s))
            if matches.isEmpty { break }
            var out = ""
            out.reserveCapacity(s.count)
            var cursor = s.startIndex
            for m in matches {
                guard let full = Range(m.range, in: s),
                      let opr = Range(m.range(at: 1), in: s),
                      let inner = Range(m.range(at: 2), in: s) else { continue }
                out += s[cursor..<full.lowerBound]
                if s[opr] == "!" {
                    out += "*"
                } else {
                    out += s[inner].split(separator: "|").first.map(String.init) ?? ""
                }
                cursor = full.upperBound
            }
            out += s[cursor...]
            s = out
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
        guard let re = cachedRegex(
             #"(?:^|[;|&\s])(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)(\+?)=([^\s;|&]+)"#)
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

    private static func togetherDataMutationHit(in command: String,
                                                original: String) -> String? {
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
        if let hit = failClosedHit(in: command,
                                   originalForFunctionCheck: original) {
            return hit
        }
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
                if ["e", "t", "d", "E", "S", "j", "o"].contains(ch) {
                    if pos == chars.count - 1 { i += 1 }
                    break
                }
                pos += 1
            }
        }
        return false
    }

    /// fd 执行开关之前的搜索位置参数（第一个是模式，第二个起是路径）。
    /// --search-path / --base-directory 的值就是搜索根目录，
    /// 必须算进路径里，不能被模式位吞掉（fd --search-path 共享 -x rm）。
    private static func fdSearchPaths(_ args: [String]) -> [String] {
        var positionals: [String] = []
        var roots: [String] = []
        let valueLong: Set<String> = [
            "extension", "type", "max-depth", "min-depth", "exact-depth",
            "exclude", "size", "threads", "changed-within",
            "changed-before", "owner", "format", "color", "path-separator",
            "max-results", "search-path", "base-directory", "ignore-file",
        ]
        var i = 0
        while i < args.count {
            let a = args[i]; i += 1
            if a == "--exec" || a == "--exec-batch"
                || a.hasPrefix("--exec=") || a.hasPrefix("--exec-batch=") { break }
            if let name = longOptionName(a) {
                if valueLong.contains(name) {
                    var value: String? = nil
                    if let eq = a.firstIndex(of: "=") {
                        value = String(a[a.index(after: eq)...])
                    } else if i < args.count {
                        value = args[i]; i += 1
                    }
                    if ["search-path", "base-directory"].contains(name),
                       let value = value {
                        roots.append(value)
                    }
                }
                continue
            }
            if a.hasPrefix("-"), a.count > 1 {
                let chars = Array(a.dropFirst())
                var pos = 0
                var stop = false
                while pos < chars.count {
                    let ch = chars[pos]
                    if ch == "x" || ch == "X" { stop = true; break }
                    if ["e", "t", "d", "E", "S", "j", "o"].contains(ch) {
                        if pos == chars.count - 1 { i += 1 }
                        break
                    }
                    pos += 1
                }
                if stop { break }
                continue
            }
            positionals.append(a)
        }
        if positionals.isEmpty && roots.isEmpty { return [] }
        // 第一个位置是模式（没有模式时占位），根目录和其余位置都是路径
        return [positionals.first ?? ""] + roots
            + Array(positionals.dropFirst())
    }

    /// fd/find 执行开关后面真正跑的命令参数（不含命令本身和 {} 占位）：
    /// fd . /tmp -x rm /共享 和 find /tmp -exec rm /共享 {} 都靠这步。
    private static func execCommandArgs(_ args: [String], verb: String) -> [String] {
        var i = 0
        while i < args.count {
            let a = args[i]; i += 1
            var command: String? = nil
            if verb == "fd", let name = longOptionName(a),
               ["extension", "type", "max-depth", "min-depth", "exact-depth",
                "exclude", "size", "threads", "changed-within",
                "changed-before", "owner", "format", "color",
                "path-separator", "max-results", "search-path",
                "base-directory", "ignore-file"].contains(name) {
                if !a.contains("=") { i += 1 }
                continue
            }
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
                        if ["e", "t", "d", "E", "S", "j", "o"].contains(ch) {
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

    /// 执行钩子形态（旧入口，统一走 hookFormAsk 类规则）。
    private static func execHookForm(verb: String, args: [String]) -> Bool {
        hookFormAsk(verb: verb, args: args)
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
            // -wa 组合：w/a 是开关，文件是后面的位置参数（extractTargets 收集）
            return shortFlagPresent(args, flags: ["w", "a"],
                                    valueLetters: ["r", "n", "d", "s"])
        case "less", "more", "most":
            return shortFlagPresent(args, flags: ["o", "O"],
                                    valueLetters: ["p", "x", "j", "z", "y", "b", "h", "k"])
                || args.contains {
                    $0 == "--log-file" || $0.hasPrefix("--log-file=")
                }
        case "info":
            return shortFlagPresent(args, flags: ["o"],
                                    valueLetters: ["d", "f", "n"])
                || args.contains {
                    $0 == "--output" || $0.hasPrefix("--output=")
                }
        case "file":
            // -C/--compile 把 magic 编译结果写进当前目录
            return shortFlagPresent(args, flags: ["C"],
                                    valueLetters: ["m", "e", "f", "F", "P", "S"])
                || args.contains("--compile")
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
            skipValueOptions.formUnion(["-r", "-n", "-d", "-s"])
        }
        if ["less", "more", "most"].contains(verb) {
            skipValueOptions.formUnion(["-p", "-x", "-j", "-z", "-y", "-b", "-h", "-k"])
        }
        if verb == "info" {
            skipValueOptions.formUnion(["-d", "-f", "-n"])
        }
        if verb == "file" {
            skipValueOptions.formUnion(["-m", "-e", "-f", "-F", "-P", "-S"])
        }
        if verb == "man" || verb == "bat" {
            skipValueOptions.formUnion(["-M", "-m", "-S", "-s", "-L", "-e"])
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
            skipValueOptions.formUnion(["-m", "--mode", "-o", "-g", "-S",
                                        "--owner", "--group", "--suffix",
                                        "--strip-program"])
            if verb == "install" {
                // install -o 是属主不是输出文件
                targetValueOptions.remove("-o")
            }
        }
        if verb == "git" { skipValueOptions.formUnion(["-m", "--message"]) }
        if verb == "curl" {
            // curl 的写文件选项都是落盘目标；-C/-t 是偏移/选项值不是目录
            targetValueOptions.remove("-C")
            targetValueOptions.remove("-t")
            targetValueOptions.formUnion([
                "-D", "-c", "--dump-header", "--cookie-jar", "--trace",
                "--trace-ascii", "--libcurl", "--etag-save", "--alt-svc",
                "--hsts", "--output-dir",
            ])
            skipValueOptions.formUnion([
                "-m", "--max-time", "-K", "--config", "-b", "--cookie",
                "-E", "--cert", "--key", "--cacert", "-x", "--proxy",
                "-F", "--form", "-T", "--upload-file", "-C",
                "--continue-at", "-w", "--write-out", "-y", "-Y", "-z",
                "--time-cond", "-t", "--telnet-option",
            ])
        }
        if verb == "wget" {
            targetValueOptions.remove("-C")
            targetValueOptions.remove("-t")
            targetValueOptions.formUnion([
                "-P", "--directory-prefix", "-a", "--append-output",
                "--save-cookies", "--output-file",
            ])
            skipValueOptions.formUnion([
                "-i", "--input-file", "-U", "--user-agent", "-T",
                "--timeout", "-t", "--tries", "-w", "--wait", "-l",
                "--level", "-A", "--accept", "-R", "--reject", "-D",
                "--domains", "-X", "--exclude-directories", "-I",
                "--include-directories", "-B", "--base", "-e", "--execute",
                "--header", "--post-data", "--post-file", "--user",
                "--password", "--referer", "--load-cookies",
            ])
        }
        if verb == "scp" || verb == "ssh" || verb == "sftp" {
            skipValueOptions.formUnion(["-o", "-P", "-i", "-l", "-c", "-F",
                                        "-S", "-J"])
        }
        if verb == "rsync" {
            skipValueOptions.formUnion(["-e", "--rsh", "-f", "--filter",
                                        "--exclude", "--include", "--timeout",
                                        "--bwlimit", "--out-format",
                                        "--rsync-path", "-B", "-T",
                                        "--block-size", "--temp-dir"])
            targetValueOptions.formUnion(["--log-file"])
        }
        if verb == "split" || verb == "csplit" {
            skipValueOptions.formUnion(["-b", "-l", "-n", "-a", "--bytes",
                                        "--lines", "--number",
                                        "--suffix-length",
                                        "--additional-suffix", "--filter"])
        }
        if verb == "zip" {
            targetValueOptions.insert("-b")
            skipValueOptions.formUnion(["-x", "-P", "--exclude",
                                        "--password", "--test-command"])
        }
        if verb == "unzip" {
            skipValueOptions.formUnion(["-x", "-P"])
        }
        if ["gzip", "gunzip", "bzip2", "bunzip2", "xz", "unxz"].contains(verb) {
            skipValueOptions.formUnion(["-S", "--suffix"])
        }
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
                                      "--temporary-directory",
                                      "--dump-header", "--cookie-jar",
                                      "--trace", "--trace-ascii",
                                      "--libcurl", "--etag-save",
                                      "--alt-svc", "--hsts", "--output-dir",
                                      "--directory-prefix",
                                      "--append-output", "--save-cookies",
                                      "--output-file", "--output-document"]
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
        case "history":
            // -wa 组合时文件在位置参数里，紧贴的 a 只是另一个开关
            targets.append(contentsOf: positionals)
        case "sort", "tree", "less", "more", "most",
             "awk", "gawk", "mawk", "info", "file", "man", "bat":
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

    // MARK: - 钩子 / 配置文件 / 未知长选项（类规则，不逐个堵拼法）

    /// 长选项的名字部分：--output=/x → output，--output → output。
    private static func longOptionName(_ a: String) -> String? {
        guard a.hasPrefix("--"), a.count > 2 else { return nil }
        let body = a.dropFirst(2)
        if let eq = body.firstIndex(of: "=") {
            return String(body[..<eq])
        }
        return String(body)
    }

    /// 各动词短选项里带值的字母（值紧贴或占下一个 token）。
    /// 未知长选项扫描靠它跳过值，不把值当选项误判。
    private static func shortValueLetters(verb: String) -> Set<Character> {
        switch verb {
        case "grep", "egrep", "fgrep": return ["e", "f", "m", "A", "B", "C", "d", "D"]
        case "rg": return ["e", "g", "t", "T", "m", "A", "B", "C", "j", "r"]
        case "sort": return ["k", "t", "S", "o", "T"]
        case "head", "tail": return ["n", "c"]
        case "cut": return ["d", "f", "b", "c"]
        case "uniq": return ["f", "s", "w"]
        case "stat": return ["c"]
        case "file": return ["m", "e", "f", "F", "P", "S"]
        case "du": return ["d", "B"]
        case "df": return ["t", "x", "B"]
        case "jq": return ["L", "f"]
        case "yq": return ["p", "o", "f", "L"]
        case "diff", "cmp": return ["U", "W", "n"]
        case "tree": return ["L", "P", "I", "o"]
        case "less", "more", "most": return ["p", "x", "j", "z", "y", "b", "h", "k", "o", "O"]
        case "man": return ["M", "m", "S", "s", "L", "P", "H", "e"]
        case "info": return ["d", "f", "n", "o"]
        case "bat": return []
        case "fd": return ["e", "t", "d", "E", "S", "j", "o", "x", "X"]
        case "sed": return ["e", "f", "l"]
        case "awk", "gawk", "mawk": return ["F", "v", "f"]
        case "tar": return ["f", "C", "T", "b", "L", "V", "K", "N", "g", "I", "F", "X"]
        case "history": return ["r", "n", "d", "s"]
        case "ls", "exa", "eza": return ["w", "T", "I"]
        case "date": return ["d", "r", "f"]
        case "od": return ["A", "t", "j", "N", "S", "w"]
        case "strings": return ["n", "e", "t", "s"]
        case "column": return ["c", "s", "o"]
        case "nl": return ["b", "f", "h", "i", "l", "n", "s", "v", "w", "d"]
        case "paste": return ["d"]
        case "join": return ["e", "o", "t", "1", "2", "a", "v"]
        case "look": return ["t"]
        case "ps": return ["o", "p", "u", "g", "t", "G", "U", "s"]
        case "top": return ["d", "n", "p", "u", "w"]
        case "free": return ["c", "s"]
        case "locate": return ["d", "l"]
        case "kill": return ["s", "l"]
        case "basename": return ["s", "a"]
        case "tac": return ["s"]
        case "fold": return ["w"]
        case "expand": return ["t"]
        case "seq": return ["f", "s"]
        case "tr": return []
        default: return []
        }
    }

    /// 只读动词的已知安全长选项（精确匹配才算安全）。
    /// GNU getopt_long 认缩写：sort --out=/共享 就是 --output，
    /// 所以不在名单里的长选项（未知或缩写）一律先问，不逐个堵。
    /// 返回 nil 表示这个动词不在未知长选项规则范围内（写动词另有钩子规则）。
    private static var knownSafeCache: [String: Set<String>] = [:]

    private static func knownSafeLongOptions(verb: String) -> Set<String>? {
        regexCacheLock.lock()
        let cached = knownSafeCache[verb]
        regexCacheLock.unlock()
        if let cached = cached { return cached }
        let result = knownSafeLongOptionsUncached(verb: verb)
        if let result = result {
            regexCacheLock.lock()
            knownSafeCache[verb] = result
            regexCacheLock.unlock()
        }
        return result
    }

    private static func knownSafeLongOptionsUncached(verb: String) -> Set<String>? {
        let generic: Set<String> = ["help", "version", "verbose", "quiet",
                                    "silent", "color", "colour", "no-color",
                                    "no-colour"]
        var extra: Set<String>
        switch verb {
        case "ls", "exa", "eza":
            extra = ["all", "almost-all", "author", "escape", "block-size",
                     "ignore-backups", "directory", "dired", "classify",
                     "file-type", "format", "full-time", "group-directories-first",
                     "no-group", "human-readable", "si", "inode", "ignore",
                     "hide", "indicator-style", "dereference", "literal",
                     "numeric-uid-gid", "quote-name", "quoting-style", "reverse",
                     "recursive", "size", "sort", "time", "time-style", "tabsize",
                     "width", "context", "one-file-system", "long", "tree",
                     "icons", "git", "header", "modified", "created", "accessed",
                     "changed", "extension", "name", "group", "links", "blocks",
                     "binary", "bytes", "decimal", "level", "only-dirs",
                     "ignore-glob", "git-ignore", "no-icons", "no-permissions",
                     "no-filesize", "no-user", "no-time", "octal-permissions",
                     "smart-group", "stdin", "total-size", "dereference-links",
                     "classify-symlinks", "show-symlinks", "follow-symlinks",
                     "only-files", "recurse", "absolute", "oneline"]
        case "cat":
            extra = ["show-all", "number-nonblank", "ends", "number",
                     "squeeze-blank", "show-tabs", "show-nonprinting"]
        case "head", "tail":
            extra = ["lines", "bytes", "zero-terminated", "follow", "retry",
                     "pid", "max-unchanged-stats", "sleep-interval"]
        case "grep", "egrep", "fgrep":
            extra = ["extended-regexp", "fixed-strings", "basic-regexp",
                     "perl-regexp", "regexp", "file", "ignore-case",
                     "no-ignore-case", "word-regexp", "line-regexp", "null-data",
                     "no-messages", "invert-match", "max-count", "byte-offset",
                     "line-number", "line-buffered", "with-filename",
                     "no-filename", "label", "only-matching", "binary-files",
                     "text", "directories", "devices", "recursive",
                     "dereference-recursive", "include", "exclude",
                     "exclude-from", "exclude-dir", "files-without-match",
                     "files-with-matches", "count", "initial-tab", "context",
                     "before-context", "after-context", "group-separator",
                     "no-group-separator", "null"]
        case "rg":
            extra = ["ignore-case", "smart-case", "fixed-strings",
                     "word-regexp", "line-regexp", "multiline",
                     "multiline-dotall", "null", "null-data", "invert-match",
                     "count", "count-matches", "files", "files-with-matches",
                     "files-without-match", "only-matching", "replace",
                     "max-count", "max-depth", "max-filesize", "glob", "iglob",
                     "type", "type-not", "type-list", "hidden", "no-ignore",
                     "follow", "one-file-system", "threads", "context",
                     "before-context", "after-context", "line-number",
                     "column", "with-filename", "no-filename", "heading",
                     "no-heading", "trim", "stats", "json", "sort", "sortr",
                     "path-separator", "field-match-separator",
                     "field-context-separator", "context-separator",
                     "max-columns", "max-columns-preview", "binary", "text",
                     "search-zip", "encoding", "engine", "pcre2", "unicode",
                     "no-unicode", "crlf", "no-crlf", "mmap", "no-mmap",
                     "ignore-file", "ignore-file-case-insensitive",
                     "no-ignore-vcs", "no-ignore-dot", "no-ignore-global",
                     "no-ignore-parent", "no-ignore-messages", "no-messages",
                     "passthru", "vimgrep", "regexp", "file", "case-sensitive",
                     "no-case-sensitive", "no-fixed-strings", "no-line-number",
                     "no-column", "no-context", "no-stats", "no-json",
                     "no-hidden", "no-follow", "no-text", "no-binary",
                     "no-search-zip", "no-pcre2", "no-multiline", "no-trim",
                     "no-heading", "no-with-filename", "no-ignore-file",
                     "no-max-columns", "no-max-count", "no-max-depth",
                     "no-max-filesize", "type-add", "type-clear", "files-with-matches"]
        case "wc":
            extra = ["bytes", "chars", "lines", "words", "max-line-length"]
        case "sort":
            extra = ["reverse", "numeric-sort", "human-numeric-sort",
                     "month-sort", "general-numeric-sort", "version-sort",
                     "random-sort", "key", "field-separator", "zero-terminated",
                     "unique", "stable", "merge", "check", "debug", "parallel",
                     "buffer-size", "batch-size", "ignore-leading-blanks",
                     "dictionary-order", "ignore-case", "ignore-nonprinting"]
        case "uniq":
            extra = ["count", "repeated", "all-repeated", "unique",
                     "skip-fields", "skip-chars", "check-chars",
                     "zero-terminated", "group"]
        case "cut":
            extra = ["bytes", "characters", "fields", "delimiter",
                     "only-delimited", "complement", "output-delimiter",
                     "zero-terminated", "whitespace"]
        case "tr":
            extra = ["complement", "delete", "squeeze-repeats", "truncate-set1"]
        case "pwd":
            extra = ["logical", "physical"]
        case "echo", "printf", "test", "[", "true", "false", "sleep", "yes",
             "whoami", "groups", "tty", "expr", "factor", "history", "alias",
             "declare", "local", "export", "readonly", "typeset", "shift",
             "set", "shopt", "umask", "jobs", "fg", "bg", "wait", "return",
             "break", "continue", "exit", "command", "builtin", "hash",
             "help", "most", "getconf", "clear", "reset", "rev":
            extra = ["null"]
        case "stat":
            extra = ["dereference", "file-system", "format", "printf", "terse"]
        case "file":
            extra = ["brief", "mime", "mime-type", "mime-encoding",
                     "keep-going", "list", "null", "raw", "special-files",
                     "uncompress", "magic-file", "files-from", "exclude",
                     "exclude-quiet", "separator", "bytes", "apple",
                     "extension", "no-pad", "preserve-date",
                     "checking-printout", "debug", "parameter", "no-sandbox",
                     "no-buffer", "dereference", "no-dereference"]
        case "du":
            extra = ["all", "apparent-size", "block-size", "bytes",
                     "count-links", "dereference", "dereference-args",
                     "human-readable", "si", "inode", "max-depth", "null",
                     "separate-dirs", "summarize", "total", "threshold",
                     "time", "time-style", "exclude", "exclude-from",
                     "one-file-system", "no-dereference"]
        case "df":
            extra = ["all", "block-size", "human-readable", "si", "inodes",
                     "local", "no-sync", "output", "portable", "sync",
                     "total", "type", "print-type", "exclude-type"]
        case "which", "type":
            extra = ["all", "skip-alias", "skip-dot", "skip-tilde",
                     "show-dot", "show-tilde", "read-alias", "read-functions"]
        case "date":
            extra = ["date", "iso-8601", "rfc-email", "rfc-3339", "reference",
                     "utc", "universal", "debug", "resolution"]
        case "hostname":
            extra = ["fqdn", "short", "domain", "ip-address",
                     "all-ip-addresses", "alias", "boot", "all-fqdns"]
        case "uname":
            extra = ["all", "kernel-name", "nodename", "kernel-release",
                     "kernel-version", "machine", "processor",
                     "hardware-platform", "operating-system"]
        case "env", "printenv":
            extra = ["ignore-environment", "null", "unset"]
        case "basename":
            extra = ["multiple", "suffix", "zero"]
        case "dirname":
            extra = ["zero"]
        case "realpath", "readlink":
            extra = ["canonicalize-existing", "canonicalize-missing",
                     "logical", "physical", "no-newline", "quiet",
                     "relative-to", "relative-base", "strip", "zero",
                     "canonicalize", "no-symlinks"]
        case "md5sum", "sha256sum", "shasum":
            extra = ["binary", "text", "check", "ignore-missing", "status",
                     "strict", "tag", "warn", "zero", "algorithm", "portable"]
        case "xxd":
            extra = ["bits", "cols", "groupsize", "len", "seek", "plain",
                     "uppercase", "little-endian", "include", "postscript",
                     "ebcdic", "autoskip"]
        case "od":
            extra = ["address-radix", "format", "output-duplicates",
                     "read-bytes", "skip-bytes", "strings", "width",
                     "traditional", "endian"]
        case "strings":
            extra = ["all", "bytes", "encoding", "format", "radix",
                     "output-separator", "print-file-name", "data",
                     "include-all-whitespace", "unicode"]
        case "jq":
            extra = ["compact-output", "null-input", "raw-input",
                     "raw-output", "ascii-output", "sort-keys", "color-output",
                     "monochrome-output", "tab", "indent", "stream",
                     "stream-errors", "seq", "unbuffered", "exit-status",
                     "arg", "argjson", "slurp", "rawfile", "slurpfile",
                     "args", "jsonargs"]
        case "yq":
            extra = ["input-format", "output-format", "pretty-print",
                     "indent", "colors", "no-colors", "unwrap-scalar",
                     "null-input", "exit-status", "verbose", "expression",
                     "front-matter", "header-preprocess",
                     "xml-attribute-prefix", "xml-content-name",
                     "xml-directive-name", "xml-proc-inst-prefix",
                     "xml-skip-directives", "xml-skip-proc-inst",
                     "xml-strict-mode", "xml-keep-namespace", "inplace",
                     "in-place"]
        case "diff":
            extra = ["unified", "context", "brief", "report-identical-files",
                     "recursive", "new-file", "minimal", "speed-large-files",
                     "side-by-side", "width", "left-column",
                     "suppress-common-lines", "expand-tabs",
                     "ignore-tab-expansion", "ignore-space-change",
                     "ignore-all-space", "ignore-blank-lines", "ignore-case",
                     "ignore-file-name-case", "no-ignore-file-name-case",
                     "strip-trailing-cr", "text", "binary", "label",
                     "from-file", "to-file", "exclude", "exclude-from",
                     "starting-file", "tabsize", "suppress-blank-empty",
                     "initial-tab", "palette", "group-format", "line-format",
                     "changed-group-format", "unchanged-group-format",
                     "old-group-format", "new-group-format", "old-line-format",
                     "new-line-format", "unchanged-line-format",
                     "horizon-lines", "ifdef", "normal", "ed", "rcs",
                     "paginate", "no-dereference"]
        case "cmp":
            extra = ["ignore-initial", "print-bytes", "bytes", "limit",
                     "skip-initial"]
        case "comm":
            extra = ["check-order", "nocheck-order", "output-delimiter",
                     "total", "zero-terminated"]
        case "column":
            extra = ["columns", "table", "table-columns",
                     "table-header-repeat", "separator", "output-separator",
                     "fillrows", "keep-empty-lines", "json", "name", "width",
                     "indent", "table-right", "table-truncate", "table-wrap",
                     "table-hide", "table-order", "table-name", "table-column",
                     "lines", "noheadings"]
        case "seq":
            extra = ["format", "separator", "equal-width"]
        case "tac":
            extra = ["before", "regex", "separator"]
        case "fold":
            extra = ["bytes", "spaces", "width"]
        case "expand":
            extra = ["initial", "tabs"]
        case "nl":
            extra = ["body-numbering", "footer-numbering", "header-numbering",
                     "line-increment", "join-blank-lines", "number-format",
                     "number-separator", "number-width", "section-delimiter",
                     "starting-line-number", "no-renumber"]
        case "paste":
            extra = ["delimiters", "serial"]
        case "join":
            extra = ["check-order", "nocheck-order", "header", "ignore-case",
                     "join-field", "output", "empty", "separator",
                     "zero-terminated"]
        case "look":
            extra = ["dictionary-order", "ignore-case", "terminate"]
        case "id":
            extra = ["context", "groups", "name", "real", "user", "zero"]
        case "ps":
            extra = ["sort", "format", "pid", "ppid", "user", "group", "tty",
                     "forest", "headers", "no-headers", "cols", "rows",
                     "width", "cumulative", "deselect", "everybody",
                     "full-format", "long-format", "user-format", "sid",
                     "session", "tname", "quick-pid", "quick-group"]
        case "top":
            extra = ["batch-mode", "delay", "iterations", "pid", "user",
                     "width", "secure-mode", "threads-mode", "scale-summary-mem"]
        case "free":
            extra = ["bytes", "kilo", "mega", "giga", "human", "si", "total",
                     "count", "seconds", "wide", "lohi", "tera", "peta"]
        case "uptime":
            extra = ["pretty", "since"]
        case "kill":
            extra = ["list", "signal", "table", "timeout", "queue"]
        case "man":
            extra = ["all", "ascii", "debug", "encoding", "extension",
                     "glob-apropos", "ignore-case", "locale", "location",
                     "manpath", "prompt", "sections", "section", "systems",
                     "where", "where-cat", "whatis", "apropos", "wildcard",
                     "regex", "names-only", "match-case", "warnings",
                     "no-subpages", "subpages", "recode", "local-file",
                     "global-apropos", "default", "no-justification",
                     "no-hyphenation"]
        case "info":
            extra = ["all", "apropos", "directory", "file", "index-search",
                     "node", "search-next", "show-options", "strict",
                     "subnodes", "usage", "where", "restore",
                     "speech-friendly"]
        case "apropos", "whatis":
            extra = ["debug", "exact", "long", "regex", "sections",
                     "systems", "locale", "manpath", "wildcard", "glob",
                     "match-case", "warnings"]
        case "less":
            extra = ["clear-screen", "quit-at-eof", "quit-on-intr",
                     "quit-if-one-screen", "no-init", "chop-long-lines",
                     "long-prompt", "prompt", "raw-control-chars",
                     "RAW-CONTROL-CHARS", "squeeze-blank-lines", "tabs",
                     "jump-target", "window", "max-back-scroll", "pattern",
                     "ignore-case", "IGNORE-CASE", "status-column", "tilde",
                     "underline-special", "hilite-search", "hilite-unread",
                     "search-skip-screen", "use-color", "line-numbers",
                     "LINE-NUMBERS", "relative-numbers", "no-number-headers",
                     "header", "no-histdups", "follow-name", "force-open",
                     "mouse", "no-mouse", "wheel-lines", "rscroll", "shift",
                     "auto-buffers", "buffers", "no-keypad", "no-vbell",
                     "very-quiet", "search-options", "match-shift",
                     "status-line", "use-backslash", "wordwrap",
                     "no-edit-warn", "no-lessopen", "no-number-headers",
                     "incsearch", "search-prompt", "file-size", "past-eof"]
        case "more":
            extra = ["logical", "clear-screen", "lines", "pattern",
                     "print-over", "no-pause"]
        case "bat":
            extra = ["paging", "theme", "style", "decorations",
                     "terminal-width", "tabs", "wrap", "chop-long-lines",
                     "show-all", "plain", "number", "nonprintable-notation",
                     "binary", "ignored-suffix", "map-syntax",
                     "set-terminal-title", "file-name", "diff",
                     "diff-context", "list-themes", "list-languages",
                     "no-config", "acknowledgements", "force-colorization",
                     "no-custom-assets", "squeeze-blank-lines",
                     "squeeze-limit", "strip-ansi", "hyperlink"]
        case "tree":
            extra = ["all", "directories", "full-path", "level", "pattern",
                     "ignore-pattern", "prune", "filelimit", "sort",
                     "reverse", "dirsfirst", "timefmt", "size",
                     "human-readable", "si", "du", "inode", "device", "perm",
                     "user", "group", "datefmt", "charset", "noindent",
                     "noreport", "gitignore", "ignore-case", "matchdirs",
                     "metafirst", "noreverse", "dirs-only", "files-only",
                     "hyperlink", "scheme", "authority", "condense",
                     "full-date", "inodes", "owner", "sort-order"]
        case "locate":
            extra = ["basename", "count", "database", "existing", "follow",
                     "ignore-case", "limit", "null", "print", "regex",
                     "statistics", "wholename", "all", "literal"]
        case "whereis":
            extra = ["binary", "man", "source", "unusual", "lookup", "dirs"]
        case "locale":
            extra = ["all", "charmap", "category-name", "keyword-name"]
        case "stty":
            extra = ["all", "save"]
        case "tput":
            extra = ["usage"]
        case "cal":
            extra = ["julian", "monday", "sunday", "year", "week"]
        case "bc":
            extra = ["interactive", "mathlib", "standard", "quiet", "warn"]
        case "fd":
            extra = ["hidden", "no-ignore", "unrestricted", "case-sensitive",
                     "ignore-case", "glob", "fixed-strings", "absolute-path",
                     "follow", "full-path", "print0", "list-details",
                     "one-file-system", "prune", "strip-cwd-prefix",
                     "max-results", "max-depth", "min-depth", "exact-depth",
                     "extension", "type", "exclude", "size", "threads",
                     "changed-within", "changed-before", "owner", "format",
                     "path-separator", "search-path", "base-directory",
                     "ignore-file", "exec", "exec-batch", "show-errors",
                     "no-ignore-vcs", "no-ignore-dot", "no-ignore-global",
                     "no-ignore-parent", "no-hidden", "no-follow",
                     "no-absolute-path", "no-full-path", "no-list-details",
                     "regex", "literal", "and", "or", "not"]
        case "sed":
            extra = ["expression", "quiet", "silent", "separate",
                     "null-data", "posix", "regexp-extended", "basic-regexp",
                     "debug", "follow-symlinks", "sandbox", "unbuffered",
                     "line-length"]
        case "awk", "gawk", "mawk":
            extra = ["field-separator", "assign", "source", "lint", "posix",
                     "traditional", "re-interval", "non-decimal-data",
                     "sandbox", "copyright", "usage", "csv", "characters-as-bytes"]
        case "tar":
            extra = ["extract", "get", "create", "list", "append", "update",
                     "diff", "compare", "catenate", "concatenate", "file",
                     "directory", "verbose", "gzip", "bzip2", "xz", "zstd",
                     "lzma", "lzip", "lzop", "compress", "auto-compress",
                     "wildcards", "no-wildcards", "anchored", "no-anchored",
                     "ignore-case", "occurrence", "strip-components",
                     "transform", "exclude", "exclude-from", "files-from",
                     "null", "recursion", "no-recursion", "one-file-system",
                     "preserve-permissions", "same-owner", "numeric-owner",
                     "owner", "group", "mode", "mtime", "sort", "format",
                     "blocking-factor", "record-size", "tape-length",
                     "label", "multi-volume", "incremental", "totals",
                     "warning", "quoting-style", "show-transformed-names",
                     "full-time", "same-order", "seek", "no-seek", "sparse",
                     "hard-dereference", "dereference", "absolute-names",
                     "delay-directory-restore", "overwrite", "overwrite-dir",
                     "keep-old-files", "keep-newer-files", "remove-files",
                     "unlink-first", "recursive-unlink", "backup", "suffix",
                     "checkpoint", "ignore-failed-read",
                     "ignore-command-error", "restrict", "atime-preserve",
                     "pax-option", "xattrs", "selinux", "acls", "verify",
                     "interactive", "confirmation", "blocking", "read-full-records",
                     "ignore-zeros", "same-permissions", "preserve",
                     "preserve-order", "touch", "delay", "level", "newer",
                     "newer-mtime", "after-date", "starting-file",
                     "exclude-caches", "exclude-vcs", "exclude-backups",
                     "wildcards-match-slash", "no-wildcards-match-slash",
                     "anchored", "no-anchored", "ignore-failed-read",
                     "one-top-level", "hard-dereference", "dereference",
                     "check-links", "sparse-version", "hole-detection"]
        default:
            if readOnlyVerbs.contains(verb) { extra = [] }
            else { return nil }
        }
        return generic.union(extra)
    }

    /// 安全长选项里带值的名字（空格形时下一个 token 是值，不是选项）。
    private static let longValueOptionNames: Set<String> = [
        "regexp", "file", "max-count", "context", "before-context",
        "after-context", "label", "binary-files", "directories", "devices",
        "include", "exclude", "exclude-from", "exclude-dir", "initial-tab",
        "group-separator", "glob", "iglob", "type", "type-not", "max-depth",
        "max-filesize", "replace", "sort", "sortr", "path-separator",
        "encoding", "engine", "ignore-file", "threads", "max-columns",
        "field-match-separator", "field-context-separator",
        "context-separator", "key", "field-separator", "buffer-size",
        "parallel", "batch-size", "level", "pattern", "ignore-pattern",
        "filelimit", "timefmt", "charset", "tabs", "jump-target", "window",
        "max-back-scroll", "header", "rscroll", "shift", "buffers",
        "wheel-lines", "match-shift", "search-options", "prompt",
        "sections", "section", "systems", "locale", "manpath", "extension",
        "default", "directory", "node", "index-search", "theme", "style",
        "decorations", "terminal-width", "wrap", "map-syntax",
        "ignored-suffix", "file-name", "diff-context", "paging",
        "nonprintable-notation", "squeeze-limit", "hyperlink", "min-depth",
        "exact-depth", "size", "changed-within", "changed-before", "owner",
        "format", "search-path", "base-directory", "exec", "exec-batch",
        "expression", "line-length", "assign", "source", "strip-components",
        "transform", "files-from", "owner", "group", "mode", "mtime",
        "blocking-factor", "record-size", "tape-length", "label", "suffix",
        "backup", "checkpoint", "warning", "quoting-style", "pax-option",
        "atime-preserve", "level", "newer", "newer-mtime", "after-date",
        "starting-file", "block-size", "indicator-style", "quoting-style",
        "time", "time-style", "tabsize", "width", "hide", "ignore",
        "lines", "bytes", "pid", "sleep-interval", "max-unchanged-stats",
        "format", "printf", "magic-file", "files-from", "parameter",
        "separator", "threshold", "exclude-type", "date", "iso-8601",
        "rfc-3339", "reference", "characters", "fields", "delimiter",
        "output-delimiter", "skip-fields", "skip-chars", "check-chars",
        "group", "address-radix", "read-bytes", "skip-bytes", "strings",
        "endian", "radix", "output-separator", "indent", "arg", "argjson",
        "rawfile", "slurpfile", "input-format", "output-format",
        "xml-attribute-prefix", "xml-content-name", "xml-directive-name",
        "xml-proc-inst-prefix", "unified", "label", "from-file", "to-file",
        "starting-file", "palette", "group-format", "line-format",
        "changed-group-format", "unchanged-group-format",
        "old-group-format", "new-group-format", "old-line-format",
        "new-line-format", "unchanged-line-format", "horizon-lines",
        "ifdef", "ignore-initial", "limit", "skip-initial",
        "output-delimiter", "columns", "table-columns", "table-hide",
        "table-order", "table-name", "table-column", "name",
        "number-format", "number-separator", "number-width",
        "section-delimiter", "starting-line-number", "line-increment",
        "body-numbering", "footer-numbering", "header-numbering",
        "join-blank-lines", "delimiters", "join-field", "output", "empty",
        "terminate", "context", "sort", "pid", "ppid", "user", "group",
        "tty", "cols", "rows", "delay", "iterations", "count", "seconds",
        "signal", "table", "timeout", "queue", "database", "limit",
        "suffix", "relative-to", "relative-base", "algorithm", "cols",
        "groupsize", "len", "seek", "datefmt", "scheme", "authority",
        "sort-order", "unset", "block-size", "time-style",
    ]

    /// 未知/缩写长选项先问（只读动词 + fd/sed/awk/tar）。
    private static func unknownLongOptionAsk(verb: String, args: [String]) -> Bool {
        guard let safe = knownSafeLongOptions(verb: verb) else { return false }
        let valueLetters = shortValueLetters(verb: verb)
        var i = 0
        while i < args.count {
            let a = args[i]; i += 1
            if a == "--" { break }
            if let name = longOptionName(a) {
                if !safe.contains(name) { return true }
                if !a.contains("="), longValueOptionNames.contains(name) {
                    i += 1
                }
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
            }
        }
        return false
    }

    /// 钩子长选项的缩写形：curl --con 就是 --config，照样先问。
    private static func hookLongPrefixAsk(verb: String, args: [String]) -> Bool {
        let hooks: [String]
        switch verb {
        case "curl": hooks = ["config", "config-next"]
        case "wget": hooks = ["execute", "config"]
        case "split": hooks = ["filter"]
        case "csplit": hooks = ["filter"]
        case "tar": hooks = ["to-command", "checkpoint-action",
                             "use-compress-program", "rsh-command",
                             "info-script", "new-volume-script",
                             "listed-incremental", "index-file"]
        case "sed": hooks = ["file"]
        case "awk", "gawk", "mawk":
            hooks = ["file", "exec", "include", "load", "profile",
                     "dump-variables", "pretty-print"]
        case "bat": hooks = ["pager", "config-file", "config-dir", "lessopen"]
        case "man": hooks = ["pager", "html", "config-file"]
        case "less", "more", "most": hooks = ["log-file", "lesskey-src", "histfile"]
        case "rg": hooks = ["pre", "hostname-bin"]
        case "sort": hooks = ["compress-program"]
        case "zip": hooks = ["test-command"]
        case "jq", "yq": hooks = ["from-file", "library-path", "run-tests"]
        case "tree": hooks = ["fromfile"]
        case "file": hooks = ["compile"]
        case "info": hooks = ["output", "dribble-file", "init-file",
                               "restore"]
        case "install": hooks = ["strip-program"]
        case "rsync": hooks = ["rsh", "rsync-path", "config", "daemon"]
        default: hooks = []
        }
        if hooks.isEmpty { return false }
        let safe = knownSafeLongOptions(verb: verb)
        for a in args {
            // GNU getopt_long 认任意长度的唯一缩写：split --f 就是
            // --filter，jq --lib 就是 --library-path。缩写再短也算，
            // 精确命中的已知安全选项在下面豁免（tar --list）。
            guard let name = longOptionName(a), !name.isEmpty else { continue }
            // 精确命中的已知安全选项不是钩子的缩写：GNU getopt_long
            // 精确匹配优先，tar --list 就是列目录，不是
            // --listed-incremental 的缩写。精确命中钩子本身仍先问。
            if !hooks.contains(name), safe?.contains(name) == true { continue }
            if hooks.contains(where: { $0.hasPrefix(name) }) { return true }
        }
        return false
    }

    /// sed/awk 的程序文本（-e/--expression/--source 的值 + 第一个位置参数）。
    private static func programTexts(verb: String, args: [String]) -> [String] {
        var programs: [String] = []
        let valueLetters = shortValueLetters(verb: verb)
        var i = 0
        var positionalSeen = false
        while i < args.count {
            let a = args[i]; i += 1
            if a == "--" {
                if !positionalSeen, i < args.count {
                    programs.append(args[i]); positionalSeen = true
                }
                break
            }
            if let name = longOptionName(a) {
                if ["expression", "source"].contains(name) {
                    if let eq = a.firstIndex(of: "=") {
                        programs.append(String(a[a.index(after: eq)...]))
                    } else if i < args.count {
                        programs.append(args[i]); i += 1
                    }
                } else if !a.contains("="),
                          longValueOptionNames.contains(name) {
                    i += 1
                }
                continue
            }
            if a.hasPrefix("-"), a.count > 1 {
                let chars = Array(a.dropFirst())
                var pos = 0
                while pos < chars.count {
                    let ch = chars[pos]
                    if ch == "e", ["sed", "awk", "gawk", "mawk"].contains(verb) {
                        let rest = pos + 1 < chars.count
                            ? String(chars[(pos + 1)...]) : ""
                        if rest.isEmpty {
                            if i < args.count { programs.append(args[i]); i += 1 }
                        } else {
                            programs.append(rest.hasPrefix("=")
                                ? String(rest.dropFirst()) : rest)
                        }
                        break
                    }
                    if valueLetters.contains(ch) {
                        if pos == chars.count - 1 { i += 1 }
                        break
                    }
                    pos += 1
                }
                continue
            }
            if !positionalSeen {
                programs.append(a)
                positionalSeen = true
            }
        }
        return programs
    }

    /// sed s/// 替换命令的写/执行旗标：旗标是组合的（gw、2w、pw、
    /// ge、w 本身），按完整旗标串解析，不只认紧跟定界符的那一个
    /// 字母。返回 (写文件, 执行命令)。只打印的 p/g/数字不算。
    private static func sedSubstitutionFlags(in program: String)
        -> (write: Bool, execute: Bool) {
        let chars = Array(program)
        var i = 0
        while i < chars.count {
            defer { i += 1 }
            guard chars[i] == "s", i + 1 < chars.count else { continue }
            let delimiter = chars[i + 1]
            guard !delimiter.isLetter, !delimiter.isNumber,
                  delimiter != " ", delimiter != "\\" else { continue }
            // s 必须在命令位：前面是开头/分隔/地址结尾，不是词的一部分
            if i > 0 {
                let prev = chars[i - 1]
                guard " \t;{}!$/0123456789~,".contains(prev)
                    || prev == delimiter else { continue }
            }
            var j = i + 2
            var delimitersSeen = 0
            while j < chars.count, delimitersSeen < 2 {
                if chars[j] == "\\" {
                    j += 2
                    continue
                }
                if chars[j] == delimiter { delimitersSeen += 1 }
                j += 1
            }
            guard delimitersSeen == 2 else { continue }
            var flags = ""
            while j < chars.count,
                  chars[j].isLetter || chars[j].isNumber {
                flags.append(chars[j])
                j += 1
            }
            // 旗标串只认 GNU 的合法字母；混进别的字母说明这不是
            // 一个解析得了的 s 命令，跳过不误判（别处另有兜底）。
            guard flags.allSatisfy({
                "0123456789gpwWeEiImM".contains($0)
            }) else { continue }
            if flags.contains("w") || flags.contains("W")
                || flags.contains("e") {
                return (flags.contains("w") || flags.contains("W"),
                        flags.contains("e"))
            }
            i = j - 1
        }
        return (false, false)
    }

    /// 执行钩子 / 脚本文件 / 配置文件选项：跑的是外部程序或没看过的
    /// 脚本/配置，目标在共享外也证明不了，先问。
    private static func hookFormAsk(verb: String, args: [String]) -> Bool {
        if hookLongPrefixAsk(verb: verb, args: args) { return true }
        switch verb {
        case "rg":
            return args.contains {
                $0 == "--pre" || $0.hasPrefix("--pre=")
                    || $0 == "--hostname-bin" || $0.hasPrefix("--hostname-bin=")
            }
        case "man":
            return shortFlagPresent(args, flags: ["P", "H"],
                                    valueLetters: ["M", "m", "S", "s", "L", "e"])
                || args.contains {
                    $0 == "--pager" || $0.hasPrefix("--pager=")
                        || $0 == "--html" || $0.hasPrefix("--html=")
                        || $0 == "--config-file" || $0.hasPrefix("--config-file=")
                }
        case "sort":
            return args.contains {
                $0 == "--compress-program" || $0.hasPrefix("--compress-program=")
            }
        case "awk", "gawk", "mawk":
            if shortFlagPresent(args, flags: ["f"],
                                valueLetters: ["F", "v"])
                || args.contains(where: {
                    $0 == "--file" || $0.hasPrefix("--file=")
                        || $0 == "--exec" || $0.hasPrefix("--exec=")
                        || $0 == "--include" || $0.hasPrefix("--include=")
                        || $0 == "--load" || $0.hasPrefix("--load=")
                        || $0 == "--profile" || $0.hasPrefix("--profile=")
                        || $0 == "--dump-variables"
                        || $0.hasPrefix("--dump-variables=")
                        || $0 == "--pretty-print"
                        || $0.hasPrefix("--pretty-print=")
                }) { return true }
            let joined = args.joined(separator: " ")
            return firstMatch([#"system\s*\(|\bgetline\b"#], in: joined) != nil
        case "sed":
            if shortFlagPresent(args, flags: ["f"], valueLetters: ["e", "l"])
                || args.contains(where: {
                    $0 == "--file" || $0.hasPrefix("--file=")
                }) { return true }
            // e 命令执行外部程序（w/W 写文件走目标判定，落点证明得了就放行）；
            // 地址语法含正则地址 /x/、\|x|、范围 1,/x/，不只数字/$。
            for program in programTexts(verb: verb, args: args) {
                if sedSubstitutionFlags(in: program).execute {
                    return true
                }
                if firstMatch(
                    [#"(^|[;{}]\s*)(?:/(?:\\.|[^/])*/|\\[^A-Za-z0-9\s](?:\\.|[^\\]){0,128}?[^A-Za-z0-9\s]|[0-9]+(?:~[0-9]+)?|\$)?(?:\s*,\s*(?:\+[0-9]+|~[0-9]+|/(?:\\.|[^/])*/|\\[^A-Za-z0-9\s](?:\\.|[^\\]){0,128}?[^A-Za-z0-9\s]|[0-9]+(?:~[0-9]+)?|\$))?\s*!?\s*\{?\s*e(\s|/|$)"#],
                    in: program) != nil { return true }
            }
            return false
        case "bat":
            return args.contains {
                $0 == "--pager" || $0.hasPrefix("--pager=")
                    || $0 == "--lessopen" || $0.hasPrefix("--lessopen=")
                    || $0 == "--config-file" || $0.hasPrefix("--config-file=")
                    || $0 == "--config-dir" || $0.hasPrefix("--config-dir=")
            }
        case "less", "more", "most":
            if args.contains(where: { $0.hasPrefix("+!") }) { return true }
            if args.contains(where: {
                $0 == "--lesskey-src" || $0.hasPrefix("--lesskey-src=")
                    || $0 == "--histfile" || $0.hasPrefix("--histfile=")
            }) { return true }
            return shortFlagPresent(
                args, flags: ["k"],
                valueLetters: ["p", "x", "j", "z", "y", "b", "h", "o", "O"])
        case "info":
            return args.contains {
                $0 == "--dribble-file" || $0.hasPrefix("--dribble-file=")
                    || $0 == "--init-file" || $0.hasPrefix("--init-file=")
                    || $0 == "--restore" || $0.hasPrefix("--restore=")
            }
        case "curl":
            if args.contains(where: {
                $0 == "--config" || $0.hasPrefix("--config=")
                    || $0 == "--config-next" || $0.hasPrefix("--config-next=")
            }) { return true }
            return shortFlagPresent(
                args, flags: ["K"],
                valueLetters: ["o", "H", "X", "u", "A", "e", "d", "m", "c",
                               "D", "b", "E", "F", "T", "x", "C", "w", "y",
                               "Y", "z", "t"])
        case "wget":
            if args.contains(where: {
                $0 == "--execute" || $0.hasPrefix("--execute=")
                    || $0 == "--config" || $0.hasPrefix("--config=")
            }) { return true }
            return shortFlagPresent(
                args, flags: ["e"],
                valueLetters: ["O", "o", "P", "a", "i", "U", "T", "t", "w",
                               "l", "A", "R", "D", "X", "I", "B"])
        case "split", "csplit":
            return args.contains {
                $0 == "--filter" || $0.hasPrefix("--filter=")
            }
        case "rsync":
            if args.contains(where: {
                $0 == "--rsh" || $0.hasPrefix("--rsh=")
                    || $0 == "--rsync-path" || $0.hasPrefix("--rsync-path=")
                    || $0 == "--config" || $0.hasPrefix("--config=")
                    || $0 == "--daemon"
            }) { return true }
            return shortFlagPresent(args, flags: ["e"],
                                    valueLetters: ["f", "B", "T"])
        case "install":
            return args.contains {
                $0 == "--strip-program" || $0.hasPrefix("--strip-program=")
            }
        case "scp", "ssh", "sftp":
            // -o 的值可以是空格形（-o 'ProxyCommand /tmp/evil'），
            // 只认 = 形会漏；危险键名出现就先问，不看分隔符。
            if args.contains(where: { a in
                let lower = a.lowercased()
                return lower.contains("proxycommand")
                    || lower.contains("localcommand")
                    || lower.contains("permitlocalcommand")
                    || lower.contains("pkcs11provider")
                    || lower.contains("securitykeyprovider")
                    || lower.contains("userknownhostsfile")
                    || lower.contains("globalknownhostsfile")
                    || lower.contains("controlpath")
            }) { return true }
            // sftp -b 批处理文件内容没看过，先问。
            if verb == "sftp",
               shortFlagPresent(args, flags: ["b"],
                                valueLetters: ["B", "c", "D", "F", "i",
                                               "J", "l", "o", "P", "R",
                                               "S", "s"]) {
                return true
            }
            return shortFlagPresent(args, flags: ["S", "F"],
                                    valueLetters: ["o", "P", "i", "l", "c", "J"])
        case "tar":
            if args.contains(where: {
                $0 == "--to-command" || $0.hasPrefix("--to-command=")
                    || $0 == "--checkpoint-action"
                    || $0.hasPrefix("--checkpoint-action=")
                    || $0 == "--use-compress-program"
                    || $0.hasPrefix("--use-compress-program=")
                    || $0 == "--rsh-command" || $0.hasPrefix("--rsh-command=")
                    || $0 == "--info-script" || $0.hasPrefix("--info-script=")
                    || $0 == "--new-volume-script"
                    || $0.hasPrefix("--new-volume-script=")
                    || $0 == "--listed-incremental"
                    || $0.hasPrefix("--listed-incremental=")
                    || $0 == "--index-file" || $0.hasPrefix("--index-file=")
            }) { return true }
            return shortFlagPresent(
                args, flags: ["I", "F", "g"],
                valueLetters: ["f", "C", "T", "b", "L", "V", "K", "N", "X"])
        case "jq", "yq":
            if args.contains(where: {
                $0 == "--from-file" || $0.hasPrefix("--from-file=")
                    || $0 == "--library-path" || $0.hasPrefix("--library-path=")
                    || $0 == "--run-tests" || $0.hasPrefix("--run-tests=")
            }) { return true }
            // -L 库路径：include/import 的文件没看过，先问。
            return shortFlagPresent(args, flags: ["f", "L"],
                                    valueLetters: ["p", "o"])
        case "zip":
            return args.contains {
                $0 == "--test-command" || $0.hasPrefix("--test-command=")
            }
        case "ffmpeg":
            return args.contains {
                ["-filter_script", "-filter_complex_script",
                 "-lavfi"].contains($0)
            }
        case "tree":
            return args.contains {
                $0 == "--fromfile" || $0.hasPrefix("--fromfile=")
            }
        default:
            return false
        }
    }

    /// 环境变量钩子：赋值前缀和跨段 export 都算（effective pairs）。
    /// 配置文件/选项串/分页器这类没看过的东西，带了就不是只读证明。
    private static func envHookAsk(pairs: [(String, String)], verb: String,
                                   args: [String]) -> Bool {
        var values: [String: String] = [:]
        for (k, v) in pairs { values[k] = v }
        if values.isEmpty { return false }
        // 配置类变量 → 认它的动词
        let configEnv: [String: Set<String>] = [
            "RIPGREP_CONFIG_PATH": ["rg"],
            "BAT_PAGER": ["bat"], "BAT_CONFIG_PATH": ["bat"],
            "BAT_CONFIG_DIR": ["bat"],
            "UNZIPOPT": ["unzip"], "ZIPINFOOPT": ["unzip", "zipinfo"],
            "ZIPOPT": ["zip"],
            "CURL_HOME": ["curl"], "WGETRC": ["wget"],
            "GNUPGHOME": ["gpg", "gpg2"], "KUBECONFIG": ["kubectl"],
            "DOCKER_CONFIG": ["docker"],
            "NPM_CONFIG_USERCONFIG": ["npm", "npx"],
            "PIP_CONFIG_FILE": ["pip", "pip3", "python", "python3"],
            "OPENSSL_CONF": ["openssl"],
            "INPUTRC": ["bash", "read"],
            "LESSKEY": ["less", "more", "most", "git", "man", "bat"],
            "LESSKEYIN": ["less", "more", "most", "git", "man", "bat"],
            "LESSHISTFILE": ["less", "more", "most", "git", "man", "bat"],
            "GIT_PROXY_COMMAND": ["git"], "GIT_TEMPLATE_DIR": ["git"],
            "GIT_EXEC_PATH": ["git"],
            "GIT_ASKPASS": ["git", "ssh", "scp", "sftp"],
            "SSH_ASKPASS": ["ssh", "scp", "sftp", "git"],
            "MANROFFOPT": ["man"], "STRIP": ["install"],
            "GREP_OPTIONS": ["grep", "egrep", "fgrep"],
            "FZF_DEFAULT_OPTS": ["fzf"], "MAKEFLAGS": ["make", "gmake"],
            "PYTHONBREAKPOINT": ["python", "python3"],
            "RUBYLIB": ["ruby"], "NODE_PATH": ["node", "nodejs"],
            "LUA_PATH": ["lua"], "LUA_CPATH": ["lua"],
            "GH_CONFIG_DIR": ["gh"], "AWS_CONFIG_FILE": ["aws"],
            "AWS_SHARED_CREDENTIALS_FILE": ["aws"],
        ]
        for (key, verbs) in configEnv
        where values[key] != nil && verbs.contains(verb) {
            return true
        }
        // HOME / XDG 配置目录换了，git/curl/wget/ssh/bat/less/man
        // 读的配置（pager/fsmonitor/ProxyCommand/.curlrc…）就没看过。
        if values["HOME"] != nil || values["XDG_CONFIG_HOME"] != nil
            || values["XDG_DATA_HOME"] != nil {
            if ["git", "curl", "wget", "ssh", "scp", "sftp", "bat",
                "less", "man"].contains(verb) {
                return true
            }
        }
        // GIT_TRACE* 写文件（值是路径时），=1/=2 写 stderr 不算。
        if verb == "git" {
            for (key, value) in values where key.hasPrefix("GIT_TRACE") {
                if !["", "0", "1", "2", "true", "false"].contains(value) {
                    return true
                }
            }
        }
        // TMPDIR 改了临时文件落点：mktemp/sort/tar 等写临时文件的
        // 动词，落点证明不了在共享外就先问。
        if let tmpdir = values["TMPDIR"],
           ["mktemp", "sort", "tar", "rsync", "split", "csplit",
            "cp", "mv", "install"].contains(verb),
           !targetProvenOutside(tmpdir, cdSeen: true) {
            return true
        }
        // LESS 选项串里藏写/钩子选项：git/man/bat 也会调 less 当
        // 分页器，不只 less 本身。
        if ["less", "more", "most", "git", "man", "bat"].contains(verb),
           let less = values["LESS"] {
            for token in less.split(separator: " ").map(String.init) {
                if token.hasPrefix("+!") { return true }
                if let name = longOptionName(token),
                   ["log-file", "lesskey-src", "histfile"].contains(name)
                    || "log-file".hasPrefix(name) && name.count >= 3 {
                    return true
                }
                if token.hasPrefix("-"), !token.hasPrefix("--"), token.count > 1 {
                    let chars = Array(token.dropFirst())
                    var pos = 0
                    while pos < chars.count {
                        if ["o", "O", "k"].contains(chars[pos]) { return true }
                        if ["p", "x", "j", "z", "y", "b", "h"].contains(chars[pos]) {
                            break
                        }
                        pos += 1
                    }
                }
            }
        }
        // MANOPT 选项串里藏分页器/HTML 钩子
        if verb == "man", let manopt = values["MANOPT"] {
            for token in manopt.split(separator: " ").map(String.init) {
                if let name = longOptionName(token),
                   ["pager", "html", "config-file"].contains(name)
                    || (name.count >= 3
                        && ["pager", "html"].contains(where: {
                            $0.hasPrefix(name)
                        })) {
                    return true
                }
                if token.hasPrefix("-"), !token.hasPrefix("--"), token.count > 1 {
                    let chars = Array(token.dropFirst())
                    var pos = 0
                    while pos < chars.count {
                        if ["P", "H"].contains(chars[pos]) { return true }
                        if ["M", "m", "S", "s", "L", "e"].contains(chars[pos]) {
                            break
                        }
                        pos += 1
                    }
                }
            }
        }
        // history -w/-a 没给文件就写 HISTFILE / $HOME/.bash_history，
        // 这两个落点被赋值改过就证明不了。
        if verb == "history",
           shortFlagPresent(args, flags: ["w", "a"],
                            valueLetters: ["r", "n", "d", "s"]),
           positionalArgs(args, valueLetters: ["r", "n", "d", "s"],
                          valueLongOptions: []).isEmpty {
            if values["HISTFILE"] != nil || values["HOME"] != nil {
                return true
            }
        }
        return false
    }

    /// tar 是不是纯列目录：t 模式且没有 create/extract/append/update/
    /// catenate/--delete。参数里随便哪个 -..t.. 都算列目录是旧漏洞
    /// （--extract/--to-command 里都有 t）。
    private static func tarListOnly(args: [String]) -> Bool {
        var modes: Set<Character> = []
        var deleteMode = false
        let valueLetters: Set<Character> = ["f", "C", "T", "b", "L", "V",
                                            "K", "N", "g", "I", "F", "X"]
        var i = 0
        // 旧式无横杠 bundle：tar tf file / tar xvf file
        if let first = args.first, !first.hasPrefix("-"),
           first.count <= 12,
           first.allSatisfy({ $0.isLetter }),
           first.contains(where: { "cxtruA".contains($0) }) {
            for ch in first {
                if "cxtruA".contains(ch) { modes.insert(ch) }
                if valueLetters.contains(ch) { break }
            }
            i = 1
        }
        while i < args.count {
            let a = args[i]; i += 1
            if a == "--" { break }
            if let name = longOptionName(a) {
                switch name {
                case "list": modes.insert("t")
                case "extract", "get": modes.insert("x")
                case "create": modes.insert("c")
                case "append": modes.insert("r")
                case "update": modes.insert("u")
                case "catenate", "concatenate": modes.insert("A")
                case "delete": deleteMode = true
                default: break
                }
                if !a.contains("="), longValueOptionNames.contains(name) {
                    i += 1
                }
                continue
            }
            if a.hasPrefix("-"), a.count > 1 {
                let chars = Array(a.dropFirst())
                var pos = 0
                while pos < chars.count {
                    let ch = chars[pos]
                    if "cxtruA".contains(ch) { modes.insert(ch) }
                    if valueLetters.contains(ch) {
                        if pos == chars.count - 1 { i += 1 }
                        break
                    }
                    pos += 1
                }
            }
        }
        return modes.contains("t") && !deleteMode
            && modes.intersection(["c", "x", "r", "u", "A"]).isEmpty
    }

    /// find 破坏形态带不认识的谓词（-files0-from 这类从文件读根目录）：
    /// 根目录在哪证明不了，先问。已知谓词名单外的单横杠词都算不认识。
    private static func findUnknownPredicateAsk(args: [String]) -> Bool {
        let known: Set<String> = [
            "-H", "-L", "-P", "-D", "-O", "-maxdepth", "-mindepth", "-depth",
            "-mount", "-xdev", "-prune", "-ignore_readdir_race",
            "-noignore_readdir_race", "-daystart", "-follow", "-regextype",
            "-warn", "-nowarn", "-help", "-version", "-name", "-iname",
            "-path", "-ipath", "-lname", "-ilname", "-regex", "-iregex",
            "-wholename", "-iwholename", "-type", "-xtype", "-fstype",
            "-empty", "-executable", "-readable", "-writable", "-perm",
            "-user", "-group", "-nouser", "-nogroup", "-uid", "-gid",
            "-mtime", "-mmin", "-atime", "-amin", "-ctime", "-cmin",
            "-newer", "-anewer", "-cnewer", "-links", "-inum", "-samefile",
            "-size", "-sparse", "-context", "-quit", "-true", "-false",
            "-not", "-a", "-o", "-and", "-or", "-print", "-print0",
            "-printf", "-ls", "-delete", "-exec", "-execdir", "-ok",
            "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls", "-used",
        ]
        for a in args where a.hasPrefix("-") && a.count > 1 {
            if known.contains(a) { continue }
            // -newerXY 形（-newermt 等）
            if a.hasPrefix("-newer") && a.count == 8 { continue }
            return true
        }
        return false
    }

    /// awk 程序里的 print/printf 管道到命令：管道在花括号里面，
    /// 切段时会被当 shell 管道拆开，段内判定看不见，整条先扫。
    /// 合法管道在花括号外（awk {print} file | sort）不误伤。
    private static func awkPrintPipeHook(in command: String) -> Bool {
        guard let re = cachedRegex(#"\b(awk|gawk|mawk)\b"#) else { return false }
        // 预算：awk 出现成千上万次时逐个往后扫到尾是平方级，
        // 超预算 fail closed 先问，不硬扫。
        let awkMatches = re.matches(
            in: command, range: NSRange(command.startIndex..., in: command))
        if awkMatches.count > 32 { return true }
        var scanSteps = 0
        let chars = Array(command)
        var lastIndex = command.startIndex
        var lastOffset = 0
        for m in re.matches(in: command,
                            range: NSRange(command.startIndex..., in: command)) {
            guard let r = Range(m.range, in: command) else { continue }
            lastOffset += command.distance(from: lastIndex, to: r.upperBound)
            lastIndex = r.upperBound
            var idx = lastOffset
            var depth = 0
            var printSeen = false
            while idx < chars.count {
                scanSteps += 1
                if scanSteps > 300000 { return true }
                let ch = chars[idx]
                if ch == "{" { depth += 1; idx += 1; continue }
                if ch == "}" {
                    depth -= 1
                    if depth <= 0 { depth = 0; printSeen = false }
                    idx += 1; continue
                }
                if depth == 0, ch == ";" || ch == "\n" { break }
                if depth > 0 {
                    // print / printf 单词
                    if (ch == "p"),
                       idx + 5 <= chars.count,
                       String(chars[idx..<min(idx + 5, chars.count)]) == "print" {
                        printSeen = true
                    }
                    if ch == "|", printSeen {
                        let prev: Character? = idx > 0 ? chars[idx - 1] : nil
                        let next: Character? = idx + 1 < chars.count
                            ? chars[idx + 1] : nil
                        if prev != "|" && next != "|" { return true }
                    }
                    if ch == ";" { printSeen = false }
                }
                idx += 1
            }
        }
        return false
    }

    /// 把引号内的字符抹成空格（双引号里的 $(...) 和反引号是
    /// 真执行的代码，不抹）：echo 'rm() { x; }' 是打印文本，
    /// 不是函数定义。长度不变，位置不漂移。
    private static func maskingQuotedText(_ command: String) -> String {
        enum Frame {
            case code(parenDepth: Int, returnToDouble: Bool)
            case single
            case double
            case backtick(returnToDouble: Bool)
        }
        var stack: [Frame] = [.code(parenDepth: 0, returnToDouble: false)]
        var out: [Character] = []
        out.reserveCapacity(command.count)
        let chars = Array(command)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            switch stack[stack.count - 1] {
            case .single:
                out.append(" ")
                if ch == "'" { stack.removeLast() }
                i += 1
            case .double:
                if ch == "\\", i + 1 < chars.count {
                    out.append(" "); out.append(" ")
                    i += 2
                } else if ch == "$", i + 1 < chars.count,
                          chars[i + 1] == "(" {
                    out.append(ch); out.append("(")
                    stack.append(.code(parenDepth: 1,
                                       returnToDouble: true))
                    i += 2
                } else if ch == "`" {
                    out.append(ch)
                    stack.append(.backtick(returnToDouble: true))
                    i += 1
                } else {
                    out.append(" ")
                    if ch == "\"" { stack.removeLast() }
                    i += 1
                }
            case .backtick(let returnToDouble):
                if ch == "`" {
                    out.append(ch)
                    stack.removeLast()
                    _ = returnToDouble
                } else if ch == "'" {
                    out.append(" ")
                    stack.append(.single)
                } else if ch == "\"" {
                    out.append(" ")
                    stack.append(.double)
                } else {
                    out.append(ch)
                }
                i += 1
            case .code(let parenDepth, let returnToDouble):
                if ch == "\\", i + 1 < chars.count {
                    out.append(" "); out.append(" ")
                    i += 2
                } else if ch == "'" {
                    out.append(" ")
                    stack.append(.single)
                    i += 1
                } else if ch == "\"" {
                    out.append(" ")
                    stack.append(.double)
                    i += 1
                } else if ch == "`" {
                    out.append(ch)
                    stack.append(.backtick(returnToDouble: false))
                    i += 1
                } else if ch == "$", i + 1 < chars.count,
                          chars[i + 1] == "(" {
                    out.append(ch); out.append("(")
                    stack.append(.code(parenDepth: 1,
                                       returnToDouble: false))
                    i += 2
                } else if ch == "(", parenDepth > 0 {
                    out.append(ch)
                    stack[stack.count - 1] = .code(
                        parenDepth: parenDepth + 1,
                        returnToDouble: returnToDouble)
                    i += 1
                } else if ch == ")", parenDepth > 0 {
                    out.append(ch)
                    if parenDepth == 1 {
                        stack.removeLast()
                    } else {
                        stack[stack.count - 1] = .code(
                            parenDepth: parenDepth - 1,
                            returnToDouble: returnToDouble)
                    }
                    i += 1
                } else {
                    out.append(ch == "\n" ? " " : ch)
                    i += 1
                }
            }
        }
        return String(out)
    }

    /// 函数定义：重定义命令名（rm() { ...; }），后面的 rm 跑的就不是 rm。
    /// 入参是原始命令（带引号），先抹掉引号内文本再判。
    private static func functionDefinitionAsk(in command: String) -> Bool {
        // 不枚举前缀：! / time / case 模式后 / while 条件里，
        // 任何命令位的 name() 定义都先问。只排除紧贴词字/$/./-
        // 的（变量展开、路径、选项里的括号不是定义）。
        // 函数体可以是复合命令：{ }、( )、if/while/until/for/
        // select/case/[[ ]]/[ ]/time/! 开头都算。
        let body = #"(?:\{|\(|;|$|(?:if|while|until|for|select|case|time|!|\[\[|\[)(?=[\s;({]|$))"#
        let masked = maskingQuotedText(command)
        return firstMatch(
            [#"(?<![A-Za-z0-9_$/.-])(?:function\s+)?[A-Za-z_][A-Za-z0-9_-]*\s*\(\s*\)\s*"# + body,
             #"(?<![A-Za-z0-9_$/.-])function\s+[A-Za-z_][A-Za-z0-9_-]*\s*(?:\(\s*\))?\s*"# + body],
            in: masked) != nil
    }

    /// 大小写敏感的正则查找（-O 分页器和 -o 只匹配不能混）。
    private static func firstMatchCS(_ pattern: String,
                                     in text: String) -> String? {
        guard let re = cachedRegex(pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let m = re.firstMatch(in: text, options: [], range: range),
              let r = Range(m.range, in: text) else { return nil }
        return String(text[r])
    }

    /// sed 正则地址写/执行：/x/w 文件、1,/x/e 命令、\|x|w 文件、
    /// /x/w/文件。地址语法含正则地址和范围，不只数字/$。
    /// e 执行一律先问；w/W 落点证明在共享外才放行。
    private static func sedAddressWriteAsk(in command: String) -> Bool {
        // GNU 地址全语法：数字、$、/正则/、\%正则%、first~step，
        // 范围第二址还能是 +N / ~N 偏移。
        let addr1 = #"(?:/(?:\\.|[^/])*/|\\(.)(?:\\.|[^\\])*?\1|[0-9]+(?:~[0-9]+)?|\$)"#
        let addr2 = #"(?:\+[0-9]+|~[0-9]+|/(?:\\.|[^/])*/|\\(.)(?:\\.|[^\\])*?\2|[0-9]+(?:~[0-9]+)?|\$)"#
        let pattern = #"(?:^|[\s;{}])"# + addr1
            + #"(?:\s*,\s*"# + addr2 + #")?\s*!?\s*\{?\s*([wWe])(?:\s+(\S+)|/(\S+)|(?=$|[;\s}]))"#
        guard let re = cachedRegex(pattern) else { return false }
        let range = NSRange(command.startIndex..<command.endIndex,
                            in: command)
        for m in re.matches(in: command, options: [], range: range) {
            guard let full = Range(m.range, in: command),
                  let cmdRange = Range(m.range(at: 3), in: command)
            else { continue }
            // 同一段里 sed 在前面才算 sed 程序，普通文本不误伤。
            let prefix = String(command[..<full.lowerBound])
            let seg = prefix.split(whereSeparator: {
                $0 == ";" || $0 == "|" || $0 == "&"
            }).last.map(String.init) ?? prefix
            guard firstMatchCS(#"\bsed\b"#, in: seg) != nil else { continue }
            if command[cmdRange] == "e" { return true }
            var target: String? = nil
            if m.range(at: 4).location != NSNotFound,
               let r = Range(m.range(at: 4), in: command) {
                target = String(command[r])
            } else if m.range(at: 5).location != NSNotFound,
                      let r = Range(m.range(at: 5), in: command) {
                target = "/" + String(command[r])
            }
            guard let rawTarget = target else { return true }
            let cleaned = rawTarget.trimmingCharacters(
                in: CharacterSet(charactersIn: "});,"))
            if !targetProvenOutside(cleaned, cdSeen: true) { return true }
        }
        return false
    }

    /// 选项值收集（紧贴/空格/= 三形，长选项认缩写）：
    /// patch -d目录、csplit -f前缀、rsync --temp-dir 目录这类
    /// 写落点选项统一走这里判，不逐个拼法堵。
    private static func auditOptionValues(args: [String],
                                          letters: Set<Character>,
                                          longNames: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]; i += 1
            if a == "--" { break }
            if let name = longOptionName(a) {
                if !name.isEmpty,
                   longNames.contains(where: {
                       $0 == name || $0.hasPrefix(name)
                   }) {
                    if let eq = a.firstIndex(of: "=") {
                        out.append(String(a[a.index(after: eq)...]))
                    } else if i < args.count {
                        out.append(args[i]); i += 1
                    } else {
                        out.append("")
                    }
                }
                continue
            }
            if a.hasPrefix("-"), a.count > 1 {
                let chars = Array(a.dropFirst())
                for pos in chars.indices where letters.contains(chars[pos]) {
                    var rest = pos + 1 < chars.count
                        ? String(chars[(pos + 1)...]) : ""
                    if rest.hasPrefix("=") { rest = String(rest.dropFirst()) }
                    if !rest.isEmpty {
                        out.append(rest)
                    } else if i < args.count {
                        out.append(args[i]); i += 1
                    } else {
                        out.append("")
                    }
                    break
                }
            }
        }
        return out
    }

    /// [1183 三路盲审] 类规则先问：stdin 注入选项、短钩子旗标、
    /// 紧贴写落点、批处理/陷阱这类段内白名单看不见的形态，
    /// 在逐段判定前整条扫一遍。只证明得了只读/落点在共享外才放行。
    private static func audit1183ClassAsk(in command: String) -> Bool {
        if sedAddressWriteAsk(in: command) { return true }
        // awk 间接调用 @变量(...)：被调函数名在运行时才知道。
        if firstMatchCS(#"\b(awk|gawk|mawk)\b"#, in: command) != nil,
           firstMatchCS(#"@[A-Za-z_][A-Za-z0-9_]*\s*\("#,
                        in: command) != nil {
            return true
        }
        let segments = command.split(whereSeparator: {
            $0 == ";" || $0 == "|" || $0 == "&"
        }).map(String.init)
        for seg in segments {
            let tokens = failClosedTokens(seg)
            var i = 0
            var verb: String? = nil
            var args: [String] = []
            while i < tokens.count {
                let t = tokens[i]
                let base = (t as NSString).lastPathComponent.lowercased()
                if assignmentKey(t) != nil { i += 1; continue }
                if ["sudo", "command", "builtin", "env", "exec", "nice",
                    "stdbuf", "time", "nohup", "!", "(", "{", "then",
                    "do", "else", "if", "while", "until", "elif"]
                    .contains(base) {
                    i += 1
                    while i < tokens.count {
                        let o = tokens[i]
                        if assignmentKey(o) != nil { i += 1; continue }
                        guard o.hasPrefix("-"), o.count > 1 else { break }
                        if ["-u", "-g", "-h", "-p", "-C", "-T", "-D",
                            "-a", "-n", "--chdir", "--unset",
                            "--adjustment"].contains(o) {
                            i += 1
                        }
                        i += 1
                    }
                    continue
                }
                verb = base
                args = Array(tokens.dropFirst(i + 1))
                break
            }
            guard let verb = verb else { continue }
            switch verb {
            case "xargs":
                // stdin 会变成后面动词的参数，等于往动词里注入
                // 选项和目标（--output=共享、-delete、+!命令）。
                // 只有选项注入也写不了东西的纯读者放行。
                var j = 0
                let valueOpts: Set<String> = [
                    "-a", "-n", "-P", "-I", "-i", "-d", "-E", "-s",
                    "-L", "-l", "--arg-file", "--max-args",
                    "--max-procs", "--replace", "--delimiter",
                    "--eof", "--max-chars",
                ]
                while j < args.count {
                    let a = args[j]
                    if a == "--" { j += 1; break }
                    if let name = longOptionName(a) {
                        if !name.isEmpty, "arg-file".hasPrefix(name) {
                            return true
                        }
                        if valueOpts.contains(a) { j += 1 }
                        j += 1
                        continue
                    }
                    if a.hasPrefix("-"), a.count > 1 {
                        if a.hasPrefix("-a") { return true }
                        if valueOpts.contains(a) { j += 1 }
                        j += 1
                        continue
                    }
                    break
                }
                if j < args.count {
                    let fed = (args[j] as NSString)
                        .lastPathComponent.lowercased()
                    if !["echo", "cat", "ls"].contains(fed) { return true }
                }
            case "awk", "gawk", "mawk":
                // gawk 短钩子：-i include、-l load、-p profile、
                // -d dump、-o pretty-print、-E exec 文件。
                for a in args {
                    if a == "--" { break }
                    if a.hasPrefix("--") { continue }
                    guard a.hasPrefix("-"), a.count > 1 else { break }
                    for ch in a.dropFirst() {
                        if "ilpdoE".contains(ch) { return true }
                        if "FvfWe".contains(ch) { break }
                    }
                }
            case "jq", "yq":
                // -L 库路径（含组合形 -nL目录）：include 的文件没看过。
                for a in args {
                    if a == "--" { break }
                    if a.hasPrefix("--") { continue }
                    guard a.hasPrefix("-"), a.count > 1 else { break }
                    for ch in a.dropFirst() {
                        if ch == "L" { return true }
                        if ch == "f" { break }
                    }
                }
            case "file":
                // -C 编译 magic，在 magic 文件旁写 .mgc。
                for a in args {
                    if let name = longOptionName(a) {
                        if !name.isEmpty, "compile".hasPrefix(name) {
                            return true
                        }
                        continue
                    }
                    guard a.hasPrefix("-"), a.count > 1 else { continue }
                    for ch in a.dropFirst() {
                        if ch == "C" { return true }
                        if "mefFPS".contains(ch) { break }
                    }
                }
            case "patch":
                for value in auditOptionValues(
                    args: args, letters: ["d", "o", "r"],
                    longNames: ["directory", "output", "reject-file"])
                where !targetProvenOutside(value, cdSeen: true) {
                    return true
                }
            case "csplit":
                for value in auditOptionValues(
                    args: args, letters: ["f"], longNames: ["prefix"]) {
                    let dir = value.contains("/")
                        ? String(value[..<value.lastIndex(of: "/")!]) : ""
                    if dir.isEmpty
                        || !targetProvenOutside(dir, cdSeen: true) {
                        return true
                    }
                }
            case "cpio":
                for value in auditOptionValues(
                    args: args, letters: ["D", "O", "F"],
                    longNames: ["directory", "file"])
                where !targetProvenOutside(value, cdSeen: true) {
                    return true
                }
            case "rsync":
                for value in auditOptionValues(
                    args: args, letters: [],
                    longNames: ["temp-dir", "partial-dir", "backup-dir",
                                "log-file"])
                where !targetProvenOutside(value, cdSeen: true) {
                    return true
                }
            case "sort":
                for value in auditOptionValues(
                    args: args, letters: ["T"],
                    longNames: ["temporary-directory"])
                where !targetProvenOutside(value, cdSeen: true) {
                    return true
                }
            case "unzip":
                for value in auditOptionValues(
                    args: args, letters: ["d"], longNames: [])
                where !targetProvenOutside(value, cdSeen: true) {
                    return true
                }
            case "zip":
                for value in auditOptionValues(
                    args: args, letters: ["b"], longNames: [])
                where !targetProvenOutside(value, cdSeen: true) {
                    return true
                }
            case "sftp":
                for a in args {
                    guard a.hasPrefix("-"), !a.hasPrefix("--"),
                          a.count > 1 else { continue }
                    for ch in a.dropFirst() {
                        if ch == "b" { return true }
                        if "BcDFiJloPRsS".contains(ch) { break }
                    }
                }
            case "trap":
                // trap 的动作是字符串/程序名，证明不了无害就先问；
                // 纯 echo/printf/true 和信号名放行。
                let positional = args.filter { !$0.hasPrefix("-") }
                if let first = positional.first {
                    let signals: Set<String> = [
                        "EXIT", "ERR", "DEBUG", "RETURN", "INT", "TERM",
                        "HUP", "QUIT", "USR1", "USR2", "PIPE", "ALRM",
                        "CHLD", "CONT", "STOP", "TSTP", "-",
                    ]
                    let head = (first as NSString)
                        .lastPathComponent.lowercased()
                    if !signals.contains(first),
                       !["echo", "printf", "true", "false", ":"]
                        .contains(head) {
                        return true
                    }
                }
            case "git":
                // git grep -O分页器（含组合形 -nO程序）。
                if let grepIndex = args.firstIndex(of: "grep") {
                    for a in args.dropFirst(grepIndex + 1) {
                        if firstMatchCS(#"^-[a-zA-Z]*O"#, in: a) != nil {
                            return true
                        }
                        if let name = longOptionName(a), !name.isEmpty,
                           "open-files-in-pager".hasPrefix(name) {
                            return true
                        }
                    }
                }
            default:
                break
            }
        }
        return false
    }

    private static func failClosedHit(in command: String,
                                      cdSeen initialCdSeen: Bool = false,
                                      depth: Int = 0,
                                      originalForFunctionCheck: String? = nil)
        -> String? {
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

        // 整条先扫两种段内看不见的形态：函数定义重定义命令名、
        // awk 程序里 print 管道到命令（管道被切段拆开）。
        if depth == 0 {
            if functionDefinitionAsk(
                in: originalForFunctionCheck ?? command) {
                return "删改一起听数据"
            }
            if awkPrintPipeHook(in: command) { return "删改一起听数据" }
            if audit1183ClassAsk(in: command) { return "删改一起听数据" }
        }

        var cdSeen = initialCdSeen
        // 跨段赋值状态，和 cdSeen 一样往后带：
        // export HOME=共享; rm ~/x、GIT_WORK_TREE=共享; git restore、
        // LESS=-o共享; less x 都靠这张表，不只看赋值前缀。
        var envState: [String: String] = [:]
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
            // 控制关键字：do/then/else 后面跟的还是命令，剥掉继续判；
            // while/until/if/elif 后面的条件也是命令（while rm 共享 照样问）；
            // done/fi/esac 单独成段不执行东西（带写重定向除外）。
            while let head = tokens.first,
                  ["do", "then", "else", "while", "until", "if", "elif"]
                    .contains(head) {
                tokens = Array(tokens.dropFirst())
                while let inner = tokens.first,
                      ["(", "{", "!", "time", "nohup"].contains(inner) {
                    tokens = Array(tokens.dropFirst())
                }
            }
            guard !tokens.isEmpty else { continue }
            if ["done", "fi", "esac"].contains(tokens[0]) {
                let doneRedirects = redirectTargets(seg)
                if doneRedirects.contains(where: {
                    !targetProvenOutside($0, cdSeen: cdSeen)
                }) { return "删改一起听数据" }
                continue
            }
            // for/select 循环头：迭代值本身不执行东西（命令替换内层已判，
            // 密钥名走密钥层），循环体在后面的段里逐段判——
            // for i in {1..3}; do echo $i; done 放行，
            // 循环体 rm $i / rm 共享通配照样先问。
            if ["for", "select", "case"].contains(tokens[0]) {
                let headerRedirects = redirectTargets(seg)
                if headerRedirects.contains(where: {
                    !targetProvenOutside($0, cdSeen: cdSeen)
                }) { return "删改一起听数据" }
                continue
            }
            // 纯赋值段不执行东西（危险变量除外：它给后面的命令塞钩子），
            // 但要记进跨段状态，后面的命令按新值判。
            if tokens.allSatisfy({ assignmentKey($0) != nil }) {
                if tokens.contains(where: {
                    assignmentKey($0).map(isDangerousAssignmentKey) == true
                }) { return "删改一起听数据" }
                for t in tokens {
                    if let key = assignmentKey(t) {
                        envState[key] = String(t.dropFirst(key.count + 1))
                    }
                }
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
                        // env/sudo 长选项缩写：GNU 认唯一缩写，
                        // env --split-s=命令、env --chd=共享目录
                        // 和全形一样判，不只认精确拼法。
                        if t == "env" || t == "sudo",
                           let longName = longOptionName(o),
                           !longName.isEmpty {
                            let longValue: String? = o.firstIndex(of: "=")
                                .map { String(o[o.index(after: $0)...]) }
                            if t == "env",
                               "split-string".hasPrefix(longName) {
                                return "删改一起听数据"
                            }
                            if "chdir".hasPrefix(longName) {
                                let dest = longValue
                                    ?? (idx + 1 < tokens.count
                                        ? tokens[idx + 1] : "")
                                cdSeen = !(dest.hasPrefix("/")
                                    && !hasDynamicConstruct(dest)
                                    && literalProvenOutside(dest,
                                                            cdSeen: true)
                                    && lowerPath(dest) != "/var/minis")
                                idx += longValue == nil ? 2 : 1
                                continue
                            }
                            if t == "env" {
                                if "unset".hasPrefix(longName) {
                                    idx += longValue == nil ? 2 : 1
                                    continue
                                }
                                let knownLongs = [
                                    "ignore-environment", "null",
                                    "block-signal", "default-signal",
                                    "ignore-signal", "help", "version",
                                    "debug",
                                ]
                                let prefixHits = knownLongs.filter {
                                    $0.hasPrefix(longName)
                                }
                                if prefixHits.count == 1 {
                                    idx += 1
                                    continue
                                }
                                // 不认识/有歧义的 env 长选项证明不了
                                return "删改一起听数据"
                            }
                        }
                        // env -S 把整条命令塞在选项值里，证明不了就先问；
                        // 组合形 -iS命令 同样，S 不一定在第一位。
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
            // 有效赋值 = 跨段状态 + 本段前缀（前缀覆盖状态）
            var effectivePairs: [(String, String)] =
                envState.map { ($0.key, $0.value) }
            effectivePairs.append(contentsOf: assignmentPairs)
            let segRedirectsEarly = redirectTargets(seg)
            let segHasWriteRedirectEarly = segRedirectsEarly.contains {
                lowerPath($0) != "/dev/null"
            }
            // export/declare/local/readonly/typeset：记赋值进跨段状态，
            // 危险键和 export -f（导出函数）先问；无写重定向就放行。
            if ["export", "declare", "local", "readonly", "typeset"].contains(verb) {
                if args.contains(where: { a in
                    assignmentKey(a).map(isDangerousAssignmentKey) == true
                        || isDangerousAssignmentKey(a)
                }) { return "删改一起听数据" }
                if verb == "export",
                   shortFlagPresent(args, flags: ["f"], valueLetters: []) {
                    return "删改一起听数据"
                }
                for a in args {
                    if let key = assignmentKey(a) {
                        envState[key] = String(a.dropFirst(key.count + 1))
                    }
                }
                if !segHasWriteRedirectEarly { continue }
            }
            if verb == "unset" {
                for a in args where !a.hasPrefix("-") {
                    envState.removeValue(forKey: a)
                }
                if !segHasWriteRedirectEarly { continue }
            }
            // alias 重定义命令名 / hash -p 改命令查找 / enable -f 装内置：
            // 后面的同名命令跑的就不是原来那个，先问。
            if verb == "alias" {
                for a in args {
                    if let key = assignmentKey(a),
                       readOnlyVerbs.contains(key)
                        || mutatingVerbs.contains(key)
                        || interpreterVerbs.contains(key) {
                        return "删改一起听数据"
                    }
                }
            }
            if verb == "hash" {
                if shortFlagPresent(args, flags: ["p", "d"], valueLetters: ["t"])
                    || args.contains(where: { assignmentKey($0) != nil }) {
                    return "删改一起听数据"
                }
            }
            if verb == "enable",
               shortFlagPresent(args, flags: ["f"], valueLetters: []) {
                return "删改一起听数据"
            }
            // 环境钩子 / 执行钩子 / 脚本配置文件 / 未知长选项：类规则先问，
            // 不等只读白名单放行。
            if envHookAsk(pairs: effectivePairs, verb: verb, args: args) {
                return "删改一起听数据"
            }
            if hookFormAsk(verb: verb, args: args) {
                return "删改一起听数据"
            }
            if unknownLongOptionAsk(verb: verb, args: args) {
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
                effectivePairs.last(where: { $0.0 == key })?.1
            }
            if let home = assignmentValue("HOME"),
               !targetProvenOutside(home, cdSeen: true) {
                // 紧贴形也算用 HOME：>~/notes、-o~/notes、=~/notes，
                // 不只独立 token 以 ~/ 开头。
                let usesHome = seg.contains("~/") || seg.contains("=~")
                    || args.contains {
                        $0.hasPrefix("~/") || $0 == "~"
                            || $0.contains("$HOME")
                            || $0.contains("${HOME}")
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
                // 全局长选项只认已知安全名单，缩写/未知先问
                // （git --git-d=共享 status、git --paginate log 都不算只读证明）
                let gitGlobalSafe: Set<String> = [
                    "git-dir", "work-tree", "namespace", "super-prefix",
                    "no-pager", "literal-pathspecs", "glob-pathspecs",
                    "noglob-pathspecs", "icase-pathspecs", "attr-source",
                    "html-path", "man-path", "info-path", "version", "help",
                    "bare", "no-replace-objects", "no-optional-locks",
                ]
                while j < args.count {
                    let a = args[j]
                    if let name = longOptionName(a),
                       !gitGlobalSafe.contains(name),
                       !["config-env", "exec-path"].contains(name) {
                        return "删改一起听数据"
                    }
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
                // --output 落盘、--ext-diff/--textconv 跑外部程序、
                // grep -O<命令> 用外部程序打开文件，都不是只读。
                // 未知/缩写长选项（git log --out=共享）同样先问。
                let gitSafeLong: Set<String> = [
                    "oneline", "porcelain", "short", "branch", "all",
                    "remotes", "verbose", "list", "show-current", "decorate",
                    "graph", "stat", "name-only", "name-status", "patch",
                    "max-count", "since", "until", "author", "grep",
                    "format", "pretty", "date", "color", "colour", "no-color",
                    "word-diff", "cached", "staged", "merge", "ours",
                    "theirs", "ignore-case", "fixed-strings",
                    "extended-regexp", "basic-regexp", "perl-regexp",
                    "line-number", "count", "files-with-matches",
                    "files-without-match", "invert-match", "recursive",
                    "no-index", "follow", "first-parent", "merges",
                    "no-merges", "reverse", "skip", "abbrev-commit",
                    "full-history", "simplify-merges", "dense", "sparse",
                    "cherry-pick", "left-right", "boundary", "topo-order",
                    "date-order", "author-date-order", "source", "all-match",
                    "show-function", "function-context", "unified",
                    "inter-hunk-context", "ignore-all-space",
                    "ignore-space-change", "ignore-blank-lines",
                    "ignore-cr-at-eol", "minimal", "patience", "histogram",
                    "myers", "indent-heuristic", "no-indent-heuristic",
                    "check", "summary", "binary", "full-index", "abbrev",
                    "src-prefix", "dst-prefix", "line-prefix", "relative",
                    "no-relative", "submodule", "ignore-submodules",
                    "help", "version", "no-patch", "raw", "numstat",
                    "shortstat", "compact-summary", "find-renames",
                    "find-copies", "find-copies-harder", "break-rewrites",
                    "irreversible-delete", "pickaxe-regex", "pickaxe-all",
                    "max-parents", "min-parents", "no-min-parents",
                    "no-max-parents", "ancestry-path", "simplify-by-decoration",
                    "show-linear-break", "parents", "children", "left-only",
                    "right-only", "cherry", "cherry-mark", "cherry-pick",
                    "reflog", "single-worktree", "ignore-missing",
                    "bisect", "stdin", "quiet", "silent", "untracked-files",
                    "ignored", "ignore-submodules", "column", "ahead-behind",
                    "no-ahead-behind", "renames", "no-renames", "find-object",
                    "diff-filter", "max-depth", "threads", "open-files-in-pager",
                    "no-textconv", "no-ext-diff", "text", "word-regexp",
                    "show-name", "full-name", "name-rev", "tags", "heads",
                    "verify", "short", "symbolic", "symbolic-full-name",
                    "abbrev-ref", "git-dir", "git-common-dir", "show-toplevel",
                    "show-prefix", "show-cdup", "is-inside-work-tree",
                    "is-inside-git-dir", "is-bare-repository",
                    "is-shallow-repository", "resolve-git-dir",
                    "git-path", "shared-index-path", "absolute-git-dir",
                    "show-superproject-working-tree", "show-object-format",
                    "show-ref-format", "local-env-vars", "path-format",
                    "batch-check", "batch-all-objects", "unordered",
                    "buffer", "follow-symlinks", "no-follow-symlinks",
                    "eol", "debug", "stage", "deleted", "modified", "others",
                    "cached", "killed", "exclude-per-directory",
                    "exclude-from", "exclude", "full-name", "recurse-submodules",
                    "abbrev", "deduplicate", "sparse", "format", "object-only",
                    "batch", "batch-command", "batch-check", "output",
                ]
                // 钩子（外部程序）和未知/缩写长选项直接先问，
                // 不靠落点证明；--output 精确形走目标判定。
                var gitHookArg = rest.contains {
                    $0 == "--ext-diff" || $0 == "--textconv"
                        || $0 == "--open-files-in-pager"
                        || $0.hasPrefix("--open-files-in-pager=")
                }
                if sub == "grep",
                   rest.contains(where: { $0 == "-O" || $0.hasPrefix("-O") }) {
                    gitHookArg = true
                }
                if gitHookArg { return "删改一起听数据" }
                var gitWriteArg = rest.contains {
                    $0 == "--output" || $0.hasPrefix("--output=")
                }
                if true {
                    var ri = 0
                    while ri < rest.count {
                        let a = rest[ri]; ri += 1
                        if a == "--" { break }
                        if let name = longOptionName(a) {
                            // open-files-in-pager 已在上面判钩子，
                            // 这里只查未知/缩写
                            if name == "open-files-in-pager" {
                                return "删改一起听数据"
                            }
                            if !gitSafeLong.contains(name) {
                                return "删改一起听数据"
                            }
                            if !a.contains("="),
                               longValueOptionNames.contains(name)
                                || ["format", "pretty", "date", "author",
                                    "grep", "since", "until", "max-count",
                                    "skip", "unified", "abbrev", "src-prefix",
                                    "dst-prefix", "line-prefix", "submodule",
                                    "ignore-submodules", "column",
                                    "untracked-files", "ignored",
                                    "diff-filter", "max-depth", "threads",
                                    "exclude-per-directory", "exclude-from",
                                    "exclude", "path-format", "git-path",
                                    "resolve-git-dir", "batch-check",
                                    "object-only", "find-renames",
                                    "find-copies", "break-rewrites",
                                    "max-parents", "min-parents",
                                    "show-linear-break", "decorate",
                                    "word-diff", "color", "colour"].contains(name) {
                                ri += 1
                            }
                            continue
                        }
                        if a.hasPrefix("-"), a.count > 1 {
                            // git 子命令带值短选项的值不是长选项
                            let gitValueLetters: Set<Character> =
                                ["n", "U", "S", "G", "L", "O", "m", "F",
                                 "e", "f", "A", "B", "C", "c"]
                            let chars = Array(a.dropFirst())
                            var pos = 0
                            while pos < chars.count {
                                if gitValueLetters.contains(chars[pos]) {
                                    if pos == chars.count - 1 { ri += 1 }
                                    break
                                }
                                pos += 1
                            }
                        }
                    }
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
            if verb == "tar", tarListOnly(args: args),
               !hasWriteRedirect { continue }
            if verb == "find" || verb == "fd" {
                let destructive = (verb == "fd" && fdExecForm(args))
                    || args.contains(where: {
                        ["-delete", "-exec", "-execdir", "-ok", "-okdir",
                         "-fprint", "-fprint0", "-fprintf", "-fls"].contains($0)
                    })
                if destructive, verb == "find",
                   findUnknownPredicateAsk(args: args) {
                    return "删改一起听数据"
                }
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
                // sed 只打印；w/W/e 写/执行命令（含 s/a/b/w/路径紧贴形）
                // 不是只读，程序文本逐个查（-e/--expression/位置程序）
                let sedPrograms = programTexts(verb: verb, args: args)
                let sedWriteProgram = sedPrograms.contains { program in
                    let flags = sedSubstitutionFlags(in: program)
                    if flags.write || flags.execute { return true }
                    return firstMatch(
                        [#"(^|[;{}]\s*)(?:/(?:\\.|[^/])*/|\\[^A-Za-z0-9\s](?:\\.|[^\\]){0,128}?[^A-Za-z0-9\s]|[0-9]+(?:~[0-9]+)?|\$)?(?:\s*,\s*(?:\+[0-9]+|~[0-9]+|/(?:\\.|[^/])*/|\\[^A-Za-z0-9\s](?:\\.|[^\\]){0,128}?[^A-Za-z0-9\s]|[0-9]+(?:~[0-9]+)?|\$))?\s*!?\s*\{?\s*[wWe](\s|/|$)"#],
                        in: program) != nil
                } || firstMatch(
                    [#"(?:^|\s)(?:/(?:\\.|[^/])*/|\\[^A-Za-z0-9\s](?:\\.|[^\\]){0,128}?[^A-Za-z0-9\s]|[0-9]+(?:~[0-9]+)?|\$)?(?:\s*,\s*(?:\+[0-9]+|~[0-9]+|/(?:\\.|[^/])*/|\\[^A-Za-z0-9\s](?:\\.|[^\\]){0,128}?[^A-Za-z0-9\s]|[0-9]+(?:~[0-9]+)?|\$))?\s*!?\s*\{?\s*[wW](?:\s+|/)\S"#],
                    in: seg) != nil
                if !sedWriteProgram {
                    continue
                }
            }

            // 解释器：内联代码/stdin 脚本证明不了就先问；
            // 纯打印/算术的平凡代码放行，跑字面脚本文件且目标在共享外放行。
            if interpreterVerbs.contains(verb) {
                // 内联旗标逐字母扫组合形：python3 -Ic代码、
                // perl -we代码 / -wne代码、php -R代码、ruby -pe代码，
                // 内联字母不一定在第一位。带值字母（perl -Fpin 的 F、
                // -M 模块、ruby -r 模块、-I 目录、php -d 配置）后面的
                // 整段是值，值里面的字母不算循环/内联旗标。
                var loopOrInPlaceFlag = false
                let loopLetters: Set<Character> =
                    ["perl", "ruby"].contains(verb) ? ["n", "p", "i"] : []
                let inlineLetters: Set<Character>
                let valueLetters: Set<Character>
                switch verb {
                case "python", "python3":
                    inlineLetters = ["c"]; valueLetters = ["m", "W", "X"]
                case "node", "nodejs", "deno", "bun":
                    inlineLetters = ["e", "p"]; valueLetters = ["r"]
                case "ruby":
                    inlineLetters = ["e"]
                    valueLetters = ["r", "I", "K", "C", "F", "E", "W", "T"]
                case "perl":
                    inlineLetters = ["e", "E"]
                    // -D 后面整段是调试字母（-Dpi 的 p/i 不是循环/原地）
                    valueLetters = ["M", "m", "I", "x", "F", "D"]
                case "php":
                    inlineLetters = ["r", "R", "B", "E", "F"]
                    valueLetters = ["d", "c", "f", "z"]
                case "lua", "osascript":
                    inlineLetters = ["e"]; valueLetters = ["l"]
                default:
                    inlineLetters = ["c"]; valueLetters = ["o"]
                }
                var inlineFlagPresent = false
                var codeParts: [String] = []
                var positionals: [String] = []
                var heredocToken: String? = nil
                var heredocDelimiter = ""
                var preloadOrConfigHook = false
                var unknownLongHook = false
                var chdirUnproven = false
                let longValueNames: Set<String> = [
                    "require", "import", "loader", "experimental-loader",
                    "input-type", "conditions", "config", "import-map",
                    "lock", "seed", "preload", "disable", "enable",
                    "external-encoding", "internal-encoding",
                    "check-hash-based-pycs", "php-ini", "define", "file",
                    "language", "rcfile", "init-file", "cwd",
                    "max-old-space-size", "outfile", "outdir", "output",
                    "target", "format", "minify", "sourcemap", "external",
                    "define", "env", "port", "hostname",
                ]
                let longSafeNames: Set<String> = [
                    "help", "version", "verbose", "quiet", "isolated",
                    "ignore-environment", "no-user-site",
                    "dont-write-bytecode", "check-hash-based-pycs",
                    "eval", "print", "require", "import", "loader",
                    "experimental-loader", "input-type", "conditions",
                    "enable-source-maps", "trace-warnings", "no-warnings",
                    "max-old-space-size", "config", "import-map", "lock",
                    "allow-all", "allow-read", "allow-write", "allow-net",
                    "allow-env", "allow-run", "allow-sys", "allow-ffi",
                    "allow-hrtime", "unstable", "check", "no-check",
                    "reload", "cached-only", "vendor", "node-modules-dir",
                    "seed", "coverage", "preload", "smol", "debug",
                    "warnings", "disable", "enable", "disable-gems",
                    "enable-gems", "frozen-string-literal",
                    "external-encoding", "internal-encoding", "copyright",
                    "taint", "syntax-check", "interactive", "modules",
                    "info", "php-ini", "define", "file", "run", "language",
                    "login", "restricted", "xtrace", "errexit", "nounset",
                    "pipefail", "rcfile", "init-file", "norc", "noprofile",
                    "posix", "cwd", "outfile", "outdir", "output", "target",
                    "format", "minify", "sourcemap", "external", "env",
                    "port", "hostname", "watch", "hot", "inspect",
                    "inspect-brk", "preserve-symlinks", "experimental-vm-modules",
                ]
                var ai = 0
                while ai < args.count {
                    let a = args[ai]; ai += 1
                    if a.contains("<<") {
                        heredocToken = a
                        if a == "<<" || a == "<<-" {
                            if ai < args.count {
                                heredocDelimiter = args[ai]; ai += 1
                            }
                        } else if let range = a.range(of: "<<") {
                            heredocDelimiter = String(a[range.upperBound...])
                            if heredocDelimiter.hasPrefix("-") {
                                heredocDelimiter = String(
                                    heredocDelimiter.dropFirst())
                            }
                        }
                        continue
                    }
                    if a == "--" {
                        while ai < args.count {
                            positionals.append(args[ai])
                            codeParts.append(args[ai])
                            ai += 1
                        }
                        break
                    }
                    if let name = longOptionName(a) {
                        var value: String? = nil
                        if let eq = a.firstIndex(of: "=") {
                            value = String(a[a.index(after: eq)...])
                        } else if longValueNames.contains(name), ai < args.count {
                            value = args[ai]; ai += 1
                        }
                        if ["eval", "print", "run"].contains(name),
                           verb != "deno" && verb != "bun" || name != "run" {
                            inlineFlagPresent = true
                            if let value = value { codeParts.append(value) }
                        }
                        if ["require", "import", "loader",
                            "experimental-loader", "preload"].contains(name),
                           let value = value, value.contains("/") {
                            preloadOrConfigHook = true
                        }
                        if ["php-ini", "config", "rcfile",
                            "init-file"].contains(name) {
                            preloadOrConfigHook = true
                        }
                        if name == "cwd", let value = value,
                           !targetProvenOutside(value, cdSeen: true) {
                            chdirUnproven = true
                        }
                        if !longSafeNames.contains(name) {
                            unknownLongHook = true
                        }
                        continue
                    }
                    if a.hasPrefix("-"), a.count > 1 {
                        let chars = Array(a.dropFirst())
                        var pos = 0
                        while pos < chars.count {
                            let ch = chars[pos]
                            if loopLetters.contains(ch) {
                                loopOrInPlaceFlag = true
                            }
                            if inlineLetters.contains(ch) {
                                inlineFlagPresent = true
                                let rest = pos + 1 < chars.count
                                    ? String(chars[(pos + 1)...]) : ""
                                if rest.isEmpty {
                                    if ai < args.count {
                                        codeParts.append(args[ai]); ai += 1
                                    }
                                } else {
                                    codeParts.append(rest)
                                }
                                break
                            }
                            if valueLetters.contains(ch) {
                                var value = pos + 1 < chars.count
                                    ? String(chars[(pos + 1)...]) : ""
                                if value.hasPrefix("=") {
                                    value = String(value.dropFirst())
                                }
                                if value.isEmpty, ai < args.count {
                                    value = args[ai]; ai += 1
                                }
                                // 预加载模块带路径 / php 配置文件：
                                // 平凡打印后面藏着没看过的代码，先问。
                                // -Mstrict / -rjson / -Ilib 这类简单名放行。
                                if ["M", "m", "r", "l"].contains(ch),
                                   verb != "php", value.contains("/") {
                                    preloadOrConfigHook = true
                                }
                                if verb == "php", ch == "c" {
                                    preloadOrConfigHook = true
                                }
                                if verb == "php", ch == "f" {
                                    positionals.append(value)
                                }
                                if (verb == "ruby" && ch == "C")
                                    || (verb == "perl" && ch == "x") {
                                    if !targetProvenOutside(value, cdSeen: true) {
                                        chdirUnproven = true
                                    }
                                }
                                break
                            }
                            pos += 1
                        }
                        continue
                    }
                    if a == "-" {
                        inlineFlagPresent = true
                        continue
                    }
                    if (verb == "deno" || verb == "bun"), a == "eval",
                       positionals.isEmpty {
                        inlineFlagPresent = true
                        if ai < args.count {
                            codeParts.append(args[ai]); ai += 1
                        }
                        continue
                    }
                    positionals.append(a)
                    codeParts.append(a)
                }
                let isInline = inlineFlagPresent
                    || heredocToken != nil
                    || (["perl", "ruby"].contains(verb)
                        && args.contains(where: { $0.hasPrefix("-i") }))
                if preloadOrConfigHook {
                    return "删改一起听数据"
                }
                if isInline {
                    if unknownLongHook { return "删改一起听数据" }
                    // heredoc 正文在后续段里（换行已被规范化成 ;）：
                    // 把定界符之前的段拼回来一起判，正文里藏写动作
                    // 或一起听提及就不是平凡代码。
                    if heredocToken != nil {
                        var body: [String] = []
                        for later in segments.dropFirst(segIndex + 1) {
                            let piece = later.trimmingCharacters(in: .whitespaces)
                            if !heredocDelimiter.isEmpty,
                               piece == heredocDelimiter { break }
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
                // -m 模块执行：组合旗标也认（python3 -Im/-um/-Bm pip），
                // m 是带值字母，模块名紧贴或占下一个 token。
                // pip install --target 共享、venv 共享这类落点走目标判定；
                // zipfile -l 只列目录放行。
                var moduleName: String? = nil
                var moduleRest: [String] = []
                if ["python", "python3"].contains(verb) {
                    var mi = 0
                    while mi < args.count {
                        let a = args[mi]; mi += 1
                        if a == "--" { break }
                        guard a.hasPrefix("-"), !a.hasPrefix("--"),
                              a.count > 1 else { continue }
                        let chars = Array(a.dropFirst())
                        var pos = 0
                        var found = false
                        while pos < chars.count {
                            let ch = chars[pos]
                            if ch == "m" {
                                let rest = pos + 1 < chars.count
                                    ? String(chars[(pos + 1)...]) : ""
                                if rest.isEmpty {
                                    if mi < args.count {
                                        moduleName = args[mi]
                                        moduleRest = Array(args.dropFirst(mi + 1))
                                    }
                                } else {
                                    moduleName = rest
                                    moduleRest = Array(args.dropFirst(mi))
                                }
                                found = true
                                break
                            }
                            if ["W", "X"].contains(ch) {
                                if pos == chars.count - 1 { mi += 1 }
                                break
                            }
                            if ch == "c" { break }
                            pos += 1
                        }
                        if found { break }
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
                // deno compile / bun build 的输出文件落点也要证明
                var oi = 0
                while oi < args.count {
                    let a = args[oi]; oi += 1
                    if let name = longOptionName(a),
                       ["outfile", "outdir", "output"].contains(name) {
                        var value: String? = nil
                        if let eq = a.firstIndex(of: "=") {
                            value = String(a[a.index(after: eq)...])
                        } else if oi < args.count {
                            value = args[oi]; oi += 1
                        }
                        if let value = value,
                           !targetProvenOutside(value, cdSeen: cdSeen) {
                            return "删改一起听数据"
                        }
                    }
                }
                // 跑脚本文件：脚本路径动态、在共享内、或 cd 后相对路径就先问。
                // 位置参数已跳过带值选项的值（perl -I lib script.pl）。
                var scriptPositionals = positionals
                if (verb == "deno" || verb == "bun"),
                   let first = scriptPositionals.first,
                   ["run", "test", "check", "compile", "bundle", "task",
                    "build"].contains(first) {
                    scriptPositionals = Array(scriptPositionals.dropFirst())
                }
                for t in redirects where lowerPath(t) != "/dev/null" {
                    if !targetProvenOutside(t, cdSeen: cdSeen) {
                        return "删改一起听数据"
                    }
                }
                if let script = scriptPositionals.first {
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
                    if (cdSeen || chdirUnproven), !script.hasPrefix("/") {
                        return "删改一起听数据"
                    }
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
                           || $0 == "-P" || $0.hasPrefix("-P")
                           || $0 == "--directory-prefix"
                           || $0.hasPrefix("--directory-prefix=")
                   }) { return "删改一起听数据" }
                if verb == "curl",
                   shortFlagPresent(
                       args, flags: ["O", "J"],
                       valueLetters: ["o", "H", "X", "u", "A", "e", "d",
                                      "m", "K", "c", "D", "b", "E", "F",
                                      "T", "x", "C", "w", "y", "Y", "z", "t"])
                    || args.contains(where: {
                        ["--remote-name", "--remote-name-all",
                         "--remote-header-name"].contains($0)
                    }) {
                    return "删改一起听数据"
                }
                if verb == "unzip",
                   !shortFlagPresent(args, flags: ["d"], valueLetters: ["x", "P"]) {
                    return "删改一起听数据"
                }
                if verb == "tar",
                   shortFlagPresent(
                       args, flags: ["x"],
                       valueLetters: ["f", "C", "T", "b", "L", "V", "K",
                                      "N", "g", "I", "F", "X"])
                    || args.contains("--extract") || args.contains("--get"),
                   !shortFlagPresent(
                       args, flags: ["C"],
                       valueLetters: ["f", "T", "b", "L", "V", "K", "N",
                                      "g", "I", "F", "X"]),
                   !args.contains(where: {
                       $0 == "--directory" || $0.hasPrefix("--directory=")
                   }) { return "删改一起听数据" }
                // file -C 把编译好的 magic 写进当前目录
                if verb == "file",
                   shortFlagPresent(args, flags: ["C"],
                                    valueLetters: ["m", "e", "f", "F", "P", "S"])
                    || args.contains("--compile") {
                    return "删改一起听数据"
                }
                // split 没给输出前缀就写当前目录的 xaa/xab…
                if verb == "split" || verb == "csplit" {
                    let splitPositionals = positionalArgs(
                        args, valueLetters: ["b", "l", "n", "a"],
                        valueLongOptions: ["--bytes", "--lines", "--number",
                                           "--suffix-length",
                                           "--additional-suffix", "--filter"])
                    if splitPositionals.count < 2 {
                        return "删改一起听数据"
                    }
                }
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
            #"\bsed\b[^;|&]{0,256}\s-[a-zA-Z]*i\b"#,
            // perl 带值字母（-Dpi 的 D、-Fpin 的 F）后面整段是值，
            // 值里的 i 不是原地编辑。
            #"\bperl\b[^;|&]{0,256}\s-(?![DFMmIx])[a-zA-Z]*i\b"#,
            #"\b(sed|perl)\b[^;|&]{0,256}--in-place"#,
            #"\bperl\s+-pi"#,
            // sed 写文件/执行命令：w file、e cmd、s/a/b/w file 都算写，
            // sed -n p 只打印不算（-e 的 e 前面是 -，不在这条里）
            #"\bsed\b[^;|&]{0,256}(?:^|\s)(?:/(?:\\.|[^/])*/|\\[^A-Za-z0-9\s](?:\\.|[^\\]){0,128}?[^A-Za-z0-9\s]|[0-9]+(?:~[0-9]+)?|\$)?(?:\s*,\s*(?:\+[0-9]+|~[0-9]+|/(?:\\.|[^/])*/|\\[^A-Za-z0-9\s](?:\\.|[^\\]){0,128}?[^A-Za-z0-9\s]|[0-9]+(?:~[0-9]+)?|\$))?\s*!?\s*\{?\s*[wWe]\s+\S"#,
            #"\bsed\b[^;|&]{0,256}s(.)[^;|&]{0,256}\1[^;|&]{0,256}\1[0-9gpiImM]*[wWe][0-9gpiImM]*(?:\b|/)"#,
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
            #"\bsed\b[^;|&]{0,256}(?:^|\s)(?:/(?:\\.|[^/])*/|\\[^A-Za-z0-9\s](?:\\.|[^\\]){0,128}?[^A-Za-z0-9\s]|[0-9]+(?:~[0-9]+)?|\$)?(?:\s*,\s*(?:\+[0-9]+|~[0-9]+|/(?:\\.|[^/])*/|\\[^A-Za-z0-9\s](?:\\.|[^\\]){0,128}?[^A-Za-z0-9\s]|[0-9]+(?:~[0-9]+)?|\$))?\s*!?\s*\{?\s*[wWe]/\S"#,
            // 只读动词的写形态：sort -o、yq/jq -i、tree -o
            #"\b(sort|tree)\b[^;|&]{0,256}(\s-[a-zA-Z]*o\b|\s-o\S|--output)"#,
            #"\b(yq|jq)\b[^;|&]{0,256}(\s-[a-zA-Z]*i\b|\s-i\S|--in-?place)"#,
        ]
    /// 写语义正则只编译一次：每段重编二十来条是纯浪费。
    private static let mutatingRegexes: [NSRegularExpression] =
        mutatingPatterns.compactMap {
            cachedRegex($0, options: [.caseInsensitive])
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

    private static func dangerHit(in command: String,
                                  original: String) -> String? {
        if let hit = togetherDataMutationHit(in: command,
                                             original: original) {
            return hit
        }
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
        guard let re = cachedRegex(#"\brm\s+-[a-zA-Z]+\s+(.+)$"#) else { return false }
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


    // MARK: - 正则缓存

    /// 编译好的正则按 pattern+options 缓存：firstMatch 以前每调一次
    /// 编译一次，成千上万 token 时编译本身就是平方级浪费。
    /// 缓存封顶，动态拼出来的 pattern 超了就不存，不无界涨。
    private static var regexCache: [String: NSRegularExpression] = [:]
    private static let regexCacheLock = NSLock()

    private static func cachedRegex(_ pattern: String,
                                    options: NSRegularExpression.Options = [])
        -> NSRegularExpression? {
        let key = pattern + "\u{1}" + String(options.rawValue)
        regexCacheLock.lock()
        let hit = regexCache[key]
        regexCacheLock.unlock()
        if let hit = hit { return hit }
        guard let re = try? NSRegularExpression(pattern: pattern, options: options)
        else { return nil }
        regexCacheLock.lock()
        if regexCache.count < 1024 { regexCache[key] = re }
        regexCacheLock.unlock()
        return re
    }

    /// glob 是否能匹配密钥名的结果按 basename 缓存：
    /// `cat *.txt` 重复两万次只算一次，不逐 token 编译+扫 25 个名字。
    private static var globSecretCache: [String: Bool] = [:]

    // MARK: - 正则小工具

    private static func firstMatch(_ patterns: [String], in text: String) -> String? {
        for p in patterns {
            guard let re = cachedRegex(p, options: [.caseInsensitive]) else { continue }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if let m = re.firstMatch(in: text, options: [], range: range),
               let r = Range(m.range, in: text) {
                return String(text[r]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private static func replaceAll(_ pattern: String, in text: String, template: String) -> String {
        guard let re = cachedRegex(pattern, options: [.caseInsensitive]) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return re.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}
