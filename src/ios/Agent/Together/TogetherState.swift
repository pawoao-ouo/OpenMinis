//
//  TogetherState.swift
//  MinisApp
//
//  一起听 · 数据模型。
//
//  这份结构和 /var/minis/shared/together/state.json 一一对应，字段名不能改：
//  面板、App、我（通过 together 命令）三方读的是同一个文件。
//
//  所有 decode 都走默认值：文件缺字段、多字段、类型不对，都不许让整份状态失败。
//  一份坏数据换来"歌没了"是最贵的错。
//

import Foundation
import CoreFoundation

// MARK: - Track

struct TogetherTrack: Codable, Equatable, Identifiable {
    var id: String = ""
    var title: String = ""
    var titleEn: String?
    var artist: String = ""
    var duration: Double = 0
    var cover: String?
    /// 相对 together 根目录的音频路径
    var file: String?
    /// 相对 together 根目录的歌词路径
    var lyrics: String?

    init() {}

    init(id: String, title: String, artist: String, duration: Double,
         titleEn: String? = nil, cover: String? = nil, file: String? = nil, lyrics: String? = nil) {
        self.id = id
        self.title = title
        self.titleEn = titleEn
        self.artist = artist
        self.duration = duration
        self.cover = cover
        self.file = file
        self.lyrics = lyrics
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        titleEn = try? c.decodeIfPresent(String.self, forKey: .titleEn)
        artist = (try? c.decodeIfPresent(String.self, forKey: .artist)) ?? ""
        duration = (try? c.decodeIfPresent(Double.self, forKey: .duration)) ?? 0
        cover = try? c.decodeIfPresent(String.self, forKey: .cover)
        file = try? c.decodeIfPresent(String.self, forKey: .file)
        lyrics = try? c.decodeIfPresent(String.self, forKey: .lyrics)
    }
}

// MARK: - Playback

struct TogetherPlayback: Codable, Equatable {
    var position: Double = 0
    var playing: Bool = false
    /// "user" / "ai"，不是名字——名字会变
    var by: String?
    var updatedAt: Int = 0
    /// 顺序 / 单曲循环。面板和自动续播读同一份，不然两边各有一套。
    var shuffle: Bool = false
    var repeatOne: Bool = false
    /// 全部循环：只有开了，最后一首的下一首才绕回第一首；关着就停在最后一首。
    /// 旧 state.json 里没有这个字段 → 读进来当关，不许崩、不许丢别的字段。
    var repeatAll: Bool = false
    /// 真正的播放队列（trackId 顺序）。空就按曲库顺序播。
    var queue: [String] = []
    /// 当前队列是从哪个列表点进来的（"liked" / "all-songs" / "library" / 歌单 id）。
    /// 只记来源、不记人名：队列页标"这串歌从哪来"用。老文件没有 → nil，不编。
    var queueSource: String?
    /// 随机播放时的固定出牌顺序（Nuage 的两数组做法：queue 不动，顺序单独存）。
    /// 持久化：切歌/切列表/开关随机都不重洗，当前这首钉在原地。
    var shuffleOrder: [String] = []
    /// 旧字段：她按下的暂停是否还"攥在手里"。 [一起听全修 12-20] 现在永远
    /// 写 false、也没人读它拦人——暂停只是状态，不是权限收回。字段留着只为
    /// 兼容旧 state.json 的反序列化。
    var heldPause: Bool = false
    /// 最近一次改队列的那一方。
    var updatedBy: String?

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        position = (try? c.decodeIfPresent(Double.self, forKey: .position)) ?? 0
        playing = (try? c.decodeIfPresent(Bool.self, forKey: .playing)) ?? false
        by = try? c.decodeIfPresent(String.self, forKey: .by)
        updatedAt = (try? c.decodeIfPresent(Int.self, forKey: .updatedAt)) ?? 0
        shuffle = (try? c.decodeIfPresent(Bool.self, forKey: .shuffle)) ?? false
        repeatOne = (try? c.decodeIfPresent(Bool.self, forKey: .repeatOne)) ?? false
        // 老数据没有这一项：读成"关"，不崩、不丢别的字段。
        repeatAll = (try? c.decodeIfPresent(Bool.self, forKey: .repeatAll)) ?? false
        queue = (try? c.decodeIfPresent([String].self, forKey: .queue)) ?? []
        queueSource = try? c.decodeIfPresent(String.self, forKey: .queueSource)
        shuffleOrder = (try? c.decodeIfPresent([String].self, forKey: .shuffleOrder)) ?? []
        heldPause = (try? c.decodeIfPresent(Bool.self, forKey: .heldPause)) ?? false
        updatedBy = try? c.decodeIfPresent(String.self, forKey: .updatedBy)
    }
}

