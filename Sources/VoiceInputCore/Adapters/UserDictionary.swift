import Foundation
import DictationCore

/// Personal correction dictionary. Applied to every transcript, so a mistake the user corrected
/// once is fixed from then on. Stored locally as JSON; it never contains dictation history, only
/// the short wrong→right fragments the user confirmed.
public final class UserDictionary: @unchecked Sendable {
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
        for entry in newEntries where CorrectionRules.isUsable(entry) {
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

    /// Replaces every learned `wrong` with its `right` (see `CorrectionRules.apply`).
    public func apply(_ text: String) -> String {
        CorrectionRules.apply(text, entries: entries)
    }

    /// Applies the entries across parts that share a line (see `CorrectionRules.apply(parts:entries:)`).
    public func apply(parts: [String]) -> [String] {
        CorrectionRules.apply(parts: parts, entries: entries)
    }
}
