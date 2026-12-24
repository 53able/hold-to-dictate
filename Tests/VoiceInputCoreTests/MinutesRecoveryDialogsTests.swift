import AppKit
import XCTest
@testable import VoiceInputCore

final class MinutesRecoveryDialogsTests: XCTestCase {
    @MainActor
    func testFirstMinutesStartRequiresExplicitAcknowledgmentOncePerLaunch() {
        _ = NSApplication.shared
        let dialogs = MinutesRecoveryDialogs(modalWindow: { nil }, abortModal: {})
        XCTAssertFalse(dialogs.confirmScreenLockNotice { alert in
            XCTAssertTrue(alert.informativeText.contains("録音が続く場合があります"))
            XCTAssertEqual(alert.buttons.map(\.title), ["キャンセル", "録音を開始"])
            return .alertFirstButtonReturn
        })
        XCTAssertTrue(dialogs.confirmScreenLockNotice { _ in .alertSecondButtonReturn })
        XCTAssertTrue(dialogs.confirmScreenLockNotice { _ in
            XCTFail("The notice should be acknowledged for this app launch")
            return .abort
        })
    }

    @MainActor
    func testProtectionDiscardsPreSleepStartResponseAndRequiresFreshAcknowledgment() {
        _ = NSApplication.shared
        var currentModal: NSWindow?
        var aborts = 0
        let dialogs = MinutesRecoveryDialogs(modalWindow: { currentModal }, abortModal: { aborts += 1 })
        XCTAssertFalse(dialogs.confirmScreenLockNotice { alert in
            currentModal = alert.window
            dialogs.invalidate()
            currentModal = nil
            return .alertSecondButtonReturn
        })
        XCTAssertEqual(aborts, 1)
        XCTAssertTrue(dialogs.confirmScreenLockNotice { _ in .alertSecondButtonReturn })
    }

    @MainActor
    func testProtectionClearsTranscriptAbortsOwnedModalAndRejectsItsLateResponse() throws {
        _ = NSApplication.shared
        let window = NSAlert().window
        let text = NSTextView()
        text.string = "議事録"
        var currentModal: NSWindow?
        var aborts = 0
        let dialogs = MinutesRecoveryDialogs(modalWindow: { currentModal }, abortModal: { aborts += 1 })
        let interaction = try XCTUnwrap(dialogs.begin())
        XCTAssertNil(dialogs.run(window, for: interaction, clear: { text.string = "" }) {
            currentModal = window
            dialogs.invalidate()
            XCTAssertTrue(text.string.isEmpty)
            XCTAssertEqual(aborts, 1)
            dialogs.invalidate()
            XCTAssertNil(dialogs.begin())
            XCTAssertFalse(dialogs.isCurrent(interaction))
            currentModal = nil
            return .alertSecondButtonReturn
        })
        XCTAssertEqual(aborts, 1)
        dialogs.end(interaction)

        let next = try XCTUnwrap(dialogs.begin())
        XCTAssertNotEqual(next, interaction)
        XCTAssertFalse(dialogs.isCurrent(interaction))
        XCTAssertTrue(dialogs.isCurrent(next))
        XCTAssertEqual(dialogs.run(window, for: next) { .alertSecondButtonReturn }, .alertSecondButtonReturn)
        dialogs.end(next)
    }

    @MainActor
    func testProtectionInvalidatesFollowUpSaveOrDiscardBeforePresentation() throws {
        _ = NSApplication.shared
        let window = NSAlert().window
        let dialogs = MinutesRecoveryDialogs(modalWindow: { nil }, abortModal: { XCTFail("No modal to abort") })
        let interaction = try XCTUnwrap(dialogs.begin())
        XCTAssertEqual(dialogs.run(window, for: interaction) { .alertSecondButtonReturn }, .alertSecondButtonReturn)
        dialogs.invalidate()
        XCTAssertNil(dialogs.run(window, for: interaction) {
            XCTFail("Stale follow-up dialog was presented")
            return .OK
        })
        dialogs.end(interaction)
    }

    @MainActor
    func testProtectionDoesNotAbortAnotherModalCoveringTheOwnedWindow() throws {
        _ = NSApplication.shared
        let owned = NSAlert().window
        let unrelated = NSAlert().window
        var currentModal: NSWindow?
        var aborts = 0
        var cleared = false
        let dialogs = MinutesRecoveryDialogs(modalWindow: { currentModal }, abortModal: { aborts += 1 })
        let interaction = try XCTUnwrap(dialogs.begin())
        XCTAssertNil(dialogs.run(owned, for: interaction, clear: { cleared = true }) {
            currentModal = unrelated
            dialogs.invalidate()
            XCTAssertTrue(cleared)
            XCTAssertEqual(aborts, 0)
            currentModal = owned
            let deadline = Date().addingTimeInterval(0.3)
            while aborts == 0, Date() < deadline {
                _ = RunLoop.main.run(mode: .modalPanel, before: deadline)
            }
            XCTAssertEqual(aborts, 1)
            currentModal = nil
            return .OK
        })
        dialogs.end(interaction)
    }
}
