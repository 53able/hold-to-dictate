import AppKit
import DictationCore
import XCTest
@testable import VoiceInputCore

@MainActor
final class MinutesJudgePrewarmingTests: XCTestCase {
    func testSpareSessionSelectsMatchingPromptOnlyOnce() {
        let start = ContinuousClock.now
        let readyAt = start.advanced(by: .seconds(1))
        var warmed: [TestSession] = []
        let spare = MinutesJudge.SpareSession(make: { TestSession($0) }, warm: { warmed.append($0) })
        spare.setPrewarming(true, at: start)
        spare.setPrewarming(true, at: start)
        XCTAssertEqual(warmed.count, 1)
        let first = spare.take(for: .prefix, at: readyAt)
        XCTAssertTrue(first === warmed.first)
        XCTAssertFalse(first === spare.take(for: .prefix, at: readyAt))

        spare.setPrewarming(true, at: start)
        let boundary = spare.take(for: .boundary, at: readyAt)
        XCTAssertEqual(boundary.route, .boundary)
        XCTAssertFalse(boundary === warmed.last)
        spare.setPrewarming(true, at: start)
        XCTAssertEqual(warmed.last?.route, .boundary)
        XCTAssertTrue(warmed.last === spare.take(for: .boundary, at: readyAt))
    }

    func testSpareSessionSkipsEarlyWarmAndClearsOnDisable() {
        let start = ContinuousClock.now
        var warmed: [TestSession] = []
        let spare = MinutesJudge.SpareSession(make: { TestSession($0) }, warm: { warmed.append($0) })
        _ = spare.take(for: .intent, at: start)
        spare.setPrewarming(true, at: start)
        XCTAssertEqual(warmed.last?.route, .intent)
        XCTAssertFalse(warmed.last === spare.take(for: .intent, at: start.advanced(by: .milliseconds(999))))
        spare.setPrewarming(true, at: start)
        spare.setPrewarming(false, at: start)
        XCTAssertFalse(warmed.last === spare.take(for: .intent, at: start.advanced(by: .seconds(2))))
        spare.setPrewarming(false, at: start)
        spare.setPrewarming(true, at: start)
        XCTAssertEqual(warmed.last?.route, .prefix)
    }

    func testPrewarmLifecycleRequiresRecordingWithOverlay() throws {
        let notifications = NotificationCenter()
        let protection = MinutesProtection(notifications: notifications, permitsSleepOnly: true)
        var prewarming: [Bool] = []
        let coordinator = MinutesCoordinator(
            protection: protection, recorder: TestCapture(), judge: { _ in .wait },
            now: { .now }, judgmentPrewarming: { prewarming.append($0) }
        )
        try coordinator.start(mode: .silence(.init()), transcriber: UnusedRecognition(), language: "ja")
        XCTAssertEqual(prewarming, [])
        XCTAssertTrue(coordinator.setMode(.contextual))
        XCTAssertTrue(coordinator.setMode(.contextual))
        XCTAssertTrue(coordinator.setMode(.silence(.init())))
        XCTAssertEqual(prewarming, [true, false])
        XCTAssertTrue(coordinator.setMode(.contextual))
        coordinator.stop()
        coordinator.update()
        XCTAssertEqual(prewarming, [true, false, true, false])

        try coordinator.start(mode: .contextual, transcriber: UnusedRecognition(), language: "ja")
        notifications.post(name: NSWorkspace.willSleepNotification, object: nil)
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(prewarming, [true, false, true, false, true, false])
        XCTAssertFalse(coordinator.snapshot.isRecording)
    }

    private final class TestSession {
        let route: MinutesJudge.PromptRoute

        init(_ route: MinutesJudge.PromptRoute) { self.route = route }
    }

    private struct UnusedRecognition: Transcriber {
        func prepare() async throws {}

        func transcribe(_ clip: AudioClip, language: String?) async throws -> String { "" }
    }
}
