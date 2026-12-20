import XCTest
@testable import VoiceInputCore

final class RuleCleanerTests: XCTestCase {
    private func clean(_ text: String) async throws -> String {
        try await RuleCleaner().clean(text)
    }

    func testRemovesLeadingEto() async throws {
        let out = try await clean("えーと、今日は天気がいいです。")
        XCTAssertEqual(out, "今日は天気がいいです。")
    }

    func testRemovesMidSentenceEtto() async throws {
        let out = try await clean("今日はえっと天気がいいです。")
        XCTAssertEqual(out, "今日は天気がいいです。")
    }

    func testRemovesFillerBetweenCommas() async throws {
        let out = try await clean("今日は、えーと、天気がいいです。")
        XCTAssertEqual(out, "今日は、天気がいいです。")
    }

    func testRemovesAnoLongVowel() async throws {
        let out = try await clean("あのー、明日の会議ですが。")
        XCTAssertEqual(out, "明日の会議ですが。")
    }

    func testStutterAnoAnoIsRemoved() async throws {
        let out = try await clean("あの、あの、すみません。")
        XCTAssertEqual(out, "すみません。")
    }

    func testAnoAsDemonstrativeIsKept() async throws {
        let out = try await clean("あの人は先生です。")
        XCTAssertEqual(out, "あの人は先生です。")
    }

    func testRemovesUnnTo() async throws {
        let out = try await clean("うーん、そうですね。")
        XCTAssertEqual(out, "そうですね。")
    }

    func testCollapsesWhitespaceAndRemovesSpacesAroundJapanese() async throws {
        let out = try await clean("  今日は   天気が  いいです。  ")
        XCTAssertEqual(out, "今日は天気がいいです。")
    }

    func testNormalizesHalfWidthPunctuationInJapanese() async throws {
        let out = try await clean("今日は,天気がいいですね.明日は雨?")
        XCTAssertEqual(out, "今日は、天気がいいですね。明日は雨？")
    }

    func testAddsTerminalPunctuation() async throws {
        let out = try await clean("明日は会議です")
        XCTAssertEqual(out, "明日は会議です。")
    }

    func testTrailingCommaBecomesPeriod() async throws {
        let out = try await clean("明日は会議です、")
        XCTAssertEqual(out, "明日は会議です。")
    }

    func testAlreadyCleanTextUnchanged() async throws {
        let text = "本日は、お忙しい中ありがとうございます。"
        let out = try await clean(text)
        XCTAssertEqual(out, text)
    }

    func testAsciiTextUnchanged() async throws {
        let text = "Hello, world. This is a test"
        let out = try await clean(text)
        XCTAssertEqual(out, text)
    }

    func testCollapsesWhitespaceInAsciiText() async throws {
        let out = try await clean("Hello   world")
        XCTAssertEqual(out, "Hello world")
    }

    func testMixedTextKeepsDecimalAndRemovesSpaces() async throws {
        let out = try await clean("バージョン 3.5 を iPhone で試した。")
        XCTAssertEqual(out, "バージョン3.5をiPhoneで試した。")
    }

    func testAllFillerInputReturnsEmpty() async throws {
        let out = try await clean("えーと、あのー、うーん。")
        XCTAssertEqual(out, "")
    }

    func testWhitespaceOnlyInputReturnsEmpty() async throws {
        let out = try await clean("  \n ")
        XCTAssertEqual(out, "")
    }

    func testNonFillerTextNeverBecomesEmpty() async throws {
        let out = try await clean("はい")
        XCTAssertFalse(out.isEmpty)
    }

    func testKeepsAnouAsWordPrefix() async throws {
        let out = try await clean("あのうちに行った。")
        XCTAssertEqual(out, "あのうちに行った。")
    }

    func testKeepsEeToAsWordPrefix() async throws {
        let out = try await clean("ええとても良い。")
        XCTAssertEqual(out, "ええとても良い。")
    }

    func testKeepsUnnToAdverb() async throws {
        let out = try await clean("うーんと高い山です。")
        XCTAssertEqual(out, "うーんと高い山です。")
    }

    func testRemovesAnouFillerWithComma() async throws {
        let out = try await clean("あのう、すみません。")
        XCTAssertEqual(out, "すみません。")
    }

    func testRemovesEeToFillerWithComma() async throws {
        let out = try await clean("ええと、予定を確認します。")
        XCTAssertEqual(out, "予定を確認します。")
    }

    func testRemovesEeToFillerBeforeSpace() async throws {
        let out = try await clean("ええと 予定を確認します。")
        XCTAssertEqual(out, "予定を確認します。")
    }

    func testKeepsSingleMaaAtSentenceStart() async throws {
        let out = try await clean("まあ、仕方ないですね。")
        XCTAssertEqual(out, "まあ、仕方ないですね。")
    }

    func testKeepsSingleEeAtSentenceStart() async throws {
        let out = try await clean("えー、そうなんですか。")
        XCTAssertEqual(out, "えー、そうなんですか。")
    }

    func testRemovesRepeatedMaa() async throws {
        let out = try await clean("まあ、まあ、いいでしょう。")
        XCTAssertEqual(out, "いいでしょう。")
    }

    func testRemovesMaaBeforeAnotherFiller() async throws {
        let out = try await clean("まあ、えーと、いいでしょう。")
        XCTAssertEqual(out, "いいでしょう。")
    }

    func testRemovesEtoDesuneWithComma() async throws {
        let out = try await clean("えーとですね、今日は晴れです。")
        XCTAssertEqual(out, "今日は晴れです。")
    }

    func testKeepsDesuneWhenNotAFillerSuffix() async throws {
        let out = try await clean("えっとですねそれは違います。")
        XCTAssertEqual(out, "ですねそれは違います。")
    }

    func testDoesNotAppendPeriodToShortOutput() async throws {
        let out = try await clean("はい")
        XCTAssertEqual(out, "はい")
    }
}
