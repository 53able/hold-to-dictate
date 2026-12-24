import DictationCore

/// Clip-relative ranges in 16 kHz samples. Text boundaries and audio coverage
/// are independent: one confirmation piece can span several aligned words.
struct MinutesTimedResult: Sendable {
    let pieces: [MinutesConfirmation.Piece]
    let alignedSpeech: [Range<Int>]

    init(pieces: [MinutesConfirmation.Piece], alignedSpeech: [Range<Int>]? = nil) {
        self.pieces = pieces
        self.alignedSpeech = alignedSpeech ?? pieces.map(\.audioRange)
    }
}

protocol MinutesTimedTranscriber: Transcriber {
    func transcribeTimed(_ clip: AudioClip, language: String?) async throws -> [MinutesConfirmation.Piece]
    func transcribeAligned(_ clip: AudioClip, language: String?) async throws -> MinutesTimedResult
}

extension MinutesTimedTranscriber {
    func transcribeAligned(_ clip: AudioClip, language: String?) async throws -> MinutesTimedResult {
        try await MinutesTimedResult(pieces: transcribeTimed(clip, language: language))
    }
}

struct MinutesStreamingUpdate: Sendable {
    /// Nonempty tentative results replace the current tentative phrase. A final
    /// result clears the current tentative phrase even when the piece is nil.
    /// A nil tentative piece only advances the finalized audio frontier.
    let piece: MinutesConfirmation.Piece?
    let isPhraseFinal: Bool
    let revision: Int
    /// The recognizer's finalized audio frontier in session-relative samples.
    let processedThrough: Int?
}

/// A session of contiguous 16 kHz mono clips, starting at sample zero.
/// Cancellation stops recognition without flushing the pending input.
protocol MinutesStreamingTranscriber: Transcriber {
    /// Some recognizers need a new stream at a confirmed acoustic pause
    /// because they do not reliably finalize phrases while input stays open.
    var needsQuietRotation: Bool { get }

    func transcribeMinutes(
        _ input: AsyncStream<AudioClip>, language: String?,
        onUpdate: @escaping @MainActor @Sendable (MinutesStreamingUpdate) -> Void
    ) async throws
}

extension MinutesStreamingTranscriber {
    var needsQuietRotation: Bool { false }
}
