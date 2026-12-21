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

    /// What the model step is asked to do.
    public enum Style: Sendable {
        /// Remove fillers and fix punctuation; keep the speaker's wording.
        case filler
        /// Also polish word choice, sentence direction and politeness (nihongo-skeleton-writing).
        case prose

        /// Model-step limit. Prose rewrites more and gets more time; keep it below the pipeline's.
        public var defaultTimeout: TimeInterval { self == .prose ? 4.0 : 2.0 }
        /// Minimum share of output characters found in order in the reference (see `similarity`).
        var minimumSimilarity: Double { self == .prose ? 0.5 : 0.7 }
        var lengthRatio: ClosedRange<Double> { self == .prose ? 0.6...1.4 : 0.5...1.5 }
    }

    public let timeout: TimeInterval
    public let style: Style
    private let refiner: Refiner?

    public init(style: Style = .filler, timeout: TimeInterval? = nil) {
        self.style = style
        self.timeout = timeout ?? style.defaultTimeout
        self.refiner = Self.foundationModelsRefiner(style: style)
    }

    /// Injects the model step (tests).
    init(timeout: TimeInterval, refiner: Refiner?, style: Style = .filler) {
        self.style = style
        self.timeout = timeout
        self.refiner = refiner
    }

    public func clean(_ text: String) async throws -> String {
        let ruleCleaned = try await RuleCleaner().clean(text)
        guard !ruleCleaned.isEmpty, let refiner else { return ruleCleaned }

        let refined = try? await raceWithTimeout(seconds: timeout) { await refiner(ruleCleaned) }
        if let refined, Self.isPlausible(refined, comparedTo: ruleCleaned, style: style) {
            return refined
        }
        return ruleCleaned
    }

    /// Warms the model session right before the transcription. Measured on macOS 27 (M1 Pro): a
    /// prewarm 0.3-1.5 s before the request gives ~0.5-0.7 s responses, but its effect is gone
    /// after ~5 s idle (~1.6 s responses), so warming only at key press is too early for any
    /// dictation longer than a few seconds.
    public func prepare() {
        #if canImport(FoundationModels)
        guard refiner != nil, #available(macOS 26.0, *) else { return }
        SpareSessionPool.shared(for: style).warm()
        #endif
    }

    // MARK: - Output validation (pure, unit-testable)

    private static let maximumComparedLength = 4_000

    /// Accepts the model output only when it is a light edit of `reference`: non-empty, similar
    /// length, and mostly made of the reference's own characters in the same order. This rejects
    /// translations, paraphrases, summaries, and answers to dictated questions.
    static func isPlausible(_ candidate: String, comparedTo reference: String, style: Style = .filler) -> Bool {
        guard !candidate.isEmpty, !reference.isEmpty else { return false }
        let ratio = Double(candidate.count) / Double(reference.count)
        guard style.lengthRatio.contains(ratio) else { return false }
        return similarity(of: candidate, to: reference) >= style.minimumSimilarity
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
    public static func prewarm(style: Style = .filler) {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return }
        SpareSessionPool.shared(for: style).warm()
        #endif
    }

    #if canImport(FoundationModels)
    private static func instructions(for style: Style) -> String {
        style == .prose ? proseInstructions : fillerInstructions
    }

    /// Distilled from the nihongo-skeleton-writing skill, steps 4 (words), 5 (sentence direction)
    /// and 7 (politeness). Its article-level steps (summary maps, titles, paragraph roles) do not
    /// apply to a dictated snippet. The on-device model cannot load the skill itself.
    private static let proseInstructions = """
        あなたは音声入力の文字起こしを、読みやすい日本語の文章に整える編集者です。次の方針で整えてください。
        1. フィラー(えーと、あのー等)と言い直しを取り除き、句読点を整える。
        2. 単語: 意味が同じなら、なじみがあって精度の高い語を選ぶ。難しい言葉で飾らない。
        3. 文の向き: 何について何を言う文かを明確にする。修飾語は修飾先の近くに置く。\
        文頭で作った期待を文末で回収する。一文に役割が複数あって読みにくい場合だけ文を分ける。
        4. 敬語と文体: 話し手の文体(です・ます調か、話し言葉のくだけた調子か)をそのまま保ち、\
        だ・である調や過去形に変えない。「思ってます」は「思っています」にし、「考えた」にしない。\
        丁寧さで意味をぼかさない。依頼は、相手が行動できる程度に直接的にする。
        5. 守ること: 事実、数字、固有名詞、否定、時制、依頼や約束の内容を変えない。\
        原文にない情報や、「その結果」「そのため」のような原因・結果の接続を足さない。\
        要約、翻訳、質問への回答をしない。
        出力は整えた文章だけにし、前置き、説明、引用符を付けない。
        """

    private static let fillerInstructions = """
        You clean up speech-to-text dictation. Remove filler words (e.g. えーと, あのー, um, uh), \
        fix punctuation, and keep the speaker's meaning and wording unchanged. \
        Do not translate, summarize, add, or answer anything. \
        Output only the cleaned text, with no commentary, quotes, or explanations.
        """

    /// Holds one prewarmed, never-used session. A session accumulates its transcript, so it is
    /// used for exactly one request and then replaced by a freshly prewarmed spare.
    @available(macOS 26.0, *)
    private final class SpareSessionPool: @unchecked Sendable {
        private static let fillerPool = SpareSessionPool(style: .filler)
        private static let prosePool = SpareSessionPool(style: .prose)
        static func shared(for style: Style) -> SpareSessionPool { style == .prose ? prosePool : fillerPool }

        private let style: Style
        private let lock = NSLock()
        private var spare: LanguageModelSession?

        private init(style: Style) { self.style = style }

        /// The spare if there is one, otherwise a new (cold) session.
        func take() -> LanguageModelSession {
            lock.lock()
            let session = spare
            spare = nil
            lock.unlock()
            return session ?? LanguageModelSession(model: .default, instructions: LocalCleaner.instructions(for: style))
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
            let session = LanguageModelSession(model: .default, instructions: LocalCleaner.instructions(for: style))
            session.prewarm()
            spare = session
        }
    }

    private static func foundationModelsRefiner(style: Style) -> Refiner? {
        guard #available(macOS 26.0, *) else { return nil }
        return { text in await refineWithFoundationModels(text, style: style) }
    }

    @available(macOS 26.0, *)
    private static func refineWithFoundationModels(_ text: String, style: Style) async -> String? {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else { return nil }
        let session = SpareSessionPool.shared(for: style).take()
        // Once this request finishes, replace the consumed session so the next dictation also starts warm.
        defer { SpareSessionPool.shared(for: style).warm() }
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
    private static func foundationModelsRefiner(style: Style) -> Refiner? { nil }
    #endif
}
