import Foundation

enum SearchSuggestions {
    static let enabledKey = "online-search-suggestions"
    static let sources = ["kw", "kg", "tx", "wy", "mg"]

    static func key(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "zh-Hans"))
            .split { $0.isWhitespace || "-–—".contains($0) }
            .joined(separator: " ")
    }

    static func matches(_ candidate: String, query: String) -> Bool {
        let term = key(query)
        if key(candidate).contains(term) || term.isEmpty { return true }
        guard term.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 32 }),
              let romanized = candidate.applyingTransform(.mandarinToLatin, reverse: false) else { return false }
        let parts = key(romanized).split(separator: " ")
        let typed = term.replacingOccurrences(of: " ", with: "")
        return parts.joined().contains(typed) || String(parts.compactMap(\.first)).hasPrefix(typed)
    }

    private struct Candidate {
        let text: String
        var votes: Int
        let match: Int
        var rank: Int
        let source: Int
    }

    static func merge(_ groups: [String: [String]], query: String, sources: [String]) -> [String] {
        let term = key(query)
        var candidates: [String: Candidate] = [:]
        for (order, source) in sources.enumerated() {
            var seen = Set<String>()
            for (rank, text) in (groups[source] ?? []).enumerated() {
                let normalized = key(text)
                guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
                if var existing = candidates[normalized] {
                    existing.votes += 1
                    existing.rank = min(existing.rank, rank)
                    candidates[normalized] = existing
                } else {
                    let match = normalized == term ? 2 : normalized.hasPrefix(term) ? 1 : 0
                    candidates[normalized] = Candidate(text: text, votes: 1, match: match, rank: rank, source: order)
                }
            }
        }
        return candidates.values.sorted { first, second in
            if first.votes != second.votes { return first.votes > second.votes }
            if first.match != second.match { return first.match > second.match }
            if first.rank != second.rank { return first.rank < second.rank }
            return first.source < second.source
        }.prefix(10).map(\.text)
    }
}
