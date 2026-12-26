import Foundation

/// Engine-independent silence gate: decides whether 16 kHz audio contains speech, judged per
/// 30 ms frame. Shared by the transcriber (skip silent clips) and `SegmentPlanner` (find pauses).
public enum SpeechGate {
    /// A 30 ms frame with RMS below this is treated as silent. Conservative: speech is typically
    /// 0.02-0.1 and quiet room noise 0.001-0.005, so only near-digital silence is skipped.
    public static let silenceRMSThreshold: Float = 0.002
    /// Room noise measured on a built-in microphone stays below this. A frame at or above it is
    /// loud enough to be speech. Use it only where missing a very quiet voice loses no audio.
    public static let audibleRMSThreshold: Float = 0.005
    /// Frame length for the gate (30 ms at 16 kHz).
    static let frameLength = 480
    /// Speech needs at least this many frames (90 ms) above the threshold; one click is not speech.
    static let minimumActiveFrames = 3

    /// Generic so callers can pass a frame slice without copying it into a new array.
    static func rms<C: Collection>(_ samples: C) -> Float where C.Element == Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return (sum / Float(samples.count)).squareRoot()
    }

    /// A short recognition result needs evidence from complete audible frames.
    public static func hasAudibleSpeech(_ samples: [Float]) -> Bool {
        var active = 0
        for frame in 0..<(samples.count / frameLength) {
            let start = frame * frameLength
            if rms(samples[start..<(start + frameLength)]) >= audibleRMSThreshold {
                active += 1
                if active == minimumActiveFrames { return true }
            }
        }
        return false
    }

    /// Judged per 30 ms frame, not over the whole clip: a long hold with only a second of quiet
    /// speech has a tiny whole-clip RMS but still contains speech frames.
    public static func isSilent(_ samples: [Float], threshold: Float = silenceRMSThreshold) -> Bool {
        var active = 0
        var start = 0
        while start < samples.count {
            let end = min(start + frameLength, samples.count)
            if rms(Array(samples[start..<end])) >= threshold {
                active += 1
                if active >= minimumActiveFrames { return false }
            }
            start = end
        }
        return true
    }
}
