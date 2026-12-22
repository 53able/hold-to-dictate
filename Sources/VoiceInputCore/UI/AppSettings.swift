import Foundation
import DictationCore

/// User settings persisted in `UserDefaults`. The keys are a compatibility contract with
/// existing installs: `cleanupMode`, `incrementalEnabled`, `dockVisible`, and the former boolean `cleanupEnabled`.
struct AppSettings {
    private static let cleanupModeKey = "cleanupMode"
    private static let legacyCleanupEnabledKey = "cleanupEnabled"
    private static let incrementalEnabledKey = "incrementalEnabled"

    private static let dockVisibleKey = "dockVisible"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The stored mode; migrates the former boolean `cleanupEnabled` setting. Default `.filler`.
    var cleanupMode: CleanupMode {
        get {
            if let raw = defaults.string(forKey: Self.cleanupModeKey), let mode = CleanupMode(rawValue: raw) { return mode }
            if defaults.object(forKey: Self.legacyCleanupEnabledKey) != nil {
                return defaults.bool(forKey: Self.legacyCleanupEnabledKey) ? .filler : .off
            }
            return .filler
        }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.cleanupModeKey) }
    }

    /// Process pause-separated segments while recording. Default on.
    var incrementalEnabled: Bool {
        get { defaults.object(forKey: Self.incrementalEnabledKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.incrementalEnabledKey) }
    }

    /// Show the app in the Dock. Default on. A non-Bool stored value (e.g. a string written by
    /// `defaults write` without `-bool`) falls back to the default.
    var dockVisible: Bool {
        get { defaults.object(forKey: Self.dockVisibleKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.dockVisibleKey) }
    }
}
