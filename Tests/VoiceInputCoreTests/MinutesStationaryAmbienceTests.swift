import XCTest
import DictationCore
@testable import VoiceInputCore

final class MinutesStationaryAmbienceTests: XCTestCase {
    func testMismatchedCadenceKeepsStationaryEvidenceAcrossWindowBoundaries() {
        var evidence = MinutesStationaryAmbience()
        let start = 137
        let eligible = start..<(start + 48_000)
        let ranges = (0..<12).flatMap { index in
            let begin = start + index * 4_000
            return evidence.observe(window(begin..<(begin + 4_000)), eligible: eligible)
        }
        XCTAssertEqual(ranges.first?.lowerBound, start + 15_680)
        XCTAssertEqual(ranges.last?.upperBound, eligible.upperBound)
        XCTAssertEqual(ranges.reduce(0) { $0 + $1.count }, 48_000 - 15_680)
        XCTAssertTrue(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
    }

    func testIneligibleFragmentVetoesWholeFrameAcrossWindows() {
        var evidence = MinutesStationaryAmbience()
        _ = evidence.observe(window(0..<16_000), eligible: 0..<16_000)
        XCTAssertTrue(evidence.observe(window(16_000..<16_100), eligible: nil).isEmpty)
        XCTAssertEqual(evidence.observe(window(16_100..<16_650), eligible: 16_100..<16_650),
                       [16_320..<16_640])
    }

    private func window(_ range: Range<Int>) -> ContinuousAudioWindow {
        .init(audioRange: range, clip: AudioClip(samples: range.map { Float(0.08 * sin(Double($0) * .pi / 20)) }))
    }
}
