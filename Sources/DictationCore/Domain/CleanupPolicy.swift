import Foundation

/// The only place that holds cleanup timeout values. Two limits per mode:
/// - `pipelineTimeout`: wall-clock limit for the whole cleanup step in the pipeline.
/// - `modelTimeout`: limit for the model step inside the cleaner.
/// For every mode that uses the model, `modelTimeout < pipelineTimeout` must hold, so a slow model
/// degrades to the rule-cleaned text rather than the pipeline discarding the whole result and
/// pasting the raw transcript.
public enum CleanupPolicy {
    /// Pipeline limit for the cleanup step. `.off` keeps the filler value (the cleaner is not run).
    public static func pipelineTimeout(_ mode: CleanupMode) -> TimeInterval {
        mode == .prose ? 5.0 : 3.0
    }

    /// Model-step limit. Prose rewrites more and gets more time. nil when the mode uses no model.
    public static func modelTimeout(_ mode: CleanupMode) -> TimeInterval? {
        mode.usesModel ? modelTimeoutOrFiller(mode) : nil
    }

    /// Model-step limit that never fails: `.off` gets the filler value (used when a cleaner object
    /// must exist although the pipeline will not run it).
    public static func modelTimeoutOrFiller(_ mode: CleanupMode) -> TimeInterval {
        mode == .prose ? 4.0 : 2.0
    }
}
