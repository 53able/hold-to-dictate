import AppKit
import DictationCore
import Foundation
import XCTest
@testable import VoiceInputCore

@MainActor
final class MinutesCoordinatorTests: XCTestCase {
    func testOverlayUsesContextAndRestoresSavedSilenceSettings() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.minutesSilence = .init(preset: .slow)
        settings.minutesOverlay = true
        XCTAssertEqual(settings.minutesConfirmationMode, .contextual)
        settings.minutesOverlay = false
        XCTAssertEqual(settings.minutesConfirmationMode, .silence(.init(preset: .slow)))
    }

    func testOverlayConfirmsOnceDuringContinuousSpeechRegardlessOfSavedSilenceSettings() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.minutesOverlay = true

        for lineTenths in [3, 30] {
            settings.minutesSilence = .init(lineTenths: lineTenths, paragraphTenths: 50)
            let input = TestCapture()
            let recognition = ControlledStreamingRecognition()
            let model = DelayedJudgment()
            var instant = ContinuousClock().now
            let coordinator = MinutesCoordinator(
                protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
                recorder: input, judge: { request in await model.evaluate(request) }, now: { instant }
            )
            try coordinator.start(mode: settings.minutesConfirmationMode, transcriber: recognition, language: "ja")

            for revision in 1...100 {
                instant = instant.advanced(by: .milliseconds(100))
                input.addSamples(Array(repeating: 0.05, count: 1_600))
                coordinator.update()
                let end = revision * 1_600
                await recognition.waitUntilReceived(end)
                if revision == 1 {
                    await recognition.send("以上です", range: 0..<end, revision: revision, final: true, through: end)
                    await model.waitUntilStarted()
                } else {
                    await recognition.send(String(repeating: "続き", count: revision - 1), range: 1_600..<end,
                                           revision: revision, through: 1_600)
                }
                if revision == 6 {
                    let calls = await model.calls
                    XCTAssertEqual(calls, 1)
                    XCTAssertNil(coordinator.confirmedMinutes)
                    await model.reply()
                    await eventually { coordinator.confirmedMinutes == "以上です" }
                }
            }
            let calls = await model.calls
            XCTAssertEqual(calls, 1)
            XCTAssertTrue(coordinator.snapshot.isRecording)
            XCTAssertEqual(coordinator.snapshot.pendingCount, 1)
            XCTAssertEqual(coordinator.confirmedMinutes, "以上です")
            coordinator.stop()
            await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
        }
    }

    func testLocalContextWaitsAcrossSilenceThenCommitsContinuation() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { request in
                request.pieces.count == 1 ? .wait : .confirm(pieceCount: 2, leadingBreak: .line)
            }, now: { ContinuousClock().now }
        )
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")
        XCTAssertTrue(coordinator.setMode(.contextual))
        input.addVoice()
        coordinator.update()
        for _ in 0..<6 {
            input.addSilence()
            coordinator.update()
        }
        await recognition.waitUntilReceived(112_000)
        await recognition.send("日程は", range: 0..<16_000, revision: 1, final: true, through: 112_000)
        input.addVoice()
        coordinator.update()
        await recognition.waitUntilReceived(128_000)
        XCTAssertNil(coordinator.confirmedMinutes)
        XCTAssertEqual(coordinator.snapshot.draft, "日程は")
        await recognition.send("明日です", range: 112_000..<128_000, revision: 2, final: true, through: 128_000)
        await eventually { coordinator.confirmedMinutes != nil }
        XCTAssertEqual(coordinator.confirmedMinutes, "日程は明日です")
        XCTAssertTrue(coordinator.snapshot.isRecording)
        coordinator.stop()
        await eventually { !coordinator.snapshot.isFinishing }
    }

    func testContextualWaitIsWrittenOnceAfterSustainedSilence() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let activity = TestVoiceActivity()
        let start = ContinuousClock.now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { _ in .wait }, now: { instant }, activityFactory: activity.make
        )
        try coordinator.start(mode: .contextual, transcriber: recognition, language: "ja")
        // Room noise above the energy gate, so only the classifier can call it quiet.
        func tick(_ index: Int, _ state: MinutesVoiceActivityUpdate.State) {
            instant = start + .milliseconds(100 * index)
            input.addSamples([Float](repeating: 0.004, count: 1_600))
            coordinator.update()
            activity.send(state, range: (index * 1_600)..<((index + 1) * 1_600))
            coordinator.update()
        }
        for index in 0..<10 { tick(index, .speech) }
        await recognition.waitUntilReceived(16_000)
        await recognition.send("エアロビクスをやってる", range: 0..<8_000, revision: 1, final: true, through: 8_000)
        await recognition.send("みんなで", range: 8_000..<16_000, revision: 2)
        for index in 10..<45 { tick(index, .nonSpeech) }
        XCTAssertNil(coordinator.confirmedMinutes, "Provisional text is still being recognized")

        await recognition.send("みんなで", range: 8_000..<16_000, revision: 3, final: true, through: 16_000)
        await eventually { coordinator.update(); return coordinator.confirmedMinutes != nil }
        XCTAssertEqual(coordinator.confirmedMinutes, "エアロビクスをやってるみんなで")
        XCTAssertNil(coordinator.snapshot.draft)
        XCTAssertFalse(coordinator.snapshot.judgmentFailed)

        // A new phrase waits for its own silence and starts a new line.
        for index in 45..<50 { tick(index, .speech) }
        await recognition.send("それで", range: 72_000..<80_000, revision: 4, final: true, through: 80_000)
        for index in 50..<78 { tick(index, .nonSpeech) }
        XCTAssertEqual(coordinator.snapshot.pendingCount, 1)
        for index in 78..<81 { tick(index, .nonSpeech) }
        await eventually { coordinator.update(); return coordinator.snapshot.pendingCount == 2 }
        XCTAssertEqual(coordinator.confirmedMinutes, "エアロビクスをやってるみんなで\nそれで")
        XCTAssertTrue(coordinator.snapshot.isRecording)
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
    }

    func testContextualSilenceWithoutDetectorStartsAtLatestRecognition() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let start = ContinuousClock.now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { _ in .wait }, now: { instant }
        )
        try coordinator.start(mode: .contextual, transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        await recognition.waitUntilReceived(16_000)
        instant = start + .seconds(10)
        await recognition.send("日程は", range: 0..<16_000, revision: 1, final: true, through: 16_000)
        instant = start + .milliseconds(12_900)
        for _ in 0..<5 {
            coordinator.update()
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(coordinator.confirmedMinutes)
        instant = start + .seconds(13)
        await eventually { coordinator.update(); return coordinator.confirmedMinutes == "日程は" }
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
    }

    func testContextualBatchWithoutDetectorWaitsWhileSpeechContinues() async throws {
        let input = TestCapture()
        let start = ContinuousClock.now
        var instant = start
        var confirmedBySilence: [Range<Int>] = []
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { _ in .wait }, now: { instant }
        )
        coordinator.onReplayEvent = {
            if case let .confirmed(nil, range, _) = $0 { confirmedBySilence.append(range) }
        }
        try coordinator.start(mode: .contextual, transcriber: ImmediateRecognition(), language: "ja")
        input.addVoice()
        input.addSilence()
        for _ in 0..<2 { coordinator.update() }
        await eventually { coordinator.update(); return coordinator.snapshot.draft == "日程については" }

        // Unbroken speech stays in the assembler, so no new text arrives for five seconds.
        for tick in 1...50 {
            instant = start + .milliseconds(100 * tick)
            input.addSamples([Float](repeating: 0.05, count: 1_600))
            coordinator.update()
            await Task.yield()
        }
        XCTAssertNil(coordinator.confirmedMinutes)

        for tick in 51...100 {
            instant = start + .milliseconds(100 * tick)
            input.addSamples([Float](repeating: 0, count: 1_600))
            coordinator.update()
            try await Task.sleep(for: .milliseconds(1))
        }
        await eventually { coordinator.update(); return coordinator.confirmedMinutes != nil }
        XCTAssertEqual(coordinator.confirmedMinutes, "日程については日程については")
        XCTAssertEqual(confirmedBySilence.count, 1)
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
    }

    func testContextualStreamWithoutDetectorDoesNotMistakeStalledRecognitionForSilence() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let activity = TestVoiceActivity()
        let start = ContinuousClock.now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { _ in .wait }, now: { instant }, activityFactory: activity.make
        )
        try coordinator.start(mode: .contextual, transcriber: recognition, language: "ja")
        func tick(_ index: Int, _ state: MinutesVoiceActivityUpdate.State, level: Float) {
            instant = start + .milliseconds(100 * index)
            input.addSamples([Float](repeating: level, count: 1_600))
            coordinator.update()
            activity.send(state, range: (index * 1_600)..<((index + 1) * 1_600))
            coordinator.update()
        }
        for index in 0..<10 { tick(index, .speech, level: 0.05) }
        await recognition.waitUntilReceived(16_000)
        await recognition.send("日程は", range: 0..<16_000, revision: 1, final: true, through: 16_000)
        // The classifier is unsure and the recognizer reports nothing, but someone is talking.
        for index in 10..<50 {
            tick(index, .unknown, level: 0.05)
            await Task.yield()
        }
        tick(50, .nonSpeech, level: 0.004)
        try await Task.sleep(for: .milliseconds(5))
        coordinator.update()
        XCTAssertNil(coordinator.confirmedMinutes)
        for index in 51..<81 { tick(index, .nonSpeech, level: 0.004) }
        await eventually { coordinator.update(); return coordinator.confirmedMinutes == "日程は" }
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
    }

    func testContextualSilenceIsNotPostponedForeverByOtherSounds() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let start = ContinuousClock.now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { _ in .wait }, now: { instant }
        )
        try coordinator.start(mode: .contextual, transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        await recognition.waitUntilReceived(16_000)
        await recognition.send("日程は", range: 0..<16_000, revision: 1, final: true, through: 16_000)
        // A loud sound every second that the recognizer never turns into text.
        for second in 1...20 {
            instant = start + .seconds(second)
            input.addSamples([Float](repeating: 0.05, count: 16_000))
            coordinator.update()
            let end = (second + 1) * 16_000
            await recognition.waitUntilReceived(end)
            await recognition.progress(through: end, revision: second + 1)
            if second == 14 { XCTAssertNil(coordinator.confirmedMinutes) }
        }
        XCTAssertEqual(coordinator.confirmedMinutes, "日程は")
        XCTAssertTrue(coordinator.snapshot.isRecording)
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
    }

    func testLockProtectsInFlightAndUndrainedAudioAndIgnoresLateRecognition() async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let recognition = DelayedRecognition()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let coordinator = MinutesCoordinator(protection: protection, recorder: input, judge: nil,
                                             now: { ContinuousClock().now })
        try coordinator.start(mode: .silence(.init()),
                              transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await recognition.waitUntilStarted()
        input.addVoice()

        lock.send(.locked)
        XCTAssertEqual(input.stops, [true])
        XCTAssertEqual(coordinator.snapshot.stopReason, .protection)
        XCTAssertNil(coordinator.recovery())
        lock.send(.unlocked)
        XCTAssertFalse(coordinator.snapshot.isRecording)
        XCTAssertEqual(coordinator.recovery()?.audio.map(\.audioRange), [0..<21_120, 21_120..<32_000, 32_000..<48_000])

        await recognition.reply("late result")
        await eventually { coordinator.discardRecovery() }
        XCTAssertTrue(coordinator.confirmedMinutes == nil)
        XCTAssertEqual(input.stops, [true])
    }

    func testSilencePolicyWritesOnlyAfterRecognizedSpeechAndQuietCoverage() async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let recognition = DelayedRecognition()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let coordinator = MinutesCoordinator(protection: protection, recorder: input, judge: nil,
                                             now: { ContinuousClock().now })
        try coordinator.start(mode: .silence(.init()),
                              transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await recognition.waitUntilStarted()
        XCTAssertTrue(coordinator.confirmedMinutes == nil)

        await recognition.reply("日程を決めます")
        await eventually {
            coordinator.update()
            return coordinator.confirmedMinutes != nil
        }
        XCTAssertEqual(coordinator.confirmedMinutes, "日程を決めます")
        coordinator.stop()
        XCTAssertFalse(coordinator.snapshot.isFinishing)
        XCTAssertEqual(coordinator.recovery()?.pending, ["日程を決めます"])
        XCTAssertTrue(coordinator.recovery()?.audio.isEmpty == true)
    }

    func testLocalMinutesStayAvailableWhileRecordingAndAfterSleepWithoutRestart() async throws {
        let center = NotificationCenter()
        let input = TestCapture()
        let protection = MinutesProtection(notifications: center, permitsSleepOnly: true)
        let recognition = DelayedRecognition()
        let coordinator = MinutesCoordinator(protection: protection, recorder: input, judge: nil,
                                             now: { ContinuousClock().now })
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await recognition.waitUntilStarted()
        XCTAssertNil(coordinator.confirmedMinutes)
        await recognition.reply("議事録を記録します")
        await eventually {
            coordinator.update()
            return coordinator.confirmedMinutes != nil
        }
        XCTAssertEqual(coordinator.confirmedMinutes, "議事録を記録します")
        XCTAssertTrue(coordinator.snapshot.isRecording)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertNil(coordinator.confirmedMinutes)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertFalse(coordinator.snapshot.isRecording)
        XCTAssertEqual(coordinator.confirmedMinutes, "議事録を記録します")
        XCTAssertEqual(coordinator.recovery()?.pending, ["議事録を記録します"])
    }

    func testBatchStopFallsBackAfterWaitOrRepeatedFailure() async throws {
        for outcome in [FinalJudgmentProbe.Outcome.wait, .fail] {
            let input = TestCapture()
            let probe = FinalJudgmentProbe(outcome)
            let coordinator = MinutesCoordinator(
                protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
                recorder: input, judge: { try await probe.evaluate($0) }, now: { .now })
            let recognizer = ImmediateRecognition()
            try coordinator.start(mode: .contextual, transcriber: recognizer, language: "ja")
            input.addVoice()
            coordinator.stop()
            await eventually {
                coordinator.update()
                return !coordinator.snapshot.isFinishing
            }
            for _ in 0..<5 { coordinator.update() }

            let calls = await probe.calls
            XCTAssertEqual(calls, outcome == .wait ? 1 : 2)
            XCTAssertEqual(coordinator.confirmedMinutes, "日程については")
            XCTAssertNil(coordinator.recovery()?.draft)
            XCTAssertThrowsError(try coordinator.start(mode: .contextual, transcriber: recognizer, language: "ja"))
            XCTAssertTrue(coordinator.discardRecovery())
            XCTAssertNoThrow(try coordinator.start(mode: .contextual, transcriber: recognizer, language: "ja"))
            coordinator.stop()
        }
    }

    func testStopWaitsForLiveJudgmentThenRetriesRemainingDraftOnce() async throws {
        let input = TestCapture()
        let model = DelayedJudgment()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { await model.evaluate($0) }, now: { .now })
        try coordinator.start(mode: .contextual, transcriber: ImmediateRecognition(), language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await model.waitUntilStarted()

        coordinator.stop()
        XCTAssertTrue(coordinator.snapshot.isFinishing)
        await model.reply(.wait)
        await eventuallyAsync {
            coordinator.update()
            return await model.calls == 2
        }

        await model.reply(.wait)
        await eventually {
            coordinator.update()
            return !coordinator.snapshot.isFinishing
        }
        for _ in 0..<5 { coordinator.update() }
        let calls = await model.calls
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(coordinator.confirmedMinutes, "日程については")
        XCTAssertNil(coordinator.recovery()?.draft)
    }

    func testStreamEOFJudgesTheTailAfterConfirmingPrefixAndDrainsRemainder() async throws {
        let input = TestCapture()
        let probe = FinalJudgmentProbe(.confirmPrefix)
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { try await probe.evaluate($0) }, now: { .now })
        try coordinator.start(mode: .contextual, transcriber: EOFStreamingRecognition(), language: "ja")
        input.addVoice()
        coordinator.stop()
        await eventually {
            coordinator.update()
            return !coordinator.snapshot.isFinishing
        }
        for _ in 0..<5 { coordinator.update() }

        let calls = await probe.calls
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(coordinator.confirmedMinutes, "会議を始めます。\n日程については")
        XCTAssertNil(coordinator.recovery()?.draft)
    }

    func testStreamEOFConfirmsCompleteTailAfterPrefix() async throws {
        let input = TestCapture()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { _ in .confirm(pieceCount: 1, leadingBreak: .line) }, now: { .now })
        try coordinator.start(mode: .contextual, transcriber: EOFStreamingRecognition(), language: "ja")
        input.addVoice()
        coordinator.stop()
        await eventually {
            coordinator.update()
            return !coordinator.snapshot.isFinishing
        }

        XCTAssertEqual(coordinator.recovery()?.pending.count, 2)
        XCTAssertNil(coordinator.recovery()?.draft)
    }

    func testJudgmentJustBeforeDeadlineCanConfirmStableSpeech() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let model = DelayedJudgment()
        var instant = ContinuousClock.now
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { request in await model.evaluate(request) }, now: { instant }
        )
        try coordinator.start(mode: .contextual, transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        await recognition.waitUntilReceived(16_000)
        let text = "会議を始めます。"
        await recognition.send(text, range: 0..<16_000, revision: 1, final: true, through: 16_000)
        await model.waitUntilStarted()

        instant = instant.advanced(by: .milliseconds(3_999))
        coordinator.update()
        XCTAssertFalse(coordinator.snapshot.judgmentFailed)
        await model.reply()
        await eventually { coordinator.confirmedMinutes == text }

        XCTAssertEqual(coordinator.snapshot.pendingCount, 1)
        XCTAssertFalse(coordinator.snapshot.judgmentFailed)
        coordinator.stop()
        await eventually { !coordinator.snapshot.isFinishing }
    }

    func testJudgmentCapDrainsOnStopWhileModelIgnoresCancellation() async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let model = DelayedJudgment()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        var instant = ContinuousClock().now
        let coordinator = MinutesCoordinator(protection: protection, recorder: input,
                                             judge: { request in await model.evaluate(request) },
                                             now: { instant })
        try coordinator.start(mode: .contextual,
                              transcriber: ImmediateRecognition(), language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await model.waitUntilStarted()
        instant = instant.advanced(by: .seconds(4))
        coordinator.update()
        XCTAssertTrue(coordinator.snapshot.judgmentFailed)
        XCTAssertTrue(coordinator.snapshot.isRecording)

        coordinator.stop()
        instant += .seconds(2)
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
        XCTAssertEqual(coordinator.confirmedMinutes, "日程については")
        XCTAssertNil(coordinator.recovery()?.draft)
        await model.reply()
        await Task.yield()
        XCTAssertEqual(coordinator.confirmedMinutes, "日程については")
        XCTAssertEqual(input.stops, [false])
    }

    func testFailedJudgmentReevaluatesStableSpeechAlreadyReceivedWhenTaskDrains() async throws {
        enum FailurePath: CaseIterable, Equatable, Sendable { case modelError, deadlineAtReturn, deadlineAtTick }
        struct ModelError: Error {}
        for path in FailurePath.allCases {
            let input = TestCapture()
            let recognition = ControlledStreamingRecognition()
            let model = DelayedJudgment()
            var instant = ContinuousClock.now
            let coordinator = MinutesCoordinator(
                protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
                recorder: input, judge: { request in
                    let decision = await model.evaluate(request)
                    if path == .modelError, request.stableCount == 1 { throw ModelError() }
                    return decision
                }, now: { instant }
            )
            var liveRanges: [Range<Int>] = []
            coordinator.onReplayEvent = { event in
                if case .judgmentStarted(_, _, _, false, let range, _, _) = event {
                    liveRanges.append(range)
                }
            }
            try coordinator.start(mode: .contextual, transcriber: recognition, language: "ja")
            input.addVoice()
            coordinator.update()
            await recognition.waitUntilReceived(16_000)
            await recognition.send("会議を始めます。", range: 0..<8_000, revision: 1, final: true, through: 8_000)
            await model.waitUntilStarted()
            XCTAssertEqual(liveRanges, [0..<8_000])

            if path == .deadlineAtTick {
                instant = instant.advanced(by: .seconds(4))
                coordinator.update()
                XCTAssertTrue(coordinator.snapshot.judgmentFailed)
            }
            await recognition.send("議題を確認します。", range: 8_000..<16_000, revision: 2,
                                   final: true, through: 16_000)
            XCTAssertEqual(liveRanges, [0..<8_000], "The old model task still occupies the slot")
            if path == .deadlineAtReturn { instant = instant.advanced(by: .seconds(4)) }

            await model.reply()
            // The second request must launch without another recognizer update or timer tick.
            await eventually { liveRanges.count == 2 }
            guard liveRanges.count == 2 else {
                _ = coordinator.setMode(.silence(.init()))
                coordinator.stop()
                continue
            }
            XCTAssertEqual(liveRanges, [0..<8_000, 0..<16_000])
            XCTAssertNil(coordinator.confirmedMinutes, "The failed answer cannot confirm A")
            await model.waitUntilStarted()
            await model.reply(.confirm(pieceCount: 2, leadingBreak: .line))
            await eventually { coordinator.snapshot.pendingCount == 1 }
            XCTAssertFalse(coordinator.snapshot.judgmentFailed)
            XCTAssertEqual(liveRanges.count, 2)
            coordinator.stop()
            await eventually { !coordinator.snapshot.isFinishing }
        }
    }

    func testTimeoutRetryNeverConfirmsProvisionalSpeech() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let model = DelayedJudgment()
        var instant = ContinuousClock.now
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { request in await model.evaluate(request) }, now: { instant }
        )
        try coordinator.start(mode: .contextual, transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        await recognition.waitUntilReceived(16_000)
        await recognition.send("日程については", range: 0..<8_000, revision: 1, final: true, through: 8_000)
        await model.waitUntilStarted()
        await recognition.send("続く発話", range: 8_000..<16_000, revision: 2)
        instant = instant.advanced(by: .seconds(4))
        coordinator.update()
        await model.reply()
        await eventuallyAsync { await model.calls == 2 }
        XCTAssertNil(coordinator.confirmedMinutes)
        await model.reply()
        await eventually { coordinator.confirmedMinutes == "日程については" }
        XCTAssertEqual(coordinator.snapshot.draft, "続く発話")
        XCTAssertTrue(coordinator.setMode(.silence(.init())))
        coordinator.stop()
        await eventually { !coordinator.snapshot.isFinishing }
    }

    func testErrorFromRevisedLookaheadCannotTriggerFallback() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let model = DelayedJudgment()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { request in
                let decision = await model.evaluate(request)
                if request.pieces.last?.text == "仮の後続" { throw MinutesJudge.Failure.candidateTooLarge }
                return decision
            }, now: { .now })
        try coordinator.start(mode: .contextual, transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        await recognition.waitUntilReceived(16_000)
        await recognition.send("予定です", range: 0..<8_000, revision: 1, final: true, through: 8_000)
        await model.waitUntilStarted()
        await recognition.send("仮の後続", range: 8_000..<16_000, revision: 2)
        await model.reply(.wait)
        await model.waitUntilStarted()
        await recognition.send("訂正された後続", range: 8_000..<16_000, revision: 3)
        await model.reply()
        await eventuallyAsync { await model.calls == 3 }
        XCTAssertNil(coordinator.confirmedMinutes)
        await model.reply()
        await eventually { coordinator.confirmedMinutes == "予定です" }
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
    }

    func testJudgmentRetriesAutomaticallyAfterTimedOutTaskReturns() async throws {
        let input = TestCapture()
        let model = DelayedJudgment()
        var instant = ContinuousClock().now
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { request in await model.evaluate(request) }, now: { instant }
        )
        try coordinator.start(mode: .contextual, transcriber: ImmediateRecognition(), language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await model.waitUntilStarted()
        instant = instant.advanced(by: .seconds(4))
        coordinator.update()
        XCTAssertTrue(coordinator.snapshot.judgmentFailed)
        XCTAssertFalse(coordinator.canRetryJudgment)
        coordinator.retryJudgment()
        XCTAssertTrue(coordinator.snapshot.judgmentFailed)
        await model.reply()
        await eventuallyAsync { await model.calls == 2 }
        XCTAssertNil(coordinator.confirmedMinutes)
        let calls = await model.calls
        XCTAssertEqual(calls, 2)
        XCTAssertFalse(coordinator.canRetryJudgment)
        await model.reply()
        await eventually { coordinator.confirmedMinutes != nil }
        coordinator.stop()
    }

    func testModeRoundTripAndStopDrainOnceWhenCancelledJudgmentDoesNotReturn() async throws {
        let input = TestCapture()
        let model = DelayedJudgment()
        var instant = ContinuousClock().now
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { request in await model.evaluate(request) }, now: { instant }
        )
        try coordinator.start(mode: .contextual, transcriber: ImmediateRecognition(), language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await model.waitUntilStarted()

        XCTAssertTrue(coordinator.setMode(.silence(.init(lineTenths: 30))))
        XCTAssertTrue(coordinator.setMode(.contextual))
        coordinator.stop()
        XCTAssertTrue(coordinator.snapshot.isFinishing)
        instant = instant.advanced(by: .seconds(6))
        coordinator.update()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
        XCTAssertNil(coordinator.recovery()?.draft)
        XCTAssertEqual(coordinator.confirmedMinutes, "日程については")

        await model.reply()
        await Task.yield()
        XCTAssertEqual(coordinator.confirmedMinutes, "日程については")
        XCTAssertEqual(input.stops, [false])
    }

    func testCancelledJudgmentDeadlineDoesNotReportFailureInSilenceMode() async throws {
        let input = TestCapture()
        let model = DelayedJudgment()
        var instant = ContinuousClock().now
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { request in await model.evaluate(request) }, now: { instant }
        )
        try coordinator.start(mode: .contextual, transcriber: ImmediateRecognition(), language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await model.waitUntilStarted()

        XCTAssertTrue(coordinator.setMode(.silence(.init(lineTenths: 30))))
        instant = instant.advanced(by: .seconds(4))
        coordinator.update()
        XCTAssertFalse(coordinator.snapshot.judgmentFailed)
        XCTAssertNil(coordinator.confirmedMinutes)
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
        XCTAssertFalse(coordinator.snapshot.judgmentFailed)
        XCTAssertEqual(coordinator.confirmedMinutes, "日程については")

        await model.reply()
        await Task.yield()
        XCTAssertEqual(coordinator.confirmedMinutes, "日程については")
    }

    func testStreamingRevisesDraftAcrossWindowsAndWritesOnlyFinalPhrase() async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let recognition = ControlledStreamingRecognition()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let coordinator = MinutesCoordinator(
            protection: protection, recorder: input,
            judge: { .confirm(pieceCount: $0.stableCount, leadingBreak: .line) },
            now: { ContinuousClock().now }
        )
        try coordinator.start(mode: .contextual,
                              transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        input.addVoice()
        coordinator.update()
        await recognition.waitUntilReceived(32_000)

        await recognition.send("下書き", range: 0..<18_000, revision: 1)
        XCTAssertEqual(coordinator.snapshot.draft, "下書き")
        await recognition.send("修正後", range: 0..<21_000, revision: 3)
        await recognition.send("古い結果", range: 0..<19_000, revision: 2)
        XCTAssertEqual(coordinator.snapshot.draft, "修正後")
        await recognition.progress(through: 0, revision: 4)
        XCTAssertEqual(coordinator.snapshot.draft, "修正後")
        await recognition.progress(through: 0, revision: 5, retract: true)
        XCTAssertNil(coordinator.snapshot.draft)
        coordinator.update()
        XCTAssertTrue(coordinator.confirmedMinutes == nil)

        await recognition.send("確定文", range: 0..<21_000, revision: 6, final: true, through: 21_000)
        await eventually {
            coordinator.update()
            return coordinator.confirmedMinutes != nil
        }
        XCTAssertEqual(coordinator.confirmedMinutes, "確定文")
        XCTAssertTrue(coordinator.snapshot.isRecording)

        coordinator.stop()
        await eventually { !coordinator.snapshot.isFinishing }
        assertCoverage(coordinator.recovery()?.audio, from: 21_000, through: 32_000)
        XCTAssertEqual(coordinator.confirmedMinutes, "確定文")
    }

    func testReplaySeparatesManualStreamCloseFailureFromNormalEndAndVerifiesTail() async throws {
        for holdAtEOF in [false, true] {
            let input = TestCapture()
            let recognition = ControlledStreamingRecognition(holdAtEOF: holdAtEOF)
            var instant = ContinuousClock.now
            let coordinator = MinutesCoordinator(
                protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
                recorder: input, judge: { _ in .confirm(pieceCount: 1, leadingBreak: .line) },
                now: { instant }
            )
            var terminals: [MinutesCoordinator.ReplayEvent.RecognitionEnd] = []
            var finalRequests = 0
            coordinator.onReplayEvent = { event in
                switch event {
                case .recognitionEnded(let end): terminals.append(end)
                case .judgmentStarted(_, _, _, true, _, _, _): finalRequests += 1
                default: break
                }
            }
            try coordinator.start(mode: .contextual, transcriber: recognition, language: "ja")
            input.addVoice()
            coordinator.update()
            await recognition.waitUntilReceived(16_000)
            await recognition.send("確定文", range: 0..<16_000, revision: 1, final: true, through: 16_000)
            await eventually { coordinator.snapshot.pendingCount == 1 }

            let expectedTail = (0..<3_200).map { Float($0) / 32_000 }
            input.addSamples(expectedTail)
            coordinator.update()
            await recognition.waitUntilReceived(19_200)
            coordinator.stop()
            if holdAtEOF {
                await recognition.waitUntilHeldAtEOF()
                instant = instant.advanced(by: .seconds(4))
                coordinator.update()
                await recognition.releaseEOF()
            }
            await eventually { !coordinator.snapshot.isFinishing }

            XCTAssertEqual(input.stopRequests, [false])
            XCTAssertEqual(coordinator.snapshot.stopReason, .manual)
            XCTAssertEqual(coordinator.snapshot.stopFailure, holdAtEOF ? .streamCloseTimeout : nil)
            XCTAssertFalse(coordinator.snapshot.judgmentFailed)
            XCTAssertEqual(finalRequests, 0)
            XCTAssertEqual(terminals, [holdAtEOF ? .recovery : .normal])
            let recovered = try XCTUnwrap(coordinator.recovery()?.audio)
            assertCoverage(recovered, from: 16_000, through: 19_200)
            XCTAssertEqual(recovered.flatMap { $0.clip.samples.map(\.bitPattern) },
                           expectedTail.map(\.bitPattern))
        }
    }

    func testStreamingSilenceWaitsForRecognizerCoverage() async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let recognition = ControlledStreamingRecognition()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let coordinator = MinutesCoordinator(protection: protection, recorder: input, judge: nil,
                                             now: { ContinuousClock().now })
        try coordinator.start(mode: .silence(.init()),
                              transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await recognition.waitUntilReceived(32_000)

        await recognition.send("確定文", range: 0..<16_000, revision: 1, final: true, through: 16_000)
        coordinator.update()
        XCTAssertTrue(coordinator.confirmedMinutes == nil)
        await recognition.progress(through: 32_000, revision: 2)
        coordinator.update()
        XCTAssertEqual(coordinator.confirmedMinutes, "確定文")
        coordinator.stop()
        await eventually { !coordinator.snapshot.isFinishing }
        XCTAssertEqual(coordinator.recovery()?.pending, ["確定文"])
        XCTAssertTrue(coordinator.recovery()?.audio.isEmpty == true)
    }

    func testStreamingLockKeepsUnfinalizedAudioAndRejectsLaterUpdates() async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let recognition = ControlledStreamingRecognition()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let coordinator = MinutesCoordinator(protection: protection, recorder: input, judge: nil,
                                             now: { ContinuousClock().now })
        try coordinator.start(mode: .silence(.init()),
                              transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        await recognition.waitUntilReceived(16_000)
        await recognition.send("保留", range: 0..<12_000, revision: 1)

        lock.send(.locked)
        await recognition.send("遅延結果", range: 0..<12_000, revision: 2, final: true, through: 16_000)
        lock.send(.unlocked)
        assertCoverage(coordinator.recovery()?.audio, from: 0, through: 16_000)
        XCTAssertEqual(coordinator.recovery()?.draft, "保留")
        XCTAssertEqual(input.stops, [true])
        XCTAssertTrue(coordinator.confirmedMinutes == nil)
    }

    func testEditorWaitsForJudgmentAndNeverReceivesTheVolatileTail() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let model = DelayedJudgment()
        var instant = ContinuousClock.now
        var sent: [String] = []
        let editor = MinutesDestination(displayName: "Code", selection: { NSRange(location: 0, length: 0) },
                                        confirmCaret: { _ in false }, isUserTyping: { false },
                                        paste: { text, allowed in
            guard allowed() else { return false }
            sent.append(text)
            return true
        })
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { request in
                if request.revision == 2 { return await model.evaluate(request) }
                return .confirm(pieceCount: request.stableCount, leadingBreak: .line)
            }, now: { instant })
        try coordinator.start(destination: editor, mode: .contextual, transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        await recognition.waitUntilReceived(16_000)
        await recognition.send("予定は", range: 0..<4_000, revision: 1)
        coordinator.update()
        XCTAssertNil(coordinator.confirmedMinutes)
        await recognition.send("日程は", range: 0..<5_000, revision: 2, final: true, through: 5_000)
        await model.waitUntilStarted()
        await recognition.send("今日", range: 5_000..<9_000, revision: 3)
        await eventually { coordinator.snapshot.draft == "日程は今日" }
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNil(coordinator.confirmedMinutes)
        await recognition.send("明日です。", range: 5_000..<12_000, revision: 4, final: true, through: 12_000)
        await model.reply(.wait)
        instant += .seconds(1)
        await eventually { coordinator.update(); return sent == ["日程は明日です。"] }
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
        XCTAssertEqual(coordinator.confirmedMinutes, "日程は明日です。")
        XCTAssertNil(coordinator.snapshot.draft)
        XCTAssertEqual(coordinator.recovery()?.pending.joined(), sent.joined())
    }

    func testEditorReceivesSpeechFinalizedAfterStopWhateverTheFinalJudgment() async throws {
        for outcome in [FinalJudgmentProbe.Outcome.wait, .fail] {
            let input = TestCapture()
            let probe = FinalJudgmentProbe(outcome)
            var instant = ContinuousClock.now
            var sent: [String] = []
            let editor = MinutesDestination(displayName: "Code", selection: { NSRange(location: 0, length: 0) },
                                            confirmCaret: { _ in true }, isUserTyping: { false },
                                            paste: { text, allowed in
                guard allowed() else { return false }
                sent.append(text)
                return true
            })
            let coordinator = MinutesCoordinator(
                protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
                recorder: input, judge: { try await probe.evaluate($0) }, now: { instant })
            try coordinator.start(destination: editor, mode: .contextual, transcriber: EOFStreamingRecognition(),
                                  language: "ja")
            input.addVoice()
            coordinator.stop()
            await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
            await eventually {
                instant += .seconds(1)
                coordinator.update()
                return coordinator.snapshot.undeliveredCount == 0
            }

            XCTAssertEqual(sent.joined(), "会議を始めます。\n日程については")
            XCTAssertEqual(coordinator.confirmedMinutes, sent.joined())
            XCTAssertNil(coordinator.snapshot.draft)
            XCTAssertFalse(coordinator.snapshot.judgmentFailed, "Nothing is left to recover")
        }
    }

    /// Sends three phrases with a long pause before the last.
    private func editorText(_ texts: [String], transform: @escaping MinutesConfirmation.Transform = { $0 },
                            judge: MinutesCoordinator.Judge? = nil) async throws -> String {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        var instant = ContinuousClock.now
        var sent = ""
        let editor = MinutesDestination(displayName: "Code", selection: { NSRange(location: 0, length: 0) },
                                        confirmCaret: { _ in true }, isUserTyping: { false },
                                        paste: { text, allowed in
            guard allowed() else { return false }
            sent += text
            return true
        })
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: judge ?? { _ in throw MinutesJudge.Failure.unavailable },
            now: { instant }, transform: transform)
        // Text that the transform empties is confirmed without being queued.
        var confirmations = 0
        coordinator.onReplayEvent = { if case .confirmed = $0 { confirmations += 1 } }
        try coordinator.start(destination: editor, mode: .contextual, transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        for _ in 0..<4 {
            input.addSilence()
            coordinator.update()
        }
        await recognition.waitUntilReceived(80_000)
        let ranges = [0..<8_000, 8_000..<16_000, 64_000..<80_000]
        for (index, text) in texts.enumerated() {
            await recognition.send(text, range: ranges[index], revision: index + 1, final: true,
                                   through: ranges[index].upperBound)
            await eventually {
                instant += .seconds(1)
                coordinator.update()
                return confirmations == index + 1 && coordinator.snapshot.undeliveredCount == 0
            }
            XCTAssertTrue(coordinator.snapshot.isRecording)
        }
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
        XCTAssertEqual(coordinator.confirmedMinutes, sent)
        return sent
    }

    func testUnavailableModelFallsBackToSentenceAndPauseRules() async throws {
        let text = try await editorText(["会議を始めます。", "資料を共有します。", "次の議題です。"])
        XCTAssertEqual(text, "会議を始めます。\n資料を共有します。\n\n次の議題です。")
    }

    func testJudgedTopicBoundaryOverridesTimeBetweenSpeechResults() async throws {
        let text = try await editorText(["来週リリースします", "次は予算についてです。", "申請は今日までです。"],
                                        judge: { request in
            let boundary: MinutesConfirmation.Break =
                request.pieces[0].text == "次は予算についてです。" ? .paragraph : .line
            return .confirm(pieceCount: request.stableCount, leadingBreak: boundary)
        })
        XCTAssertEqual(text, "来週リリースします\n\n次は予算についてです。\n申請は今日までです。")
    }

    func testJudgmentKeepsShortResponseWithoutCreatingAnExtraLine() async throws {
        let text = try await editorText(["あ。", "金曜日を予定しています。", "はい。"], judge: { request in
            .confirm(pieceCount: request.stableCount,
                     leadingBreak: request.pieces[0].text == "金曜日を予定しています。" ? .sameLine : .line)
        })
        XCTAssertEqual(text, "あ。金曜日を予定しています。\nはい。")
    }

    func testDictionaryCorrectsEditorAndAppTextAndDropsAPhraseItBlanks() async throws {
        let entries = [DictionaryEntry(wrong: "スカイタイム", right: "スカイダイブ"),
                       DictionaryEntry(wrong: "えっとです。", right: " ")]
        let texts = ["スカイタイムを始めます。", "えっとです。", "次はスカイタイムです。"]
        let corrected = try await editorText(texts) { CorrectionRules.apply(parts: $0, entries: entries) }
        // The blanked phrase is not sent, the recording goes on, and the pause after it still splits the topic.
        XCTAssertEqual(corrected, "スカイダイブを始めます。\n\n次はスカイダイブです。")
        let unchanged = try await editorText(texts) { CorrectionRules.apply(parts: $0, entries: []) }
        XCTAssertEqual(unchanged, "スカイタイムを始めます。\nえっとです。\n\n次はスカイタイムです。")
    }

    func testDictionaryAppliesToTextThatWasSplitIntoLines() async throws {
        // An entry that spans a sentence mark no longer matches once the line is broken there.
        let entries = [DictionaryEntry(wrong: "スカイタイム", right: "スカイダイブ"),
                       DictionaryEntry(wrong: "ます。予定", right: "ます。本日の予定")]
        let texts = ["スカイタイムを始めます。予定はスカイタイムです。", "次の議題です。", "以上です。"]
        let text = try await editorText(texts) { CorrectionRules.apply(parts: $0, entries: entries) }
        XCTAssertEqual(text, "スカイダイブを始めます。\n予定はスカイダイブです。\n次の議題です。\n\n以上です。")
    }

    func testDictionaryBlankingOneSentenceLeavesNoEmptyLine() async throws {
        let entries = [DictionaryEntry(wrong: "えっとです。", right: " ")]
        // The blanked sentence sits in the middle, at the end and at the start of what is sent.
        let cases = [(["始めます。えっとです。次に進みます。", "次の議題です。", "以上です。"],
                      "始めます。\n次に進みます。\n次の議題です。\n\n以上です。"),
                     (["始めます。えっとです。", "次に進みます。", "以上です。"],
                      "始めます。\n次に進みます。\n\n以上です。"),
                     (["えっとです。次に進みます。", "次の議題です。", "以上です。"],
                      "次に進みます。\n次の議題です。\n\n以上です。"),
                     (["えっとです。えっとです。次に進みます。", "次の議題です。", "以上です。"],
                      "次に進みます。\n次の議題です。\n\n以上です。")]
        for (texts, expected) in cases {
            let text = try await editorText(texts) { CorrectionRules.apply(parts: $0, entries: entries) }
            XCTAssertEqual(text, expected)
        }
    }

    func testDictionaryBlankingTheFirstSentenceKeepsItsLineBreak() async throws {
        let entries = [DictionaryEntry(wrong: "OKです。", right: " ")]
        let text = try await editorText(["we use the API", "OKです。PDFを共有します。", "以上です。"],
                                        transform: { CorrectionRules.apply(parts: $0, entries: entries) },
                                        judge: { request in
                                            .confirm(pieceCount: request.stableCount,
                                                     leadingBreak: request.previousText == nil ? .line :
                                                         (request.pieces[0].text == "以上です。" ? .paragraph : .sameLine))
                                        })
        // The line break that followed the blanked sentence stays.
        XCTAssertEqual(text, "we use the API\nPDFを共有します。\n\n以上です。")
    }

    func testDraftShowsTheTextAfterTheDictionary() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let entries = [DictionaryEntry(wrong: "スカイタイム", right: "スカイダイブ")]
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { _ in .wait }, now: { ContinuousClock().now },
            transform: { CorrectionRules.apply(parts: $0, entries: entries) })
        try coordinator.start(mode: .contextual, transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        input.addVoice()
        coordinator.update()
        await recognition.waitUntilReceived(32_000)
        await recognition.send("スカイタイムの", range: 0..<18_000, revision: 1)
        XCTAssertEqual(coordinator.snapshot.draft, "スカイダイブの")
        coordinator.stop()
    }

    func testMinutesRemoveOnlyClearFillersAndAddNoPunctuation() {
        let cases = [
            ("えーと、来週のリリースは金曜日です", "来週のリリースは金曜日です"),
            ("来週は、あのー、金曜日です。", "来週は、金曜日です。"),
            ("えーと。", ""),
            ("えっと", ""),
            // A sentence that was only fillers leaves no mark behind in a longer text.
            ("うーん。そうですね。", "そうですね。"),
            ("はい。えーと。次の議題です。", "はい。次の議題です。"),
            ("えーと？来週ですか。", "来週ですか。"),
            ("終わりました。えーと、あのー。", "終わりました。"),
            // The end of a longer word is not a filler.
            ("へえーと感心しました", "へえーと感心しました"),
            ("へえっと思いました", "へえっと思いました"),
            ("ううーん、違います", "ううーん、違います"),
            // Short replies and words that only start like a filler stay.
            ("あ。", "あ。"),
            ("はい。", "はい。"),
            ("あのうちに", "あのうちに"),
            ("ええとても", "ええとても"),
            ("えー、始めます", "えー、始めます"),
            // Text without a filler is not normalized.
            ("VS Code　を開く,", "VS Code　を開く,")
        ]
        for (text, expected) in cases {
            XCTAssertEqual(RuleCleaner.removingFillers(text), expected, text)
        }
    }

    func testMinutesTransformFollowsTheCleanupModeAndAppliesTheDictionaryAfterFillers() async throws {
        let entries = [DictionaryEntry(wrong: "ブイエス", right: "VS")]
        let dictionary: MinutesConfirmation.Transform = { CorrectionRules.apply(parts: $0, entries: entries) }
        let cleaned = MinutesController.textTransform(removesFillers: { true }, dictionary: dictionary)
        let verbatim = MinutesController.textTransform(removesFillers: { false }, dictionary: dictionary)
        XCTAssertEqual(cleaned(["えーと、ブイエス", "Code"]), ["VS", "Code"])
        XCTAssertEqual(verbatim(["えーと、ブイエス", "Code"]), ["えーと、VS", "Code"])

        let texts = ["えーと、会議を始めます。", "えーと。", "次の議題です。"]
        let withoutFillers = try await editorText(texts, transform: cleaned)
        XCTAssertEqual(withoutFillers, "会議を始めます。\n\n次の議題です。")
        // Rules do not break the line after 「えーと。」, so the whole result reaches the transform at once.
        let joined = try await editorText(["終わりました。えーと。次の議題です。", "以上です。", "はい。"], transform: cleaned)
        XCTAssertEqual(joined, "終わりました。\n次の議題です。\n以上です。\n\nはい。")
        let withFillers = try await editorText(texts, transform: verbatim)
        XCTAssertEqual(withFillers, "えーと、会議を始めます。\nえーと。\n次の議題です。")
    }

    func testLockAfterStopKeepsLateFinalSpeechOutOfTheEditor() async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let recognition = ControlledStreamingRecognition(holdAtEOF: true)
        var sent: [String] = []
        let editor = MinutesDestination(displayName: "Code", selection: { NSRange(location: 0, length: 0) },
                                        confirmCaret: { _ in true }, isUserTyping: { false },
                                        paste: { text, _ in sent.append(text); return true })
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), lockProvider: lock),
            recorder: input, judge: { _ in .wait }, now: { .now })
        try coordinator.start(destination: editor, mode: .contextual, transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.stop()
        coordinator.update()
        await recognition.waitUntilHeldAtEOF()
        XCTAssertTrue(coordinator.snapshot.isFinishing)
        lock.send(.locked)
        await recognition.send("日程は", range: 0..<12_000, revision: 1, final: true, through: 12_000)
        await recognition.releaseEOF()
        lock.send(.unlocked)
        for _ in 0..<5 { coordinator.update(); await Task.yield() }
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNil(coordinator.confirmedMinutes)
    }

    func testSentenceConfirmationControlsWhenTextCanBeSent() async throws {
        for bySilence in [false, true] {
            let input = TestCapture()
            let recognition = ControlledStreamingRecognition()
            var instant = ContinuousClock.now
            var confirmed: [Range<Int>] = []
            var judged = false
            let editor = MinutesDestination(displayName: "Code", selection: { nil }, confirmCaret: { _ in false },
                                            isUserTyping: { false }, paste: { _, _ in false })
            let coordinator = MinutesCoordinator(
                protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
                recorder: input, judge: { request in
                    bySilence ? .wait : .confirm(pieceCount: request.stableCount, leadingBreak: .line)
                }, now: { instant })
            coordinator.onReplayEvent = { event in
                switch event {
                case let .confirmed(id, range, _):
                    XCTAssertEqual(id == nil, bySilence)
                    confirmed.append(range)
                case .judgmentResolved:
                    judged = true
                    XCTAssertEqual(confirmed.isEmpty, bySilence, "Confirmation is reported before the resolution")
                default: break
                }
            }
            try coordinator.start(destination: editor, mode: .contextual, transcriber: recognition, language: "ja")
            input.addVoice()
            coordinator.update()
            await recognition.waitUntilReceived(16_000)
            await recognition.send("日程は明日です。", range: 0..<12_000, revision: 1, final: true, through: 12_000)
            XCTAssertNil(coordinator.confirmedMinutes)
            await eventually { judged }
            if bySilence {
                XCTAssertTrue(confirmed.isEmpty)
                XCTAssertNil(coordinator.confirmedMinutes)
                instant += .seconds(4)
                coordinator.update()
            }
            XCTAssertEqual(confirmed, [0..<12_000])
            XCTAssertEqual(coordinator.confirmedMinutes, "日程は明日です。")
            coordinator.stop()
            await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
        }
    }

    func testShortPauseNoLongerSplitsRecognitionAfterEditorQuits() async throws {
        let input = TestCapture()
        let recognition = QuietRotationRecognition()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { _ in .wait }, now: { .now })
        try coordinator.start(destination: QuitEditor(), mode: .contextual, transcriber: recognition, language: "ja")
        input.addSamples(Array(repeating: 0.05, count: 24_000)
                         + Array(repeating: 0, count: 3_200)
                         + Array(repeating: 0.05, count: 1_600))
        for _ in 0..<8 { coordinator.update(); await Task.yield() }
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
        let finalized = await recognition.finalizedSampleCounts
        XCTAssertEqual(finalized, [28_800])
    }

    func testLiveEditorUsesShortPauseWithoutSendingNextWordToOldStream() async throws {
        let input = TestCapture()
        let recognition = QuietRotationRecognition(finalizesSpeech: true)
        let editor = MinutesDestination(displayName: "Code", selection: { nil }, confirmCaret: { _ in false },
                                        isUserTyping: { false }, paste: { _, _ in false })
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { _ in .wait }, now: { .now })
        try coordinator.start(destination: editor, mode: .contextual, transcriber: recognition, language: "ja")
        input.addSamples(Array(repeating: 0.05, count: 24_000)
                         + Array(repeating: 0, count: 3_200)
                         + Array(repeating: 0.05, count: 1_600))
        for _ in 0..<8 { coordinator.update(); await Task.yield() }
        await eventuallyAsync { coordinator.update(); return await recognition.sessionsStarted == 2 }
        let finalized = await recognition.finalizedSampleCounts
        XCTAssertEqual(finalized, [27_200])
        XCTAssertEqual(coordinator.snapshot.undeliveredCount, 0)
        XCTAssertEqual(coordinator.snapshot.draft, "認識済み")
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
        let consumed = await recognition.consumedSamples
        XCTAssertEqual(consumed, 28_800)
    }

    func testQuietRotationKeepsMicrophoneAndRebasesNextStreamWithoutLosingAudio() async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let recognition = RotatingRecognition()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let coordinator = MinutesCoordinator(
            protection: protection, recorder: input,
            judge: { request in
                guard request.stableCount == 2,
                      request.pieces.map(\.audioRange) == [0..<16_000, 32_000..<48_000] else {
                    return .wait
                }
                return .confirm(pieceCount: 2, leadingBreak: .line)
            },
            now: { ContinuousClock().now }
        )
        try coordinator.start(mode: .contextual,
                              transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await recognition.waitUntilFirstClose()

        // These frames arrive while the previous analyzer is finalizing.
        input.addVoice()
        input.addSilence()
        coordinator.update()
        XCTAssertEqual(input.stops, [])
        XCTAssertTrue(coordinator.confirmedMinutes == nil)
        await recognition.releaseFirstClose()

        await eventually {
            coordinator.update()
            return coordinator.confirmedMinutes != nil
        }
        XCTAssertEqual(coordinator.confirmedMinutes, "日程は来週決めます")
        XCTAssertEqual(input.stops, [])
        coordinator.stop()
        await eventually { !coordinator.snapshot.isFinishing }
        XCTAssertEqual(coordinator.recovery()?.pending, ["日程は来週決めます"])
        XCTAssertTrue(coordinator.recovery()?.audio.isEmpty == true)
    }

    func testSilenceFormattingDoesNotDelayRecognizerRotation() async throws {
        let input = TestCapture()
        let recognition = QuietRotationRecognition(finalizesSpeech: true)
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now })
        try coordinator.start(mode: .silence(.init(lineTenths: 30)), transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await eventuallyAsync { await recognition.sessionsStarted == 2 }

        let finalized = await recognition.finalizedSampleCounts
        XCTAssertEqual(finalized, [20_800])
        XCTAssertEqual(coordinator.snapshot.draft, "認識済み")
        XCTAssertNil(coordinator.confirmedMinutes)

        // Wait until recognition has covered three seconds of quiet since speech.
        for _ in 0..<10 {
            input.addSilence()
            coordinator.update()
        }
        await eventually { coordinator.confirmedMinutes == "認識済み" }
        XCTAssertTrue(coordinator.snapshot.isRecording)
        coordinator.stop()
        await eventually {
            coordinator.update()
            return !coordinator.snapshot.isFinishing
        }
    }

    func testRotationUsesCorroboratedPauseBeforeSubmittingFollowingSpeech() async throws {
        let input = TestCapture()
        let recognition = QuietRotationRecognition(finalizesSpeech: true)
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now })
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")
        for _ in 0..<8 {
            input.addVoice()
            for _ in 0..<5 { coordinator.update() }
            try await Task.sleep(for: .milliseconds(2))
        }
        // Give the work queue time to consume the ordinary audio chunks.
        try await Task.sleep(for: .milliseconds(20))
        // The level is below the late split ceiling but above the ordinary
        // threshold. Silence inside the valley corroborates the early cut.
        input.addSamples(Array(repeating: 0.007, count: 960)
                         + Array(repeating: 0.001, count: 2_880)
                         + Array(repeating: 0.007, count: 960)
                         + Array(repeating: 0.05, count: 1_600))
        for _ in 0..<5 { coordinator.update() }
        await eventuallyAsync { await recognition.sessionsStarted == 2 }

        let finalized = await recognition.finalizedSampleCounts
        XCTAssertEqual(finalized, [132_800])
        XCTAssertTrue(coordinator.snapshot.isRecording)
        coordinator.stop()
        await eventually {
            coordinator.update()
            return !coordinator.snapshot.isFinishing
        }
    }

    func testUnbrokenStreamingSpeechStillStopsAtUnresolvedLimitAndRecoversOriginal() async throws {
        let input = TestCapture()
        let recognition = QuietRotationRecognition()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now })
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")

        let voice = [Float](repeating: 0.05, count: 1_600)
        for index in 0..<201 {
            input.addSamples(voice)
            coordinator.update()
            if index < 200 {
                await eventuallyAsync { await recognition.consumedSamples == (index + 1) * voice.count }
            }
        }

        XCTAssertEqual(coordinator.snapshot.stopReason, .capacity)
        XCTAssertEqual(coordinator.snapshot.stopFailure, .streamUnresolvedLimit)
        let recovery = try XCTUnwrap(coordinator.recovery())
        XCTAssertEqual(recovery.audio.flatMap(\.clip.samples), [Float](repeating: 0.05, count: 321_600))
        let sessions = await recognition.sessionsStarted
        XCTAssertEqual(sessions, 1)
    }

    func testTimedOutLocalRotationKeepsOriginalAudioAndWaitsForOldAnalyzer() async throws {
        let input = TestCapture()
        let recognition = SlowRotationRecognition()
        let start = ContinuousClock.now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: { _ in .wait }, now: { instant })
        try coordinator.start(mode: .contextual, transcriber: recognition, language: "ja")

        let voice = [Float](repeating: 0.05, count: 16_000)
        let silence = [Float](repeating: 0, count: 4_800)
        input.addSamples(voice)
        coordinator.update()
        input.addSamples(silence)
        coordinator.update()
        await eventuallyAsync { await recognition.isWaitingToClose }
        XCTAssertEqual(coordinator.snapshot.draft, "確定候補保留中")

        instant = start.advanced(by: .seconds(4))
        coordinator.update()
        XCTAssertTrue(coordinator.snapshot.isRecording)
        XCTAssertTrue(input.stopRequests.isEmpty)
        XCTAssertEqual(coordinator.snapshot.draft, "確定候補")
        input.addSamples([Float](repeating: 0.07, count: 16_000))
        coordinator.update()
        let startsBeforeRelease = await recognition.sessionsStarted
        XCTAssertEqual(startsBeforeRelease, 1)

        await recognition.releaseFirstClose()
        await eventuallyAsync { await recognition.sessionsStarted == 2 }
        XCTAssertEqual(coordinator.snapshot.draft, "確定候補")
        XCTAssertTrue(coordinator.snapshot.isRecording)
        XCTAssertTrue(input.stopRequests.isEmpty)
        coordinator.update()
        coordinator.stop()
        await eventually {
            coordinator.update()
            return !coordinator.snapshot.isFinishing
        }

        let recovery = try XCTUnwrap(coordinator.recovery())
        assertCoverage(recovery.audio, from: 1_600, through: 20_800)
        XCTAssertEqual(recovery.audio.flatMap(\.clip.samples), Array(voice.dropFirst(1_600)) + silence)
        XCTAssertNil(recovery.draft)
        XCTAssertEqual(coordinator.confirmedMinutes, "確定候補次の発言")
        XCTAssertEqual(input.stopRequests, [false])
        let counts = await recognition.sampleCounts
        XCTAssertEqual(counts, [20_800, 16_000])
    }

    func testTimedOutLocalRotationStopsIfCancellationDoesNotDrain() async throws {
        let input = TestCapture()
        let recognition = SlowRotationRecognition()
        let start = ContinuousClock.now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { instant })
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSamples([Float](repeating: 0, count: 4_800))
        coordinator.update()
        await eventuallyAsync { await recognition.isWaitingToClose }
        instant = start.advanced(by: .seconds(4))
        coordinator.update()
        XCTAssertTrue(coordinator.snapshot.isRecording)
        input.addSamples([Float](repeating: 0.07, count: 1_600))
        instant = start.advanced(by: .seconds(6))
        coordinator.update()
        XCTAssertEqual(coordinator.snapshot.stopReason, .recognition)
        XCTAssertEqual(coordinator.snapshot.stopFailure, .streamCloseTimeout)
        XCTAssertEqual(input.stopRequests, [false])
        let recovery = try XCTUnwrap(coordinator.recovery())
        XCTAssertEqual(recovery.draft, "確定候補")
        assertCoverage(recovery.audio, from: 1_600, through: 22_400)
        XCTAssertEqual(recovery.audio.flatMap(\.clip.samples),
                       [Float](repeating: 0.05, count: 14_400) +
                       [Float](repeating: 0, count: 4_800) + [Float](repeating: 0.07, count: 1_600))
        await recognition.releaseFirstClose()
        await eventuallyAsync { await recognition.sessionsReturned == 1 }
        let starts = await recognition.sessionsStarted
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(coordinator.recovery()?.draft, recovery.draft)
    }

    func testOnlyInteriorOfContinuousConfidentNonSpeechIsSilencedForRecognition() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let activity = TestVoiceActivity()
        let center = NotificationCenter()
        let protection = MinutesProtection(notifications: center, permitsSleepOnly: true)
        let start = ContinuousClock().now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: protection, recorder: input, judge: nil, now: { instant },
            activityFactory: activity.make
        )
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")

        activity.confidentlyNonSpeech = true
        for chunk in 0..<35 {
            instant = start.advanced(by: .milliseconds(chunk * 100))
            input.addSamples([Float](repeating: 0.1, count: 1_600))
            coordinator.update()
        }
        await eventuallyAsync { await recognition.receivedAudio.count == 48_000 }
        let quietResult = await recognition.receivedAudio
        XCTAssertEqual(Array(quietResult.prefix(16_000)), [Float](repeating: 0.1, count: 16_000))
        XCTAssertTrue(quietResult.dropFirst(16_000).allSatisfy { $0 == 0 })

        activity.confidentlyNonSpeech = false
        instant = start.advanced(by: .milliseconds(3_500))
        input.addSamples([Float](repeating: 0.2, count: 1_600))
        coordinator.update()
        activity.send(.unknown, range: 56_000..<57_600)
        coordinator.update()
        await eventuallyAsync { await recognition.receivedAudio.count == 57_600 }
        let result = await recognition.receivedAudio
        XCTAssertEqual(Array(result.suffix(9_600)), [Float](repeating: 0.1, count: 8_000)
                       + [Float](repeating: 0.2, count: 1_600))
        XCTAssertTrue(coordinator.snapshot.isRecording)

        // Unfinalized input must remain raw after protection, even where the
        // recognizer had received silence for a strongly classified interval.
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        let recovered = try XCTUnwrap(coordinator.recovery()?.audio).flatMap { $0.clip.samples }
        XCTAssertEqual(recovered, [Float](repeating: 0.1, count: 56_000)
                       + [Float](repeating: 0.2, count: 1_600))
    }

    func testRepeatedQuietRotationsPreserveCaptureAndFiveMinuteInactivityDeadline() async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let recognition = QuietRotationRecognition()
        let activity = TestVoiceActivity(automaticNonSpeech: true)
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let start = ContinuousClock().now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: protection, recorder: input, judge: nil, now: { instant },
            activityFactory: activity.make
        )
        try coordinator.start(mode: .silence(.init()),
                              transcriber: recognition, language: "ja")
        let rotations = 37
        for seconds in 0..<(rotations * 8) {
            instant = start.advanced(by: .seconds(seconds))
            input.addSamples([Float](repeating: 0.0005, count: 16_000))
            coordinator.update()
            if (seconds + 1).isMultiple(of: 8) {
                let nextStream = (seconds + 1) / 8 + 1
                await eventuallyAsync { await recognition.sessionsStarted >= nextStream }
            }
        }

        let sampleCounts = await recognition.finalizedSampleCounts
        XCTAssertEqual(sampleCounts, [Int](repeating: 128_000, count: rotations))
        var offset = 0
        for range in input.drainedRanges {
            XCTAssertEqual(range.lowerBound, offset)
            offset = range.upperBound
        }
        XCTAssertEqual(offset, sampleCounts.reduce(0, +))
        XCTAssertTrue(coordinator.snapshot.isRecording)
        XCTAssertTrue(input.stops.isEmpty)
        XCTAssertTrue(coordinator.confirmedMinutes == nil)

        for seconds in (rotations * 8)...330 {
            instant = start.advanced(by: .seconds(seconds))
            input.addSamples([Float](repeating: 0.0005, count: 16_000))
            coordinator.update()
            if (seconds + 1).isMultiple(of: 8) {
                let nextStream = (seconds + 1) / 8 + 1
                await eventuallyAsync { await recognition.sessionsStarted >= nextStream }
            }
            if seconds == 299 { XCTAssertNil(coordinator.snapshot.warning) }
            if seconds == 300 { XCTAssertEqual(coordinator.snapshot.warning?.reason, .inactivity) }
        }
        await eventually { !coordinator.snapshot.isFinishing }
        XCTAssertEqual(coordinator.snapshot.stopReason, .inactivity)
        XCTAssertEqual(input.stops, [false])
        XCTAssertNil(coordinator.recovery())
    }

    func testStationaryLoudAmbienceReachesFiveMinuteInactivityWarning() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let activity = TestVoiceActivity()
        activity.confidentlyNonSpeech = true
        let start = ContinuousClock().now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { instant }, activityFactory: activity.make
        )
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")
        let hum = (0..<4_000).map { Float(0.08 * sin(Double($0) * .pi / 20)) }
        for tick in 0...1_200 {
            instant = start + .milliseconds(250 * tick)
            input.addSamples(hum)
            coordinator.update()
            let expected = max(0, (tick - 1) * 4_000)
            await recognition.waitUntilReceived(expected)
            await recognition.progress(through: expected, revision: tick + 1)
            guard coordinator.snapshot.isRecording else { return XCTFail("Ambience stopped capture at tick \(tick)") }
        }
        XCTAssertEqual(coordinator.snapshot.warning?.reason, .inactivity)
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
        let recoveredSamples = coordinator.recovery()?.audio.reduce(0) { $0 + $1.audioRange.count } ?? 0
        // Watermarks can release a partial frame before enough PCM arrives
        // to classify it. That fragment remains recoverable.
        XCTAssertLessThan(recoveredSamples, 10 * 16_000)
    }

    func testTimedBatchRejectsOutOfBoundsRangeWithoutFallingBackToUntimedText() async throws {
        try await assertUnreliableTimedBatchPreservesAudio(result: .outOfBounds, failure: .batchInvalidTranscript)
    }

    func testLocalTimedOutBatchKeepsOriginalAudioAndContinuesRecording() async throws {
        let input = TestCapture()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now })
        try coordinator.start(mode: .silence(.init()), transcriber: InvalidTimedBatchRecognition(result: .timedOut),
                              language: "ja")
        let voice = [Float](repeating: 0.05, count: 16_000)
        let silence = [Float](repeating: 0, count: 16_000)
        let original = voice + silence + voice + silence
        for part in [voice, silence, voice, silence] {
            input.addSamples(part)
            coordinator.update()
            XCTAssertTrue(coordinator.snapshot.isRecording)
        }
        await eventually { coordinator.update(); return coordinator.snapshot.hasUnrecognizedAudio }
        XCTAssertTrue(coordinator.snapshot.isRecording)
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
        let audio = try XCTUnwrap(coordinator.recovery()?.audio)
        XCTAssertEqual(audio.count, 2)
        XCTAssertTrue(audio.contains { $0.audioRange.contains(0..<16_000) })
        XCTAssertTrue(audio.contains { $0.audioRange.contains(32_000..<48_000) })
        for window in audio {
            XCTAssertEqual(window.clip.samples, Array(original[window.audioRange]))
        }
    }

    func testLocalPartialRecognitionKeepsGapAndContinues() async throws {
        let input = TestCapture()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now })
        try coordinator.start(mode: .silence(.init()), transcriber: InvalidTimedBatchRecognition(result: .partial),
                              language: "ja")
        for expected in 1...2 {
            input.addVoice()
            coordinator.update()
            input.addSilence()
            coordinator.update()
            await eventually { coordinator.snapshot.draft == "partial" }
            XCTAssertTrue(coordinator.snapshot.hasUnrecognizedAudio)
            XCTAssertEqual(coordinator.snapshot.pendingCount, expected - 1)
            input.addSilence()
            await eventually {
                coordinator.update()
                return coordinator.snapshot.pendingCount == expected
            }
            XCTAssertTrue(coordinator.snapshot.isRecording)
            XCTAssertTrue(coordinator.snapshot.hasUnrecognizedAudio)
        }
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
        let audio = try XCTUnwrap(coordinator.recovery()?.audio)
        guard audio.count == 2 else { return XCTFail("Expected two gaps") }
        XCTAssertEqual(audio.first?.audioRange, 1_600..<21_120)
        XCTAssertTrue(audio[0].audioRange.upperBound <= audio[1].audioRange.lowerBound)
    }

    func testBatchRecognitionErrorPreservesAudioAndReportsFailureCategory() async throws {
        try await assertUnreliableTimedBatchPreservesAudio(result: .failed, failure: .batchFailed)
    }

    private func assertUnreliableTimedBatchPreservesAudio(
        result: InvalidTimedBatchRecognition.Result, failure: MinutesCoordinator.StopFailure
    ) async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let coordinator = MinutesCoordinator(protection: protection, recorder: input, judge: nil,
                                             now: { ContinuousClock().now })
        try coordinator.start(mode: .silence(.init()),
                              transcriber: InvalidTimedBatchRecognition(result: result), language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()

        await eventually { coordinator.snapshot.stopReason == .recognition }
        XCTAssertEqual(coordinator.snapshot.stopFailure, failure)
        XCTAssertTrue(coordinator.confirmedMinutes == nil)
        XCTAssertEqual(coordinator.recovery()?.audio.map(\.audioRange), [0..<21_120, 21_120..<32_000])
    }

    func testSynchronousLockDuringStartClosesLateMicrophoneGrant() throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let coordinator = MinutesCoordinator(protection: protection, recorder: input, judge: nil,
                                             now: { ContinuousClock().now })
        input.onStart = { lock.send(.locked) }
        input.samplesBeforeStartCallback = [Float](repeating: 0.04, count: 4_800)
        input.samplesAfterStartCallback = [Float](repeating: 0.08, count: 1_600)
        XCTAssertThrowsError(try coordinator.start(mode: .silence(.init()),
                                                    transcriber: ImmediateRecognition(), language: "ja"))
        XCTAssertEqual(input.stops, [true])
        XCTAssertFalse(coordinator.snapshot.isRecording)
        XCTAssertEqual(coordinator.snapshot.stopReason, .protection)
        XCTAssertTrue(coordinator.snapshot.hasRetainedContent)
        XCTAssertFalse(coordinator.snapshot.hasRecovery)
        XCTAssertNil(coordinator.recovery())
        lock.send(.unlocked)
        let audio = coordinator.recovery()?.audio
        assertCoverage(audio, from: 0, through: 4_800)
        XCTAssertEqual(audio?.flatMap { $0.clip.samples }, [Float](repeating: 0.04, count: 4_800))
        XCTAssertFalse(coordinator.snapshot.isRecording)
    }

    func testRepeatedRecoveryReturnsTheSameConfirmedText() async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        var instant = ContinuousClock().now
        let coordinator = MinutesCoordinator(protection: protection, recorder: input, judge: nil, now: { instant })
        try coordinator.start(mode: .silence(.init()),
                              transcriber: ImmediateRecognition(), language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await eventually {
            coordinator.update()
            return coordinator.snapshot.pendingCount == 1
        }
        coordinator.stop()
        await eventually {
            coordinator.update()
            return !coordinator.snapshot.isFinishing
        }
        XCTAssertEqual(coordinator.recovery()?.pending, ["日程については"])
        instant = instant.advanced(by: .seconds(2))
        coordinator.update()
        XCTAssertEqual(coordinator.confirmedMinutes, "日程については")
        XCTAssertEqual(coordinator.recovery()?.pending, ["日程については"])
        XCTAssertTrue(coordinator.discardRecovery())
    }

    func testBusyBatchContinuesDrainingUntilRecognitionDeadline() async throws {
        let input = TestCapture()
        let recognizer = DelayedRecognition()
        let protection = MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true)
        let start = ContinuousClock().now
        var instant = start
        let coordinator = MinutesCoordinator(protection: protection, recorder: input, judge: nil, now: { instant })
        try coordinator.start(mode: .silence(.init()), transcriber: recognizer, language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await recognizer.waitUntilStarted()

        for second in 1...11 {
            instant = start.advanced(by: .seconds(second))
            input.addVoice()
            coordinator.update()
        }
        XCTAssertTrue(coordinator.snapshot.isRecording)
        XCTAssertEqual(input.drainedRanges.last?.upperBound, 13 * 16_000)

        instant = start.advanced(by: .seconds(12))
        coordinator.update()
        XCTAssertEqual(coordinator.snapshot.stopReason, .recognition)
        XCTAssertEqual(coordinator.snapshot.stopFailure, .batchTimeout)
        XCTAssertEqual(input.stopRequests, [false])
        assertCoverage(coordinator.recovery()?.audio, from: 0, through: 13 * 16_000)
        await recognizer.reply("遅れて届いた結果")
    }

    func testStoppedBatchTimeoutPreservesAudioAndIgnoresLateResult() async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let recognizer = DelayedRecognition()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        var instant = ContinuousClock().now
        let coordinator = MinutesCoordinator(protection: protection, recorder: input, judge: nil, now: { instant })
        try coordinator.start(mode: .silence(.init()),
                              transcriber: recognizer, language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await recognizer.waitUntilStarted()
        coordinator.stop()
        instant = instant.advanced(by: .seconds(4))
        coordinator.update()
        XCTAssertFalse(coordinator.snapshot.isFinishing)
        XCTAssertEqual(coordinator.snapshot.stopReason, .manual)
        XCTAssertEqual(coordinator.snapshot.stopFailure, .batchTimeout)
        assertCoverage(coordinator.recovery()?.audio, from: 0, through: 32_000)
        XCTAssertTrue(coordinator.discardRecovery())
        XCTAssertThrowsError(try coordinator.start(mode: .silence(.init()),
                                                    transcriber: ImmediateRecognition(), language: "ja"))
        await recognizer.reply("late")
        await eventually {
            (try? coordinator.start(mode: .silence(.init()),
                                    transcriber: ImmediateRecognition(), language: "ja")) != nil
        }
        XCTAssertTrue(coordinator.confirmedMinutes == nil)
        coordinator.stop()
    }

    func testIndependentSpeechEventCancelsImminentInactivityWhileRecognitionIsBusy() async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let recognizer = DelayedRecognition()
        let activity = TestVoiceActivity(automaticNonSpeech: true)
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let start = ContinuousClock().now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: protection, recorder: input, judge: nil, now: { instant },
            activityFactory: activity.make
        )
        try coordinator.start(mode: .silence(.init()),
                              transcriber: recognizer, language: "ja")
        for seconds in 0..<328 {
            instant = start.advanced(by: .seconds(seconds))
            input.addSilence()
            coordinator.update()
        }
        instant = start.advanced(by: .seconds(328))
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await recognizer.waitUntilStarted()
        XCTAssertEqual(coordinator.snapshot.warning?.reason, .inactivity)
        let firstSpeechStart = 328 * 16_000
        XCTAssertEqual(Array(activity.submitted.suffix(2)),
                       [firstSpeechStart..<(firstSpeechStart + 16_000),
                        (firstSpeechStart + 16_000)..<(firstSpeechStart + 32_000)])

        // The earlier samples are stale, even though the report arrives before
        // the recorder timeout. New samples can reach VAD while batch ASR waits.
        instant = start.advanced(by: .seconds(329))
        activity.automaticNonSpeech = false
        input.addVoice()
        coordinator.update()
        let recent = try XCTUnwrap(activity.submitted.last)
        XCTAssertEqual(recent, (firstSpeechStart + 32_000)..<(firstSpeechStart + 48_000))
        activity.send(.speech, range: 0..<16_000)
        XCTAssertEqual(coordinator.snapshot.warning?.reason, .inactivity)
        activity.send(.speech, range: recent)
        instant = start.advanced(by: .seconds(330))
        coordinator.update()
        XCTAssertTrue(coordinator.snapshot.isRecording)
        XCTAssertNil(coordinator.snapshot.warning)
        XCTAssertTrue(input.stops.isEmpty)
        lock.send(.locked)
        XCTAssertTrue(activity.cancelled)
        activity.send(.speech, range: 40_000..<48_000)
        XCTAssertEqual(coordinator.snapshot.stopReason, .protection)
        await recognizer.reply("late")
    }

    func testUnavailableDetectorKeepsDurationDeadlineAndIgnoresBatchSpeech() async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let recognition = DelayedRecognition()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let start = ContinuousClock().now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: protection, recorder: input, judge: nil, now: { instant },
            activityFactory: { _, _ in throw DetectorFailure.unavailable }
        )
        try coordinator.start(mode: .silence(.init()),
                              transcriber: recognition, language: "ja")
        XCTAssertTrue(coordinator.snapshot.activityMonitoringDegraded)
        instant = start.advanced(by: .seconds(329))
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await recognition.waitUntilStarted()
        instant = start.advanced(by: .seconds(330))
        coordinator.update()
        XCTAssertTrue(coordinator.snapshot.isRecording)
        XCTAssertNil(coordinator.snapshot.warning)
        await recognition.reply("late speech")
        await eventually {
            coordinator.update()
            return coordinator.confirmedMinutes != nil
        }
        XCTAssertTrue(coordinator.snapshot.activityMonitoringDegraded)
        instant = start.advanced(by: .seconds(3_600))
        coordinator.update()
        XCTAssertEqual(coordinator.snapshot.warning?.reason, .duration)
        instant = start.advanced(by: .seconds(3_660))
        coordinator.update()
        XCTAssertEqual(coordinator.snapshot.stopReason, .duration)
        XCTAssertEqual(input.stops, [false])
    }

    func testExpiredDurationStopsBeforeDetectorPeekAndCancellationWhileRecognitionWaits() async throws {
        let input = TestCapture()
        let activity = TestVoiceActivity(automaticNonSpeech: true)
        let recognition = DelayedRecognition()
        let lock = TestLockProvider()
        let start = ContinuousClock().now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), lockProvider: lock),
            recorder: input, judge: nil, now: { instant }, activityFactory: activity.make
        )
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")
        instant = start.advanced(by: .seconds(3_659))
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await recognition.waitUntilStarted()
        let warning = try XCTUnwrap(coordinator.snapshot.warning)
        XCTAssertEqual(warning.reason, .duration)

        instant = start.advanced(by: .seconds(3_660))
        input.onPeek = { XCTFail("Expired recording must not feed the detector") }
        activity.onCancel = {
            XCTAssertEqual(input.stops, [false])
            coordinator.respond(.continueRecording, to: warning)
            coordinator.stop()
        }
        input.addSilence()
        coordinator.update()
        XCTAssertEqual(coordinator.snapshot.stopReason, .duration)
        XCTAssertEqual(input.stopRequests, [false])
        await recognition.reply("late")
    }

    func testProtectionReleasesCaptureBeforeDetectorCancellationAndIgnoresReentry() throws {
        let input = TestCapture()
        let activity = TestVoiceActivity()
        let lock = TestLockProvider()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), lockProvider: lock),
            recorder: input, judge: nil, now: { .now }, activityFactory: activity.make
        )
        try coordinator.start(mode: .silence(.init()), transcriber: ImmediateRecognition(), language: "ja")
        activity.onCancel = {
            XCTAssertEqual(input.stops, [true])
            coordinator.stop()
            coordinator.update()
        }
        lock.send(.locked)
        XCTAssertEqual(input.stopRequests, [true])
        XCTAssertEqual(coordinator.snapshot.stopReason, .protection)
    }

    func testProtectionDuringManualCaptureStopDoesNotRequestAnotherStop() throws {
        let input = TestCapture()
        let activity = TestVoiceActivity()
        let lock = TestLockProvider()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), lockProvider: lock),
            recorder: input, judge: nil, now: { .now }, activityFactory: activity.make
        )
        try coordinator.start(mode: .silence(.init()), transcriber: ImmediateRecognition(), language: "ja")
        input.onStop = { lock.send(.locked) }
        coordinator.stop()
        XCTAssertEqual(input.stopRequests, [false])
        XCTAssertEqual(coordinator.snapshot.stopReason, .protection)
        XCTAssertTrue(activity.cancelled)
    }

    func testWarningActionsValidateStaleActivityEvidenceBeforeExpiry() throws {
        for response: MinutesStopPolicy.Response in [.continueRecording, .stopNow] {
            let input = TestCapture()
            let activity = TestVoiceActivity(automaticNonSpeech: true)
            let lock = TestLockProvider()
            let start = ContinuousClock().now
            var instant = start
            let coordinator = MinutesCoordinator(
                protection: MinutesProtection(notifications: NotificationCenter(), lockProvider: lock),
                recorder: input, judge: nil, now: { instant }, activityFactory: activity.make
            )
            try coordinator.start(mode: .silence(.init()), transcriber: ImmediateRecognition(), language: "ja")
            for seconds in 0...328 {
                instant = start.advanced(by: .seconds(seconds))
                input.addSilence()
                coordinator.update()
            }
            let warning = try XCTUnwrap(coordinator.snapshot.warning)
            instant = start.advanced(by: .seconds(330))
            coordinator.respond(response, to: warning)
            XCTAssertNil(coordinator.snapshot.warning)
            switch response {
            case .continueRecording:
                XCTAssertTrue(coordinator.snapshot.isRecording)
                XCTAssertTrue(coordinator.snapshot.activityMonitoringDegraded)
                XCTAssertTrue(input.stops.isEmpty)
                lock.send(.locked)
            case .stopNow:
                XCTAssertEqual(coordinator.snapshot.stopReason, .manual)
                XCTAssertEqual(input.stops, [false])
            }
        }
    }

    func testDetectorFailureInvalidatesAnActiveInactivityWarning() throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let activity = TestVoiceActivity(automaticNonSpeech: true)
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let start = ContinuousClock().now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: protection, recorder: input, judge: nil, now: { instant },
            activityFactory: activity.make
        )
        try coordinator.start(mode: .silence(.init()),
                              transcriber: ImmediateRecognition(), language: "ja")
        for seconds in 0...329 {
            instant = start.advanced(by: .seconds(seconds))
            input.addSilence()
            coordinator.update()
        }
        XCTAssertEqual(coordinator.snapshot.warning?.reason, .inactivity)
        XCTAssertFalse(coordinator.snapshot.activityMonitoringDegraded)
        instant = start.advanced(by: .seconds(330))
        activity.fail()
        coordinator.update()
        XCTAssertTrue(activity.cancelled)
        XCTAssertTrue(coordinator.snapshot.activityMonitoringDegraded)
        XCTAssertTrue(coordinator.snapshot.isRecording)
        XCTAssertNil(coordinator.snapshot.warning)
        instant = start.advanced(by: .seconds(3_600))
        coordinator.update()
        XCTAssertEqual(coordinator.snapshot.warning?.reason, .duration)
        lock.send(.locked)
        XCTAssertEqual(coordinator.snapshot.stopReason, .protection)
    }

    func testUnknownOrStaleDetectorEvidencePausesUntilFreshNonSpeech() throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let activity = TestVoiceActivity()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let start = ContinuousClock().now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: protection, recorder: input, judge: nil, now: { instant },
            activityFactory: activity.make
        )
        try coordinator.start(mode: .silence(.init()),
                              transcriber: ImmediateRecognition(), language: "ja")

        for (time, result, degraded): (Int, MinutesVoiceActivityUpdate.State, Bool) in [
            (0, .nonSpeech, false), (1, .unknown, true), (2, .nonSpeech, false)
        ] {
            instant = start.advanced(by: .seconds(time))
            input.addSilence()
            coordinator.update()
            activity.send(result, range: try XCTUnwrap(activity.submitted.last))
            XCTAssertEqual(coordinator.snapshot.activityMonitoringDegraded, degraded)
        }
        instant = start.advanced(by: .seconds(4))
        coordinator.update()
        XCTAssertTrue(coordinator.snapshot.activityMonitoringDegraded)
        XCTAssertFalse(activity.cancelled)
        input.addSilence()
        coordinator.update()
        activity.send(.nonSpeech, range: try XCTUnwrap(activity.submitted.last))
        XCTAssertFalse(coordinator.snapshot.activityMonitoringDegraded)
        XCTAssertTrue(coordinator.confirmedMinutes == nil)
        lock.send(.locked)
    }

    func testRecognitionCannotOvertakeFirstEmptyActivityPeek() throws {
        let input = TestCapture()
        let activity = TestVoiceActivity()
        let lock = TestLockProvider()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let coordinator = MinutesCoordinator(
            protection: protection, recorder: input, judge: nil, now: { ContinuousClock().now },
            activityFactory: { update, failure in
                activity.connect(update: update, failure: failure)
                return activity
            }
        )
        try coordinator.start(mode: .silence(.init()),
                              transcriber: ImmediateRecognition(), language: "ja")
        input.onPeek = {
            input.onPeek = nil
            input.addVoice()
        }
        coordinator.update()
        XCTAssertTrue(activity.submitted.isEmpty)
        XCTAssertTrue(input.drainedRanges.isEmpty)

        coordinator.update()
        XCTAssertEqual(activity.submitted, [0..<16_000])
        XCTAssertEqual(input.drainedRanges, [0..<16_000])
        XCTAssertFalse(activity.cancelled)
        lock.send(.locked)
    }

    func testLocalStreamingGapsAreBoundedAndOverflowAudioIsRecoverable() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now })
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")
        let voice = [Float](repeating: 0.05, count: 16_000)
        let tail = [Float](repeating: 0.0123, count: 317)
        for second in 1...121 {
            guard coordinator.snapshot.isRecording else { return XCTFail("Early stop at second \(second)") }
            input.addSamples(voice)
            coordinator.update()
            await recognition.waitUntilReceived(second * 16_000)
            if second == 121 { input.addSamples(tail) }
            await recognition.progress(through: second * 16_000, revision: second)
        }
        XCTAssertEqual(coordinator.snapshot.stopReason, .recoveryCapacity)
        XCTAssertEqual(coordinator.snapshot.stopFailure, .recoveryAudioLimit)
        XCTAssertEqual(input.stopRequests, [false])
        let recovered = try XCTUnwrap(coordinator.recovery()?.audio)
        assertCoverage(recovered, from: 0, through: 121 * 16_000 + tail.count)
        XCTAssertTrue(recovered.dropLast().allSatisfy { $0.clip.samples.allSatisfy { $0 == 0.05 } })
        XCTAssertEqual(recovered.last?.clip.samples, tail)
        XCTAssertEqual(coordinator.recovery()?.audio.map(\.audioRange), recovered.map(\.audioRange))
        XCTAssertNil(coordinator.confirmedMinutes)
    }

    func testFinalAlignedSpeechAllowsMoreThan120SecondsOfScatteredGaps() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now })
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")
        let speech = (60 * 16_000 + 4_000)..<(60 * 16_000 + 12_000)
        for second in 1...123 {
            guard coordinator.snapshot.isRecording else { return XCTFail("Early stop at second \(second)") }
            input.addVoice()
            coordinator.update()
            await recognition.waitUntilReceived(second * 16_000)
            if second == 61 {
                await recognition.send("確認しました", range: speech, revision: second,
                                       final: true, through: second * 16_000)
            } else {
                await recognition.progress(through: second * 16_000, revision: second)
            }
        }
        XCTAssertTrue(coordinator.snapshot.isRecording)
        coordinator.stop()
        await eventually { !coordinator.snapshot.isFinishing }
        XCTAssertEqual(input.stopRequests, [false])
        let recovery = try XCTUnwrap(coordinator.recovery())
        assertCoverage(recovery.audio.filter { $0.audioRange.upperBound <= speech.lowerBound },
                       from: 0, through: speech.lowerBound)
        assertCoverage(recovery.audio.filter { $0.audioRange.lowerBound >= speech.upperBound },
                       from: speech.upperBound, through: 123 * 16_000)
        XCTAssertEqual(recovery.audio.reduce(0) { $0 + $1.audioRange.count }, 123 * 16_000 - speech.count)
    }

    func testStreamingWatermarkWithoutTextPreservesEnergeticInput() async throws {
        let input = TestCapture()
        let lock = TestLockProvider()
        let recognition = ControlledStreamingRecognition()
        let protection = MinutesProtection(notifications: NotificationCenter(), lockProvider: lock)
        let coordinator = MinutesCoordinator(protection: protection, recorder: input, judge: nil,
                                             now: { ContinuousClock().now })
        try coordinator.start(mode: .silence(.init()),
                              transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        await recognition.waitUntilReceived(16_000)
        await recognition.progress(through: 16_000, revision: 1)
        XCTAssertTrue(coordinator.snapshot.isRecording)
        coordinator.stop()
        await eventually {
            coordinator.update()
            return !coordinator.snapshot.isFinishing
        }
        assertCoverage(coordinator.recovery()?.audio, from: 0, through: 16_000)
        XCTAssertNil(coordinator.confirmedMinutes)
    }

    func testCaptureFailureStopsOnceAndRetainsAdmittedAudio() async throws {
        let input = TestCapture()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now }
        )
        try coordinator.start(mode: .silence(.init()), transcriber: ImmediateRecognition(), language: "ja")
        let samples = [Float](repeating: 0.012, count: 960)
        input.addSamples(samples)
        input.captureFailed = true
        coordinator.update()
        await eventually {
            coordinator.update()
            return !coordinator.snapshot.isFinishing
        }
        XCTAssertEqual(coordinator.snapshot.stopReason, .recognition)
        XCTAssertEqual(coordinator.snapshot.stopFailure, .captureFailed)
        XCTAssertEqual(input.stopRequests, [false])
        XCTAssertEqual(coordinator.recovery()?.audio.flatMap { $0.clip.samples }, samples)
    }

    func testCaptureFailureDuringManualStopRetainsTheTriggerAndReportsTheFailure() async throws {
        let input = TestCapture()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now }
        )
        try coordinator.start(mode: .silence(.init()), transcriber: ImmediateRecognition(), language: "ja")
        let samples = [Float](repeating: 0.012, count: 960)
        input.addSamples(samples)
        input.onStop = { [weak input] in input?.captureFailed = true }
        coordinator.stop()
        await eventually {
            coordinator.update()
            return !coordinator.snapshot.isFinishing
        }
        XCTAssertEqual(coordinator.snapshot.stopReason, .manual)
        XCTAssertEqual(coordinator.snapshot.stopFailure, .captureFailed)
        XCTAssertEqual(input.stopRequests, [false])
        XCTAssertEqual(coordinator.recovery()?.audio.flatMap { $0.clip.samples }, samples)
    }

    func testCaptureBacklogReportsCapacitySource() throws {
        let input = TestCapture()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now })
        try coordinator.start(mode: .silence(.init()), transcriber: ImmediateRecognition(), language: "ja")
        input.addSamples([Float](repeating: 0.05, count: 160_001))

        coordinator.update()

        XCTAssertEqual(coordinator.snapshot.stopReason, .capacity)
        XCTAssertEqual(coordinator.snapshot.stopFailure, .captureBacklog)
        XCTAssertEqual(input.stopRequests, [false])
    }

    func testUnbrokenBatchReportsAssemblerCapacity() throws {
        let input = TestCapture()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now })
        try coordinator.start(mode: .silence(.init()), transcriber: ImmediateRecognition(), language: "ja")
        for _ in 0..<20 {
            input.addVoice()
            coordinator.update()
        }

        XCTAssertEqual(coordinator.snapshot.stopReason, .capacity)
        XCTAssertEqual(coordinator.snapshot.stopFailure, .assemblerLimit)
        XCTAssertEqual(input.stopRequests, [false])
        assertCoverage(coordinator.recovery()?.audio, from: 0, through: 320_000)
    }

    func testOversizedStreamingCandidateReportsCapacitySource() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now })
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        await recognition.waitUntilReceived(16_000)

        await recognition.send(String(repeating: "a", count: 65_537), range: 0..<16_000, revision: 1, final: true)

        XCTAssertEqual(coordinator.snapshot.stopReason, .capacity)
        XCTAssertEqual(coordinator.snapshot.stopFailure, .candidateTooLarge)
        XCTAssertEqual(input.stopRequests, [false])
        assertCoverage(coordinator.recovery()?.audio, from: 0, through: 16_000)
    }

    func testInvalidStreamingProgressReportsFailureCategory() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now })
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        await recognition.waitUntilReceived(16_000)

        await recognition.progress(through: 16_001, revision: 1)

        XCTAssertEqual(coordinator.snapshot.stopReason, .recognition)
        XCTAssertEqual(coordinator.snapshot.stopFailure, .streamInvalidProgress)
        XCTAssertEqual(input.stopRequests, [false])
        assertCoverage(coordinator.recovery()?.audio, from: 0, through: 16_000)
    }

    func testShortStreamingWatermarkStepsPreserveOriginalUnrecognizedAudio() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now })
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")

        let samples = (0..<1_600).map { $0.isMultiple(of: 2) ? Float(0.03) : -0.015 }
        input.addSamples(samples)
        coordinator.update()
        await recognition.waitUntilReceived(samples.count)
        for (index, end) in [480, 1_440, 1_600].enumerated() {
            await recognition.progress(through: end, revision: index + 1)
        }
        coordinator.stop()
        await eventually {
            coordinator.update()
            return !coordinator.snapshot.isFinishing
        }
        let recovered = try XCTUnwrap(coordinator.recovery()?.audio)
        assertCoverage(recovered, from: 0, through: samples.count)
        XCTAssertEqual(recovered.flatMap { $0.clip.samples }, samples)
        XCTAssertNil(coordinator.confirmedMinutes)
    }

    func testShortStreamingWatermarkStepsPreserveClassifiedEnergeticInteriors() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let activity = TestVoiceActivity()
        let center = NotificationCenter()
        let start = ContinuousClock().now
        var instant = start
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: center, permitsSleepOnly: true),
            recorder: input, judge: nil, now: { instant },
            activityFactory: activity.make
        )
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")

        activity.confidentlyNonSpeech = true
        let chunk: [Float] = (0..<1_600).map { $0.isMultiple(of: 29) ? 0.04 : 0.003 }
        for tick in 0..<35 {
            instant = start.advanced(by: .milliseconds(tick * 100))
            input.addSamples(chunk)
            coordinator.update()
        }
        await eventuallyAsync { await recognition.receivedAudio.count == 48_000 }
        for (index, end) in [16_000, 16_480, 17_440].enumerated() {
            await recognition.progress(through: end, revision: index + 1)
        }
        await recognition.send("認識範囲は雑音区間にも重なる", range: 17_440..<32_000,
                               revision: 4, final: true, through: 32_000)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)

        let recovered = try XCTUnwrap(coordinator.recovery()?.audio)
        assertCoverage(recovered, from: 0, through: 56_000)
        XCTAssertEqual(recovered.flatMap { $0.clip.samples }, Array(repeating: chunk, count: 35).flatMap { $0 })
    }

    func testTypingEvidenceKeepsStationaryOriginalEvenWithFinalAlignment() async throws {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let activity = TestVoiceActivity()
        activity.confidentlyNonSpeech = true
        activity.allowsAmbientCorroboration = false
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { .now }, activityFactory: activity.make
        )
        try coordinator.start(mode: .silence(.init()), transcriber: recognition, language: "ja")
        let mixed = (0..<1_600).map { Float(0.008 * sin(Double($0) * .pi / 20)) }
        for _ in 0..<35 {
            input.addSamples(mixed)
            coordinator.update()
        }
        await recognition.waitUntilReceived(48_000)
        await recognition.send("前後の認識が静かな音声と重なる", range: 16_000..<48_000,
                               revision: 1, final: true, through: 48_000)
        coordinator.stop()
        await eventually { coordinator.update(); return !coordinator.snapshot.isFinishing }
        let recovered = try XCTUnwrap(coordinator.recovery()?.audio)
        assertCoverage(recovered, from: 0, through: 56_000)
        XCTAssertEqual(recovered.flatMap { $0.clip.samples }, Array(repeating: mixed, count: 35).flatMap { $0 })
    }

    private func eventuallyAsync(_ predicate: () async -> Bool,
                                 file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<40 {
            if await predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Expected asynchronous task to finish", file: file, line: line)
    }

    private func assertCoverage(_ windows: [ContinuousAudioWindow]?, from start: Int, through end: Int,
                                file: StaticString = #filePath, line: UInt = #line) {
        var offset = start
        for window in windows ?? [] {
            XCTAssertEqual(window.audioRange.lowerBound, offset, file: file, line: line)
            offset = window.audioRange.upperBound
        }
        XCTAssertEqual(offset, end, file: file, line: line)
    }

    private func eventually(_ predicate: @MainActor () -> Bool,
                            file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<40 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Expected asynchronous task to finish", file: file, line: line)
    }
}

