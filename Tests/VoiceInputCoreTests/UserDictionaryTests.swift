import XCTest
@testable import VoiceInputCore

final class UserDictionaryTests: XCTestCase {
    private func makeDictionary() -> UserDictionary {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceinput-dict-\(UUID().uuidString)/dictionary.json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        return UserDictionary(fileURL: url)
    }

    // MARK: apply

    func testApplyReplacesLearnedTerms() {
        let d = makeDictionary()
        d.add([DictionaryEntry(wrong: "多田野", right: "只野")])
        XCTAssertEqual(d.apply("多田野さんに連絡します"), "只野さんに連絡します")
    }

    func testApplyPrefersLongestMatchAndDoesNotCascade() {
        let d = makeDictionary()
        d.add([DictionaryEntry(wrong: "ぎっとはぶ", right: "GitHub"),
               DictionaryEntry(wrong: "ぎっと", right: "Git"),
               DictionaryEntry(wrong: "GitHub", right: "ギットハブ")])
        XCTAssertEqual(d.apply("ぎっとはぶとぎっと"), "GitHubとGit")
    }

    func testApplyWithEmptyDictionaryOrTextIsIdentity() {
        let d = makeDictionary()
        XCTAssertEqual(d.apply("そのまま"), "そのまま")
        d.add([DictionaryEntry(wrong: "あい", right: "愛")])
        XCTAssertEqual(d.apply(""), "")
    }

    func testUnusableEntriesAreRejected() {
        let d = makeDictionary()
        XCTAssertEqual(d.add([DictionaryEntry(wrong: "は", right: "が"),                 // too short
                              DictionaryEntry(wrong: "同じ", right: "同じ"),             // no-op
                              DictionaryEntry(wrong: String(repeating: "あ", count: 31), right: "x"),
                              DictionaryEntry(wrong: "誤り", right: "")]), 0)
        XCTAssertTrue(d.entries.isEmpty)
    }

    // MARK: persistence

    func testPersistsAndReloadsFromDisk() {
        let d = makeDictionary()
        XCTAssertEqual(d.add([DictionaryEntry(wrong: "多田野", right: "只野")]), 1)
        let again = UserDictionary(fileURL: d.fileURL)
        XCTAssertEqual(again.entries, [DictionaryEntry(wrong: "多田野", right: "只野")])
    }

    func testAddingSameWrongUpdatesRightWithoutDuplicates() {
        let d = makeDictionary()
        d.add([DictionaryEntry(wrong: "多田野", right: "只野")])
        XCTAssertEqual(d.add([DictionaryEntry(wrong: "多田野", right: "忠野")]), 1)
        XCTAssertEqual(d.add([DictionaryEntry(wrong: "多田野", right: "忠野")]), 0)
        XCTAssertEqual(d.entries.count, 1)
        XCTAssertEqual(d.entries.first?.right, "忠野")
    }

    func testReloadPicksUpHandEdits() throws {
        let d = makeDictionary()
        d.ensureFileExists()
        let json = #"[{"wrong":"てすと","right":"テスト"}]"#
        try json.write(to: d.fileURL, atomically: true, encoding: .utf8)
        d.reload()
        XCTAssertEqual(d.apply("てすとです"), "テストです")
    }

    // MARK: learning from a correction

    func testExtractsSubstitutionFromCorrection() {
        let pairs = UserDictionary.extractPairs(original: "多田野さんに連絡します", corrected: "只野さんに連絡します")
        XCTAssertEqual(pairs.count, 1)
        XCTAssertEqual(pairs[0].right.contains("只野"), true)
        XCTAssertEqual(pairs[0].wrong.contains("多田野"), true)
        XCTAssertGreaterThanOrEqual(pairs[0].wrong.count, 2)
    }

    func testSingleCharacterFixIsWidenedWithContext() {
        // Correcting only one particle must not become a global は→が rule.
        let pairs = UserDictionary.extractPairs(original: "彼女は先生です", corrected: "彼女が先生です")
        XCTAssertEqual(pairs.count, 1)
        XCTAssertGreaterThanOrEqual(pairs[0].wrong.count, 3)
        XCTAssertNotEqual(pairs[0].wrong, "は")
        let d = makeDictionary()
        d.add(pairs)
        XCTAssertEqual(d.apply("彼女は先生です"), "彼女が先生です")
        XCTAssertEqual(d.apply("私は学生です"), "私は学生です")  // unrelated は untouched
    }

