import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Rule-based cleanup, optionally refined by the on-device Apple Foundation Models.
/// Any failure, timeout, or implausible model output falls back to the rule-cleaned text.
///
/// The model step gets `timeout` seconds. Keep it below the pipeline's own cleaner timeout so a
/// slow model degrades to the rule-cleaned text here instead of the pipeline discarding the whole
/// result and pasting the raw transcript.
public struct LocalCleaner: Cleaner {
    public typealias Refiner = @Sendable (String) async -> String?

    public let timeout: TimeInterval
    private let refiner: Refiner?

    public init(timeout: TimeInterval = 2.0) {
        self.timeout = timeout
        self.refiner = Self.foundationModelsRefiner()
    }

    /// Injects the model step (tests).
    init(timeout: TimeInterval, refiner: Refiner?) {
        self.timeout = timeout
        self.refiner = refiner
    }

    public func clean(_ text: String) async throws -> String {
        let ruleCleaned = try await RuleCleaner().clean(text)
        guard !ruleCleaned.isEmpty, let refiner else { return ruleCleaned }

        let refined = try? await raceWithTimeout(seconds: timeout) { await refiner(ruleCleaned) }
        if let refined, Self.isPlausible(refined, comparedTo: ruleCleaned) {
            return refined
        }
        return ruleCleaned
    }

    // MARK: - Output validation (pure, unit-testable)

    /// Minimum share of the candidate's characters that must appear, in order, in the reference.
    static let minimumSimilarity = 0.7
    private static let maximumComparedLength = 4_000

    /// Accepts the model output only when it is a light edit of `reference`: non-empty, similar
    /// length, and mostly made of the reference's own characters in the same order. This rejects
    /// translations, paraphrases, summaries, and answers to dictated questions.
    static func isPlausible(_ candidate: String, comparedTo reference: String) -> Bool {
        guard !candidate.isEmpty, !reference.isEmpty else { return false }
        let ratio = Double(candidate.count) / Double(reference.count)
        guard (0.5...1.5).contains(ratio) else { return false }
        return similarity(of: candidate, to: reference) >= minimumSimilarity
    }

    /// Fraction of `candidate`'s characters that belong to its longest common subsequence with
    /// `reference` (0...1). Returns 0 for empty or very long inputs.
    static func similarity(of candidate: String, to reference: String) -> Double {
        let a = Array(candidate), b = Array(reference)
        guard !a.isEmpty, !b.isEmpty, a.count <= maximumComparedLength, b.count <= maximumComparedLength
        else { return 0 }
        var previous = [Int](repeating: 0, count: b.count + 1)
        var current = previous
        for i in 1...a.count {
            for j in 1...b.count {
                current[j] = a[i - 1] == b[j - 1] ? previous[j - 1] + 1 : max(previous[j], current[j - 1])
            }
            swap(&previous, &current)
        }
        return Double(previous[b.count]) / Double(a.count)
    }

    // MARK: - Foundation Models

    /// Prepares a spare model session so the first dictation does not pay the cold-start cost
    /// (measured on macOS 27: first respond ~2.0 s cold vs ~0.8 s on a session that was prewarmed
    /// and then kept alive; a prewarmed session that is dropped helps only partly).
    @MainActor
    public static func prewarm() {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return }
        SpareSessionPool.shared.warm()
        #endif
    }

    #if canImport(FoundationModels)
    private static let instructions = """
        You clean up speech-to-text dictation. Remove filler words (e.g. えーと, あのー, um, uh), \
        fix punctuation, and keep the speaker's meaning and wording unchanged. \
        Do not translate, summarize, add, or answer anything. \
        Output only the cleaned text, with no commentary, quotes, or explanations.
        """

    /// Holds one prewarmed, never-used session. A session accumulates its transcript, so it is
    /// used for exactly one request and then replaced by a freshly prewarmed spare.
    @available(macOS 26.0, *)
    private final class SpareSessionPool: @unchecked Sendable {
        static let shared = SpareSessionPool()
        private let lock = NSLock()
        private var spare: LanguageModelSession?

        /// The spare if there is one, otherwise a new (cold) session.
        func take() -> LanguageModelSession {
            lock.lock()
            let session = spare
            spare = nil
            lock.unlock()
            return session ?? LanguageModelSession(model: .default, instructions: LocalCleaner.instructions)
        }

        /// Creates and prewarms a spare, or prewarms the waiting one again: warmth decays after a
        /// couple of minutes idle (measured), so this is also called when the hotkey is pressed.
        func warm() {
            guard case .available = SystemLanguageModel.default.availability else { return }
            lock.lock()
            defer { lock.unlock() }
            if let spare {
                spare.prewarm()
                return
            }
            let session = LanguageModelSession(model: .default, instructions: LocalCleaner.instructions)
            session.prewarm()
            spare = session
        }
    }

    private static func foundationModelsRefiner() -> Refiner? {
        guard #available(macOS 26.0, *) else { return nil }
        return { text in await refineWithFoundationModels(text) }
    }

    @available(macOS 26.0, *)
    private static func refineWithFoundationModels(_ text: String) async -> String? {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else { return nil }
        let session = SpareSessionPool.shared.take()
        // Once this request finishes, replace the consumed session so the next dictation also starts warm.
        defer { SpareSessionPool.shared.warm() }
        do {
            var options = GenerationOptions()
            options.temperature = 0.0
            let response = try await session.respond(to: text, options: options)
            return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }
    #else
    private static func foundationModelsRefiner() -> Refiner? { nil }
    #endif
}
