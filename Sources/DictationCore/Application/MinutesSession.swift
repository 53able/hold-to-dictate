import Foundation

/// State for one recording and its fixed destination. The owner serializes state
/// changes. Recognition and platform writes run outside this type.
public struct MinutesSession<Destination: Sendable>: Sendable {
    public struct Entry: Sendable, Equatable {
        public let sequence: Int
        public let audioRange: Range<Int>
        public let text: String
    }

    public struct Delivery: Sendable {
        public let destination: Destination
        public let entry: Entry
        fileprivate let token: UUID
    }

    public enum Confirmation: Equatable, Sendable {
        case queued(Entry)
        case closed
        case empty
        case invalidOrAlreadyConfirmedRange
        /// The caller still owns the input and must preserve it for recovery.
        case capacityExceeded
    }

    public enum DeliveryOutcome: Equatable, Sendable {
        case written
        /// The adapter can establish that no write took place.
        case deferred
        case uncertain
    }

    public enum Reconciliation: Sendable {
        case alreadyWritten
        case retry
    }

    private let destination: Destination
    private let pendingByteLimit: Int
    private var queue: ArraySlice<Entry> = []
    private var pendingBytes = 0
    private var nextSequence = 1
    private var lastConfirmedEnd = 0
    private var confirmationClosed = false
    private var deliverySuspended = false
    private var activeToken: UUID?
    public private(set) var requiresReconciliation = false
    public private(set) var draft: String?

    public init(destination: Destination, pendingByteLimit: Int = 1_048_576) {
        self.destination = destination
        self.pendingByteLimit = max(0, pendingByteLimit)
    }

    /// Ordered recovery snapshot. If reconciliation is required the first entry
    /// may already be present at the destination.
    public var pending: [Entry] { Array(queue) }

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

    /// The caller must revalidate the captured destination just before each write.
    /// Call on a retry only when the platform reports that the destination can be retried.
    public mutating func beginDelivery() -> Delivery? {
        guard !deliverySuspended, !requiresReconciliation, activeToken == nil,
              let entry = queue.first else { return nil }
        let token = UUID()
        activeToken = token
        return Delivery(destination: destination, entry: entry, token: token)
    }

    @discardableResult
    public mutating func finishDelivery(_ delivery: Delivery, outcome: DeliveryOutcome) -> Bool {
        guard activeToken == delivery.token else { return false }
        activeToken = nil
        guard !requiresReconciliation else { return false }
        switch outcome {
        case .written:
            removeHead()
        case .deferred:
            break
        case .uncertain:
            requiresReconciliation = true
        }
        return true
    }

    /// Protect on lock or sleep. An outstanding platform write may have taken
    /// effect, so its entry stays at the head until it is explicitly reconciled.
    public mutating func suspendDelivery() {
        deliverySuspended = true
        if activeToken != nil {
            requiresReconciliation = true
        }
    }

    public mutating func resumeDelivery() {
        deliverySuspended = false
    }

    /// Call after the user checks the destination and chooses what to do.
    @discardableResult
    public mutating func reconcile(_ decision: Reconciliation) -> Bool {
        guard !deliverySuspended, activeToken == nil, requiresReconciliation else { return false }
        if case .alreadyWritten = decision {
            removeHead()
        }
        requiresReconciliation = false
        return true
    }

    private mutating func removeHead() {
        pendingBytes -= queue.removeFirst().text.utf8.count
        // ArraySlice can retain delivered strings through its backing storage.
        if queue.isEmpty {
            queue = []
        } else if queue.startIndex >= 64, queue.startIndex >= queue.count {
            queue = ArraySlice(Array(queue))
        }
    }
}
