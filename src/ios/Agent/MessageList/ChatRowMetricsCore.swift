import Foundation

/// 消息行的宽度账——纯算术部分。
///
/// 为什么单独抽出来：这几条减法就是「估算」和「渲染」之间最容易分家的地方
/// （以前 cell 边距、头像列、Spacer、气泡内边距各写一份，估计宽度偏窄，
/// 行数算多，滚动时格子先按错高度占位再被纠正，看起来是叠字双影）。
/// 抽成不依赖 UIKit / 不读主题的纯函数，才能放进 CI 真跑，把每条减法钉死。
///
/// 真实取值由 `ChatRowMetrics` 从主题里读出来传进来；这里只管算。
enum ChatRowMetricsCore {
    /// 助手正文可排版宽度。
    ///
    /// 渲染链：cell 左右各 `cellPadding` → 头像列（头像 + 头像↔气泡间距）
    /// → 气泡左右各 `bubblePadding`。平铺/文稿形态没有气泡底，不吃后一项。
    static func assistantTextWidth(containerWidth: CGFloat,
                                    cellPadding: CGFloat,
                                    avatarColumn: CGFloat,
                                    bubblePadding: CGFloat,
                                    bubbled: Bool) -> CGFloat {
        let base = containerWidth - 2 * cellPadding - avatarColumn
        let text = bubbled ? base - 2 * bubblePadding : base
        return max(text, 100)
    }

    /// 我的气泡这一列的最大外宽（不含气泡内边距）。
    ///
    /// 渲染链：cell 左右各 `cellPadding` → Spacer(minLength:) → 间距 `gap`
    /// → 气泡 → 间距 `gap` → 头像。头像列已含「气泡↔头像」那一个 gap，
    /// 所以这里只再加 Spacer 和气泡之间那一个。
    static func userBubbleMaxWidth(containerWidth: CGFloat,
                                   cellPadding: CGFloat,
                                   leadingSpacer: CGFloat,
                                   gap: CGFloat,
                                   avatarColumn: CGFloat) -> CGFloat {
        containerWidth - 2 * cellPadding - leadingSpacer - gap - avatarColumn
    }

    /// 高度修正时要补多少滚动偏移。
    ///
    /// 只补「长到视口上沿以上的那一截」：格子整个在上沿以上补全量；跨过上沿
    /// 按露出比例补；整个在视口内（含下沿以下）不补。整段补 Δ 会把视口推走
    /// 一截，滚动中反复跳——这是上一版的问题。
    ///
    /// - Parameters:
    ///   - delta: 这一格的高度变化（正=长高，负=收缩）
    ///   - cellTop: 这一格顶边在内容坐标系里的 y
    ///   - cellHeight: 这一格原来的高度（用来算比例；≤1 时按「在上沿以上就全补」）
    ///   - viewportTop: 视口上沿在内容坐标系里的 y（= contentOffset.y）
    static func compensatedDelta(delta: CGFloat,
                                 cellTop: CGFloat,
                                 cellHeight: CGFloat,
                                 viewportTop: CGFloat) -> CGFloat {
        guard delta != 0 else { return 0 }
        // 这一格露出在视口上沿以上的高度。负值（整格在视口内）夹到 0。
        let aboveHeight = min(cellTop + cellHeight, viewportTop) - cellTop
        let ratio: CGFloat
        if cellHeight > 1 {
            ratio = min(max(aboveHeight / cellHeight, 0), 1)
        } else {
            // 零高/极矮格子没法算比例：整格在上沿以上就全补，否则不补。
            // 注意判 cellTop 而不是 aboveHeight——零高格子的 aboveHeight 恒为 0。
            ratio = cellTop < viewportTop ? 1 : 0
        }
        return delta * ratio
    }

