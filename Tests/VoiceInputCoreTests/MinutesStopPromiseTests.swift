import DictationCore
import Foundation
import XCTest
@testable import VoiceInputCore

@MainActor
final class MinutesStopPromiseTests: XCTestCase {
    // docs/usage.md「議事録」6
    func testFiveMinutesOfSilenceWarnsThenStopsRecording() throws {
        let meeting = try Meeting()

        meeting.listen(through: 299)
        XCTAssertNil(meeting.coordinator.snapshot.warning)
        meeting.listen(through: 300)
        XCTAssertEqual(meeting.coordinator.snapshot.warning?.reason, .inactivity)
        meeting.listen(through: 330)

        XCTAssertEqual(meeting.coordinator.snapshot.stopReason, .inactivity)
        XCTAssertFalse(meeting.coordinator.snapshot.isRecording)
        XCTAssertEqual(meeting.input.stops, [false])
    }

    // docs/usage.md「議事録」6
    func testSpeechPostponesTheSilenceStop() throws {
        let meeting = try Meeting()

        meeting.listen(through: 199)
        meeting.listen(through: 209, speaking: true)
        meeting.listen(through: 509)
        XCTAssertNil(meeting.coordinator.snapshot.warning)
        XCTAssertTrue(meeting.coordinator.snapshot.isRecording)
        meeting.listen(through: 510)

        XCTAssertEqual(meeting.coordinator.snapshot.warning?.reason, .inactivity)
    }

    // docs/usage.md「議事録」6
    func testContinuingFromTheWarningKeepsRecording() throws {
        let meeting = try Meeting()
        meeting.listen(through: 310)
        let warning = try XCTUnwrap(meeting.coordinator.snapshot.warning)

        meeting.coordinator.respond(.continueRecording, to: warning)
        XCTAssertNil(meeting.coordinator.snapshot.warning)
        meeting.listen(through: 609)

        XCTAssertTrue(meeting.coordinator.snapshot.isRecording)
        XCTAssertNil(meeting.coordinator.snapshot.warning)
    }

    // docs/usage.md「議事録」6
    func testAnExpiredWarningCannotExtendRecording() throws {
        let meeting = try Meeting()
        meeting.listen(through: 329)
        let warning = try XCTUnwrap(meeting.coordinator.snapshot.warning)

        meeting.instant = warning.deadline
        meeting.coordinator.respond(.continueRecording, to: warning)

        XCTAssertEqual(meeting.coordinator.snapshot.stopReason, .inactivity)
        XCTAssertFalse(meeting.coordinator.snapshot.isRecording)
    }
}

/// 1秒ごとに音声と発話判定を与えて録音を進める。
@MainActor
private final class Meeting {
    let input = TestCapture()
    private let activity = TestVoiceActivity()
    private let start = ContinuousClock().now
    var instant: ContinuousClock.Instant
    private var second = 0
    private(set) var coordinator: MinutesCoordinator!

    init() throws {
        instant = start
        coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { [unowned self] in instant }, activityFactory: activity.make
        )
        try coordinator.start(mode: .silence(.init()), transcriber: SilentRecognition(), language: "ja")
    }

    func listen(through end: Int, speaking: Bool = false) {
        while second <= end {
            instant = start.advanced(by: .seconds(second))
            input.addSilence()
            coordinator.update()
            if let range = activity.submitted.last {
                activity.send(speaking ? .speech : .nonSpeech, range: range)
            }
            coordinator.update()
            second += 1
        }
    }
}

private struct SilentRecognition: Transcriber {
    func prepare() async throws {}
    func transcribe(_ clip: AudioClip, language: String?) async throws -> String { "" }
}