// MARK: - Note（留在某一秒的话）

struct TogetherNote: Codable, Equatable, Identifiable {
    var id: String = ""
    var trackId: String = ""
    /// 这首歌里的第几秒。播到这里才浮出来。
    var at: Double = 0
    var from: String = "ai"
    var text: String = ""
    var ts: Int = 0
    // [一起听全修 12-20] 刻字按人设分：记下是哪个人设留的字。
    // nil = 老数据（共享），所有人设可见。
    var persona: String? = nil

    init() {}

    init(id: String, trackId: String, at: Double, from: String, text: String, ts: Int, persona: String? = nil) {
        self.id = id
        self.trackId = trackId
        self.at = at
        self.from = from
        self.text = text
        self.ts = ts
        self.persona = persona
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        trackId = (try? c.decodeIfPresent(String.self, forKey: .trackId)) ?? ""
        at = (try? c.decodeIfPresent(Double.self, forKey: .at)) ?? 0
        from = (try? c.decodeIfPresent(String.self, forKey: .from)) ?? "ai"
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        ts = (try? c.decodeIfPresent(Int.self, forKey: .ts)) ?? 0
        persona = try? c.decodeIfPresent(String.self, forKey: .persona)
    }
}

// MARK: - Playlist

struct TogetherPlaylist: Codable, Equatable, Identifiable {
    var id: String = ""
    var name: String = ""
    var bg: String?
    var tracks: [String] = []
    var updatedBy: String?
    var ts: Int = 0
    /// 自定义封面：相对 shared 根的图片路径（images/xxx.jpg）
    var image: String?
    /// 软删除。真删会被并集合并捞回来。
    var deleted: Bool = false
    /// 歌单标签（图3）
    var tags: [String] = []
    /// 歌单简介（图3，最多1000字）
    var desc: String = ""

    init() {}

    init(id: String, name: String, bg: String? = nil, tracks: [String] = [],
         updatedBy: String? = nil, ts: Int = 0, image: String? = nil,
         tags: [String] = [], desc: String = "") {
        self.id = id
        self.name = name
        self.bg = bg
        self.tracks = tracks
        self.updatedBy = updatedBy
        self.ts = ts
        self.image = image
        self.deleted = false
        self.tags = tags
        self.desc = desc
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        bg = try? c.decodeIfPresent(String.self, forKey: .bg)
        tracks = (try? c.decodeIfPresent([String].self, forKey: .tracks)) ?? []
        updatedBy = try? c.decodeIfPresent(String.self, forKey: .updatedBy)
        ts = (try? c.decodeIfPresent(Int.self, forKey: .ts)) ?? 0
        image = try? c.decodeIfPresent(String.self, forKey: .image)
        deleted = (try? c.decodeIfPresent(Bool.self, forKey: .deleted)) ?? false
        tags = (try? c.decodeIfPresent([String].self, forKey: .tags)) ?? []
        desc = (try? c.decodeIfPresent(String.self, forKey: .desc)) ?? ""
    }
}

// MARK: - 我的在场

struct TogetherMood: Codable, Equatable {
    var word: String = ""
    var intensity: Int = 3
    // [一起听全修 12-20] 在场心情按人设分：nil = 老数据（共享）。
    var persona: String? = nil

    init() {}

    init(word: String, intensity: Int = 3, persona: String? = nil) {
        self.word = word
        self.intensity = intensity
        self.persona = persona
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        word = (try? c.decodeIfPresent(String.self, forKey: .word)) ?? ""
        intensity = (try? c.decodeIfPresent(Int.self, forKey: .intensity)) ?? 3
        persona = try? c.decodeIfPresent(String.self, forKey: .persona)
    }
}