@MainActor
private final class TestLockProvider: MinutesLockProvider {
    private var report: (@MainActor (MinutesProtection.LockState) -> Void)?

    func observe(_ report: @escaping @MainActor (MinutesProtection.LockState) -> Void) {
        self.report = report
        send(.unlocked)
    }

    func send(_ value: MinutesProtection.LockState) { report?(value) }
}

@MainActor
final class TestCapture: MinutesAudioCapturing {
    private(set) var id: UUID?
    private var recording = false
    var onStart: (() -> Void)?
    var onPeek: (() -> Void)?
    var captureFailed = false
    var onStop: (() -> Void)?
    var samplesBeforeStartCallback: [Float] = []
    var samplesAfterStartCallback: [Float] = []
    private var sealed = false
    private var buffer = ContinuousAudioBuffer(sampleLimit: 480_000)
    private(set) var stops: [Bool] = []
    private(set) var stopRequests: [Bool] = []
    private(set) var drainedRanges: [Range<Int>] = []

    func start(id: UUID, pendingSampleLimit: Int) throws {
        self.id = id
        buffer = ContinuousAudioBuffer(sampleLimit: pendingSampleLimit)
        sealed = false
        _ = buffer.append(samplesBeforeStartCallback)
        onStart?()
        recording = true
        if !sealed { _ = buffer.append(samplesAfterStartCallback) }
    }

