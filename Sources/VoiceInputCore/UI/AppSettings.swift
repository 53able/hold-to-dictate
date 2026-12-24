import Foundation
import DictationCore

/// User settings persisted in `UserDefaults`. The keys are a compatibility contract with
/// existing installs: `cleanupMode`, `incrementalEnabled`, `dockVisible`, and the former boolean `cleanupEnabled`.
struct AppSettings {
    private static let cleanupModeKey = "cleanupMode"
    private static let legacyCleanupEnabledKey = "cleanupEnabled"
    private static let incrementalEnabledKey = "incrementalEnabled"

    private static let dockVisibleKey = "dockVisible"
    private static let minutesOverlayKey = "minutesOverlay"
    private static let minutesLineKey = "minutesLineTenths"
    private static let minutesParagraphKey = "minutesParagraphTenths"
    private static let minutesShortcutKey = "minutesShortcutKey"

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

    var minutesConfirmationMode: MinutesConfirmation.Mode {
        minutesOverlay ? .contextual : .silence(minutesSilence)
    }

    var minutesOverlay: Bool {
        get { defaults.bool(forKey: Self.minutesOverlayKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.minutesOverlayKey) }
    }

    var minutesSilence: MinutesSilenceSettings {
        get {
            let line = defaults.object(forKey: Self.minutesLineKey) as? Int ?? 8
            let paragraph = defaults.object(forKey: Self.minutesParagraphKey) as? Int ?? 20
            return MinutesSilenceSettings(lineTenths: line, paragraphTenths: paragraph)
        }
        nonmutating set {
            defaults.set(newValue.lineTenths, forKey: Self.minutesLineKey)
            defaults.set(newValue.paragraphTenths, forKey: Self.minutesParagraphKey)
        }
    }

    var minutesShortcut: MinutesShortcut {
        get {
            let raw = defaults.object(forKey: Self.minutesShortcutKey) as? Int64
            return raw.flatMap(MinutesShortcut.init(rawValue:)) ?? .returnKey
        }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.minutesShortcutKey) }
    }
}
