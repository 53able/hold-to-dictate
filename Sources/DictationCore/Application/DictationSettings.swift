import Foundation

/// The user-changeable settings of `DictationPipeline`, applied together with
/// `DictationPipeline.apply(_:)` (see `DictationPipeline.settings` for when each is read).
public struct DictationSettings {
    public var isCleanupEnabled: Bool
    /// Used only when `isCleanupEnabled`.
    public var cleaner: Cleaner
    /// Wall-clock limit for cleaning one segment.
    public var cleanerTimeout: TimeInterval
    /// Process pause-separated segments while recording.
    public var incrementalEnabled: Bool
    /// The speech recognizer. Read when a recording starts, so a recording keeps the one it began with.
    public var transcriber: Transcriber
    /// Recording-time input of `transcriber`, if it has one.
    public var liveInput: LiveAudioInput?

    public init(isCleanupEnabled: Bool, cleaner: Cleaner, cleanerTimeout: TimeInterval, incrementalEnabled: Bool,
                transcriber: Transcriber, liveInput: LiveAudioInput? = nil) {
        self.transcriber = transcriber
        self.liveInput = liveInput
        self.isCleanupEnabled = isCleanupEnabled
        self.cleaner = cleaner
        self.cleanerTimeout = cleanerTimeout
        self.incrementalEnabled = incrementalEnabled
    }
}
