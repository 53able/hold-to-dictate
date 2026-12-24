import XCTest
@testable import VoiceInputCore

final class MinutesDestinationTests: XCTestCase {
    @MainActor
    func testWritesOnlyWhenOriginalSnapshotIsAvailableAndAdvancesCaret() {
        let initial = snapshot("前🙂後", caret: 3)
        var current: MinutesDestination.Snapshot? = initial
        var writes: [String] = []
        let destination = MinutesDestination(displayName: "Editor", initial: initial, read: { current }) { text, _ in
            writes.append(text)
            current = current?.inserting(text)
            return .accepted
        }

        current = nil
        XCTAssertEqual(destination.insert("一", isAuthorized: { true }), .deferred)
        current = snapshot("前🙂後", caret: 1)
        XCTAssertEqual(destination.insert("一", isAuthorized: { true }), .deferred)
        current = snapshot("前🙂末", caret: 3)
        XCTAssertEqual(destination.insert("一", isAuthorized: { true }), .deferred)
        XCTAssertTrue(writes.isEmpty)

        current = initial
        XCTAssertEqual(destination.insert("一", isAuthorized: { true }), .written)
        XCTAssertEqual(destination.insert("二", isAuthorized: { true }), .written)
        XCTAssertEqual(writes, ["一", "二"])
        XCTAssertEqual(current, snapshot("前🙂一二後", caret: 5))
    }

    @MainActor
    func testFailedReadbackStopsWritesUntilExplicitReconciliation() {
        let initial = snapshot("", caret: 0)
        var current: MinutesDestination.Snapshot? = initial
        var writes = 0
        let destination = MinutesDestination(displayName: "Editor", initial: initial, read: { current }) { _, _ in
            writes += 1
            current = nil
            return .inconclusive
        }

        XCTAssertEqual(destination.insert("記録", isAuthorized: { true }), .uncertain)
        XCTAssertEqual(destination.insert("記録", isAuthorized: { true }), .uncertain)
        XCTAssertEqual(writes, 1)
        XCTAssertFalse(destination.reconcile(alreadyWritten: false, isAuthorized: { true }))
        current = snapshot("記録", caret: 2)
        XCTAssertFalse(destination.reconcile(alreadyWritten: false, isAuthorized: { true }))
        XCTAssertTrue(destination.reconcile(alreadyWritten: true, isAuthorized: { true }))
        XCTAssertEqual(destination.insert("続き", isAuthorized: { true }), .uncertain)
        XCTAssertEqual(writes, 2)
    }

    @MainActor
    func testAuthorizationRevokedDuringReadPreventsWrite() {
        let initial = snapshot("議事録", caret: 3)
        var authorized = true
        var writes = 0
        let destination = MinutesDestination(displayName: "Editor", initial: initial, read: {
            authorized = false
            return initial
        }) { _, _ in
            writes += 1
            return .accepted
        }
        XCTAssertEqual(destination.insert("続き", isAuthorized: { authorized }), .deferred)
        XCTAssertEqual(writes, 0)
    }

    @MainActor
    func testAuthorizationRevokedAfterWriteSkipsReadbackAndRequiresReconciliation() {
        let initial = snapshot("議事録", caret: 3)
        var authorized = true
        var reads = 0
        let destination = MinutesDestination(displayName: "Editor", initial: initial, read: {
            reads += 1
            return initial
        }) { _, isAuthorized in
            XCTAssertTrue(isAuthorized())
            authorized = false
            return .accepted
        }
        XCTAssertEqual(destination.insert("続き", isAuthorized: { authorized }), .uncertain)
        XCTAssertEqual(reads, 2)
    }

    @MainActor
    func testCaretOrDocumentChangeDuringLastCheckSkipsWrite() {
        let initial = snapshot("最初の議事録", caret: 3)
        var writes = 0
        for changed in [snapshot("最初の議事録", caret: 2), snapshot("変更した議事録", caret: 3), nil] {
            let destination = MinutesDestination(
                displayName: "Editor", initial: initial, read: { initial }, readForWrite: { changed }
            ) { _, _ in
                writes += 1
                return .accepted
            }
            XCTAssertEqual(destination.insert("次の文", isAuthorized: { true }), .deferred)
        }
        XCTAssertEqual(writes, 0)
    }

    func testRejectsSelectionAndInvalidUTF16Caret() {
        let selection = MinutesDestination.Snapshot(text: "既存", selection: NSRange(location: 0, length: 2))
        XCTAssertNil(selection.inserting("記録"))
        XCTAssertNil(snapshot("🙂", caret: 1).inserting("記録"))
    }

    private func snapshot(_ text: String, caret: Int) -> MinutesDestination.Snapshot {
        .init(text: text, selection: NSRange(location: caret, length: 0))
    }
}
