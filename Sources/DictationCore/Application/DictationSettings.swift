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

    public init(isCleanupEnabled: Bool, cleaner: Cleaner, cleanerTimeout: TimeInterval, incrementalEnabled: Bool) {
        self.isCleanupEnabled = isCleanupEnabled
        self.cleaner = cleaner
        self.cleanerTimeout = cleanerTimeout
        self.incrementalEnabled = incrementalEnabled
    }
}
