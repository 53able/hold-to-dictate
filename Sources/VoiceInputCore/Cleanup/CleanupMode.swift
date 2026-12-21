import Foundation

/// How dictated text is cleaned before it is inserted. Chosen from the menu and persisted.
public enum CleanupMode: String, CaseIterable, Sendable {
    case off
    /// Deterministic rule-based filler removal only. No model call, so it adds no wait.
    case rule
    /// Rules plus on-device AI refinement of fillers and punctuation (adds roughly 0.7-1.5 s). Default.
    case filler
    /// Filler removal plus word choice, sentence direction and politeness (nihongo-skeleton-writing).
    case prose

    public var menuTitle: String {
        switch self {
        case .off: return "整形なし"
        case .rule: return "ルール整形（高速）"
        case .filler: return "フィラー整形（AI・既定）"
        case .prose: return "文章整形 (nihongo-skeleton-writing)"
        }
    }

    /// Wall-clock limit for the whole cleanup step in the pipeline. It must stay above the
    /// model step's own limit (`LocalCleaner.Style.defaultTimeout`) so a slow model degrades to
    /// the rule-cleaned text rather than to the raw transcript.
    public var pipelineTimeout: TimeInterval { self == .prose ? 5.0 : 3.0 }

    public var cleanerStyle: LocalCleaner.Style? {
        switch self {
        case .off, .rule: return nil
        case .filler: return .filler
        case .prose: return .prose
        }
    }

    public func makeCleaner() -> Cleaner {
        guard let style = cleanerStyle else { return RuleCleaner() }
        return LocalCleaner(style: style)
    }

    /// Reads the stored mode; migrates the former boolean `cleanupEnabled` setting.
    public static func load(from defaults: UserDefaults = .standard) -> CleanupMode {
        if let raw = defaults.string(forKey: "cleanupMode"), let mode = CleanupMode(rawValue: raw) { return mode }
        if defaults.object(forKey: "cleanupEnabled") != nil { return defaults.bool(forKey: "cleanupEnabled") ? .filler : .off }
        return .filler
    }

    public func save(to defaults: UserDefaults = .standard) { defaults.set(rawValue, forKey: "cleanupMode") }
}
