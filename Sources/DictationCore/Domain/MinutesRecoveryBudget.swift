/// Bounds original PCM retained in memory during a local minutes recording.
/// Bounded in-flight audio remains available for recovery after stopping.
public struct MinutesRecoveryBudget {
    static let retainedByteLimit = 96 * 1_024 * 1_024
    public static let unrecognizedSampleLimit = 120 * 16_000

    private(set) var retainedSampleCount = 0
    private var unrecognizedSinceAlignment = 0

    public init() {}

    /// Gaps and finalized aligned speech are disjoint, ordered source ranges.
    /// A final result can separate two gaps in one update. Check the earlier
    /// gap before resetting the counter. Retain all gaps or leave custody with
    /// the caller so the stop path can recover the original input once.
    public mutating func admit(gaps: [Range<Int>], alignedSpeech: [Range<Int>]) -> Bool {
        var retained = retainedSampleCount
        var unrecognized = unrecognizedSinceAlignment
        var nextSpeech = 0
        for gap in gaps {
            while nextSpeech < alignedSpeech.count, alignedSpeech[nextSpeech].upperBound <= gap.lowerBound {
                unrecognized = 0
                nextSpeech += 1
            }
            retained += gap.count
            unrecognized += gap.count
            guard retained <= Self.retainedByteLimit / MemoryLayout<Float>.stride,
                  unrecognized <= Self.unrecognizedSampleLimit else { return false }
        }
        retainedSampleCount = retained
        unrecognizedSinceAlignment = nextSpeech < alignedSpeech.count ? 0 : unrecognized
        return true
    }
}