    func testPureInsertionOrDeletionIsNotLearned() {
        XCTAssertTrue(UserDictionary.extractPairs(original: "今日は晴れ", corrected: "今日は晴れです").isEmpty)
        XCTAssertTrue(UserDictionary.extractPairs(original: "今日は晴れです", corrected: "今日は晴れ").isEmpty)
    }

    func testIdenticalOrEmptyInputLearnsNothing() {
        XCTAssertTrue(UserDictionary.extractPairs(original: "同じ", corrected: "同じ").isEmpty)
        XCTAssertTrue(UserDictionary.extractPairs(original: "", corrected: "x").isEmpty)
    }

    func testTwoSeparateFixesProduceTwoPairs() {
        let pairs = UserDictionary.extractPairs(original: "多田野さんがぎっとはぶを使う", corrected: "只野さんがGitHubを使う")
        XCTAssertEqual(pairs.count, 2)
    }

    func testVeryLongInputIsIgnored() {
        let long = String(repeating: "あ", count: 700)
        XCTAssertTrue(UserDictionary.extractPairs(original: long, corrected: long + "い").isEmpty)
    }

    // MARK: wrappers

    private struct StubTranscriber: Transcriber {
        func prepare() async throws {}
        func transcribe(_ clip: AudioClip, language: String?) async throws -> String { "多田野です" }
    }
    private struct StubCleaner: Cleaner {
        func clean(_ text: String) async throws -> String { text + "多田野" }
    }

    func testWrappersApplyDictionaryAfterTranscriptionAndCleanup() async throws {
        let d = makeDictionary()
        d.add([DictionaryEntry(wrong: "多田野", right: "只野")])
        let t = DictionaryTranscriber(base: StubTranscriber(), dictionary: d)
        let text = try await t.transcribe(AudioClip(samples: []), language: "ja")
        XCTAssertEqual(text, "只野です")
        let c = DictionaryCleaner(base: StubCleaner(), dictionary: d)
        let cleaned = try await c.clean("多田野")
        XCTAssertEqual(cleaned, "只野只野")
    }

    // MARK: review fixes

    func testUnreadableFileIsNeverOverwritten() throws {
        let d = makeDictionary()
        d.ensureFileExists()
        let broken = "[ {\"wrong\": \"てすと\", "  // hand edit left the JSON broken
        try broken.write(to: d.fileURL, atomically: true, encoding: .utf8)
        d.reload()
        XCTAssertTrue(d.isFileUnreadable)
        XCTAssertEqual(d.add([DictionaryEntry(wrong: "多田野", right: "只野")]), 0)
        XCTAssertEqual(try String(contentsOf: d.fileURL, encoding: .utf8), broken)

        try #"[{"wrong":"てすと","right":"テスト"}]"#.write(to: d.fileURL, atomically: true, encoding: .utf8)
        d.reload()
        XCTAssertFalse(d.isFileUnreadable)
        XCTAssertEqual(d.apply("てすと"), "テスト")
    }

    func testNearTotalRewriteLearnsNothing() {
        XCTAssertTrue(UserDictionary.extractPairs(
            original: "明日の会議は十時から第二会議室で行います",
            corrected: "来週の打ち合わせは午後三時に本社で実施します").isEmpty)
    }

    func testPairsPerCorrectionAreCapped() {
        let original = (1...12).map { "語\($0)あ" }.joined(separator: "ほげほげほげほげほげ")
        let corrected = (1...12).map { "誤\($0)い" }.joined(separator: "ほげほげほげほげほげ")
        XCTAssertLessThanOrEqual(UserDictionary.extractPairs(original: original, corrected: corrected).count,
                                 UserDictionary.maxPairsPerCorrection)
    }

    func testTooLongReplacementIsRejected() {
        let d = makeDictionary()
        XCTAssertEqual(d.add([DictionaryEntry(wrong: "略称", right: String(repeating: "長", count: 61))]), 0)
    }

    func testShortFixIsWidenedToFourCharacters() {
        let pairs = UserDictionary.extractPairs(original: "彼女は先生です", corrected: "彼女が先生です")
        XCTAssertEqual(pairs.first?.wrong.count, 4)
    }
}
