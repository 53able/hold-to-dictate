import Foundation

/// Speech-to-text. The engine is an adapter; cloud variants may follow.
public protocol Transcriber: Sendable {
    /// Load models etc. Safe to call repeatedly.
    func prepare() async throws
    func transcribe(_ clip: AudioClip, language: String?) async throws -> String
}

/// Optional recording-time input for a whole-clip transcriber. Snapshots are cumulative.
/// The final clip still goes through transcribe, including dictionary and cleanup.
@MainActor public protocol LiveAudioInput: AnyObject {
    func beginRecording()
    func updateRecording(_ samples: [Float])
    func cancelRecording()
}

/// Text cleanup (filler removal, punctuation). Must never throw away the input:
/// callers fall back to the raw text on error/timeout.
public protocol Cleaner: Sendable {
    func clean(_ text: String) async throws -> String
    /// Called just before the transcription whose result will be cleaned, so a model-backed
    /// cleaner can warm up while the speech is being recognized. Must return quickly.
    func prepare()
}

extension Cleaner {
    public func prepare() {}
}

/// Inserts text into the frontmost app.
public enum InsertOutcome: Sendable, Equatable {
    case pasted
    /// Paste was not possible (e.g. Secure Input). Text was left on the clipboard.
    case leftOnClipboard(reason: String)
}

public protocol TextInserter: Sendable {
    func insert(_ text: String) async -> InsertOutcome
}

/// Audio capture as seen by the pipeline.
public protocol AudioRecording: AnyObject {
    func start() throws
    func stop() -> AudioClip
    /// Samples captured so far in the current recording. Each call returns a prefix of the clip
    /// that `stop()` will return.
    func snapshot() -> [Float]
}

/// Destination for per-dictation metrics.
public protocol MetricsSink: Sendable {
    func record(_ m: DictationMetric)
}
