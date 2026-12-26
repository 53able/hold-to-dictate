/// Tells whether a clip has held audible speech. Separate clicks do not add up to speech.
public struct MinutesAudibleOnset {
    private static let minimumSamples = 1_440 // 90 ms at 16 kHz
    private static let bridgeSamples = 4_800

    public private(set) var isConfirmed = false
    private var audibleSamples = 0
    private var quietSamples = 0

    public init() {}

    public mutating func observe<C: Collection>(_ frame: C) where C.Element == Float {
        guard !isConfirmed else { return }
        if SpeechGate.rms(frame) >= SpeechGate.audibleRMSThreshold {
            audibleSamples += frame.count
            quietSamples = 0
            isConfirmed = audibleSamples >= Self.minimumSamples
        } else {
            quietSamples += frame.count
            if quietSamples > Self.bridgeSamples { audibleSamples = 0 }
        }
    }
}

/// Finds the parts of unrecognized audio that may be speech, for pause decisions
/// only. Room noise and brief sounds such as clicks are left out. State carries
/// over adjacent gaps, so how a recognizer divides the audio does not matter.
public struct MinutesAudibleSound {
    /// 30 ms at 16 kHz, aligned to the start of the recording.
    private static let frameSize = 480
    private static let minimumFrames = 3
    /// Dips up to 300 ms belong to the same sound.
    private static let bridgeSamples = 4_800

    private var nextOffset = 0
    private var framePower: Float = 0
    private var sound: Range<Int>?
    private var soundFrames = 0

    public init() {}

    /// Windows arrive in recording order, with recognized or silent audio left out between them.
    /// A returned range can repeat or extend an earlier one.
    public mutating func observe(_ window: ContinuousAudioWindow) -> [Range<Int>] {
        if window.audioRange.lowerBound != nextOffset { framePower = 0 }
        nextOffset = window.audioRange.upperBound
        var audible: [Range<Int>] = []
        var start = window.audioRange.lowerBound
        while start < window.audioRange.upperBound {
            let frameStart = start - start % Self.frameSize
            let end = min(frameStart + Self.frameSize, window.audioRange.upperBound)
            let origin = window.audioRange.lowerBound
            for sample in window.clip.samples[(start - origin)..<(end - origin)] { framePower += sample * sample }
            // A partial frame counts against the full frame length, so a few loud samples are not a sound.
            let isLoud = framePower / Float(Self.frameSize) >= SpeechGate.audibleRMSThreshold * SpeechGate.audibleRMSThreshold
            if isLoud, let range = extendSound(with: frameStart..<end) {
                if let last = audible.last, last.lowerBound == range.lowerBound { audible.removeLast() }
                audible.append(range)
            }
            if end == frameStart + Self.frameSize { framePower = 0 }
            start = end
        }
        return audible
    }

    private mutating func extendSound(with frame: Range<Int>) -> Range<Int>? {
        if let current = sound, frame.lowerBound - current.upperBound <= Self.bridgeSamples {
            // The same frame can continue in the next window.
            if frame.lowerBound >= current.upperBound { soundFrames += 1 }
            sound = current.lowerBound..<max(current.upperBound, frame.upperBound)
        } else {
            sound = frame
            soundFrames = 1
        }
        return soundFrames >= Self.minimumFrames ? sound : nil
    }
}
