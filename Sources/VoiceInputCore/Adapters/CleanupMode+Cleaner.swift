import Foundation
import DictationCore

/// Maps a cleanup mode to the concrete on-device cleaner.
extension CleanupMode {
    public var cleanerStyle: LocalCleaner.Style? {
        switch self {
        case .off: return nil
        case .filler: return .filler
        case .prose: return .prose
        }
    }

    /// The model timeout comes from `CleanupPolicy`. `.off` still gets a filler cleaner, as before
    /// (the pipeline does not run it while cleanup is off).
    public func makeCleaner() -> Cleaner {
        LocalCleaner(style: cleanerStyle ?? .filler, timeout: CleanupPolicy.modelTimeoutOrFiller(self))
    }
}
