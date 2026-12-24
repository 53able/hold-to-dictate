#if compiler(>=6.2)
import AVFoundation
import CoreMedia
import DictationCore
import XCTest
@testable import VoiceInputCore

@available(macOS 26, *)
final class AppleSpeechMinutesTests: XCTestCase {
    func testConvertsExactTimestampToSessionSamples() throws {
        let range = CMTimeRange(start: CMTime(value: 3, timescale: 5),
                                duration: CMTime(value: 9, timescale: 10))
        let piece = try XCTUnwrap(AppleSpeechTranscriber.timedPiece("会議です。", range: range))
        XCTAssertEqual(piece.audioRange, 9_600..<24_000)
        XCTAssertEqual(piece.text, "会議です。")
        XCTAssertNil(AppleSpeechTranscriber.sampleOffset(.invalid))
        XCTAssertNil(AppleSpeechTranscriber.sampleOffset(CMTime(value: -1, timescale: 5)))
        XCTAssertThrowsError(try AppleSpeechTranscriber.timedPiece("文字", range: .invalid))
        XCTAssertNil(try AppleSpeechTranscriber.timedPiece("  ", range: .invalid))
    }

    /// Run with a local 16 kHz mono speech fixture and the Japanese asset installed.
    @MainActor
    func testInstalledRecognizerStreamsTimedJapanesePhrase() async throws {
        guard let path = ProcessInfo.processInfo.environment["HTD_APPLE_SPEECH_SMOKE_FIXTURE"] else {
            throw XCTSkip("No local Japanese speech fixture configured")
        }
        let audio = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        XCTAssertEqual(audio.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(audio.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat,
                                                    frameCapacity: AVAudioFrameCount(audio.length)))
        try audio.read(into: buffer)
        let samples = Array(UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData?[0]),
                                                count: Int(buffer.frameLength)))
        let recognizer = AppleSpeechTranscriber()
        try await recognizer.prepare()
        var updates: [MinutesStreamingUpdate] = []
        let firstUpdate = expectation(description: "SpeechAnalyzer emits text while input remains open")
        let (chunks, input) = AsyncStream<AudioClip>.makeStream()
        let task = Task {
            try await recognizer.transcribeMinutes(chunks, language: "ja") { update in
                if update.piece != nil, !updates.contains(where: { $0.piece != nil }) {
                    firstUpdate.fulfill()
                }
                updates.append(update)
            }
        }
        defer {
            task.cancel()
            input.finish()
        }
        let audioWithTrailingQuiet = samples + Array(repeating: Float.zero, count: 32_000)
        for offset in stride(from: 0, to: audioWithTrailingQuiet.count, by: 1_600) {
            let end = min(offset + 1_600, audioWithTrailingQuiet.count)
            input.yield(AudioClip(samples: Array(audioWithTrailingQuiet[offset..<end])))
        }
        await fulfillment(of: [firstUpdate], timeout: 5)
        input.finish()
        try await task.value
        let first = try XCTUnwrap(updates.first(where: { $0.isPhraseFinal && $0.piece != nil }))
        let piece = try XCTUnwrap(first.piece)
        XCTAssertGreaterThan(piece.audioRange.count, 0)
        XCTAssertLessThanOrEqual(piece.audioRange.upperBound, audioWithTrailingQuiet.count)
        XCTAssertEqual(updates.map(\.revision), Array(1...updates.count))
        XCTAssertNil(updates.last?.piece)
        XCTAssertEqual(updates.last?.processedThrough, audioWithTrailingQuiet.count)

        let finitePieces = try await recognizer.transcribeTimed(AudioClip(samples: samples), language: "ja")
        XCTAssertFalse(finitePieces.isEmpty)
        XCTAssertTrue(finitePieces.allSatisfy {
            $0.audioRange.lowerBound >= 0 && $0.audioRange.upperBound <= samples.count
        })
    }
}
#endif
