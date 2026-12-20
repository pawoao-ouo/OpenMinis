//
//  TogetherRoomView.swift
//  MinisApp
//
//  一起听 · 完整播放页(重做版)
//
//  设计语言直接沿用音乐小胶囊那一套(见 TogetherMiniBar):
//   · 瓷面 + 一道发丝描边，不用厚投影、不用渐变卡片
//   · 衬线斜体做曲名，等宽大写做注脚，其余克制
//   · 键是 32/44pt 方角或圆，细线图形，颜色只吃 TogetherSpec 三档
//   · 动画统一走 TogetherCurve.springPhysics，不自己造曲线
//
//  一个"只画不接"的件都没有。接线表：
//   读  TogetherStateHub.shared.state   曲 / 进度 / 歌单 / 刻字 / 遥控 / 在线 / 回声
//   读  TogetherPlayer.shared           播放实况、上一首、下一首、播放暂停、seek
//   写  TogetherStore.shared            play / seek / setModes / toggleLike /
//                                        addNote / setLoopLine / createPlaylist /
//                                        renamePlaylist / deletePlaylist /
//                                        restorePlaylist / addTrack / removeTrack /
//                                        requestHandoff / acceptHandoff / cancelHandoff /
//                                        setImage / markSeen
//
//  壁纸只认 wallpaper-now 这一槽：歌单 / 曲库 / 喜欢那三张壁纸原本挂的页面已经删了，
//  那几个槽位现在是休眠资产，这一页不碰、也不假装能换。
//

import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

// 弹层只有一个入口,同一层挂三张 sheet 时后两张会被静默吞掉
private enum RoomSheet: String, Identifiable {
    case lyrics, queue, songs, playlists, echoes, stamps, remote
    var id: String { rawValue }
}

struct TogetherRoomView: View {
    let sessionPersonaId: String?
    var onClose: () -> Void = {}

    // 显式写一个:里面有 private @State,合成出来的初始化器是 private,
    // 胶囊和加号抽屉都在别的文件里造它,靠合成那个编不过。
    init(sessionPersonaId: String?, onClose: @escaping () -> Void = {}) {
        self.sessionPersonaId = sessionPersonaId
        self.onClose = onClose
    }

    @ObservedObject private var player = TogetherPlayer.shared
    @ObservedObject private var hub = TogetherStateHub.shared

    // 壁纸换过要重画一次：图片缓存按 URL 复用，同名文件不会自己通知界面
    @State private var imageRev = 0
    @State private var lyrics: TogetherLyrics?
    /// [一起听全修 12-20] 整页改一屏 now playing：中间封面⇄歌词点按切换。
    @State private var showLyrics = false
    // 弹层只留一个入口,SwiftUI 同层挂多个 sheet 会吞掉后面那些
    @State private var sheet: RoomSheet?
    @State private var scrub: Double?
    @State private var expanded: String?
    @State private var songsFor: String?
    @State private var stampDraft = ""
    @State private var loopDraft = ""
    @State private var newName = ""
    @State private var renaming: String?
    @State private var creating = false
    @State private var pickerItem: PhotosPickerItem?
    @State private var restoreFailed = false
    @FocusState private var stampFocused: Bool

    private var state: TogetherState { hub.state }
    private var aiName: String { ChatAddressing.assistant(sessionPersonaId: sessionPersonaId) }
    private var userName: String { ChatAddressing.user() }
    private var track: TogetherTrack? { player.track ?? state.track }
    private var livePlaylists: [TogetherPlaylist] { state.playlists.filter { !$0.deleted } }
    private var gonePlaylists: [TogetherPlaylist] { state.playlists.filter { $0.deleted } }
    private var likedIds: [String] { state.likedTrackIds(for: persona) }

    private var persona: String { sessionPersonaId ?? TogetherState.defaultPersona }

    var body: some View {
        ZStack {
            page
            wallpaper
            VStack(spacing: 0) {
                topBar
                // 中间：封面 ⇄ 歌词 点按切换
                nowPlayingStage
                // 底部钉住：歌名 / 进度 / 控制 / 模式（借网易云 now playing 结构）
                bottomBar
            }
        }
        .task(id: track?.id) {
            // 歌词跟曲走：换歌就重取，不在这里轮询
            reloadLyrics()
            loopDraft = ""
            stampDraft = ""
            showLyrics = false
        }
        .onAppear(perform: bootstrap)
        .onChange(of: hub.library) { _ in
            // 歌先进库、词后到：曲库变了就用 id 取最新 track 重读
            reloadLyrics()
        }
        .onReceive(NotificationCenter.default.publisher(for: TogetherImages.didSetNotification)) { _ in
            // 槽位里的图被换掉时清一次渲染，不然壁纸还是旧那张
            hub.refreshNow()
            imageRev &+= 1
        }
        .onChange(of: pickerItem) { item in
            guard let item else { return }
            importWallpaper(item)
        }
        .onChange(of: player.track?.id) { id in
            // 真放上歌了,"文件不见了"这句话就不该还挂着
            if id != nil { restoreFailed = false }
        }
        .sheet(item: $sheet) { which in
            sheetContent(which)
        }
    }

    @ViewBuilder
    private func sheetContent(_ which: RoomSheet) -> some View {
        switch which {
        case .lyrics:
            TogetherRoomLyrics(track: track, lyrics: lyrics,
                               position: shownPosition,
                               sessionPersonaId: sessionPersonaId)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        case .queue:
            TogetherRoomQueueSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .songs:
            TogetherRoomSongsSheet(playlistId: songsFor ?? togetherRoomLibraryId,
                                   sessionPersonaId: sessionPersonaId)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        case .playlists:
            sheetScaffold(TogetherCopy.myPlaylists, icon: "music.note.list") { playlistCardContent }
        case .echoes:
            sheetScaffold(TogetherCopy.historyEchoes, icon: "clock.arrow.circlepath") { echoes }
        case .stamps:
            sheetScaffold(TogetherCopy.leaveALine, icon: "quote.bubble") { stamps }
        case .remote:
            sheetScaffold(TogetherCopy.handoff, icon: "hand.raised") { remote }
        }
    }