    func drain(id: UUID, maxSamples: Int) -> ContinuousAudioWindow? {
        guard id == self.id, let window = buffer.drain(maxSamples: maxSamples) else { return nil }
        drainedRanges.append(window.audioRange)
        return window
    }

    func status(id: UUID) -> ContinuousRecordingStatus? {
        guard id == self.id else { return nil }
        return .init(isRecording: recording, capacityReached: buffer.capacityReached,
                     captureFailed: captureFailed, pendingSampleCount: buffer.count, capturedThrough: buffer.endOffset)
    }

    func peek(id: UUID, from offset: Int, maxSamples: Int) -> ContinuousAudioWindow? {
        guard id == self.id, !sealed else { return nil }
        let audio = buffer.peek(from: offset, maxSamples: maxSamples)
        onPeek?()
        return audio
    }

    func sealForProtection(id: UUID) {
        if id == self.id { sealed = true }
    }

    func stop(id: UUID, protected: Bool) {
        stopRequests.append(protected)
        guard id == self.id, recording else { return }
        if protected { sealForProtection(id: id) }
        recording = false
        stops.append(protected)
        onStop?()
    }

    func addSamples(_ samples: [Float]) {
        if recording && !sealed { _ = buffer.append(samples) }
    }

    func addVoice() {
        if !sealed { _ = buffer.append([Float](repeating: 0.05, count: 16_000)) }
    }

