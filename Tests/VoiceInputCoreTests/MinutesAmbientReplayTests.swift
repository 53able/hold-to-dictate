import AVFoundation
import DictationCore
import XCTest
@testable import VoiceInputCore

final class MinutesAmbientReplayTests: XCTestCase {
    private static let sampleRate = 16_000

    /// Set HTD_AMBIENT_AUDIO to a mono 16 kHz WAV. An optional HTD_QUIET_SPEECH WAV
    /// replaces the ambient samples briefly during the inactivity warning.
    /// Set HTD_AMBIENT_ENGINE to apple or whisper to include speech recognition.
    @MainActor
    func testInactivityWithAmbientAudio() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let ambientPath = environment["HTD_AMBIENT_AUDIO"] else {
            throw XCTSkip("Set HTD_AMBIENT_AUDIO to run the real-time inactivity check")
        }
        let ambient = try RingAudio(path: ambientPath)
        let speech = try environment["HTD_QUIET_SPEECH"].map { try RingAudio(path: $0) }
        let engine = environment["HTD_AMBIENT_ENGINE"]
        let recognizer = try makeRecognizer(engine)
        try await recognizer.prepare()
        let capture = TestCapture()
        let clock = ContinuousClock()
        let blockSize = Self.sampleRate / 10
        let speechStart = 305 * Self.sampleRate
        var speechObservations = 0
        var detectorFailures = 0
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: capture, judge: nil,
            now: { clock.now }, automaticUpdates: true,
            activityFactory: { forwardUpdate, forwardFailure in
                try SoundAnalysisMinutesVoiceActivity(onUpdate: { observation in
                    if observation.state == .speech { speechObservations += 1 }
                    forwardUpdate(observation)
                }, onFailure: {
                    detectorFailures += 1
                    forwardFailure()
                })
            }
        )
        var warningAt: Duration?
        var stoppedAt: Duration?
        var warnings = 0
        var previousWarning: MinutesStopPolicy.Warning?
        coordinator.onChange = { state in
            guard let start = state.startedAt else { return }
            let elapsed = start.duration(to: clock.now)
            if let warning = state.warning, warning.reason == .inactivity, warning != previousWarning {
                warningAt = warningAt ?? elapsed
                warnings += 1
            }
            previousWarning = state.warning
            if state.stopReason != nil, stoppedAt == nil { stoppedAt = elapsed }
        }

        try coordinator.start(mode: .silence(.init()), transcriber: recognizer, language: "ja")
        let start = try XCTUnwrap(coordinator.snapshot.startedAt)
        var injected = 0
        var resumed = false
        while coordinator.snapshot.isRecording, clock.now < start.advanced(by: .seconds(360)) {
            let next = injected + blockSize
            try await Task.sleep(until: start.advanced(by: .microseconds(Int64(next) * 1_000_000 / Int64(Self.sampleRate))),
                                 clock: clock)
            guard coordinator.snapshot.isRecording else { break }
            let samples = if let speech, injected >= speechStart, !speech.isAtEnd {
                try speech.read(count: blockSize, looping: false)
            } else {
                try ambient.read(count: blockSize, looping: true)
            }
            capture.addSamples(samples)
            injected = next
            if speech != nil, injected > speechStart, warningAt != nil, speechObservations > 0,
               coordinator.snapshot.warning == nil, !coordinator.snapshot.activityMonitoringDegraded {
                resumed = true
                break
            }
        }
        let outcome = coordinator.snapshot.stopReason
        if coordinator.snapshot.isRecording { coordinator.stop() }
        let finishDeadline = clock.now.advanced(by: .seconds(5))
        while coordinator.snapshot.isFinishing, clock.now < finishDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        print("ambient engine", engine ?? "coverage", "outcome", String(describing: outcome),
              "injected seconds", Double(injected) / Double(Self.sampleRate),
              "warning", String(describing: warningAt), "stop", String(describing: stoppedAt),
              "warnings", warnings, "speech observations", speechObservations,
              "detector failures", detectorFailures, "resumed", resumed)
        XCTAssertFalse(coordinator.snapshot.isFinishing)
        XCTAssertEqual(detectorFailures, 0)
        XCTAssertEqual(warnings, 1)
        let warning = try XCTUnwrap(warningAt)
        XCTAssertTrue((.seconds(300)...Duration.seconds(302)).contains(warning))
        if speech != nil {
            XCTAssertTrue(resumed)
            XCTAssertNil(outcome)
        } else {
            let stop = try XCTUnwrap(stoppedAt)
            XCTAssertEqual(outcome, .inactivity)
            XCTAssertTrue((.seconds(330)...Duration.seconds(332)).contains(stop))
            XCTAssertEqual(speechObservations, 0)
        }
    }

    private final class RingAudio {
        private let file: AVAudioFile
        private let buffer: AVAudioPCMBuffer
        var isAtEnd: Bool { file.framePosition >= file.length }

        init(path: String) throws {
            file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
            guard file.processingFormat.sampleRate == Double(MinutesAmbientReplayTests.sampleRate),
                  file.processingFormat.channelCount == 1, file.length > 0 else { throw FixtureError.invalidFormat }
            buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1_600))
        }

        func read(count: Int, looping: Bool) throws -> [Float] {
            var output: [Float] = []
            while output.count < count {
                if isAtEnd {
                    guard looping else { break }
                    file.framePosition = 0
                }
                try file.read(into: buffer, frameCount: AVAudioFrameCount(count - output.count))
                guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else {
                    throw FixtureError.invalidFormat
                }
                output.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            }
            output.append(contentsOf: repeatElement(0, count: count - output.count))
            return output
        }
    }

    @MainActor
    private func makeRecognizer(_ engine: String?) throws -> any Transcriber {
        switch engine {
        case nil:
            return CoverageRecognizer()
        case "whisper":
            return WhisperKitTranscriber()
        case "apple":
            #if compiler(>=6.2)
            if #available(macOS 26, *) { return AppleSpeechTranscriber() }
            #endif
            throw FixtureError.unavailableRecognizer
        default:
            throw FixtureError.unavailableRecognizer
        }
    }

    private enum FixtureError: Error {
        case invalidFormat
        case unavailableRecognizer
    }

    /// Emulate alignment over the input to exercise recording and speech
    /// classification without unrelated transcription failures or recovery limits.
    private struct CoverageRecognizer: MinutesStreamingTranscriber {
        func prepare() async throws {}
        func transcribe(_ clip: AudioClip, language: String?) async throws -> String { "確認" }

        func transcribeMinutes(_ input: AsyncStream<AudioClip>, language: String?,
                               onUpdate: @escaping @MainActor @Sendable (MinutesStreamingUpdate) -> Void) async throws {
            var start = 0
            var end = 0
            var revision = 0
            for await clip in input {
                try Task.checkCancellation()
                end += clip.samples.count
                if end - start >= MinutesAmbientReplayTests.sampleRate {
                    revision += 1
                    await onUpdate(Self.update(from: start, to: end, revision: revision))
                    start = end
                }
            }
            if start < end {
                await onUpdate(Self.update(from: start, to: end, revision: revision + 1))
            }
        }

        private static func update(from start: Int, to end: Int, revision: Int) -> MinutesStreamingUpdate {
            MinutesStreamingUpdate(piece: .init(audioRange: start..<end, text: "確認"),
                                   isPhraseFinal: true, revision: revision, processedThrough: end)
        }
    }
}
