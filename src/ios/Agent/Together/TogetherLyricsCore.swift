//
//  TogetherLyricsCore.swift
//  MinisApp
//
//  [一起听全修 12-20] 歌词模型与解析（纯 Foundation，不碰 UIKit/SwiftUI）。
//  单独一个文件是为了能在 CI 里用 swiftc 真编译真跑断言
//  （TogetherState.swift 依赖 TogetherActor，TogetherStore 依赖 UIKit）。
//

import Foundation
import CoreFoundation

// MARK: - 歌词

/// 一句歌词。at 是这首歌里的第几秒。
struct TogetherLyricLine: Codable, Equatable {
    var at: Double = 0
    var text: String = ""

    init() {}

    init(at: Double, text: String) {
        self.at = at
        self.text = text
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = (try? c.decodeIfPresent(Double.self, forKey: .at)) ?? 0
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
    }
}

/// 一份带时间轴的歌词。
///
/// 没有时间轴（抓来的是纯文本）时 `timed` 为 false——这时只显示，不滚。
/// 按字数估时间会错得离谱，比不滚更难看，所以不做。
struct TogetherLyrics: Codable, Equatable {
    var trackId: String = ""
    var timed: Bool = false
    var source: String = ""
    var offset: Double = 0
    var lines: [TogetherLyricLine] = []

    init() {}

    init(trackId: String, timed: Bool, source: String, lines: [TogetherLyricLine], offset: Double = 0) {
        self.trackId = trackId
        self.timed = timed
        self.source = source
        self.lines = lines
        self.offset = offset
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        trackId = (try? c.decodeIfPresent(String.self, forKey: .trackId)) ?? ""
        timed = (try? c.decodeIfPresent(Bool.self, forKey: .timed)) ?? false
        source = (try? c.decodeIfPresent(String.self, forKey: .source)) ?? ""
        offset = (try? c.decodeIfPresent(Double.self, forKey: .offset)) ?? 0
        lines = (try? c.decodeIfPresent([TogetherLyricLine].self, forKey: .lines)) ?? []
    }

    /// 播到第 `position` 秒时该显示的那一句。
    /// 校准偏移算进去；还没到第一句就返回 nil（显示歌名，不显示假词）。
    func line(at position: Double) -> TogetherLyricLine? {
        guard timed, !lines.isEmpty else { return nil }
        let t = position - offset
        var hit: TogetherLyricLine?
        for line in lines {
            if line.at <= t { hit = line } else { break }
        }
        return hit
    }

    func nextLine(after index: Int) -> TogetherLyricLine? {
        guard index >= 0, index + 1 < lines.count else { return nil }
        return lines[index + 1]
    }

    func index(at position: Double) -> Int {
        guard timed, !lines.isEmpty else { return -1 }
        let t = position - offset
        var idx = -1
        for (i, line) in lines.enumerated() {
            if line.at <= t { idx = i } else { break }
        }
        return idx
    }
}

// MARK: - LRC 解析


extension TogetherLyrics {
    /// [一起听全修 12-20] 有没有任何可显示的歌词行（时间轴的也算）。
    var displayableLines: [TogetherLyricLine] {
        lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// 胶囊/浮卡显示的那一行：有时间轴→当前句（空就返回 nil，让调用方退回歌名）；
    /// 没有时间轴→第一句。没歌词返回 nil。
    func displayLine(at position: Double) -> String? {
        let visible = displayableLines
        guard !visible.isEmpty else { return nil }
        if timed {
            let t = position - offset
            var hit: TogetherLyricLine?
            for line in lines {
                if line.at <= t { hit = line } else { break }
            }
            let text = hit?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : text
        }
        return visible.first?.text
    }

    /// 下一句（卡片副行）。没时间轴或没当前句就返回 nil。
    func nextLine(at position: Double) -> String? {
        guard timed else { return nil }
        let t = position - offset
        for line in lines where line.at > t + 0.2 {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return nil
    }
}
