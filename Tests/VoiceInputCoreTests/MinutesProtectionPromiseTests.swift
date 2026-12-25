import AppKit
import DictationCore
import XCTest
@testable import VoiceInputCore

// 出荷アプリと同じ構成（スリープ保護のみ）で検証する。画面ロックは検出しないため約束に含めない。
@MainActor
final class MinutesProtectionPromiseTests: XCTestCase {
    // docs/usage.md「議事録」7: スリープ中は録音しない。
    func testNothingIsRecordedWhileAsleep() throws {
        let session = makeSession()
        try session.start()
        session.capture.addSamples([0.1, 0.2])

        session.sleep()
        session.capture.addSamples([0.9])

        assertRefusedByProtection(session)
        XCTAssertEqual(session.isMicrophoneOpen, false)
        session.wake()
        XCTAssertEqual(session.retainedSamples, [0.1, 0.2])
    }

    // docs/usage.md「議事録」7: 復帰しても録音は自動で再開しない。
    func testRecordingDoesNotResumeByItselfAfterWake() throws {
        let session = makeSession()
        try session.start()
        session.capture.addSamples([0.1])
        session.sleep()

        session.wake()
        session.capture.addSamples([0.9])

        XCTAssertEqual(session.isMicrophoneOpen, false)
        XCTAssertEqual(session.retainedSamples, [0.1])
        XCTAssertTrue(session.coordinator.discardRecovery())
        XCTAssertNoThrow(try session.start())
        session.coordinator.stop()
    }

    // docs/usage.md「議事録」7: スリープ後に届いた認識結果は本文に入れない。
    func testRecognitionArrivingAfterSleepIsNotAddedToTheMinutes() async throws {
        let session = makeSession()
        let recognition = ControlledStreamingRecognition()
        try session.start(transcriber: recognition)
        session.capture.addVoice()
        session.coordinator.update()
        await recognition.waitUntilReceived(16_000)
        await recognition.send("スリープ前の発言。", range: 0..<8_000, revision: 1, final: true, through: 8_000)
        XCTAssertEqual(session.coordinator.snapshot.draft, "スリープ前の発言。")

        session.sleep()
        await recognition.send("スリープ後の発言。", range: 8_000..<16_000, revision: 2, final: true, through: 16_000)
        session.wake()

        XCTAssertNil(session.coordinator.confirmedMinutes)
        XCTAssertEqual(session.coordinator.recovery()?.pending, [])
        XCTAssertEqual(session.coordinator.recovery()?.draft, "スリープ前の発言。")

        // 区間ごとに認識する方式で、スリープ後に認識結果または区間の失敗が返る場合。
        for fails in [false, true] {
            let batch = makeSession()
            let delayed = DelayedRecognition()
            try batch.start(transcriber: delayed)
            batch.capture.addVoice()
            batch.coordinator.update()
            batch.capture.addSilence()
            batch.coordinator.update()
            await delayed.waitUntilStarted()

            batch.sleep()
            if fails {
                await delayed.failClip()
            } else {
                await delayed.reply("スリープ後の発言。")
            }
            // 認識結果がコーディネータに届くまで、実時間を使わずに実行を譲る。
            for _ in 0..<100 {
                try await delayed.prepare()
                await Task.yield()
            }
            batch.wake()
            batch.coordinator.update()

            XCTAssertNil(batch.coordinator.confirmedMinutes)
            XCTAssertNil(batch.coordinator.snapshot.draft)
            XCTAssertEqual(batch.coordinator.recovery()?.pending, [])
            XCTAssertEqual(batch.retainedSamples.count, 32_000, "fails: \(fails)")
        }
    }

    // docs/usage.md「議事録」7: 開始処理中にスリープしたら録音しない。
    func testSleepDuringStartClosesTheMicrophoneGrantedLate() {
        let session = makeSession()
        session.capture.samplesAfterStartCallback = [0.9]
        session.capture.onStart = { session.sleep() }

        assertRefusedByProtection(session)

        XCTAssertEqual(session.isMicrophoneOpen, false)
        session.wake()
        XCTAssertEqual(session.retainedSamples, [])
    }

    private func assertRefusedByProtection(_ session: Session, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try session.start(), file: file, line: line) { error in
            guard case MinutesCoordinator.StartError.protectionUnavailable = error else {
                return XCTFail("保護以外の理由で拒否された: \(error)", file: file, line: line)
            }
        }
    }

    private func makeSession() -> Session {
        let center = NotificationCenter()
        let capture = TestCapture()
        let protection = MinutesProtection(notifications: center, permitsSleepOnly: true)
        return Session(center: center, capture: capture,
                       coordinator: MinutesCoordinator(protection: protection, recorder: capture,
                                                       judge: nil, now: { .now }))
    }

    @MainActor
    private struct Session {
        let center: NotificationCenter
        let capture: TestCapture
        let coordinator: MinutesCoordinator

        var isMicrophoneOpen: Bool? {
            capture.id.flatMap { capture.status(id: $0)?.isRecording }
        }

        var retainedSamples: [Float] {
            coordinator.recovery()?.audio.flatMap(\.clip.samples) ?? []
        }

        func start(transcriber: any Transcriber = SilentRecognition()) throws {
            try coordinator.start(mode: .silence(.init()), transcriber: transcriber, language: "ja")
        }

        func sleep() {
            center.post(name: NSWorkspace.willSleepNotification, object: nil)
        }

        func wake() {
            center.post(name: NSWorkspace.didWakeNotification, object: nil)
        }
    }

    private struct SilentRecognition: Transcriber {
        func prepare() async throws {}
        func transcribe(_ clip: AudioClip, language: String?) async throws -> String { "" }
    }
}
