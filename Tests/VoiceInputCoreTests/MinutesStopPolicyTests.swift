import XCTest
import DictationCore

final class MinutesStopPolicyTests: XCTestCase {
    private let start = ContinuousClock().now

    func testIdleWarningAndStopAtExactBoundaries() throws {
        var policy = MinutesStopPolicy(startedAt: start)
        XCTAssertEqual(policy.nextTransition, time(300))
        XCTAssertEqual(policy.advance(to: time(300, minusMillisecond: true)), .recording)
        let warning = try displayedWarning(policy.advance(to: time(300)))
        XCTAssertEqual(warning.reason, .inactivity)
        XCTAssertEqual(warning.deadline, time(330))
        XCTAssertEqual(policy.nextTransition, time(330))
        XCTAssertEqual(policy.advance(to: time(330, minusMillisecond: true)), .warning(warning))
        XCTAssertEqual(policy.advance(to: time(330)), .stopped(.inactivity))
        XCTAssertEqual(policy.stop(at: time(331)), .stopped(.inactivity))
        XCTAssertNil(policy.nextTransition)
    }

    func testSuspendingInactivityAtExpiryPreservesDurationWarning() throws {
        var policy = MinutesStopPolicy(startedAt: start, monitorInactivityFromStart: false)
        XCTAssertEqual(policy.nextTransition, time(3_600))
        policy.speechChanged(isSpeaking: false, at: time(0))
        let warning = try displayedWarning(policy.advance(to: time(300)))
        XCTAssertEqual(warning.reason, .inactivity)
        XCTAssertEqual(policy.suspendInactivity(at: time(330)), .recording)
        XCTAssertEqual(policy.respond(.stopNow, to: warning, at: time(331)), .recording)
        XCTAssertEqual(try displayedWarning(policy.advance(to: time(3_600))).reason, .duration)
        XCTAssertEqual(policy.advance(to: time(3_660)), .stopped(.duration))
    }

    func testSpeechResumesAndRestartsInactivityOnlyAfterItEnds() throws {
        var policy = MinutesStopPolicy(startedAt: start)
        let warning = try displayedWarning(policy.advance(to: time(300)))
        XCTAssertEqual(policy.speechChanged(isSpeaking: true, at: time(320)), .recording)
        XCTAssertEqual(policy.respond(.stopNow, to: warning, at: time(321)), .recording)
        XCTAssertEqual(policy.nextTransition, time(3_600))
        XCTAssertEqual(policy.speechChanged(isSpeaking: false, at: time(340)), .recording)
        XCTAssertEqual(policy.speechChanged(isSpeaking: false, at: time(400)), .recording)
        XCTAssertEqual(policy.nextTransition, time(640))
        XCTAssertEqual(try displayedWarning(policy.advance(to: time(640))).deadline, time(670))
    }

    func testEarlierDeadlineWinsAndSpeechLeavesDurationWarning() throws {
        for (endedAt, deadline, reason): (Int, Int, MinutesStopPolicy.Reason) in [
            (3_280, 3_610, .inactivity), (3_330, 3_660, .duration), (3_350, 3_660, .duration)
        ] {
            var policy = MinutesStopPolicy(startedAt: start)
            policy.speechChanged(isSpeaking: true, at: time(0))
            policy.speechChanged(isSpeaking: false, at: time(endedAt))
            let warning = try displayedWarning(policy.advance(to: time(deadline == 3_610 ? 3_600 : 3_650)))
            XCTAssertEqual(warning.deadline, time(deadline))
            XCTAssertEqual(warning.reason, reason)
            let afterSpeech = try displayedWarning(policy.speechChanged(isSpeaking: true, at: time(deadline - 1)))
            XCTAssertEqual(afterSpeech.reason, .duration)
            XCTAssertEqual(afterSpeech.deadline, time(3_660))
            XCTAssertEqual(policy.advance(to: time(3_660)), .stopped(.duration))
        }
    }