    /// 弹层统一外壳：瓷面 + 标题 + 关闭。
    private func sheetScaffold<Content: View>(_ title: String, icon: String,
                                              @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(ChatFont.font(12, weight: .medium))
                    .foregroundStyle(TogetherSpec.sub)
                Text(title)
                    .font(ChatFont.font(15, weight: .semibold, design: .serif))
                    .foregroundStyle(TogetherSpec.charcoal)
                Spacer(minLength: 8)
                Button { sheet = nil } label: {
                    Image(systemName: "xmark")
                        .font(ChatFont.font(12, weight: .medium))
                        .foregroundStyle(TogetherSpec.sub)
                        .frame(width: 32, height: 32)
                        .background(TogetherSpec.ink(0.05), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TogetherCopy.cancel)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 10)
            ScrollView(showsIndicators: false) {
                content()
                    .padding(.horizontal, 20)
                    .padding(.bottom, 28)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(TogetherSpec.pageCanvas.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - 一屏 now playing：中间舞台

    private var nowPlayingStage: some View {
        ZStack {
            if showLyrics {
                lyricsStage
                    .transition(.opacity)
            } else {
                artStage
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.25), value: showLyrics)
    }

    /// 封面（点一下切歌词）
    private var artStage: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 4)
            art
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.25)) { showLyrics = true }
                }
            if restoreFailed { fileGoneNotice }
            Spacer(minLength: 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
        .accessibilityElement(children: .contain)
    }

    /// 歌词幕（内嵌舞台，点「封面」小键切回）
    private var lyricsStage: some View {
        ZStack(alignment: .topTrailing) {
            TogetherLyricsList(lyrics: lyrics,
                               position: player.currentTime,
                               autoLocateOnAppear: true,
                               emptyText: TogetherCopy.noLyrics,
                               loopLine: state.loopLine(trackId: track?.id ?? "", for: persona))
                .padding(.horizontal, 24)
            Button {
                withAnimation(.easeInOut(duration: 0.25)) { showLyrics = false }
            } label: {
                Image(systemName: "photo")
                    .font(ChatFont.font(12, weight: .medium))
                    .foregroundStyle(TogetherSpec.sub)
                    .frame(width: 32, height: 32)
                    .background(TogetherSpec.ink(0.05), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TogetherPressStyle())
            .padding(.trailing, 14)
            .padding(.top, 2)
            .accessibilityLabel(TogetherCopy.a11yOpenPlayer)
        }
    }

    // MARK: - 底部钉住那一摞

    private var bottomBar: some View {
        VStack(spacing: 12) {
            titleBlock
            progressBlock
            transportRow
            modeRow
            dockRow
        }
        .padding(.horizontal, 22)
        .padding(.top, 10)
        .padding(.bottom, 14)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .background(
            TogetherSpec.cardSurface,
            in: UnevenRoundedRectangle(topLeadingRadius: 28, bottomLeadingRadius: 0,
                                       bottomTrailingRadius: 0, topTrailingRadius: 28,
                                       style: .continuous)
        )
        .overlay(alignment: .top) {
            Rectangle().fill(TogetherSpec.ink(0.06)).frame(height: 0.7)
        }
    }

    /// 弹层入口一排（曲库/喜欢/歌单/回声/刻字/遥控）——不再一屏堆六张卡。
    private var dockRow: some View {
        HStack(spacing: 0) {
            dockKey("music.note.list", label: TogetherCopy.libraryTitle) {
                songsFor = togetherRoomLibraryId
                sheet = .songs
            }
            dockKey("heart", label: TogetherCopy.a11yLike) {
                songsFor = togetherRoomLikedId
                sheet = .songs
            }
            dockKey("music.note.list", label: TogetherCopy.myPlaylists) { sheet = .playlists }
            dockKey("clock.arrow.circlepath", label: TogetherCopy.historyEchoes) { sheet = .echoes }
            dockKey("quote.bubble", label: TogetherCopy.leaveALine) { sheet = .stamps }
            dockKey("hand.raised", label: TogetherCopy.handoff) { sheet = .remote }
        }
        .frame(maxWidth: .infinity)
    }

    private func dockKey(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(ChatFont.font(12.5, weight: .medium))
                .foregroundStyle(TogetherSpec.sub)
                .frame(width: 34, height: 34)
                .background(TogetherSpec.ink(0.04), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(TogetherPressStyle())
        .accessibilityLabel(label)
    }

    private func reloadLyrics() {
        // 用 id 从曲库取最新 track：播放器开播时的快照可能还没有 lyrics 字段。
        let id = track?.id
        let fresh = id.flatMap { hub.library.track(id: $0) } ?? track
        lyrics = fresh.flatMap { TogetherStore.shared.lyrics(for: $0) }
    }

    // MARK: - 底板

    private var page: some View {
        // 没壁纸的日子:全局 canvas(日间白/夜间黑),不是自己调的浅色。
        TogetherSpec.pageCanvas
            .ignoresSafeArea()
    }

    /// 壁纸这一层照抄装扮那套的画法(和聊天页 `AppearanceBackdrop` 同一个逻辑):
    /// 图铺满整页(`scaledToFill`)、纱走全局 `wallpaperShade`、小图先垫一层
    /// 模糊放大再盖原图居中,免得拉糊。
    ///
    /// [T-room-cssvars 11-11] 她原话:「css 全局变量。UI 语言统一,与装扮设置里,
    /// 更换壁纸的逻辑一样,把壁纸整个展示出来。没放壁纸,日间模式白,夜间模式黑。」
    /// 所以她换个思路:不再自己定义这一页用多少透明度的纸色,全部取
    /// ChatColors / CSSThemeVariables 那几个全局角色,换主题房间跟着换。
    ///
    /// 图的来源还是房间自己的槽位(`wallpaper-now`,右上那颗键选的),
    /// 和聊天页的壁纸各管各——她选了「保持独立」。
    private var wallpaper: some View {
        TogetherWallpaperLayer()
            .id(imageRev)
    }

    // MARK: - 文件不见了(开页面时才算得出来的那种)

    // [T-room-restore 11-11] bootstrap 里算出来的 restoreFailed 以前只是被赋值,
    // 从来没画出来过——曲子在、文件没了的时候这一页看着跟没事一样,按播放也不响。
    // 这是最典型的信息断层:后端知道,界面不说。
    private var fileGoneNotice: some View {
        roomCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(ChatFont.font(13, weight: .semibold))
                        .foregroundStyle(TogetherSpec.sub)
                        .frame(width: 28, height: 28)
                        .background(TogetherSpec.ink(0.05), in: Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        Text(TogetherCopy.fileMissing)
                            .font(ChatFont.font(13, weight: .medium, design: .serif))
                            .foregroundStyle(TogetherSpec.charcoal)
                            .lineLimit(2)
                        Text(TogetherCopy.emptyHint(aiName))
                            .font(ChatFont.font(10.5, design: .monospaced))
                            .foregroundStyle(TogetherSpec.muted)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 6)
                    Button {
                        restoreFailed = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(ChatFont.font(10, weight: .semibold))
                            .foregroundStyle(TogetherSpec.muted)
                            .frame(width: 26, height: 26)
                            .contentShape(Circle())
                    }
                    .buttonStyle(TogetherPressStyle())
                    .accessibilityLabel(TogetherCopy.cancel)
                }
                Button {
                    openLibrary()
                } label: {
                    Text(TogetherCopy.browseSongs)
                        .font(ChatFont.font(11, weight: .medium, design: .monospaced))
                        .foregroundStyle(TogetherSpec.sub)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(TogetherSpec.ink(0.05), in: Capsule(style: .continuous))
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(TogetherPressStyle())
            }
        }
    }

    // MARK: - 顶栏

    private var topBar: some View {
        // [T-room-cssvars 11-11] 壁纸铺满之后,顶栏这几颗键和那行小字是直接
        // 压在照片上的。不去给整页加纱(她要看整张图),给顶栏自己一条卡面
        // ——和小胶囊、和下面那些卡同一套语言,图在四周照旧露着。
        HStack(spacing: 10) {
            roomKey("chevron.down", label: TogetherCopy.a11yCollapse) { onClose() }
            Text(TogetherCopy.title.uppercased())
                .font(ChatFont.font(9.5, weight: .semibold, design: .monospaced))
                .tracking(2.2)
                .foregroundStyle(TogetherSpec.muted)
            Spacer(minLength: 8)
            roomKey("list.bullet", label: TogetherCopy.a11yQueue, active: sheet == .queue) {
                sheet = .queue
            }
            PhotosPicker(selection: $pickerItem, matching: .images) {
                roomKeyLabel("photo.on.rectangle")
            }
            .accessibilityLabel(TogetherCopy.changeWallpaper)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            TogetherSpec.cardSurface,
            in: Capsule(style: .continuous)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(TogetherSpec.ink(0.07), lineWidth: 0.7)
        )
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .frame(maxWidth: 600)
        .frame(maxWidth: .infinity)
    }

    // MARK: - 开场

    private func bootstrap() {
        hub.refreshNow()
        TogetherStore.shared.markSeen(by: .user)
        player.restoreIfNeeded()
        // 曲子在、文件没了：这不是"没事发生"，要明说
        if let restored = state.track, player.track == nil,
           let url = TogetherStore.shared.audioURL(for: restored),
           !FileManager.default.fileExists(atPath: url.path) {
            restoreFailed = true
        }
    }

    private func importWallpaper(_ item: PhotosPickerItem) {
        Task {
            defer { pickerItem = nil }
            // 原图字节直接落临时文件:解不解得开、是什么格式,setImage 自己验。
            // url(for:) 只返回"已经存在的那张图",拿它当写入目标的话首次换壁纸必失败。
            guard let data = try? await item.loadTransferable(type: Data.self) else {
                await MainActor.run {
                    MinisToast.show(AppLocalized("Couldn't prepare the picture", comment: "一起听 · 壁纸导入失败"), systemImage: "exclamationmark.circle.fill")
                }
                return
            }
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("together-wallpaper-\(UUID().uuidString).img")
            guard (try? data.write(to: tmp)) != nil else {
                await MainActor.run {
                    MinisToast.show(AppLocalized("Couldn't prepare the picture", comment: "一起听 · 壁纸导入失败"), systemImage: "exclamationmark.circle.fill")
                }
                return
            }
            let saved = TogetherStore.shared.setImage(slot: TogetherImages.wallpaperNow, from: tmp)
            try? FileManager.default.removeItem(at: tmp)
            await MainActor.run {
                guard saved != nil else {
                    MinisToast.show(AppLocalized("Couldn't prepare the picture", comment: "一起听 · 壁纸导入失败"), systemImage: "exclamationmark.circle.fill")
                    return
                }
                hub.refreshNow()
                imageRev &+= 1
                MinisToast.show(AppLocalized("Wallpaper updated", comment: "一起听 · 壁纸已更新"), systemImage: "photo")
            }
        }
    }

    // MARK: - 此刻

    private var hero: some View {
        VStack(spacing: 16) {
            presenceRow
            // [T-room-cssvars 11-11] 图不再被纸色渐隐盖住之后,"此刻"这一整块
            // 也得有个落脚的地方——不然歌名、歌词、进度全直接压在照片上,
            // 亮图暗图各瞎一半。收进一张卡:和小胶囊那张 deck 是同一套语言
            // (卡片面走全局 card 角色),照片在卡片四周整个露出来。
            nowPlayingCard
        }
        .padding(.top, 4)
    }

    private var nowPlayingCard: some View {
        VStack(spacing: 16) {
            art
            titleBlock
            lyricPeek
            progressBlock
            transportRow
            modeRow
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity)
        .background(
            TogetherSpec.cardSurface,
            in: RoundedRectangle(cornerRadius: 26, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(TogetherSpec.ink(0.08), lineWidth: 0.7)
        )
    }

    // 谁在听、现在谁在按
    private var presenceRow: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                personaChip(TogetherIdentity.userIcon, online: userOnline)
                hairline
                personaChip(TogetherIdentity.aiIcon(sessionPersonaId: sessionPersonaId), online: aiOnline)
            }
            HStack(spacing: 7) {
                Text(driverLine)
                if let word = moodWord {
                    Circle().fill(TogetherSpec.ink(0.22)).frame(width: 2, height: 2)
                    Text(word)
                }
            }
            .font(ChatFont.font(10, design: .monospaced))
            .tracking(1.3)
            .foregroundStyle(TogetherSpec.muted)
            .lineLimit(1)
        }
        // [T-room-wallpaper 11-11] 定了壁纸之后,上半区就是那张照片的舞台,
        // 字直接压在照片上会糊。给她一张瓷面卡托着——和小胶囊同一套语言
        // (glass + 发丝描边 + 连续圆角),不是新造的风格。
        .padding(.vertical, 18)
        .padding(.horizontal, 16)
        .background(
            TogetherSpec.cardSurface,
            in: RoundedRectangle(cornerRadius: 26, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(TogetherSpec.ink(0.08), lineWidth: 0.7)
        )
        .padding(.horizontal, 12)
    }

    private var hairline: some View {
        Rectangle()
            .fill(TogetherSpec.ink(0.10))
            .frame(maxWidth: 46)
            .frame(height: 0.7)
    }

    private func personaChip(_ icon: String?, online: Bool) -> some View {
        HStack(spacing: 7) {
            PersonaAvatarView(iconRef: icon, size: 22)
            Circle()
                .fill(online ? TogetherSpec.charcoal.opacity(0.85) : TogetherSpec.muted.opacity(0.42))
                .frame(width: 5, height: 5)
        }
    }

    // 有封面用封面,没有就转黑胶
    private var art: some View {
        Group {
            if let cover = track?.cover, !cover.isEmpty,
               let url = TogetherStore.shared.imageURL(cover),
               let image = TogetherImages.cachedImage(for: url) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 208, height: 208)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(TogetherSpec.ink(0.08), lineWidth: 0.8)
                    )
            } else {
                TogetherVinylDisc(size: 208, spinning: player.isPlaying)
            }
        }
        .frame(height: 208)
        .accessibilityHidden(true)
    }

    private var titleBlock: some View {
        VStack(spacing: 6) {
            Text(displayTitle)
                .font(ChatFont.font(23, weight: .medium, design: .serif).italic())
                .foregroundStyle(TogetherSpec.charcoal)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            if let meta = metaLine {
                Text(meta)
                    .font(ChatFont.font(9.5, design: .monospaced))
                    .tracking(1.6)
                    .foregroundStyle(TogetherSpec.muted)
                    .lineLimit(1)
            }
        }
    }

    private var displayTitle: String {
        let title = track?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? TogetherCopy.nothingPlaying : title
    }

    private var metaLine: String? {
        guard let t = track else { return nil }
        var parts: [String] = []
        let artist = t.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        if !artist.isEmpty { parts.append(artist.uppercased()) }
        if t.duration > 0 { parts.append(timeText(t.duration)) }
        return parts.isEmpty ? nil : parts.joined(separator: "  ·  ")
    }

    // 有歌词跟着唱,没歌词就在秒上刻一句(写进 state.loopLines)
    private var lyricPeek: some View {
        VStack(spacing: 6) {
            if let t = track {
                if let lines = lyrics?.lines, !lines.isEmpty {
                    Button {
                        withAnimation(TogetherCurve.springPhysics) { sheet = .lyrics }
                    } label: {
                        VStack(spacing: 4) {
                            Text(currentLyricText)
                                .font(ChatFont.font(15.5, weight: .medium, design: .serif).italic())
                                .foregroundStyle(TogetherSpec.charcoal.opacity(0.92))
                            if !nextLyricText.isEmpty {
                                Text(nextLyricText)
                                    .font(ChatFont.font(11.5, design: .serif))
                                    .foregroundStyle(TogetherSpec.muted)
                            }
                        }
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(TogetherPressStyle())
                    .accessibilityLabel(TogetherCopy.a11yOpenLyrics)
                } else {
                    loopLinePanel(t)
                }
            } else {
                // [T-room-library 11-11] 这儿原来只是把"去曲库看看"当纯文字画出来,
                // 点它没反应——看着像个入口,其实是一句死话。
                Button {
                    openLibrary()
                } label: {
                    Text(TogetherCopy.browseSongs)
                        .font(ChatFont.font(12, design: .serif))
                        .foregroundStyle(TogetherSpec.sub)
                        .underline(true, color: TogetherSpec.ink(0.18))
                        .contentShape(Rectangle())
                }
                .buttonStyle(TogetherPressStyle())
            }
        }
        .frame(minHeight: 38)
    }

    private func loopLinePanel(_ t: TogetherTrack) -> some View {
        VStack(spacing: 9) {
            Text(loopLine(t.id) ?? TogetherCopy.noLyrics)
                .font(ChatFont.font(13.5, weight: .medium, design: .serif).italic())
                .foregroundStyle(loopLine(t.id) == nil ? TogetherSpec.muted : TogetherSpec.charcoal.opacity(0.9))
                .multilineTextAlignment(.center)
                .lineLimit(2)
            HStack(spacing: 8) {
                TextField(TogetherCopy.noLyricsHint, text: $loopDraft)
                    .textFieldStyle(.plain)
                    .font(ChatFont.font(11.5, design: .serif))
                    .foregroundStyle(TogetherSpec.sub)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(TogetherSpec.ink(0.05), in: Capsule())
                    .submitLabel(.done)
                    .onSubmit { commitLoopLine(t.id) }
                roomKey("arrow.up", label: AppLocalized("Save", comment: "一起听 · 存这一句")) {
                    commitLoopLine(t.id)
                }
            }
            .frame(maxWidth: 300)
        }
    }

    private func commitLoopLine(_ trackId: String) {
        let text = loopDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        TogetherStore.shared.setLoopLine(trackId: trackId, text: text, by: .user, personaId: persona)
        loopDraft = ""
        hub.refreshNow()
    }

    private func loopLine(_ trackId: String) -> String? {
        let text = state.loopLine(trackId: trackId, for: persona)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    // 取句只走 TogetherLyrics.line(at:),它自己扣 offset 也管 timed;
    // 这里再手写一遍比较的话,校准过歌词就会和小胶囊显示的不是同一句
    private var currentLyricText: String {
        lyrics?.line(at: player.currentTime)?.text ?? ""
    }

    private var nextLyricText: String {
        guard let lyr = lyrics, lyr.timed, !lyr.lines.isEmpty else { return "" }
        let t = player.currentTime - lyr.offset
        return lyr.lines.first(where: { $0.at > t + 0.2 })?.text ?? ""
    }

    // 进度:拖的时候本地显示,松手才写回 state 和播放器
    private var progressBlock: some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                scrubBar(width: geo.size.width)
            }
            .frame(height: 16)
            HStack {
                Text(timeText(shownPosition))
                Spacer()
                Text("-" + timeText(remaining))
            }
            .font(ChatFont.font(9.5, design: .monospaced))
            .foregroundStyle(TogetherSpec.muted)
        }
    }

    private func scrubBar(width: CGFloat) -> some View {
        let total = max(shownDuration, 0.001)
        let pct = min(max(shownPosition / total, 0), 1)
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(TogetherSpec.ink(0.09))
                .frame(height: 3)
            Capsule()
                .fill(TogetherSpec.charcoal.opacity(scrub == nil ? 0.5 : 0.78))
                .frame(width: max(width * pct, 3), height: 3)
            Circle()
                .fill(TogetherSpec.charcoal)
                .frame(width: 9, height: 9)
                .offset(x: max(width * pct - 4.5, 0))
                .opacity(scrub == nil ? 0 : 1)
        }
        .frame(height: 44)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard shownDuration > 0 else { return }
                    scrub = min(max(value.location.x / max(width, 1), 0), 1) * shownDuration
                }
                .onEnded { value in
                    guard shownDuration > 0 else {
                        scrub = nil
                        return
                    }
                    let target = min(max(value.location.x / max(width, 1), 0), 1) * shownDuration
                    commitSeek(target)
                }
        )
        .accessibilityLabel(TogetherCopy.progressLabel)
    }

    private func commitSeek(_ target: Double) {
        player.seek(to: target)
        TogetherStore.shared.seek(to: target, by: .user)
        hub.refreshNow()
        scrub = nil
    }

    private var transportRow: some View {
        HStack(spacing: 34) {
            transportKey("backward.end.fill", label: TogetherCopy.a11yPrevious) {
                player.previousTrack()
                hub.refreshNow()
            }
            Button {
                playPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(ChatFont.font(20, weight: .semibold))
                    // 底色 charcoal = 主文字色,字取卡片面 —— 两套主题都跟变量走,
                    // 深色主题下不会出现"近白底压白字"。
                    .foregroundStyle(TogetherSpec.cardSurface)
                    .frame(width: 62, height: 62)
                    .background(TogetherSpec.charcoal, in: Circle())
            }
            .buttonStyle(TogetherPressStyle())
            .accessibilityLabel(player.isPlaying ? TogetherCopy.a11yPause : TogetherCopy.a11yPlay)
            transportKey("forward.end.fill", label: TogetherCopy.a11yNext) {
                player.nextTrack()
                hub.refreshNow()
            }
        }
    }

    private func transportKey(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(ChatFont.font(14.5, weight: .medium))
                .foregroundStyle(TogetherSpec.sub)
                .frame(width: 46, height: 46)
                .contentShape(Rectangle())
        }
        .buttonStyle(TogetherPressStyle())
        .accessibilityLabel(label)
    }

    private var modeRow: some View {
        HStack(spacing: 8) {
            modeKey("shuffle", label: TogetherCopy.a11yShuffle, active: state.playback.shuffle) {
                TogetherStore.shared.setShuffle(!state.playback.shuffle)
                hub.refreshNow()
            }
            modeKey(state.playback.repeatOne ? "repeat.1" : "repeat",
                    label: TogetherCopy.a11yRepeat, active: state.playback.repeatOne || state.playback.repeatAll) {
                cycleRepeat()
            }
            Spacer(minLength: 0)
            modeKey("text.alignleft", label: TogetherCopy.a11yOpenLyrics, active: sheet == .lyrics) { sheet = .lyrics }
            modeKey(likedCurrent ? "heart.fill" : "heart",
                    label: likedCurrent ? TogetherCopy.a11yUnlike : TogetherCopy.a11yLike, active: likedCurrent) {
                toggleLike()
            }
        }
        .padding(.top, 2)
    }

    private func modeKey(_ symbol: String, label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(ChatFont.font(11.5, weight: .medium))
                .foregroundStyle(active ? TogetherSpec.charcoal : TogetherSpec.muted)
                .frame(width: 34, height: 30)
                .background(
                    active ? TogetherSpec.ink(0.07) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                // 看见的尺寸不动,命中区补到 44:四颗小键挨在一起,32x28 点不准
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(TogetherPressStyle())
        .accessibilityLabel(label)
    }

    private func cycleRepeat() {
        if state.playback.repeatOne {
            TogetherStore.shared.setModes(repeatOne: false, repeatAll: true, by: .user)
        } else if state.playback.repeatAll {
            TogetherStore.shared.setModes(repeatOne: false, repeatAll: false, by: .user)
        } else {
            TogetherStore.shared.setModes(repeatOne: true, repeatAll: false, by: .user)
        }
        hub.refreshNow()
    }

    private func toggleLike() {
        guard let id = track?.id, !id.isEmpty else { return }
        TogetherStore.shared.toggleLike(trackId: id, by: .user, personaId: persona)
        hub.refreshNow()
    }

    private var now: Int { Int(Date().timeIntervalSince1970) }
    private var userOnline: Bool { state.devices.user.seenRecently(now: now) }
    private var aiOnline: Bool { state.devices.ai.seenRecently(now: now) }
    private var moodWord: String? {
        guard let mood = state.mood(for: persona), !mood.word.isEmpty else { return nil }
        return mood.word
    }
    private var driverLine: String {
        guard let by = state.playback.by else { return TogetherCopy.nothingPlaying }
        return by == TogetherActor.ai.rawValue ? TogetherCopy.driving(aiName) : TogetherCopy.youDriving
    }
    private var likedCurrent: Bool {
        guard let id = track?.id else { return false }
        return likedIds.contains(id)
    }
    // 本机播放器没加载时仍按状态里的位置和曲目时长显示,不然刚进页面就像在放一首 0:00 的歌
    private var shownPosition: Double {
        if let scrub { return scrub }
        return player.track == nil ? state.playback.position : player.currentTime
    }
    private var shownDuration: Double {
        player.duration > 0 ? player.duration : (track?.duration ?? 0)
    }
    private var remaining: Double { max(shownDuration - shownPosition, 0) }
    // MARK: - 仓:喜欢的歌、歌单

    private var shelf: some View {
        VStack(alignment: .leading, spacing: 16) {
            libraryCard
            likedCard
            playlistsCard
        }
    }

    // [T-room-library 11-11] 整页原来没有一处能看全曲库——歌单里的歌是别人挑的,
    // "去曲库看看"点下去也只能落到喜欢那页。补一张和喜欢同款的入口卡。
    private var libraryCard: some View {
        roomCard {
            Button { openLibrary() } label: {
                HStack(spacing: 12) {
                    rowGlyph("music.note.list")
                    VStack(alignment: .leading, spacing: 3) {
                        Text(TogetherCopy.libraryTitle)
                            .font(ChatFont.font(14.5, weight: .medium, design: .serif))
                            .foregroundStyle(TogetherSpec.charcoal)
                        // 这张卡是"点开看",不是"播放全部"——副标题写播放全部是骗人的。
                        // 只在空的时候给一句说明,不空就留白。
                        if lib.tracks.isEmpty {
                            Text(TogetherCopy.noSongsYet)
                                .font(ChatFont.font(10, design: .monospaced))
                                .tracking(1.1)
                                .foregroundStyle(TogetherSpec.muted)
                        }
                    }
                    Spacer(minLength: 8)
                    Text("\(lib.tracks.count)")
                        .font(ChatFont.font(11, design: .monospaced))
                        .foregroundStyle(TogetherSpec.muted)
                    chevronGlyph
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(TogetherPressStyle())
        }
    }

    private var likedCard: some View {
        roomCard {
            Button { openLiked() } label: {
                HStack(spacing: 12) {
                    rowGlyph("heart.fill")
                    VStack(alignment: .leading, spacing: 3) {
                        Text(AppLocalized("Liked songs", comment: "一起听 · 喜欢的歌"))
                            .font(ChatFont.font(14.5, weight: .medium, design: .serif))
                            .foregroundStyle(TogetherSpec.charcoal)
                        if likedIds.isEmpty {
                            Text(TogetherCopy.likedEmpty)
                                .font(ChatFont.font(10, design: .monospaced))
                                .tracking(1.1)
                                .foregroundStyle(TogetherSpec.muted)
                        }
                    }
                    Spacer(minLength: 8)
                    Text("\(likedIds.count)")
                        .font(ChatFont.font(11, design: .monospaced))
                        .foregroundStyle(TogetherSpec.muted)
                    chevronGlyph
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(TogetherPressStyle())
        }
    }

    /// 弹层里直接复用歌单卡（原样）。
    private var playlistCardContent: some View { playlistsCard }

    private var playlistsCard: some View {
        roomCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    sectionTitle(TogetherCopy.myPlaylists)
                    Spacer(minLength: 8)
                    Button {
                        withAnimation(TogetherCurve.springPhysics) {
                            creating.toggle()
                            if !creating { newName = "" }
                        }
                    } label: {
                        Image(systemName: creating ? "xmark" : "plus")
                            .font(ChatFont.font(10.5, weight: .semibold))
                            .foregroundStyle(TogetherSpec.sub)
                            .frame(width: 26, height: 26)
                            .background(TogetherSpec.ink(0.05), in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(TogetherPressStyle())
                    .accessibilityLabel(TogetherCopy.newPlaylist)
                }
                if creating { newPlaylistField }
                if livePlaylists.isEmpty && !creating {
                    Text(TogetherCopy.noPlaylists)
                        .font(ChatFont.font(11.5, design: .serif))
                        .foregroundStyle(TogetherSpec.muted)
                }
                ForEach(Array(livePlaylists.enumerated()), id: \.element.id) { index, list in
                    if index > 0 { divider }
                    playlistBlock(list)
                }
                if !gonePlaylists.isEmpty { goneBlock }
            }
        }
    }

    private func playlistBlock(_ list: TogetherPlaylist) -> some View {
        let open = expanded == list.id
        return VStack(spacing: 4) {
            HStack(spacing: 6) {
                Button { takeQueue(list) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(list.name.isEmpty ? TogetherCopy.untitledPlaylist : list.name)
                            .font(ChatFont.font(14.5, weight: .medium, design: .serif))
                            .foregroundStyle(TogetherSpec.charcoal)
                            .lineLimit(1)
                        Text(list.tracks.isEmpty ? TogetherCopy.noSongsYet : TogetherCopy.playAll)
                            .font(ChatFont.font(10, design: .monospaced))
                            .tracking(1.1)
                            .foregroundStyle(TogetherSpec.muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TogetherPressStyle())
                playlistMenu(list)
                Button {
                    withAnimation(TogetherCurve.springPhysics) {
                        expanded = open ? nil : list.id
                    }
                } label: {
                    Image(systemName: open ? "chevron.up" : "chevron.down")
                        .font(ChatFont.font(10, weight: .semibold))
                        .foregroundStyle(TogetherSpec.muted)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(TogetherPressStyle())
            }
            if renaming == list.id { renameField(list) }
            if open { expandedTracks(list) }
        }
        .padding(.vertical, 6)
    }

    private func playlistMenu(_ list: TogetherPlaylist) -> some View {
        Menu {
            Button { takeQueue(list) } label: {
                Label(TogetherCopy.playAll, systemImage: "play.fill")
            }
            Button { songsFor = list.id; sheet = .songs } label: {
                Label(TogetherCopy.addSongs, systemImage: "plus.circle")
            }
            Button {
                newName = list.name
                renaming = list.id
                creating = false
            } label: {
                Label(TogetherCopy.edit, systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                TogetherStore.shared.deletePlaylist(id: list.id, by: .user)
                collapsedIfNeeded(list.id)
                hub.refreshNow()
                MinisToast.show(TogetherCopy.deletePlaylist, systemImage: "trash")
            } label: {
                Label(TogetherCopy.deletePlaylist, systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(ChatFont.font(11, weight: .semibold))
                .foregroundStyle(TogetherSpec.muted)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
    }

    private func renameField(_ list: TogetherPlaylist) -> some View {
        HStack(spacing: 8) {
            TextField(TogetherCopy.playlistName, text: $newName)
                .textFieldStyle(.plain)
                .font(ChatFont.font(13, design: .serif))
                .foregroundStyle(TogetherSpec.charcoal)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(TogetherSpec.ink(0.05), in: Capsule())
                .submitLabel(.done)
                .onSubmit { commitRename(list.id) }
            roomKey("checkmark", label: TogetherCopy.done) { commitRename(list.id) }
        }
        .padding(.top, 4)
    }

    private func expandedTracks(_ list: TogetherPlaylist) -> some View {
        VStack(spacing: 0) {
            if list.tracks.isEmpty {
                Text(TogetherCopy.noSongsYet)
                    .font(ChatFont.font(11.5, design: .serif))
                    .foregroundStyle(TogetherSpec.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                ForEach(list.tracks, id: \.self) { trackId in
                    trackLine(trackId, index: list.tracks.firstIndex(of: trackId) ?? 0, playlistId: list.id)
                }
            }
            Button { songsFor = list.id; sheet = .songs } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(ChatFont.font(9.5, weight: .semibold))
                    Text(TogetherCopy.addSongs)
                        .font(ChatFont.font(10.5, weight: .medium, design: .monospaced))
                        .tracking(1)
                }
                .foregroundStyle(TogetherSpec.sub)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(TogetherPressStyle())
        }
        .padding(.leading, 2)
    }

    private func trackLine(_ trackId: String, index: Int, playlistId: String) -> some View {
        let item = lib.track(id: trackId)
        let isCurrent = track?.id == trackId
        return Button {
            if let item {
                player.start(item, by: .user, queue: resolvedQueue(of: playlistId), queueSource: playlistId)
                hub.refreshNow()
            } else {
                MinisToast.show(TogetherCopy.unplayableTrack, systemImage: "exclamationmark.triangle")
            }
        } label: {
            HStack(spacing: 10) {
                Text(String(format: "%02d", index + 1))
                    .font(ChatFont.font(9.5, design: .monospaced))
                    .foregroundStyle(TogetherSpec.muted)
                    .frame(width: 20, alignment: .leading)
                Text(trackTitle(item))
                    .font(ChatFont.font(12.5, weight: isCurrent ? .semibold : .regular, design: .serif))
                    .foregroundStyle(isCurrent ? TogetherSpec.charcoal : TogetherSpec.sub)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if isCurrent {
                    Image(systemName: player.isPlaying ? "waveform" : "pause")
                        .font(ChatFont.font(9, weight: .semibold))
                        .foregroundStyle(TogetherSpec.charcoal.opacity(0.7))
                }
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(TogetherPressStyle())
        .contextMenu {
            Button(role: .destructive) {
                TogetherStore.shared.removeTrack(trackId, from: playlistId, by: .user)
                hub.refreshNow()
            } label: {
                Label(TogetherCopy.removeFromPlaylist, systemImage: "minus.circle")
            }
        }
    }

    private var newPlaylistField: some View {
        HStack(spacing: 8) {
            TextField(TogetherCopy.playlistName, text: $newName)
                .textFieldStyle(.plain)
                .font(ChatFont.font(13, design: .serif))
                .foregroundStyle(TogetherSpec.charcoal)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(TogetherSpec.ink(0.05), in: Capsule())
                .submitLabel(.done)
                .onSubmit { commitCreate() }
            roomKey("checkmark", label: TogetherCopy.done) { commitCreate() }
        }
    }

    private var goneBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            divider
            sectionTitle(TogetherCopy.deletedPlaylists)
            ForEach(gonePlaylists, id: \.id) { list in
                HStack(spacing: 8) {
                    Text(list.name.isEmpty ? TogetherCopy.untitledPlaylist : list.name)
                        .font(ChatFont.font(12.5, design: .serif))
                        .foregroundStyle(TogetherSpec.muted)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button {
                        TogetherStore.shared.restorePlaylist(id: list.id, by: .user)
                        hub.refreshNow()
                    } label: {
                        Text(TogetherCopy.restore)
                            .font(ChatFont.font(10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(TogetherSpec.sub)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(TogetherPressStyle())
                }
            }
        }
        .padding(.top, 4)
    }

    // MARK: - 回声:它为什么放了这一首

    private var echoes: some View {
        roomCard {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle(TogetherCopy.historyEchoes)
                if echoItems.isEmpty {
                    // [T-room-copy 11-11] 这里原来挂的是「还没有喜欢的歌」——回声墙的空态
                    // 说喜欢的话,她看一眼就知道那行字是从别处抄来的。
                    Text(TogetherCopy.noEchoes)
                        .font(ChatFont.font(11.5, design: .serif))
                        .foregroundStyle(TogetherSpec.muted)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(echoItems.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { divider }
                            echoRow(item)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var echoItems: [TogetherHistoryItem] {
        Array(state.me.history.reversed().prefix(6))
    }

    private func echoRow(_ item: TogetherHistoryItem) -> some View {
        Button {
            if let song = lib.track(id: item.trackId) {
                // [T-room-queue 11-11] 原来不带队列,起播一句就把播放队列写成空,
                // 切下一首直接到头。带上曲库顺序,和从曲库点歌一致。
                player.start(
                    song, by: .user,
                    queue: hub.library.tracks.map(\.id),
                    queueSource: "all-songs"
                )
                hub.refreshNow()
            } else {
                MinisToast.show(TogetherCopy.unplayableTrack, systemImage: "exclamationmark.triangle")
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(trackTitle(lib.track(id: item.trackId)))
                    .font(ChatFont.font(13, weight: .medium, design: .serif))
                    .foregroundStyle(TogetherSpec.charcoal.opacity(0.9))
                    .lineLimit(1)
                if !item.why.isEmpty {
                    Text(item.why)
                        .font(ChatFont.font(11.5, design: .serif))
                        .foregroundStyle(TogetherSpec.muted)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(TogetherPressStyle())
    }

    // MARK: - 刻字:在这个秒上留一句

    private var stamps: some View {
        roomCard {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle(TogetherCopy.leaveALine)
                if track == nil {
                    Text(TogetherCopy.nothingPlaying)
                        .font(ChatFont.font(11.5, design: .serif))
                        .foregroundStyle(TogetherSpec.muted)
                } else if stampAllowed {
                    stampEditor
                } else {
                    Text(TogetherCopy.oneLineOnly)
                        .font(ChatFont.font(11.5, design: .serif))
                        .foregroundStyle(TogetherSpec.muted)
                }
                if !myNotes.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(myNotes, id: \.id) { note in
                            noteRow(note)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var myNotes: [TogetherNote] {
        // [T-room-note-song 11-11] 原来只列当前这首的,别的歌上的刻字就永远看不见,
        // 换了歌等于丢了。现在当前这首排前面,别的歌排后面并标出歌名;
        // 什么都没在放的时候也一样列得出来(以前这里直接返回空)。
        let now = track?.id
        // [一起听全修 12-20] 只看当前人设的刻字（别人设留的不显示）。
        let visible = state.notes(for: persona)
        let mine = visible.filter { $0.trackId == now }.sorted { $0.at < $1.at }
        // 别的歌上的只取最近几条:整库的刻字全铺出来,这一页会变成流水账。
        let others = Array(visible.filter { $0.trackId != now }
            .sorted { $0.at < $1.at }.suffix(8))
        return mine + others
    }

    private var stampEditor: some View {
        HStack(spacing: 8) {
            Text(timeText(shownPosition))
                .font(ChatFont.font(10, design: .monospaced))
                .foregroundStyle(TogetherSpec.muted)
                .frame(width: 40, alignment: .leading)
            TextField(TogetherCopy.leaveALineHint, text: $stampDraft)
                .textFieldStyle(.plain)
                .focused($stampFocused)
                .font(ChatFont.font(12.5, design: .serif))
                .foregroundStyle(TogetherSpec.charcoal)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(TogetherSpec.ink(0.05), in: Capsule())
                .submitLabel(.done)
                .onSubmit { commitStamp() }
            roomKey("checkmark", label: TogetherCopy.done) { commitStamp() }
        }
    }

    private func noteRow(_ note: TogetherNote) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(timeText(note.at))
                .font(ChatFont.font(10, design: .monospaced))
                .foregroundStyle(TogetherSpec.muted)
                .frame(width: 40, alignment: .leading)
            Text(note.text)
                .font(ChatFont.font(12.5, design: .serif))
                .foregroundStyle(TogetherSpec.sub)
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
            VStack(alignment: .trailing, spacing: 2) {
                Text(note.from == TogetherActor.ai.rawValue ? aiName : userName)
                    .font(ChatFont.font(9.5, design: .monospaced))
                    .foregroundStyle(TogetherSpec.muted)
                // [T-room-note-song 11-11] 以前刻字只显示时间,跨了歌就不知道这句
                // 是从哪首里刻的,点下去还跳到当前曲的同一秒上。
                if note.trackId != track?.id, let title = lib.track(id: note.trackId)?.title {
                    Text(title)
                        .font(ChatFont.font(9.5, design: .serif))
                        .italic()
                        .foregroundStyle(TogetherSpec.muted)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        // [T-room-note-tap 11-11] 刻下的字原来只能看,点了没动静。点它就该
        // 回到那一秒——和歌词幕点行是一个意思。
        .onTapGesture {
            // [T-room-note-song 11-11] 刻字属于另一首歌时要先切歌再落点,
            // 否则会跳到当前曲的同一秒,人听到的完全是另一句。
            if note.trackId != track?.id, let t = lib.track(id: note.trackId) {
                let src = "all-songs"
                _ = player.start(t, from: note.at, by: .user,
                                queue: resolvedQueue(of: src), queueSource: src)
            } else {
                commitSeek(note.at)
            }
        }
    }
    // MARK: - 遥控:这台在放,谁都能按

    private enum RemoteStage { case idle, lost, offered }

    private var stage: RemoteStage {
        guard let pending = state.pendingHandoff, !pending.to.isEmpty else { return .idle }
        return pending.to == TogetherActor.ai.rawValue ? .lost : .offered
    }

    private var remote: some View {
        roomCard {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle(TogetherCopy.handoff)
                switch stage {
                case .idle:    idleRemote
                case .lost:    waitingRemote
                case .offered: offeredRemote
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// AI 正握着遥控且没有待接的递交时,这颗键就不是"递出去",而是"我接回来"。
    private var aiHoldsRemote: Bool {
        state.pendingHandoff == nil && state.playback.by == TogetherActor.ai.rawValue
    }

    private var idleRemote: some View {
        Button { aiHoldsRemote ? seizeRemote() : askRemote() } label: {
            HStack(spacing: 10) {
                Image(systemName: aiHoldsRemote ? "hand.raised.fill" : "hand.raised")
                    .font(ChatFont.font(12, weight: .medium))
                Text(aiHoldsRemote ? TogetherCopy.takeBack : TogetherCopy.handoff)
                    .font(ChatFont.font(12, weight: .medium, design: .monospaced))
                    .tracking(1.2)
                Spacer(minLength: 8)
                Image(systemName: "arrow.right")
                    .font(ChatFont.font(10, weight: .semibold))
            }
            .foregroundStyle(TogetherSpec.sub)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(TogetherSpec.ink(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(TogetherPressStyle())
    }
    private var waitingRemote: some View {
        HStack(spacing: 10) {
            Text(TogetherCopy.waitingForHandoff(aiName))
                .font(ChatFont.font(11.5, design: .serif))
                .foregroundStyle(TogetherSpec.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { cancelRemote() } label: {
                Text(TogetherCopy.cancel)
                    .font(ChatFont.font(10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(TogetherSpec.sub)
            }
            .buttonStyle(TogetherPressStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(TogetherSpec.ink(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var offeredRemote: some View {
        Button { takeRemote() } label: {
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.fill")
                    .font(ChatFont.font(12, weight: .medium))
                Text(TogetherCopy.remoteOffered(aiName))
                    .font(ChatFont.font(12, weight: .medium, design: .monospaced))
                    .tracking(1.1)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Image(systemName: "checkmark")
                    .font(ChatFont.font(10, weight: .bold))
            }
            .foregroundStyle(TogetherSpec.charcoal.opacity(0.85))
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(TogetherSpec.ink(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(TogetherPressStyle())
    }

    // MARK: - 共用零件(跟小胶囊同一套:玻璃面、发丝线、等宽注脚)

    private var lib: TogetherLibrary { hub.library }

    @ViewBuilder
    private func roomCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            // 卡片面走全局 card 角色(有壁纸时带 surfaceOpacity),和装扮里那张卡同一个变量
            .background(TogetherSpec.cardSurface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(TogetherSpec.ink(0.06), lineWidth: 0.8)
            )
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .font(ChatFont.font(9.5, weight: .semibold, design: .monospaced))
            .tracking(1.9)
            .foregroundStyle(TogetherSpec.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var divider: some View {
        Rectangle()
            .fill(TogetherSpec.ink(0.06))
            .frame(height: 0.7)
    }

    private func rowGlyph(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(ChatFont.font(11, weight: .medium))
            .foregroundStyle(TogetherSpec.charcoal.opacity(0.75))
            .frame(width: 28, height: 28)
            .background(TogetherSpec.ink(0.05), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    // 标题只有一套规则,走文件级的 togetherRoomTitle —— 这里再写一份,
    // 两边迟早会分叉(一个是 nil 回落,一个是空串回落)。
    private func trackTitle(_ item: TogetherTrack?) -> String {
        togetherRoomTitle(item?.title)
    }

    private func roomKey(_ symbol: String, label: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(ChatFont.font(12, weight: .medium))
                .foregroundStyle(active ? TogetherSpec.charcoal : TogetherSpec.sub)
                .frame(width: 32, height: 32)
                .background(active ? TogetherSpec.ink(0.08) : TogetherSpec.ink(0.04),
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(TogetherSpec.ink(0.07), lineWidth: 0.7)
                )
                .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(TogetherPressStyle())
        .accessibilityLabel(label)
    }

    // MARK: - 动作(每一下都落盘,别让界面自己演)

    private var stampAllowed: Bool {
        guard let t = track, !t.id.isEmpty else { return false }
        return TogetherStore.shared.canStamp(by: .user, trackId: t.id)
    }

    private func takeQueue(_ list: TogetherPlaylist) {
        guard let firstId = list.tracks.first, let first = lib.track(id: firstId) else {
            MinisToast.show(TogetherCopy.noSongsYet, systemImage: "music.note")
            return
        }
        if !player.start(first, by: .user, queue: list.tracks, queueSource: list.id) {
            MinisToast.show(TogetherCopy.unplayableTrack, systemImage: "exclamationmark.triangle")
        }
        hub.refreshNow()
    }

    // 本机播放器还没加载曲目时,play/pause 直接起播,不然刚进页面这颗键是死的
    private func playPause() {
        if player.track == nil, let now = track {
            let queue = state.playback.queue.isEmpty
                ? resolvedQueue(of: state.playback.queueSource)
                : state.playback.queue
            if !player.start(now, from: state.playback.position, by: .user,
                             queue: queue, queueSource: state.playback.queueSource) {
                MinisToast.show(TogetherCopy.unplayableTrack, systemImage: "exclamationmark.triangle")
            }
            hub.refreshNow()
            return
        }
        player.userToggle()
        hub.refreshNow()
    }

    /// 一个来源名字 → 一串歌。整页只在这里翻这一道。
    /// 以前只有「歌单 id」一种,`"liked"`/`"all-songs"` 这种约定名字
    /// 进来的话解析出来是空,按播放就变成「没有队列」。
    private func resolvedQueue(of source: String?) -> [String] {
        switch source {
        case .some(togetherRoomLikedId):
            return likedIds
        case .some("all-songs"):
            return hub.library.tracks.map(\.id)
        case let .some(id):
            let list = livePlaylists.first { $0.id == id }?.tracks ?? []
            return list.isEmpty ? hub.library.tracks.map(\.id) : list
        case .none:
            return hub.library.tracks.map(\.id)
        }
    }

    private func collapsedIfNeeded(_ id: String) {
        guard expanded == id else { return }
        withAnimation(TogetherCurve.springPhysics) { expanded = nil }
    }

    private func openLiked() {
        guard !likedIds.isEmpty else {
            MinisToast.show(TogetherCopy.likedEmpty, systemImage: "heart")
            return
        }
        songsFor = togetherRoomLikedId
        sheet = .songs
    }

    // [T-room-library 11-11] 曲库是空的就明说,别弹一个空壳让人以为坏了。
    private func openLibrary() {
        guard !lib.tracks.isEmpty else {
            MinisToast.show(TogetherCopy.noSongsYet, systemImage: "music.note")
            return
        }
        songsFor = togetherRoomLibraryId
        sheet = .songs
    }

    private func commitCreate() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        // [T-room-silent 11-11] 存不下的时候原来一声不吭:字没了,歌单也没出来,
        // 她只会觉得这个键坏了。
        guard let id = TogetherStore.shared.createPlaylist(name: name, by: .user) else {
            MinisToast.show(TogetherCopy.saveFailed, systemImage: "exclamationmark.triangle")
            return
        }
        newName = ""
        creating = false
        expanded = id
        hub.refreshNow()
        MinisToast.show(TogetherCopy.newPlaylist, systemImage: "text.badge.plus")
    }

    private func commitRename(_ id: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        TogetherStore.shared.renamePlaylist(id: id, to: name, by: .user)
        hub.refreshNow()
        // renamePlaylist 自己不给回执,只能改完回头查一眼:名字没变就是没存上
        if hub.state.playlists.first(where: { $0.id == id })?.name != name {
            MinisToast.show(TogetherCopy.saveFailed, systemImage: "exclamationmark.triangle")
            return
        }
        newName = ""
        renaming = nil
        hub.refreshNow()
    }

    private func commitStamp() {
        guard let t = track else { return }
        let text = stampDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if TogetherStore.shared.addNote(at: shownPosition, text: text, by: .user, trackId: t.id, personaId: persona) {
            stampDraft = ""
            stampFocused = false
            hub.refreshNow()
            MinisToast.show(TogetherCopy.leaveALine, systemImage: "quote.bubble")
        } else {
            MinisToast.show(TogetherCopy.oneLineOnly, systemImage: "quote.bubble")
        }
    }

    private func seizeRemote() {
        guard let t = state.track else { askRemote(); return }
        let src = state.playback.queueSource
        _ = player.start(t, from: state.playback.position, by: .user,
                        queue: resolvedQueue(of: src), queueSource: src)
    }

    private func askRemote() {
        if TogetherStore.shared.requestHandoff(to: TogetherActor.ai.rawValue, by: .user) {
            hub.refreshNow()
            MinisToast.show(TogetherCopy.handoff, systemImage: "hand.raised")
        } else {
            MinisToast.show(TogetherCopy.handoffFailed, systemImage: "exclamationmark.triangle")
        }
    }

    private func cancelRemote() {
        TogetherStore.shared.cancelHandoff(by: .user)
        hub.refreshNow()
    }

    private func takeRemote() {
        TogetherStore.shared.acceptHandoff()
        hub.refreshNow()
        MinisToast.show(TogetherCopy.youDriving, systemImage: "hand.point.right")
    }
}

// MARK: - 队列:这一刻往后要放的

struct TogetherRoomQueueSheet: View {
    @ObservedObject private var player = TogetherPlayer.shared
    @ObservedObject private var hub = TogetherStateHub.shared
    @Environment(\.dismiss) private var dismiss

    private var lib: TogetherLibrary { hub.library }
    @State private var reorder = false

    /// 队列就是队列。原来空了就拿整库顶上去,点一首等于把全库塞进队列,
    /// 「播放队列」这四个字就对不上——空就老实显示空态。
    private var queuedIds: [String] {
        hub.state.playback.queue.filter { lib.track(id: $0) != nil }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(TogetherCopy.queueTitle)
                    .font(ChatFont.font(13, weight: .semibold, design: .serif))
                    .foregroundStyle(TogetherSpec.charcoal)
                Text("\(queuedIds.count)")
                    .font(ChatFont.font(10, design: .monospaced))
                    .foregroundStyle(TogetherSpec.muted)
                Spacer(minLength: 8)
                if !queuedIds.isEmpty {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { reorder.toggle() }
                    } label: {
                        Text(reorder ? TogetherCopy.done : AppLocalized("Reorder", comment: "一起听 · 排顺序"))
                            .font(ChatFont.font(11, weight: .medium))
                            .foregroundStyle(TogetherSpec.sub)
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .background(TogetherSpec.ink(0.05), in: Capsule())
                    }
                    .buttonStyle(TogetherPressStyle())
                    // 队列可清：清完回落到曲库顺序
                    Button {
                        _ = TogetherStore.shared.clearQueue(by: .user)
                        hub.refreshNow()
                    } label: {
                        Text(AppLocalized("Clear", comment: "一起听 · 清空队列"))
                            .font(ChatFont.font(11, weight: .medium))
                            .foregroundStyle(TogetherSpec.sub)
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .background(TogetherSpec.ink(0.05), in: Capsule())
                    }
                    .buttonStyle(TogetherPressStyle())
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(ChatFont.font(11, weight: .semibold))
                        .foregroundStyle(TogetherSpec.sub)
                        .frame(width: 30, height: 30)
                        .background(TogetherSpec.ink(0.05), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TogetherPressStyle())
                .accessibilityLabel(TogetherCopy.cancel)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 12)

            if queuedIds.isEmpty {
                queueEmpty
            } else {
                // 可删（左滑）/ 可排（长按拖动）/ 可清（上面那颗 Clear）
                List {
                    ForEach(Array(queuedIds.enumerated()), id: \.element) { index, id in
                        row(id: id, index: index)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    }
                    .onMove { from, to in
                        var ids = queuedIds
                        ids.move(fromOffsets: from, toOffset: to)
                        _ = TogetherStore.shared.setQueue(ids, by: .user)
                        hub.refreshNow()
                    }
                    .onDelete { offsets in
                        var ids = queuedIds
                        ids.remove(atOffsets: offsets)
                        _ = TogetherStore.shared.setQueue(ids, by: .user)
                        hub.refreshNow()
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.editMode, .constant(reorder ? EditMode.active : EditMode.inactive))
            }
        }
        // [T-room-sheet 11-11] 这一页原来没有底:弹出来是系统那张白纸/黑板,
        // 和房间的纸面不是一套。曲库那页有底,这页漏了。
        // 底走全局 canvas:日间白、夜间黑,和房间里其它页同一套。
        .background(TogetherSpec.pageCanvas.ignoresSafeArea())
    }

    private var queueEmpty: some View {
        VStack(spacing: 8) {
            Text(TogetherCopy.queueEmptyTitle)
                .font(ChatFont.font(13, weight: .medium, design: .serif))
                .foregroundStyle(TogetherSpec.charcoal)
            Text(TogetherCopy.queueEmptyHint)
                .font(ChatFont.font(10.5, design: .monospaced))
                .foregroundStyle(TogetherSpec.muted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 34)
        .padding(.vertical, 46)
    }

    private func row(id: String, index: Int) -> some View {
        let item = lib.track(id: id)
        let playing = player.track?.id == id
        return Button {
            guard let item else { return }
            _ = player.start(item, by: .user, queue: queuedIds, queueSource: hub.state.playback.queueSource)
            hub.refreshNow()
        } label: {
            HStack(spacing: 10) {
                Text("\(index + 1)")
                    .font(ChatFont.font(10, design: .monospaced))
                    .foregroundStyle(TogetherSpec.muted)
                    .frame(width: 20, alignment: .trailing)
                VStack(alignment: .leading, spacing: 3) {
                    Text(togetherRoomTitle(item?.title))
                        .font(ChatFont.font(12.5, weight: playing ? .semibold : .regular))
                        .foregroundStyle(TogetherSpec.charcoal)
                        .lineLimit(1)
                    if let artist = item?.artist, !artist.isEmpty {
                        Text(artist)
                            .font(ChatFont.font(10, design: .monospaced))
                            .foregroundStyle(TogetherSpec.muted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if playing {
                    Image(systemName: "waveform")
                        .font(ChatFont.font(10, weight: .semibold))
                        .foregroundStyle(TogetherSpec.charcoal.opacity(0.7))
                        .symbolEffect(.variableColor.iterative, options: .repeating)
                } else if let item {
                    Text(togetherRoomDuration(item.duration))
                        .font(ChatFont.font(10, design: .monospaced))
                        .foregroundStyle(TogetherSpec.muted)
                }
            }
            .contentShape(Rectangle())
            .padding(.vertical, 10)
        }
        .buttonStyle(TogetherPressStyle())
    }

    private func sheetHeader(title: String, count: Int) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(ChatFont.font(13, weight: .semibold, design: .serif))
                .foregroundStyle(TogetherSpec.charcoal)
            Text("\(count)")
                .font(ChatFont.font(10, design: .monospaced))
                .foregroundStyle(TogetherSpec.muted)
            Spacer(minLength: 8)
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(ChatFont.font(11, weight: .semibold))
                    .foregroundStyle(TogetherSpec.sub)
                    .frame(width: 30, height: 30)
                    .background(TogetherSpec.ink(0.05), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(TogetherPressStyle())
            .accessibilityLabel(TogetherCopy.cancel)
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 12)
    }
}
// MARK: - 歌单里放什么

// 喜欢不是一个能往里塞的歌单,它只是曲库的一个过滤面
// 喜欢不是真歌单,给它一个约定的名字。store 那边(queueSource 的注释)写的
// 就是 "liked",两边说同一个词,别自成一套。
let togetherRoomLikedId = "liked"

// [T-room-library 11-11] 整库也是一个"面":曲库那页既能看全部,也能点着放。
// 和 store 的 queueSource 约定同名(见 TogetherPlayback.queueSource 注释),
// 歌单 id 是 "p_<uuid>" 生成的,永远不会撞上这两个词。
let togetherRoomLibraryId = "all-songs"

struct TogetherRoomSongsSheet: View {
    let playlistId: String
    let sessionPersonaId: String?

    @ObservedObject private var hub = TogetherStateHub.shared
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    // [一起听全修 12-20] 导入歌、删歌的入口接回 UI（导入器/删歌方法早就有，没人调）
    @State private var showImporter = false
    @State private var importing = false
    @State private var pendingDelete: TogetherTrack?

    private var lib: TogetherLibrary { hub.library }
    private var persona: String { sessionPersonaId ?? TogetherState.defaultPersona }
    private var isLiked: Bool { playlistId == togetherRoomLikedId }

    // [T-room-library 11-11] 曲库面:只看、只放,不增删(增删要有个去处,
    // 这页没有)。它和"喜欢"一样是过滤面,不是真歌单。
    private var isLibraryBrowse: Bool { playlistId == togetherRoomLibraryId }

    // 已在歌单里的曲目 id,加过的显示减号
    private var chosen: Set<String> {
        Set(hub.state.playlists.first { $0.id == playlistId }?.tracks ?? [])
    }

    private var pool: [TogetherTrack] {
        var base = lib.tracks
        if isLiked {
            let ids = Set(hub.state.likedTrackIds(for: persona))
            base = base.filter { ids.contains($0.id) }
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.title.lowercased().contains(q) || $0.artist.lowercased().contains(q)
        }
    }

    // 点一行时给它排的队。搜索只影响"看什么",不该把队列缩成搜出来的那几首。
    private var playOrder: [String] {
        if isLiked {
            let ids = Set(hub.state.likedTrackIds(for: persona))
            return lib.tracks.filter { ids.contains($0.id) }.map(\.id)
        }
        return lib.tracks.map(\.id)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(headerTitle)
                    .font(ChatFont.font(13, weight: .semibold, design: .serif))
                    .foregroundStyle(TogetherSpec.charcoal)
                Text("\(pool.count)")
                    .font(ChatFont.font(10, design: .monospaced))
                    .foregroundStyle(TogetherSpec.muted)
                Spacer(minLength: 8)
                if isLibraryBrowse {
                    Button {
                        if importing { return }
                        showImporter = true
                    } label: {
                        Image(systemName: importing ? "hourglass" : "square.and.arrow.down")
                            .font(ChatFont.font(12, weight: .medium))
                            .foregroundStyle(TogetherSpec.sub)
                            .frame(width: 30, height: 30)
                            .background(TogetherSpec.ink(0.05), in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(TogetherPressStyle())
                    .accessibilityLabel(AppLocalized("Import songs", comment: "一起听 · 导入歌曲"))
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(ChatFont.font(11, weight: .semibold))
                        .foregroundStyle(TogetherSpec.sub)
                        .frame(width: 30, height: 30)
                        .background(TogetherSpec.ink(0.05), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TogetherPressStyle())
                .accessibilityLabel(TogetherCopy.cancel)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 12)
            // [一起听全修 12-20] 曲库是所有人设共享的，喜欢/刻字按人设分开——明说。
            Text(TogetherCopy.sharedLibraryNote)
                .font(ChatFont.font(9.5, design: .monospaced))
                .foregroundStyle(TogetherSpec.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            searchField
            songList
        }
        .background(TogetherSpec.pageCanvas.ignoresSafeArea())
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.audio, .movie, .mpeg4Movie, .quickTimeMovie],
                      allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            importing = true
            Task { @MainActor in
                let importer = LocalFileImporter()
                let added = await importer.importFiles(urls)
                importing = false
                hub.refreshLibraryNow()
                if added.isEmpty, let first = importer.lastFailures.first {
                    MinisToast.show("\(first.name)：\(first.reason)", systemImage: "exclamationmark.triangle")
                } else if !added.isEmpty {
                    MinisToast.show(AppLocalized("Added to the library", comment: "一起听 · 导入完成"), systemImage: "music.note")
                }
            }
        }
        .alert(AppLocalized("Delete this song?", comment: "一起听 · 删歌确认"),
               isPresented: Binding(get: { pendingDelete != nil },
                                    set: { if !$0 { pendingDelete = nil } })) {
            Button(AppLocalized("Delete", comment: "一起听 · 删歌"), role: .destructive) {
                if let t = pendingDelete {
                    TogetherStore.shared.deleteTrackPermanently(t.id, by: .user)
                    hub.refreshLibraryNow()
                }
                pendingDelete = nil
            }
            Button(TogetherCopy.cancel, role: .cancel) { pendingDelete = nil }
        } message: {
            Text(AppLocalized("The file is removed from disk. Likes, playlists and engravings pointing at it are cleaned up.",
                              comment: "一起听 · 删歌说明"))
        }
    }
}

extension TogetherRoomSongsSheet {

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(ChatFont.font(11, weight: .medium))
                .foregroundStyle(TogetherSpec.muted)
            TextField(TogetherCopy.searchSongOrArtist, text: $query)
                .font(ChatFont.font(12))
                .foregroundStyle(TogetherSpec.charcoal)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(TogetherSpec.ink(0.045), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }

    private var isLibraryEmpty: Bool {
        !isLiked && lib.tracks.isEmpty
    }

    private var headerTitle: String {
        if isLiked { return AppLocalized("Liked songs", comment: "一起听 · 喜欢的歌") }
        if isLibraryBrowse { return TogetherCopy.libraryTitle }
        return TogetherCopy.addSongs
    }

    // 三种空:喜欢的里没有、搜不到、曲库本身是空的
    private var emptyLine: String {
        if isLiked { return TogetherCopy.likedEmpty }
        if isLibraryEmpty { return TogetherCopy.emptyTitle(ChatAddressing.assistant(sessionPersonaId: sessionPersonaId)) }
        return TogetherCopy.noSongsYet
    }

    private var songList: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 0) {
                ForEach(pool, id: \.id) { t in
                    row(t)
                }
                if pool.isEmpty {
                    VStack(spacing: 6) {
                        Text(emptyLine)
                            .font(ChatFont.font(12, design: .serif))
                            .foregroundStyle(TogetherSpec.charcoal)
                        if isLibraryEmpty {
                            Text(TogetherCopy.emptyHint(ChatAddressing.assistant(sessionPersonaId: sessionPersonaId)))
                                .font(ChatFont.font(10.5, design: .monospaced))
                                .foregroundStyle(TogetherSpec.muted)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 26)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
    }
}

extension TogetherRoomSongsSheet {

    private func row(_ t: TogetherTrack) -> some View {
        let chosen = chosen.contains(t.id)
        return Button {
            // [T-room-liked-play 11-11] 喜欢是过滤面,不是容器,原来这一页
            // 点了完全没反应——行看着明明能点。现在点一下放这首,队列给喜欢的顺序。
            if isLiked || isLibraryBrowse {
                // 搜索只决定"看什么",队列还是整个面的顺序——不然搜一首放一首,
                // 队列里就只剩那一首,下一首没了。
                let order = playOrder
                _ = TogetherPlayer.shared.start(
                    t, by: .user,
                    queue: order.isEmpty ? [t.id] : order,
                    queueSource: isLiked ? togetherRoomLikedId : togetherRoomLibraryId
                )
                dismiss()
                return
            }
            if chosen {
                TogetherStore.shared.removeTrack(t.id, from: playlistId)
            } else {
                TogetherStore.shared.addTrack(t.id, to: playlistId)
            }
            hub.refreshNow()
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(togetherRoomTitle(t.title))
                        .font(ChatFont.font(12, weight: .medium))
                        .foregroundStyle(TogetherSpec.charcoal)
                        .lineLimit(1)
                    if !t.artist.isEmpty {
                        Text(t.artist)
                            .font(ChatFont.font(10, design: .monospaced))
                            .foregroundStyle(TogetherSpec.muted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if !isLiked && !isLibraryBrowse {
                    Image(systemName: chosen ? "minus.circle" : "plus.circle")
                        .font(ChatFont.font(13, weight: .medium))
                        .foregroundStyle(chosen ? TogetherSpec.charcoal.opacity(0.55) : TogetherSpec.sub)
                }
            }
            .contentShape(Rectangle())
            .padding(.vertical, 9)
        }
        .buttonStyle(TogetherPressStyle())
        // 删歌只从曲库面给（喜欢是个过滤面，删了会让人以为只是取消喜欢）
        .contextMenu {
            if isLibraryBrowse {
                Button(role: .destructive) {
                    pendingDelete = t
                } label: {
                    Label(AppLocalized("Delete song", comment: "一起听 · 删掉这首歌"), systemImage: "trash")
                }
            }
        }
    }
}

// MARK: - 房间和弹层共用的小零件

// 曲名和歌手都可能空,给一个统一的兜底,免得三处各写一遍
func togetherRoomTitle(_ raw: String?) -> String {
    let text = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? TogetherCopy.untitledTrack : text
}

func togetherRoomDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "" }
    let total = Int(seconds.rounded())
    return String(format: "%d:%02d", total / 60, total % 60)
}

// MARK: - 还差两颗小零件

extension TogetherRoomView {

    // 歌单名后面那颗小箭头:暗示这行能推进去看里面有什么
    private var chevronGlyph: some View {
        Image(systemName: "chevron.right")
            .font(ChatFont.font(10, weight: .semibold))
            .foregroundStyle(TogetherSpec.muted)
    }

    // 相册选图那行要的是 label,不能是 Button,所以单独画一遍同款皮
    private func roomKeyLabel(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(ChatFont.font(12, weight: .medium))
            .foregroundStyle(TogetherSpec.sub)
            .frame(width: 32, height: 32)
            .background(TogetherSpec.ink(0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(TogetherSpec.ink(0.07), lineWidth: 0.7)
            )
    }
}
// MARK: - 歌词幕(房间自己的一层)

/// 整页歌词。点一行就跳过去,长按一行把它刻在这首歌上。
struct TogetherRoomLyrics: View {
    let track: TogetherTrack?
    let lyrics: TogetherLyrics?
    let position: Double
    let sessionPersonaId: String?

    @ObservedObject private var hub = TogetherStateHub.shared
    @Environment(\.dismiss) private var dismiss

    private var persona: String { sessionPersonaId ?? TogetherState.defaultPersona }

    var body: some View {
        ZStack {
            TogetherSpec.pageCanvas.ignoresSafeArea()
            stageWallpaper
            VStack(spacing: 0) {
                header
                TogetherLyricsList(lyrics: lyrics,
                                   position: position,
                                   autoLocateOnAppear: true,
                                   emptyText: TogetherCopy.noLyrics,
                                   loopLine: hub.state.loopLine(trackId: track?.id ?? "", for: persona))
                    .padding(.horizontal, 22)
            }
        }
        .presentationBackground(TogetherSpec.pageCanvas)
    }

    /// 歌词整页的底:和房间同一张壁纸、同一套画法(见 TogetherWallpaperLayer)。
    private var stageWallpaper: some View {
        TogetherWallpaperLayer(minShade: 0.55)
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(togetherRoomTitle(track?.title))
                    .font(ChatFont.font(14, weight: .semibold))
                    .foregroundStyle(TogetherSpec.ink(0.92))
                    .lineLimit(1)
                Text(togetherRoomTitle(track?.artist))
                    .font(ChatFont.font(11))
                    .foregroundStyle(TogetherSpec.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(ChatFont.font(12.5, weight: .semibold))
                    .foregroundStyle(TogetherSpec.sub)
                    .frame(width: 30, height: 30)
                    .background(TogetherSpec.ink(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TogetherPressStyle())
            .accessibilityLabel(TogetherCopy.a11yCollapse)
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }
}

// MARK: - 一起听的壁纸层

/// 一起听的壁纸。画法和装扮设置里那套完全一致(`AppearanceBackdrop`):
/// 图铺满整页、纱是全局 `wallpaperShade`(装扮里能调)、小图先垫一层
/// 模糊放大再盖原图居中,免得拉糊。
///
/// [T-room-cssvars 11-11] 她原话:「css全局变量。UI语言统一,与装扮设置里,
/// 更换壁纸的逻辑一样,把壁纸整个展示出来。没放壁纸,日间模式白,夜间模式黑。」
/// ——所以这一页不再自己定义「上 0.74 中 0.26 下实底」那种纱,那些等于
/// 把壁纸裁成一条。图的来源还是房间自己的槽位(`wallpaper-now`),和聊天页
/// 那张各管各(她选了「保持独立」)。
struct TogetherWallpaperLayer: View {
    /// 纱的最小厚度。房间用全局值(图片当主角);歌词整页要压一行行字,
    /// 默认那 0.08 压不住,给它一个下限——只压底,不动图的比例。
    var minShade: Double = 0

    @ObservedObject private var studio = AppearanceStudio.shared

    var body: some View {
        GeometryReader { geo in
            if let url = TogetherImages.url(for: TogetherImages.wallpaperNow),
               let image = TogetherImages.cachedImage(for: url) {
                ZStack {
                    if AppearanceBackdrop.needsDoubleLayer(image) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .blur(radius: 28, opaque: true)
                            .clipped()
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                    } else {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .clipped()
                    }
                    TogetherSpec.pageCanvas.opacity(max(studio.wallpaperShade, minShade))
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}