    func addSilence() {
        if !sealed { _ = buffer.append([Float](repeating: 0, count: 16_000)) }
    }
}

private enum DetectorFailure: Error { case unavailable }

@MainActor
private final class TestVoiceActivity: MinutesVoiceActivity {
    private var update: ((MinutesVoiceActivityUpdate) -> Void)?
    private var failure: (() -> Void)?
    private(set) var cancelled = false
    private(set) var submitted: [Range<Int>] = []
    var confidentlyNonSpeech = false
    var allowsAmbientCorroboration: Bool?
    var automaticNonSpeech: Bool
    var onCancel: (() -> Void)?

    init(automaticNonSpeech: Bool = false) { self.automaticNonSpeech = automaticNonSpeech }

    func make(update: @escaping (MinutesVoiceActivityUpdate) -> Void,
              failure: @escaping () -> Void) throws -> any MinutesVoiceActivity {
        connect(update: update, failure: failure)
        return self
    }

    func connect(update: @escaping (MinutesVoiceActivityUpdate) -> Void, failure: @escaping () -> Void) {
        self.update = update
        self.failure = failure
    }

    func submit(_ window: ContinuousAudioWindow) throws {
        submitted.append(window.audioRange)
        if confidentlyNonSpeech {
            update?(.init(audioRange: window.audioRange, state: .nonSpeech, confidentlyNonSpeech: true,
                          allowsAmbientCorroboration: allowsAmbientCorroboration))
        } else if automaticNonSpeech {
            send(.nonSpeech, range: window.audioRange)
        }
    }