    func testExtendBothWarningsOnlyWhenBothWereVisible() throws {
        var policy = MinutesStopPolicy(startedAt: start)
        policy.speechChanged(isSpeaking: true, at: time(0))
        policy.speechChanged(isSpeaking: false, at: time(3_280))
        let idle = try displayedWarning(policy.advance(to: time(3_580)))
        XCTAssertEqual(policy.respond(.continueRecording, to: idle, at: time(3_590)), .recording)
        XCTAssertEqual(policy.nextTransition, time(3_600))
        let duration = try displayedWarning(policy.advance(to: time(3_600)))
        XCTAssertEqual(duration.reason, .duration)

        policy = MinutesStopPolicy(startedAt: start)
        policy.speechChanged(isSpeaking: true, at: time(0))
        policy.speechChanged(isSpeaking: false, at: time(3_280))
        let both = try displayedWarning(policy.advance(to: time(3_600)))
        XCTAssertEqual(policy.respond(.continueRecording, to: both, at: time(3_605)), .recording)
        policy.speechChanged(isSpeaking: true, at: time(3_606))
        XCTAssertEqual(policy.advance(to: time(3_660)), .recording)
        XCTAssertEqual(policy.nextTransition, time(7_205))
    }

    func testExpiredAndPreviousSessionActionsCannotExtendRecording() throws {
        var old = MinutesStopPolicy(startedAt: start)
        let previous = try displayedWarning(old.advance(to: time(300)))
        var current = MinutesStopPolicy(startedAt: start)
        let warning = try displayedWarning(current.advance(to: time(300)))
        XCTAssertEqual(current.respond(.continueRecording, to: previous, at: time(310)), .warning(warning))
        XCTAssertEqual(current.respond(.continueRecording, to: warning, at: time(330)), .stopped(.inactivity))
        XCTAssertEqual(current.speechChanged(isSpeaking: true, at: time(331)), .stopped(.inactivity))
    }

    func testWarningActionBecomesStaleWhenSecondWarningStarts() throws {
        var policy = MinutesStopPolicy(startedAt: start)
        policy.speechChanged(isSpeaking: true, at: time(0))
        policy.speechChanged(isSpeaking: false, at: time(3_280))
        let idle = try displayedWarning(policy.advance(to: time(3_580)))
        let overlap = try displayedWarning(policy.respond(.continueRecording, to: idle, at: time(3_600)))
        XCTAssertNotEqual(overlap, idle)
        XCTAssertEqual(overlap.deadline, time(3_610))
        XCTAssertEqual(policy.respond(.continueRecording, to: overlap, at: time(3_601)), .recording)
        XCTAssertEqual(policy.nextTransition, time(3_901))
    }

    func testExtendingDurationDoesNotStartInactivityDuringSpeech() throws {
        var policy = MinutesStopPolicy(startedAt: start)
        policy.speechChanged(isSpeaking: true, at: time(1))
        let warning = try displayedWarning(policy.advance(to: time(3_600)))
        XCTAssertEqual(warning.reason, .duration)
        XCTAssertEqual(policy.respond(.continueRecording, to: warning, at: time(3_620)), .recording)
        XCTAssertEqual(policy.nextTransition, time(7_220))
    }

    func testWarningGenerationDoesNotRestoreActionAfterOverlapEnds() throws {
        var policy = MinutesStopPolicy(startedAt: start, monitorInactivityFromStart: false)
        policy.speechChanged(isSpeaking: false, at: time(3_330))
        let original = try displayedWarning(policy.advance(to: time(3_600)))
        let overlap = try displayedWarning(policy.advance(to: time(3_630)))
        let current = try displayedWarning(policy.speechChanged(isSpeaking: true, at: time(3_640)))

        XCTAssertNotEqual(original, overlap)
        XCTAssertEqual(original.reason, current.reason)
        XCTAssertEqual(original.deadline, current.deadline)
        XCTAssertNotEqual(original, current)
        XCTAssertEqual(policy.respond(.stopNow, to: original, at: time(3_641)), .warning(current))
        XCTAssertEqual(policy.respond(.continueRecording, to: current, at: time(3_660)), .stopped(.duration))
    }

    func testSuspendingUntrustedInactivityAtSharedDeadlineStillStopsForDuration() {
        var policy = MinutesStopPolicy(startedAt: start, monitorInactivityFromStart: false)
        policy.speechChanged(isSpeaking: false, at: time(3_330))
        XCTAssertEqual(policy.suspendInactivity(at: time(3_660)), .stopped(.duration))
    }

    private func time(_ seconds: Int, minusMillisecond: Bool = false) -> ContinuousClock.Instant {
        start.advanced(by: .seconds(seconds) - .milliseconds(minusMillisecond ? 1 : 0))
    }

    private func displayedWarning(_ state: MinutesStopPolicy.State) throws -> MinutesStopPolicy.Warning {
        guard case .warning(let warning) = state else {
            return try XCTUnwrap(nil, "Expected a warning, got \(state)")
        }
        return warning
    }
}
