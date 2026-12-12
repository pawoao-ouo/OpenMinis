import Foundation

// MARK: - 硬件键盘 Ctrl+字母映射
//
// [OpenMinis#277] 从 TerminalInputView.swift 搬出来的。
//
// 为什么单独一个文件：这段逻辑历史上真崩过（大写锁开着按 Ctrl+C，
// `ascii - 'a' + 1` 在 UInt8 上下溢，运行时直接挂）。崩过的东西必须有测试
// 守着，但原来它和 UIKit 写在同一个文件里，CI 里编不起来、测不了。
// 抽出来以后只依赖 Foundation，可以编成独立可执行文件真跑断言。
//
// 行为一个字没改，只是搬了位置。
enum TerminalControlKeyMapper {
    /// `characters` 是**不带修饰键**的按键字符（`UIKey.charactersIgnoringModifiers`）。
    /// 没有控制含义的键返回 nil，交给 UIKit 自己处理。
    static func controlCode(for characters: String) -> UInt8? {
        guard characters.count == 1, let ch = characters.first, let ascii = ch.asciiValue else { return nil }
        switch ch {
        case "a"..."z", "A"..."Z":
            // 抹掉低五位同时映射大小写（a=0x61、A=0x41 都落到 0x01...0x1A），
            // 不做减法就不会下溢。
            return ascii & 0x1F
        // NUL。故意不做 Ctrl+Space：iPadOS 拿它切输入法，吃掉会把中文用户困在终端里。
        // Ctrl+@ / Ctrl+2 给 NUL，和 xterm 一致。
        case "@", "2":      return 0x00
        case "[", "3":      return 0x1B   // ESC
        case "\\", "4":     return 0x1C   // FS (SIGQUIT)
        case "]", "5":      return 0x1D   // GS
        case "^", "6":      return 0x1E   // RS
        case "_", "-", "/", "7": return 0x1F   // US
        case "?", "8":      return 0x7F   // DEL
        default:            return nil
        }
    }
}
