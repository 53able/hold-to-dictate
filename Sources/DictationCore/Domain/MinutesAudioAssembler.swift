/// Forms whole clips for recognizers that return text without audio timestamps.
/// Audio-drain windows are transport, so a window does not end a recognition clip.
public struct MinutesAudioAssembler {
    public enum Event {
        case utterance(ContinuousAudioWindow, speech: Range<Int>, masked: [Range<Int>])
        case skipped(ContinuousAudioWindow)
        case waiting
        case unresolved
    }

    public init() {}

    // The recognition boundary is independent of the formatting thresholds.
    private static let frameSize = 480
    private static let normalQuietFrames = 10
    private static let lateQuietFrames = 8
    private static let lateBoundaryStart = 15 * 16_000
    private static let minimumVoicedFrames = 3
    public static let sampleLimit = 320_000

    private var samples: [Float] = []
    private var confirmedQuietRanges: [Range<Int>] = []
    private var origin = 0
    private var scan = 0
    private var firstVoiced: Int?
    private var lastVoiced = 0
    private var voicedFrames = 0
    private var onset = MinutesAudibleOnset()
    private var quietFrames = 0

    // Loosen only the acoustic split point as the 20-second limit approaches.
    // The onset, recovery and semantic confirmation gates remain independent.
    // Once a clip holds audible speech, room noise after it is a pause.
    public static func boundaryThreshold(after samples: Int, heardSpeech: Bool = false) -> Float {
        if samples >= 12 * 16_000 { return 0.009 }
        if samples >= 6 * 16_000 || heardSpeech {
            return SpeechGate.audibleRMSThreshold
        }
        return SpeechGate.silenceRMSThreshold
    }

    public var availableRoom: Int { Self.sampleLimit - samples.count }
    public var isEmpty: Bool { samples.isEmpty }

    public mutating func append(_ window: ContinuousAudioWindow, confirmedQuiet: Bool = false) {
        precondition(window.audioRange.lowerBound == origin + samples.count)
        precondition(window.clip.samples.count <= availableRoom)
        samples.append(contentsOf: window.clip.samples)
        if confirmedQuiet {
            // Use classifier evidence to find a boundary without rewriting
            // samples exported after an interrupted or unsuccessful analysis.
            if let previous = confirmedQuietRanges.last, previous.upperBound == window.audioRange.lowerBound {
                confirmedQuietRanges[confirmedQuietRanges.count - 1] = previous.lowerBound..<window.audioRange.upperBound
            } else {
                confirmedQuietRanges.append(window.audioRange)
            }
        }
    }

    public mutating func next(final: Bool) -> Event {
        while scan < samples.count {
            let end = min(scan + Self.frameSize, samples.count)
            guard final || end - scan == Self.frameSize else { break }
            let frame = samples[scan..<end]
            let threshold = Self.boundaryThreshold(after: scan - (firstVoiced ?? scan),
                                                   heardSpeech: onset.isConfirmed)
            let knownQuiet = confirmedQuietRanges.contains {
                $0.lowerBound <= origin + scan && $0.upperBound >= origin + end
            }
            if !knownQuiet && Self.looksVoiced(frame, threshold: threshold) {
                firstVoiced = firstVoiced ?? scan
                lastVoiced = end
                voicedFrames += 1
                quietFrames = 0
            } else {
                quietFrames += 1
            }
            onset.observe(frame)
            scan = end
            if let firstVoiced {
                // Accept a slightly shorter acoustic pause near capacity.
                // Keep the pause's original samples in the recognition clip.
                let requiredQuietFrames = scan - firstVoiced >= Self.lateBoundaryStart
                    ? Self.lateQuietFrames : Self.normalQuietFrames
                guard quietFrames >= requiredQuietFrames else { continue }
                if voicedFrames >= Self.minimumVoicedFrames {
                    return takeUtterance(firstVoiced: firstVoiced, through: scan)
                }
                // Keep scanning for a usable recognition boundary. A short
                // isolated sound still needs a custody check before removal.
                self.firstVoiced = nil
                voicedFrames = 0
                onset = MinutesAudibleOnset()
            }
        }

        if final {
            if let firstVoiced, voicedFrames >= Self.minimumVoicedFrames {
                return takeUtterance(firstVoiced: firstVoiced, through: scan)
            }
            if scan > 0 {
                return takeSkipped(through: scan)
            }
        } else if firstVoiced == nil {
            let prefix = max(0, scan - Self.frameSize * Self.minimumVoicedFrames)
            if prefix > 0 {
                return takeSkipped(through: prefix)
            }
        }

        guard samples.count >= Self.sampleLimit else { return .waiting }
        guard let firstVoiced, voicedFrames >= Self.minimumVoicedFrames,
              let pause = earlierPause(after: firstVoiced) else { return .unresolved }

        // Keep the entire prefix, including the pause, and leave the raw
        // continuation queued. The split only changes the recognition window.
        let window = makeWindow(0..<pause.upperBound)
        let speech = (origin + firstVoiced)..<(origin + pause.lowerBound)
        let masked = confirmedQuietRanges.filter { $0.overlaps(window.audioRange) }
        discard(pause.upperBound)
        return .utterance(window, speech: speech, masked: masked)
    }