struct TogetherPresence: Codable, Equatable {
    var listening: Bool = false
    var mood: TogetherMood?
    var wantToTalk: Bool = false
    var updatedAt: Int = 0

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        listening = (try? c.decodeIfPresent(Bool.self, forKey: .listening)) ?? false
        mood = try? c.decodeIfPresent(TogetherMood.self, forKey: .mood)
        wantToTalk = (try? c.decodeIfPresent(Bool.self, forKey: .wantToTalk)) ?? false
        updatedAt = (try? c.decodeIfPresent(Int.self, forKey: .updatedAt)) ?? 0
    }
}

/// 我推过的歌。为什么、什么时候。下一回合我靠这个才记得。
struct TogetherHistoryItem: Codable, Equatable, Identifiable {
    var id: String = ""
    var trackId: String = ""
    var why: String = ""
    var ts: Int = 0

    init() {}

    init(id: String, trackId: String, why: String, ts: Int) {
        self.id = id
        self.trackId = trackId
        self.why = why
        self.ts = ts
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        trackId = (try? c.decodeIfPresent(String.self, forKey: .trackId)) ?? ""
        why = (try? c.decodeIfPresent(String.self, forKey: .why)) ?? ""
        ts = (try? c.decodeIfPresent(Int.self, forKey: .ts)) ?? 0
    }
}

struct TogetherMe: Codable, Equatable {
    var presence = TogetherPresence()
    var history: [TogetherHistoryItem] = []
    var lastSpokeAt: Int = 0
    var spokenToday: Int = 0
    var spokenDay: String = ""

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        presence = (try? c.decodeIfPresent(TogetherPresence.self, forKey: .presence)) ?? TogetherPresence()
        history = (try? c.decodeIfPresent([TogetherHistoryItem].self, forKey: .history)) ?? []
        lastSpokeAt = (try? c.decodeIfPresent(Int.self, forKey: .lastSpokeAt)) ?? 0
        spokenToday = (try? c.decodeIfPresent(Int.self, forKey: .spokenToday)) ?? 0
        spokenDay = (try? c.decodeIfPresent(String.self, forKey: .spokenDay)) ?? ""
    }
}

// MARK: - Event（她的动作，我读得到）

struct TogetherEvent: Codable, Equatable, Identifiable {
    var id: String = ""
    var type: String = ""
    var by: String = ""
    var ts: Int = 0
    var detail: TogetherEventDetail?

    init() {}

    init(id: String, type: String, by: String, ts: Int, detail: TogetherEventDetail? = nil) {
        self.id = id
        self.type = type
        self.by = by
        self.ts = ts
        self.detail = detail
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? ""
        by = (try? c.decodeIfPresent(String.self, forKey: .by)) ?? ""
        ts = (try? c.decodeIfPresent(Int.self, forKey: .ts)) ?? 0
        detail = try? c.decodeIfPresent(TogetherEventDetail.self, forKey: .detail)
    }
}

/// 事件附带的信息。字段故意做宽：切歌记 trackId，拖动记 position，循环记 count。
struct TogetherEventDetail: Codable, Equatable {
    var trackId: String?
    var position: Double?
    var count: Int?
    var path: String?
    var text: String?
    /// 被压住的 AI 动作（只在 type == "suppressed" 的事件上）：原来那条事件的 type。
    var suppressedType: String?
    /// 被压住的原因：held-pause（她攥着暂停）/ quiet-window（她刚动过手两秒内）/ stale（比她最后一次手动还旧）。
    var suppressedReason: String?

    init(trackId: String? = nil, position: Double? = nil, count: Int? = nil,
         path: String? = nil, text: String? = nil,
         suppressedType: String? = nil, suppressedReason: String? = nil) {
        self.trackId = trackId
        self.position = position
        self.count = count
        self.path = path
        self.text = text
        self.suppressedType = suppressedType
        self.suppressedReason = suppressedReason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        trackId = try? c.decodeIfPresent(String.self, forKey: .trackId)
        position = try? c.decodeIfPresent(Double.self, forKey: .position)
        count = try? c.decodeIfPresent(Int.self, forKey: .count)
        path = try? c.decodeIfPresent(String.self, forKey: .path)
        text = try? c.decodeIfPresent(String.self, forKey: .text)
        suppressedType = try? c.decodeIfPresent(String.self, forKey: .suppressedType)
        suppressedReason = try? c.decodeIfPresent(String.self, forKey: .suppressedReason)
    }
}