    /// 实时高度要补的差额。
    ///
    /// 目标值是绝对的：base 应该等于 max(已提交高度, 实时高度) + 固定项。
    /// 实时高度分步上报（100→120→130），每次补 (live-committed) 会补成
    /// 20+30=50，比实际多一截——最后一格被顶飘。只补差额。
    static func incrementalDelta(target: CGFloat, applied: CGFloat) -> CGFloat {
        target - applied
    }

    /// 我的气泡里文字可排版的最大宽度。
    static func userTextWidth(containerWidth: CGFloat,
                              cellPadding: CGFloat,
                              leadingSpacer: CGFloat,
                              gap: CGFloat,
                              avatarColumn: CGFloat,
                              bubblePadding: CGFloat) -> CGFloat {
        max(userBubbleMaxWidth(containerWidth: containerWidth,
                               cellPadding: cellPadding,
                               leadingSpacer: leadingSpacer,
                               gap: gap,
                               avatarColumn: avatarColumn)
            - 2 * bubblePadding, 80)
    }

    // MARK: - 流式首块的种子高度

    /// 文本视图自己的上下内边距（UITextView textContainerInset 4+4）。
    /// precalc 的测高值已含这部分，启发式也必须加同一笔，否则种子比实测矮 8。
    static let textViewVerticalInsets: CGFloat = 8

    /// 一个字符占几个「半角单位」。全角（中日韩、全角标点）2，半角 1。
    ///
    /// 以前启发式一律按半角算行数：中文每字实际占一个字宽，按半个算就少算
    /// 一倍行数，三行中文估成两行——首块种子系统性偏矮的另一半在这。
    static func columnUnits(of scalar: Unicode.Scalar) -> Int {
        let v = scalar.value
        switch v {
        case 0x1100...0x115F,      // Hangul Jamo
             0x2E80...0x2EFF,      // CJK 部首补充
             0x2F00...0x2FDF,      // 康熙部首
             0x3000...0x303E,      // CJK 标点
             0x3041...0x33FF,      // 假名 / 注音 / CJK 兼容
             0x3400...0x4DBF,      // CJK 扩展 A
             0x4E00...0x9FFF,      // CJK 基本区
             0xA000...0xA4CF,      // 彝文
             0xAC00...0xD7A3,      // 韩文音节
             0xF900...0xFAFF,      // CJK 兼容汉字
             0xFE10...0xFE19,      // 竖排标点
             0xFE30...0xFE6F,      // CJK 兼容形式
             0xFF00...0xFF60,      // 全角 ASCII
             0xFFE0...0xFFE6,      // 全角符号
             0x1F300...0x1FAFF,    // emoji
             0x20000...0x3FFFD:    // CJK 扩展 B 以后
            return 2
        default:
            return 1
        }
    }

    /// 一行文字折成几个排版行。
    ///
    /// 半角字的宽度按 0.5 个字号算（和以前 `tw/(scale*0.5)` 同一个经验值），
    /// 全角字按 1 个字号。换算成「列」以后一次除法就够，不再逐字累加。
    static func wrappedLineCount(columnUnits: Int,
                                 availableWidth: CGFloat,
                                 fontSize: CGFloat) -> Int {
        guard availableWidth > 0, fontSize > 0, columnUnits > 0 else { return 1 }
        // 半角一列 = 0.5 个字号宽。
        let columnsPerLine = availableWidth / (fontSize * 0.5)
        return max(1, Int(ceil(CGFloat(columnUnits) / columnsPerLine)))
    }

    /// 空行（markdown 段落分隔）在渲染层的实际高度。
    ///
    /// MarkdownNSRenderer 的段落 bottomMargin 是 12，段间 spacing 取
    /// `max(当前 topMargin, 上一段 bottomMargin)`，所以两个段落之间实际是
    /// 12pt 空隙。以前启发式把空行算成「半个行高」（13pt 字号下 7.75pt），
    /// 多段流式内容每多一段就少算 4pt 多。
    static let paragraphGap: CGFloat = 12

