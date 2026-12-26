/// Clip-relative ranges in 16 kHz samples. Text boundaries and audio coverage
/// are independent: one confirmation piece can span several aligned words.
public struct MinutesTimedResult: Sendable {
    public let pieces: [MinutesConfirmation.Piece]
    public let alignedSpeech: [Range<Int>]

    public init(pieces: [MinutesConfirmation.Piece], alignedSpeech: [Range<Int>]? = nil) {
        self.pieces = pieces
        self.alignedSpeech = alignedSpeech ?? pieces.map(\.audioRange)
    }
}

/// A recognizer error that affects only the clip being transcribed. Conforming
/// errors do not stop the session; the clip's audio stays recoverable.
public protocol MinutesClipRecoverableFailure: Error {}

public protocol MinutesTimedTranscriber: Transcriber {
    func transcribeTimed(_ clip: AudioClip, language: String?) async throws -> [MinutesConfirmation.Piece]
    func transcribeAligned(_ clip: AudioClip, language: String?) async throws -> MinutesTimedResult
}

extension MinutesTimedTranscriber {
    public func transcribeAligned(_ clip: AudioClip, language: String?) async throws -> MinutesTimedResult {
        try await MinutesTimedResult(pieces: transcribeTimed(clip, language: language))
    }
}

public struct MinutesStreamingUpdate: Sendable {
    /// Nonempty tentative results replace the current tentative phrase. A final
    /// result clears the current tentative phrase even when the piece is nil.
    /// A nil tentative piece only advances the finalized audio frontier.
    public let piece: MinutesConfirmation.Piece?
    public let isPhraseFinal: Bool
    public let revision: Int
    /// The recognizer's finalized audio frontier in session-relative samples.
    public let processedThrough: Int?

    public init(piece: MinutesConfirmation.Piece?, isPhraseFinal: Bool, revision: Int, processedThrough: Int?) {
        self.piece = piece
        self.isPhraseFinal = isPhraseFinal
        self.revision = revision
        self.processedThrough = processedThrough
    }
}

/// A session of contiguous 16 kHz mono clips, starting at sample zero.
/// Cancellation stops recognition without flushing the pending input.
public protocol MinutesStreamingTranscriber: Transcriber {
    /// Some recognizers need a new stream at a confirmed acoustic pause
    /// because they do not reliably finalize phrases while input stays open.
    var needsQuietRotation: Bool { get }

    /// Whether final short phrases require acoustic evidence from the original recording.
    var filtersQuietShortPhrases: Bool { get }

    func transcribeMinutes(
        _ input: AsyncStream<AudioClip>, language: String?,
        onUpdate: @escaping @MainActor @Sendable (MinutesStreamingUpdate) -> Void
    ) async throws
}

extension MinutesStreamingTranscriber {
    public var needsQuietRotation: Bool { false }
    public var filtersQuietShortPhrases: Bool { false }
}
