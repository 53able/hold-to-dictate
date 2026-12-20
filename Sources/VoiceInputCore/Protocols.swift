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
    public var recordStopToTranscribedMs: Double?
    public var cleanupMs: Double?
    public var insertMs: Double?
    public var releaseToOutputMs: Double?
    public var outcome: String          // "pasted" | "leftOnClipboard:<reason>" | "error:<message>"
    public var cleanerUsed: Bool
    public var cleanerFellBack: Bool
    public var charCount: Int
    public init(timestamp: Date = Date(), audioSeconds: Double = 0,
                recordStopToTranscribedMs: Double? = nil, cleanupMs: Double? = nil,
                insertMs: Double? = nil, releaseToOutputMs: Double? = nil,
                outcome: String = "", cleanerUsed: Bool = false,
                cleanerFellBack: Bool = false, charCount: Int = 0) {
        self.timestamp = timestamp; self.audioSeconds = audioSeconds
        self.recordStopToTranscribedMs = recordStopToTranscribedMs
        self.cleanupMs = cleanupMs; self.insertMs = insertMs
        self.releaseToOutputMs = releaseToOutputMs; self.outcome = outcome
        self.cleanerUsed = cleanerUsed; self.cleanerFellBack = cleanerFellBack
        self.charCount = charCount
    }
}
