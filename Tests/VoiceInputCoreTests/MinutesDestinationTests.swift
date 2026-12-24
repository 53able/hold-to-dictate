import DictationCore
import XCTest
@testable import VoiceInputCore

@MainActor
final class MinutesDestinationTests: XCTestCase {
    func testWritesAtCaretAndConfirmsUTF16Movement() async {
        let editor = FakeEditor()
        let outcome = await editor.destination.insert("会議👋", isAuthorized: { true })
        XCTAssertEqual(outcome, .written)
        XCTAssertEqual(editor.pasted, ["会議👋"])
    }

    func testHoldsWhileUnfocusedSelectingTypingOrUnauthorized() async {
        let editor = FakeEditor()
        editor.selection = nil
        var outcome = await editor.destination.insert("a", isAuthorized: { true })
        XCTAssertEqual(outcome, .deferred)
        editor.selection = NSRange(location: 0, length: 3)
        outcome = await editor.destination.insert("a", isAuthorized: { true })
        XCTAssertEqual(outcome, .deferred)
        editor.selection = NSRange(location: 0, length: 0)
        editor.typing = true
        outcome = await editor.destination.insert("a", isAuthorized: { true })
        XCTAssertEqual(outcome, .deferred)
        editor.typing = false
        outcome = await editor.destination.insert("a", isAuthorized: { false })
        XCTAssertEqual(outcome, .deferred)
        XCTAssertEqual(editor.pasted, [])
    }

    func testRechecksCaretImmediatelyBeforeSending() async {
        let editor = FakeEditor()
        editor.beforePaste = { editor.selection = NSRange(location: 9, length: 0) }
        let outcome = await editor.destination.insert("a", isAuthorized: { true })
        XCTAssertEqual(outcome, .deferred)
        XCTAssertEqual(editor.pasted, [])
    }

    func testUnmovedCaretIsUnverified() async {
        let editor = FakeEditor()
        editor.movesCaret = false
        let outcome = await editor.destination.insert("a", isAuthorized: { true })
        XCTAssertEqual(outcome, .unverified)
    }

    func testTerminalsAreExcluded() {
        XCTAssertTrue(MinutesDestination.isTerminal("com.apple.Terminal"))
        XCTAssertFalse(MinutesDestination.isTerminal("com.microsoft.VSCode"))
        XCTAssertFalse(MinutesDestination.isTerminal(nil))
    }

    func testConfirmedTextReachesEditorDuringRecordingAndNextStartNeedsNoDiscard() async throws {
        let run = try await RecordedMinutes()
        await run.eventually { run.destination.received.count == 1 && run.coordinator.snapshot.undeliveredCount == 0 }
        XCTAssertEqual(run.destination.received, ["日程を決めます"])
        XCTAssertTrue(run.coordinator.snapshot.isRecording)
        XCTAssertEqual(run.coordinator.snapshot.destinationName, "エディタ")
        run.advance(5)
        run.coordinator.update()
        run.coordinator.stop()
        XCTAssertEqual(run.destination.attempts, 1)
        XCTAssertFalse(run.coordinator.snapshot.hasRetainedContent)
        XCTAssertEqual(run.coordinator.confirmedMinutes, "日程を決めます")
        XCTAssertNoThrow(try run.coordinator.start(mode: .silence(.init()), transcriber: DelayedRecognition(), language: "ja"))
    }

    func testHeldTextIsSentOnceAfterStopWhenEditorReturns() async throws {
        let run = try await RecordedMinutes(outcome: .deferred)
        await run.eventually { run.destination.attempts == 1 }
        run.coordinator.stop()
        XCTAssertEqual(run.coordinator.snapshot.undeliveredCount, 1)
        XCTAssertTrue(run.coordinator.snapshot.hasRetainedContent)
        run.destination.outcome = .written
        await run.eventually { run.advance(1); run.coordinator.update(); return run.coordinator.snapshot.undeliveredCount == 0 }
        run.advance(5)
        run.coordinator.update()
        XCTAssertEqual(run.destination.received, ["日程を決めます"])
        XCTAssertFalse(run.coordinator.snapshot.hasRetainedContent)
    }

    func testUnverifiedDeliveryIsNotRepeatedAndStaysRecoverable() async throws {
        let run = try await RecordedMinutes(outcome: .unverified)
        await run.eventually { run.destination.attempts == 1 && run.coordinator.snapshot.undeliveredCount == 0 }
        run.advance(5)
        run.coordinator.update()
        run.coordinator.stop()
        await Task.yield()
        XCTAssertEqual(run.destination.attempts, 1)
        XCTAssertTrue(run.coordinator.snapshot.hasUnverifiedDelivery)
        XCTAssertEqual(run.coordinator.recovery()?.pending, ["日程を決めます"])
    }

