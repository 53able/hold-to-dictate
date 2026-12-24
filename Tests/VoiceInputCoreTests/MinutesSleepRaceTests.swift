import AppKit
import DictationCore
import XCTest
@testable import VoiceInputCore

@MainActor
final class MinutesSleepRaceTests: XCTestCase {
    func testWakeWithoutSleepStopsExistingCaptureBeforeReopening() throws {
        let center = NotificationCenter()
        let protection = MinutesProtection(notifications: center, permitsSleepOnly: true)
        let input = TestCapture()
        let coordinator = MinutesCoordinator(protection: protection, recorder: input, judge: nil, now: { .now })
        try coordinator.start(mode: .silence(.init()), transcriber: Recognition(), language: "ja")
        let originals: [Float] = [0.02, -0.03, 0.01]
        input.addSamples(originals)
        input.onStop = {
            center.post(name: NSWorkspace.didWakeNotification, object: nil)
            XCTAssertFalse(protection.state.allowsRecording)
            XCTAssertNil(coordinator.recovery())
        }
        defer { input.onStop = nil }

        center.post(name: NSWorkspace.didWakeNotification, object: nil)

        XCTAssertEqual(input.stopRequests, [true])
        XCTAssertEqual(coordinator.snapshot.stopReason, .protection)
        XCTAssertFalse(coordinator.snapshot.isRecording)
        XCTAssertTrue(coordinator.snapshot.allowsRecording)
        assertOriginalAudio(try XCTUnwrap(coordinator.recovery()?.audio), startsAt: 0, originals: originals)
    }

    func testSleepAtWarningDeadlinePreservesRawAudioAndInvalidatesWarningAfterWake() throws {
        for reason in [MinutesStopPolicy.Reason.inactivity, .duration] {
            let center = NotificationCenter()
            let protection = MinutesProtection(notifications: center, permitsSleepOnly: true)
            let input = TestCapture()
            let start = ContinuousClock.now
            var instant = start
            let coordinator = MinutesCoordinator(
                protection: protection, recorder: input, judge: nil, now: { instant },
                activityFactory: { update, _ in QuietActivity(update: update) }
            )
            try coordinator.start(mode: .silence(.init()), transcriber: Recognition(), language: "ja")
            if reason == .inactivity {
                for elapsed in 0...300 {
                    instant = start.advanced(by: .seconds(elapsed))
                    input.addSilence()
                    coordinator.update()
                }
            } else {
                instant = start.advanced(by: .seconds(3_600))
                coordinator.update()
            }
            let warning = try XCTUnwrap(coordinator.snapshot.warning)
            XCTAssertEqual(warning.reason, reason)
            let id = try XCTUnwrap(input.id)
            let sourceOffset = try XCTUnwrap(input.status(id: id)?.capturedThrough)
            let originals: [Float] = (0..<1_600).map { $0.isMultiple(of: 2) ? 0.0125 : -0.035 }
            input.addSamples(originals)
            instant = warning.deadline

            center.post(name: NSWorkspace.willSleepNotification, object: nil)
            coordinator.respond(.continueRecording, to: warning)
            coordinator.update()
            center.post(name: NSWorkspace.willSleepNotification, object: nil)
            input.addSamples([0.8])
            XCTAssertEqual(input.stopRequests, [true])
            XCTAssertEqual(coordinator.snapshot.stopReason, .protection)
            XCTAssertFalse(coordinator.snapshot.allowsRecording)
            XCTAssertNil(coordinator.snapshot.warning)
            XCTAssertNil(coordinator.recovery())
            XCTAssertThrowsError(try coordinator.start(mode: .silence(.init()), transcriber: Recognition(),
                                                       language: "ja"))

            center.post(name: NSWorkspace.didWakeNotification, object: nil)
            XCTAssertTrue(coordinator.snapshot.allowsRecording)
            XCTAssertFalse(coordinator.snapshot.isRecording)
            XCTAssertFalse(coordinator.snapshot.isFinishing)
            XCTAssertEqual(coordinator.snapshot.stopReason, .protection)
            let recovered = try XCTUnwrap(coordinator.recovery()?.audio)
            let recoveredStart = try XCTUnwrap(recovered.first?.audioRange.lowerBound)
            let retainedSilence = sourceOffset - recoveredStart
            XCTAssertTrue((0...16_000).contains(retainedSilence))
            let expectedAudio = [Float](repeating: 0, count: max(0, retainedSilence)) + originals
            assertOriginalAudio(recovered, startsAt: recoveredStart, originals: expectedAudio)
            XCTAssertEqual(coordinator.claimRecovery()?.audio.map(\.audioRange), recovered.map(\.audioRange))
            XCTAssertTrue(coordinator.discardRecovery())

            try coordinator.start(mode: .silence(.init()), transcriber: Recognition(), language: "ja")
            coordinator.respond(.stopNow, to: warning)
            coordinator.respond(.continueRecording, to: warning)
            XCTAssertTrue(coordinator.snapshot.isRecording)
            XCTAssertNil(coordinator.snapshot.warning)
            XCTAssertEqual(input.stopRequests, [true])
            coordinator.stop()
            XCTAssertEqual(input.stopRequests, [true, false])
        }
    }

