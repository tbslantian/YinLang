import Foundation

enum PlayerLyricPreferences {
    static let wordTimingKey = "player-lyrics-word-timing"
    static let fontSizeKey = "player-lyrics-font-size"
    static let onlineLibraryKey = "player-lyrics-online-library"
    static let defaultSize = 25.0
    static let sizeRange = 16.0...42.0
    static var prefersWordTiming: Bool { UserDefaults.standard.object(forKey: wordTimingKey) as? Bool ?? true }
    static var usesOnlineLibraryLyrics: Bool { UserDefaults.standard.bool(forKey: onlineLibraryKey) }

    static func clampedSize(_ size: Double) -> Double {
        guard size.isFinite else { return defaultSize }
        return min(sizeRange.upperBound, max(sizeRange.lowerBound, size))
    }
}

struct PlaybackLyrics: Codable, Sendable {
    let text: String
    let lines: [LyricLine]
    var hasWordTiming: Bool { lines.contains { !$0.words.isEmpty } }
    var hasContent: Bool {
        if !lines.isEmpty { return lines.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var localLRC: String {
        guard hasWordTiming else { return text }
        return lines.map { line in
            guard let milliseconds = Int(exactly: (line.time * 1000).rounded()), milliseconds >= 0 else { return line.text }
            let stamp = String(format: "[%02d:%02d.%03d]", milliseconds / 60_000, milliseconds / 1000 % 60, milliseconds % 1000)
            let source = line.text as NSString
            var content = stamp
            var cursor = 0
            for word in line.words {
                guard word.range.location >= cursor, NSMaxRange(word.range) <= source.length,
                      let start = Int(exactly: (max(0, word.offset) * 1000).rounded()),
                      let duration = Int(exactly: (max(0, (word.endOffset ?? word.offset) - word.offset) * 1000).rounded()) else { continue }
                content += source.substring(with: NSRange(location: cursor, length: word.range.location - cursor))
                content += "<\(start),\(duration)>" + source.substring(with: word.range)
                cursor = NSMaxRange(word.range)
            }
            return content + source.substring(from: cursor)
        }.joined(separator: "\n")
    }

    init(text: String, wordTimed: String = "") {
        self.text = text
        let ordinary = LyricLine.parse(text)
        let timed = LyricLine.parse(wordTimed).filter { !$0.words.isEmpty }
        guard !timed.isEmpty else { lines = ordinary; return }

        // Plain and enhanced lyrics can timestamp the same line differently.
        // Keep the enhanced timestamp and only fill lines it doesn't cover.
        let byText = Dictionary(grouping: ordinary.indices) { Self.matchingText(ordinary[$0].text) }
        var replaced = Set<Int>()
        for line in timed {
            let key = Self.matchingText(line.text)
            guard !key.isEmpty, let candidates = byText[key] else { continue }
            let nearby = candidates.filter { !replaced.contains($0) && abs(ordinary[$0].time - line.time) <= 0.75 }
            if let match = nearby.min(by: { abs(ordinary[$0].time - line.time) < abs(ordinary[$1].time - line.time) }) {
                replaced.insert(match)
            }
        }
        lines = (timed + ordinary.indices.filter { !replaced.contains($0) }.map { ordinary[$0] })
            .sorted { $0.time < $1.time }
    }

    private static func matchingText(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .joined()
    }

    init?(navidrome tracks: [JSONObject]) {
        let primary = tracks.filter { track in
            let kind = track.string("kind")
            return (kind.isEmpty || kind == "main") && !track.rows("line").isEmpty
        }
        guard let track = primary.first(where: { $0["synced"] as? Bool == true }) ?? primary.first else { return nil }
        let rows = track.rows("line")
        guard track["synced"] as? Bool == true else {
            self.init(text: rows.map { $0.string("value") }.joined(separator: "\n"))
            return
        }
        let offset = Self.milliseconds(track["offset"]) ?? 0
        let lead = track.rows("agents").first { $0.string("role") == "main" }?.string("id")
        var cueLines: [Int: JSONObject] = [:]
        for cueLine in track.rows("cueLine") {
            guard let index = cueLine["index"] as? Int, rows.indices.contains(index), cueLines[index] == nil,
                  lead == nil || cueLine.string("agentId") == lead else { continue }
            cueLines[index] = cueLine
        }
        var timed: [LyricLine] = []
        var transcript: [String] = []
        for (index, row) in rows.enumerated() {
            let value = row.string("value")
            guard let milliseconds = Self.milliseconds(row["start"]) else { transcript.append(value); continue }
            let time = max(0, (milliseconds + offset) / 1000)
            let ms = Int((time * 1000).rounded())
            let stamp = String(format: "[%02d:%02d.%03d]", ms / 60_000, ms / 1000 % 60, ms % 1000)
            transcript.append(stamp + value)
            if let cueLine = cueLines[index], let enhanced = Self.decode(cueLine, fallbackTime: milliseconds, offset: offset) {
                timed.append(enhanced)
            } else {
                timed.append(LyricLine.parse(stamp + value).first ?? LyricLine(time: time, text: value))
            }
        }
        self.init(text: transcript.joined(separator: "\n"), lines: timed.sorted { $0.time < $1.time })
    }

    private init(text: String, lines: [LyricLine]) {
        self.text = text; self.lines = lines
    }

    private static func decode(_ line: JSONObject, fallbackTime: Double, offset: Double) -> LyricLine? {
        let text = line.string("value")
        guard !text.isEmpty else { return nil }
        let time = max(0, ((milliseconds(line["start"]) ?? fallbackTime) + offset) / 1000)
        // The protocol uses inclusive UTF-8 byte offsets. UILabel ranges use
        // UTF-16, so convert only valid boundaries in the original text.
        let utf8 = text.utf8
        let words = line.rows("cue").compactMap { cue -> LyricLine.Word? in
            guard let start = milliseconds(cue["start"]),
                  let first = cue["byteStart"] as? Int, let last = cue["byteEnd"] as? Int,
                  first >= 0, last >= first, last < utf8.count,
                  let lower = String.Index(utf8.index(utf8.startIndex, offsetBy: first), within: text),
                  let upper = String.Index(utf8.index(utf8.startIndex, offsetBy: last + 1), within: text) else { return nil }
            let end = milliseconds(cue["end"]).flatMap { $0 > start ? ($0 + offset) / 1000 - time : nil }
            return LyricLine.Word(offset: (start + offset) / 1000 - time, range: NSRange(lower..<upper, in: text), endOffset: end)
        }.sorted { $0.offset < $1.offset }
        return words.isEmpty ? nil : LyricLine(time: time, text: text, words: words)
    }

    private static func milliseconds(_ value: Any?) -> Double? {
        guard let value = value as? Double, value.isFinite, abs(value) <= Double(Int32.max) else { return nil }
        return value
    }
}

struct LyricLine: Identifiable, Equatable, Codable, Sendable {
    struct Word: Equatable, Codable, Sendable {
        let offset: Double
        let range: NSRange
        var endOffset: Double? = nil
    }

    var time: Double
    var text: String
    var words: [Word] = []
    var id: String { "\(time):\(text)" }

    private static let lineTag = try! NSRegularExpression(pattern: #"\[(\d+):(\d+(?:[.:]\d+)?)\]"#)
    private static let wordTag = try! NSRegularExpression(pattern: #"<(?:(\d+),(\d+)(?:,\d+)?|(\d+):(\d+(?:[.:]\d+)?))>"#)
    private static let offsetTag = try! NSRegularExpression(pattern: #"(?im)^\s*\[offset:\s*([+-]?\d+)\s*\]"#)

    static func parse(_ text: String) -> [Self] {
        let document = text as NSString
        let tag = offsetTag.firstMatch(in: text, range: NSRange(location: 0, length: document.length))
        let advance = tag.flatMap { Double(document.substring(with: $0.range(at: 1))) }.flatMap { $0.isFinite ? $0 / 1000 : nil } ?? 0
        var lines: [Self] = []
        for source in text.components(separatedBy: .newlines) {
            let line = source.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{feff}")))
            let utf16 = line as NSString
            let matches = lineTag.matches(in: line, range: NSRange(location: 0, length: utf16.length))
            var cursor = 0
            var times: [Double] = []
            for match in matches where match.range.location == cursor {
                if let time = seconds(utf16, match.range(at: 1), match.range(at: 2)) { times.append(time) }
                cursor = NSMaxRange(match.range)
            }
            guard !times.isEmpty else { continue }
            let value = utf16.substring(from: cursor).trimmingCharacters(in: .whitespaces)
            for timestamp in times {
                let adjusted = timestamp - advance
                let start = max(0, adjusted)
                let parsed = parseWords(value, lineTime: timestamp, adjustment: adjusted - start)
                lines.append(Self(time: start, text: parsed.text, words: parsed.words))
            }
        }
        return lines.enumerated().sorted { lhs, rhs in
            lhs.element.time == rhs.element.time ? lhs.offset < rhs.offset : lhs.element.time < rhs.element.time
        }.map(\.element)
    }

    private static func parseWords(_ value: String, lineTime: Double, adjustment: Double) -> (text: String, words: [Word]) {
        let source = value as NSString
        let matches = wordTag.matches(in: value, range: NSRange(location: 0, length: source.length))
        guard let first = matches.first else { return (value, []) }
        var text = source.substring(to: first.range.location)
        var length = text.utf16.count
        var words: [Word] = []
        for (index, match) in matches.enumerated() {
            let start = NSMaxRange(match.range)
            let end = index + 1 < matches.count ? matches[index + 1].range.location : source.length
            let size = end - start
            guard size > 0 else { continue }
            let fragment = source.substring(with: NSRange(location: start, length: size))
            let offset: Double?
            let lengthInSeconds: Double?
            if match.range(at: 1).location != NSNotFound {
                offset = Double(source.substring(with: match.range(at: 1))).map { $0 / 1000 }
                lengthInSeconds = Double(source.substring(with: match.range(at: 2))).flatMap { $0.isFinite && $0 > 0 ? $0 / 1000 : nil }
            } else {
                offset = seconds(source, match.range(at: 3), match.range(at: 4)).map { $0 - lineTime }
                lengthInSeconds = nil
            }
            if let offset, offset.isFinite, !fragment.trimmingCharacters(in: .whitespaces).isEmpty {
                let start = offset + adjustment
                words.append(Word(offset: start, range: NSRange(location: length, length: size),
                                  endOffset: lengthInSeconds.map { start + $0 }))
            }
            text += fragment
            length += size
        }
        return (text, words.sorted { $0.offset < $1.offset })
    }

    private static func seconds(_ source: NSString, _ minutes: NSRange, _ seconds: NSRange) -> Double? {
        guard let minute = Double(source.substring(with: minutes)),
              let second = Double(source.substring(with: seconds).replacingOccurrences(of: ":", with: ".")),
              minute.isFinite, second.isFinite, minute <= 60_000, second < 60 else { return nil }
        return minute * 60 + second
    }
}
