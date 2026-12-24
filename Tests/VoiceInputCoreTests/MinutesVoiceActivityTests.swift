import AVFoundation
import DictationCore
import XCTest
@testable import VoiceInputCore

final class MinutesVoiceActivityTests: XCTestCase {
    func testSpeechConfidenceHasAnUnknownBand() {
        XCTAssertEqual(SoundAnalysisMinutesVoiceActivity.classify(confidence: 0.65), .speech)
        XCTAssertEqual(SoundAnalysisMinutesVoiceActivity.classify(confidence: 0.35), .nonSpeech)
        XCTAssertEqual(SoundAnalysisMinutesVoiceActivity.classify(confidence: 0.50), .unknown)
        XCTAssertEqual(SoundAnalysisMinutesVoiceActivity.classify(confidence: .nan), .unknown)
    }

    func testTypingCorroboratesOnlyLowSpeechConfidence() {
        typealias Detector = SoundAnalysisMinutesVoiceActivity
        XCTAssertEqual(Detector.classify(confidence: 0.352, typingConfidence: 0.70).0, .nonSpeech)
        XCTAssertTrue(Detector.classify(confidence: 0.352, typingConfidence: 0.70).confidentlyNonSpeech)
        XCTAssertEqual(Detector.classify(confidence: 0.352, typingConfidence: 0.51).0, .unknown)
        XCTAssertEqual(Detector.classify(confidence: 0.40, typingConfidence: 0.95).0, .unknown)
        XCTAssertEqual(Detector.classify(confidence: 0.70, typingConfidence: 0.95).0, .speech)
        XCTAssertFalse(Detector.classify(confidence: 0.70, typingConfidence: 0.95).confidentlyNonSpeech)
    }

    @MainActor
    func testInstalledClassifierSeparatesSyntheticSpeechFromNoise() async throws {
        guard let path = ProcessInfo.processInfo.environment["HTD_APPLE_SPEECH_SMOKE_FIXTURE"] else {
            throw XCTSkip("No local Japanese speech fixture configured")
        }
        let audio = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        XCTAssertEqual(audio.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(audio.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat,
                                                    frameCapacity: AVAudioFrameCount(audio.length)))
        try audio.read(into: buffer)
        let voiced = Array(UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData?[0]),
                                               count: Int(buffer.frameLength)))
        let quiet = [Float](repeating: 0, count: 16_000)
        var seed: UInt32 = 99
        let white = (0..<16_000).map { _ -> Float in
            seed = 1_664_525 &* seed &+ 1_013_904_223
            return 0.12 * (Float(seed) / Float(UInt32.max) * 2 - 1)
        }
        var octave = [Float](repeating: 0, count: 8)
        let pink = white.enumerated().map { tick, value -> Float in
            let index = min((tick + 1).trailingZeroBitCount, octave.count - 1)
            octave[index] = value
            return octave.reduce(value, +) / 3
        }

        let onset = 4 * 16_000
        let samples = quiet + white + pink + quiet + voiced + quiet
        var updates: [MinutesVoiceActivityUpdate] = []
        let activity = try SoundAnalysisMinutesVoiceActivity(
            onUpdate: { updates.append($0) },
            onFailure: { XCTFail("Sound classifier reported a streaming failure") }
        )
        defer { activity.cancel() }
        for offset in stride(from: 0, to: samples.count, by: 1_600) {
            let end = min(samples.count, offset + 1_600)
            try activity.submit(ContinuousAudioWindow(audioRange: offset..<end,
                                                       clip: AudioClip(samples: Array(samples[offset..<end]))))
            try await Task.sleep(for: .milliseconds(75))
        }
        let preSpeech = updates.filter { $0.audioRange.upperBound <= onset }
        XCTAssertGreaterThanOrEqual(preSpeech.count, 12)
        XCTAssertEqual(preSpeech.filter { $0.state == .speech }.count, 0)
        let firstSpeech = try XCTUnwrap(updates.first { $0.state == .speech })
        XCTAssertLessThanOrEqual(firstSpeech.audioRange.upperBound - onset, 8_000)
    }
}
