import XCTest
@testable import VoiceInputCore

final class WhisperPostProcessTests: XCTestCase {
    func testStripsSpecialTokens() {
        XCTAssertEqual(
            WhisperKitTranscriber.postProcess(segments: ["<|startoftranscript|><|ja|><|transcribe|><|0.00|>こんにちは<|2.00|><|endoftext|>"]),
            "こんにちは")
    }

    func testTrimsWhitespaceAndDropsEmptySegments() {
        XCTAssertEqual(
            WhisperKitTranscriber.postProcess(segments: ["  今日は  ", "   ", "<|nospeech|>", "\n晴れです\n"]),
            "今日は晴れです")
    }

    func testJapaneseSegmentsJoinWithoutSpace() {
        XCTAssertEqual(WhisperKitTranscriber.postProcess(segments: ["今日は", "晴れです。"]), "今日は晴れです。")
    }

    func testEnglishSegmentsJoinWithSpace() {
        XCTAssertEqual(WhisperKitTranscriber.postProcess(segments: [" Hello there.", " How are you?"]), "Hello there. How are you?")
    }

    func testMixedJapaneseEnglishBoundaryHasNoInsertedSpace() {
        XCTAssertEqual(WhisperKitTranscriber.postProcess(segments: ["これは", "Swift", "です"]), "これはSwiftです")
    }

    func testEmptyInput() {
        XCTAssertEqual(WhisperKitTranscriber.postProcess(segments: []), "")
        XCTAssertEqual(WhisperKitTranscriber.postProcess(segments: ["<|endoftext|>"]), "")
    }

    func testShortClipReturnsEmptyWithoutModel() async throws {
        let transcriber = WhisperKitTranscriber()
        let clip = AudioClip(samples: [Float](repeating: 0.1, count: 1_000))  // ~0.06 s
        let text = try await transcriber.transcribe(clip, language: "ja")
        XCTAssertEqual(text, "")
    }

    // MARK: - Silence gate

    func testRMS() {
        XCTAssertEqual(WhisperKitTranscriber.rms([]), 0)
        XCTAssertEqual(WhisperKitTranscriber.rms([0.5, -0.5, 0.5, -0.5]), 0.5, accuracy: 1e-6)
    }

    func testSilenceGate() {
        XCTAssertTrue(WhisperKitTranscriber.isSilent([Float](repeating: 0, count: 16_000)))
        XCTAssertTrue(WhisperKitTranscriber.isSilent([Float](repeating: 0.0005, count: 16_000)))
        XCTAssertFalse(WhisperKitTranscriber.isSilent([Float](repeating: 0.02, count: 16_000)))
        XCTAssertFalse(WhisperKitTranscriber.isSilent([Float](repeating: 0.005, count: 16_000)))
    }

    func testSilentClipReturnsEmptyWithoutLoadingModel() async throws {
        let transcriber = WhisperKitTranscriber()
        let clip = AudioClip(samples: [Float](repeating: 0, count: 16_000))  // 1 s of silence
        let text = try await transcriber.transcribe(clip, language: "ja")
        XCTAssertEqual(text, "")
    }

    // MARK: - Hallucination filter

    func testDropsKnownHallucinationsWhenTheWholeOutput() {
        for phrase in [
            "ご視聴ありがとうございました", "ご視聴ありがとうございました。", "ご視聴ありがとうございます",
            " 最後までご視聴いただきありがとうございました！", "チャンネル登録お願いします",
            "チャンネル登録、よろしくお願いします。",
        ] {
            XCTAssertTrue(WhisperKitTranscriber.isKnownHallucination(phrase), phrase)
        }
    }

    func testKeepsLegitimateText() {
        for phrase in [
            "ありがとうございました", "ありがとうございました。", "今日の会議はご視聴ありがとうございましたの一言で終わりました。ではまた明日お会いしましょう",
            "新しいチャンネル登録機能の仕様を確認して、実装方針を決めてから開発に着手します", "", "。",
        ] {
            XCTAssertFalse(WhisperKitTranscriber.isKnownHallucination(phrase), phrase)
        }
    }
}
