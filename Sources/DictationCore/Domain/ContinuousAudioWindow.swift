/// A contiguous piece of a recording, addressed by its session-relative sample range.
public struct ContinuousAudioWindow: Sendable {
    public let audioRange: Range<Int>
    public let clip: AudioClip

    public init(audioRange: Range<Int>, clip: AudioClip) {
        self.audioRange = audioRange
        self.clip = clip
    }
}
