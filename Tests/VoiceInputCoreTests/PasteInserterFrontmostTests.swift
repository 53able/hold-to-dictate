import XCTest
import AppKit
import DictationCore
@testable import VoiceInputCore

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

final class PasteInserterFrontmostTests: XCTestCase {
    private func makePasteboard() -> NSPasteboard {
        let pb = NSPasteboard(name: NSPasteboard.Name("PasteInserterFrontmostTests-\(UUID().uuidString)"))
        pb.clearContents()
        pb.setString("ORIGINAL", forType: .string)
        return pb
    }

    func testOwnAppFrontmostLeavesTextOnClipboardWithoutKeystroke() async {
        let pb = makePasteboard()
        let keys = Counter()
        let inserter = PasteInserter(
            pasteboard: pb, secureInputCheck: { false }, ownAppFrontmostCheck: { true },
            keystroke: { keys.increment(); return true }, pasteDelay: 0)
        let outcome = await inserter.insert("hello")
        XCTAssertEqual(outcome, .leftOnClipboard(reason: "own-app-frontmost"))
        XCTAssertEqual(pb.string(forType: .string), "hello")
        XCTAssertEqual(keys.count, 0)
    }

    func testNotFrontmostPastesAndRestores() async {
        let pb = makePasteboard()
        let keys = Counter()
        let inserter = PasteInserter(
            pasteboard: pb, secureInputCheck: { false }, ownAppFrontmostCheck: { false },
            keystroke: { keys.increment(); return true }, pasteDelay: 0)
        let outcome = await inserter.insert("hello")
        XCTAssertEqual(outcome, .pasted)
        XCTAssertEqual(keys.count, 1)
        XCTAssertEqual(pb.string(forType: .string), "ORIGINAL")
    }

    func testCancelledDuringCheckLeavesClipboardUntouched() async {
        let pb = makePasteboard()
        let keys = Counter()
        let task = Task {
            await PasteInserter(
                pasteboard: pb, secureInputCheck: { false },
                ownAppFrontmostCheck: { withUnsafeCurrentTask { $0?.cancel() }; return true },
                keystroke: { keys.increment(); return true }, pasteDelay: 0
            ).insert("hello")
        }
        let outcome = await task.value
        XCTAssertEqual(outcome, .leftOnClipboard(reason: "cancelled"))
        XCTAssertEqual(pb.string(forType: .string), "ORIGINAL")
        XCTAssertEqual(keys.count, 0)
    }
}
