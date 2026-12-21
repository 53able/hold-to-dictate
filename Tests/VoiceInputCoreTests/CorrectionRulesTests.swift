import XCTest
@testable import DictationCore

final class CorrectionRulesTests: XCTestCase {
    func testExtractsSubstitutionFromCorrection() {
        let pairs = CorrectionRules.extractPairs(original: "多田野さんに連絡します", corrected: "只野さんに連絡します")
        XCTAssertEqual(pairs.count, 1)
        XCTAssertEqual(pairs[0].right.contains("只野"), true)
        XCTAssertEqual(pairs[0].wrong.contains("多田野"), true)
        XCTAssertGreaterThanOrEqual(pairs[0].wrong.count, 2)
    }

    func testPureInsertionOrDeletionIsNotLearned() {
        XCTAssertTrue(CorrectionRules.extractPairs(original: "今日は晴れ", corrected: "今日は晴れです").isEmpty)
        XCTAssertTrue(CorrectionRules.extractPairs(original: "今日は晴れです", corrected: "今日は晴れ").isEmpty)
    }

    func testIdenticalOrEmptyInputLearnsNothing() {
        XCTAssertTrue(CorrectionRules.extractPairs(original: "同じ", corrected: "同じ").isEmpty)
        XCTAssertTrue(CorrectionRules.extractPairs(original: "", corrected: "x").isEmpty)
    }

    func testTwoSeparateFixesProduceTwoPairs() {
        let pairs = CorrectionRules.extractPairs(original: "多田野さんがぎっとはぶを使う", corrected: "只野さんがGitHubを使う")
        XCTAssertEqual(pairs.count, 2)
    }

    func testVeryLongInputIsIgnored() {
        let long = String(repeating: "あ", count: 700)
        XCTAssertTrue(CorrectionRules.extractPairs(original: long, corrected: long + "い").isEmpty)
    }

    func testNearTotalRewriteLearnsNothing() {
        XCTAssertTrue(CorrectionRules.extractPairs(
            original: "明日の会議は十時から第二会議室で行います",
            corrected: "来週の打ち合わせは午後三時に本社で実施します").isEmpty)
    }

    func testPairsPerCorrectionAreCapped() {
        let original = (1...12).map { "語\($0)あ" }.joined(separator: "ほげほげほげほげほげ")
        let corrected = (1...12).map { "誤\($0)い" }.joined(separator: "ほげほげほげほげほげ")
        XCTAssertLessThanOrEqual(CorrectionRules.extractPairs(original: original, corrected: corrected).count,
                                 CorrectionRules.maxPairsPerCorrection)
    }

    func testShortFixIsWidenedToFourCharacters() {
        let pairs = CorrectionRules.extractPairs(original: "彼女は先生です", corrected: "彼女が先生です")
        XCTAssertEqual(pairs.first?.wrong.count, 4)
    }

    func testApplyUsesOnlyUsableEntriesLongestFirst() {
        let entries = [DictionaryEntry(wrong: "ぎっと", right: "Git"),
                       DictionaryEntry(wrong: "ぎっとはぶ", right: "GitHub"),
                       DictionaryEntry(wrong: "は", right: "が")]  // too short: ignored
        XCTAssertEqual(CorrectionRules.apply("ぎっとはぶはぎっと", entries: entries), "GitHubはGit")
    }
}
