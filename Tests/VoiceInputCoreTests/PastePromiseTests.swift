import AppKit
import XCTest
@testable import VoiceInputCore

/// 専用のペーストボードとキー送信の代役を使う。利用者のクリップボードと入力先には触れない。
final class PastePromiseTests: XCTestCase {
    // 根拠: docs/usage.md「既知の制限」(退避 → 書き込み → Cmd+V → 復元)
    func testPasteDeliversTheTextAndThenRestoresThePreviousClipboard() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let target = TargetSpy(board.name)
        let inserter = inserter(board, target)

        let outcome = await inserter.insert("transcript")
        await PasteInserter.waitForClipboardRestoration()

        XCTAssertEqual(outcome, .pasted)
        XCTAssertEqual(target.received, ["transcript"])
        XCTAssertEqual(board.string(forType: .string), "previous")
    }

    // 根拠: docs/usage.md「既知の制限」(クリップボードの退避と復元)
    func testRestorationDoesNotOverwriteWhatAnotherAppCopiedMeanwhile() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let target = TargetSpy(board.name, thenCopies: "newer clipboard")
        let inserter = inserter(board, target)

        let outcome = await inserter.insert("transcript")
        await PasteInserter.waitForClipboardRestoration()

        XCTAssertEqual(outcome, .pasted)
        XCTAssertEqual(target.received, ["transcript"])
        XCTAssertEqual(board.string(forType: .string), "newer clipboard")
    }

    // 根拠: docs/usage.md「既知の制限」(Secure Input が有効な間はクリップボードに残すのみ)
    func testSecureInputSendsNothingAndLeavesTheTextOnTheClipboard() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let target = TargetSpy(board.name)
        let inserter = inserter(board, target, secureInput: true)

        let outcome = await inserter.insert("transcript")

        XCTAssertEqual(outcome, .leftOnClipboard(reason: "secure-input"))
        XCTAssertEqual(target.received, [])
        XCTAssertEqual(board.string(forType: .string), "transcript")
    }

    // 根拠: README.md「最初の音声入力」(貼り付けできない場合はテキストをクリップボードに残す)
    func testNothingIsPastedWhileThisAppIsFrontmost() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let target = TargetSpy(board.name)
        let inserter = inserter(board, target, ownAppFrontmost: true)

        let outcome = await inserter.insert("transcript")

        XCTAssertEqual(outcome, .leftOnClipboard(reason: "own-app-frontmost"))
        XCTAssertEqual(target.received, [])
        XCTAssertEqual(board.string(forType: .string), "transcript")
    }

    // 根拠: docs/usage.md「既知の制限」(クリップボードの退避と復元)
    func testConcurrentPastesAllArriveAndRestoreTheOriginalClipboard() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let target = TargetSpy(board.name)
        let inserter = inserter(board, target, pasteDelay: 0.02)
        let texts = (0..<10).map { "text \($0)" }

        await withTaskGroup(of: Void.self) { group in
            for text in texts {
                group.addTask { _ = await inserter.insert(text) }
            }
        }
        await PasteInserter.waitForClipboardRestoration()

        XCTAssertEqual(target.received.compactMap { $0 }.sorted(), texts.sorted())
        XCTAssertEqual(board.string(forType: .string), "previous")
    }

    // 根拠: docs/usage.md「音声入力の設定」(時間超過時の扱い)・「既知の制限」(中止時は触れない)
    func testCancelledPasteTouchesNeitherTheClipboardNorTheTarget() async {
        let board = privateClipboard()
        defer { board.releaseGlobally() }
        let initialChangeCount = board.changeCount
        let target = TargetSpy(board.name)
        let inserter = inserter(board, target)

        let outcome = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await inserter.insert("transcript")
        }.value

        XCTAssertEqual(outcome, .leftOnClipboard(reason: "cancelled"))
        XCTAssertEqual(target.received, [])
        XCTAssertEqual(board.changeCount, initialChangeCount)
        XCTAssertEqual(board.string(forType: .string), "previous")
    }

    private func privateClipboard() -> NSPasteboard {
        let board = NSPasteboard(name: NSPasteboard.Name("PastePromiseTests-\(UUID().uuidString)"))
        board.clearContents()
        XCTAssertTrue(board.setString("previous", forType: .string))
        return board
    }

    private func inserter(
        _ board: NSPasteboard, _ target: TargetSpy,
        secureInput: Bool = false, ownAppFrontmost: Bool = false, pasteDelay: TimeInterval = 0
    ) -> PasteInserter {
        PasteInserter(
            pasteboard: board, secureInputCheck: { secureInput },
            ownAppFrontmostCheck: { ownAppFrontmost },
            keystroke: { target.paste() }, pasteDelay: pasteDelay
        )
    }
}

/// Cmd+V を受けた入力先の代役。そのときクリップボードにある文字列を受け取る。
private final class TargetSpy: @unchecked Sendable {
    private let boardName: NSPasteboard.Name
    private let newerText: String?
    private let lock = NSLock()
    private var texts: [String?] = []

    init(_ boardName: NSPasteboard.Name, thenCopies newerText: String? = nil) {
        self.boardName = boardName
        self.newerText = newerText
    }

    var received: [String?] { lock.withLock { texts } }

    func paste() -> Bool {
        let board = NSPasteboard(name: boardName)
        let text = board.string(forType: .string)
        lock.withLock { texts.append(text) }
        if let newerText {
            board.clearContents()
            board.setString(newerText, forType: .string)
        }
        return true
    }
}
