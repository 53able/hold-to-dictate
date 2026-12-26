import DictationCore
import Foundation
import XCTest
@testable import VoiceInputCore

@MainActor
final class MinutesAudioPromiseTests: XCTestCase {
    // docs/usage.md「議事録」8
    func testClipThatCannotBeRecognizedKeepsItsOriginalAudioAndRecordingContinues() async throws {
        let capture = TestCapture()
        let coordinator = makeCoordinator(capture)
        try coordinator.start(mode: .silence(.init()), transcriber: FailingClipRecognition(), language: "ja")
        let voice = [Float](repeating: 0.05, count: 16_000)
        let silence = [Float](repeating: 0, count: 16_000)
        let original = voice + silence + voice + silence
        for part in [voice, silence, voice, silence] {
            capture.addSamples(part)
            coordinator.update()
        }
        await eventually { coordinator.update(); return coordinator.snapshot.hasUnrecognizedAudio }
        XCTAssertTrue(coordinator.snapshot.isRecording)

        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
        let audio = try XCTUnwrap(coordinator.recovery()?.audio)
        for spoken in [0..<16_000, 32_000..<48_000] {
            XCTAssertTrue(audio.contains { $0.audioRange.contains(spoken) })
        }
        for window in audio {
            XCTAssertEqual(window.clip.samples, Array(original[window.audioRange]))
        }
    }

    // docs/usage.md「議事録」8
    func testRecordingOrRecognitionFailureKeepsTheAudioAlreadyCaptured() async throws {
        // マイクの失敗。
        let capture = TestCapture()
        let coordinator = makeCoordinator(capture)
        try coordinator.start(mode: .silence(.init()), transcriber: FailingClipRecognition(), language: "ja")
        let samples = [Float](repeating: 0.012, count: 960)
        capture.addSamples(samples)
        capture.captureFailed = true
        coordinator.update()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }

        XCTAssertFalse(coordinator.snapshot.isRecording)
        XCTAssertEqual(coordinator.recovery()?.audio.flatMap { $0.clip.samples }, samples)

        // 認識の時間切れ、または使えない認識結果。認識中・区切り待ち・未取り出しの音声がすべて残る。
        for timesOut in [true, false] {
            let capture = TestCapture()
            var instant = ContinuousClock().now
            let coordinator = makeCoordinator(capture, now: { instant })
            let recognition = DelayedRecognition()
            try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")
            let processing = [Float](repeating: 0.05, count: 16_000) + [Float](repeating: 0, count: 16_000)
            let assembling = [Float](repeating: 0.06, count: 16_000)
            let queued = [Float](repeating: 0.07, count: 8_000)
            capture.addSamples(processing)
            coordinator.update()
            coordinator.update()
            await recognition.waitUntilStarted()
            capture.addSamples(assembling)
            coordinator.update()
            capture.addSamples(queued)

            if timesOut {
                instant = instant.advanced(by: .seconds(12))
                coordinator.update()
            } else {
                await recognition.reply("")
            }
            await eventually { !coordinator.snapshot.isRecording }

            XCTAssertEqual(coordinator.recovery()?.audio.flatMap { $0.clip.samples },
                           processing + assembling + queued, "timesOut: \(timesOut)")
            await recognition.reply("")
        }

        // 逐次認識の失敗、または停止後に確定しないまま終了。
        for fails in [true, false] {
            let capture = TestCapture()
            let coordinator = makeCoordinator(capture)
            let recognition = ControlledStreamingRecognition()
            try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")
            let sent = [Float](repeating: 0.05, count: 16_000)
            let queued = [Float](repeating: 0.07, count: 8_000)
            capture.addSamples(sent)
            coordinator.update()
            await recognition.waitUntilReceived(sent.count)
            capture.addSamples(queued)

            if fails {
                // 送っていない位置までの確定通知は認識の異常として扱われる。
                await recognition.progress(through: 1_000_000, revision: 1)
            } else {
                coordinator.stop()
            }
            await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }

            XCTAssertFalse(coordinator.snapshot.isRecording)
            XCTAssertEqual(coordinator.recovery()?.audio.flatMap { $0.clip.samples },
                           sent + queued, "fails: \(fails)")
        }
    }

    // docs/usage.md「議事録」8
    func testRecoveryAudioIsAcceptedUpToExactly96MiB() {
        var budget = MinutesRecoveryBudget()
        let limit = 96 * 1_024 * 1_024 / MemoryLayout<Float>.stride
        let step = 60 * 16_000
        var offset = 0
        // 認識できた発話を挟み、連続未認識の上限ではなく総量の上限に到達させる。
        while offset < limit {
            let count = min(step, limit - offset)
            let speech = (offset * 2)..<(offset * 2 + 1)
            let gap = speech.upperBound..<(speech.upperBound + count)
            XCTAssertTrue(budget.admit(gaps: [gap], alignedSpeech: [speech]))
            offset += count
        }
        let speech = (limit * 2)..<(limit * 2 + 1)
        XCTAssertFalse(budget.admit(gaps: [speech.upperBound..<(speech.upperBound + 1)], alignedSpeech: [speech]))
    }

    // docs/usage.md「議事録」8
    func testSixtyMinuteRecordingYieldsEverySample() throws {
        var buffer = ContinuousAudioBuffer(sampleLimit: 480_000)
        var input = [Float](repeating: 0.08, count: 16_000)
        var drained = 0
        for second in 0..<3_600 {
            input[0] = Float(second)
            input[input.count - 1] = -Float(second)
            _ = buffer.append(input)
            let window = try XCTUnwrap(buffer.drain(maxSamples: 16_000))
            XCTAssertEqual(window.audioRange, drained..<(drained + 16_000))
            XCTAssertEqual(window.clip.samples.first, Float(second))
            XCTAssertEqual(window.clip.samples.last, -Float(second))
            drained += window.clip.samples.count
        }
        XCTAssertEqual(drained, 60 * 60 * 16_000)
        XCTAssertNil(buffer.drain(maxSamples: 16_000))
    }

    // docs/usage.md「議事録」8
    func testSplittingRecordingIntoUtterancesDropsNoSample() {
        // 無音、発話、間、短い物音、間、端数で終わる発話。
        let parts: [(Float, Int)] = [(0, 8_000), (0.05, 16_000), (0, 8_000), (0.05, 500),
                                     (0, 8_000), (0.05, 12_345)]
        let input = parts.flatMap { [Float](repeating: $0.0, count: $0.1) }
        var assembler = MinutesAudioAssembler()
        var output: [Float] = []
        var utterances = 0

        func collect(final: Bool) {
            while true {
                switch assembler.next(final: final) {
                case .utterance(let window, _, _):
                    utterances += 1
                    output += window.clip.samples
                case .skipped(let window):
                    output += window.clip.samples
                case .waiting:
                    return
                case .unresolved:
                    return XCTFail("区切れない音声が残った")
                }
                if assembler.isEmpty { return }
            }
        }

        for start in stride(from: 0, to: input.count, by: 1_600) {
            let end = min(start + 1_600, input.count)
            assembler.append(.init(audioRange: start..<end, clip: AudioClip(samples: Array(input[start..<end]))))
            collect(final: false)
        }
        collect(final: true)

        XCTAssertEqual(utterances, 2)
        XCTAssertEqual(output.count, input.count)
        XCTAssertEqual(output, input)
    }

    // docs/usage.md「議事録」2: 部屋の環境音があっても、間で発話を区切る。小さい声だけの発話も認識に渡す。
    func testUtterancesAreSplitAtPausesInANoisyRoom() {
        func utterances(_ parts: [(Float, Int)]) -> Int {
            var assembler = MinutesAudioAssembler()
            let samples = parts.flatMap { [Float](repeating: $0.0, count: $0.1) }
            assembler.append(.init(audioRange: 0..<samples.count, clip: AudioClip(samples: samples)))
            var count = 0
            while !assembler.isEmpty {
                switch assembler.next(final: true) {
                case .utterance: count += 1
                case .skipped: break
                case .waiting, .unresolved: return count
                }
            }
            return count
        }

        XCTAssertEqual(utterances([(0.05, 16_000), (0.003, 16_000), (0.05, 16_000)]), 2)
        XCTAssertEqual(utterances([(0, 8_000), (0.004, 16_000), (0, 8_000)]), 1)
        let clicks = (0..<4).flatMap { _ in [(Float(0.004), 9_600), (Float(0.012), 480)] }
        XCTAssertEqual(utterances([(0, 8_000)] + clicks + [(0.004, 9_600), (0, 8_000)]), 1,
                       "打鍵音が混じっても、小さい声を途中で切らない")
    }

    private func makeCoordinator(
        _ capture: TestCapture,
        now: @escaping () -> ContinuousClock.Instant = { .now }
    ) -> MinutesCoordinator {
        MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: capture, judge: nil, now: now)
    }
}

/// 対象の区間だけが認識できない（タイムアウトなど）認識器。
private struct FailingClipRecognition: MinutesTimedTranscriber {
    private struct TimedOut: MinutesClipRecoverableFailure {}

    func prepare() async throws {}
    func transcribe(_ clip: AudioClip, language: String?) async throws -> String { throw TimedOut() }
    func transcribeTimed(_ clip: AudioClip, language: String?) async throws -> [MinutesConfirmation.Piece] {
        throw TimedOut()
    }
}
