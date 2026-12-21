//
//  TogetherSkin.swift
//  MinisApp
//
//  一起听 · 文案层 + 壁纸明暗层。
//
//  结构层定死（六屏布局、坐标、动效曲线），颜色一律从 App 主题派生：
//  换 minis-theme 这一页跟着变，代码里没有裸色值。
//  曾经还有一层自己的覆盖 together/skin.json（vinylDepth 等）：
//  没有任何代码读它，shell 侧的 `together set skin.xxx` 在仓库里也没有实现——
//  调不到的配置不是配置，是藏 bug 的地方，整层删了（2026-10-27 重建）。
//  全局主题管基础色，这一层管"这一间屋子"的味道。
//

import SwiftUI
import UIKit

// MARK: - 身份
//
// 头像引用只在这里取一次。AI 走通讯录当前人设（SOUL.icon 只是镜像），
// 用户走「我自己」档案。别的地方不许再各写一套取法。

// 会话人设注入:AIChatView 把当前会话绑的人设带进来,
// 没带就回落全局当前人设,行为不变。
private struct TogetherPersonaIDKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var togetherPersonaId: String? {
        get { self[TogetherPersonaIDKey.self] }
        set { self[TogetherPersonaIDKey.self] = newValue }
    }
}

@MainActor
enum TogetherIdentity {
    /// 回答的人的头像：会话人设优先（avatar → SOUL icon），
    /// 只有会话和全局都没定才落到全局缓存图标。绝不写死。
    static func aiIcon(sessionPersonaId: String? = nil) -> String? {
        let id = SoulStore.displayPersonaId(sessionPersonaId)
        if let p = PersonaStore.shared.personas.first(where: { $0.id == id }),
           let a = p.avatar, !a.isEmpty {
            return a
        }
        return SoulStore.displayIcon(for: id) ?? SoulStore.cachedMetadata.icon
    }

    static var userIcon: String? {
        PersonaStore.shared.personas
            .first(where: { $0.id == PersonaStore.userProfilePersonaID })?
            .avatar
    }
}

// MARK: - 文案
//
// 一处集中，全部走本地化。改文案只改这里，不在六个视图里找。
// 名字永远是变量：出现人的地方用 ChatAddressing，不写死。