/// 遥控器正在递交中：已经提出、还没落到对方手里。
/// 交接不是一拍即合——pending 期间旧的持有人继续说了算，
/// 直到对方接手或超时自动落定。字段是新增的，老文件读进来是 nil。
struct TogetherPendingHandoff: Codable, Equatable {
    /// "user" / "ai"：遥控器要递给谁
    var to: String = ""
    /// "user" / "ai"：谁递出的
    var from: String = ""
    var requestedAt: Int = 0
    var requestedBy: String = ""

    init() {}

    init(to: String, from: String, requestedAt: Int, requestedBy: String) {
        self.to = to
        self.from = from
        self.requestedAt = requestedAt
        self.requestedBy = requestedBy
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        to = (try? c.decodeIfPresent(String.self, forKey: .to)) ?? ""
        from = (try? c.decodeIfPresent(String.self, forKey: .from)) ?? ""
        requestedAt = (try? c.decodeIfPresent(Int.self, forKey: .requestedAt)) ?? 0
        requestedBy = (try? c.decodeIfPresent(String.self, forKey: .requestedBy)) ?? ""
    }
}

// MARK: - 设备

struct TogetherDevice: Codable, Equatable {
    var online: Bool = false
    var lastSeen: Int = 0

    init() {}

    init(online: Bool, lastSeen: Int) {
        self.online = online
        self.lastSeen = lastSeen
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        online = (try? c.decodeIfPresent(Bool.self, forKey: .online)) ?? false
        lastSeen = (try? c.decodeIfPresent(Int.self, forKey: .lastSeen)) ?? 0
    }

    /// 在场是量出来的：online 只是"曾经在场过"的闩（markSeen 在真实在场
    /// 入口——打开面板/同步页、点播放——才置 true），lastSeen 在 10 分钟
    /// 窗口内才算在场。光 online=true、lastSeen 旧了，一律算不在场。
    func seenRecently(now: Int, window: Int = 600) -> Bool {
        online && lastSeen > 0 && now - lastSeen <= window
    }
}

struct TogetherDevices: Codable, Equatable {
    var user = TogetherDevice()
    var ai = TogetherDevice()

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        user = (try? c.decodeIfPresent(TogetherDevice.self, forKey: .user)) ?? TogetherDevice()
        ai = (try? c.decodeIfPresent(TogetherDevice.self, forKey: .ai)) ?? TogetherDevice()
    }
}

// MARK: - 整份状态

struct TogetherState: Codable, Equatable {
    var v: Int = 1
    var revision: Int = 0
    var updatedAt: Int = 0
    var track: TogetherTrack?
    var playback = TogetherPlayback()
    /// 喜欢的歌（旧字段，仍是「default」人设的喜欢；新数据写 likedByPersona）。
    var liked: [String] = []
    /// [一起听全修 12-20] 喜欢按人设分：personaId → [trackId]。
    var likedByPersona: [String: [String]] = [:]
    /// [一起听全修 12-20] 按人设的在场心情（在场状态本身是设备级的）。
    var moodByPersona: [String: TogetherMood] = [:]
    /// [一起听全修 12-20] 刻字（loopLines）按人设分：personaId → trackId → 那句话。
    var loopLinesByPersona: [String: [String: String]] = [:]