    /// 一段正文占的高度：折出来的行数 × 字体行高 + 行间行距。
    ///
    /// 和渲染层同一条账：UITextView 的一行就是字体 lineHeight，行与行之间
    /// 再吃 paragraphStyle.lineSpacing（最后一行后面没有）。以前启发式用
    /// `scale * 1.4` 凑行高、还只算 `行数 × 行高`，两头都对不上。
    static func paragraphHeight(columnUnits: Int,
                                availableWidth: CGFloat,
                                fontSize: CGFloat,
                                fontLineHeight: CGFloat,
                                lineSpacing: CGFloat) -> CGFloat {
        let n = wrappedLineCount(columnUnits: columnUnits,
                                 availableWidth: availableWidth,
                                 fontSize: fontSize)
        return CGFloat(n) * fontLineHeight + CGFloat(n - 1) * max(0, lineSpacing)
    }

    /// 流式首块的种子高度，和 precalc 用同一份垂直账。
    ///
    /// precalc（已有 attributed string 那条路）算的是：
    ///   `文本高度(含 textView insets 8) + 气泡上下留白 + 多段/贴纸额外`
    /// 启发式以前只算「行数 × 行高 + 4」，气泡留白、多段、贴纸全没算，
    /// 单行种子 30pt 对实测 47pt——首块先吃间距再压下一格，就是气泡粘连。
    ///
    /// 头像列下限：气泡那一行是 HStack{头像(顶部再留 2pt), 气泡}，行高不可能
    /// 比头像还矮。空/极短内容时这条下限就是真实高度。
    static func textBlockSeedHeight(textHeight: CGFloat,
                                    textInsets: CGFloat,
                                    bubbleVertical: CGFloat,
                                    segmentExtra: CGFloat,
                                    avatarFloor: CGFloat) -> CGFloat {
        max(textHeight + textInsets + bubbleVertical + segmentExtra, avatarFloor)
    }

    /// 回合摘要行（TurnSummaryRow）的高度：上下各 `verticalPadding`
    /// + 图标/文字里高的那个 + 底部 `bottomGap`。
    /// 以前写死 44，实测约 47——差的就是这 3pt 没进种子。
    static func turnSummaryHeight(iconSide: CGFloat,
                                  textLineHeight: CGFloat,
                                  verticalPadding: CGFloat,
                                  bottomGap: CGFloat) -> CGFloat {
        max(iconSide, textLineHeight) + 2 * verticalPadding + bottomGap
    }

    /// 底部留白：最后一条消息和输入栏之间的呼吸距离。
    ///
    /// 以前裸写 +8，她看首块粘连时提议「最新消息离输入栏远一点」。
    /// 只调留白常量，不往格子高度里加——粘不粘是种子高度的事，不是留白的事。
    static func bottomBreathingRoom(messageSpacing: CGFloat) -> CGFloat {
        max(16, messageSpacing + 8)
    }

    // MARK: - 行高唯一入口

    /// 一行的内容规格。种子、估算、收尾重测都从这里拿高度，
    /// 不许再在三个地方各写一份公式（旧账：种子矮 2pt、footer 估 4）。
    enum RowHeightSpec {
        /// 正文块：TextKit 实测高 + 文本视图 insets + 气泡/平铺上下留白 + 贴纸/多段额外。
        case textBlock(textHeight: CGFloat, textInsets: CGFloat,
                       bubbleVertical: CGFloat, segmentExtra: CGFloat,
                       avatarFloor: CGFloat)
        /// 贴纸块：按图本身的像素宽高比预占位（渲染层同一份比例）。
        case sticker(height: CGFloat, gap: CGFloat)
        /// 工具胶囊：固定 36（视图无额外 padding），模型可覆盖。
        case toolCapsule(height: CGFloat)
        /// 回合摘要行：图标/文字高 + 上下留白 + 底缝。
        case turnSummary(iconSide: CGFloat, textLineHeight: CGFloat,
                         verticalPadding: CGFloat, bottomGap: CGFloat)
        /// footer：错误/继续 48，黄标/用量 24，空 0。
        case footer(hasError: Bool, hasResume: Bool, hasRetryMarker: Bool, hasUsage: Bool)
        /// 已知固定高度（时间分隔、系统信息等）。
        case fixed(CGFloat)
        /// 零高（头像行等）。
        case empty
    }

