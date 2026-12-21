import Foundation

/// One learned correction: `wrong` (as recognized) → `right` (as the user wants it).
public struct DictionaryEntry: Codable, Equatable, Sendable {
    public var wrong: String
    public var right: String
    public init(wrong: String, right: String) { self.wrong = wrong; self.right = right }
}

/// Personal correction dictionary. Applied to every transcript, so a mistake the user corrected
/// once is fixed from then on. Stored locally as JSON; it never contains dictation history, only
/// the short wrong→right fragments the user confirmed.
public final class UserDictionary: @unchecked Sendable {
    public static let maxWrongLength = 30
    public static let minWrongLength = 2
    /// Short fragments are widened with neighbouring characters up to this length, so that
    /// correcting a single particle (e.g. は→が) does not rewrite every は afterwards.
    static let contextTarget = 4
    public static let maxRightLength = 60
    /// A correction that rewrites more than this share of the text is a rewrite, not a fix.
    static let maxChangedShare = 0.6
    static let maxPairsPerCorrection = 5

    public let fileURL: URL
    private let lock = NSLock()
    private var storedEntries: [DictionaryEntry] = []
    /// True while the file exists but cannot be decoded (e.g. a hand edit broke the JSON).
    /// Nothing is saved in that state, so the user's file is never overwritten.
    public private(set) var isFileUnreadable = false

    public static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/VoiceInput/dictionary.json")
    }

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL
        loadFromDisk()
    }

    private func loadFromDisk() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { isFileUnreadable = false; return }
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([DictionaryEntry].self, from: data) {
            lock.lock(); storedEntries = decoded; isFileUnreadable = false; lock.unlock()
        } else {
            lock.lock(); isFileUnreadable = true; lock.unlock()
        }
    }

    public var entries: [DictionaryEntry] {
        lock.lock(); defer { lock.unlock() }
        return storedEntries
    }

    /// Re-reads the file (the user may have edited it by hand).
    public func reload() { loadFromDisk() }

    /// Adds or updates entries and saves. Returns how many entries were new or changed.
    @discardableResult
    public func add(_ newEntries: [DictionaryEntry]) -> Int {
        lock.lock()
        if isFileUnreadable { lock.unlock(); return 0 }
        var changed = 0
        for entry in newEntries where Self.isUsable(entry) {
            if let index = storedEntries.firstIndex(where: { $0.wrong == entry.wrong }) {
                if storedEntries[index].right != entry.right { storedEntries[index].right = entry.right; changed += 1 }
            } else {
                storedEntries.append(entry); changed += 1
            }
        }
        let snapshot = storedEntries
        lock.unlock()
        if changed > 0 { save(snapshot) }
        return changed
    }

    /// Creates the (possibly empty) file so the user can open and edit it.
    public func ensureFileExists() {
        guard !FileManager.default.fileExists(atPath: fileURL.path), !isFileUnreadable else { return }
        save(entries)
    }

    private func save(_ entries: [DictionaryEntry]) {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(entries) { try? data.write(to: fileURL, options: .atomic) }
    }

    static func isUsable(_ e: DictionaryEntry) -> Bool {
        e.wrong != e.right && e.wrong.count >= minWrongLength && e.wrong.count <= maxWrongLength
            && !e.right.isEmpty && e.right.count <= maxRightLength
    }

    // MARK: - Apply

    /// Replaces every learned `wrong` with its `right`. One left-to-right pass, longest match
    /// first, and replaced text is never re-scanned (no cascading).
    public func apply(_ text: String) -> String {
        let table = entries.filter(Self.isUsable).sorted { $0.wrong.count > $1.wrong.count }
        guard !table.isEmpty, !text.isEmpty else { return text }
        let chars = Array(text)
        let patterns = table.map { (Array($0.wrong), $0.right) }
        var out = ""
        var i = 0
        outer: while i < chars.count {
            for (pattern, right) in patterns where i + pattern.count <= chars.count {
                if chars[i..<(i + pattern.count)].elementsEqual(pattern) {
                    out += right
                    i += pattern.count
                    continue outer
                }
            }
            out.append(chars[i])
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

/// Applies the dictionary to the transcript right after recognition.
public struct DictionaryTranscriber: Transcriber {
    private let base: Transcriber
    private let dictionary: UserDictionary
    public init(base: Transcriber, dictionary: UserDictionary) { self.base = base; self.dictionary = dictionary }
    public func prepare() async throws { try await base.prepare() }
    public func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        dictionary.apply(try await base.transcribe(clip, language: language))
    }
}

/// Applies the dictionary again after cleanup, because a model may reword a learned term.
public struct DictionaryCleaner: Cleaner {
    private let base: Cleaner
    private let dictionary: UserDictionary
    public init(base: Cleaner, dictionary: UserDictionary) { self.base = base; self.dictionary = dictionary }
    public func clean(_ text: String) async throws -> String {
        dictionary.apply(try await base.clean(text))
    }
    public func prepare() { base.prepare() }
}