enum TogetherCopy {
    static var title: String { AppLocalized("Together", comment: "一起听 · 面板标题") }
    /// 空状态里的"回答的人"从调用方传进来，跟同一个会话人设。
    /// TogetherCopy 是静态的、读不到环境变量，不许在这里偷偷读全局人设名。
    @MainActor static func emptyTitle(_ aiName: String) -> String {
        String(format: AppLocalized("%@'s library is empty", comment: "一起听 · 空状态标题"), aiName)
    }
    @MainActor static func emptyHint(_ aiName: String) -> String {
        String(format: AppLocalized("Add a song, or ask %@ to add one.", comment: "一起听 · 空状态说明"), aiName)
    }
    /// 喜欢列表空了 ≠ 歌库空了,不能共用一句。
    static var likedEmpty: String { AppLocalized("Nothing liked yet", comment: "一起听 · 喜欢空态") }
    /// 单曲缺标题时的占位,与"歌库为空"不是一回事,拆开。
    static var untitledTrack: String { AppLocalized("Untitled track", comment: "一起听 · 缺标题占位") }
    static var untitledPlaylist: String { AppLocalized("Untitled", comment: "一起听 · 新歌单默认名") }
    static var newPlaylist: String { AppLocalized("New playlist", comment: "一起听 · 新建") }
    static var myPlaylists: String { AppLocalized("My playlists", comment: "一起听 · 歌单库标题") }
    /// 一张歌单都还没有。和"曲库空"不是一回事,不能共用 noSongsYet。
    static var noPlaylists: String { AppLocalized("No playlists yet", comment: "一起听 · 歌单空态") }
    static var playAll: String { AppLocalized("Play all", comment: "一起听 · 播放全部") }
    static var edit: String { AppLocalized("Edit", comment: "一起听 · 编辑") }
    static var done: String { AppLocalized("Done", comment: "一起听 · 完成") }
    static var deletePlaylist: String { AppLocalized("Delete this playlist", comment: "一起听 · 删歌单") }
    static var playlistName: String { AppLocalized("Playlist name", comment: "一起听 · 歌单名") }
    static var addSongs: String { AppLocalized("Add songs", comment: "一起听 · 加歌") }
    /// 播不了：点了哪首、为什么、接下来怎么办，三样全说。
    /// 标题空的（元数据没扫出来）就用占位标题，不报一个空名字。
    /// 不标 @MainActor：只做 AppLocalized + String(format:)，都是非隔离的；
    /// TogetherStore.play() 是同步非隔离上下文，必须能直接调它——
    /// 标了 @MainActor 就会在那条同步路径上编不过，异步跳 MainActor
    /// 反而会让报错 toast 滞后、还可能打乱调用方的顺序。
    static func trackFileMissing(_ title: String) -> String {
        let name = title.isEmpty ? untitledTrack : title
        return String(format: AppLocalized("%@ couldn't be played — its file is missing. Choose another song.", comment: "一起听 · 文件不见了"), name)
    }
    static var handoff: String { AppLocalized("Hand the remote to", comment: "一起听 · 递遥控器") }
    static var noSongsYet: String { AppLocalized("Nothing here yet", comment: "一起听 · 空列表") }
    static var noLyrics: String { AppLocalized("No lyrics for this one", comment: "一起听 · 没有歌词") }
    static var noLyricsHint: String { AppLocalized("Leave a line and it will loop here", comment: "一起听 · 没歌词时的提示") }
    static var oneLineOnly: String { AppLocalized("One line per listen — you've already left one", comment: "一起听 · 本轮已经刻过一句") }
    /// 壁纸槽的按钮：换的是壁纸，不是封面，文案不许混。
    static var changeWallpaper: String { AppLocalized("Change wallpaper", comment: "一起听 · 更换壁纸") }
    static var removeFromPlaylist: String { AppLocalized("Remove from playlist", comment: "一起听 · 从歌单移除") }
    /// 删歌不可逆，确认框必须把后果说清楚。
    static var searchSongOrArtist: String { AppLocalized("Search title or artist", comment: "一起听 · 搜索歌名或歌手") }
    static var queueTitle: String { AppLocalized("Playing Queue", comment: "一起听 · 播放队列") }
    static var historyEchoes: String { AppLocalized("Echo Wall", comment: "一起听 · 历史回声墙") }
    // MARK: - 重建新增文案（全部走本地化，不许在视图里写死）
    static var endOfQueue: String { AppLocalized("End of the queue", comment: "一起听 · 到队尾了") }
    static var unplayableTrack: String { AppLocalized("Couldn't play this song", comment: "一起听 · 播不出来的歌") }
    static var cancel: String { AppLocalized("Cancel", comment: "一起听 · 取消") }
    static var restore: String { AppLocalized("Restore", comment: "一起听 · 恢复") }
    static var deletedPlaylists: String { AppLocalized("Deleted playlists", comment: "一起听 · 已删除的歌单") }
    static var browseSongs: String { AppLocalized("Browse songs", comment: "一起听 · 去曲库看看") }
    /// 曲库那张入口卡的标题。是个名词(和"喜欢的音乐"并列),不是一句"去看看"。
    static var libraryTitle: String { AppLocalized("Library", comment: "一起听 · 曲库") }
    static var nothingPlaying: String { AppLocalized("Nothing playing", comment: "一起听 · 什么都没在放") }
    static var fileMissing: String { AppLocalized("This song's file is missing", comment: "一起听 · 文件不见了") }
    /// 刻字那一栏的输入框占位。不能和分区标题同一句(同一个词干两件事,看着像没做完)。
    static var leaveALineHint: String { AppLocalized("Write a line at this second", comment: "一起听 · 刻字输入框占位") }
    // [T-room-copy 11-11] 这三条是补断线的:空态说了别处的字、失败一声不吭。
    static var noEchoes: String { AppLocalized("Nothing echoing yet", comment: "一起听 · 回声墙空态") }
    static var saveFailed: String { AppLocalized("Could not save, try again", comment: "一起听 · 没存上") }
    static var takeBack: String { AppLocalized("Take it back", comment: "一起听 · 遥控自己接回来") }
    static var takeRemote: String { AppLocalized("Take the remote", comment: "一起听 · 接过遥控器") }
    static var handoffFailed: String { AppLocalized("Could not reach you, try again", comment: "一起听 · 遥控没递出去") }
    static var queueEmptyTitle: String { AppLocalized("Queue is empty", comment: "一起听 · 队列空态") }
    static var queueEmptyHint: String { AppLocalized("Play something from a list and it will show up here.", comment: "一起听 · 队列空态说明") }
    @MainActor static func driving(_ name: String) -> String {
        String(format: AppLocalized("%@ is driving", comment: "一起听 · 谁在掌控"), name)
    }
    static var youDriving: String { AppLocalized("You're driving", comment: "一起听 · 你在掌控") }
    @MainActor static func waitingForHandoff(_ name: String) -> String {
        String(format: AppLocalized("Waiting for %@ to take the remote…", comment: "一起听 · 等待接手遥控器"), name)
    }
    @MainActor static func waitingForUserToTakeRemote() -> String {
        AppLocalized("Waiting for you to take the remote…", comment: "一起听 · 等她接手遥控器")
    }
    // 无障碍标签：图标按钮不能只有图形。
    static var a11yPlay: String { AppLocalized("Play", comment: "一起听 · 无障碍：播放") }
    static var a11yPause: String { AppLocalized("Pause", comment: "一起听 · 无障碍：暂停") }
    static var a11yPrevious: String { AppLocalized("Previous", comment: "一起听 · 无障碍：上一首") }
    static var a11yNext: String { AppLocalized("Next", comment: "一起听 · 无障碍：下一首") }
    static var a11yShuffle: String { AppLocalized("Shuffle", comment: "一起听 · 无障碍：随机") }
    static var a11yRepeat: String { AppLocalized("Repeat", comment: "一起听 · 无障碍：循环") }
    static var a11yQueue: String { AppLocalized("Queue", comment: "一起听 · 无障碍：队列") }
    static var a11yCollapse: String { AppLocalized("Collapse", comment: "一起听 · 无障碍：收起胶囊") }
    static var a11yOpenLyrics: String { AppLocalized("Open lyrics", comment: "一起听 · 无障碍：展开歌词") }
    static var a11yCloseLyrics: String { AppLocalized("Close lyrics", comment: "一起听 · 无障碍：关闭歌词") }
    static var a11yOpenPlayer: String { AppLocalized("Open full player", comment: "一起听 · 无障碍：打开完整播放页") }
    static var a11yLike: String { AppLocalized("Like", comment: "一起听 · 无障碍：喜欢") }
    static var a11yUnlike: String { AppLocalized("Unlike", comment: "一起听 · 无障碍：取消喜欢") }
    static var leaveALine: String { AppLocalized("Leave a line at this second", comment: "一起听 · 无障碍：留一句话") }
    static var engravedMark: String { AppLocalized("Engraved", comment: "一起听 · 这句是你刻下的") }
    static var followNow: String { AppLocalized("Back to the line", comment: "一起听 · 歌词幕:回到正在唱的那句") }
    static var progressLabel: String { AppLocalized("Playback progress", comment: "一起听 · 无障碍：播放进度") }
    /// 胶囊/浮卡显示的那句话副标题兜底
    static var sharedLibraryNote: String { AppLocalized("Shared library · likes and engravings are per persona", comment: "一起听 · 曲库共享、喜欢和刻字分人设") }
    static var togetherBadge: String { AppLocalized("TOGETHER", comment: "一起听 · 徽章字样") }
    static var resonanceBadge: String { AppLocalized("RESONANCE", comment: "一起听 · 共振徽章") }
    static var whisper: [String] {
        [
            AppLocalized("Listening, hand held the whole way.", comment: "一起听 · 情话 1"),
            AppLocalized("I love this line too.", comment: "一起听 · 情话 2"),
            AppLocalized("Lean on me and just listen.", comment: "一起听 · 情话 3"),
            AppLocalized("This intro is lovely, isn't it?", comment: "一起听 · 情话 4"),
            AppLocalized("Hearts beating together — look at the lyrics, not just me.", comment: "一起听 · 情话 5"),
            AppLocalized("Temperature's just right, stay cozied up.", comment: "一起听 · 情话 6"),
            AppLocalized("Want to listen as long as you want — I'm right here.", comment: "一起听 · 情话 7"),
            AppLocalized("Don't take the earphones off. I'm here.", comment: "一起听 · 情话 8"),
        ]
    }
}

extension View {
    /// 一起听图标：实心变体 + 变量层定的字重、尺寸、前景色。
    /// 图标自己不许再写死 font 和 foregroundStyle。
    func togetherIcon(_ base: CGFloat, dim: Bool = true) -> some View {
        self
            .symbolVariant(.fill)
            .font(ChatFont.font(base * CSSThemeVariables.togetherIconScale,
                                weight: CSSThemeVariables.togetherIconWeight))
            .foregroundStyle(dim ? CSSThemeVariables.textDim(scope: .chat)
                                 : CSSThemeVariables.textMain(scope: .chat))
    }
}
