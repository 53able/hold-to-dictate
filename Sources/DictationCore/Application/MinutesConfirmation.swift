import Foundation

/// Thresholds in tenths of a second, matching the settings controls.
public struct MinutesSilenceSettings: Sendable, Equatable {
    public enum Preset: Int, CaseIterable, Sendable {
        case fast = 5
        case standard = 8
        case relaxed = 12
        case slow = 18
    }

    public let lineTenths: Int
    public let paragraphTenths: Int

    public init(lineTenths: Int = 8, paragraphTenths: Int = 20) {
        self.lineTenths = min(30, max(3, lineTenths))
        self.paragraphTenths = min(50, max(10, self.lineTenths + 1, paragraphTenths))
    }

    public init(preset: Preset, paragraphTenths: Int = 20) {
        self.init(lineTenths: preset.rawValue, paragraphTenths: paragraphTenths)
    }

    fileprivate var lineSamples: Int { lineTenths * 1_600 }
    fileprivate var paragraphSamples: Int { paragraphTenths * 1_600 }
}

/// Selects which recognized text can be queued for one recording. The owner
/// serializes recognition updates, policy changes and inference callbacks.
public struct MinutesConfirmation: Sendable {
    public enum Mode: Equatable, Sendable {
        case silence(MinutesSilenceSettings)
        case contextual
    }

    public struct Piece: Equatable, Sendable {
        /// Session-relative offsets in 16 kHz audio.
        public let audioRange: Range<Int>
        public let text: String

        public init(audioRange: Range<Int>, text: String) {
            self.audioRange = audioRange
            self.text = text
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.audioRange == rhs.audioRange && lhs.text.utf8.elementsEqual(rhs.text.utf8)
        }
    }

    public enum Break: String, Sendable {
        case sameLine = ""
        case line = "\n"
        case paragraph = "\n\n"
    }

    /// Rewrites the sentences of one line, such as filler removal (`prepare`) or the personal
    /// dictionary (`transform`, applied after it). It returns one text
    /// per sentence. An empty text drops that sentence from the output, but a `transform` that
    /// empties the whole output is ignored and the prepared text is sent.
    public typealias Transform = ([String]) -> [String]

    public enum Decision: Sendable {
        case wait
        case confirm(pieceCount: Int, leadingBreak: Break, internalBreaks: [Break]? = nil)
    }

    public struct Request: Sendable {
        public let revision: Int
        public let pieces: [Piece]
        public let stableCount: Int
        public let previousText: String?
        fileprivate let id: UUID
    }

    public enum CandidateUpdate: Equatable, Sendable {
        case accepted
        case invalid
        /// The caller still owns the rejected snapshot for recovery.
        case capacityExceeded
    }

    public enum Resolution: Equatable, Sendable {
        case waiting
        case queued
        case stale
        case queueRejected
    }

    package enum ReplayInvalidation: String, Sendable {
        case provisionalChange, stableChange, stableCountReduction, other
    }

    /// Opt-in counters. Never used to select or suppress a judgment.
    package struct ReplayCandidateDiagnostics: Sendable {
        package fileprivate(set) var identicalUpdates = 0
        package fileprivate(set) var identicalResendsAfterWait = 0
        fileprivate var requestUnchanged = false
        fileprivate var waitUnchanged = false
    }

    private struct Inference {
        let request: Request
        var unchangedStableCount: Int
        var decisionInvalidated = false
        var replayInvalidation: ReplayInvalidation?
    }

    /// Two seconds, the default paragraph pause of the silence mode.
    private static let paragraphSilence = 32_000

    public private(set) var mode: Mode
    private var inference: Inference?
    private var lastJudgedRevision: Int?
    private var revision: Int?
    private var pieces: [Piece] = []
    private var stableCount = 0
    package private(set) var confirmedThrough: Int?
    private var unrecognizedAudio: [Range<Int>] = []
    private var previousText: String?
    /// The break in front of text that a transform emptied, kept for the next text.
    private var carriedBreak: Break?
    private let draftByteLimit: Int
    package private(set) var replayCandidateDiagnostics: ReplayCandidateDiagnostics?

