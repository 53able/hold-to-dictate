import XCTest
@testable import DictationCore
@testable import VoiceInputCore

final class MinutesRecoveryBudgetTests: XCTestCase {
    func testRetainsExactly96MiBAndRejectsTheNextSample() {
        var budget = MinutesRecoveryBudget()
        let sampleLimit = 96 * 1_024 * 1_024 / MemoryLayout<Float>.stride
        let gapSize = 10 * 16_000
        var offset = 0
        while budget.retainedSampleCount < sampleLimit {
            let count = min(gapSize, sampleLimit - budget.retainedSampleCount)
            let end = offset + count
            XCTAssertTrue(budget.admit(gaps: [offset..<end], alignedSpeech: [end..<(end + 1)]))
            offset = end + 1
        }
        XCTAssertFalse(budget.admit(gaps: [offset..<(offset + 1)], alignedSpeech: []))
        XCTAssertEqual(budget.retainedSampleCount, sampleLimit)
    }

    func testAlignmentResetsOnlyAfterEarlierGapsAreAdmitted() {
        var budget = MinutesRecoveryBudget()
        let limit = 120 * 16_000
        XCTAssertTrue(budget.admit(gaps: [0..<(limit - 1)], alignedSpeech: []))
        XCTAssertFalse(budget.admit(gaps: [(limit - 1)..<(limit + 1), (limit + 2)..<(limit + 3)],
                                    alignedSpeech: [(limit + 1)..<(limit + 2)]))
        XCTAssertEqual(budget.retainedSampleCount, limit - 1)
        XCTAssertTrue(budget.admit(gaps: [(limit - 1)..<limit, (limit + 1)..<(2 * limit + 1)],
                                   alignedSpeech: [limit..<(limit + 1)]))
        XCTAssertFalse(budget.admit(gaps: [(2 * limit + 1)..<(2 * limit + 2)], alignedSpeech: []))
        XCTAssertEqual(budget.retainedSampleCount, 2 * limit)
    }
}