    func fail() { failure?() }

    func cancel() {
        cancelled = true
        onCancel?()
    }

    func send(_ state: MinutesVoiceActivityUpdate.State, range: Range<Int>) {
        update?(.init(audioRange: range, state: state))
    }
}



actor DelayedRecognition: Transcriber {
    private var answer: CheckedContinuation<String, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func prepare() async throws {}

    func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        await withCheckedContinuation {
            answer = $0
            started?.resume()
            started = nil
        }
    }

    func waitUntilStarted() async {
        if answer != nil { return }
        await withCheckedContinuation { started = $0 }
    }

    func reply(_ text: String) {
        answer?.resume(returning: text)
        answer = nil
    }
}

private struct ImmediateRecognition: Transcriber {
    func prepare() async throws {}
    func transcribe(_ clip: AudioClip, language: String?) async throws -> String { "日程については" }
}

private actor FinalJudgmentProbe {
    enum Outcome { case wait, fail, confirmPrefix }
    private enum Failure: Error { case inference }
    private let outcome: Outcome
    private(set) var calls = 0

    init(_ outcome: Outcome) { self.outcome = outcome }

    func evaluate(_ request: MinutesConfirmation.Request) throws -> MinutesConfirmation.Decision {
        calls += 1
        switch outcome {
        case .wait: return .wait
        case .fail: throw Failure.inference
        case .confirmPrefix: return request.pieces.count > 1 ? .confirm(pieceCount: 1, leadingBreak: .line) : .wait
        }
    }
}

