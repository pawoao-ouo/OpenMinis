//
//  TogetherStateHub.swift
//  MinisApp
//
//  一起听 · 唯一的观察点。
//
//  以前六个视图各开一个 2 秒轮询、播放器再开一个 1.5 秒跟随轮询，
//  每个轮询都在主线程做文件 I/O + 整份 JSON 解码，播着歌还每 3 秒
//  被进度回写叫醒一次——页面卡顿的根子就在这里。
//
//  现在只有一个地方读文件：这里。一个 2 秒定时器只做"变了没有"的
//  轻量判断（revision + 文件 mtime），变了才重读；任何一次有意义的
//  写盘还会立刻发通知，Hub 当场重读，不等轮询。进度回写不发通知、
//  不动 revision，所以播歌本身不再叫醒任何视图。
//
//  视图只观察 Hub：@ObservedObject + hub.state / hub.library。
//  播放器的跟随也挂在 hub.$state 上：状态变了才处理事件，不再按秒空转。
//

import Foundation
import Combine
import SwiftUI

extension Notification.Name {
    /// 一次有意义的 state.json 写盘（进度回写除外）。Hub 收到就当场重读。
    static let togetherStateDidChange = Notification.Name("together.state.didChange")
}

@MainActor
final class TogetherStateHub: ObservableObject {

    static let shared = TogetherStateHub()

    @Published private(set) var state: TogetherState
    @Published private(set) var library: TogetherLibrary
    /// [审计二轮] 词文件原地改时 library 值不变，onChange(of: library)
    /// 按相等判定不会触发。指纹变了就 +1，视图改盯这个计数重读歌词。
    @Published private(set) var lyricsRevision: Int = 0

    private var timer: AnyCancellable?
    private var stateObserver: NSObjectProtocol?
    private var lastStateRevision: Int
    private var lastLibraryMtime: Date?
    private var lastMusicDirMtime: Date?
    /// [一起听 1127 打回 1] 歌词目录和 music 子目录也要看：词后到落在
    /// lyrics/<id>.lrc、或歌放进 music 的子目录，只看 index 和 music 根
    /// 的 mtime 永远发现不了，自愈扫描不跑，四处 onChange 就是空挂。
    private var lastLyricsDirMtime: Date?
    /// [1131 打回 10] 词文件原地改内容不改目录 mtime：另外记一份
    /// 「文件名 + mtime + 大小」的指纹，改一个字也能发现。
    private var lastLyricsStamp: String?
    private var lastMusicTreeStamp: String?

    private init() {
        let store = TogetherStore.shared
        let initial = store.load()
        self.state = initial
        self.lastStateRevision = initial.revision
        self.library = store.library()
        self.lastLibraryMtime = Self.mtime(of: store.libraryURL)
        self.lastMusicDirMtime = Self.mtime(of: store.musicDirectory)

        // 状态变了就重读。通知是主队列投递的，读盘在主线程——
        // 和以前每个视图轮询时做的事一样，只是从六次变成一次。
        stateObserver = NotificationCenter.default.addObserver(
            forName: .togetherStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            self?.refreshNow()
        }

        timer = Timer.publish(every: 2, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.tick() }
    }

    deinit {
        timer?.cancel()
        if let observer = stateObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// 立刻重读一次（写完动作后调用方自己叫一声也行，通知本来就会叫）。
    func refreshNow() {
        let fresh = TogetherStore.shared.load()
        if fresh != state {
            state = fresh
        }
        lastStateRevision = fresh.revision
        refreshLibraryIfNeeded()
    }

    /// 曲库文件变了才重读（导入/删歌后调用，或轮询发现 mtime 变了）。
    func refreshLibraryNow() {
        lastLibraryMtime = nil
        lastMusicDirMtime = nil
        lastLyricsDirMtime = nil
        lastLyricsStamp = nil
        lastMusicTreeStamp = nil
        refreshLibraryIfNeeded()
    }

    // MARK: - 内部

    private func tick() {
        // 轻量判断先行：只读文件头找 revision 数字（找不到才全量解析），
        // 没变就不解码整份文件。revision 只在有意义的写盘时 +1，进度回写不算。
        if let rev = TogetherStore.shared.peekRevision(), rev == lastStateRevision {
            refreshLibraryIfNeeded()
            return
        }
        refreshNow()
    }

    private func refreshLibraryIfNeeded() {
        let store = TogetherStore.shared
        let libMtime = Self.mtime(of: store.libraryURL)
        let dirMtime = Self.mtime(of: store.musicDirectory)
        let lyricsMtime = Self.mtime(of: store.lyricsDirectory)
        let lyricsStamp = Self.lyricsStamp(of: store.lyricsDirectory)
        let treeStamp = Self.treeStamp(of: store.musicDirectory)
        let lastLyricsStampBeforeRefresh = lastLyricsStamp
        let lastTreeStampBeforeRefresh = lastMusicTreeStamp
        guard libMtime != lastLibraryMtime
            || dirMtime != lastMusicDirMtime
            || lyricsMtime != lastLyricsDirMtime
            || lyricsStamp != lastLyricsStamp
            || treeStamp != lastMusicTreeStamp else { return }
        lastLibraryMtime = libMtime
        lastMusicDirMtime = dirMtime
        lastLyricsDirMtime = lyricsMtime
        lastLyricsStamp = lyricsStamp
        lastMusicTreeStamp = treeStamp
        // library() 内部会 reconcile：歌词目录/子目录的变化在这里被消纳，
        // 老歌 lyrics 空着的会在同一趟里补登记。
        let lib = store.library()
        // [1137+审计二轮] 词文件原地改内容时 library 内容不变，等值赋值
        // 不触发 onChange：lyrics/ 词指纹或 music 旁挂 .lrc 指纹变了，
        // 就 bump lyricsRevision，视图盯它重读歌词。
        if lib != library {
            library = lib
        }
        if lyricsStamp != lastLyricsStampBeforeRefresh
            || treeStamp != lastTreeStampBeforeRefresh {
            lyricsRevision += 1
        }
    }

    /// lyrics 目录里每份词文件的「名字+mtime+大小」：原地改内容靠它发现。
    private static func lyricsStamp(of dir: URL) -> String {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return "-" }
        var parts: [String] = []
        for name in names.sorted() {
            let path = dir.appendingPathComponent(name).path
            let attrs = try? fm.attributesOfItem(atPath: path)
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
            parts.append("\(name):\(mtime):\(size)")
        }
        return "\(parts.count)|\(parts.joined(separator: ","))"
    }

    /// music 目录（含子目录）的轻量指纹：只数目录项数和目录 mtime，
    /// 不读文件内容。子目录里加歌会改子目录 mtime，这里能看见。
    private static func treeStamp(of root: URL) -> String {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: root,
                                    includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                                    options: [.skipsHiddenFiles]) else { return "-" }
        var parts: [String] = []
        for case let url as URL in en {
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            if vals?.isDirectory == true {
                parts.append("\(url.lastPathComponent):\(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0)")
            } else if url.pathExtension.lowercased() == "lrc" {
                // [1137] 旁挂词原地改内容也要发现：带上 mtime+大小。
                let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber
                parts.append("\(url.lastPathComponent):\(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0):\(size?.intValue ?? 0)")
            }
        }
        return "\(parts.count)|\(parts.sorted().joined(separator: ","))"
    }

    private static func mtime(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}
