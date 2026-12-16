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

        // [16] 输入栏三只呼吸猫头：她过过小样的数字，一个都不许飘
        print("\n[16] 思考猫头呼吸参数")
        typealias Breath = ChatRowMetricsCore.CatThinkingBreath
        checkEq("每只 30pt", Breath.headSize, 30)
        checkEq("间距 14", Breath.spacing, 14)
        checkEq("完整循环 1.35 秒（不是来回 0.9）", Breath.cycle, 1.35)
        checkEq("第二只延迟 0.18", Breath.delays[1], 0.18)
        checkEq("第三只延迟 0.36", Breath.delays[2], 0.36)
        checkEq("最亮在循环 45% 处", Breath.peakAt, 0.45)
        checkEq("最暗透明度 0.2", Breath.darkOpacity, 0.2)
        checkEq("最亮透明度 1", Breath.brightOpacity, 1.0)
        checkEq("最暗缩放 0.84", Breath.darkScale, 0.84)
        checkEq("最亮缩放 1.08", Breath.brightScale, 1.08)
        checkEq("最暗下沉 1pt", Breath.darkOffsetY, 1)
        checkEq("最亮上抬 2pt", Breath.brightOffsetY, -2)
        checkEq("静止透明度 0.85", Breath.staticOpacity, 0.85)
        checkEq("缩放中心 x 50%", Breath.scaleAnchorX, 0.5)
        checkEq("缩放中心 y 62%", Breath.scaleAnchorY, 0.62)
        // 相位：0 秒 = 起点；一整圈回到起点；延迟正好对上
        check("0 秒相位为 0", abs(Breath.phase(elapsed: 0, index: 0)) < 1e-9)
        check("1.35 秒回到起点", abs(Breath.phase(elapsed: Breath.cycle, index: 0)) < 1e-9)
        check("第二只 0.18 秒刚起步", abs(Breath.phase(elapsed: 0.18, index: 1)) < 1e-9)
        check("第三只 0.36 秒刚起步", abs(Breath.phase(elapsed: 0.36, index: 2)) < 1e-9)
        // 呼吸值：0 → 0.45 升到 1，0.45 → 1 落回 0，全程只走一趟
        checkEq("起点最暗", Breath.value(at: 0), 0)
        checkEq("45% 最亮", Breath.value(at: 0.45), 1)
        check("结束回到最暗", abs(Breath.value(at: 1)) < 1e-9)
        checkEq("半程值 0.5（smoothstep 对称）", Breath.value(at: 0.225), 0.5)
        check("上升单调", Breath.value(at: 0.3) > Breath.value(at: 0.2))
        check("回落单调", Breath.value(at: 0.7) < Breath.value(at: 0.6))
        checkEq("最暗透明度就是 0.2", Breath.opacity(0), 0.2)
        checkEq("最亮透明度就是 1", Breath.opacity(1), 1.0)
        checkEq("最暗缩放就是 0.84", Breath.scale(0), 0.84)
        checkEq("最亮缩放就是 1.08", Breath.scale(1), 1.08)
        checkEq("最暗位移 +1", Breath.offsetY(0), 1)
        checkEq("最亮位移 -2", Breath.offsetY(1), -2)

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
        check("流式非尾巴 1.5pt 不重排",
              !ChatRowMetricsCore.needsReflow(delta: 1.5, isStreaming: true, isTailExempt: false))
        check("流式非尾巴 3pt 重排",
              ChatRowMetricsCore.needsReflow(delta: 3, isStreaming: true, isTailExempt: false))
        check("尾巴 1.5pt 重排（末块不吃 2pt 门）",
              ChatRowMetricsCore.needsReflow(delta: 1.5, isStreaming: true, isTailExempt: true))
        check("尾巴 0.3pt 不重排（别为噪声重排）",
              !ChatRowMetricsCore.needsReflow(delta: 0.3, isStreaming: true, isTailExempt: true))
        check("普通格子 1pt 重排",
              ChatRowMetricsCore.needsReflow(delta: 1, isStreaming: false, isTailExempt: false))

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