private struct EOFStreamingRecognition: MinutesStreamingTranscriber {
    func prepare() async throws {}
    func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        XCTFail("Expected streaming")
        return ""
    }

    func transcribeMinutes(_ input: AsyncStream<AudioClip>, language: String?,
                           onUpdate: @escaping @MainActor @Sendable (MinutesStreamingUpdate) -> Void) async throws {
        var sampleCount = 0
        for await clip in input { sampleCount += clip.samples.count }
        guard sampleCount >= 2 else { return }
        let split = sampleCount / 2
        await onUpdate(.init(piece: .init(audioRange: 0..<split, text: "会議を始めます。"),
                             isPhraseFinal: true, revision: 1, processedThrough: split))
        await onUpdate(.init(piece: .init(audioRange: split..<sampleCount, text: "日程については"),
                             isPhraseFinal: true, revision: 2, processedThrough: sampleCount))
    }
}

private actor DelayedJudgment {
    private var answer: CheckedContinuation<MinutesConfirmation.Decision, Never>?
    private var started: CheckedContinuation<Void, Never>?
    private(set) var calls = 0

    func evaluate(_ request: MinutesConfirmation.Request) async -> MinutesConfirmation.Decision {
        calls += 1
        guard answer == nil else {
            XCTFail("Overlapping judgments")
            return .wait
        }
        return await withCheckedContinuation {
            answer = $0
            started?.resume()
            started = nil
        }
    }

    func waitUntilStarted() async {
        if answer != nil { return }
        await withCheckedContinuation { started = $0 }
    }

    func reply(_ decision: MinutesConfirmation.Decision = .confirm(pieceCount: 1, leadingBreak: .line)) {
        answer?.resume(returning: decision)
        answer = nil
    }
}


