import XCTest
@testable import DictationCore

final class CorrectionUseCaseTests: XCTestCase {
    private var unreadable = false
    private var added: [[DictionaryEntry]] = []
    private var addResult = 0

    private func makeUseCase() -> CorrectionUseCase {
        CorrectionUseCase(
            isDictionaryUnreadable: { self.unreadable },
            add: { self.added.append($0); return self.addResult }
        )
    }

    func testUnreadableDictionaryIsCheckedBeforePreviousInput() {
        unreadable = true
        XCTAssertEqual(makeUseCase().begin(lastInsertedText: nil), .stop(.dictionaryUnreadable))
        XCTAssertEqual(makeUseCase().begin(lastInsertedText: "多田野"), .stop(.dictionaryUnreadable))
    }

    func testNoPreviousInput() {
        XCTAssertEqual(makeUseCase().begin(lastInsertedText: nil), .stop(.noPreviousInput))
    }

    func testProceedsWithOriginal() {
        XCTAssertEqual(makeUseCase().begin(lastInsertedText: "多田野です"), .proceed(original: "多田野です"))
    }

    func testUnchangedAfterTrimming() {
        XCTAssertEqual(makeUseCase().submit(original: "多田野です", corrected: "  多田野です\n"), .unchanged)
        XCTAssertTrue(added.isEmpty)
    }

    func testNothingReplaceable() {
        XCTAssertEqual(makeUseCase().submit(original: "今日は晴れ", corrected: "今日は晴れです"), .nothingReplaceable)
        XCTAssertTrue(added.isEmpty)
    }

    func testRegisteredAddsPairsAndSummarizes() {
        addResult = 2
        let outcome = makeUseCase().submit(original: "多田野さんがぎっとはぶを使う", corrected: " 只野さんがGitHubを使う ")
        let pairs = CorrectionRules.extractPairs(original: "多田野さんがぎっとはぶを使う", corrected: "只野さんがGitHubを使う")
        XCTAssertEqual(added, [pairs])
        let summary = pairs.map { "\($0.wrong)→\($0.right)" }.joined(separator: "、")
        XCTAssertEqual(outcome, .registered(added: 2, summary: summary))
    }

    func testSummaryListsAtMostThreePairs() {
        let original = (1...5).map { "語\($0)あ" }.joined(separator: "ほげほげほげほげほげ")
        let corrected = (1...5).map { "誤\($0)い" }.joined(separator: "ほげほげほげほげほげ")
        let pairs = CorrectionRules.extractPairs(original: original, corrected: corrected)
        XCTAssertGreaterThan(pairs.count, 3)
        guard case .registered(_, let summary) = makeUseCase().submit(original: original, corrected: corrected) else {
            return XCTFail("expected registered")
        }
        XCTAssertEqual(summary, pairs.prefix(3).map { "\($0.wrong)→\($0.right)" }.joined(separator: "、"))
        XCTAssertEqual(added.first?.count, pairs.count)  // every pair is added, only the summary is cut
    }
}
