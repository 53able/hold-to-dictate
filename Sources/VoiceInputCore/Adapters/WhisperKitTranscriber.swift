import Foundation
import DictationCore
import WhisperKit

/// On-device speech-to-text backed by WhisperKit.
public final class WhisperKitTranscriber: MinutesTimedTranscriber, @unchecked Sendable {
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
        guard !SpeechGate.isSilent(clip.samples) else { return "" }
        let segments = try await engine.transcribe(clip.samples, language: language ?? "ja", timed: false)
        let text = Self.postProcess(segments: segments.map(\.text))
        return Self.isKnownHallucination(text) ? "" : text
    }

    public func transcribeTimed(_ clip: AudioClip, language: String?) async throws -> [MinutesConfirmation.Piece] {
        try await transcribeAligned(clip, language: language).pieces
    }

    public func transcribeAligned(_ clip: AudioClip, language: String?) async throws -> MinutesTimedResult {
        guard clip.sampleRate == 16_000 else { throw TimingFailure.invalidAlignment }
        guard clip.duration >= Self.minimumDuration, !SpeechGate.isSilent(clip.samples) else {
            return MinutesTimedResult(pieces: [])
        }
        let segments = try await engine.transcribe(clip.samples, language: language ?? "ja", timed: true)
        let text = Self.postProcess(segments: segments.map(\.text))
        guard !Self.isKnownHallucination(text) else { return MinutesTimedResult(pieces: []) }
        return try Self.alignedResult(from: segments, sampleCount: clip.samples.count)
    }

    enum TimingFailure: MinutesClipRecoverableFailure {
        case invalidAlignment
        case inferenceTimedOut
    }

    /// Preserve whole segments for confirmation and word intervals for recovery.
    /// Concatenated aligned words must cover the same text.
    static func alignedResult(from segments: [TranscriptionSegment], sampleCount: Int) throws -> MinutesTimedResult {
        var pieces: [MinutesConfirmation.Piece] = []
        var alignedSpeech: [Range<Int>] = []
        var previousEnd = 0
        for segment in segments {
            let text = stripSpecialTokens(segment.text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            guard let words = segment.words, !words.isEmpty,
                  text.filter({ !$0.isWhitespace }) ==
                    stripSpecialTokens(words.map(\.word).joined()).filter({ !$0.isWhitespace }) else {
                throw TimingFailure.invalidAlignment
            }

            var start: Int?
            for word in words {
                let lower = try sampleIndex(word.start, limit: sampleCount)
                let upper = try sampleIndex(word.end, limit: sampleCount)
                guard lower >= previousEnd, upper >= lower else { throw TimingFailure.invalidAlignment }
                if lower == upper {
                    let content = stripSpecialTokens(word.word)
                    guard content.allSatisfy({ $0.isPunctuation || $0.isWhitespace }) else {
                        throw TimingFailure.invalidAlignment
                    }
                    continue
                }
                if start == nil { start = lower }
                previousEnd = upper
                if let last = alignedSpeech.last, last.upperBound == lower {
                    alignedSpeech[alignedSpeech.count - 1] = last.lowerBound..<upper
                } else {
                    alignedSpeech.append(lower..<upper)
                }
            }
            guard let start else { throw TimingFailure.invalidAlignment }
            pieces.append(.init(audioRange: start..<previousEnd, text: text))
        }
        return MinutesTimedResult(pieces: pieces, alignedSpeech: alignedSpeech)
    }

    private static func sampleIndex(_ seconds: Float, limit sampleCount: Int) throws -> Int {
        let scaled = (Double(seconds) * 16_000).rounded()
        guard scaled.isFinite, scaled >= 0, scaled <= Double(sampleCount), scaled < Double(Int.max) else {
            throw TimingFailure.invalidAlignment
        }
        return Int(scaled)
    }

    // MARK: - Hallucination filter (pure, unit-testable)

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
        TranscriptJoiner.join(segments.map(stripSpecialTokens))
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

        func transcribe(_ samples: [Float], language: String, timed: Bool) async throws -> [TranscriptionSegment] {
            // Leave time for cooperative cancellation before the coordinator's
            // 12-second stop. Timed minutes can retain this clip and continue.
            let deadline = timed ? ContinuousClock.now.advanced(by: .seconds(8)) : nil
            let previous = inferenceTail
            let job = Task { () throws -> [TranscriptionSegment] in
                await previous?.value
                try Task.checkCancellation()  // caller gave up while queued: skip the inference
                return try await self.infer(samples, language: language, timed: timed)
            }
            inferenceTail = Task { _ = try? await job.value }
            let watchdog = deadline.map { deadline in
                Task {
                    do {
                        try await ContinuousClock().sleep(until: deadline)
                        job.cancel()
                    } catch { /* The inference finished first. */ }
                }
            }
            defer { watchdog?.cancel() }
            let result = await withTaskCancellationHandler {
                await job.result
            } onCancel: {
                job.cancel()
            }
            if let deadline {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw TimingFailure.inferenceTimedOut }
            }
            return try result.get()
        }

        private func infer(_ samples: [Float], language: String, timed: Bool) async throws -> [TranscriptionSegment] {
            let kit = try await loadedKit()
            let options = DecodingOptions(
                task: .transcribe,
                language: language,
                skipSpecialTokens: true,
                withoutTimestamps: !timed,
                wordTimestamps: timed
            )
            let results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
            return results.flatMap(\.segments)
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