private actor ControlledStreamingRecognition: MinutesStreamingTranscriber {
    private let holdAtEOF: Bool
    private var eof: CheckedContinuation<Void, Never>?
    private var waitingForEOF: CheckedContinuation<Void, Never>?

    init(holdAtEOF: Bool = false) { self.holdAtEOF = holdAtEOF }

    private(set) var receivedAudio: [Float] = []
    private var receivedSamples: Int { receivedAudio.count }
    private var waitingFor = 0
    private var received: CheckedContinuation<Void, Never>?
    private var report: (@MainActor @Sendable (MinutesStreamingUpdate) -> Void)?

    func prepare() async throws {}

    func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        XCTFail("Expected streaming instead of batch")
        return ""
    }

    func transcribeMinutes(_ input: AsyncStream<AudioClip>, language: String?,
                           onUpdate: @escaping @MainActor @Sendable (MinutesStreamingUpdate) -> Void) async throws {
        report = onUpdate
        for await clip in input {
            receivedAudio.append(contentsOf: clip.samples)
            if receivedSamples >= waitingFor, let received {
                self.received = nil
                received.resume()
            }
        }
        if holdAtEOF {
            await withCheckedContinuation {
                eof = $0
                waitingForEOF?.resume()
                waitingForEOF = nil
            }
        }
    }

    func waitUntilHeldAtEOF() async {
        if eof != nil { return }
        await withCheckedContinuation { waitingForEOF = $0 }
    }

    func releaseEOF() {
        eof?.resume()
        eof = nil
    }

    func waitUntilReceived(_ count: Int) async {
        if receivedSamples >= count { return }
        waitingFor = count
        await withCheckedContinuation { received = $0 }
    }

    func progress(through: Int, revision: Int, retract: Bool = false) async {
        await report?(.init(piece: nil, isPhraseFinal: retract, revision: revision, processedThrough: through))
    }

    func send(_ text: String, range: Range<Int>, revision: Int, final: Bool = false, through: Int? = nil) async {
        await report?(.init(piece: .init(audioRange: range, text: text), isPhraseFinal: final,
                            revision: revision, processedThrough: through))
    }
}


