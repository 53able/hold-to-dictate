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

    // MARK: - Frame-level silence gate

    func testQuietSpeechInsideLongSilentHoldIsNotSilent() {
        // 30 s hold, 1 s of quiet speech at RMS 0.01: whole-clip RMS is ~0.0018 (< 0.002),
        // but the speech frames are clearly above the threshold.
        var samples = [Float](repeating: 0, count: 16_000 * 30)
        for i in 0..<16_000 { samples[16_000 * 10 + i] = i % 2 == 0 ? 0.01 : -0.01 }
        XCTAssertLessThan(WhisperKitTranscriber.rms(samples), WhisperKitTranscriber.silenceRMSThreshold)
        XCTAssertFalse(WhisperKitTranscriber.isSilent(samples))
    }

    func testSingleClickIsStillSilent() {
        var samples = [Float](repeating: 0, count: 16_000)
        for i in 0..<WhisperKitTranscriber.frameLength { samples[4_000 + i] = 0.5 }  // one loud frame
        XCTAssertTrue(WhisperKitTranscriber.isSilent(samples))
    }

    func testPartialTrailingFrameIsHandled() {
        let samples = [Float](repeating: 0.05, count: WhisperKitTranscriber.frameLength * 3 + 7)
        XCTAssertFalse(WhisperKitTranscriber.isSilent(samples))
        XCTAssertTrue(WhisperKitTranscriber.isSilent([]))
    }

    func testJoinDictationSegmentsInsertsCommaOnlyAtUnpunctuatedJapaneseJunction() {
        XCTAssertEqual(WhisperKitTranscriber.joinDictationSegments(["共有します", "リリースは完了です。"]), "共有します、リリースは完了です。")
        XCTAssertEqual(WhisperKitTranscriber.joinDictationSegments(["共有します。", "次です。"]), "共有します。次です。")
        XCTAssertEqual(WhisperKitTranscriber.joinDictationSegments(["hello", "world"]), "hello world")
        XCTAssertEqual(WhisperKitTranscriber.joinDictationSegments(["共有します", "", "  "]), "共有します")
        XCTAssertEqual(WhisperKitTranscriber.joinDictationSegments(["API", "を使います"]), "APIを使います")
    }
}
