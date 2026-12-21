import XCTest
@testable import VoiceInputCore

final class LocalCleanerTests: XCTestCase {
    private let reference = "今日は天気がいいので、公園に散歩に行きます。"

    func testAcceptsLightEdit() {
        XCTAssertTrue(LocalCleaner.isPlausible("今日は天気がいいので公園に散歩に行きます。", comparedTo: reference))
        XCTAssertTrue(LocalCleaner.isPlausible(reference, comparedTo: reference))
    }

    func testRejectsEmpty() {
        XCTAssertFalse(LocalCleaner.isPlausible("", comparedTo: reference))
        XCTAssertFalse(LocalCleaner.isPlausible(reference, comparedTo: ""))
    }

    func testRejectsLengthOutliers() {
        XCTAssertFalse(LocalCleaner.isPlausible("今日は", comparedTo: reference))
        XCTAssertFalse(LocalCleaner.isPlausible(reference + reference, comparedTo: reference))
    }

    func testRejectsTranslation() {
        XCTAssertFalse(LocalCleaner.isPlausible(
            "It is nice weather today, so I will go for a walk in the park.", comparedTo: reference))
    }

    func testRejectsAnswerWithSimilarLength() {
        let question = "明日の東京の天気はどうなりますか？"
        XCTAssertFalse(LocalCleaner.isPlausible("明日の東京は晴れのち曇りで、最高気温は十五度でしょう。", comparedTo: question))
    }

    func testRejectsParaphrase() {
        XCTAssertFalse(LocalCleaner.isPlausible("天候に恵まれたため、近くの公園へ歩きに出かけます。", comparedTo: reference))
    }

    func testSimilarityBounds() {
        XCTAssertEqual(LocalCleaner.similarity(of: "abc", to: "abc"), 1.0, accuracy: 1e-9)
        XCTAssertEqual(LocalCleaner.similarity(of: "abc", to: "xyz"), 0.0, accuracy: 1e-9)
        XCTAssertEqual(LocalCleaner.similarity(of: "ac", to: "abc"), 1.0, accuracy: 1e-9)
        XCTAssertEqual(LocalCleaner.similarity(of: "", to: "abc"), 0.0, accuracy: 1e-9)
    }

    func testCleanUsesRefinedTextWhenPlausible() async throws {
        let refined = "今日は天気がいいので公園に散歩に行きます。"
        let cleaner = LocalCleaner(timeout: 1.0, refiner: { _ in refined })
        let out = try await cleaner.clean(reference)
        XCTAssertEqual(out, refined)
    }

    func testCleanFallsBackToRuleTextOnImplausibleModelOutput() async throws {
        let ruleCleaned = try await RuleCleaner().clean(reference)
        let cleaner = LocalCleaner(timeout: 1.0, refiner: { _ in "Today is sunny, so I will walk in the park." })
        let out = try await cleaner.clean(reference)
        XCTAssertEqual(out, ruleCleaned)
    }

    func testCleanFallsBackToRuleTextWhenModelReturnsNil() async throws {
        let ruleCleaned = try await RuleCleaner().clean(reference)
        let cleaner = LocalCleaner(timeout: 1.0, refiner: { _ in nil })
        let out = try await cleaner.clean(reference)
        XCTAssertEqual(out, ruleCleaned)
    }

    // MARK: - Prose style (nihongo-skeleton-writing)

    func testProseStyleAcceptsSentenceSplitAndHasLooserThresholds() {
        let reference = "今回のリリースでログイン画面のバグを直したんですけどまだ一部のユーザーさんでログインできないという報告がきていて調査をお願いしたいです。"
        let split = "今回のリリースで、ログイン画面のバグを直しました。一部のユーザーからログインできないという報告があります。調査をお願いします。"
        XCTAssertTrue(LocalCleaner.isPlausible(split, comparedTo: reference, style: .prose))
        XCTAssertLessThan(LocalCleaner.Style.prose.minimumSimilarity, LocalCleaner.Style.filler.minimumSimilarity)
        XCTAssertLessThan(LocalCleaner.Style.prose.lengthRatio.lowerBound, 1.0)
    }

    func testProseStyleStillRejectsTranslationAndAnswers() {
        let question = "明日の東京の天気はどうなりますか。"
        XCTAssertFalse(LocalCleaner.isPlausible("明日の東京は晴れのち曇りで、最高気温は十五度でしょう。", comparedTo: question, style: .prose))
        XCTAssertFalse(LocalCleaner.isPlausible("What will the weather be like in Tokyo tomorrow?", comparedTo: question, style: .prose))
    }

    func testProseStyleGetsLongerModelTimeoutThanFiller() {
        XCTAssertGreaterThan(LocalCleaner.Style.prose.defaultTimeout, LocalCleaner.Style.filler.defaultTimeout)
        XCTAssertLessThan(LocalCleaner.Style.prose.defaultTimeout, CleanupMode.prose.pipelineTimeout)
        XCTAssertLessThan(LocalCleaner.Style.filler.defaultTimeout, CleanupMode.filler.pipelineTimeout)
    }
}

final class CleanupModeTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "voiceinput.test.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        addTeardownBlock { d.removePersistentDomain(forName: suite) }
        return d
    }

    func testDefaultIsFiller() {
        XCTAssertEqual(CleanupMode.load(from: makeDefaults()), .filler)
    }

    func testMigratesLegacyBooleanSetting() {
        let on = makeDefaults(); on.set(true, forKey: "cleanupEnabled")
        XCTAssertEqual(CleanupMode.load(from: on), .filler)
        let off = makeDefaults(); off.set(false, forKey: "cleanupEnabled")
        XCTAssertEqual(CleanupMode.load(from: off), .off)
    }

    func testSavedModeWinsOverLegacySetting() {
        let d = makeDefaults()
        d.set(false, forKey: "cleanupEnabled")
        CleanupMode.prose.save(to: d)
        XCTAssertEqual(CleanupMode.load(from: d), .prose)
    }

    func testRuleModeUsesNoModelAndRemovesFillers() async throws {
        XCTAssertNil(CleanupMode.rule.cleanerStyle)
        let cleaned = try await CleanupMode.rule.makeCleaner().clean("えーと、明日の会議は十時からです")
        XCTAssertFalse(cleaned.contains("えーと"))
        XCTAssertTrue(cleaned.contains("明日の会議"))
    }

    func testMenuOrderPutsRuleBeforeModelModes() {
        XCTAssertEqual(CleanupMode.allCases, [.off, .rule, .filler, .prose])
    }

    func testOffHasNoCleanerStyle() {
        XCTAssertNil(CleanupMode.off.cleanerStyle)
        XCTAssertEqual(CleanupMode.prose.cleanerStyle, .prose)
    }
}
