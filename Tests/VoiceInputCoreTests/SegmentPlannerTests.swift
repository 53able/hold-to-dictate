import XCTest
@testable import DictationCore
@testable import VoiceInputCore

final class SegmentPlannerTests: XCTestCase {
    private let planner = SegmentPlanner()

    private func speech(_ seconds: Double, _ amplitude: Float = 0.05) -> [Float] {
        [Float](repeating: amplitude, count: Int(seconds * 16_000))
    }
    private func silence(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * 16_000))
    }

    func testSilenceOnlyHasNoBoundary() {
        XCTAssertEqual(planner.boundaries(in: silence(3)), [])
    }

    func testSpeechOnlyHasNoBoundary() {
        XCTAssertEqual(planner.boundaries(in: speech(3)), [])
    }

    func testPauseAfterSpeechSplitsInsideThePause() {
        let samples = speech(1) + silence(0.8) + speech(1)
        let boundaries = planner.boundaries(in: samples)
        XCTAssertEqual(boundaries.count, 1)
        let b = boundaries[0]
        // About 0.2 s after the speech ends (frame-aligned), well before the next speech.
        XCTAssertGreaterThanOrEqual(b, 16_000 + 3_000)
        XCTAssertLessThanOrEqual(b, 16_000 + 4_000)
    }

    func testShortPauseDoesNotSplit() {
        let samples = speech(1) + silence(0.3) + speech(1) + silence(0.3)
        XCTAssertEqual(planner.boundaries(in: samples), [])
    }

    func testSingleClickFrameIsNotSpeech() {
        let click = [Float](repeating: 0.5, count: 480)
        XCTAssertEqual(planner.boundaries(in: silence(0.5) + click + silence(2)), [])
    }

    func testBoundariesIncreaseAndGrowingSnapshotsAgree() {
        var samples: [Float] = []
        for i in 0..<4 { samples += speech(0.8 + Double(i) * 0.1) + silence(0.7) }
        let oneShot = planner.boundaries(in: samples)
        XCTAssertEqual(oneShot.count, 4)
        XCTAssertEqual(oneShot, oneShot.sorted())
        XCTAssertEqual(Set(oneShot).count, oneShot.count)

        // Fed in 100 ms snapshots, as the pipeline monitor does: same boundaries.
        var scan = SegmentPlanner.Scan()
        var incremental: [Int] = []
        var end = 0
        while end < samples.count {
            end = min(samples.count, end + 1_600)
            let snapshot = Array(samples[0..<end])
            while let b = planner.advance(&scan, over: snapshot) { incremental.append(b) }
        }
        XCTAssertEqual(incremental, oneShot)
    }

    // MARK: - speculativeEnd

    private func scanned(_ samples: [Float]) -> SegmentPlanner.Scan {
        var scan = SegmentPlanner.Scan()
        _ = planner.advance(&scan, over: samples)
        return scan
    }

    func testSpeculativeEndIsNilWithoutSpeech() {
        XCTAssertNil(planner.speculativeEnd(scanned(silence(1)), delay: 0.25))
    }

    func testSpeculativeEndIsNilBeforeTheDelay() {
        XCTAssertNil(planner.speculativeEnd(scanned(speech(1) + silence(0.1)), delay: 0.25))
    }

    func testSpeculativeEndEqualsTheBoundaryTheLongPauseWouldProduce() throws {
        let boundary = try XCTUnwrap(planner.boundaries(in: speech(1) + silence(0.8) + speech(1)).first)
        let end = planner.speculativeEnd(scanned(speech(1) + silence(0.3)), delay: 0.25)
        XCTAssertEqual(end, boundary)
        XCTAssertEqual(planner.speculativeEnd(scanned(speech(1) + silence(0.5)), delay: 0.25), boundary)
    }

    func testSpeculativeEndIsNilOnceTheBoundaryIsReachedOrSpeechResumes() {
        XCTAssertNil(planner.speculativeEnd(scanned(speech(1) + silence(0.8)), delay: 0.25), "a real boundary took over")
        XCTAssertNil(planner.speculativeEnd(scanned(speech(1) + silence(0.3) + speech(0.2)), delay: 0.25))
    }

    func testSpeculativeEndRespectsTheMinimumSegmentLength() {
        XCTAssertNil(planner.speculativeEnd(scanned(speech(0.25) + silence(0.3)), delay: 0.25))
    }
}
