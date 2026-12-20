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

