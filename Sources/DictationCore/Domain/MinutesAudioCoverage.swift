/// A conservative check for audio custody. Energy in an uncovered area keeps
/// the source audio available for recovery. It does not establish speech.
public enum MinutesAudioCoverage {
    private static let frameSize = 480

    public static func uncoveredSound(in inspected: Range<Int>, windows: [ContinuousAudioWindow],
                               covered: [Range<Int>]) -> [ContinuousAudioWindow] {
        var gaps: [ContinuousAudioWindow] = []
        var next = inspected.lowerBound
        for range in covered.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard next < inspected.upperBound else { break }
            if range.upperBound <= next { continue }
            let gapEnd = min(inspected.upperBound, range.lowerBound)
            if next < gapEnd, let gap = sound(in: next..<gapEnd, windows: windows) { gaps.append(gap) }
            next = max(next, min(inspected.upperBound, range.upperBound))
        }
        if next < inspected.upperBound, let gap = sound(in: next..<inspected.upperBound, windows: windows) { gaps.append(gap) }
        return gaps
    }

    public static func excluding(_ disputed: [Range<Int>], from aligned: [Range<Int>]) -> [Range<Int>] {
        aligned.flatMap { alignedRange in
            var remaining = alignedRange
            var coverage: [Range<Int>] = []
            for range in disputed where range.overlaps(remaining) {
                if remaining.lowerBound < range.lowerBound {
                    coverage.append(remaining.lowerBound..<range.lowerBound)
                }
                remaining = min(remaining.upperBound, range.upperBound)..<remaining.upperBound
            }
            if !remaining.isEmpty { coverage.append(remaining) }
            return coverage
        }
    }

    private static func sound(in range: Range<Int>, windows: [ContinuousAudioWindow]) -> ContinuousAudioWindow? {
        var samples: [Float] = []
        for window in windows where window.audioRange.overlaps(range) {
            let start = max(range.lowerBound, window.audioRange.lowerBound) - window.audioRange.lowerBound
            let end = min(range.upperBound, window.audioRange.upperBound) - window.audioRange.lowerBound
            samples.append(contentsOf: window.clip.samples[start..<end])
        }
        // The recognizer may advance in steps shorter than the speech gate.
        // Keep a gap if even one frame or partial frame reaches the noise floor.
        let threshold = SpeechGate.silenceRMSThreshold
        let containsEnergy = stride(from: 0, to: samples.count, by: frameSize).contains { start in
            let frame = samples[start..<min(start + frameSize, samples.count)]
            let power = frame.reduce(Float(0)) { $0 + $1 * $1 } / Float(frame.count)
            return power >= threshold * threshold
        }
        return containsEnergy ? ContinuousAudioWindow(audioRange: range, clip: AudioClip(samples: samples)) : nil
    }
}