    package mutating func observeReplayCandidates() {
        replayCandidateDiagnostics = ReplayCandidateDiagnostics()
    }

    package var replayInvalidation: ReplayInvalidation? { inference?.replayInvalidation }

    package func canRetry(_ request: Request) -> Bool {
        guard let inference, inference.request.id == request.id else { return false }
        return !inference.decisionInvalidated && request.stableCount <= inference.unchangedStableCount
    }

    package func replayInvalidation(for decision: Decision) -> ReplayInvalidation? {
        guard let inference else { return nil }
        if let reason = inference.replayInvalidation { return reason }
        if inference.decisionInvalidated { return .other }
        if case let .confirm(count, _, _) = decision,
           count > inference.unchangedStableCount, count <= inference.request.stableCount {
            return .stableCountReduction
        }
        return nil
    }

    public init(mode: Mode, draftByteLimit: Int = 64 * 1_024) {
        self.mode = mode
        self.draftByteLimit = max(draftByteLimit, 0)
    }

    public var draft: String? { draft { $0 } }

    /// The draft as it would be sent, without the line breaks that are still undecided.
    public func draft(prepare: Transform = { $0 }, _ transform: Transform) -> String? {
        guard !pieces.isEmpty else { return nil }
        let originals = Self.transformed(pieces.map(\.text), by: prepare)
        var parts = Self.transformed(originals, by: transform)
        if parts.allSatisfy(Self.isBlank) { parts = originals }
        var text = ""
        for part in parts where !Self.isBlank(part) {
            text += Self.sameLineSeparator(after: text, before: part) + part
        }
        return text.isEmpty ? nil : text
    }

    package var stableHead: Piece? { stableCount > 0 ? pieces.first : nil }

    /// Sentence candidates for formatting. Timing and confirmation still belong to entire pieces.
    package static func layoutUnits(of text: String) -> [String] {
        SentenceEnding.split(text, includeUncertainEndings: true)
    }

    /// Starting a different policy invalidates the decision immediately.
    /// The caller must drain the old inference callback before another begins.
    public mutating func setMode(_ mode: Mode) {
        guard self.mode != mode else { return }
        self.mode = mode
        inference?.decisionInvalidated = true
        replayCandidateDiagnostics?.requestUnchanged = false
        replayCandidateDiagnostics?.waitUnchanged = false
        lastJudgedRevision = nil
    }

    /// A higher revision replaces the complete unconfirmed snapshot.
    /// Existing confirmed pieces may be included unchanged in rolling results,
    /// but a piece crossing the confirmed boundary cannot be safely applied.
    @discardableResult
    public mutating func replaceCandidate(
        _ snapshot: [Piece], stableCount: Int, revision: Int
    ) -> CandidateUpdate {
        guard revision >= 0, self.revision.map({ revision > $0 }) ?? true,
              (0...snapshot.count).contains(stableCount) else { return .invalid }

        let floor = confirmedThrough ?? 0
        var previousEnd = 0
        var bytes = 0
        var confirmedCount = 0
        for piece in snapshot {
            let range = piece.audioRange
            guard range.lowerBound >= previousEnd, !range.isEmpty else { return .invalid }
            previousEnd = range.upperBound
            if range.upperBound <= floor {
                confirmedCount += 1
                continue
            }
            guard range.lowerBound >= floor,
                  !piece.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .invalid
            }
            // Budget the possible space between pieces as well.
            let separator = range == snapshot[confirmedCount].audioRange ? 0 : 1
            guard separator <= draftByteLimit - bytes,
                  piece.text.utf8.count <= draftByteLimit - bytes - separator else {
                return .capacityExceeded
            }
            bytes += piece.text.utf8.count + separator
        }

