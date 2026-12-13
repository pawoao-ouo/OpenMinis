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
