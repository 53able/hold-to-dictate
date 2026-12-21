import Foundation

/// Correcting the last inserted text: the changed fragments become dictionary entries.
/// The UI asks the user for the corrected text between `begin` and `submit`.
public struct CorrectionUseCase {
    public enum Outcome: Equatable, Sendable {
        case dictionaryUnreadable
        case noPreviousInput
        case unchanged
        case nothingReplaceable
        /// `summary` lists up to the first three pairs as "wrong→right", joined by "、".
        case registered(added: Int, summary: String)
    }

    public enum Start: Equatable, Sendable {
        case proceed(original: String)
        case stop(Outcome)
    }

    private let isDictionaryUnreadable: () -> Bool
    private let add: ([DictionaryEntry]) -> Int

    public init(isDictionaryUnreadable: @escaping () -> Bool, add: @escaping ([DictionaryEntry]) -> Int) {
        self.isDictionaryUnreadable = isDictionaryUnreadable
        self.add = add
    }

    /// Checks, in order, that the dictionary can be written and that there is text to correct.
    public func begin(lastInsertedText: String?) -> Start {
        guard !isDictionaryUnreadable() else { return .stop(.dictionaryUnreadable) }
        guard let original = lastInsertedText else { return .stop(.noPreviousInput) }
        return .proceed(original: original)
    }

    /// Learns from the user's correction of `original` and adds the pairs to the dictionary.
    public func submit(original: String, corrected rawCorrected: String) -> Outcome {
        let corrected = rawCorrected.trimmingCharacters(in: .whitespacesAndNewlines)
        let pairs = CorrectionRules.extractPairs(original: original, corrected: corrected)
        guard !pairs.isEmpty else {
            return corrected == original ? .unchanged : .nothingReplaceable
        }
        let added = add(pairs)
        let summary = pairs.prefix(3).map { "\($0.wrong)→\($0.right)" }.joined(separator: "、")
        return .registered(added: added, summary: summary)
    }
}
