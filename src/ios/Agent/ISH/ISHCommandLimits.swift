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

    /// 一条 shell_execute 命令的默认超时。
    static let defaultTimeout: TimeInterval = 900

    /// 回给模型的输出上限。超过就只留头尾，全文落文件。
    static let toolResultCharLimit = 15_000

    /// 超时时保留的部分输出上限（按字符算，保留的是尾部）。
    /// 一个死循环命令在它整个超时期间疯狂打印，不能让它把内存吃满。
    static let partialOutputCharLimit = 256_000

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

/// 超时路径用的部分输出镜子。
///
/// 协调器的行回调在主队列上，但超时块也在主队列 —— 两边都会碰它，所以还是加锁，
/// 不去赌调度顺序。只留尾部：命令超时多半是卡在最后一步，前面的输出参考价值低。
final class ISHPartialOutputBox {
    private let lock = NSLock()
    private var text = ""
    private let cap: Int
    private var dropped = false

    init(cap: Int = ISHCommandLimits.partialOutputCharLimit) {
        self.cap = cap
    }

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        text += line
        text += "\n"
        if text.count > cap {
            // 保留尾部，多切一点避免每次都切
            let over = text.count - cap
            text.removeFirst(over)
            dropped = true
        }
    }

    /// 拿一份快照，顺便告诉调用方中间有没有被丢掉。
    func snapshot() -> (text: String, dropped: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (text, dropped)
    }
}