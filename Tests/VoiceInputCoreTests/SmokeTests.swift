import XCTest
@testable import DictationCore
@testable import VoiceInputCore

final class SmokeTests: XCTestCase {
    func testAudioClipDuration() {
        XCTAssertEqual(AudioClip(samples: [Float](repeating: 0, count: 16_000)).duration, 1.0, accuracy: 1e-9)
    }
}