    static func rowHeight(_ spec: RowHeightSpec) -> CGFloat {
        switch spec {
        case let .textBlock(textHeight, textInsets, bubbleVertical, segmentExtra, avatarFloor):
            return textBlockSeedHeight(textHeight: textHeight,
                                       textInsets: textInsets,
                                       bubbleVertical: bubbleVertical,
                                       segmentExtra: segmentExtra,
                                       avatarFloor: avatarFloor)
        case let .sticker(height, gap):
            return max(0, height) + max(0, gap)
        case let .toolCapsule(height):
            return max(0, height)
        case let .turnSummary(iconSide, textLineHeight, verticalPadding, bottomGap):
            return turnSummaryHeight(iconSide: iconSide,
                                     textLineHeight: textLineHeight,
                                     verticalPadding: verticalPadding,
                                     bottomGap: bottomGap)
        case let .footer(hasError, hasResume, hasRetryMarker, hasUsage):
            return ChatBehaviorCore.footerHeightEstimate(hasError: hasError, hasResume: hasResume,
                                                         hasRetryMarker: hasRetryMarker, hasUsage: hasUsage)
        case let .fixed(h):
            return max(0, h)
        case .empty:
            return 0
        }
    }

    /// 逐行堆叠——全表唯一的 y 累加实现。prepare() 与不变量断言共用同一份。
    /// 任何一行高度变了，下一行的 top 就从这一行的 bottom 重新起算，
    /// 因此 frame 之间不可能交叠；测试拿它证明这一点。
    static func stackedFrames(heights: [CGFloat],
                              spacingAfter: [CGFloat],
                              width: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        frames.reserveCapacity(heights.count)
        var y: CGFloat = 0
        for (i, raw) in heights.enumerated() {
            let h = max(0, raw)
            frames.append(CGRect(x: 0, y: y, width: width, height: h))
            y += h
            if i < spacingAfter.count { y += max(0, spacingAfter[i]) }
        }
        return frames
    }

    /// 所有行 frame 两两不交（按 top 排序后相邻检查即可）。
    static func framesAreDisjoint(_ frames: [CGRect]) -> Bool {
        guard frames.count > 1 else { return true }
        for i in 1..<frames.count where frames[i].minY < frames[i - 1].maxY - 0.01 {
            return false
        }
        return true
    }

    // MARK: - 表情包（贴纸）

    /// 贴纸长边固定尺寸。渲染和估算读同一个数。
    static let stickerMaxSide: CGFloat = 130

    /// 贴纸和上下文的间距（渲染层 VStack 的 spacing，单源）。
    static let stickerGapAssistant: CGFloat = 8        // 文字气泡 + 表情包
    static let stickerGapMixedCode: CGFloat = 10       // 代码气泡 + 表情包
    static let stickerGapUser: CGFloat = 6             // 我的气泡 + 表情包

    /// 图片解不出来时的占位边长（渲染层那个 80×80 的框）。
    static let stickerPlaceholderSide: CGFloat = 80

    /// 已删除表情包占位的高度（那枚小胶囊）。
    static let stickerDeletedPlaceholderHeight: CGFloat = 30

    /// 表情包显示尺寸：**长边固定 maxSide**，短边按图片宽高比算。
    ///
    /// 以前只给 `.frame(maxWidth:maxHeight:)` 上限：小图源和极端宽高比的图
    /// 渲染出来只有几十 pt，而种子永远按 130 算——下面留一大块空白，收缩
    /// 又被推迟，空白就赖在屏幕上。
    ///
    /// - Parameter pixelSize: 图片像素宽高；nil（解不出/已删除）→ 用占位尺寸。
    static func stickerDisplaySize(pixelSize: (width: CGFloat, height: CGFloat)?,
                                   maxSide: CGFloat = stickerMaxSide) -> CGSize {
        guard let px = pixelSize, px.width > 0, px.height > 0 else {
            return CGSize(width: stickerPlaceholderSide, height: stickerPlaceholderSide)
        }
        let longSide = max(px.width, px.height)
        let scale = maxSide / longSide
        return CGSize(width: (px.width * scale).rounded(),
                      height: (px.height * scale).rounded())
    }

