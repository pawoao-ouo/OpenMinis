import Foundation

// MARK: - 消息行宽度账的断言（CI 里真跑）
//
// 「估算」和「渲染」必须用同一份宽度常量。以前两边各写一份减法
// （cell 16 / 头像列 / Spacer / 气泡内边距），估出来的文字宽度偏窄，
// 行数算多，种子高度和真高度对不上——滚动时格子先按错高度占位再被纠正，
// 看起来就是行与行叠、字叠字。
//
// 这几条减法纯算术，不读主题不碰 UIKit，所以能编成独立可执行文件真跑。
//
// 编译（CI 里就这两条）：
//   swiftc -O -o /tmp/row-metrics-tests \
//     ../../Agent/MessageList/ChatRowMetricsCore.swift ChatRowMetricsTests.swift
//   /tmp/row-metrics-tests

@main
struct ChatRowMetricsTests {

    static var failures = 0

    static func check(_ name: String, _ condition: Bool) {
        if condition { print("  OK \(name)") }
        else { print("  FAIL \(name)"); failures += 1 }
    }

    static func checkEq(_ name: String, _ a: CGFloat, _ b: CGFloat, tol: CGFloat = 0.001) {
        if abs(a - b) <= tol { print("  OK \(name)") }
        else { print("  FAIL \(name) — expected \(b), got \(a)"); failures += 1 }
    }

    // iPhone 竖屏的典型值：屏宽 390，cell 左右各 16，头像 32 + 间距 8，
    // 气泡内边距助手 12 / 我的 14。
    static let W: CGFloat = 390
    static let cell: CGFloat = 16
    static let avatar: CGFloat = 40      // 32 + 8
    static let gap: CGFloat = 8
    static let spacer: CGFloat = 12
    static let aPad: CGFloat = 12
    static let uPad: CGFloat = 14

