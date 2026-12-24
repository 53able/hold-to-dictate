import XCTest
@testable import VoiceInputCore

final class ContinuousRecorderTests: XCTestCase {
    func testWatchdogUsesCallbackProgressIncludingSilentPCM() {
        let start = ContinuousClock().now
        var progress = ContinuousInputProgress()
        XCTAssertFalse(progress.isStalled(at: start))
        progress.received(at: start)
        XCTAssertFalse(progress.isStalled(at: start + .milliseconds(2_999)))
        progress.received(at: start + .seconds(2))
        XCTAssertFalse(progress.isStalled(at: start + .seconds(4)))
        XCTAssertTrue(progress.isStalled(at: start + .seconds(5)))
    }

    func testDrainingSupportsMoreThanTwoMinutesWithContiguousRanges() throws {
        var buffer = ContinuousAudioBuffer(sampleLimit: 30 * 16_000)
        for second in 0..<121 {
            XCTAssertFalse(buffer.append([Float](repeating: Float(second), count: 16_000)))
            let window = try XCTUnwrap(buffer.drain(maxSamples: 16_000))
            XCTAssertEqual(window.audioRange, (second * 16_000)..<((second + 1) * 16_000))
            XCTAssertEqual(window.clip.samples, [Float](repeating: Float(second), count: 16_000))
        }
        XCTAssertNil(buffer.drain(maxSamples: 16_000))
    }

    func testSixtyMinuteStreamDrainsEverySampleWithoutAccumulatingBacklog() throws {
        var buffer = ContinuousAudioBuffer(sampleLimit: 30 * 16_000)
        var input = [Float](repeating: 0.08, count: 16_000)
        var nextOffset = 0
        for second in 0..<3_600 {
            let marker = Float(second % 100) / 100
            input[0] = marker
            input[input.count - 1] = -marker
            XCTAssertFalse(buffer.append(input))

            let first = try XCTUnwrap(buffer.drain(maxSamples: 8_000))
            let second = try XCTUnwrap(buffer.drain(maxSamples: 8_000))
            XCTAssertEqual(first.audioRange, nextOffset..<(nextOffset + 8_000))
            XCTAssertEqual(second.audioRange, (nextOffset + 8_000)..<(nextOffset + 16_000))
            XCTAssertEqual(first.clip.samples.count, 8_000)
            XCTAssertEqual(second.clip.samples.count, 8_000)
            XCTAssertEqual(first.clip.samples.first, marker)
            XCTAssertEqual(second.clip.samples.last, -marker)
            nextOffset = second.audioRange.upperBound
        }
        XCTAssertEqual(nextOffset, 57_600_000)
        XCTAssertFalse(buffer.capacityReached)
        XCTAssertNil(buffer.drain(maxSamples: 16_000))
    }

    func testOverloadKeepsAdmittedPrefixAndSealsEvenAfterPartialDrain() throws {
        var buffer = ContinuousAudioBuffer(sampleLimit: 5)
        XCTAssertFalse(buffer.append([0, 1, 2, 3]))
        let first = try XCTUnwrap(buffer.drain(maxSamples: 2))
        XCTAssertEqual(first.audioRange, 0..<2)
        XCTAssertEqual(first.clip.samples, [0, 1])
        XCTAssertTrue(buffer.append([4, 5, 6, 7]))

        let middle = try XCTUnwrap(buffer.drain(maxSamples: 3))
        XCTAssertEqual(middle.audioRange, 2..<5)
        XCTAssertEqual(middle.clip.samples, [2, 3, 4])
        XCTAssertFalse(buffer.append([8, 9]))

        let final = try XCTUnwrap(buffer.drain(maxSamples: 3))
        XCTAssertEqual(final.audioRange, 5..<7)
        XCTAssertEqual(final.clip.samples, [5, 6])
        XCTAssertNil(buffer.drain(maxSamples: 3))
    }

    func testActivityPeekDoesNotAdvanceOrderedRecognitionDrain() throws {
        var buffer = ContinuousAudioBuffer(sampleLimit: 5)
        XCTAssertFalse(buffer.append([0, 1, 2, 3]))
        let activity = try XCTUnwrap(buffer.peek(from: 1, maxSamples: 2))
        XCTAssertEqual(activity.audioRange, 1..<3)
        XCTAssertEqual(activity.clip.samples, [1, 2])
        let recognition = try XCTUnwrap(buffer.drain(maxSamples: 2))
        XCTAssertEqual(recognition.audioRange, 0..<2)
        XCTAssertEqual(recognition.clip.samples, [0, 1])
        XCTAssertNil(buffer.peek(from: 1, maxSamples: 2))
        XCTAssertEqual(buffer.peek(from: 2, maxSamples: 4)?.clip.samples, [2, 3])
    }

    func testCompactionPreservesAllPendingAudioAndAbsoluteOffsets() throws {
        var buffer = ContinuousAudioBuffer(sampleLimit: 32_000)
        let prefix = (0..<24_000).map(Float.init)
        XCTAssertFalse(buffer.append(prefix))
        let first = try XCTUnwrap(buffer.drain(maxSamples: 16_000))
        XCTAssertEqual(first.audioRange, 0..<16_000)
        XCTAssertEqual(first.clip.samples, Array(prefix.prefix(16_000)))
        XCTAssertFalse(buffer.append([24_000, 24_001]))
        let rest = try XCTUnwrap(buffer.drain(maxSamples: 32_000))
        XCTAssertEqual(rest.audioRange, 16_000..<24_002)
        XCTAssertEqual(rest.clip.samples, Array(prefix.suffix(8_000)) + [24_000, 24_001])
    }

    func testProtectionBeforeStartCancelsReservationWithoutAcquiringMicrophone() {
        let recorder = ContinuousRecorder()
        let id = UUID()
        recorder.sealForProtection(id: id)
        XCTAssertThrowsError(try recorder.start(id: id))
        XCTAssertNil(recorder.status(id: id))
        XCTAssertNil(recorder.drain(id: id, maxSamples: 16_000))
    }

    func testUnusedIDNeverDrainsOrReportsCaptureAfterStop() {
        let recorder = ContinuousRecorder()
        let id = UUID()
        recorder.stop(id: id, protected: true)
        XCTAssertNil(recorder.status(id: id))
        XCTAssertNil(recorder.drain(id: id, maxSamples: 16_000))
    }
}
