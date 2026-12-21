import Foundation

/// Settings captured for one dictation, so a menu change mid-recording cannot mix modes.
struct SegmentConfig: Sendable {
    let transcriber: Transcriber
    /// nil when cleanup is off.
    let cleaner: Cleaner?
    let language: String?
    let cleanerTimeout: TimeInterval
}

/// Result of transcribing (and cleaning) one segment. `error` set means transcription failed.
struct SegmentOutcome: Sendable {
    var text = ""
    var cleanerFellBack = false
    var error: String?
    var transcribedAt: UInt64 = 0
    var finishedAt: UInt64 = 0
}

/// Transcription + cleanup of one clip. Runs off the main actor so recognition and cleanup never
/// hold it.
enum SegmentRunner {
    /// Transcribes `clip` and, if a cleaner is set and the transcript is not empty, cleans it.
    /// A failed or empty cleanup keeps the raw transcript (`cleanerFellBack`).
    nonisolated static func run(_ clip: AudioClip, config: SegmentConfig,
                                transcriptionTimeout: TimeInterval) async -> SegmentOutcome {
        let raw: String
        do {
            let transcriber = config.transcriber
            let language = config.language
            // The cleaner's model stays warm for only a few seconds: warm it now, in parallel
            // with the transcription, rather than at key press.
            config.cleaner?.prepare()
            raw = try await raceWithTimeout(seconds: transcriptionTimeout) {
                try await transcriber.transcribe(clip, language: language)
            }
        } catch {
            return SegmentOutcome(error: describe(error))
        }
        // A discarded segment must not go on to take the warmed cleanup session.
        if Task.isCancelled { return SegmentOutcome(error: "skipped") }
        let transcribedAt = nowNanos()
        let transcript = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty, let cleaner = config.cleaner else {
            return SegmentOutcome(text: transcript, transcribedAt: transcribedAt, finishedAt: transcribedAt)
        }
        var text = transcript
        var fellBack = false
        do {
            let cleaned = try await raceWithTimeout(seconds: config.cleanerTimeout) { try await cleaner.clean(transcript) }
            if cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fellBack = true
            } else {
                text = cleaned
            }
        } catch {
            fellBack = true
        }
        return SegmentOutcome(text: text, cleanerFellBack: fellBack,
                              transcribedAt: transcribedAt, finishedAt: nowNanos())
    }

    nonisolated static func nowNanos() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    nonisolated static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}
