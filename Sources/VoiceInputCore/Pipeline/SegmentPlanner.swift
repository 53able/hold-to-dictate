import Foundation

/// Finds pause boundaries in a growing 16 kHz recording, so finished stretches of speech can be
/// transcribed and cleaned while the key is still held.
///
/// A boundary is reported once the audio since the previous boundary contains speech (at least
/// `WhisperKitTranscriber.minimumActiveFrames` 30 ms frames at or above the shared silence
/// threshold, so a single click is not speech) followed by `pauseDuration` of consecutive silent
/// frames. The boundary lies inside that pause, `tailPadding` after the last speech frame: the
/// speech keeps a short silent tail and the next segment starts with the rest of the pause.
///
/// Only complete frames are judged and the scan is resumable, so feeding a longer snapshot of
/// the same recording never changes a boundary that was already reported.
public struct SegmentPlanner: Sendable {
    /// Scan progress since the last boundary. Start with `Scan()`; `advance` updates it.
    public struct Scan: Sendable, Equatable {
        /// Sample index where the current (not yet closed) segment starts.
        public private(set) var segmentStart: Int
        fileprivate var nextFrame: Int
        fileprivate var activeFrames = 0
        fileprivate var silentFrames = 0
        fileprivate var silenceStart: Int

        public init(segmentStart: Int = 0) {
            self.segmentStart = segmentStart
            self.nextFrame = segmentStart
            self.silenceStart = segmentStart
        }
    }

    public var pauseDuration: TimeInterval
    public var tailPadding: TimeInterval
    /// A pause closes a segment only if the segment is at least this long. Keeps every segment
    /// above the transcriber's 0.3 s minimum so no speech is dropped as "too short".
    public var minimumSegmentDuration: TimeInterval

    static let frameLength = WhisperKitTranscriber.frameLength
    static let sampleRate = Double(SampleBuffer.sampleRate)

    public init(pauseDuration: TimeInterval = 0.6, tailPadding: TimeInterval = 0.2,
                minimumSegmentDuration: TimeInterval = 0.5) {
        self.pauseDuration = pauseDuration
        self.tailPadding = tailPadding
        self.minimumSegmentDuration = minimumSegmentDuration
    }

    /// Scans the complete frames of `samples` not yet seen by `scan`. Returns the next boundary
    /// (a sample index) and restarts `scan` there, or returns nil after consuming every complete
    /// frame. Call repeatedly until nil to collect all boundaries in a snapshot.
    public func advance(_ scan: inout Scan, over samples: [Float]) -> Int? {
        let frame = Self.frameLength
        let pauseFrames = max(1, Int((pauseDuration * Self.sampleRate / Double(frame)).rounded()))
        // Never past the middle of the pause, so the next segment also starts with some silence.
        let padding = min(Int(tailPadding * Self.sampleRate), pauseFrames * frame / 2)
        let minimumLength = Int(minimumSegmentDuration * Self.sampleRate)

        while scan.nextFrame + frame <= samples.count {
            let start = scan.nextFrame
            scan.nextFrame += frame
            if WhisperKitTranscriber.rms(samples[start..<(start + frame)]) >= WhisperKitTranscriber.silenceRMSThreshold {
                scan.activeFrames += 1
                scan.silentFrames = 0
                continue
            }
            if scan.silentFrames == 0 { scan.silenceStart = start }
            scan.silentFrames += 1
            guard scan.activeFrames >= WhisperKitTranscriber.minimumActiveFrames,
                  scan.silentFrames >= pauseFrames else { continue }
            let boundary = scan.silenceStart + padding
            guard boundary - scan.segmentStart >= minimumLength else { continue }
            scan = Scan(segmentStart: boundary)
            return boundary
        }
        return nil
    }

    /// While the open segment holds speech followed by `delay` of silence that has not yet reached
    /// `pauseDuration`, returns the sample index at which this segment would be closed if the pause
    /// went on (the position a boundary would take). Nil otherwise. Lets the pipeline start
    /// processing the segment before the pause is long enough to be certain.
    public func speculativeEnd(_ scan: Scan, delay: TimeInterval) -> Int? {
        let frame = Self.frameLength
        let pauseFrames = max(1, Int((pauseDuration * Self.sampleRate / Double(frame)).rounded()))
        let delayFrames = max(1, Int((delay * Self.sampleRate / Double(frame)).rounded()))
        let padding = min(Int(tailPadding * Self.sampleRate), pauseFrames * frame / 2)
        guard scan.activeFrames >= WhisperKitTranscriber.minimumActiveFrames,
              scan.silentFrames >= delayFrames, scan.silentFrames < pauseFrames,
              padding <= scan.silentFrames * frame else { return nil }
        let end = scan.silenceStart + padding
        guard end - scan.segmentStart >= Int(minimumSegmentDuration * Self.sampleRate) else { return nil }
        return end
    }

    /// All boundaries in `samples`, in increasing order.
    public func boundaries(in samples: [Float]) -> [Int] {
        var scan = Scan()
        var result: [Int] = []
        while let boundary = advance(&scan, over: samples) { result.append(boundary) }
        return result
    }
}