    func testSleepInsideCaptureStartSealsInputUntilLateGrantIsReleased() throws {
        let center = NotificationCenter()
        let input = TestCapture()
        let originals: [Float] = [0.01, -0.02, 0.03]
        input.samplesBeforeStartCallback = originals
        input.samplesAfterStartCallback = [0.9]
        input.onStart = {
            center.post(name: NSWorkspace.willSleepNotification, object: nil)
            center.post(name: NSWorkspace.didWakeNotification, object: nil)
        }
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: center, permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now }
        )

        XCTAssertThrowsError(try coordinator.start(mode: .silence(.init()), transcriber: Recognition(),
                                                   language: "ja"))
        XCTAssertFalse(coordinator.snapshot.isRecording)
        XCTAssertTrue(coordinator.snapshot.allowsRecording)
        XCTAssertEqual(coordinator.snapshot.stopReason, .protection)
        XCTAssertEqual(input.stopRequests, [true])
        assertOriginalAudio(try XCTUnwrap(coordinator.recovery()?.audio), startsAt: 0, originals: originals)
    }

    func testSleepDuringManualFinishRejectsLateJudgmentAndKeepsDraftAfterWake() async throws {
        let center = NotificationCenter()
        let input = TestCapture()
        let model = SuspendedJudgment()
        defer { model.finish() }
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: center, permitsSleepOnly: true),
            recorder: input, judge: { _ in await model.evaluate() }, now: { .now }
        )
        try coordinator.start(mode: .contextual, transcriber: Recognition(), language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        let waitUntil = ContinuousClock.now.advanced(by: .seconds(2))
        while !model.isWaiting, ContinuousClock.now < waitUntil {
            try await Task.sleep(for: .milliseconds(1))
        }
        guard model.isWaiting else {
            XCTFail("Expected a judgment in flight")
            return
        }
        XCTAssertEqual(coordinator.snapshot.draft, "会議を始めます")
        coordinator.stop()
        XCTAssertTrue(coordinator.snapshot.isFinishing)
        XCTAssertEqual(input.stopRequests, [false])

        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(coordinator.snapshot.isFinishing)
        XCTAssertNil(coordinator.snapshot.draft)
        XCTAssertNil(coordinator.confirmedMinutes)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(coordinator.snapshot.stopReason, .protection)
        XCTAssertEqual(coordinator.recovery()?.draft, "会議を始めます")
        model.finish()
        await model.waitUntilReturned()
        await Task.yield()
        XCTAssertEqual(coordinator.recovery()?.draft, "会議を始めます")
        XCTAssertNil(coordinator.confirmedMinutes)

        // The recognition coordinator keeps its judgment slot until the late task returns.
        // A second start after explicit discard proves that the task actually returned.
        XCTAssertTrue(coordinator.discardRecovery())
        let retryUntil = ContinuousClock.now.advanced(by: .seconds(2))
        while true {
            do {
                try coordinator.start(mode: .silence(.init()), transcriber: Recognition(), language: "ja")
                break
            } catch MinutesCoordinator.StartError.sessionBusy where ContinuousClock.now < retryUntil {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        XCTAssertNil(coordinator.confirmedMinutes)
        XCTAssertNil(coordinator.snapshot.draft)
        XCTAssertEqual(input.stopRequests, [false])
        coordinator.stop()
    }

    func testSleepWhileSpeechRecognitionWaitsPreventsLateResultAndRetainsOriginalAudio() async throws {
        let center = NotificationCenter()
        let input = TestCapture()
        let recognition = StreamingRecognition()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: center, permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now }
        )
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")
        let submitted: [Float] = (0..<1_600).map { $0.isMultiple(of: 2) ? 0.04 : -0.03 }
        input.addSamples(submitted)
        coordinator.update()
        let waitUntil = ContinuousClock.now.advanced(by: .seconds(2))
        while recognition.receivedSamples == 0, ContinuousClock.now < waitUntil {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(recognition.receivedSamples, submitted.count)
        let pending: [Float] = [0.01, -0.02, 0.025]
        input.addSamples(pending)

        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(coordinator.snapshot.isRecording)
        XCTAssertNil(coordinator.recovery())
        try recognition.reportLatePhrase()
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try recognition.reportLatePhrase()

        XCTAssertEqual(input.stopRequests, [true])
        let recovery = try XCTUnwrap(coordinator.recovery())
        XCTAssertTrue(recovery.pending.isEmpty)
        XCTAssertNil(recovery.draft)
        assertOriginalAudio(recovery.audio, startsAt: 0, originals: submitted + pending)
    }

    private func assertOriginalAudio(_ windows: [ContinuousAudioWindow], startsAt start: Int, originals: [Float],
                                     file: StaticString = #filePath, line: UInt = #line) {
        var next = start
        for window in windows {
            XCTAssertEqual(window.audioRange, next..<(next + window.clip.samples.count), file: file, line: line)
            next = window.audioRange.upperBound
        }
        XCTAssertEqual(next, start + originals.count, file: file, line: line)
        let samples = windows.lazy.flatMap(\.clip.samples)
        XCTAssertTrue(samples.elementsEqual(originals, by: { $0.bitPattern == $1.bitPattern }),
                      "Recovered audio differs from the original samples", file: file, line: line)
    }

    private struct Recognition: Transcriber {
        func prepare() async throws {}
        func transcribe(_ clip: AudioClip, language: String?) async throws -> String { "会議を始めます" }
    }

    @MainActor
    private final class StreamingRecognition: MinutesStreamingTranscriber {
        private var report: (@MainActor @Sendable (MinutesStreamingUpdate) -> Void)?
        private(set) var receivedSamples = 0

        func prepare() async throws {}
        func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
            XCTFail("Expected streaming recognition")
            return ""
        }

        func transcribeMinutes(_ input: AsyncStream<AudioClip>, language: String?,
                               onUpdate: @escaping @MainActor @Sendable (MinutesStreamingUpdate) -> Void) async throws {
            report = onUpdate
            for await clip in input { receivedSamples += clip.samples.count }
        }

        func reportLatePhrase() throws {
            let report = try XCTUnwrap(report)
            report(.init(piece: .init(audioRange: 0..<receivedSamples, text: "遅れて届いた認識"),
                         isPhraseFinal: true, revision: 1, processedThrough: receivedSamples))
        }
    }

    @MainActor
    private final class QuietActivity: MinutesVoiceActivity {
        let update: (MinutesVoiceActivityUpdate) -> Void

        init(update: @escaping (MinutesVoiceActivityUpdate) -> Void) {
            self.update = update
        }

        func submit(_ window: ContinuousAudioWindow) throws {
            update(.init(audioRange: window.audioRange, state: .nonSpeech))
        }

        func cancel() {}
    }

    @MainActor
    private final class SuspendedJudgment {
        private var answer: CheckedContinuation<MinutesConfirmation.Decision, Never>?
        private var finished = false
        private var returned = false
        private var returnWaiter: CheckedContinuation<Void, Never>?
        var isWaiting: Bool { answer != nil }

        func evaluate() async -> MinutesConfirmation.Decision {
            defer {
                returned = true
                returnWaiter?.resume()
                returnWaiter = nil
            }
            if finished { return .wait }
            return await withCheckedContinuation { answer = $0 }
        }

        func waitUntilReturned() async {
            if returned { return }
            await withCheckedContinuation { returnWaiter = $0 }
        }

        func finish() {
            finished = true
            answer?.resume(returning: .confirm(pieceCount: 1, leadingBreak: .line))
            answer = nil
        }
    }
}