    func testManualCopyWithdrawsHeldText() async throws {
        let run = try await RecordedMinutes(outcome: .deferred)
        await run.eventually { run.destination.attempts == 1 }
        run.coordinator.confirmedMinutesCopied("日程を決めます")
        run.destination.outcome = .written
        run.advance(5)
        run.coordinator.update()
        await Task.yield()
        XCTAssertEqual(run.destination.received, [])
        run.coordinator.stop()
        XCTAssertEqual(run.coordinator.recovery()?.pending, ["日程を決めます"])
    }

    func testSleepStopsDeliveryAndKeepsText() async throws {
        let run = try await RecordedMinutes(outcome: .deferred)
        await run.eventually { run.destination.attempts == 1 }
        run.center.post(name: NSWorkspace.willSleepNotification, object: nil)
        run.center.post(name: NSWorkspace.didWakeNotification, object: nil)
        run.destination.outcome = .written
        run.advance(5)
        run.coordinator.update()
        await Task.yield()
        XCTAssertEqual(run.destination.received, [])
        XCTAssertEqual(run.coordinator.snapshot.undeliveredCount, 0, "must not promise delivery that never happens")
        XCTAssertNil(run.coordinator.snapshot.destinationName)
        XCTAssertEqual(run.coordinator.snapshot.abandonedCount, 1)
        XCTAssertEqual(run.coordinator.recovery()?.pending, ["日程を決めます"])
    }

    func testQuittingEditorEndsDeliveryAndKeepsText() async throws {
        let run = try await RecordedMinutes(outcome: .deferred)
        await run.eventually { run.destination.attempts == 1 }
        run.coordinator.stop()
        run.destination.isAvailable = false
        run.advance(5)
        run.coordinator.update()
        await Task.yield()
        XCTAssertEqual(run.destination.attempts, 1)
        XCTAssertEqual(run.coordinator.snapshot.undeliveredCount, 0)
        XCTAssertNil(run.coordinator.snapshot.destinationName)
        XCTAssertEqual(run.coordinator.snapshot.abandonedCount, 1)
        XCTAssertEqual(run.coordinator.recovery()?.pending, ["日程を決めます"])
    }

    func testDeliveryWaitsWhileAnotherPasteIsAllowedToFinish() async throws {
        let run = try await RecordedMinutes(allowsDelivery: false)
        run.advance(5)
        run.coordinator.update()
        await Task.yield()
        XCTAssertEqual(run.destination.attempts, 0)
        run.coordinator.allowsDelivery = { true }
        run.coordinator.update()
        await run.eventually { run.destination.received == ["日程を決めます"] }
    }
}

@MainActor
private final class FakeEditor {
    var selection: NSRange? = NSRange(location: 4, length: 0)
    var typing = false
    var movesCaret = true
    var beforePaste: (() -> Void)?
    private(set) var pasted: [String] = []

    var destination: MinutesDestination {
        MinutesDestination(displayName: "エディタ", selection: { self.selection },
                           confirmCaret: { self.selection == $0 }, isUserTyping: { self.typing },
                           paste: { text, isAllowed in
            self.beforePaste?()
            guard isAllowed() else { return false }
            self.pasted.append(text)
            if self.movesCaret, let range = self.selection {
                self.selection = NSRange(location: range.location + text.utf16.count, length: 0)
            }
            return true
        })
    }
}

@MainActor
private final class FakeDestination: MinutesTextDestination {
    let displayName = "エディタ"
    var isAvailable = true
    var outcome: MinutesDeliveryOutcome
    private(set) var attempts = 0
    private(set) var received: [String] = []

    init(_ outcome: MinutesDeliveryOutcome) { self.outcome = outcome }

    func insert(_ text: String, isAuthorized: @escaping @MainActor () -> Bool) async -> MinutesDeliveryOutcome {
        attempts += 1
        guard isAuthorized() else { return .deferred }
        if outcome != .deferred { received.append(text) }
        return outcome
    }
}

/// Minutes that are still recording, with one confirmed sentence.
@MainActor
private final class RecordedMinutes {
    let center = NotificationCenter()
    let destination: FakeDestination
    private(set) var coordinator: MinutesCoordinator!
    private var instant = ContinuousClock().now

    init(outcome: MinutesDeliveryOutcome = .written, allowsDelivery: Bool = true) async throws {
        destination = FakeDestination(outcome)
        let input = TestCapture()
        let recognition = DelayedRecognition()
        coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: center, permitsSleepOnly: true),
            recorder: input, judge: nil, now: { [unowned self] in self.instant })
        coordinator.allowsDelivery = { allowsDelivery }
        try coordinator.start(destination: destination, mode: .silence(.init()), transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSilence()
        coordinator.update()
        await recognition.waitUntilStarted()
        await recognition.reply("日程を決めます")
        await eventually { self.coordinator.update(); return self.coordinator.confirmedMinutes != nil }
    }

    func advance(_ seconds: Int) { instant = instant.advanced(by: .seconds(seconds)) }

    func eventually(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("Condition was not met", file: file, line: line)
    }
}
