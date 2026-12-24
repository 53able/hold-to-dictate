import DictationCore
import XCTest
@testable import VoiceInputCore

final class MinutesDurationReplayTests: XCTestCase {
    /// Runs two 61-minute sessions concurrently against the real clock.
    @MainActor
    func testDurationExpiryAndExtensionInRealTime() async throws {
        guard ProcessInfo.processInfo.environment["HTD_DURATION_REPLAY"] == "1" else {
            throw XCTSkip("Set HTD_DURATION_REPLAY=1 to run the real-time duration check")
        }

        let clock = ContinuousClock()
        let expiring = DurationSession(clock: clock)
        let extending = DurationSession(clock: clock)
        try expiring.start()
        defer { expiring.coordinator.stop() }
        try extending.start()
        defer { extending.coordinator.stop() }

        let expiryStart = try XCTUnwrap(expiring.coordinator.snapshot.startedAt)
        let extensionStart = try XCTUnwrap(extending.coordinator.snapshot.startedAt)
        let expiryDeadline = expiryStart.advanced(by: .seconds(3_660))
        let oldExtensionDeadline = extensionStart.advanced(by: .seconds(3_660))
        let observationEnd = max(expiryDeadline, oldExtensionDeadline).advanced(by: .seconds(2))
        let silence = [Float](repeating: 0, count: 16_000)
        var extendedAt: ContinuousClock.Instant?
        var nextSample = clock.now.advanced(by: .seconds(1))

        while clock.now < observationEnd {
            try await clock.sleep(until: min(nextSample, observationEnd), tolerance: .milliseconds(50))
            if clock.now < expiryDeadline {
                guard expiring.coordinator.snapshot.isRecording else {
                    XCTFail("Expiry path stopped early: \(String(describing: expiring.coordinator.snapshot.stopReason))")
                    return
                }
            }
            guard extending.coordinator.snapshot.isRecording else {
                XCTFail("Extension path stopped early: \(String(describing: extending.coordinator.snapshot.stopReason))")
                return
            }

            if extendedAt == nil, let warning = extending.coordinator.snapshot.warning {
                XCTAssertEqual(warning.reason, .duration)
                XCTAssertEqual(warning.deadline, oldExtensionDeadline)
                extendedAt = clock.now
                extending.coordinator.respond(.continueRecording, to: warning)
                XCTAssertNil(extending.coordinator.snapshot.warning)
                XCTAssertTrue(extending.capture.stopRequests.isEmpty)
                extending.coordinator.respond(.stopNow, to: warning)
                XCTAssertTrue(extending.coordinator.snapshot.isRecording)
            }

            if expiring.coordinator.snapshot.isRecording { expiring.capture.addSamples(silence) }
            extending.capture.addSamples(silence)
            nextSample = clock.now.advanced(by: .seconds(1))
        }

        try expiring.assertDurationWarning(startedAt: expiryStart)
        try extending.assertDurationWarning(startedAt: extensionStart)
        let extensionTime = try XCTUnwrap(extendedAt)
        XCTAssertLessThan(extensionTime, oldExtensionDeadline)
        let expiredAt = try XCTUnwrap(expiring.captureStoppedAt)
        XCTAssertTrue((expiryDeadline...expiryDeadline.advanced(by: .seconds(2))).contains(expiredAt))
        XCTAssertEqual(expiring.coordinator.snapshot.stopReason, .duration)
        XCTAssertEqual(expiring.capture.stopRequests, [false])
        XCTAssertFalse(expiring.coordinator.snapshot.isFinishing)
        XCTAssertTrue(extending.coordinator.snapshot.isRecording)
        XCTAssertNil(extending.coordinator.snapshot.warning)
        XCTAssertTrue(extending.capture.stopRequests.isEmpty)

        extending.coordinator.stop()
        XCTAssertEqual(extending.coordinator.snapshot.stopReason, .manual)
        XCTAssertEqual(extending.capture.stopRequests, [false])
        print("Duration expiry after \(expiryStart.duration(to: expiredAt)); "
              + "extended after \(extensionStart.duration(to: extensionTime)) "
              + "and recorded past the original deadline.")
    }

    @MainActor
    private final class DurationSession {
        let capture = TestCapture()
        let coordinator: MinutesCoordinator
        private var warnings: [MinutesStopPolicy.Warning] = []
        private var firstWarningAt: ContinuousClock.Instant?
        private(set) var captureStoppedAt: ContinuousClock.Instant?

        init(clock: ContinuousClock) {
            coordinator = MinutesCoordinator(
                protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
                recorder: capture, judge: nil, now: { clock.now }, automaticUpdates: true
            )
            capture.onStop = { [weak self] in self?.captureStoppedAt = clock.now }
            coordinator.onChange = { [weak self] snapshot in
                guard let self, let warning = snapshot.warning, warning != warnings.last else { return }
                warnings.append(warning)
                firstWarningAt = firstWarningAt ?? clock.now
            }
        }

        func start() throws {
            try coordinator.start(mode: .silence(.init()), transcriber: SilenceTranscriber(), language: "ja")
            XCTAssertTrue(coordinator.snapshot.activityMonitoringDegraded)
        }

        func assertDurationWarning(startedAt: ContinuousClock.Instant) throws {
            XCTAssertEqual(warnings.count, 1)
            let warning = try XCTUnwrap(warnings.first)
            XCTAssertEqual(warning.reason, .duration)
            XCTAssertEqual(warning.deadline, startedAt.advanced(by: .seconds(3_660)))
            let elapsed = startedAt.duration(to: try XCTUnwrap(firstWarningAt))
            XCTAssertTrue((.seconds(3_600)...Duration.seconds(3_602)).contains(elapsed))
            print("Duration warning after \(elapsed).")
        }
    }

    private struct SilenceTranscriber: Transcriber {
        func prepare() async throws {}

        func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
            XCTFail("Synthetic silence must not produce a recognition request")
            return ""
        }
    }
}
