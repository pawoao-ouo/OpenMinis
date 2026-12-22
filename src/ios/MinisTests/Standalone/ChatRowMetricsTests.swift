import Foundation

#if canImport(CoreText)
import CoreText
#endif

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

    /// 呼吸参数是秒和透明度，走 Double（CGFloat 版只认 CGFloat）。
    static func checkEq(_ name: String, _ a: Double, _ b: Double, tol: Double = 0.001) {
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

        // [9] 流式首块种子高度：和 precalc 同一份垂直账
        print("\n[9] 流式首块种子高度")
        // 默认 13pt 正文：字体行高约 15.5，段内行距 13*0.25 = 3.25。
        let fs: CGFloat = 13
        let fontLH: CGFloat = 15.5
        let spacing: CGFloat = 3.25
        // 单行中文 3 个字，宽 294 → 一行
        let oneLineUnits = 3 * 2
        let oneLineH = ChatRowMetricsCore.paragraphHeight(
            columnUnits: oneLineUnits, availableWidth: 294,
            fontSize: fs, fontLineHeight: fontLH, lineSpacing: spacing)
        checkEq("单行中文行高 = 字体行高", oneLineH, 15.5)
        // precalc 口径：文本高 + insets 8 + 气泡上下 16
        let oneLineSeed = ChatRowMetricsCore.textBlockSeedHeight(
            textHeight: oneLineH, textInsets: 8, bubbleVertical: 16,
            segmentExtra: 0, avatarFloor: 34)
        checkEq("单行种子 = 15.5+8+16", oneLineSeed, 39.5)
        check("单行种子远高于旧启发式（旧：行高+8 ≈ 26）", oneLineSeed > 34)

        // 三行中文（每行 3 个字，三行独立）
        let threeLines = ChatRowMetricsCore.paragraphHeight(
                columnUnits: 6, availableWidth: 294,
                fontSize: fs, fontLineHeight: fontLH, lineSpacing: spacing)
            + ChatRowMetricsCore.paragraphHeight(
                columnUnits: 6, availableWidth: 294,
                fontSize: fs, fontLineHeight: fontLH, lineSpacing: spacing)
            + ChatRowMetricsCore.paragraphHeight(
                columnUnits: 6, availableWidth: 294,
                fontSize: fs, fontLineHeight: fontLH, lineSpacing: spacing)
        checkEq("三行中文 = 3×15.5", threeLines, 46.5)
        // 一段里三行（长句折行）：3 行 + 2 段行距
        // 294 宽、13pt 下每行约 45 个半角位，135 位正好折 3 行。
        let wrapped3 = ChatRowMetricsCore.paragraphHeight(
            columnUnits: 135, availableWidth: 294,
            fontSize: fs, fontLineHeight: fontLH, lineSpacing: spacing)
        checkEq("折 3 行含 2 条行距", wrapped3, 3 * 15.5 + 2 * 3.25)

        // 中文行数必须按全角算：6 个字在 294 宽 13pt 下是 1 行，
        // 旧的半角算法会算成 78 字/行，同样 1 行但 40 字就会分家。
        checkEq("全角 40 字 = 2 行",
                CGFloat(ChatRowMetricsCore.wrappedLineCount(
                    columnUnits: 80, availableWidth: 294, fontSize: 13)), 2)
        checkEq("半角 40 字 = 1 行（旧的错法）",
                CGFloat(ChatRowMetricsCore.wrappedLineCount(
                    columnUnits: 40, availableWidth: 294, fontSize: 13)), 1)

        // 头像下限：极短内容时行高不能比头像矮
        checkEq("头像下限兜底",
                ChatRowMetricsCore.textBlockSeedHeight(
                    textHeight: 5, textInsets: 8, bubbleVertical: 16,
                    segmentExtra: 0, avatarFloor: 34), 34)

        // [10] 回合摘要行高度：从行常量推导（图标 21 比文字高）
        print("\n[10] 摘要行高度")
        checkEq("21 + 8×2 + 10 = 47",
                ChatRowMetricsCore.turnSummaryHeight(
                    iconSide: 21, textLineHeight: 16, verticalPadding: 8, bottomGap: 10), 47)
        checkEq("文字比图标高时取文字",
                ChatRowMetricsCore.turnSummaryHeight(
                    iconSide: 21, textLineHeight: 30, verticalPadding: 8, bottomGap: 10), 56)

        // [11] 底部留白：max(16, messageSpacing + 8)
        print("\n[11] 底部留白")
        checkEq("间距 8 → 16", ChatRowMetricsCore.bottomBreathingRoom(messageSpacing: 8), 16)
        checkEq("间距 24 → 32", ChatRowMetricsCore.bottomBreathingRoom(messageSpacing: 24), 32)

        // [12] 输入栏收缩吸收：长高提交不清吸收，发送一次吃掉
        print("\n[12] 收缩吸收账")
        var absorb = ChatRowMetricsCore.ComposerShrinkAbsorption()
        absorb.noteCommitted(115)                     // 输入栏一行变两行后的提交值
        checkEq("还没收缩 → 无待吸收", absorb.pending(live: 115), 0)
        absorb.noteCommitted(115, live: 58)           // 发送：变矮到 58
        checkEq("待吸收 = 115-58", absorb.pending(live: 58), 57)
        // [长高提交] 她回复期间又打一句，输入栏长高、去抖提交一个新高度：
        // 吸收量要被夹住，绝不能让「提交值 - 吸收量」掉到实时高度以下
        // （那等于 inset 比输入栏还矮，最后一条被压住）。
        var grow = ChatRowMetricsCore.ComposerShrinkAbsorption()
        grow.noteCommitted(115, live: 58)
        _ = grow.absorbRemainder(live: 58)            // 发送时吃满 57
        grow.noteCommitted(130, live: 90)             // 输入栏长到 90 并提交
        checkEq("长高提交后 base 不低于实时高度", grow.committed - grow.absorbed, 90)
        // 发送落定：整段吃掉
        var absorb2 = ChatRowMetricsCore.ComposerShrinkAbsorption()
        absorb2.noteCommitted(115, live: 58)
        let took = absorb2.absorbRemainder(live: 58)
        checkEq("发送一次吃完整段", took, 57)
        checkEq("吃完没有待吸收", absorb2.pending(live: 58), 0)
        // 提交追到实时值：吸收作废（新高度已经算过收缩）
        absorb2.noteCommitted(58, live: 58)
        checkEq("提交追到实时 → 吸收清零", absorb2.absorbed, 0)
        // 按 reach 吃完就停
        var absorb3 = ChatRowMetricsCore.ComposerShrinkAbsorption()
        absorb3.noteCommitted(115, live: 58)
        checkEq("reach 只够 20", absorb3.absorb(live: 58, reach: 20), 20)
        checkEq("剩 37", absorb3.pending(live: 58), 37)
        // 长回去要还
        checkEq("长回 100 → 只还回多吸的 5（窗口 15）", absorb3.release(live: 100), 5)

        // [13] 两条路（启发式 / precalc）的垂直账必须逐项相等
        print("\n[13] 启发式与 precalc 垂直账不分家")
        // precalc：textHeight 已含文本视图 insets，所以 insets 传 0；
        // 启发式：textHeight 是纯行高，insets 补 8。
        // 同一个内容下，两式只差「文本高度本身」，其余每一项都必须相同。
        let verticalPart = { (insets: CGFloat, textH: CGFloat) -> CGFloat in
            ChatRowMetricsCore.textBlockSeedHeight(
                textHeight: textH, textInsets: insets, bubbleVertical: 16,
                segmentExtra: 0, avatarFloor: 0)
        }
        let precalcNonText = verticalPart(0, 0)      // = 16
        let heuristicNonText = verticalPart(8, 0)    // = 24
        checkEq("precalc 只加气泡留白", precalcNonText, 16)
        checkEq("启发式多补文本视图 insets 8", heuristicNonText, 24)
        // 等价性：给定同一段文字的实测文本高度 M（含 insets），
        // precalc = M + 16；启发式在 M 上减 8 再补 8 → 完全相等。
        let measured = CGFloat(40)
        let precalcTotal = verticalPart(0, measured)
        let heuristicTotal = verticalPart(8, measured - 8)
        checkEq("同一实测文本高度下两式完全相等", precalcTotal, heuristicTotal)
        // 多段/贴纸额外项两条路都只加一次（不许一边加两遍）
        let seg = ChatRowMetricsCore.textBlockSeedHeight(
            textHeight: 20, textInsets: 0, bubbleVertical: 16,
            segmentExtra: 24, avatarFloor: 0)
        checkEq("段落额外只算一次", seg, 20 + 16 + 24)

        // [14] 表情包尺寸：长边固定 130，短边按宽高比
        print("\n[14] 表情包显示尺寸")
        let square = ChatRowMetricsCore.stickerDisplaySize(pixelSize: (200, 200))
        checkEq("方图 130×130", square.width, 130)
        checkEq("方图高 130", square.height, 130)
        let wide = ChatRowMetricsCore.stickerDisplaySize(pixelSize: (400, 100))
        checkEq("宽图宽 130", wide.width, 130)
        checkEq("宽图高 33（按 4:1 缩，四舍五入）", wide.height, 33)
        checkEq("宽图块高 = 33 + 间距 8",
                ChatRowMetricsCore.stickerBlockHeight(pixelSize: (400, 100), gap: 8), 41)
        let tall = ChatRowMetricsCore.stickerDisplaySize(pixelSize: (100, 400))
        checkEq("竖图高 130", tall.height, 130)
        checkEq("竖图宽 33", tall.width, 33)
        let tinySticker = ChatRowMetricsCore.stickerDisplaySize(pixelSize: (37, 37))
        checkEq("小图源也放大到 130", tinySticker.width, 130)
        let missing = ChatRowMetricsCore.stickerDisplaySize(pixelSize: nil)
        checkEq("解不出用占位 80", missing.width, 80)
        checkEq("占位高 80", missing.height, 80)

        // [15] 毒 memo 的下限、残留吸收的夹取
        print("\n[15] memo 下限与吸收残留")
        check("摘要行 3pt 判毒", !ChatRowMetricsCore.memoIsPlausible(key: "ts:abc:g", height: 3))
        check("摘要行 4pt 判毒", !ChatRowMetricsCore.memoIsPlausible(key: "ts:abc:g", height: 4))
        check("摘要行 47 合法", ChatRowMetricsCore.memoIsPlausible(key: "ts:abc:g", height: 47))
        checkEq("地板 45", ChatRowMetricsCore.turnSummaryFloor, 45)
        check("时间胶囊 10 判毒", !ChatRowMetricsCore.memoIsPlausible(key: "t:abc", height: 10))
        check("文本块 3pt 不判毒（归 4pt 门槛管）",
              ChatRowMetricsCore.memoIsPlausible(key: "b:a:b:3:1", height: 3))
        // 吸收残留：提交 115、实时已回到 115 → 一点不许扣
        checkEq("实时长回后吸收为 0",
                ChatRowMetricsCore.effectiveAbsorbed(absorbed: 57, committed: 115, live: 115), 0)
        checkEq("实时未知时保留",
                ChatRowMetricsCore.effectiveAbsorbed(absorbed: 57, committed: 115, live: 0), 57)
        checkEq("实时仍矮时按窗口",
                ChatRowMetricsCore.effectiveAbsorbed(absorbed: 57, committed: 115, live: 90), 25)
        // [吸收不变量] absorbed 永远不超过「来源收缩量」committed - live。
        // 这条由 absorb / absorbRemainder / release / noteCommitted 四处的
        // 钳制共同守住，不靠一个永远不会触发的日志。
        var shrink = ChatRowMetricsCore.ComposerShrinkAbsorption()
        shrink.noteCommitted(115)
        _ = shrink.absorbRemainder(live: 58)
        checkEq("吸收量等于来源收缩", shrink.absorbed, 57)
        check("吸收 ≤ 来源收缩（remainder）", shrink.absorbed <= 115 - 58 + 0.001)
        var partial = ChatRowMetricsCore.ComposerShrinkAbsorption()
        partial.noteCommitted(115)
        let partialTake = partial.absorb(live: 58, reach: 20)
        checkEq("按 reach 吸收 20", partialTake, 20)
        check("吸收 ≤ 来源收缩（reach 限制）", partial.absorbed <= 115 - 58 + 0.001)
        let giveBack = partial.release(live: 80)
        check("实时回升后吸收下降", partial.absorbed < 20 + 0.001)
        checkEq("回升到 80 时只剩窗口内 35", giveBack, 0)  // committed-live=35 > 20，一点不退
        let giveBack2 = partial.release(live: 110)
        check("回升到 110 时退回一部分", giveBack2 > 0)
        check("退完不超过新窗口", partial.absorbed <= 115 - 110 + 0.001)
        partial.noteCommitted(110, live: 110)
        checkEq("提交追平实时后吸收清零", partial.absorbed, 0)

        // [16] 输入栏三个小点：她定过的数字，一个都不许飘
        print("\n[16] 思考小点参数")
        typealias Dots = ChatRowMetricsCore.ThinkingDots
        checkEq("每个点直径 7pt", Dots.dotSize, 7)
        checkEq("间距 6", Dots.spacing, 6)
        checkEq("完整循环 1.35 秒（不是来回 0.9）", Dots.cycle, 1.35)
        checkEq("第二个延迟 0.18", Dots.delays[1], 0.18)
        checkEq("第三个延迟 0.36", Dots.delays[2], 0.36)
        checkEq("最亮在循环 45% 处", Dots.peakAt, 0.45)
        checkEq("最暗透明度 0.25", Dots.minOpacity, 0.25)
        checkEq("最亮透明度 1", Dots.maxOpacity, 1.0)
        checkEq("静止透明度 0.85", Dots.staticOpacity, 0.85)
        // 相位：0 秒 = 起点；一整圈回到起点；延迟正好对上
        check("0 秒相位为 0", abs(Dots.phase(elapsed: 0, index: 0)) < 1e-9)
        check("1.35 秒回到起点", abs(Dots.phase(elapsed: Dots.cycle, index: 0)) < 1e-9)
        check("第二个 0.18 秒刚起步", abs(Dots.phase(elapsed: 0.18, index: 1)) < 1e-9)
        check("第三个 0.36 秒刚起步", abs(Dots.phase(elapsed: 0.36, index: 2)) < 1e-9)
        // 亮度：0 → 0.45 升到 1，0.45 → 1 落回 0，全程只走一趟
        checkEq("起点最暗", Dots.value(at: 0), 0)
        checkEq("45% 最亮", Dots.value(at: 0.45), 1)
        check("结束回到最暗", abs(Dots.value(at: 1)) < 1e-9)
        checkEq("半程值 0.5（smoothstep 对称）", Dots.value(at: 0.225), 0.5)
        check("上升单调", Dots.value(at: 0.3) > Dots.value(at: 0.2))
        check("回落单调", Dots.value(at: 0.7) < Dots.value(at: 0.6))
        checkEq("最暗透明度就是 0.25", Dots.opacity(0), 0.25)
        checkEq("最亮透明度就是 1", Dots.opacity(1), 1.0)

        // [17] 收尾重测与合并重排门（行为，不只常量）
        print("\n[17] 收尾重测与重排门")
        // 种子比真实矮 2pt 的末块：收尾只清 cache 不够——precalc/estimate
        // 还在的话 prepare 会按旧种子（45）再排一次。收尾重测要求三样全清，
        // 选择函数落到 fallback（0），随后真实测量写入 47。
        let buggy = ChatRowMetricsCore.preferredRowHeight(
            cached: nil, precalc: 45, estimated: 45, fallback: 0)
        checkEq("只清 cache 会退回旧种子（旧 bug 现场）", buggy, 45)
        let fixed = ChatRowMetricsCore.preferredRowHeight(
            cached: nil, precalc: nil, estimated: nil, fallback: 0)
        checkEq("三样都清后不捡种子", fixed, 0)
        // 真实测量落地后，下一次 prepare 必须用实测值
        let remeasuredTail = ChatRowMetricsCore.preferredRowHeight(
            cached: 47, precalc: nil, estimated: nil, fallback: 0)
        checkEq("收尾重测得真实值 47（种子矮 2pt 的末块）", remeasuredTail, 47)
        let reMeasuredSummary = ChatRowMetricsCore.preferredRowHeight(
            cached: 47, precalc: 45, estimated: 45, fallback: 0)
        checkEq("汇总行同样用实测覆盖矮种子", reMeasuredSummary, 47)
        // 重排门：尾巴（末块/汇总行/footer）1.5pt 也要重排；
        // 其他流式格子 1.5pt 不重排（逐 token 微抖）。
        // [真实高度当权威 12-19] 重排不再分流式/尾巴，>0.5pt 一律重排。
        check("任何行 1.5pt 都重排（不再分流式/尾巴）",
              ChatRowMetricsCore.needsReflow(delta: 1.5))
        check("0.3pt 噪声不重排",
              !ChatRowMetricsCore.needsReflow(delta: 0.3))
        check("收缩 1pt 也重排（真实高度说了算）",
              ChatRowMetricsCore.needsReflow(delta: -1))

        // [19] 排队/收尾/延迟/迁移/空行：行为测试，不只常量
        print("\n[19] 列表行为判定")
        let q1 = UUID(), qa = UUID(), q2 = UUID()
        let queuedWire = [(id: q1, isAssistant: false),
                          (id: qa, isAssistant: true),
                          (id: q2, isAssistant: false)]
        check("排队气泡不抢黄标（认最后一条 assistant）",
              ChatBehaviorCore.activeReplyId(queuedWire, isProcessing: true) == qa)
        check("没在生成时没有活跃回复",
              ChatBehaviorCore.activeReplyId(queuedWire, isProcessing: false) == nil)
        // 空汇总行：生成中纯思考不占高；有工具成员必须在；轮次结束照旧显示
        check("生成中纯思考空行不占高",
              !ChatBehaviorCore.showsTurnSummaryRow(text: "", isWorking: true, hasToolMembers: false))
        check("生成中工具组空行必须留着（详情入口）",
              ChatBehaviorCore.showsTurnSummaryRow(text: "", isWorking: true, hasToolMembers: true))
        check("有字就显示",
              ChatBehaviorCore.showsTurnSummaryRow(text: "跑了 ls", isWorking: true, hasToolMembers: false))
        check("轮次结束的兜底摘要照旧显示",
              ChatBehaviorCore.showsTurnSummaryRow(text: "", isWorking: false, hasToolMembers: false))
        // 收尾目标：末块/工具组/汇总行/footer 都算；旧回合还在跑工具的也算
        let oldA = UUID(), liveA = UUID()
        let refs: [ChatBehaviorCore.TailRow] = [
            .init(index: 0, messageId: oldA, kind: .other),
            .init(index: 1, messageId: oldA, kind: .toolGroup),
            .init(index: 2, messageId: oldA, kind: .block),
            .init(index: 3, messageId: liveA, kind: .block),
            .init(index: 4, messageId: liveA, kind: .summary),
            .init(index: 5, messageId: liveA, kind: .toolGroup),
            .init(index: 6, messageId: liveA, kind: .footer),
            .init(index: 7, messageId: oldA, kind: .summary),
            .init(index: 8, messageId: liveA, kind: .summary),
        ]
        let targets = ChatBehaviorCore.remeasureTargets(
            rows: refs, activeMessageId: oldA, liveMessageIds: [liveA])
        check("回合以工具组结尾：工具组进目标", targets.contains(1))
        check("旧回合还在跑工具：它的块也进目标", targets.contains(2))
        check("旧回合所有汇总行都进目标（不只最后一行）", targets.contains(7))
        check("新回合的块进目标", targets.contains(3))
        check("活跃回合两行汇总都进目标", targets.contains(4) && targets.contains(8))
        check("footer 进目标", targets.contains(6))
        // [真实高度当权威 12-19] 延迟高度/代次整套已删：
        // 长高必须当场收，收缩只在内容变了时收。
        check("增长无条件接收（无 2pt 门）",
              ChatBehaviorCore.shouldAcceptSelfSize(frameHeight: 100, preferredHeight: 101, contentChanged: false))
        check("内容变了收缩也接收",
              ChatBehaviorCore.shouldAcceptSelfSize(frameHeight: 100, preferredHeight: 90, contentChanged: true))
        check("内容没变只收缩不接收（滚动防抖）",
              !ChatBehaviorCore.shouldAcceptSelfSize(frameHeight: 100, preferredHeight: 90, contentChanged: false))
        // 摘要任务回合代次：旧任务不许把过期摘要写回来
        check("同一代次的摘要可以写",
              ChatBehaviorCore.shouldApplyTurnSummary(capturedRevision: 3, currentRevision: 3))
        check("重试/继续推进代次后旧摘要写不进",
              !ChatBehaviorCore.shouldApplyTurnSummary(capturedRevision: 3, currentRevision: 4))
        // 尾巴整段重测 + 不重叠不变量（她截图那串：user + 连发两块 + 贴纸 +
        // 工具汇总 + 末块，每一行都要被收尾重测，重排后 frame 谁也不盖谁）
        print("\n[19b] 尾巴整段重测 / 不重叠")
        let tailU = UUID(), tailA2 = UUID()
        let tailRows2: [ChatBehaviorCore.TailRow] = [
            .init(index: 0, messageId: oldA, kind: .block),
            .init(index: 1, messageId: tailU, kind: .other, isUser: true),
            .init(index: 2, messageId: tailA2, kind: .block),
            .init(index: 3, messageId: tailA2, kind: .block),
            .init(index: 4, messageId: tailA2, kind: .summary),
            .init(index: 5, messageId: tailA2, kind: .block),
            .init(index: 6, messageId: tailA2, kind: .footer),
        ]
        let tailTargets2 = ChatBehaviorCore.remeasureTargets(
            rows: tailRows2, activeMessageId: tailA2, liveMessageIds: [])
        for i in 1...6 {
            check("尾巴第 \(i) 行进收尾重测", tailTargets2.contains(i))
        }
        check("更早的历史不在收尾名单", !tailTargets2.contains(0))
        let baseHeights: [CGFloat] = [40, 120, 60, 80, 47, 30, 24]
        let gaps: [CGFloat] = [8, 8, 8, 8, 8, 8, 0]
        let before2 = ChatRowMetricsCore.stackedFrames(
            heights: baseHeights, spacingAfter: gaps, width: 390)
        check("正常高度堆叠两两不交", ChatRowMetricsCore.framesAreDisjoint(before2))
        var grown2: [CGFloat] = baseHeights
        grown2[2] = grown2[2] + 70
        let after2 = ChatRowMetricsCore.stackedFrames(
            heights: grown2, spacingAfter: gaps, width: 390)
        check("某行长高后重排，所有行不重叠", ChatRowMetricsCore.framesAreDisjoint(after2))
        check("长高的那行确实把下面推下去了", after2[3].minY >= after2[2].maxY - 0.01)
        // 别写成长串字面量相加：macos-15 runner 上 swiftc -O 推类型会超时
        // （run 51111330439 step12 实挂）。从数据本身求和，值不变。
        let expectedBottom = grown2.reduce(0, +) + gaps.reduce(0, +)
        let actualBottom: CGFloat = after2.last?.maxY ?? 0
        checkEq("最后一行底 = 高度和 + 间距", actualBottom, expectedBottom)
        // footer 估算给真实值
        checkEq("错误/继续条 48",
                ChatBehaviorCore.footerHeightEstimate(hasError: true, hasResume: false,
                                                      hasRetryMarker: false, hasUsage: false), 48)
        checkEq("黄标 24",
                ChatBehaviorCore.footerHeightEstimate(hasError: false, hasResume: false,
                                                      hasRetryMarker: true, hasUsage: false), 24)
        checkEq("空 footer 0",
                ChatBehaviorCore.footerHeightEstimate(hasError: false, hasResume: false,
                                                      hasRetryMarker: false, hasUsage: false), 0)
        // 自动聚焦迁移：只跑一次，之后尊重她的值
        let suite = "ChatRowMetricsTests.\(UUID().uuidString)"
        if let defaults = UserDefaults(suiteName: suite) {
            defaults.removePersistentDomain(forName: suite)
            defaults.set(true, forKey: ChatBehaviorCore.AutoFocusMigration.valueKey)
            check("老安装第一次迁移执行",
                  ChatBehaviorCore.AutoFocusMigration.runIfNeeded(defaults: defaults))
            check("迁移后值重置为关",
                  !defaults.bool(forKey: ChatBehaviorCore.AutoFocusMigration.valueKey))
            defaults.set(true, forKey: ChatBehaviorCore.AutoFocusMigration.valueKey)
            check("第二次不再执行",
                  !ChatBehaviorCore.AutoFocusMigration.runIfNeeded(defaults: defaults))
            check("她后来打开的值保留",
                  defaults.bool(forKey: ChatBehaviorCore.AutoFocusMigration.valueKey))
            defaults.removePersistentDomain(forName: suite)
        } else {
            check("UserDefaults 可创建", false)
        }

        // [20] 接线层：长按门控、主题键尺寸、摘要代次真的接在视图上
        print("\n[20] 接线层")
        let rawHere = URL(fileURLWithPath: #file).deletingLastPathComponent()
        let here = FileManager.default.fileExists(atPath: rawHere.path)
            ? rawHere
            : URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let iosRoot = here.deletingLastPathComponent().deletingLastPathComponent()
        func readSource(_ rel: String) -> String {
            (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
        }
        func slice(_ text: String, from: String, to: String) -> String {
            guard let a = text.range(of: from) else { return "" }
            guard let b = text.range(of: to, range: a.upperBound..<text.endIndex) else {
                return String(text[a.lowerBound...])
            }
            return String(text[a.lowerBound..<b.lowerBound])
        }
        let listSrc = readSource("Agent/MessageList/CollectionViewMessageListV3.swift")
        let chatSrc = readSource("Views/Chat/AIChatView.swift")
        let cardSrc = readSource("Views/Chat/MessageActionCard.swift")
        let summarySrc = readSource("Agent/Chat/AIChatViewModel+BlockSummary.swift")
        let modelSrc = readSource("Agent/Chat/ChatModels.swift")
        let layoutSrc = readSource("Agent/MessageList/MessageListLayout.swift")
        let coreSrc = readSource("Agent/MessageList/ChatRowMetricsCore.swift")
        let stringsSrc = readSource("Localizable.xcstrings")
        check("接线源文件都读到了",
              !listSrc.isEmpty && !chatSrc.isEmpty && !cardSrc.isEmpty
              && !summarySrc.isEmpty && !modelSrc.isEmpty && !layoutSrc.isEmpty
              && !coreSrc.isEmpty && !stringsSrc.isEmpty)

        // 长按门控：回调不再看全局 isProcessing；流式那条仍用 isStreaming 挡
        check("updateBridge 不再按全局生成态清空重答回调",
              listSrc.contains("bridge.onRegenerate = (message.role == .assistant)")
              && !listSrc.contains("bridge.onRegenerate = (message.role == .assistant && !vm.isProcessing)"))
        check("流式消息的重答回调仍被 isStreaming 挡",
              listSrc.contains("onRegenerate: bridge.isStreaming ? nil : bridge.onRegenerate"))
        check("旧回复的删除回调生成中也在",
              listSrc.contains("bridge.onDeleteMessage = (message.role == .assistant)"))
        check("卡片生成中禁用重答/删除",
              cardSrc.contains("var isTurnGenerating: Bool = false")
              && cardSrc.contains("disabled: isTurnGenerating")
              && cardSrc.contains(".disabled(tile.disabled)"))
        check("聊天页把生成态接进卡片",
              chatSrc.contains("isTurnGenerating: vm.isProcessing"))

        // 主题包表情键：图片内缩 26，不再满幅 35
        let roundImage = slice(chatSrc, from: "private func composerRoundImage",
                               to: "/// 加号")
        check("主题图片键内缩到 26",
              roundImage.contains(".frame(width: 26, height: 26)")
              && roundImage.contains(".frame(width: 35, height: 35)"))

        // 单行占位按钮：只藏文字，按钮保留焦点
        let idleRow = slice(chatSrc, from: "private var idleComposerRow",
                            to: "private var inputBottomRow")
        check("生成中占位按钮仍有无障碍标签",
              idleRow.contains(".accessibilityLabel(Text(showsComposerThinkingDots"))
        check("生成中占位按钮不再整颗隐藏",
              !idleRow.contains(".accessibilityHidden(showsComposerThinkingDots)\n            stickerKey"))

        // 点击区：三颗主键分边吃到半格间距，不互相覆盖
        check("左右键点击区按边分配",
              chatSrc.contains("composerKeyHitShape(.leading)")
              && chatSrc.contains("composerKeyHitShape(.trailing)"))
        check("点击区只吃半格间距（3.5）",
              chatSrc.contains("lead = -4.5; trail = -3.5")
              && chatSrc.contains("lead = -3.5; trail = -3.5"))
        check("模型胶囊两个按钮各补 44 高",
              chatSrc.contains("leading: 11") && chatSrc.contains("top: 14"))
        check("贴纸叉/编辑退出点击区不占布局",
              chatSrc.contains("ComposerHitShape(top: 13, leading: 13")
              && chatSrc.contains("top: 10, leading: 6"))
        check("点击区形状是自己画的（负 EdgeInsets 编不过）",
              chatSrc.contains("private struct ComposerHitShape: Shape"))

        // 摘要任务回合代次
        check("摘要写入前校验回合代次",
              summarySrc.contains("ChatBehaviorCore.shouldApplyTurnSummary")
              && summarySrc.contains("turnSummaryRevision"))
        check("消息有摘要代次字段",
              modelSrc.contains("var turnSummaryRevision: Int = 0"))
        let vmSrc = readSource("Agent/Chat/AIChatViewModel.swift")
        check("重试与继续都推进摘要代次",
              vmSrc.components(separatedBy: "turnSummaryRevision &+= 1").count - 1 >= 3)

        // 窄项接线
        check("空会话不再多 16pt 尾巴",
              layoutSrc.contains("let trailing = totalHeight > 0 ? trailingBottomSpace : 0"))
        check("页脚通用估算不再写死 24",
              listSrc.contains("case .assistantFooter(let msgId):")
              && listSrc.contains("hasUsage: msg.streamInterruptCount > 0"))
        // [尾巴整段重测 12-19] 收尾范围 = 最后一个 user 气泡起的整段尾巴。
        check("收尾重测从最后一条 user 气泡起算",
              coreSrc.contains("rows.lastIndex(where: { $0.isUser })")
              && coreSrc.contains("for row in rows[lastUser...] { out.insert(row.index) }"))
        check("尾巴行带 user 标记（她那条气泡能认出来）",
              listSrc.contains("role == .user") && listSrc.contains("isUser: isUser"))
        // 真实高度当权威：单一堆叠 + 单一高度入口 + 指纹门
        check("布局的 y 只用一份堆叠函数",
              layoutSrc.contains("ChatRowMetricsCore.stackedFrames("))
        check("旧的推迟高度/代次已删干净",
              !layoutSrc.contains("private var deferredHeights")
              && !layoutSrc.contains("private var deferredGuard")
              && !coreSrc.contains("struct DeferredEpoch"))
        check("布局用真实高度判定，不再有 0.5/2pt 双门",
              layoutSrc.contains("ChatBehaviorCore.shouldAcceptSelfSize(")
              && !layoutSrc.contains("shouldAcceptSelfSizeDelta"))
        // 格子的缓存短路只认「指纹一致 + 非流式」：内容一变就必须重测。
        let infraSrc = readSource("Agent/MessageList/MessageListInfrastructure.swift")
        check("格子缓存按内容指纹放行",
              infraSrc.contains("lastComputedFingerprint == liveFingerprint")
              && infraSrc.contains("liveFingerprint"))
        check("配置时写入内容指纹（文字/贴纸/工具状态）",
              listSrc.contains("cell.contentFingerprint = Self.contentFingerprint(")
              && listSrc.contains("static func contentFingerprint(for item:"))
        check("收尾重测三处缓存一起清",
              layoutSrc.contains("func invalidateForRemeasure(at index: Int)")
              && layoutSrc.contains("precalcHeights.removeValue(forKey: index)"))
        check("高度算法收进一个纯入口",
              coreSrc.contains("enum RowHeightSpec")
              && coreSrc.contains("static func rowHeight(_ spec: RowHeightSpec)"))
        check("不重叠不变量在 prepare 里跑",
              layoutSrc.contains("ChatRowMetricsCore.framesAreDisjoint(frames)"))
        check("种子只当估高，不再 promote 成实测",
              !readSource("Agent/MessageList/MessageListInfrastructure.swift").contains("func seedMeasuredHeight")
              && listSrc.contains("layout.setPrecalcHeight(memo, at: indexPath.item)"))
        check("自动聚焦说明不再写默认开启",
              stringsSrc.contains("默认关闭；若你希望回复后自动弹出键盘、方便继续追问，可开启。"))

        // 死开关打包：四件都是接线，断言必须落在视图层（开关有人读 / 入口在）
        let shopSrc = readSource("Views/Settings/DressingShopView.swift")
        let voiceSettingsSrc = readSource("Views/Settings/VoiceServicesView.swift")
        let blockSrc = readSource("Views/Chat/AssistantBlockView.swift")
        let speechSrc = readSource("Agent/Speech/SpeechRecognitionManager.swift")

        // 1) 工具预览：开关有人读，悬浮工具条真的挂在聊天页底栏
        check("工具预览开关接进聊天页",
              chatSrc.contains("@AppStorage(\"toolPreviewEnabled\") private var toolPreviewEnabled: Bool = true"))
        check("聊天页真的挂上悬浮工具条",
              chatSrc.contains("FloatingToolBar(")
              && chatSrc.contains("toolPreviewBar")
              && chatSrc.contains("toolPreviewVisible ? toolPreviewBarHeight : 0"))
        check("工具预览开关写入后立刻影响显隐",
              chatSrc.contains("guard toolPreviewEnabled else { return [] }"))
        check("工具条有高度测量，给最后一条让位",
              chatSrc.contains("toolPreviewBarHeight = h"))
        check("装扮中心聊天里工具预览开关还在",
              shopSrc.contains("isOn: $toolPreviewEnabled")
              && shopSrc.contains("AppLocalized(\"工具预览\")"))

        // 2) 听写语言：设置页能选，选了写进识别器并持久化
        check("设置页有听写语言选择器",
              voiceSettingsSrc.contains("dictationSection")
              && voiceSettingsSrc.contains("Dictation language")
              && voiceSettingsSrc.contains("ForEach(VoiceLanguages.options)"))
        check("选完立刻 setLanguage 生效并落盘",
              voiceSettingsSrc.contains("speechManager.setLanguage(Locale(identifier: id))")
              && speechSrc.contains("VoiceLanguages.lastUsed = newLocale.identifier")
              && speechSrc.contains("resolvedLocale = Locale(identifier: VoiceLanguages.lastUsed)"))
        // 手动 AI 纠错入口补回听写条
        check("听写条有手动 AI 纠错键",
              chatSrc.contains("dictationCorrectionKey")
              && chatSrc.contains("runDictationCorrection()")
              && chatSrc.contains("VoiceCorrectionEngine.shared.correct("))
        let dictationBar = slice(chatSrc, from: "private var dictationToolbar", to: "private var dictationCorrectionKey")
        check("纠错键在听写条里且只在有字时出现",
              dictationBar.contains("dictationCorrectionKey")
              && dictationBar.contains("!vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty"))

        // 3) thinking 自动展开：开关在装扮中心聊天组，与读它的代码同键
        check("思考自动展开开关进了装扮中心聊天组",
              shopSrc.contains("@AppStorage(\"chat.autoExpandThinking\") private var autoExpandThinking: Bool = true")
              && shopSrc.contains("isOn: $autoExpandThinking")
              && shopSrc.contains("AppLocalized(\"思考自动展开\")"))
        check("自动展开读的就是这个键、默认开",
              blockSrc.contains("UserDefaults.standard.object(forKey: \"chat.autoExpandThinking\") as? Bool) ?? true"))
        check("思考开关有本地化说明",
              stringsSrc.contains("\"思考自动展开\"") && stringsSrc.contains("\"思考自动展开说明\""))

        // 4) 细节与图标抽屉进全店搜索
        check("搜索清单包含细节与图标抽屉",
              shopSrc.contains("id: \"details-\\(title)\"")
              && shopSrc.contains("destination: .sheet(.detailsIcons)")
              && shopSrc.contains("AppLocalized(\"细节与图标\")"))
        check("细节与图标的子项也能搜到",
              shopSrc.contains("AppLocalized(\"常用界面图标\")")
              && shopSrc.contains("AppLocalized(\"标签符号\")"))

        // [21] 压缩带人设：提示词/框/对话文本都落在视图层源码上
        print("\n[21] 压缩带人设")
        let compactSrc = readSource("Agent/Chat/AIChatViewModel+Compaction.swift")
        let vmMainSrc = readSource("Agent/Chat/AIChatViewModel.swift")
        let composeInstruction = "现在把上面这段对话压成一份我自己的记忆，之后我只靠它接着聊，原文就看不到了。用我自己的口吻、第一人称写，像我记下来的事，不写「用户问了」「已完成」这种交接话。要留住的：她说过的事、定过的事、她的喜好和情绪，发生了什么、当时什么感觉；我们之间没说完的话头、约好的事、她在意但还没解决的；干活的硬事实原样留，文件路径、命令和结果、决定和理由、报错和怎么解决的、数字和名字一个字不改；最近聊的比早先的细。不要接着对话往下聊，不要替她决定接下来做什么。只写记忆本身。"
        check("压缩系统提示词复用聊天同一套组装",
              compactSrc.contains("buildTurnSystemPrompt(base: baseSystemPrompt, model: entry.model)")
              && !compactSrc.contains("You are a context compaction engine"))
        check("压缩指令一字不改地追加在系统提示词最后",
              compactSrc.contains(composeInstruction)
              && compactSrc.contains("+ \"\\n\\n\" + compactionInstruction"))
        check("塞回去的框是第一人称",
              compactSrc.contains("这是我之前记下来的，接着往下聊；她最新说的话优先，和记忆冲突听最新的。")
              && !compactSrc.contains("The following is a summary of the earlier conversation"))
        check("v1/v2 两条注入路都走同一个框",
              readSource("Agent/Chat/AIChatViewModel+Persistence.swift")
                .contains("Self.compactSummaryWrappedText(marker.summary)")
              && compactSrc.contains("parts: [.text(compactSummaryWrappedText(summary))]"))
        check("对话文本带双方名字（用户 + 会话人设）",
              compactSrc.contains("var compactSpeakerNames")
              && compactSrc.contains("SoulStore.displayName(for: personaId)")
              && compactSrc.contains("AppearanceStudio.shared.userDisplayName"))
        check("对话文本带时间戳",
              compactSrc.contains("fmt.dateFormat = \"yyyy-MM-dd HH:mm\"")
              && compactSrc.contains("lines.append(\"[\\(role)] \\(stamp)\\(t)\")"))
        check("工具结果截断长度不变",
              compactSrc.contains("String(content.prefix(500))"))
        check("分段重试与合并都走同一套人设提示词",
              compactSrc.contains("generateCompactSummaryWithSplitting")
              && !compactSrc.contains("Previous context summary")
              && compactSrc.contains("这是我之前记下的记忆"))
        check("用户消息不再要求英文交接腔",
              !compactSrc.contains("Write everything in past tense")
              && !compactSrc.contains("NOT as an ongoing goal or todo list"))
        check("触发阈值/保留轮数没动",
              vmMainSrc.contains("func buildTurnSystemPrompt(base: String, model: LLMModel)")
              && compactSrc.contains("static let compactKeepRecentUserTurns: Int = 3"))

        // [18] CoreText 真排一遍，对照单行 / 三行中文的种子
        //
        // 前面几条都是算式自洽；这一条真的拿系统字体排一遍字，把「种子」和
        // 「实测文本高度」摆在一起比。CI 跑在 macOS 上，CoreText 可用，字体
        // 度量（ascent/descent/leading）和 iOS 同一套 SF。
        #if canImport(CoreText)
        print("\n[14] CoreText 实测对照（单行 / 三行中文）")
        if let font = CTFontCreateUIFontForLanguage(.system, 13, nil) {
            let fontLH = CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)
            let ls: CGFloat = 13 * 0.25
            func measured(_ text: String) -> CGFloat? {
                var spacing = ls
                let para: CTParagraphStyle = withUnsafePointer(to: &spacing) { ptr in
                    let settings = [CTParagraphStyleSetting(
                        spec: .lineSpacingAdjustment,
                        valueSize: MemoryLayout<CGFloat>.size,
                        value: UnsafeRawPointer(ptr))]
                    return CTParagraphStyleCreate(settings, settings.count)
                }
                let attrs: [NSAttributedString.Key: Any] = [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTParagraphStyleAttributeName as String): para,
                ]
                let attr = NSAttributedString(string: text, attributes: attrs)
                let framesetter = CTFramesetterCreateWithAttributedString(attr)
                var fit = CFRange(location: 0, length: 0)
                let size = CTFramesetterSuggestFrameSizeWithConstraints(
                    framesetter, CFRange(location: 0, length: 0), nil,
                    CGSize(width: 294, height: CGFloat.greatestFiniteMagnitude), &fit)
                return ceil(size.height)
            }

            let one = "你好呀"
            let oneSeed = ChatRowMetricsCore.paragraphHeight(
                columnUnits: 6, availableWidth: 294,
                fontSize: 13, fontLineHeight: fontLH, lineSpacing: ls)
            if let m = measured(one) {
                print(String(format: "  单行：种子 %.1f / 实测 %.1f", oneSeed, m))
                check("单行中文种子与实测差 ≤2pt", abs(oneSeed - m) <= 2)
            } else {
                check("单行中文能量出实测高度", false)
            }

            // 60 个中文、不加换行：294 宽 13pt 下自然折成 3 行。
            let long = String(repeating: "字", count: 60)
            let longSeed = ChatRowMetricsCore.paragraphHeight(
                columnUnits: 120, availableWidth: 294,
                fontSize: 13, fontLineHeight: fontLH, lineSpacing: ls)
            if let m = measured(long) {
                // CoreText 对「最后一行后面还要不要加行距」有两种习俗：
                // 一种加、一种不加。UITextView（我们真正渲染的容器）不加。
                // 两种都接受：只要种子贴着其中一种，就证明行数和行高账没错。
                let noTrailing = m - ls
                print(String(format: "  三行：种子 %.1f / 实测 %.1f（去尾行距 %.1f）",
                             longSeed, m, noTrailing))
                check("三行中文种子与实测差 ≤2pt",
                      abs(longSeed - m) <= 2 || abs(longSeed - noTrailing) <= 2)
            } else {
                check("三行中文能量出实测高度", false)
            }
        } else {
            print("  跳过：拿不到系统字体")
        }
        #endif

        print("")
        if failures == 0 { print("ALL PASS"); exit(0) }
        print("\(failures) FAILURE(S)"); exit(1)
    }
}