    public mutating func takeUnresolved() -> ContinuousAudioWindow? {
        guard !samples.isEmpty else { return nil }
        let window = makeWindow(0..<samples.count)
        discard(samples.count)
        return window
    }

    private mutating func takeUtterance(firstVoiced: Int, through end: Int) -> Event {
        let start = max(0, firstVoiced - Self.frameSize * Self.minimumVoicedFrames)
        if start > 0 { return takeSkipped(through: start) }
        let speech = (origin + firstVoiced)..<(origin + lastVoiced)
        let window = makeWindow(0..<end)
        let masked = confirmedQuietRanges.filter { $0.overlaps(window.audioRange) }
        discard(end)
        return .utterance(window, speech: speech, masked: masked)
    }

    private mutating func takeSkipped(through end: Int) -> Event {
        let skipped = makeWindow(0..<end)
        discard(end)
        return .skipped(skipped)
    }

    private func makeWindow(_ offsets: Range<Int>) -> ContinuousAudioWindow {
        ContinuousAudioWindow(audioRange: (origin + offsets.lowerBound)..<(origin + offsets.upperBound),
                              clip: AudioClip(samples: Array(samples[offsets])))
    }

    private mutating func discard(_ count: Int) {
        samples.removeFirst(count)
        origin += count
        confirmedQuietRanges.removeAll { $0.upperBound <= origin }
        scan = 0
        firstVoiced = nil
        lastVoiced = 0
        voicedFrames = 0
        onset = MinutesAudibleOnset()
        quietFrames = 0
    }

    private func earlierPause(after firstVoiced: Int) -> Range<Int>? {
        let frameSize = Self.frameSize
        let pauseFrames = Self.normalQuietFrames
        let firstCandidate = (3 * 16_000 + frameSize - 1) / frameSize
        let powers = stride(from: firstVoiced, through: scan - frameSize, by: frameSize).map { start in
            Self.meanSquare(samples[start..<(start + frameSize)])
        }
        let lastCandidate = powers.count - pauseFrames
        guard firstCandidate <= lastCandidate else { return nil }

        // Use the quietest sustained pause at the existing energy ceilings.
        // The earlier in the clip, the stronger the quiet evidence required.
        var bestStart: Int?
        var lowestPeak = Float.infinity
        for frame in firstCandidate...lastCandidate {
            let elapsedSamples = frame * frameSize
            let threshold: Float = elapsedSamples < 6 * 16_000 ? 0.005 : 0.009
            guard let peak = powers[frame..<(frame + pauseFrames)].max(),
                  peak < threshold * threshold, peak < lowestPeak else { continue }
            lowestPeak = peak
            bestStart = firstVoiced + elapsedSamples
        }
        return bestStart.map { start in start..<(start + pauseFrames * frameSize) }
    }

    private static func looksVoiced(_ frame: ArraySlice<Float>, threshold: Float) -> Bool {
        meanSquare(frame) >= threshold * threshold
    }

    private static func meanSquare(_ frame: ArraySlice<Float>) -> Float {
        frame.reduce(Float(0)) { $0 + $1 * $1 } / Float(frame.count)
    }
}