    var playlists: [TogetherPlaylist] = []
    var notes: [TogetherNote] = []
    /// 没歌词的歌，我写一句放这儿循环。键是 trackId。
    var loopLines: [String: String] = [:]
    var me = TogetherMe()
    var events: [TogetherEvent] = []
    var devices = TogetherDevices()
    /// 自定义图片槽位：key → 相对 shared 根的路径（images/xxx.jpg）。
    /// 键的约定见 TogetherImages：lyrics-cover / wallpaper-now / cover-1 …
    var images: [String: String] = [:]
    /// 心动共振（双人小秘密）
    var resonance: TogetherResonance?
    /// [一起听全修 12-20] 按人设分的心动共振：personaId → 共振。旧字段
    /// resonance 留着给没分人设的老数据（default）。
    var resonanceByPersona: [String: TogetherResonance] = [:]
    /// 这一轮"听这首歌"的刻录额度：每次听，你和我各只能刻一句。
    var listen = TogetherListen()
    /// 正在递交中的遥控器。nil = 没有交接在进行。
    var pendingHandoff: TogetherPendingHandoff?
    /// 常驻小胶囊开关：关掉后小胶囊不再出现。
    var showMiniBar: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = (try? c.decodeIfPresent(Int.self, forKey: .v)) ?? 1
        revision = (try? c.decodeIfPresent(Int.self, forKey: .revision)) ?? 0
        updatedAt = (try? c.decodeIfPresent(Int.self, forKey: .updatedAt)) ?? 0
        track = try? c.decodeIfPresent(TogetherTrack.self, forKey: .track)
        playback = (try? c.decodeIfPresent(TogetherPlayback.self, forKey: .playback)) ?? TogetherPlayback()
        liked = (try? c.decodeIfPresent([String].self, forKey: .liked)) ?? []
        playlists = (try? c.decodeIfPresent([TogetherPlaylist].self, forKey: .playlists)) ?? []
        notes = (try? c.decodeIfPresent([TogetherNote].self, forKey: .notes)) ?? []
        loopLines = (try? c.decodeIfPresent([String: String].self, forKey: .loopLines)) ?? [:]
        me = (try? c.decodeIfPresent(TogetherMe.self, forKey: .me)) ?? TogetherMe()
        events = (try? c.decodeIfPresent([TogetherEvent].self, forKey: .events)) ?? []
        devices = (try? c.decodeIfPresent(TogetherDevices.self, forKey: .devices)) ?? TogetherDevices()
        images = (try? c.decodeIfPresent([String: String].self, forKey: .images)) ?? [:]
        listen = (try? c.decodeIfPresent(TogetherListen.self, forKey: .listen)) ?? TogetherListen()
        pendingHandoff = try? c.decodeIfPresent(TogetherPendingHandoff.self, forKey: .pendingHandoff)
        showMiniBar = (try? c.decodeIfPresent(Bool.self, forKey: .showMiniBar)) ?? true
        resonanceByPersona = (try? c.decodeIfPresent([String: TogetherResonance].self, forKey: .resonanceByPersona)) ?? [:]
        likedByPersona = (try? c.decodeIfPresent([String: [String]].self, forKey: .likedByPersona)) ?? [:]
        moodByPersona = (try? c.decodeIfPresent([String: TogetherMood].self, forKey: .moodByPersona)) ?? [:]
        loopLinesByPersona = (try? c.decodeIfPresent([String: [String: String]].self, forKey: .loopLinesByPersona)) ?? [:]
    }

    /// 当前这首歌上、已经播过的那几条留言。
    func notes(for trackId: String, upTo position: Double? = nil) -> [TogetherNote] {
        notes.filter { note in
            guard note.trackId == trackId else { return false }
            if let p = position { return note.at <= p }
            return true
        }
    }
}

// MARK: - 一轮收听
//
// 每次听同一首歌是一个新的"这一轮"。一轮里，她和我各只能刻一句。
// 换歌或隔太久就重开一轮。

struct TogetherListen: Codable, Equatable {
    var trackId: String = ""
    var startedAt: Int = 0
    var userSpoke: Bool = false
    var aiSpoke: Bool = false

    init() {}

    init(trackId: String, startedAt: Int, userSpoke: Bool = false, aiSpoke: Bool = false) {
        self.trackId = trackId
        self.startedAt = startedAt
        self.userSpoke = userSpoke
        self.aiSpoke = aiSpoke
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        trackId = (try? c.decodeIfPresent(String.self, forKey: .trackId)) ?? ""
        startedAt = (try? c.decodeIfPresent(Int.self, forKey: .startedAt)) ?? 0
        userSpoke = (try? c.decodeIfPresent(Bool.self, forKey: .userSpoke)) ?? false
        aiSpoke = (try? c.decodeIfPresent(Bool.self, forKey: .aiSpoke)) ?? false
    }

