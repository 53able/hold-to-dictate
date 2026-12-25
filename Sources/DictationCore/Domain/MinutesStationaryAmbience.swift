/// Corroborates a non-speech classification with a sustained, stationary
/// waveform. A short burst or a change in energy or crossing rate withdraws
/// evidence immediately. Typing and speech on top of a steady background can
/// therefore remain recoverable.
public struct MinutesStationaryAmbience {
    // 20 ms frames at the recorder's 16 kHz sample rate.
    private static let frameSize = 320
    private static let framesPerSecond = 50
    private struct Frame {
        var power: Float
        var crossings: Int
    }

    private var frames: [Frame] = []
    private var pending = Frame(power: 0, crossings: 0)
    private var pendingCount = 0
    private var previous: Float = 0
    private var pendingIsEligible = true
    private var nextOffset: Int?

    public init() {}

    /// Certify complete frames using source offsets. A frame can straddle
    /// drain windows. Each fragment needs independent non-speech evidence.
    public mutating func observe(_ window: ContinuousAudioWindow, eligible: Range<Int>?) -> [Range<Int>] {
        if nextOffset != window.audioRange.lowerBound { self = Self() }
        nextOffset = window.audioRange.upperBound
        var corroborated: [Range<Int>] = []
        var start = window.audioRange.lowerBound
        while start < window.audioRange.upperBound {
            let count = min(Self.frameSize - pendingCount, window.audioRange.upperBound - start)
            let end = start + count
            let localStart = start - window.audioRange.lowerBound
            let samples = window.clip.samples[localStart..<(localStart + count)]
            pendingIsEligible = pendingIsEligible &&
                eligible?.contains(start) == true && eligible?.contains(end - 1) == true
            for sample in samples {
                pending.power += sample * sample
                if (sample < 0) != (previous < 0) { pending.crossings += 1 }
                previous = sample
            }
            pendingCount += count
            if pendingCount == Self.frameSize {
                frames.append(pending)
                if frames.count > Self.framesPerSecond { frames.removeFirst() }
                if pendingIsEligible, isStationary {
                    let frameStart = end - Self.frameSize
                    if let last = corroborated.last, last.upperBound == frameStart {
                        corroborated[corroborated.count - 1] = last.lowerBound..<end
                    } else {
                        corroborated.append(frameStart..<end)
                    }
                }
                pending = Frame(power: 0, crossings: 0)
                pendingCount = 0
                pendingIsEligible = true
            }
            start = end
        }
        return corroborated
    }

    private var isStationary: Bool {
        guard frames.count == Self.framesPerSecond, let first = frames.first else { return false }
        var minPower = first.power
        var maxPower = first.power
        var minCrossings = first.crossings
        var maxCrossings = first.crossings
        for frame in frames.dropFirst() {
            minPower = min(minPower, frame.power)
            maxPower = max(maxPower, frame.power)
            minCrossings = min(minCrossings, frame.crossings)
            maxCrossings = max(maxCrossings, frame.crossings)
        }
        // No more than a 2× RMS swing or 0.2 swing in crossing rate.
        return minPower > 0 && minCrossings > 0 &&
            maxPower <= 4 * minPower && maxCrossings - minCrossings <= Self.frameSize / 5
    }
}
