import Foundation

/// Recorded audio: 16 kHz, mono, Float32 samples in [-1, 1].
public struct AudioClip: Sendable {
    public let samples: [Float]
    public let sampleRate: Double  // always 16_000
    public var duration: TimeInterval { Double(samples.count) / sampleRate }
    public init(samples: [Float], sampleRate: Double = 16_000) {
        self.samples = samples
        self.sampleRate = sampleRate
    }
}

/// Speech-to-text. Implementations: WhisperKitTranscriber (default). Cloud variants may follow.
public protocol Transcriber: Sendable {
    /// Load models etc. Safe to call repeatedly.
    func prepare() async throws
    func transcribe(_ clip: AudioClip, language: String?) async throws -> String
}

/// Text cleanup (filler removal, punctuation). Must never throw away the input:
/// callers fall back to the raw text on error/timeout.
public protocol Cleaner: Sendable {
    func clean(_ text: String) async throws -> String
    /// Called just before the transcription whose result will be cleaned, so a model-backed
    /// cleaner can warm up while the speech is being recognized. Must return quickly.
    func prepare()
}

extension Cleaner {
    public func prepare() {}
}

/// Inserts text into the frontmost app.
public enum InsertOutcome: Sendable, Equatable {
    case pasted
    /// Paste was not possible (e.g. Secure Input). Text was left on the clipboard.
    case leftOnClipboard(reason: String)
}

public protocol TextInserter: Sendable {
    func insert(_ text: String) async -> InsertOutcome
}

/// Push-to-talk events delivered on the main actor.
public enum HotkeyEvent: Sendable { case pressed, released }

/// Permission state shown in the menu.
public enum PermissionKind: String, CaseIterable, Sendable {
    case microphone, accessibility, inputMonitoring
}
public enum PermissionStatus: Sendable, Equatable { case granted, denied, notDetermined }

/// One JSONL record per dictation. Written by Metrics.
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