    /// 表情包在格子里实际占的高度（显示高 + 和上文的间距）。
    static func stickerBlockHeight(pixelSize: (width: CGFloat, height: CGFloat)?,
                                   gap: CGFloat) -> CGFloat {
        stickerDisplaySize(pixelSize: pixelSize).height + gap
    }

    // MARK: - 输入栏思考小点（三个轮流亮）

    /// 三个小点：直径 7、间距 6，只做透明度轮流亮，不缩放、不上下沉。
    /// 节奏沿用她 12-15 确认过的那组：完整循环 1.35 秒、第二个延迟 0.18、
    /// 第三个 0.36、最亮在循环 45% 处、ease-in-out。
    /// 渲染层和 CI 断言读同一份。
    enum ThinkingDots {
        /// 每个小点的直径。
        static let dotSize: CGFloat = 7
        /// 三个小点之间的间距。
        static let spacing: CGFloat = 6
        /// 一个完整循环的时长（秒）。不是「来回」的半程。
        static let cycle: Double = 1.35
        /// 第二个 / 第三个的启动延迟（秒）。
        static let delays: [Double] = [0, 0.18, 0.36]
        /// 最亮出现在一个循环的 45% 处。
        static let peakAt: Double = 0.45
        /// 最暗 / 最亮透明度。只动透明度，不动大小和位置。
        static let minOpacity: Double = 0.25
        static let maxOpacity: Double = 1.0
        /// 减弱动态效果时的静止透明度。
        static let staticOpacity: Double = 0.85

        /// 第 index 个点在 elapsed 秒时的循环相位（0…1，0 = 最暗起点）。
        static func phase(elapsed: Double, index: Int) -> Double {
            let i = min(max(index, 0), delays.count - 1)
            var t = (elapsed - delays[i]).truncatingRemainder(dividingBy: cycle)
            if t < 0 { t += cycle }
            return t / cycle
        }

        /// 相位 → 亮度（0 最暗，1 最亮）。0 → 0.45 用 ease-in-out 升到 1，
        /// 0.45 → 1 再 ease-in-out 落回 0。整条曲线在 1.35 秒里只走一趟。
        static func value(at phase: Double) -> Double {
            let p = min(max(phase, 0), 1)
            if p <= peakAt {
                return easeInOut(p / peakAt)
            }
            return easeInOut((1 - p) / (1 - peakAt))
        }

        /// 标准 ease-in-out（smoothstep）。
        static func easeInOut(_ x: Double) -> Double {
            let t = min(max(x, 0), 1)
            return t * t * (3 - 2 * t)
        }

        static func opacity(_ v: Double) -> Double {
            minOpacity + (maxOpacity - minOpacity) * v
        }
    }

    // MARK: - 行高选择与合并重排门（layout 的生产路径，CI 真跑）

    /// `prepare()` 给这一格选高度：已测 > 预高 > 估算 > 兜底。
    ///
    /// [收尾重测] 生成结束时只清 heightCache 是不够的：下一句会退回
    /// precalc / estimated 的旧种子，按旧高度再排一次，1–2pt 的缝还是没了。
    /// 收尾必须把三者一起清掉（见 `invalidateForRemeasure`），这条选择函数
    /// 让「清了哪些」这件事本身可被测试：三样都为 nil 时它必须落到 fallback，
    /// 不许从别处捡回种子。
    static func preferredRowHeight(cached: CGFloat?,
                                   precalc: CGFloat?,
                                   estimated: CGFloat?,
                                   fallback: CGFloat) -> CGFloat {
        if let cached { return cached }
        if let precalc { return precalc }
        if let estimated { return estimated }
        return fallback
    }

