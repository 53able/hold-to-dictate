import DictationCore
import XCTest
@testable import VoiceInputCore

@MainActor
final class MinutesSkippedAudioTests: XCTestCase {
    func testFinalDrainRecoversShortSoundAndPartialFrame() throws {
        let (coordinator, capture) = try start()
        let source = pulse(count: 960) + silence(count: 4_800) + pulse(count: 160)
        capture.addSamples(source)

        coordinator.stop()

        let recovery = try XCTUnwrap(coordinator.recovery())
        XCTAssertEqual(recovery.audio.map(\.audioRange), [0..<source.count])
        XCTAssertEqual(recovery.audio.flatMap(\.clip.samples), source)
        XCTAssertTrue(recovery.pending.isEmpty)
        XCTAssertNil(recovery.draft)
        XCTAssertEqual(capture.stopRequests, [false])
    }

    func testShortSoundBeforeRecognitionRemainsInRecovery() async throws {
        let (coordinator, capture) = try start()
        let prefix = pulse(count: 960) + silence(count: 4_800)
        let source = prefix + pulse(count: 2_400) + silence(count: 7_840)
        capture.addSamples(source)
        coordinator.update()
        coordinator.update()
        for _ in 0..<100 {
            if coordinator.snapshot.draft != nil { break }
            await Task.yield()
        }
        coordinator.stop()
        for _ in 0..<100 {
            if !coordinator.snapshot.isFinishing { break }
            coordinator.update()
            await Task.yield()
        }

        let recovery = try XCTUnwrap(coordinator.recovery())
        XCTAssertEqual(recovery.pending, ["確認"])
        XCTAssertEqual(recovery.audio.map(\.audioRange), [0..<4_320])
        XCTAssertEqual(recovery.audio.flatMap(\.clip.samples), Array(source.prefix(4_320)))
    }

    func testRepeatedShortSoundsChargeBudgetAndKeepOverflowOnce() throws {
        let (coordinator, capture) = try start()
        let pulseSize = 480
        let chunk = pulse(count: pulseSize) + silence(count: 16_000 - pulseSize)
        let chunks = 122
        for _ in 0..<chunks {
            guard coordinator.snapshot.isRecording else { break }
            capture.addSamples(chunk)
            coordinator.update()
        }

        XCTAssertEqual(coordinator.snapshot.stopReason, .recoveryCapacity)
        XCTAssertEqual(capture.stopRequests, [false])
        let recovery = try XCTUnwrap(coordinator.recovery())
        let captured = try XCTUnwrap(capture.id.flatMap { capture.status(id: $0)?.capturedThrough })
        var previousEnd = 0
        var nextPulse = 0
        for window in recovery.audio {
            XCTAssertGreaterThanOrEqual(window.audioRange.lowerBound, previousEnd)
            XCTAssertEqual(window.clip.samples, window.audioRange.map { chunk[$0 % chunk.count] })
            if window.audioRange.contains(nextPulse) {
                XCTAssertTrue(window.audioRange.contains(nextPulse + pulseSize - 1))
                nextPulse += chunk.count
            }
            previousEnd = window.audioRange.upperBound
        }
        XCTAssertEqual(nextPulse, captured)
        XCTAssertEqual(coordinator.recovery()?.audio.map(\.audioRange), recovery.audio.map(\.audioRange))
    }

    func testClassifiedNonSpeechRetainsOriginalEnergeticPulse() throws {
        let activity = QuietActivity()
        let (coordinator, capture) = try start(activity: activity)
        // Establish continuous quiet evidence before injecting an energetic
        // sound the detector has explicitly classified as non-speech.
        for second in 0..<6 {
            let source = second == 3 ? pulse(count: 960) + silence(count: 15_040) : silence(count: 16_000)
            capture.addSamples(source)
            coordinator.update()
        }
        coordinator.stop()
        for _ in 0..<6 { coordinator.update() }
        XCTAssertFalse(coordinator.snapshot.isFinishing)
        let recovered = try XCTUnwrap(coordinator.recovery()?.audio)
        let expected = pulse(count: 960)
        let range = 48_000..<48_960
        let window = try XCTUnwrap(recovered.first { $0.audioRange.contains(range.lowerBound) })
        let offset = range.lowerBound - window.audioRange.lowerBound
        XCTAssertEqual(Array(window.clip.samples[offset..<(offset + expected.count)]), expected)
    }

    private func start(activity: QuietActivity? = nil) throws -> (MinutesCoordinator, TestCapture) {
        let capture = TestCapture()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: capture, judge: nil, now: { .now }, automaticUpdates: false,
            activityFactory: activity.map { detector in
                { update, _ in
                    detector.onUpdate = update
                    return detector
                }
            }
        )
        try coordinator.start(mode: .silence(.init()), transcriber: TestRecognizer(), language: "ja")
        return (coordinator, capture)
    }

    private func pulse(count: Int) -> [Float] { [Float](repeating: 0.1, count: count) }
    private func silence(count: Int) -> [Float] { [Float](repeating: 0, count: count) }

    private struct TestRecognizer: Transcriber {
        func prepare() async throws {}
        func transcribe(_ clip: AudioClip, language: String?) async throws -> String { "確認" }
    }

    private final class QuietActivity: MinutesVoiceActivity {
        var onUpdate: ((MinutesVoiceActivityUpdate) -> Void)?

        func submit(_ window: ContinuousAudioWindow) throws {
            onUpdate?(.init(audioRange: window.audioRange, state: .nonSpeech, confidentlyNonSpeech: true))
        }

        func cancel() {}
    }
}
