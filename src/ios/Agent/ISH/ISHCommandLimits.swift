import Foundation

// MARK: - [P1-1] 超时和输出截断的唯一出处
//
// 以前三个数各管各的：协调器默认 300 秒、工具层 900 秒、截断 15000 字。
// 谁生效取决于调用方传不传参数，读代码的人要翻三个文件才知道一条命令能跑多久。
// 现在只有一个地方定义，谁要改就改这里。
//
// 900 秒是给 AI 工具路的：装包、编译、拉镜像都可能真跑十几分钟，短了会把还没
// 跑完的活掐死。上游协调器默认 300（人手动跑命令的场景），我们这边工具层一直
// 显式传值，所以把默认统一成 900，行为不变。
enum ISHCommandLimits {

    // 数值本身在 ISHCommandLimitCore 里（只依赖 Foundation，CI 能真跑测试）。
    // 这里只做转调，不是第二份定义。

    /// 一条 shell_execute 命令的默认超时。
    static let defaultTimeout: TimeInterval = ISHCommandLimitCore.defaultTimeout

    /// 回给模型的输出上限。超过就只留头尾，全文落文件。
    static let toolResultCharLimit = ISHCommandLimitCore.toolResultCharLimit

    /// 流式显示时的字符上限：边跑边显示的那份内容超过这个长度就只留尾部。
    ///
    /// 这是第四个「关于输出多长」的数，以前硬写在 ConcurrentTools 里
    /// （`kMaxStreamingDisplayChars = 30_000`）。它和 toolResultCharLimit 不是
    /// 一回事：那个是**跑完之后**回给模型的，这个是**跑的过程中**给界面看的。
    /// 两者生命周期不同、消费者不同，所以分成两个常量，但都收在这里，
    /// 改的时候一眼能看到全貌。
    static let streamingDisplayCharLimit = ISHCommandLimitCore.streamingDisplayCharLimit

    /// 超时时保留的部分输出上限（按字符算，保留的是尾部）。
    static let partialOutputCharLimit = ISHCommandLimitCore.partialOutputCharLimit

    /// 模型传 timeout 时的上限与收敛。数值定义在 ISHCommandLimitCore。
    static let maxToolTimeout: TimeInterval = ISHCommandLimitCore.maxToolTimeout
    static func clampTimeout(_ raw: TimeInterval?) -> TimeInterval {
        ISHCommandLimitCore.clampTimeout(raw)
    }

    /// 模型传 delay 时的上限与收敛。
    static let maxToolDelay: TimeInterval = ISHCommandLimitCore.maxToolDelay
    static func clampDelay(_ raw: TimeInterval?) -> TimeInterval {
        ISHCommandLimitCore.clampDelay(raw)
    }

    /// 把超长输出全文写到工作区，返回给模型看的路径。
    ///
    /// 上游的做法也是截断 + 留文件：上下文里塞十万字，既贵又会把别的东西挤掉。
    /// 写入失败就返回 nil，调用方只报截断，不乱指路。
    static func spillFullOutput(_ text: String, sessionId: String, command: String) -> String? {
        // 上限 4MB：这条在主线程上跑，真写出一个几百 MB 的日志会把界面卡住。
        // 超过就干脆不落盘，只留截断提示——宁可少一份文件，不卡她一秒钟。
        guard text.utf8.count <= 4 * 1024 * 1024 else { return nil }
        let fm = FileManager.default
        let dir = AIChatViewModel.minisWorkspacePersistentDir(for: sessionId)
            .appendingPathComponent(".tool-output", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let stamp = Int(Date().timeIntervalSince1970)
            // [A-12] 原来是 16 位随机数，同秒并发会撞名，后写静默覆盖前一条的输出。
            let name = "cmd-\(stamp)-\(UUID().uuidString.prefix(8)).log"
            let url = dir.appendingPathComponent(name)
            // 头两行写清来龙去脉，翻日志时不用再猜是谁跑的。
            let header = "# \(Date())\n# command: \(command.prefix(500))\n\n"
            try (header + text).write(to: url, atomically: true, encoding: .utf8)
            return "/var/minis/workspace/.tool-output/\(name)"
        } catch {
            return nil
        }
    }
}
