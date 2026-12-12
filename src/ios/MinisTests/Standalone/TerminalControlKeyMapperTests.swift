import Foundation

// MARK: - Ctrl+字母映射的断言（CI 里真跑）
//
// 为什么这个测试必须在 CI 里真跑：这段逻辑历史上崩过一次——大写锁开着按
// Ctrl+C，`ascii - 'a' + 1` 在 UInt8 上下溢，运行时直接挂。
// 崩过的代码不靠测试守着，下次改一行就再崩一次。
//
// 用 @main 而不是顶层代码：swiftc 多文件编译时顶层代码必须放在 main.swift，
// 换个文件名就编不过。@main 没有这个限制。
//
// 编译方式（CI 里就这一条）：
//   swiftc -O -o /tmp/ctrl-tests \
//     ../../iSH/Terminal/TerminalControlKeyMapper.swift \
//     TerminalControlKeyMapperTests.swift

@main
struct TerminalControlKeyMapperTests {

    static var failures = 0

    static func check(_ name: String, _ condition: Bool) {
        if condition {
            print("  OK \(name)")
        } else {
            print("  FAIL \(name)")
            failures += 1
        }
    }

    static func main() {
        print("TerminalControlKeyMapper standalone")

        // 1. 大写锁开着按 Ctrl+字母 —— 就是当年崩的那条路。
        //    不能下溢，而且必须和没开大写锁给出同一个字节。
        print("[1] 大写锁开着不崩，且和小写一致")
        for scalar in UnicodeScalar("a").value...UnicodeScalar("z").value {
            guard let lower = UnicodeScalar(scalar),
                  let upper = UnicodeScalar(scalar - 32) else { continue }
            let fromLower = TerminalControlKeyMapper.controlCode(for: String(Character(lower)))
            let fromUpper = TerminalControlKeyMapper.controlCode(for: String(Character(upper)))
            check("Ctrl+\(Character(upper)) == Ctrl+\(Character(lower))",
                  fromLower != nil && fromLower == fromUpper)
        }

        // 2. a…z 落在 0x01…0x1A，一个不多一个不少。
        print("[2] 26 个字母各自落到正确的控制码")
        check("Ctrl+A = 0x01", TerminalControlKeyMapper.controlCode(for: "a") == 0x01)
        check("Ctrl+C = 0x03", TerminalControlKeyMapper.controlCode(for: "c") == 0x03)
        check("Ctrl+D = 0x04", TerminalControlKeyMapper.controlCode(for: "d") == 0x04)
        check("Ctrl+Z = 0x1A", TerminalControlKeyMapper.controlCode(for: "z") == 0x1A)
        var distinct = Set<UInt8>()
        for scalar in UnicodeScalar("a").value...UnicodeScalar("z").value {
            if let s = UnicodeScalar(scalar),
               let code = TerminalControlKeyMapper.controlCode(for: String(Character(s))) {
                distinct.insert(code)
            }
        }
        check("26 个字母给出 26 个不同的码", distinct.count == 26)
        check("最低 0x01 最高 0x1A", distinct.min() == 0x01 && distinct.max() == 0x1A)

        // 3. 标点映射，和 xterm 一致。
        print("[3] 标点与数字")
        check("Ctrl+[ = ESC", TerminalControlKeyMapper.controlCode(for: "[") == 0x1B)
        check("Ctrl+3 = ESC", TerminalControlKeyMapper.controlCode(for: "3") == 0x1B)
        check("Ctrl+\\ = 0x1C", TerminalControlKeyMapper.controlCode(for: "\\") == 0x1C)
        check("Ctrl+] = 0x1D", TerminalControlKeyMapper.controlCode(for: "]") == 0x1D)
        check("Ctrl+^ = 0x1E", TerminalControlKeyMapper.controlCode(for: "^") == 0x1E)
        check("Ctrl+_ = 0x1F", TerminalControlKeyMapper.controlCode(for: "_") == 0x1F)
        check("Ctrl+? = DEL", TerminalControlKeyMapper.controlCode(for: "?") == 0x7F)
        check("Ctrl+8 = DEL", TerminalControlKeyMapper.controlCode(for: "8") == 0x7F)
        check("Ctrl+@ = NUL", TerminalControlKeyMapper.controlCode(for: "@") == 0x00)
        check("Ctrl+2 = NUL", TerminalControlKeyMapper.controlCode(for: "2") == 0x00)

        // 4. Ctrl+Space 故意不接管 —— iPadOS 拿它切输入法，
        //    吃掉会把中文用户困在终端里。
        print("[4] Ctrl+Space 不接管")
        check("空格返回 nil", TerminalControlKeyMapper.controlCode(for: " ") == nil)

        // 5. 没有控制含义的键交回 UIKit。
        print("[5] 无关的键返回 nil")
        check("数字 0 返回 nil", TerminalControlKeyMapper.controlCode(for: "0") == nil)
        check("分号返回 nil", TerminalControlKeyMapper.controlCode(for: ";") == nil)
        check("多字符返回 nil", TerminalControlKeyMapper.controlCode(for: "ab") == nil)
        check("空串返回 nil", TerminalControlKeyMapper.controlCode(for: "") == nil)
        check("中文返回 nil", TerminalControlKeyMapper.controlCode(for: "中") == nil)
        check("emoji 返回 nil", TerminalControlKeyMapper.controlCode(for: "🙂") == nil)

        print("")
        if failures == 0 {
            print("ALL PASS")
            exit(0)
        } else {
            print("\(failures) FAILURE(S)")
            exit(1)
        }
    }
}
