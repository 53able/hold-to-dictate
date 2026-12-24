import DictationCore
import Foundation
import XCTest
import WhisperKit
@testable import VoiceInputCore

final class WhisperMinutesTimingTests: XCTestCase {
    func testAlignedWordsPreserveWholeJapaneseSegmentAndExactSamples() throws {
        let segments = [
            segment(" 来週にします。", words: [
                word("来週", 0.1, 0.3), word("にします", 0.3, 0.75), word("。", 0.75, 0.75)
            ]),
            segment(" 次の議題です。", words: [word("次の議題です。", 1.2, 1.75)])
        ]

        let result = try WhisperKitTranscriber.alignedResult(from: segments, sampleCount: 32_000)
        XCTAssertEqual(result.pieces.map(\.text), ["来週にします。", "次の議題です。"])
        XCTAssertEqual(result.pieces.map(\.audioRange), [1_600..<12_000, 19_200..<28_000])
        XCTAssertEqual(result.alignedSpeech, [1_600..<12_000, 19_200..<28_000])
    }

    @MainActor
    func testEnergeticInternalWordGapRetainsOriginalSamples() async throws {
        let gap = 4_000..<12_000
        var audio = [Float](repeating: 0.05, count: 16_000)
        for index in gap {
            audio[index] = (index.isMultiple(of: 2) ? -0.1 : 0.2)
        }
        let words = [word("日程", 0, 0.25), word("です。", 0.75, 1)]
        let recovered = try await replay(audio, words: words)
        XCTAssertEqual(recovered.map(\.audioRange), [gap])
        XCTAssertEqual(recovered.first?.clip.samples, Array(audio[gap]))
    }

    @MainActor
    func testSilentWordGapAndContiguousWordsDoNotAddRecovery() async throws {
        let voice = [Float](repeating: 0.05, count: 16_000)
        let contiguous = try await replay(voice, words: [word("日程", 0, 0.5), word("です。", 0.5, 1)])
        XCTAssertTrue(contiguous.isEmpty)

        var audio = voice
        audio.replaceSubrange(7_000..<9_000, with: repeatElement(Float(0), count: 2_000))
        let silentGap = try await replay(audio, words: [
            word("日程", 0, 0.4375), word("です。", 0.5625, 1)
        ])
        XCTAssertTrue(silentGap.isEmpty)
    }

    func testMissingAndMismatchedAlignmentsRejectWholeResult() {
        let valid = segment("保存", words: [word("保存", 0, 0.25)])
        XCTAssertThrowsError(try WhisperKitTranscriber.alignedResult(
            from: [valid, segment("未整列", words: nil)], sampleCount: 16_000
        ))
        XCTAssertThrowsError(try WhisperKitTranscriber.alignedResult(
            from: [segment("余分な文字", words: [word("文字", 0.5, 0.75)])], sampleCount: 16_000
        ))
    }

    func testOverlappingAndOutOfClipWordRangesFailClosed() {
        let invalidWords = [
            [word("日", 0.1, 0.4), word("程", 0.3, 0.6)],
            [word("日程", 0.8, 1.1)],
            [word("日程", .nan, 0.8)],
            [word("日程", 0.4, 0.4)],
            [word("日程", 0.5, 0.1)]
        ]
        for words in invalidWords {
            XCTAssertThrowsError(try WhisperKitTranscriber.alignedResult(
                from: [segment("日程", words: words)], sampleCount: 16_000
            ))
        }
    }

    @MainActor
    private func replay(_ audio: [Float], words: [WordTiming]) async throws -> [ContinuousAudioWindow] {
        let capture = TestCapture()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: capture, judge: nil, now: { .now })
        let alignment = try WhisperKitTranscriber.alignedResult(
            from: [segment("日程です。", words: words)], sampleCount: audio.count)
        XCTAssertEqual(alignment.pieces.count, 1)
        try coordinator.start(mode: .silence(.init()), transcriber: StubTranscriber(alignment: alignment),
                              language: "ja")
        capture.addSamples(audio)
        coordinator.update()
        capture.addSilence()
        coordinator.update()
        coordinator.stop()
        for _ in 0..<40 where coordinator.snapshot.isFinishing {
            coordinator.update()
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(coordinator.snapshot.isFinishing)
        XCTAssertEqual(coordinator.confirmedMinutes, "日程です。")
        return coordinator.recovery()?.audio ?? []
    }

    private struct StubTranscriber: MinutesTimedTranscriber {
        let alignment: MinutesTimedResult

        func prepare() async throws {}

        func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
            throw WhisperKitTranscriber.TimingFailure.invalidAlignment
        }

        func transcribeTimed(_ clip: AudioClip, language: String?) async throws -> [MinutesConfirmation.Piece] {
            alignment.pieces
        }

        func transcribeAligned(_ clip: AudioClip, language: String?) async throws -> MinutesTimedResult {
            alignment
        }
    }

    private func word(_ text: String, _ start: Float, _ end: Float) -> WordTiming {
        WordTiming(word: text, tokens: [1], start: start, end: end, probability: 1)
    }

    private func segment(_ text: String, words: [WordTiming]?) -> TranscriptionSegment {
        TranscriptionSegment(text: text, words: words)
    }
}