    func spoke(_ actor: TogetherActor) -> Bool {
        actor == .user ? userSpoke : aiSpoke
    }
}

// MARK: - 曲库里的一首歌

struct TogetherLibrary: Codable, Equatable {
    var v: Int = 1
    var tracks: [TogetherTrack] = []

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = (try? c.decodeIfPresent(Int.self, forKey: .v)) ?? 1
        tracks = (try? c.decodeIfPresent([TogetherTrack].self, forKey: .tracks)) ?? []
    }

    func track(id: String) -> TogetherTrack? {
        tracks.first { $0.id == id }
    }
}



/// 小惊喜：双人和角色的心动共振。
/// 轻触双人小挂件时，屏幕扩散心动微光，给对方发一段心跳和低语。
struct TogetherResonance: Codable, Equatable {
    var from: String = ""
    var whisper: String = ""
    var ts: Int = 0
}

extension TogetherState {
    /// 人设维度的默认分区（旧数据/未设人设时归它）。
    static let defaultPersona = "default"

    /// 这个人设喜欢的 id 列表：优先读分人设的表，旧数据只归 default。
    func likedTrackIds(for persona: String) -> [String] {
        if let list = likedByPersona[persona] { return list }
        return persona == TogetherState.defaultPersona ? liked : []
    }

    /// 这个人设看到的共振。
    func resonance(for persona: String) -> TogetherResonance? {
        if let r = resonanceByPersona[persona] { return r }
        return persona == TogetherState.defaultPersona ? resonance : nil
    }

    /// 这个人设的心情/在场状态（在场是设备级的，心情按人设分）。
    func mood(for persona: String) -> TogetherMood? {
        if let m = moodByPersona[persona] { return m }
        return persona == TogetherState.defaultPersona ? me.presence.mood : nil
    }

    /// 这首歌在这个人设下刻的字。
    func loopLine(trackId: String, for persona: String) -> String? {
        if let v = loopLinesByPersona[persona]?[trackId], !v.isEmpty { return v }
        if persona == TogetherState.defaultPersona { return loopLines[trackId] }
        return nil
    }

    /// 这个人设能看到的刻字/便签（别的人设留的不看）。
    func notes(for persona: String) -> [TogetherNote] {
        notes.filter { $0.persona == nil || $0.persona == persona }
    }
}

extension TogetherLyrics {