        let updated = snapshot.dropFirst(confirmedCount)
        let updatedStableCount = max(0, stableCount - confirmedCount)
        if replayCandidateDiagnostics != nil {
            // Previous confirmed text can change only on commit; commit clears the
            // wait continuity below. Piece equality compares ranges and exact UTF-8.
            if updatedStableCount == self.stableCount, updated.elementsEqual(pieces) {
                replayCandidateDiagnostics?.identicalUpdates += 1
            } else {
                replayCandidateDiagnostics?.requestUnchanged = false
                replayCandidateDiagnostics?.waitUnchanged = false
            }
        }
        if var current = inference {
            // The model can use every original piece as context, including
            // volatile lookahead. Appended pieces leave that context intact.
            if !updated.starts(with: current.request.pieces) {
                if replayCandidateDiagnostics != nil, !current.decisionInvalidated {
                    current.replayInvalidation = updated.starts(with: current.request.pieces.prefix(current.request.stableCount))
                        ? .provisionalChange : .stableChange
                }
                current.decisionInvalidated = true
            }
            current.unchangedStableCount = min(current.unchangedStableCount, updatedStableCount)
            inference = current
        }
        self.revision = revision
        self.pieces = Array(updated)
        self.stableCount = updatedStableCount
        return .accepted
    }

    /// A request includes context from the full snapshot. Only its stable
    /// prefix can be confirmed. Updates received in flight replace the pending
    /// snapshot and do not spawn additional requests.
    public mutating func beginJudgment() -> Request? {
        guard mode == .contextual, inference == nil, stableCount > 0,
              let revision, revision != lastJudgedRevision else { return nil }

        let request = Request(revision: revision, pieces: pieces, stableCount: stableCount,
                              previousText: previousText, id: UUID())
        inference = Inference(request: request, unchangedStableCount: stableCount)
        lastJudgedRevision = revision
        if replayCandidateDiagnostics?.waitUnchanged == true {
            replayCandidateDiagnostics?.identicalResendsAfterWait += 1
        }
        replayCandidateDiagnostics?.waitUnchanged = false
        replayCandidateDiagnostics?.requestUnchanged = true
        return request
    }

    @discardableResult
    public mutating func resolve(
        _ request: Request, decision: Decision, prepare: Transform = { $0 }, transform: Transform = { $0 },
        enqueue: (String, Range<Int>) -> Bool
    ) -> Resolution {
        guard let current = inference, current.request.id == request.id else { return .stale }
        inference = nil
        guard mode == .contextual, !current.decisionInvalidated else { return .stale }
        switch decision {
        case .wait:
            if replayCandidateDiagnostics?.requestUnchanged == true {
                replayCandidateDiagnostics?.waitUnchanged = true
            }
            return .waiting
        case let .confirm(pieceCount, leadingBreak, internalBreaks):
            replayCandidateDiagnostics?.waitUnchanged = false
            guard pieceCount > 0, pieceCount <= current.unchangedStableCount else { return .stale }
            if let internalBreaks {
                let unitCount = pieces.prefix(pieceCount).reduce(0) { $0 + Self.layoutUnits(of: $1.text).count }
                guard internalBreaks.count == unitCount - 1 else { return .stale }
            }
            guard queuePrefix(pieceCount, leadingBreak: leadingBreak, internalBreaks: internalBreaks,
                              prepare: prepare, transform: transform, enqueue: enqueue) else {
                return .queueRejected
            }
            // Once the context changes, any stable suffix may be evaluated.
            lastJudgedRevision = nil
            return .queued
        }
    }

    /// Release a failed or expired request after the caller has drained its task.
    /// A subsequent recognition update or explicit retry may start fresh.
    public mutating func abandon(_ request: Request) {
        guard inference?.request.id == request.id else { return }
        inference = nil
        replayCandidateDiagnostics?.waitUnchanged = false
    }

    public mutating func retryJudgment() {
        guard inference == nil else { return }
        lastJudgedRevision = nil
        replayCandidateDiagnostics?.waitUnchanged = false
    }

    /// Record potentially voiced audio skipped by recognition before advancing
    /// the recognition frontier. Coalesce older gaps if the tracking limit is
    /// reached so uncertain audio cannot turn into apparent silence.
    public mutating func recordUnrecognizedAudio(_ range: Range<Int>) {
        let start = max(confirmedThrough ?? 0, range.lowerBound)
        guard start < range.upperBound else { return }
        let gap = start..<range.upperBound
        let first = unrecognizedAudio.firstIndex { $0.upperBound >= gap.lowerBound } ?? unrecognizedAudio.count
        let end = unrecognizedAudio[first...].firstIndex { $0.lowerBound > gap.upperBound } ?? unrecognizedAudio.count
        let mergedStart = first < end ? min(gap.lowerBound, unrecognizedAudio[first].lowerBound) : gap.lowerBound
        let mergedEnd = first < end ? max(gap.upperBound, unrecognizedAudio[end - 1].upperBound) : gap.upperBound
        unrecognizedAudio.replaceSubrange(first..<end, with: [mergedStart..<mergedEnd])
        if unrecognizedAudio.count > 128 {
            let merged = unrecognizedAudio[0].lowerBound..<unrecognizedAudio[1].upperBound
            unrecognizedAudio.replaceSubrange(0..<2, with: [merged])
        }
    }

    private func hasQuiet(from start: Int, through end: Int, minimum: Int) -> Bool {
        guard end >= start else { return false }
        var quietStart = start
        for gap in unrecognizedAudio where gap.upperBound > quietStart && gap.lowerBound < end {
            if gap.lowerBound - quietStart >= minimum { return true }
            quietStart = gap.upperBound
        }
        return end - quietStart >= minimum
    }

    /// In a normal end-of-stream, stable text can be drained without a pause.
    @discardableResult
    public mutating func confirmSilence(
        through sampleOffset: Int, final: Bool, prepare: Transform = { $0 }, transform: Transform = { $0 },
        enqueue: (String, Range<Int>) -> Bool
    ) -> Int {
        guard case let .silence(settings) = mode else { return 0 }
        var queued = 0
        while stableCount > 0, let first = pieces.first {
            var count = 0
            for index in 0..<stableCount {
                let end = pieces[index].audioRange.upperBound
                let nextStart = index + 1 < pieces.count
                    ? pieces[index + 1].audioRange.lowerBound : sampleOffset
                let knownThrough = min(sampleOffset, nextStart)
                if hasQuiet(from: end, through: knownThrough, minimum: settings.lineSamples) {
                    count = index + 1
                    break
                }
            }
            if count == 0, final { count = stableCount }
            guard count > 0 else { break }
            let leadingBreak = confirmedThrough.map {
                hasQuiet(from: $0, through: first.audioRange.lowerBound, minimum: settings.paragraphSamples)
                    ? Break.paragraph : .line
            }
            guard queuePrefix(count, leadingBreak: leadingBreak, prepare: prepare, transform: transform, enqueue: enqueue)
            else { break }
            queued += 1
        }
        return queued
    }

    /// Drain stable speech using punctuation and pause rules when no model
    /// decision can be applied. Invalidate any in-flight request first.
    package mutating func confirmByRules(
        usePauseRules: Bool = true, prepare: Transform = { $0 }, transform: Transform = { $0 }, enqueue: (String, Range<Int>) -> Bool
    ) -> Bool? {
        guard mode == .contextual, stableCount > 0 else { return nil }
        inference = nil
        guard queuePrefix(stableCount, leadingBreak: .line, usePauseRules: usePauseRules,
                          prepare: prepare, transform: transform, enqueue: enqueue)
        else { return false }
        lastJudgedRevision = nil
        replayCandidateDiagnostics?.requestUnchanged = false
        replayCandidateDiagnostics?.waitUnchanged = false
        return true
    }

    /// A transform that returns another count of texts cannot be matched to the sentences.
    private static func transformed(_ texts: [String], by transform: Transform) -> [String] {
        let result = transform(texts)
        return result.count == texts.count ? result : texts
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The breaks around a dropped sentence become one: the stronger of the two.
    private static func merged(_ first: Break?, _ second: Break?) -> Break? {
        guard let first, let second else { return first ?? second }
        return first.rawValue.count >= second.rawValue.count ? first : second
    }

    private static func sameLineSeparator(after previous: String, before next: String) -> String {
        // A replacement can bring its own space.
        guard previous.last?.isWhitespace != true, next.first?.isWhitespace != true else { return "" }
        return TranscriptJoiner.separator(after: previous, before: next)
    }

    /// The text to send and the break left over when its last sentences were dropped.
    private func formatPrefix(
        _ count: Int, leadingBreak: Break?, internalBreaks: [Break]?, usePauseRules: Bool,
        prepare: Transform, transform: Transform
    ) -> (text: String, carriedBreak: Break?) {
        let prefix = pieces.prefix(count)
        // Each sentence with the break in front of it. nil: nothing was sent before it.
        var units: [(text: String, boundary: Break?)] = []
        if let internalBreaks {
            for (offset, unit) in prefix.flatMap({ Self.layoutUnits(of: $0.text) }).enumerated() {
                units.append((unit, offset > 0 ? internalBreaks[offset - 1] : previousText.map { _ in leadingBreak } ?? nil))
            }
        } else {
            for index in prefix.indices {
                var boundary: Break?
                if index > 0 {
                    let previous = pieces[index - 1]
                    boundary = sentenceBreak(after: previous.text, endingAt: previous.audioRange.upperBound,
                                             before: pieces[index], usePauseRules: usePauseRules) ?? .sameLine
                } else if let confirmedThrough, let previousText {
                    let ruleBreak = usePauseRules
                        ? sentenceBreak(after: previousText, endingAt: confirmedThrough, before: pieces[0],
                                        usePauseRules: true)
                        : nil
                    boundary = ruleBreak == .paragraph ? ruleBreak : leadingBreak
                }
                let content = pieces[index].text
                let sentences = mode == .contextual ? SentenceEnding.split(content)
                    : [content.trimmingCharacters(in: .whitespacesAndNewlines)]
                for (offset, sentence) in sentences.enumerated() {
                    units.append((sentence, offset > 0 ? .line : boundary))
                }
            }
        }

        // Sentences that share a line are transformed together, so a word can continue into the next.
        var texts: [String] = []
        var prepared: [String] = []
        var lineStart = 0
        for end in units.indices.dropFirst() + [units.count] where end == units.count || units[end].boundary != .sameLine {
            let line = Self.transformed(units[lineStart..<end].map(\.text), by: prepare)
            prepared += line
            texts += Self.transformed(line, by: transform)
            lineStart = end
        }
        if texts.allSatisfy(Self.isBlank) { texts = prepared }

        var text = ""
        var last = previousText
        var pending = carriedBreak
        for (unit, transformed) in zip(units, texts) {
            pending = Self.merged(pending, unit.boundary)
            guard !Self.isBlank(transformed) else { continue }
            // The spacing follows the text that is sent, not the recognized text.
            if let last { text += separator(pending, after: last, before: transformed) }
            text += transformed
            last = transformed
            pending = nil
        }
        return (text, pending)
    }

    private func separator(_ boundary: Break?, after previous: String, before next: String) -> String {
        guard boundary == .sameLine else { return boundary?.rawValue ?? "" }
        return Self.sameLineSeparator(after: previous, before: next)
    }

    private func sentenceBreak(after text: String, endingAt end: Int, before next: Piece,
                               usePauseRules: Bool) -> Break? {
        guard mode == .contextual, SentenceEnding.isClear(text, before: next.text) else { return nil }
        return usePauseRules && hasQuiet(from: end, through: next.audioRange.lowerBound, minimum: Self.paragraphSilence)
            ? .paragraph : .line
    }

    private mutating func queuePrefix(
        _ count: Int, leadingBreak: Break?, internalBreaks: [Break]? = nil,
        usePauseRules: Bool = false, prepare: Transform, transform: Transform, enqueue: (String, Range<Int>) -> Bool
    ) -> Bool {
        let end = pieces[count - 1].audioRange.upperBound
        let layout = formatPrefix(count, leadingBreak: leadingBreak, internalBreaks: internalBreaks,
                                  usePauseRules: usePauseRules, prepare: prepare, transform: transform)
        // Text that a transform emptied sends nothing. Its audio still counts as confirmed.
        if !layout.text.isEmpty {
            guard enqueue(layout.text, pieces[0].audioRange.lowerBound..<end) else { return false }
            previousText = String(((previousText ?? "") + layout.text).suffix(200))
        }
        carriedBreak = layout.carriedBreak
        pieces.removeFirst(count)
        stableCount -= count
        confirmedThrough = end
        unrecognizedAudio.removeAll { $0.upperBound <= end }
        return true
    }
}