    /// 高度修正要不要触发一次合并重排（prepare()）。
    ///
    /// [真实高度当权威 12-19] 任何被收下的高度变化（>0.5pt）都要重排，
    /// 不再按「流式 / 尾巴」分门：旧的 needsReflow(delta:isStreaming:isTailExempt:)
    /// 双门已删，切到这一条。
    static func needsReflow(delta: CGFloat) -> Bool {
        abs(delta) > 0.5
    }

    // MARK: - 固定高度行的地板

    /// 回合摘要行允许的最小高度：真实 47（图标 21 + 上下 8 + 底 10），
    /// 留 2pt 余量。memo 里低于它的值一定是毒测量（空内容/旧内容被记进来），
    /// 直接丢弃。
    static let turnSummaryFloor: CGFloat = 45

    /// [memo 合理性下限] 固定高度行的 memo 低于已知最小值就丢弃。
    ///
    /// key 前缀和 `contentKey(for:)` 对齐："ts:" 回合摘要行、"t:" 时间胶囊。
    /// 其他行（文本块、贴纸、代码卡）高度本来就随内容变，不做下限。
    static func memoIsPlausible(key: String, height: CGFloat) -> Bool {
        height >= memoFloor(forKey: key)
    }

    /// 固定高度行的最低合法高度；普通行返回 0（没有地板）。
    static func memoFloor(forKey key: String) -> CGFloat {
        if key.hasPrefix("ts:") { return turnSummaryFloor }
        if key.hasPrefix("t:") { return 30 }   // 时间胶囊 ~34
        return 0
    }

    /// [吸收不许残留] 真正能从 base inset 里扣掉的吸收量。
    ///
    /// absorbed 是「输入栏已经变矮、去抖还没提交」那段已经让出去的高度。
    /// 一旦实时高度长回来（或者提交落地），它必须跟着收；否则 base 永远
    /// 比真实输入栏矮一截，最后一行就被切在输入栏下面。
    static func effectiveAbsorbed(absorbed: CGFloat,
                                  committed: CGFloat,
                                  live: CGFloat) -> CGFloat {
        // 实时高度未知（还没报过）：吸收量原样保留，别凭空抹掉。
        guard live > 0 else { return max(0, absorbed) }
        return min(max(0, absorbed), max(0, committed - live))
    }

    /// Which part of a composer shrink that the debounce has not committed yet has
    /// already been taken out of the list's bottom inset.
    ///
    /// With the inset still at the pre-send height, each appended row was pinned
    /// against a line that no longer existed and pushed the conversation up by its
    /// own height; when the debounce landed, the whole shrink was applied in one
    /// frame and the conversation dropped back.
    ///
    /// Rule: when a pin is about to scroll the content up by `reach` points and the
    /// composer is known to be shorter than the inset assumes, take up to `reach`
    /// points of that shrink out of the inset first. The new rows then fill the
    /// space the composer released and the content above them stays where it is.
    ///
    /// 输入栏收缩吸收（纯记账，CI 真跑）。
    ///
    /// 为什么搬进来：这段逻辑以前在 MessageListInfrastructure 里，只能靠
    /// XCTest（CI 不执行）验；而它管的是「发送时 inset 掉两次」这个真机上
    /// 看得见的问题，必须能被 CI 钉住。
    struct ComposerShrinkAbsorption {
        /// The debounced composer height the list's base inset is built from.
        private(set) var committed: CGFloat = 0
        /// Points of a not-yet-committed shrink already removed from the inset.
        private(set) var absorbed: CGFloat = 0