    static func main() {
        print("Chat row metrics standalone")

        // [1] 助手正文宽度：气泡形态 vs 平铺形态
        print("\n[1] 助手正文可排版宽度")
        let bubbled = ChatRowMetricsCore.assistantTextWidth(
            containerWidth: W, cellPadding: cell, avatarColumn: avatar,
            bubblePadding: aPad, bubbled: true)
        let flat = ChatRowMetricsCore.assistantTextWidth(
            containerWidth: W, cellPadding: cell, avatarColumn: avatar,
            bubblePadding: aPad, bubbled: false)
        checkEq("气泡形态 = 390-32-40-24", bubbled, 294)
        checkEq("平铺形态 = 390-32-40", flat, 318)
        check("平铺比气泡宽出两倍内边距", flat - bubbled == 2 * aPad)
        check("气泡形态宽度比容器窄（没顶满）", bubbled < W - 2 * cell)

        // [2] 我的气泡：最大外宽 + 文字宽度
        print("\n[2] 我的气泡宽度")
        let bubbleMax = ChatRowMetricsCore.userBubbleMaxWidth(
            containerWidth: W, cellPadding: cell, leadingSpacer: spacer,
            gap: gap, avatarColumn: avatar)
        let textW = ChatRowMetricsCore.userTextWidth(
            containerWidth: W, cellPadding: cell, leadingSpacer: spacer,
            gap: gap, avatarColumn: avatar, bubblePadding: uPad)
        checkEq("气泡最大外宽 = 390-32-12-8-40", bubbleMax, 298)
        checkEq("文字宽度 = 外宽-28", textW, 270)
        check("文字宽度一定小于外宽", textW < bubbleMax)
        // 关键约束：文字宽度 + 两边内边距 == 外宽。差一个点就是估算和渲染分家。
        checkEq("文字宽度 + 2*内边距 == 外宽", textW + 2 * uPad, bubbleMax)

        // [3] 两边宽度必须互相吻合：同一行里，我的气泡和助手气泡都靠边
        print("\n[3] 两侧宽度账自洽")
        // 助手文字宽度 + 内边距 = 助手气泡外宽
        let assistantBubbleOuter = bubbled + 2 * aPad
        checkEq("助手气泡外宽 = 容器-32-40", assistantBubbleOuter, W - 2 * cell - avatar)
        // 我的气泡外宽 = 容器-32-12-8-40，比助手少 spacer+gap
        checkEq("我的气泡比助手窄 spacer+gap", assistantBubbleOuter - bubbleMax, spacer + gap)
        check("我的气泡不超过可用宽度", bubbleMax <= W - 2 * cell)

        // [4] 窄屏地板：不能让文字宽度算成负数或 0
        print("\n[4] 极窄容器走地板")
        let tiny = ChatRowMetricsCore.assistantTextWidth(
            containerWidth: 80, cellPadding: cell, avatarColumn: avatar,
            bubblePadding: aPad, bubbled: true)
        checkEq("助手正文地板 100", tiny, 100)
        let tinyUser = ChatRowMetricsCore.userTextWidth(
            containerWidth: 80, cellPadding: cell, leadingSpacer: spacer,
            gap: gap, avatarColumn: avatar, bubblePadding: uPad)
        checkEq("我的正文地板 80", tinyUser, 80)

        // [5] iPad 宽屏：宽度线性跟随容器，不跳档
        print("\n[5] iPad 宽屏线性跟随")
        for w in [390.0, 768.0, 1024.0, 1180.0] as [CGFloat] {
            let t = ChatRowMetricsCore.assistantTextWidth(
                containerWidth: w, cellPadding: cell, avatarColumn: avatar,
                bubblePadding: aPad, bubbled: true)
            checkEq("容器 \(Int(w)) → 正文 \(Int(t))", t, w - 2 * cell - avatar - 2 * aPad)
        }

        // [6] 滚动偏移补偿：只补视口上沿以上那一截
        print("\n[6] 高度修正的偏移补偿")
        // 整格在上沿以上（格子 100..200，视口上沿 300）→ 全量补
        checkEq("整格在上沿以上补全量",
                ChatRowMetricsCore.compensatedDelta(delta: 20, cellTop: 100, cellHeight: 100, viewportTop: 300), 20)
        // 整格在视口内（格子 300..400，上沿 300）→ 不补
        checkEq("整格在视口内不补",
                ChatRowMetricsCore.compensatedDelta(delta: 20, cellTop: 300, cellHeight: 100, viewportTop: 300), 0)
        checkEq("整格在视口内收缩也不补",
                ChatRowMetricsCore.compensatedDelta(delta: -20, cellTop: 350, cellHeight: 100, viewportTop: 300), 0)
        // 跨过上沿（格子 250..350，上沿 300）：露出 50/100 → 补一半
        checkEq("跨上沿补露出的比例（一半）",
                ChatRowMetricsCore.compensatedDelta(delta: 20, cellTop: 250, cellHeight: 100, viewportTop: 300), 10)
        // 跨上沿露出 1/4
        checkEq("跨上沿补露出的比例（四分之一）",
                ChatRowMetricsCore.compensatedDelta(delta: 40, cellTop: 275, cellHeight: 100, viewportTop: 300), 10)
        // 收缩方向同样按比例（符号跟着 delta 走）
        checkEq("收缩也按比例补负数",
                ChatRowMetricsCore.compensatedDelta(delta: -20, cellTop: 250, cellHeight: 100, viewportTop: 300), -10)
        checkEq("没变化不补", ChatRowMetricsCore.compensatedDelta(delta: 0, cellTop: 100, cellHeight: 100, viewportTop: 300), 0)
        // 零高格子：在上沿以上就全补，否则不补
        checkEq("零高格子在上沿以上全补",
                ChatRowMetricsCore.compensatedDelta(delta: 8, cellTop: 100, cellHeight: 0, viewportTop: 300), 8)
        checkEq("零高格子不在上沿以上不补",
                ChatRowMetricsCore.compensatedDelta(delta: 8, cellTop: 400, cellHeight: 0, viewportTop: 300), 0)
        // 越界输入不许把补偿算成比 Δ 还大
        check("补偿永远不超过 Δ 的绝对值",
              (0..<50).allSatisfy { i in
                  let top = CGFloat(i) * 37
                  let c = ChatRowMetricsCore.compensatedDelta(delta: 12, cellTop: top, cellHeight: 120, viewportTop: 300)
                  return abs(c) <= 12.001
              })

        // [7] 实时高度按绝对目标补差额
        print("\n[7] 实时高度只补差额")
        // 分步上报 100→120→130，已提交 100：目标 20 / 30，只补 20 再补 10
        var applied: CGFloat = 0
        var total: CGFloat = 0
        for live in [120.0, 130.0, 130.0] as [CGFloat] {
            let target = live - 100
            let d = ChatRowMetricsCore.incrementalDelta(target: target, applied: applied)
            applied = target
            total += d
        }
        checkEq("三步上报累计正好等于目标（不是累加过头）", total, 30)
        checkEq("重复上报同值不补", ChatRowMetricsCore.incrementalDelta(target: 30, applied: 30), 0)
        checkEq("变矮的目标也按差额退回", ChatRowMetricsCore.incrementalDelta(target: 10, applied: 30), -20)

        // [8] 常量变化必须两边一起动（同一函数只能有一个结果）
        print("\n[6] 同一输入只有一个答案")
        let a1 = ChatRowMetricsCore.assistantTextWidth(
            containerWidth: W, cellPadding: cell, avatarColumn: avatar,
            bubblePadding: aPad, bubbled: true)
        let a2 = ChatRowMetricsCore.assistantTextWidth(
            containerWidth: W, cellPadding: cell, avatarColumn: avatar,
            bubblePadding: aPad, bubbled: true)
        checkEq("重复调用结果一致（无隐藏状态）", a1, a2)
        // 头像变大会挤窄正文，方向必须是"变窄"，不能反过来
        let biggerAvatar = ChatRowMetricsCore.assistantTextWidth(
            containerWidth: W, cellPadding: cell, avatarColumn: avatar + 8,
            bubblePadding: aPad, bubbled: true)
        check("头像变大 → 正文变窄", biggerAvatar < a1)
        checkEq("头像大 8 → 正文窄 8", a1 - biggerAvatar, 8)

        print("")
        if failures == 0 { print("ALL PASS"); exit(0) }
        print("\(failures) FAILURE(S)"); exit(1)
    }
}
