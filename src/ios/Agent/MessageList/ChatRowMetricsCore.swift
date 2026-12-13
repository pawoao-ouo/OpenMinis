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
}