        /// The debounced height as the list sees it on every update.
        ///
        /// [长高提交不清吸收] 只有「提交值追到实时值」（去抖终于落地了那段收缩）
        /// 才把吸收清零——那一刻新高度已经把收缩算进去了，剩余落差才是该掉的量。
        /// 输入栏长高（她回复期间打下一句）也会让提交值变，但方向是往上：这时清掉
        /// 吸收，inset 会在同一帧里跳上去一截，就是她看到的「一帧跳」。
        mutating func noteCommitted(_ height: CGFloat, live: CGFloat = 0) {
            guard abs(height - committed) > 0.5 else { return }
            committed = height
            if live > 0 {
                // 提交追上了实时高度 = 收缩已经落定，吸收作废；
                // 提交高于实时 = 长高提交，吸收量留着，但不超过新的收缩窗口。
                if height <= live + 0.5 {
                    absorbed = 0
                } else {
                    absorbed = min(absorbed, height - live)
                }
            } else {
                absorbed = 0
            }
        }

        /// Shrink the composer has reported and no row has consumed yet.
        func pending(live: CGFloat) -> CGFloat {
            guard live > 0 else { return 0 }
            return max(0, committed - live - absorbed)
        }

        /// A pin is about to scroll the content up by `reach`. Returns how many
        /// points to take out of the bottom inset before it does (0 = none).
        mutating func absorb(live: CGFloat, reach: CGFloat) -> CGFloat {
            let take = min(pending(live: live), reach)
            guard take > 0.5 else { return 0 }
            absorbed += take
            return take
        }

        /// [发送落定] 发送这一下把整个未落定的收缩一次性吃进 inset。
        ///
        /// 等 380ms 去抖提交就是两段落位：先被新行吃掉一段、提交时 inset 再掉一段。
        /// 发送时全额吸收，提交落地时 base 已经等于新高度，第二段就没了。
        mutating func absorbRemainder(live: CGFloat) -> CGFloat {
            let take = pending(live: live)
            guard take > 0.5 else { return 0 }
            absorbed += take
            return take
        }

        /// [吸收不许残留] 把多记的吸收量直接退掉（调用方负责把对应高度加回
        /// baseBottomInset）。用于「提交已落地 / 实时高度已长回」这种账已经
        /// 不该再挂着的状态——残留的 absorbed 会让 inset 永远短一截。
        mutating func returnAbsorbed(_ amount: CGFloat) {
            guard amount > 0 else { return }
            absorbed = max(0, absorbed - amount)
        }

        /// The live height changed. If the composer grew back above what was
        /// absorbed against, returns the points to give back to the inset.
        mutating func release(live: CGFloat) -> CGFloat {
            let allowed = live > 0 ? max(0, committed - live) : 0
            guard absorbed > allowed + 0.5 else { return 0 }
            let give = absorbed - allowed
            absorbed = allowed
            return give
        }
    }
}

/// 消息列表的行为判定——不碰 UIKit，只做归属和取舍。
///
/// 放进 ChatRowMetricsCore.swift 是为了 CI 的 standalone 断言能真跑：
/// 「谁是正在生成的那条」「空汇总行占不占高」「收尾重测挑哪几格」
/// 「推迟的高度还算不算数」这些以前散在视图里、只能靠眼睛看，
/// 现在抽成纯函数，视图和测试读同一份。
enum ChatBehaviorCore {
    /// 收尾重测/尾部豁免认的行类别。
    enum TailRowKind: Equatable {
        case block
        case toolGroup
        case summary
        case footer
        case other
    }

    struct TailRow: Equatable {
        let index: Int
        let messageId: UUID
        let kind: TailRowKind
        /// 这一行属于她发的那条消息。收尾重测从最后一条 user 气泡
        /// （含它自己）一直测到列表末尾。
        var isUser: Bool = false
    }

    /// 最后一条 assistant 消息（排队中的 user 气泡不算）。
    static func lastAssistantId(_ messages: [(id: UUID, isAssistant: Bool)]) -> UUID? {
        messages.last(where: { $0.isAssistant })?.id
    }

