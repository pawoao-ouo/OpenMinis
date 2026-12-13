import Foundation

// MARK: - iSH 命令限额与超时部分输出（纯逻辑，可在 CI 独立编译运行）
//
// 为什么单独一个文件：CI 里 XCTest bundle 链接不了 device-only 的原生依赖
// （lame/ffmpeg/rclone/ish 只有真机切片），`build-for-testing` 只编译不执行，
// 断言一条都没跑过。这里只依赖 Foundation，能编成独立可执行文件真跑。
//
// ISHCommandLimits 里剩下的写文件那部分（spillFullOutput）要用 App 的工作区
// 目录，编不进来；数值和 ISHPartialOutputBox 都在这里。

/// 一条命令能跑多久、输出留多长——四个数的唯一出处。
enum ISHCommandLimitCore {

    /// 一条 shell_execute 命令的默认超时。
    static let defaultTimeout: TimeInterval = 900

    /// 回给模型的输出上限。超过就只留头尾，全文落文件。
    static let toolResultCharLimit = 15_000

    /// 超时时保留的部分输出上限（按字符算，保留的是尾部）。
    /// 一个死循环命令在它整个超时期间疯狂打印，不能让它把内存吃满。
    static let partialOutputCharLimit = 256_000

    /// 流式显示时的字符上限：边跑边显示的那份内容超过这个长度就只留尾部。
    ///
    /// 这是第四个「关于输出多长」的数，原来硬写在 ConcurrentTools 里
    /// （`kMaxStreamingDisplayChars = 30_000`）。它和 toolResultCharLimit 不是
    /// 一回事：那个是**跑完之后**回给模型的，这个是**跑的过程中**给界面看的。
    /// 生命周期不同、消费者不同，所以是两个常量，但都在这里，改的时候一眼看全。
    static let streamingDisplayCharLimit = 30_000

    /// 模型自己传 timeout 时的上限。
    ///
    /// 工具 schema 里 `timeout` 没有上限，模型可以传一个任意大的数
    /// （`timeout: 86400`），一条命令就能把 App 后台挂一整天。这里封顶。
    /// 取 1800 秒：比默认 900 长一倍，够装包编译拉镜像这些真慢的活，
    /// 又不至于让一条命令挂太久。
    static let maxToolTimeout: TimeInterval = 1800

    /// 把模型传的 timeout 收进合理区间。非正数或解析不出来就走默认值。
    static func clampTimeout(_ raw: TimeInterval?) -> TimeInterval {
        guard let raw, raw.isFinite, raw > 0 else { return defaultTimeout }
        return min(raw, maxToolTimeout)
    }

    /// 模型传的 delay 上限：10 分钟。
    ///
    /// 为什么是 600：delay 的用途是「等一会儿再跑」（等文件写完、等下载落盘），
    /// 正常都在几秒到几十秒。600 秒已经远超任何合理等待，再长就是模型写错了。
    /// 取 10 分钟还有个实际理由——它是「先等一下」和「干脆别跑」之间的分界，
    /// 超过这个数的等待，用户早就在等界面了。
    static let maxToolDelay: TimeInterval = 600

    /// 把模型传的 delay 收进合理区间。
    ///
    /// 非正数、NaN、无穷、解析不出来一律当 0（不等待，立刻跑）。
    ///
    /// 必须收敛，不只是为了「别挂一天」：下游有一处 `Int(delay)` 转换，
    /// `delay: 1e30` 在 Double 里是合法的，转 Int 直接 trap 崩掉。
    /// 收敛发生在解析层，崩溃点就在下游，所以这里必须先挡住。
    static func clampDelay(_ raw: TimeInterval?) -> TimeInterval {
        guard let raw, raw.isFinite, raw > 0 else { return 0 }
        return min(raw, maxToolDelay)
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

    init(cap: Int = ISHCommandLimitCore.partialOutputCharLimit) {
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
