import Foundation

// MARK: - 命令限额 / 超时部分输出 / 容器 DNS 的断言（CI 里真跑）
//
// 这三块都是纯逻辑，只依赖 Foundation，所以能编成独立可执行文件。
// CI 里 XCTest 只编译不执行（device-only 原生依赖链接不了），
// 所以关键的数值和边界必须有这样一份能真跑的。
//
// 编译（CI 里就这两条）：
//   swiftc -O -o /tmp/limits-tests \
//     ../../Agent/ISH/ISHCommandLimitCore.swift \
//     ../../Shared/ContainerDnsSettings.swift \
//     CommandLimitCoreTests.swift
//   /tmp/limits-tests

@main
struct CommandLimitCoreTests {

    static var failures = 0

    static func check(_ name: String, _ condition: Bool) {
        if condition { print("  OK \(name)") }
        else { print("  FAIL \(name)"); failures += 1 }
    }

    static func checkEq<T: Equatable>(_ name: String, _ a: T, _ b: T) {
        if a == b { print("  OK \(name)") }
        else { print("  FAIL \(name) — expected \(b), got \(a)"); failures += 1 }
    }

    static func main() {
        print("Command limits standalone")

        // [1] 四个数
        print("\n[1] 四个输出/超时数")
        checkEq("默认超时 900 秒", ISHCommandLimitCore.defaultTimeout, 900)
        checkEq("回给模型的输出上限 15000", ISHCommandLimitCore.toolResultCharLimit, 15_000)
        checkEq("超时保留的部分输出 256000", ISHCommandLimitCore.partialOutputCharLimit, 256_000)
        checkEq("流式显示上限 30000", ISHCommandLimitCore.streamingDisplayCharLimit, 30_000)
        checkEq("模型 timeout 上限 1800", ISHCommandLimitCore.maxToolTimeout, 1800)
        check("四个数互不相同（不是抄错成同一个）",
              Set([ISHCommandLimitCore.defaultTimeout,
                   Double(ISHCommandLimitCore.toolResultCharLimit),
                   Double(ISHCommandLimitCore.partialOutputCharLimit),
                   Double(ISHCommandLimitCore.streamingDisplayCharLimit)]).count == 4)

        // [2] 模型传的 timeout 收敛
        print("\n[2] 模型传的 timeout 收进上限")
        checkEq("不给 → 默认", ISHCommandLimitCore.clampTimeout(nil), 900)
        checkEq("0 → 默认", ISHCommandLimitCore.clampTimeout(0), 900)
        checkEq("负数 → 默认", ISHCommandLimitCore.clampTimeout(-5), 900)
        checkEq("NaN → 默认", ISHCommandLimitCore.clampTimeout(.nan), 900)
        checkEq("无穷大 → 默认", ISHCommandLimitCore.clampTimeout(.infinity), 900)
        checkEq("30 秒照用", ISHCommandLimitCore.clampTimeout(30), 30)
        checkEq("900 照用", ISHCommandLimitCore.clampTimeout(900), 900)
        checkEq("1800 照用（正好是上限）", ISHCommandLimitCore.clampTimeout(1800), 1800)
        checkEq("86400 被压到 1800", ISHCommandLimitCore.clampTimeout(86_400), 1800)
        checkEq("一天零一秒也压到 1800", ISHCommandLimitCore.clampTimeout(86_401), 1800)
        checkEq("1e30 被压到 1800", ISHCommandLimitCore.clampTimeout(1e30), 1800)
        check("timeout 收敛后能安全转 Int",
              Int(ISHCommandLimitCore.clampTimeout(1e30)) == 1800)

        // [2b] 模型传的 delay 收敛
        print("\n[2b] 模型传的 delay 收进上限")
        checkEq("delay 上限 600 秒", ISHCommandLimitCore.maxToolDelay, 600)
        checkEq("不给 → 0", ISHCommandLimitCore.clampDelay(nil), 0)
        checkEq("0 → 0", ISHCommandLimitCore.clampDelay(0), 0)
        checkEq("负数 → 0", ISHCommandLimitCore.clampDelay(-5), 0)
        checkEq("NaN → 0", ISHCommandLimitCore.clampDelay(.nan), 0)
        checkEq("正无穷 → 0", ISHCommandLimitCore.clampDelay(.infinity), 0)
        checkEq("负无穷 → 0", ISHCommandLimitCore.clampDelay(-Double.infinity), 0)
        checkEq("3 秒照用", ISHCommandLimitCore.clampDelay(3), 3)
        checkEq("600 照用（正好是上限）", ISHCommandLimitCore.clampDelay(600), 600)
        checkEq("86400 被压到 600", ISHCommandLimitCore.clampDelay(86_400), 600)
        // 1e30 是复审点名会崩的那个值：Double 里合法，转 Int 会 trap。
        // 收敛之后它变成 600，下游 Int(600) 没问题。
        checkEq("1e30 被压到 600（不崩）", ISHCommandLimitCore.clampDelay(1e30), 600)
        check("1e30 收敛后能安全转 Int",
              Int(ISHCommandLimitCore.clampDelay(1e30)) == 600)
        check("Double.greatestFiniteMagnitude 也被压住",
              Int(ISHCommandLimitCore.clampDelay(.greatestFiniteMagnitude)) == 600)
        // 收敛后的值一定落在 Int 安全区，下游怎么转都不崩
        let probe: [TimeInterval?] = [nil, 0, -1, .nan, .infinity, 1e30, 1e300, 86400, 600, 5]
        check("所有输入收敛后都在 Int 安全区",
              probe.allSatisfy { raw in
                  let v = ISHCommandLimitCore.clampDelay(raw)
                  return v.isFinite && v >= 0 && v <= 600
              })

        // [3] 超时部分输出：留尾部、标丢弃
        print("\n[3] 超时路径的部分输出镜子")
        let box = ISHPartialOutputBox(cap: 100)
        for i in 0..<10 { box.append("line-\(i)") }
        var snap = box.snapshot()
        check("没超上限不标丢弃", snap.dropped == false)
        check("内容都在", snap.text.contains("line-0") && snap.text.contains("line-9"))

        // 灌爆：只留尾部
        let small = ISHPartialOutputBox(cap: 50)
        for i in 0..<100 { small.append("L\(i)") }
        snap = small.snapshot()
        check("超上限标了丢弃", snap.dropped)
        check("长度不超过上限", snap.text.count <= 50)
        check("保留的是尾部（最后一行在）", snap.text.contains("L99"))
        check("头部被切掉了", !snap.text.contains("L0\n"))

        // 空输出
        let empty = ISHPartialOutputBox(cap: 100)
        let emptySnap = empty.snapshot()
        check("空盒子文本为空", emptySnap.text.isEmpty)
        check("空盒子不标丢弃", emptySnap.dropped == false)

        // 默认 cap 就是那个常量
        let defaultCap = ISHPartialOutputBox()
        for _ in 0..<10 { defaultCap.append(String(repeating: "x", count: 100)) }
        check("默认 cap 下一千字符不丢", defaultCap.snapshot().dropped == false)

        // [4] 容器 DNS：解析
        print("\n[4] 容器 DNS 解析")
        let parsed = ContainerDnsSettings.parse("1.1.1.1, 8.8.8.8;9.9.9.9\n2001:4860:4860::8888")
        checkEq("四个合法地址", parsed.servers.count, 4)
        check("顺序保持", parsed.servers.first == "1.1.1.1")
        check("没有无效项", parsed.invalid.isEmpty)
        check("IPv6 规范化", parsed.servers.contains("2001:4860:4860::8888"))

        let bad = ContainerDnsSettings.parse("1.1.1.1 not-an-ip 999.1.1.1 fe80::1%en0")
        checkEq("只留合法的一个", bad.servers.count, 1)
        check("非法项都记下来", bad.invalid.count == 3)
        check("zone id 判无效", bad.invalid.contains("fe80::1%en0"))

        // 去重：同一个地址写两遍只留一份
        let dup = ContainerDnsSettings.parse("1.1.1.1 1.1.1.1")
        checkEq("重复地址去重", dup.servers.count, 1)

        // 空串
        let emptyDNS = ContainerDnsSettings.parse("")
        check("空串没有地址", emptyDNS.servers.isEmpty)
        check("空串没有无效项", emptyDNS.invalid.isEmpty)

        // [5] 容器 DNS：两档
        print("\n[5] 容器 DNS 两档")
        checkEq("auto 是合法档位", ContainerDnsSettings.Mode.auto.rawValue, "auto")
        checkEq("custom 是合法档位", ContainerDnsSettings.Mode.custom.rawValue, "custom")
        checkEq("只有两档", ContainerDnsSettings.Mode.allCases.count, 2)

        // custom 模式下生成 resolv.conf：用独立的 UserDefaults suite，不碰真机配置
        let suiteName = "dns-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(ContainerDnsSettings.Mode.auto.rawValue, forKey: ContainerDnsSettings.modeKey)
        check("auto 模式不生成自定义 resolv.conf",
              ContainerDnsSettings.customResolvConf(defaults) == nil)

        defaults.set(ContainerDnsSettings.Mode.custom.rawValue, forKey: ContainerDnsSettings.modeKey)
        defaults.set("1.1.1.1, 8.8.8.8", forKey: ContainerDnsSettings.serversKey)
        let conf = ContainerDnsSettings.customResolvConf(defaults)
        check("custom 模式生成内容", conf != nil)
        check("生成里带第一个地址", conf?.contains("nameserver 1.1.1.1") == true)
        check("生成里带第二个地址", conf?.contains("nameserver 8.8.8.8") == true)

        // custom 但没填地址：不能生成一份空 resolv.conf（那会让 DNS 全挂）
        defaults.set("", forKey: ContainerDnsSettings.serversKey)
        check("custom 但没填地址 → 不生成",
              ContainerDnsSettings.customResolvConf(defaults) == nil)

        print("")
        if failures == 0 { print("ALL PASS"); exit(0) }
        print("\(failures) FAILURE(S)"); exit(1)
    }
}
