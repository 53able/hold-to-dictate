#if compiler(>=6.2)
import AVFoundation
import DictationCore
import XCTest
@testable import VoiceInputCore

/// Uses the leading 3.63 seconds of the June 19 meeting fixture.
@available(macOS 26, *)
@MainActor
final class MeetingRecognitionLifecycleTests: XCTestCase {
    private func loadSpeech() throws -> AudioClip {
        guard let path = ProcessInfo.processInfo.environment["HTD_MEETING_AUDIO"] else {
            throw XCTSkip("Set HTD_MEETING_AUDIO to the June 19 meeting fixture")
        }
        let audio = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let sampleCount: AVAudioFrameCount = 58_080
        let format = audio.processingFormat
        guard format.sampleRate == 16_000, format.channelCount == 1, audio.length >= sampleCount else {
            throw FixtureError.invalidFormat
        }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: sampleCount))
        try audio.read(into: buffer, frameCount: sampleCount)
        XCTAssertEqual(buffer.frameLength, sampleCount)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        return AudioClip(samples: Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))))
    }

    private enum FixtureError: Error { case invalidFormat }

    func testApplePublishesRevisionsAndFinalizesOrCancels() async throws {
        let clip = try loadSpeech()
        let engine = AppleSpeechTranscriber()
        try await engine.prepare()

        for shouldCancel in [false, true] {
            let (input, continuation) = AsyncStream<AudioClip>.makeStream()
            let interim = expectation(description: "Interim speech before closing input")
            var updates: [MinutesStreamingUpdate] = []
            var receivedInterim = false
            let start = ContinuousClock.now
            let task = Task {
                try await engine.transcribeMinutes(input, language: "ja") { update in
                    updates.append(update)
                    if !receivedInterim && !update.isPhraseFinal && update.piece != nil {
                        receivedInterim = true
                        interim.fulfill()
                    }
                }
            }
            defer {
                task.cancel()
                continuation.finish()
            }
            let samples = clip.samples + Array(repeating: Float.zero, count: 32_000)
            for offset in stride(from: 0, to: samples.count, by: 1_600) {
                let end = min(offset + 1_600, samples.count)
                continuation.yield(AudioClip(samples: Array(samples[offset..<end])))
            }
            await fulfillment(of: [interim], timeout: 8)
            let firstUpdateDuration = start.duration(to: .now)
            if shouldCancel {
                task.cancel()
                do {
                    try await task.value
                    XCTFail("Cancelled recognition returned success")
                } catch is CancellationError {
                    XCTAssertFalse(updates.contains { $0.isPhraseFinal })
                }
            } else {
                continuation.finish()
                try await task.value
                XCTAssertTrue(updates.contains { $0.isPhraseFinal && $0.piece != nil })
                XCTAssertEqual(updates.last?.processedThrough, samples.count)
            }
            XCTAssertEqual(updates.map(\.revision), updates.indices.map { $0 + 1 })
            XCTAssertTrue(updates.compactMap(\.piece).allSatisfy {
                !$0.audioRange.isEmpty && $0.audioRange.lowerBound >= 0 && $0.audioRange.upperBound <= samples.count
            })
            let interimPieces = updates.filter { !$0.isPhraseFinal }.compactMap(\.piece)
            let textRevisions = zip(interimPieces, interimPieces.dropFirst()).filter { $0.text != $1.text }.count
            if !shouldCancel { XCTAssertGreaterThan(textRevisions, 0) }
            let finalized = updates.filter { $0.isPhraseFinal && $0.piece != nil }.count
            print("Apple cancel=\(shouldCancel) interim=\(interimPieces.count) text revisions=\(textRevisions) finalized=\(finalized) first update=\(firstUpdateDuration) total=\(start.duration(to: .now))")
        }
    }

    func testWhisperTimedBatchesKeepRepeatedSpeechAndCancel() async throws {
        let clip = try loadSpeech()
        let engine = WhisperKitTranscriber()
        try await engine.prepare()
        let start = ContinuousClock.now

        let cancelled = Task { try await engine.transcribeTimed(clip, language: "ja") }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled recognition returned pieces")
        } catch is CancellationError {}

        let first = try await engine.transcribeTimed(clip, language: "ja")
        let second = try await engine.transcribeTimed(clip, language: "ja")
        XCTAssertFalse(first.isEmpty)
        XCTAssertTrue(first.map(\.text) == second.map(\.text), "Identical fixture produced different text")
        let offset = clip.samples.count
        XCTAssertTrue((first + second).allSatisfy {
            !$0.audioRange.isEmpty && $0.audioRange.lowerBound >= 0 && $0.audioRange.upperBound <= offset
        })
        let repeated = second.map {
            MinutesConfirmation.Piece(
                audioRange: ($0.audioRange.lowerBound + offset)..<($0.audioRange.upperBound + offset),
                text: $0.text
            )
        }
        var confirmation = MinutesConfirmation(mode: .contextual)
        let pieces = first + repeated
        XCTAssertEqual(confirmation.replaceCandidate(pieces, stableCount: pieces.count, revision: 1), .accepted)
        let firstRequest = try XCTUnwrap(confirmation.beginJudgment())
        var deliveredRanges: [Range<Int>] = []
        XCTAssertEqual(confirmation.resolve(firstRequest, decision: .confirm(pieceCount: first.count, leadingBreak: .line)) {
            _, range in
            deliveredRanges.append(range)
            return true
        }, .queued)
        let secondRequest = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.resolve(secondRequest, decision: .confirm(pieceCount: second.count, leadingBreak: .line)) {
            _, range in
            deliveredRanges.append(range)
            return true
        }, .queued)
        XCTAssertEqual(deliveredRanges, [
            try XCTUnwrap(first.first).audioRange.lowerBound..<XCTUnwrap(first.last).audioRange.upperBound,
            try XCTUnwrap(repeated.first).audioRange.lowerBound..<XCTUnwrap(repeated.last).audioRange.upperBound
        ])
        XCTAssertNil(confirmation.beginJudgment())
        print("Whisper batches=2 first pieces=\(first.count) second pieces=\(second.count) cancelled tasks=1 total=\(start.duration(to: .now))")
    }

    func testWhisperWarmRecognitionDiscardsResultAfterCancellation() async throws {
        let clip = try loadSpeech()
        let engine = WhisperKitTranscriber()
        try await engine.prepare()
        let warmup = try await engine.transcribeTimed(clip, language: "ja")
        XCTAssertFalse(warmup.isEmpty)

        let longClip = AudioClip(samples: Array(repeating: clip.samples, count: 5).flatMap { $0 })
        let entered = expectation(description: "Warm recognition call started")
        var finished = false
        let inFlight = Task {
            defer { finished = true }
            entered.fulfill()
            return try await engine.transcribeTimed(longClip, language: "ja")
        }
        defer { inFlight.cancel() }
        await fulfillment(of: [entered], timeout: 5)
        let start = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(finished, "Recognition finished before cancellation")
        let cancelTime = ContinuousClock.now
        inFlight.cancel()

        do {
            _ = try await inFlight.value
            XCTFail("The cancelled call returned timed pieces")
        } catch is CancellationError {}

        let cancellationLatency = cancelTime.duration(to: .now)
        let following = try await engine.transcribeTimed(clip, language: "ja")
        XCTAssertFalse(following.isEmpty)
        print("Whisper warm in-flight cancel after=\(start.duration(to: cancelTime)) cancellation latency=\(cancellationLatency) through following batch=\(cancelTime.duration(to: .now)) following pieces=\(following.count)")
    }
}
#endif
