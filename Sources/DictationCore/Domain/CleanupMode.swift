import Foundation

/// How dictated text is cleaned before it is inserted. Chosen from the menu and persisted.
public enum CleanupMode: String, CaseIterable, Sendable {
    case off
    /// Rules plus on-device AI refinement of fillers and punctuation (adds roughly 0.7-1.5 s). Default.
    case filler
    /// Filler removal plus word choice, sentence direction and politeness (nihongo-skeleton-writing).
    case prose

    public var menuTitle: String {
        switch self {
        case .off: return "整形なし"
        case .filler: return "フィラー整形（AI・既定）"
        case .prose: return "文章整形 (nihongo-skeleton-writing)"
        }
    }

    /// Whether this mode runs the cleaner's model step.
    public var usesModel: Bool { self != .off }

    /// Wall-clock limit for the whole cleanup step in the pipeline (see `CleanupPolicy`).
    public var pipelineTimeout: TimeInterval { CleanupPolicy.pipelineTimeout(self) }
}
