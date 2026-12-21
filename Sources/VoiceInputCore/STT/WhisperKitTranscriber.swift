import Foundation
import WhisperKit

/// On-device speech-to-text backed by WhisperKit.
public final class WhisperKitTranscriber: Transcriber, @unchecked Sendable {
    /// Clips shorter than this are returned as "" without invoking the model.
    static let minimumDuration: TimeInterval = 0.3

    private let engine: Engine

    public init(model: String = "openai_whisper-small") {
        self.engine = Engine(model: model)
    }

    /// Downloads (first run) and loads the model. Idempotent; concurrent callers share one load.
    public func prepare() async throws {
        try await engine.prepare()
    }

    public func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        guard clip.duration >= Self.minimumDuration else { return "" }
        // Whisper hallucinates fluent Japanese ("ご視聴ありがとうございました") on silence.
        guard !Self.isSilent(clip.samples) else { return "" }
        let segments = try await engine.transcribe(clip.samples, language: language ?? "ja")
        let text = Self.postProcess(segments: segments)
        return Self.isKnownHallucination(text) ? "" : text
    }

    // MARK: - Silence gate and hallucination filter (pure, unit-testable)

    /// A 30 ms frame with RMS below this is treated as silent. Conservative: speech is typically
    /// 0.02-0.1 and quiet room noise 0.001-0.005, so only near-digital silence is skipped.
    static let silenceRMSThreshold: Float = 0.002
    /// Frame length for the gate (30 ms at 16 kHz).
    static let frameLength = 480
    /// Speech needs at least this many frames (90 ms) above the threshold; one click is not speech.
    static let minimumActiveFrames = 3

    /// Generic so callers can pass a frame slice without copying it into a new array.
    static func rms<C: Collection>(_ samples: C) -> Float where C.Element == Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return (sum / Float(samples.count)).squareRoot()
    }

    /// Judged per 30 ms frame, not over the whole clip: a long hold with only a second of quiet
    /// speech has a tiny whole-clip RMS but still contains speech frames.
    static func isSilent(_ samples: [Float], threshold: Float = silenceRMSThreshold) -> Bool {
        var active = 0
        var start = 0
        while start < samples.count {
            let end = min(start + frameLength, samples.count)
            if rms(Array(samples[start..<end])) >= threshold {
                active += 1
                if active >= minimumActiveFrames { return false }
            }
            start = end
        }
        return true
    }

    private static let hallucinationPhrases: Set<String> = [
        "ご視聴ありがとうございました",
        "ご視聴ありがとうございます",
        "ご視聴いただきありがとうございました",
        "最後までご視聴いただきありがとうございました",
        "最後までご視聴ありがとうございました",
        "ご視聴ありがとう",
    ]
    private static let channelBoilerplate = "チャンネル登録"
    private static let channelBoilerplateMaxLength = 25

    /// True when the whole output is a known silence hallucination: a 視聴 thank-you phrase, or a
    /// short utterance containing "チャンネル登録". A bare "ありがとうございました" is legitimate
    /// and is kept; so is longer text that merely contains these words.
    static func isKnownHallucination(_ text: String) -> Bool {
        let normalized = text.filter { !$0.isWhitespace && !$0.isPunctuation && !$0.isSymbol }
        guard !normalized.isEmpty else { return false }
        if hallucinationPhrases.contains(normalized) { return true }
        return normalized.contains(channelBoilerplate) && normalized.count <= channelBoilerplateMaxLength
    }

    // MARK: - Text post-processing (pure, unit-testable)

    /// Strips Whisper special tokens (`<|...|>`) from each segment, trims whitespace and joins.
    /// A single space is inserted only between two ASCII-adjacent characters (English words);
    /// CJK text is joined without spaces.
    static func postProcess(segments: [String]) -> String {
        join(segments.map(stripSpecialTokens))
    }

    /// Trims each part, skips empty ones, and joins with a space only between two ASCII-adjacent
    /// characters. Also used to join incrementally processed dictation segments.
    static func join(_ parts: [String]) -> String {
        var result = ""
        for part in parts {
            let cleaned = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            if let last = result.last, let first = cleaned.first, last.isASCII, first.isASCII {
                result += " "
            }
            result += cleaned
        }
        return result
    }

    /// Joins text from separately processed dictation segments. A segment boundary is a pause of
    /// `pauseDuration` or more, so when neither side carries punctuation at a non-ASCII junction a
    /// "、" is inserted: without it two clauses would run together ("共有しますリリースは").
    static func joinDictationSegments(_ parts: [String]) -> String {
        var result = ""
        for part in parts {
            let cleaned = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            if let last = result.last, let first = cleaned.first {
                if last.isASCII, first.isASCII {
                    result += " "
                } else if !last.isPunctuation, !first.isPunctuation, !last.isASCII, !first.isASCII {
                    result += "、"
                }
            }
            result += cleaned
        }
        return result
    }

    static func stripSpecialTokens(_ text: String) -> String {
        text.replacingOccurrences(of: "<\\|[^|>]*\\|>", with: "", options: .regularExpression)
    }

    // MARK: - Model lifecycle

    /// Owns the single WhisperKit instance. Actors are re-entrant across `await`, so inference is
    /// serialized explicitly: each call waits for the previous one (including one whose caller
    /// already timed out) before touching the model.
    private actor Engine {
        private let model: String
        private var kit: WhisperKit?
        private var loading: Task<Void, Error>?
        private var inferenceTail: Task<Void, Never>?

        init(model: String) {
            self.model = model
        }

        func prepare() async throws {
            _ = try await loadedKit()
        }

        func transcribe(_ samples: [Float], language: String) async throws -> [String] {
            let previous = inferenceTail
            let job = Task { () throws -> [String] in
                await previous?.value
                try Task.checkCancellation()  // caller gave up while queued: skip the inference
                return try await self.infer(samples, language: language)
            }
            inferenceTail = Task { _ = try? await job.value }
            return try await withTaskCancellationHandler {
                try await job.value
            } onCancel: {
                job.cancel()
            }
        }

        private func infer(_ samples: [Float], language: String) async throws -> [String] {
            let kit = try await loadedKit()
            let options = DecodingOptions(
                task: .transcribe,
                language: language,
                skipSpecialTokens: true,
                withoutTimestamps: true
            )
            let results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
            return results.flatMap { $0.segments.map(\.text) }
        }

        private func loadedKit() async throws -> WhisperKit {
            if let kit { return kit }
            if loading == nil {
                // Task inherits actor isolation, so the non-Sendable WhisperKit never leaves the actor.
                loading = Task {
                    let config = WhisperKitConfig(
                        model: model,
                        downloadBase: try Self.modelsDirectory(),
                        verbose: false,
                        load: true,
                        download: true
                    )
                    kit = try await WhisperKit(config)
                }
            }
            do {
                try await loading?.value
            } catch {
                loading = nil  // allow retry after a failed download/load
                throw error
            }
            loading = nil
            guard let kit else { throw CancellationError() }
            return kit
        }

        private static func modelsDirectory() throws -> URL {
            let base = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true)
            let dir = base.appendingPathComponent("VoiceInput/Models", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
    }
}
