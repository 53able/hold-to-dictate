import XCTest
@testable import VoiceInputCore

final class SampleBufferTests: XCTestCase {
    func testAppendWithinCap() {
        var buf = SampleBuffer(maxSamples: 10)
        XCTAssertEqual(buf.append([1, 2, 3]), 3)
        XCTAssertEqual(buf.samples, [1, 2, 3])
        XCTAssertFalse(buf.isFull)
    }

    func testAppendTruncatesAtCap() {
        var buf = SampleBuffer(maxSamples: 4)
        XCTAssertEqual(buf.append([1, 2, 3]), 3)
        XCTAssertEqual(buf.append([4, 5, 6]), 1)
        XCTAssertEqual(buf.samples, [1, 2, 3, 4])
        XCTAssertTrue(buf.isFull)
    }

    func testAppendAfterFullIsNoOp() {
        var buf = SampleBuffer(maxSamples: 2)
        buf.append([1, 2])
        XCTAssertEqual(buf.append([3]), 0)
        XCTAssertEqual(buf.samples, [1, 2])
    }

    func testDefaultCapIs120Seconds() {
        XCTAssertEqual(SampleBuffer().maxSamples, 120 * 16_000)
    }

    func testZeroCap() {
        var buf = SampleBuffer(maxSamples: 0)
        XCTAssertTrue(buf.isFull)
        XCTAssertEqual(buf.append([1]), 0)
        XCTAssertTrue(buf.samples.isEmpty)
    }

    func testDidTruncateIsFalseWhenEverythingFits() {
        var buf = SampleBuffer(maxSamples: 4)
        buf.append([1, 2, 3, 4])
        XCTAssertFalse(buf.didTruncate)
    }

    func testDidTruncateSetWhenAppendIsCut() {
        var buf = SampleBuffer(maxSamples: 4)
        buf.append([1, 2, 3])
        buf.append([4, 5])
        XCTAssertTrue(buf.didTruncate)
    }

    func testDidTruncateSetWhenAppendingToFullBuffer() {
        var buf = SampleBuffer(maxSamples: 2)
        buf.append([1, 2])
        XCTAssertFalse(buf.didTruncate)
        buf.append([3])
        XCTAssertTrue(buf.didTruncate)
    }

    func testMarkTruncated() {
        var buf = SampleBuffer(maxSamples: 2)
        buf.markTruncated()
        XCTAssertTrue(buf.didTruncate)
    }
}