private struct InvalidTimedBatchRecognition: MinutesTimedTranscriber {
    enum Result { case empty, outOfBounds, partial, timedOut, failed }
    enum Failure: Error { case recognizerUnavailable }
    let result: Result

    func prepare() async throws {}

    func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        XCTFail("Invalid timing must not fall back to text without a range")
        return "invalid fallback"
    }

    func transcribeTimed(_ clip: AudioClip, language: String?) async throws -> [MinutesConfirmation.Piece] {
        switch result {
        case .empty: return []
        case .outOfBounds: return [.init(audioRange: 0..<(clip.samples.count + 1), text: "timed text")]
        case .partial: return [.init(audioRange: 0..<1_600, text: "partial")]
        case .timedOut: throw WhisperKitTranscriber.TimingFailure.inferenceTimedOut
        case .failed: throw Failure.recognizerUnavailable
        }
    }
}

private actor RotatingRecognition: MinutesStreamingTranscriber {
    nonisolated let needsQuietRotation = true
    private var invocations = 0
    private var firstClose: CheckedContinuation<Void, Never>?
    private var firstClosing: CheckedContinuation<Void, Never>?

    func prepare() async throws {}

    func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        XCTFail("Expected streaming recognition")
        return ""
    }

    func transcribeMinutes(_ input: AsyncStream<AudioClip>, language: String?,
                           onUpdate: @escaping @MainActor @Sendable (MinutesStreamingUpdate) -> Void) async throws {
        invocations += 1
        let invocation = invocations
        var samples = 0
        for await clip in input { samples += clip.samples.count }
        if invocation == 1 {
            await withCheckedContinuation {
                firstClose = $0
                firstClosing?.resume()
                firstClosing = nil
            }
        }
        guard samples > 0 else { return }
        switch invocation {
        case 1:
            XCTAssertEqual(samples, 20_800)
            await onUpdate(.init(piece: .init(audioRange: 0..<20_800, text: "日程は"), isPhraseFinal: true,
                                 revision: 1, processedThrough: samples))
        case 2:
            XCTAssertEqual(samples, 32_000)
            await onUpdate(.init(piece: .init(audioRange: 0..<32_000, text: "来週決めます"),
                                 isPhraseFinal: true, revision: 1, processedThrough: samples))
        default:
            // The remaining silence belongs to the next analyzer, even on stop.
            await onUpdate(.init(piece: nil, isPhraseFinal: false, revision: 1, processedThrough: samples))
        }
    }

    func waitUntilFirstClose() async {
        if firstClose != nil { return }
        await withCheckedContinuation { firstClosing = $0 }
    }

    func releaseFirstClose() {
        firstClose?.resume()
        firstClose = nil
    }
}

private actor SlowRotationRecognition: MinutesStreamingTranscriber {
    nonisolated let needsQuietRotation = true
    private(set) var sessionsStarted = 0
    private(set) var sessionsReturned = 0
    private(set) var sampleCounts: [Int] = []
    private var firstClose: CheckedContinuation<Void, Never>?

    var isWaitingToClose: Bool { firstClose != nil }
    func prepare() async throws {}
    func transcribe(_ clip: AudioClip, language: String?) async throws -> String { "" }

    func transcribeMinutes(_ input: AsyncStream<AudioClip>, language: String?,
                           onUpdate: @escaping @MainActor @Sendable (MinutesStreamingUpdate) -> Void) async throws {
        sessionsStarted += 1
        let invocation = sessionsStarted
        defer { sessionsReturned += 1 }
        var count = 0
        for await clip in input { count += clip.samples.count }
        sampleCounts.append(count)
        if invocation == 1 {
            await onUpdate(.init(piece: .init(audioRange: 0..<1_600, text: "確定候補"), isPhraseFinal: true,
                                 revision: 1, processedThrough: 1_600))
            await onUpdate(.init(piece: .init(audioRange: 1_600..<3_200, text: "保留中"), isPhraseFinal: false,
                                 revision: 2, processedThrough: 1_600))
            await withCheckedContinuation { firstClose = $0 }
            await onUpdate(.init(piece: .init(audioRange: 1_600..<3_200, text: "遅延した結果"), isPhraseFinal: true,
                                 revision: 3, processedThrough: count))
            try Task.checkCancellation()
        } else if count > 0 {
            await onUpdate(.init(piece: .init(audioRange: 0..<count, text: "次の発言"), isPhraseFinal: true,
                                 revision: 1, processedThrough: count))
        }
    }

    func releaseFirstClose() {
        firstClose?.resume()
        firstClose = nil
    }
}

@MainActor
private final class QuitEditor: MinutesTextDestination {
    let displayName = "Code"
    let isAvailable = false
    func insert(_ text: String, isAuthorized: @escaping @MainActor () -> Bool) async -> MinutesDeliveryOutcome { .deferred }
}

private actor QuietRotationRecognition: MinutesStreamingTranscriber {
    nonisolated let needsQuietRotation = true
    private(set) var sessionsStarted = 0
    private(set) var consumedSamples = 0
    private(set) var finalizedSampleCounts: [Int] = []

    private let finalizesSpeech: Bool

    init(finalizesSpeech: Bool = false) { self.finalizesSpeech = finalizesSpeech }

    func prepare() async throws {}
    func transcribe(_ clip: AudioClip, language: String?) async throws -> String { "" }

    func transcribeMinutes(_ input: AsyncStream<AudioClip>, language: String?,
                           onUpdate: @escaping @MainActor @Sendable (MinutesStreamingUpdate) -> Void) async throws {
        sessionsStarted += 1
        var samples = 0
        for await clip in input {
            samples += clip.samples.count
            consumedSamples += clip.samples.count
        }
        finalizedSampleCounts.append(samples)
        let piece: MinutesConfirmation.Piece? = finalizesSpeech && sessionsStarted == 1
            ? .init(audioRange: 0..<samples, text: "認識済み") : nil
        await onUpdate(.init(piece: piece, isPhraseFinal: piece != nil, revision: 1, processedThrough: samples))
    }
}
