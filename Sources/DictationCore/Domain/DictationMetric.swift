import Foundation

/// One JSONL record per dictation. Written by the metrics sink.
public struct DictationMetric: Codable, Sendable {
    public var timestamp: Date
    public var audioSeconds: Double
    /// From key release until every segment is transcribed. Transcription finished before the
    /// release is not counted; with incremental processing the serial queue means this includes
    /// waiting for earlier segments' cleanup. Without segments: the transcription time.
    public var recordStopToTranscribedMs: Double?
    /// Time spent after both the release and the last transcription until every segment's
    /// cleanup finished (the cleanup wait the user actually saw). nil when cleanup is off.
    public var cleanupMs: Double?
    public var insertMs: Double?
    /// From key release until the insert completed.
    public var releaseToOutputMs: Double?
    public var outcome: String          // "pasted" | "leftOnClipboard:<reason>" | "error:<message>"
    public var cleanerUsed: Bool
    public var cleanerFellBack: Bool
    public var charCount: Int
    /// Number of segments the final text was built from (1 = the whole clip in one pass).
    /// Optional so lines written before this field existed still decode.
    public var segmentCount: Int?
    /// Segments already finished (transcribed and cleaned) when the key was released.
    public var precomputedSegments: Int?
    public init(timestamp: Date = Date(), audioSeconds: Double = 0,
                recordStopToTranscribedMs: Double? = nil, cleanupMs: Double? = nil,
                insertMs: Double? = nil, releaseToOutputMs: Double? = nil,
                outcome: String = "", cleanerUsed: Bool = false,
                cleanerFellBack: Bool = false, charCount: Int = 0,
                segmentCount: Int? = nil, precomputedSegments: Int? = nil) {
        self.timestamp = timestamp; self.audioSeconds = audioSeconds
        self.recordStopToTranscribedMs = recordStopToTranscribedMs
        self.cleanupMs = cleanupMs; self.insertMs = insertMs
        self.releaseToOutputMs = releaseToOutputMs; self.outcome = outcome
        self.cleanerUsed = cleanerUsed; self.cleanerFellBack = cleanerFellBack
        self.charCount = charCount
        self.segmentCount = segmentCount; self.precomputedSegments = precomputedSegments
    }
}
