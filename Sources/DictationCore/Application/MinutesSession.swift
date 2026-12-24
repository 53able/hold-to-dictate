import Foundation

/// Ordered in-app minutes for one recording.
public struct MinutesSession: Sendable {
    public struct Entry: Sendable, Equatable {
        public let sequence: Int
        public let audioRange: Range<Int>
        public let text: String
    }

    public enum Confirmation: Equatable, Sendable {
        case queued(Entry)
        case closed
        case empty
        case invalidOrAlreadyConfirmedRange
        /// The caller still owns the input and must preserve it for recovery.
        case capacityExceeded
    }

    private let pendingByteLimit: Int
    private var queue: [Entry] = []
    private var pendingBytes = 0
    private var nextSequence = 1
    private var lastConfirmedEnd = 0
    private var confirmationClosed = false
    private var deliveredCount = 0
    private var hasUnverifiedDelivery = false
    public private(set) var draft: String?

    public init(pendingByteLimit: Int = 1_048_576) {
        self.pendingByteLimit = max(0, pendingByteLimit)
    }

    public var pending: [Entry] { queue }

    /// Entries not yet sent to an editor. Sent entries stay in `pending`.
    public var undelivered: ArraySlice<Entry> { queue.dropFirst(deliveredCount) }

    /// True once every entry is known to be in the editor.
    public var isFullyDelivered: Bool {
        !queue.isEmpty && undelivered.isEmpty && !hasUnverifiedDelivery
    }

    /// Never send entries through this sequence again. An unverified delivery
    /// keeps the session's text subject to recovery.
    public mutating func markDelivered(through sequence: Int, verified: Bool) {
        guard sequence > deliveredCount, sequence <= queue.count else { return }
        deliveredCount = sequence
        if !verified { hasUnverifiedDelivery = true }
    }

    /// Stages a draft for recovery only. The recognizer owns its size limit.
    public mutating func setDraft(_ text: String?) {
        guard !confirmationClosed else { return }
        draft = text
    }

    /// The caller has already selected the stable text and any leading separator.
    /// Ranges use session-relative sample offsets and advance monotonically.
    @discardableResult
    public mutating func confirm(_ text: String, audioRange: Range<Int>) -> Confirmation {
        guard !confirmationClosed else { return .closed }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .empty }
        guard !audioRange.isEmpty, audioRange.lowerBound >= lastConfirmedEnd else {
            return .invalidOrAlreadyConfirmedRange
        }
        let bytes = text.utf8.count
        guard bytes <= pendingByteLimit - pendingBytes else { return .capacityExceeded }
        let entry = Entry(sequence: nextSequence, audioRange: audioRange, text: text)
        nextSequence += 1
        lastConfirmedEnd = audioRange.upperBound
        pendingBytes += bytes
        queue.append(entry)
        return .queued(entry)
    }

    public mutating func closeConfirmation() {
        confirmationClosed = true
    }
}
