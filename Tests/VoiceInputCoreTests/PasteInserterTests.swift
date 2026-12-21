import AppKit
import XCTest
@testable import DictationCore
@testable import VoiceInputCore

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func increment() { lock.lock(); value += 1; lock.unlock() }
}

final class PasteInserterTests: XCTestCase {
    private let customType = NSPasteboard.PasteboardType("com.example.custom")

    private func makePasteboard() -> NSPasteboard {
        let pb = NSPasteboard(name: NSPasteboard.Name("voiceinput.test.\(UUID().uuidString)"))
        addTeardownBlock { pb.releaseGlobally() }
        return pb
    }

    private func seed(_ pb: NSPasteboard) {
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString("original", forType: .string)
        item.setData(Data([1, 2, 3]), forType: customType)
        pb.writeObjects([item])
    }

    private func assertOriginal(_ pb: NSPasteboard, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(pb.pasteboardItems?.count, 1, file: file, line: line)
        let item = pb.pasteboardItems?.first
        XCTAssertEqual(item?.string(forType: .string), "original", file: file, line: line)
        XCTAssertEqual(item?.data(forType: customType), Data([1, 2, 3]), file: file, line: line)
    }

    func testSnapshotRestoreRoundTripWithMultipleTypes() {
        let pb = makePasteboard()
        seed(pb)
        let snapshot = PasteboardSnapshot.capture(from: pb)

        pb.clearContents()
        pb.setString("other", forType: .string)
        snapshot.restore(to: pb)

        assertOriginal(pb)
    }

    func testSnapshotRestoreOfEmptyPasteboardClears() {
        let pb = makePasteboard()
        pb.clearContents()
        let snapshot = PasteboardSnapshot.capture(from: pb)

        pb.setString("dictated", forType: .string)
        snapshot.restore(to: pb)

        XCTAssertNil(pb.string(forType: .string))
    }

    func testSecureInputLeavesTextOnClipboardWithoutKeystroke() async {
        let pb = makePasteboard()
        seed(pb)
        let calls = CallCounter()
        let inserter = PasteInserter(
            pasteboard: pb,
            secureInputCheck: { true },
            keystroke: { calls.increment(); return true },
            pasteDelay: 0.01
        )

        let outcome = await inserter.insert("hello")

        XCTAssertEqual(outcome, .leftOnClipboard(reason: "secure-input"))
        XCTAssertEqual(calls.count, 0)
        XCTAssertEqual(pb.string(forType: .string), "hello")
    }

    func testNormalPathPostsKeystrokeOnceAndRestoresClipboard() async {
        let pb = makePasteboard()
        seed(pb)
        let calls = CallCounter()
        nonisolated(unsafe) var textDuringPaste: String?
        let inserter = PasteInserter(
            pasteboard: pb,
            secureInputCheck: { false },
            keystroke: {
                calls.increment()
                textDuringPaste = pb.string(forType: .string)
                return true
            },
            pasteDelay: 0.01
        )

        let outcome = await inserter.insert("hello")

        XCTAssertEqual(outcome, .pasted)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(textDuringPaste, "hello")
        assertOriginal(pb)
    }

    func testDoesNotClobberClipboardChangedDuringPaste() async {
        let pb = makePasteboard()
        seed(pb)
        let inserter = PasteInserter(
            pasteboard: pb,
            secureInputCheck: { false },
            keystroke: {
                pb.clearContents()
                pb.setString("user-copied", forType: .string)
                return true
            },
            pasteDelay: 0.01
        )

        let outcome = await inserter.insert("hello")

        XCTAssertEqual(outcome, .pasted)
        XCTAssertEqual(pb.string(forType: .string), "user-copied")
    }

    func testEventFailureLeavesTextOnClipboard() async {
        let pb = makePasteboard()
        seed(pb)
        let inserter = PasteInserter(
            pasteboard: pb,
            secureInputCheck: { false },
            keystroke: { false },
            pasteDelay: 0.01
        )

        let outcome = await inserter.insert("hello")

        XCTAssertEqual(outcome, .leftOnClipboard(reason: "event-failed"))
        XCTAssertEqual(pb.string(forType: .string), "hello")
    }

    func testEmptyTextDoesNothing() async {
        let pb = makePasteboard()
        seed(pb)
        let calls = CallCounter()
        let inserter = PasteInserter(
            pasteboard: pb,
            secureInputCheck: { false },
            keystroke: { calls.increment(); return true },
            pasteDelay: 0.01
        )

        let outcome = await inserter.insert("")

        XCTAssertEqual(outcome, .pasted)
        XCTAssertEqual(calls.count, 0)
        assertOriginal(pb)
    }

    func testVKeyCodeResolvesToValidVirtualKey() {
        XCTAssertLessThan(PasteInserter.vKeyCode(), 128)
    }

    func testRestoreHappensOnlyAfterPasteDelay() async {
        let pb = makePasteboard()
        seed(pb)
        let inserter = PasteInserter(
            pasteboard: pb,
            secureInputCheck: { false },
            keystroke: { true },
            pasteDelay: 0.3
        )

        let task = Task { await inserter.insert("hello") }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(pb.string(forType: .string), "hello")
        _ = await task.value
        assertOriginal(pb)
    }
    func testCancelledBeforeInsertDoesNotKeystrokeOrTouchClipboard() async {
        let pb = makePasteboard()
        seed(pb)
        let calls = CallCounter()
        let inserter = PasteInserter(
            pasteboard: pb,
            secureInputCheck: { false },
            keystroke: { calls.increment(); return true },
            pasteDelay: 0.01
        )

        let task = Task { () -> InsertOutcome in
            // Simulate the pipeline having timed out while the (slow) clipboard capture ran.
            withUnsafeCurrentTask { $0?.cancel() }
            return await inserter.insert("hello")
        }
        let outcome = await task.value

        XCTAssertEqual(outcome, .leftOnClipboard(reason: "cancelled"))
        XCTAssertEqual(calls.count, 0)
        assertOriginal(pb)
    }

    func testCancelAfterKeystrokeStillWaitsBeforeRestoring() async {
        let pb = makePasteboard()
        seed(pb)
        let reachedKeystroke = expectation(description: "keystroke posted")
        let inserter = PasteInserter(
            pasteboard: pb,
            secureInputCheck: { false },
            keystroke: { reachedKeystroke.fulfill(); return true },
            pasteDelay: 0.3
        )

        let task = Task { await inserter.insert("hello") }
        await fulfillment(of: [reachedKeystroke], timeout: 5)
        task.cancel()
        try? await Task.sleep(nanoseconds: 50_000_000)
        // Cmd+V was already posted: the clipboard must still hold the text for the target app.
        XCTAssertEqual(pb.string(forType: .string), "hello")
        let outcome = await task.value
        XCTAssertEqual(outcome, .pasted)
        assertOriginal(pb)
    }
}
