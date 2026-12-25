import AppKit
import XCTest
@testable import VoiceInputCore

final class PasteSafetyTests: XCTestCase {
    func testSecureInputLeavesTranscriptForManualPaste() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let keypresses = KeystrokeSpy(board.name)
        let inserter = PasteInserter(
            pasteboard: board, secureInputCheck: { true }, ownAppFrontmostCheck: { false },
            keystroke: { keypresses.capture() }, pasteDelay: 0
        )

        let outcome = await inserter.insert("transcript")

        XCTAssertEqual(outcome, .leftOnClipboard(reason: "secure-input"))
        XCTAssertEqual(keypresses.texts, [])
        XCTAssertEqual(board.string(forType: .string), "transcript")
    }

    func testOwnAppInFrontDoesNotReceiveTheAutomaticPaste() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let keypresses = KeystrokeSpy(board.name)
        let inserter = PasteInserter(
            pasteboard: board, secureInputCheck: { false }, ownAppFrontmostCheck: { true },
            keystroke: { keypresses.capture() }, pasteDelay: 0
        )

        let outcome = await inserter.insert("transcript")

        XCTAssertEqual(outcome, .leftOnClipboard(reason: "own-app-frontmost"))
        XCTAssertEqual(keypresses.texts, [])
        XCTAssertEqual(board.string(forType: .string), "transcript")
    }

    func testCancellationDuringFocusCheckLeavesClipboardAndTargetUntouched() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let initialChangeCount = board.changeCount
        let keypresses = KeystrokeSpy(board.name)
        let inserter = PasteInserter(
            pasteboard: board,
            secureInputCheck: { false },
            ownAppFrontmostCheck: {
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            },
            keystroke: { keypresses.capture() },
            pasteDelay: 0
        )

        let outcome = await Task { await inserter.insert("transcript") }.value

        XCTAssertEqual(outcome, .leftOnClipboard(reason: "cancelled"))
        XCTAssertEqual(keypresses.texts, [])
        XCTAssertEqual(board.changeCount, initialChangeCount)
        XCTAssertEqual(board.string(forType: .string), "previous")
    }

    func testPasteMakesTheTranscriptAvailableBeforeRestoringTheClipboard() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let keypresses = KeystrokeSpy(board.name)
        let inserter = PasteInserter(
            pasteboard: board, secureInputCheck: { false }, ownAppFrontmostCheck: { false },
            keystroke: { keypresses.capture() }, pasteDelay: 0
        )

        let outcome = await inserter.insert("transcript")

        XCTAssertEqual(outcome, .pasted)
        XCTAssertEqual(keypresses.texts, ["transcript"])
        await PasteInserter.waitForClipboardRestoration()
        XCTAssertEqual(board.string(forType: .string), "previous")
    }

    func testPasteKeepsClipboardDataWrittenByAnotherWriter() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let keypresses = KeystrokeSpy(board.name)
        let inserter = PasteInserter(
            pasteboard: board, secureInputCheck: { false }, ownAppFrontmostCheck: { false },
            keystroke: { keypresses.capture(replacingWith: "newer clipboard") },
            pasteDelay: 0
        )

        let outcome = await inserter.insert("transcript")

        XCTAssertEqual(outcome, .pasted)
        XCTAssertEqual(keypresses.texts, ["transcript"])
        await PasteInserter.waitForClipboardRestoration()
        XCTAssertEqual(board.string(forType: .string), "newer clipboard")
    }

    func testInsertReturnsWhileTheTargetCanStillReadTheTranscript() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let keypresses = KeystrokeSpy(board.name)
        let inserter = PasteInserter(
            pasteboard: board, secureInputCheck: { false }, ownAppFrontmostCheck: { false },
            keystroke: { keypresses.capture() }, pasteDelay: 0.3
        )

        let outcome = await inserter.insert("transcript")

        XCTAssertEqual(outcome, .pasted)
        XCTAssertEqual(board.string(forType: .string), "transcript")
        await PasteInserter.waitForClipboardRestoration()
        XCTAssertEqual(board.string(forType: .string), "previous")
    }

    @MainActor
    func testBackToBackPastesFromDifferentInsertersRestoreTheOriginalClipboard() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let keypresses = KeystrokeSpy(board.name)
        func makeInserter() -> PasteInserter {
            PasteInserter(
                pasteboard: board, secureInputCheck: { false }, ownAppFrontmostCheck: { false },
                keystroke: { keypresses.capture() }, pasteDelay: 0.1
            )
        }

        _ = await makeInserter().insert("first")
        _ = await makeInserter().insert("second")
        let sent = await makeInserter().paste("minutes", ifAllowed: { true })

        XCTAssertTrue(sent)
        XCTAssertEqual(keypresses.texts, ["first", "second", "minutes"])
        XCTAssertEqual(board.string(forType: .string), "previous")
    }

    @MainActor
    func testConcurrentPastesTakeTurnsAndRestoreTheOriginalClipboard() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let keypresses = KeystrokeSpy(board.name)
        let inserter = PasteInserter(
            pasteboard: board, secureInputCheck: { false }, ownAppFrontmostCheck: { false },
            keystroke: { keypresses.capture() }, pasteDelay: 0.02
        )
        let texts = (0..<10).map { "text \($0)" }

        await withTaskGroup(of: Void.self) { group in
            for (index, text) in texts.enumerated() {
                group.addTask {
                    if index.isMultiple(of: 2) {
                        _ = await inserter.insert(text)
                    } else {
                        _ = await inserter.paste(text, ifAllowed: { true })
                    }
                }
            }
        }
        await PasteInserter.waitForClipboardRestoration()

        XCTAssertEqual(Set(keypresses.texts), Set(texts))
        XCTAssertEqual(keypresses.texts.count, texts.count)
        XCTAssertEqual(board.string(forType: .string), "previous")
    }

    func testCancellationWhileAnEarlierPasteHoldsTheClipboardLeavesItUntouched() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let keypresses = KeystrokeSpy(board.name)
        func makeInserter(secureInput: Bool) -> PasteInserter {
            PasteInserter(
                pasteboard: board, secureInputCheck: { secureInput }, ownAppFrontmostCheck: { false },
                keystroke: { keypresses.capture() }, pasteDelay: 0.1
            )
        }

        _ = await makeInserter(secureInput: false).insert("first")
        let abandoned = Task { await makeInserter(secureInput: true).insert("second") }
        abandoned.cancel()
        let outcome = await abandoned.value

        XCTAssertEqual(outcome, .leftOnClipboard(reason: "cancelled"))
        XCTAssertEqual(keypresses.texts, ["first"])
        XCTAssertEqual(board.string(forType: .string), "previous")
    }

    @MainActor
    func testQuittingRightAfterAPasteRestoresTheClipboardOnceTheTargetHadTimeToReadIt() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let keypresses = KeystrokeSpy(board.name)
        let inserter = PasteInserter(
            pasteboard: board, secureInputCheck: { false }, ownAppFrontmostCheck: { false },
            keystroke: { keypresses.capture() }, pasteDelay: 0.3
        )
        let delegate = AppDelegate()

        let start = ContinuousClock.now
        _ = await inserter.insert("transcript")
        XCTAssertEqual(board.string(forType: .string), "transcript")
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))

        XCTAssertEqual(board.string(forType: .string), "previous")
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .seconds(0.3))
    }

    func testUnresponsiveClipboardOwnerDoesNotBlockPastesAfterAStuckDictation() async {
        await assertLaterPasteSucceeds { await $0.insert("stuck") != .pasted }
    }

    func testUnresponsiveClipboardOwnerDoesNotBlockPastesAfterStuckMinutes() async {
        await assertLaterPasteSucceeds { await !$0.paste("stuck", ifAllowed: { true }) }
    }

    func testQuittingKeepsATranscriptLeftForManualPaste() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let inserter = PasteInserter(
            pasteboard: board, secureInputCheck: { false }, ownAppFrontmostCheck: { false },
            keystroke: { false }, pasteDelay: 0
        )

        let outcome = await inserter.insert("transcript")
        PasteInserter.restoreClipboardBeforeExit()

        XCTAssertEqual(outcome, .leftOnClipboard(reason: "event-failed"))
        XCTAssertEqual(board.string(forType: .string), "transcript")
    }

    /// `stuckPaste` returns true if it sent nothing.
    private func assertLaterPasteSucceeds(
        after stuckPaste: @escaping @Sendable (PasteInserter) async -> Bool
    ) async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let owner = UnresponsiveClipboardOwner()
        let promised = NSPasteboardItem()
        promised.setDataProvider(owner, forTypes: [.string])
        board.clearContents()
        board.writeObjects([promised])
        let keypresses = KeystrokeSpy(board.name)
        let inserter = PasteInserter(
            pasteboard: board, secureInputCheck: { false }, ownAppFrontmostCheck: { false },
            keystroke: { keypresses.capture() }, pasteDelay: 0.2, captureTimeout: 0.1
        )

        let stuck = Task.detached { await stuckPaste(inserter) }
        await fulfillment(of: [owner.asked], timeout: 5)
        board.clearContents()
        board.setString("newer clipboard", forType: .string)
        let finished = expectation(description: "later paste")
        let later = Task.detached {
            let outcome = await inserter.insert("later")
            finished.fulfill()
            return outcome
        }
        await fulfillment(of: [finished], timeout: 5)
        owner.respond()

        let laterOutcome = await later.value
        // The stuck paste ends while the later one still borrows the clipboard. It must not hand
        // over a turn it no longer has.
        let stuckSentNothing = await stuck.value
        _ = await inserter.insert("last")
        await PasteInserter.waitForClipboardRestoration()
        XCTAssertEqual(laterOutcome, .pasted)
        XCTAssertTrue(stuckSentNothing)
        XCTAssertEqual(keypresses.texts, ["later", "last"])
        XCTAssertEqual(board.string(forType: .string), "newer clipboard")
    }

    @MainActor
    func testConditionalPasteLeavesClipboardUntouchedWhenFocusIsElsewhere() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let initialChangeCount = board.changeCount
        let keypresses = KeystrokeSpy(board.name)
        let inserter = PasteInserter(pasteboard: board, keystroke: { keypresses.capture() }, pasteDelay: 0)

        let sent = await inserter.paste("minutes", ifAllowed: { false })

        XCTAssertFalse(sent)
        XCTAssertEqual(keypresses.texts, [])
        XCTAssertEqual(board.changeCount, initialChangeCount)
    }

    @MainActor
    func testConditionalPasteRestoresClipboardWhenFocusLeavesJustBeforeSending() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let keypresses = KeystrokeSpy(board.name)
        let inserter = PasteInserter(pasteboard: board, keystroke: { keypresses.capture() }, pasteDelay: 0)
        var checks = 0

        let sent = await inserter.paste("minutes", ifAllowed: { checks += 1; return checks == 1 })

        XCTAssertFalse(sent)
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(keypresses.texts, [])
        XCTAssertEqual(board.string(forType: .string), "previous")
    }

    @MainActor
    func testConditionalPasteSendsOnceAndRestoresClipboard() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let keypresses = KeystrokeSpy(board.name)
        let inserter = PasteInserter(pasteboard: board, keystroke: { keypresses.capture() }, pasteDelay: 0)

        let sent = await inserter.paste("minutes", ifAllowed: { true })

        XCTAssertTrue(sent)
        XCTAssertEqual(keypresses.texts, ["minutes"])
        XCTAssertEqual(board.string(forType: .string), "previous")
    }

    private func privateClipboard() -> NSPasteboard {
        let board = NSPasteboard(name: NSPasteboard.Name("PasteSafetyTests-\(UUID().uuidString)"))
        board.clearContents()
        XCTAssertTrue(board.setString("previous", forType: .string))
        return board
    }
}

private final class KeystrokeSpy: @unchecked Sendable {
    private let boardName: NSPasteboard.Name
    private let lock = NSLock()
    private var captured: [String?] = []

    init(_ boardName: NSPasteboard.Name) { self.boardName = boardName }

    var texts: [String?] { lock.withLock { captured } }

    func capture(replacingWith newerText: String? = nil) -> Bool {
        let board = NSPasteboard(name: boardName)
        let text = board.string(forType: .string)
        lock.withLock { captured.append(text) }
        if let newerText {
            board.clearContents()
            board.setString(newerText, forType: .string)
        }
        return true
    }
}

/// Promises clipboard data, then keeps the reader waiting until `respond()`.
private final class UnresponsiveClipboardOwner: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    let asked = XCTestExpectation(description: "clipboard data requested")
    private let response = DispatchSemaphore(value: 0)

    func respond() { response.signal() }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
        asked.fulfill()
        response.wait()
        item.setString("promised", forType: type)
    }
}