    /// 解析标准 LRC。带时间轴的行才要，`[ti:]` `[ar:]` 这类元数据行跳过。
    /// 一行里有多条时间戳（`[00:12.00][01:20.00]同一句`）也都展开。
    ///
    /// [歌词 12-20] 补三件：
    ///  · 纯文本 .lrc（一行时间戳都没有）不再当空词——保留行、timed=false，
    ///    界面静态显示（Apple Music 的静态歌词页那种），不谎报"没有歌词"。
    ///  · `[offset: 100]` 容忍空格；逐字 `<00:12.34>` 标签剥掉。
    ///  · 时间戳里的小数点/冒号容错。
    static func parseLRC(_ text: String, trackId: String = "") -> TogetherLyrics {
        var lines: [TogetherLyricLine] = []
        var offset: Double = 0
        var sawTimestamp = false
        var plainLines: [String] = []

        func seconds(from stamp: String) -> Double? {
            // mm:ss.xx 或 mm:ss 或 mm:ss:xx（个别抓词工具用冒号分小数）
            let parts = stamp.split(separator: ":")
            guard parts.count >= 2,
                  let minutes = Double(parts[0].trimmingCharacters(in: .whitespaces)) else { return nil }
            let secRaw = String(parts[1])
            let sep: Character = secRaw.contains(".") ? "." : (secRaw.contains(",") ? "," : ":")
            let secPart = secRaw.split(separator: sep)
            guard let seconds = Double(secPart[0].trimmingCharacters(in: .whitespaces)) else { return nil }
            var frac = 0.0
            if secPart.count > 1, let raw = Double("0." + String(secPart[1])) { frac = raw }
            return minutes * 60 + seconds + frac
        }

        // 剥逐字时间标签 <mm:ss.xx> / <mm:ss>，保留文字。
        func stripWordTags(_ s: String) -> String {
            guard s.contains("<") else { return s }
            var out = ""
            var i = s.startIndex
            while i < s.endIndex {
                if s[i] == "<" {
                    if let close = s[i...].firstIndex(of: ">") {
                        let inner = s[s.index(after: i)..<close]
                        if inner.contains(":") && inner.first?.isNumber == true {
                            i = s.index(after: close)
                            continue
                        }
                    }
                }
                out.append(s[i])
                i = s.index(after: i)
            }
            return out
        }

        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            if line.hasPrefix("[offset:") {
                let inner = line.dropFirst(8)
                let value = (inner.hasSuffix("]") ? String(inner.dropLast()) : String(inner))
                    .trimmingCharacters(in: .whitespaces)
                if let v = Double(value) { offset = -v / 1000.0 }
                continue
            }
            guard line.hasPrefix("[") else {
                // 没有时间戳的纯文本行：先留着，整份都没时间戳时当静态词用。
                plainLines.append(stripWordTags(line))
                continue
            }

            var timestamps: [Double] = []
            var remainder = Substring(line)
            while remainder.hasPrefix("["), let close = remainder.firstIndex(of: "]") {
                let stamp = remainder[remainder.index(after: remainder.startIndex)..<close]
                if stamp.contains(":") && !stamp.contains("ti") && !stamp.contains("ar")
                    && !stamp.contains("al") && !stamp.contains("by") {
                    if let t = seconds(from: String(stamp)) { timestamps.append(t) }
                }
                remainder = remainder[remainder.index(after: close)...]
            }
            let content = stripWordTags(String(remainder)).trimmingCharacters(in: .whitespaces)
            guard !timestamps.isEmpty else {
                // 元数据行 [ti:xxx] 之类，不是词；但若是带文字的其它 [xx] 行，忽略。
                continue
            }
            sawTimestamp = true
            for t in timestamps {
                lines.append(TogetherLyricLine(at: t, text: content))
            }
        }

        if !sawTimestamp {
            // 纯文本：保留行，timed=false（静态显示，不滚）。
            let kept = plainLines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            return TogetherLyrics(trackId: trackId, timed: false,
                                  source: "text", lines: kept.map { TogetherLyricLine(at: 0, text: $0) },
                                  offset: 0)
        }
        lines.sort { $0.at < $1.at }
        return TogetherLyrics(trackId: trackId, timed: !lines.isEmpty,
                              source: "lrc", lines: lines, offset: offset)
    }

    /// 有没有可显示的词（有时间轴或纯文本都算）。
    var hasAnyLines: Bool {
        lines.contains { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// 第一句有字的词（静态显示 / 胶囊卡片占位用）。
    var firstTextLine: String? {
        lines.first { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }?.text
    }

    /// 读一份 .lrc 字节：UTF-8 → GBK（GB18030）→ UTF-16，剥 BOM。
    static func decodeLyricData(_ data: Data) -> String? {
        // UTF-16 BOM
        if data.count >= 2 {
            let b0 = data[data.startIndex], b1 = data[data.index(after: data.startIndex)]
            if (b0 == 0xFF && b1 == 0xFE) || (b0 == 0xFE && b1 == 0xFF) {
                if let s = String(data: data, encoding: .utf16) {
                    return s.replacingOccurrences(of: "\u{FEFF}", with: "")
                }
            }
        }
        // UTF-8（含 BOM）
        if var s = String(data: data, encoding: .utf8) {
            if s.hasPrefix("\u{FEFF}") { s.removeFirst() }
            return s
        }
        // GBK / GB18030
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let s = String(data: data, encoding: gbEncoding) {
            return s.replacingOccurrences(of: "\u{FEFF}", with: "")
        }
        // UTF-16 without BOM（猜：偶数长度且含很多 0 字节）
        if data.count >= 4 {
            let zeros = data.prefix(64).filter { $0 == 0 }.count
            if zeros > 8, let s = String(data: data, encoding: .utf16LittleEndian) {
                return s.replacingOccurrences(of: "\u{FEFF}", with: "")
            }
        }
        return nil
    }

}