    /// 正在生成/重试的那条 assistant。整轮在跑时它才是黄标和工作态的主人，
    /// 不按列表最后一条认——排队的气泡会排在它后面。
    static func activeReplyId(_ messages: [(id: UUID, isAssistant: Bool)],
                              isProcessing: Bool) -> UUID? {
        guard isProcessing else { return nil }
        return lastAssistantId(messages)
    }

    /// 汇总行要不要占一格。
    ///
    /// 生成中、纯思考、还没有任何工具说明时——不渲染也不许占高。
    /// 但只要有工具成员，这一行就是这组工具的唯一入口，必须留着。
    static func showsTurnSummaryRow(text: String, isWorking: Bool, hasToolMembers: Bool) -> Bool {
        if !text.isEmpty { return true }
        if isWorking { return hasToolMembers }
        return true
    }

    /// 收尾重测目标 = 整个尾巴。
    ///
    /// 以前只挑最后一条 assistant 的末块/工具组/汇总/footer，她那一条
    /// user 气泡、连发里的非末块、图块永远不在名单里，冻住的矮高度没人
    /// 解冻，尾巴就叠在一起。现在按成熟产品的做法「测可见尾段」：
    /// 从最后一条 user 气泡（含）到列表末尾全部重测；再并上还在跑工具的
    /// 旧回合——排队时它的行可能排在她气泡之前，但内容还在长。
    static func remeasureTargets(rows: [TailRow],
                                 activeMessageId: UUID?,
                                 liveMessageIds: Set<UUID>) -> Set<Int> {
        var out: Set<Int> = []
        if let lastUser = rows.lastIndex(where: { $0.isUser }) {
            for row in rows[lastUser...] { out.insert(row.index) }
        }
        var ids = liveMessageIds
        if let activeMessageId { ids.insert(activeMessageId) }
        for id in ids {
            for row in rows where row.messageId == id { out.insert(row.index) }
        }
        return out
    }

    /// 真实高度是唯一权威，这条决定 UIKit 会不会问 invalidationContext。
    ///
    /// - 比她现在的 frame 高：无条件收（旧的 2pt 门 / 尾巴 0.5pt 门已删）。
    ///   格子说内容要这么高，就必须重排，否则下一行会压上来。
    /// - 内容指纹变了（文字长度/贴纸/工具状态）：收缩也收，旧高度已经
    ///   不属于这份内容。
    /// - 内容没变又只是收缩：忽略（滚动中防抖的最小部分，缓存继续当估高）。
    static func shouldAcceptSelfSize(frameHeight: CGFloat,
                                     preferredHeight: CGFloat,
                                     contentChanged: Bool) -> Bool {
        let delta = preferredHeight - frameHeight
        if delta > 0.5 { return true }
        if contentChanged { return delta < -0.5 }
        return false
    }

    /// 迟到的摘要任务能不能写：回合代次必须还是发起时那一代。
    static func shouldApplyTurnSummary(capturedRevision: Int, currentRevision: Int) -> Bool {
        capturedRevision == currentRevision
    }

    /// footer 的真实估算高度：错误/继续条 48，黄标/用量 24，空 0。
    /// 以前一律给 4，她上滑时内容高度会短一截。
    static func footerHeightEstimate(hasError: Bool, hasResume: Bool,
                                     hasRetryMarker: Bool, hasUsage: Bool) -> CGFloat {
        if hasError || hasResume { return 48 }
        if hasRetryMarker || hasUsage { return 24 }
        return 0
    }

    /// 一次性迁移：老安装存过的 autoFocus=true（旧默认）重置为关。
    /// 带版本标记只跑一次；之后她再打开就尊重她。
    enum AutoFocusMigration {
        static let valueKey = "chat.autoFocusAfterReply"
        static let markerKey = "chat.autoFocusAfterReply.migratedDefaultOff"

        @discardableResult
        static func runIfNeeded(defaults: UserDefaults) -> Bool {
            guard !defaults.bool(forKey: markerKey) else { return false }
            defaults.set(false, forKey: valueKey)
            defaults.set(true, forKey: markerKey)
            return true
        }
    }
}
