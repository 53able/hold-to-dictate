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
