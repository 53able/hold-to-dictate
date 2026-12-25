import Foundation

/// Pure rules of the personal correction dictionary: which entries are usable, how they are
/// applied to a transcript, and how wrong→right pairs are learned from a user's correction.
public enum CorrectionRules {
    public static let maxWrongLength = 30
    public static let minWrongLength = 2
    /// Short fragments are widened with neighbouring characters up to this length, so that
    /// correcting a single particle (e.g. は→が) does not rewrite every は afterwards.
    static let contextTarget = 4
    public static let maxRightLength = 60
    /// A correction that rewrites more than this share of the text is a rewrite, not a fix.
    static let maxChangedShare = 0.6
    static let maxPairsPerCorrection = 5

    public static func isUsable(_ e: DictionaryEntry) -> Bool {
        e.wrong != e.right && e.wrong.count >= minWrongLength && e.wrong.count <= maxWrongLength
            && !e.right.isEmpty && e.right.count <= maxRightLength
    }

    // MARK: - Apply

    /// Replaces every learned `wrong` with its `right`. One left-to-right pass, longest match
    /// first, and replaced text is never re-scanned (no cascading).
    public static func apply(_ text: String, entries: [DictionaryEntry]) -> String {
        apply(parts: [text], entries: entries)[0]
    }

    /// Applies the entries to parts that will be joined without a line break, so a `wrong`
    /// that continues into the next part still matches. The replacement goes to the part
    /// where the match starts and the count of parts is kept.
    public static func apply(parts: [String], entries: [DictionaryEntry]) -> [String] {
        let table = entries.filter(isUsable).sorted { $0.wrong.count > $1.wrong.count }
        guard !table.isEmpty else { return parts }
        // Per part, so that characters of two parts never merge into one.
        var chars: [Character] = []
        var owner: [Int] = []
        // The space that joining puts between two ASCII words. It is matched but never written:
        // the caller decides the spacing again from the replaced text.
        var joint: [Bool] = []
        for (index, part) in parts.enumerated() {
            if let last = chars.last, let first = part.first, !last.isWhitespace, !first.isWhitespace,
               !TranscriptJoiner.separator(after: String(last), before: String(first)).isEmpty {
                chars.append(" ")
                owner.append(index)
                joint.append(true)
            }
            chars += part
            owner += [Int](repeating: index, count: part.count)
            joint += [Bool](repeating: false, count: part.count)
        }
        let patterns = table.map { (Array($0.wrong), $0.right) }
        var out = [String](repeating: "", count: parts.count)
        var i = 0
        outer: while i < chars.count {
            for (pattern, right) in patterns where i + pattern.count <= chars.count {
                if chars[i..<(i + pattern.count)].elementsEqual(pattern) {
                    out[owner[i]] += right
                    i += pattern.count
                    continue outer
                }
            }
            if !joint[i] { out[owner[i]].append(chars[i]) }
            i += 1
        }
        return out
    }

    // MARK: - Learn from a correction

    /// Derives wrong→right pairs from what was inserted and what the user changed it to.
    /// Only substitutions are learned (pure insertions/deletions are ignored). Very long
    /// inputs return nothing.
    public static func extractPairs(original: String, corrected: String) -> [DictionaryEntry] {
        let a = Array(original), b = Array(corrected)
        guard a != b, !a.isEmpty, !b.isEmpty, a.count <= 600, b.count <= 600 else { return [] }

        // Longest common subsequence, then the aligned matches.
        var dp = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                dp[i][j] = a[i] == b[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        var matches: [(Int, Int)] = []
        var i = 0, j = 0
        while i < a.count, j < b.count {
            if a[i] == b[j] { matches.append((i, j)); i += 1; j += 1 }
            else if dp[i + 1][j] >= dp[i][j + 1] { i += 1 } else { j += 1 }
        }

        // Hunks = the gaps between consecutive matches.
        struct Hunk { var aRange: Range<Int>; var bRange: Range<Int> }
        var hunks: [Hunk] = []
        var prev = (-1, -1)
        for m in matches + [(a.count, b.count)] {
            let ar = (prev.0 + 1)..<m.0, br = (prev.1 + 1)..<m.1
            if !ar.isEmpty || !br.isEmpty { hunks.append(Hunk(aRange: ar, bRange: br)) }
            prev = m
        }

        // A near-total rewrite produces many accidental one-letter matches: learn nothing.
        let changed = hunks.reduce(0) { $0 + max($1.aRange.count, $1.bRange.count) }
        guard Double(changed) <= maxChangedShare * Double(max(a.count, b.count)) else { return [] }

        var result: [DictionaryEntry] = []
        for (index, hunk) in hunks.enumerated() where !hunk.aRange.isEmpty && !hunk.bRange.isEmpty {
            var lo = hunk.aRange.lowerBound, hi = hunk.aRange.upperBound
            var jlo = hunk.bRange.lowerBound, jhi = hunk.bRange.upperBound
            let limitLeft = index > 0 ? hunks[index - 1].aRange.upperBound : 0
            let limitRight = index + 1 < hunks.count ? hunks[index + 1].aRange.lowerBound : a.count
            var expandLeft = true
            while hi - lo < contextTarget {
                if expandLeft, lo > limitLeft { lo -= 1; jlo -= 1 }
                else if hi < limitRight { hi += 1; jhi += 1 }
                else if lo > limitLeft { lo -= 1; jlo -= 1 }
                else { break }
                expandLeft.toggle()
            }
            let entry = DictionaryEntry(wrong: String(a[lo..<hi]), right: String(b[jlo..<jhi]))
            if isUsable(entry), !result.contains(entry) { result.append(entry) }
        }
        return Array(result.prefix(maxPairsPerCorrection))
    }
}
