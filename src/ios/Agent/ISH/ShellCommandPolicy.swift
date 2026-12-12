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

    /// 密钥类文件的特征。命中这些名字再配一个「会读出内容」的命令，就是不许。
    private static let secretNamePatterns: [String] = [
        // [P1] 结尾也不能只认空白和重定向：`echo $(cat .env)` 里 .env 后面
        // 紧跟的是右括号，以前这条正则不命中，命令替换就绕过去了。
        #"(^|[/\s(\[{=:,])\.env(\.[\w-]+)?($|[\s;|&>*?\[)}`])"#,   // .env / .env.local / .env* / open(".env") / $(cat .env) / `cat .env`
        #"\.pem($|[\s;|&>])"#,
        #"\.key($|[\s;|&>])"#,
        #"\.p12($|[\s;|&>])"#,
        #"\.pfx($|[\s;|&>])"#,
        #"\.keystore($|[\s;|&>])"#,
        #"(^|[/\s])id_(rsa|dsa|ecdsa|ed25519)($|[\s;|&>])"#,
        #"(^|[/\s])\.netrc($|[\s;|&>])"#,
        #"credentials\.json"#,
        #"\.aws/credentials"#,
        #"\.ssh/id_"#,
        #"mobileprovision"#,
        #"(^|[/\s(\[{=:,])secrets?\.(ya?ml|json|toml)($|[\s;|&>*?\[])"#,
        // [A-07] 下面这些位置也都放着明文凭据，别等 cat 出来才想起来。
        #"etc/shadow"#,
        #"\.config/gh/hosts\.ya?ml"#,
        #"\.docker/config\.json"#,
        #"(^|[/\s])\.npmrc($|[\s;|&>])"#,
        #"\.kube/config"#,
        #"\.git-credentials"#,
    ]

    /// 会读出文件内容的命令（没有的话，`rm .env` 这种清理动作不该被密钥规则挡）。
    private static let readCommandPatterns: [String] = [
        #"\b(cat|bat|less|more|head|tail|strings|xxd|od|hexdump|nl|tac)\b"#,
        #"\b(grep|rg|ag|awk|sed|cut|sort|uniq)\b"#,
        #"\b(cp|scp|rsync|tar|zip|base64|openssl|gpg)\b"#,
        #"\bpython3?\b.*\bopen\("#,
        #"\bcurl\b.*(-d|--data|--data-binary|-F|--form)\b.*@"#,
        #"\bfile\b"#,
        #"\bwc\b"#,
    ]

    /// 本身就是写入的命令：带着密钥文件名是正常写/改，不是泄露。
    /// 但「写着像写」不等于「只做了写」——见 hasSubstitutionOrReadPipeline。
    private static let writerPrefixes = ["echo ", "printf ", "cat >", "cat >>", "tee "]

    /// 也许是写、也许是读（比如 `rm .env` 是清理，`cp .env` 是泄露）。
    private static let ambiguousPrefixes = ["chmod ", "chown ", "touch ", "mkdir ",
                                            "rm ", "mv ", "install "]

    /// 写入前缀里出现这些，就不再是「纯写」，必须回到正常判定：
    ///   `$(cat .env)` / 反引号 —— 命令替换，值会在写入前被读出来、还会回显；
    ///   `|` 之后有读命令 —— `echo hi | cat .env` 的前缀是 echo，后段在读密钥。
    /// dd 和 mv 单独处理：dd 本身就是读，mv 是改名的前置步骤。
    private static func hasSubstitutionOrReadPipeline(_ command: String) -> Bool {
        if command.contains("$(") || command.contains("`") { return true }
        // 管道：只要任何一段命中读命令，就算读。
        let segments = command.split(separator: "|", omittingEmptySubsequences: false)
        if segments.count > 1 {
            for segment in segments.dropFirst() {
                if firstMatch(readCommandPatterns, in: String(segment)) != nil { return true }
                // 后段是 `dd` 也算读
                if firstMatch([#"\bdd\b"#], in: String(segment)) != nil { return true }
            }
        }
        return false
    }

    private static func secretReadHit(in command: String) -> String? {
        guard let secret = firstMatch(secretNamePatterns, in: command) else { return nil }
        let trimmed = command.trimmingCharacters(in: .whitespaces)

        // [P1] 写入前缀只有「真的只写了这一下」才放行。
        // `echo $(cat .env)` 以 echo 开头，以前整条放行——值直接被读出来回显。
        if writerPrefixes.contains(where: { trimmed.hasPrefix($0) }),
           !hasSubstitutionOrReadPipeline(command) {
            return nil
        }

        // dd 读文件：`dd if=.env` 就是 cat，`dd if=.env of=/tmp/x` 还多一份拷贝。
        if firstMatch([#"\bdd\b"#], in: command) != nil,
           firstMatch([#"\bif\s*=\s*\S"#], in: command) != nil {
            return secret
        }

        // mv 改名：`mv .env .env.bak && cat .env.bak` 能绕开名字规则。
        // 改名本身不是读，但它把「密钥文件名」这个唯一的抓手弄没了，必须过问。
        if trimmed.hasPrefix("mv ") { return secret }

        guard firstMatch(readCommandPatterns, in: command) != nil else { return nil }
        if ambiguousPrefixes.contains(where: { trimmed.hasPrefix($0) }) { return nil }
        return secret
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