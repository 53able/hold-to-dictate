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
