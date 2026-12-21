import Foundation

/// Applies the dictionary to the transcript right after recognition.
///
/// `apply` is called on every transcript and keeps the dictionary instance it captures alive,
/// so reloads of the dictionary file (e.g. after a hand edit) are reflected without rebuilding
/// this decorator.
public struct DictionaryTranscriber: Transcriber {
    private let base: Transcriber
    private let apply: @Sendable (String) -> String
    public init(base: Transcriber, apply: @escaping @Sendable (String) -> String) { self.base = base; self.apply = apply }
    public func prepare() async throws { try await base.prepare() }
    public func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        apply(try await base.transcribe(clip, language: language))
    }
}

/// Applies the dictionary again after cleanup, because a model may reword a learned term.
///
/// `apply` keeps the dictionary instance it captures alive, so reloads of the dictionary file
/// are reflected without rebuilding this decorator.
public struct DictionaryCleaner: Cleaner {
    private let base: Cleaner
    private let apply: @Sendable (String) -> String
    public init(base: Cleaner, apply: @escaping @Sendable (String) -> String) { self.base = base; self.apply = apply }
    public func clean(_ text: String) async throws -> String {
        apply(try await base.clean(text))
    }
    public func prepare() { base.prepare() }
}
