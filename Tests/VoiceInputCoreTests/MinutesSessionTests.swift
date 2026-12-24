import XCTest
import DictationCore

final class MinutesSessionTests: XCTestCase {
    func testOnlyConfirmedTextIsDeliveredInOrderToCapturedDestination() throws {
        var session = MinutesSession(destination: "original-field")
        session.setDraft("暫定文")
        XCTAssertNil(session.beginDelivery())
        XCTAssertEqual(session.draft, "暫定文")

        session.confirm("同じ文", audioRange: 0..<10)
        XCTAssertEqual(session.confirm("同じ文", audioRange: 0..<10), .invalidOrAlreadyConfirmedRange)
        session.confirm("\n同じ文", audioRange: 12..<20)

        let first = try XCTUnwrap(session.beginDelivery())
        XCTAssertEqual(first.destination, "original-field")
        XCTAssertEqual(first.entry.text, "同じ文")
        XCTAssertNil(session.beginDelivery())

        session.finishDelivery(first, outcome: .deferred)
        let retry = try XCTUnwrap(session.beginDelivery())
        XCTAssertEqual(retry.entry, first.entry)
        XCTAssertFalse(session.finishDelivery(first, outcome: .written))
        XCTAssertTrue(session.finishDelivery(retry, outcome: .written))

        let second = try XCTUnwrap(session.beginDelivery())
        XCTAssertEqual(second.entry.sequence, 2)
        XCTAssertEqual(second.entry.text, "\n同じ文")
        session.finishDelivery(second, outcome: .written)
        XCTAssertTrue(session.pending.isEmpty)
    }

    func testUnknownWriteBlocksQueueUntilUserConfirmsItWasWritten() throws {
        var session = MinutesSession(destination: 1)
        session.confirm("first", audioRange: 0..<10)
        session.confirm("second", audioRange: 10..<20)
        let first = try XCTUnwrap(session.beginDelivery())
        session.finishDelivery(first, outcome: .uncertain)

        XCTAssertTrue(session.requiresReconciliation)
        XCTAssertEqual(session.pending.map(\.text), ["first", "second"])
        XCTAssertNil(session.beginDelivery())
        XCTAssertTrue(session.reconcile(.alreadyWritten))
        XCTAssertEqual(session.beginDelivery()?.entry.text, "second")
    }

    func testSuspensionRequiresReconciliationAndWaitsForOutstandingWriteToReturn() throws {
        var session = MinutesSession(destination: 1)
        session.confirm("first", audioRange: 0..<10)
        let first = try XCTUnwrap(session.beginDelivery())
        session.suspendDelivery()

        XCTAssertFalse(session.reconcile(.retry))
        session.resumeDelivery()
        XCTAssertFalse(session.reconcile(.retry))
        XCTAssertNil(session.beginDelivery())
        XCTAssertFalse(session.finishDelivery(first, outcome: .written))

        XCTAssertTrue(session.requiresReconciliation)
        XCTAssertTrue(session.reconcile(.retry))
        XCTAssertEqual(session.beginDelivery()?.entry, first.entry)
    }

    func testCapacityAndClosingPreserveDraftAndPreviouslyConfirmedText() throws {
        var session = MinutesSession(destination: 1, pendingByteLimit: 3)
        session.confirm("あ", audioRange: 0..<10)
        XCTAssertEqual(session.confirm("い", audioRange: 10..<20), .capacityExceeded)
        session.setDraft("い")
        XCTAssertEqual(session.pending.map(\.text), ["あ"])

        let first = try XCTUnwrap(session.beginDelivery())
        session.finishDelivery(first, outcome: .written)
        session.confirm("い", audioRange: 10..<20)
        session.setDraft("う")
        session.closeConfirmation()
        session.setDraft("late")
        XCTAssertEqual(session.confirm("late", audioRange: 20..<30), .closed)
        XCTAssertEqual(session.draft, "う")
        XCTAssertEqual(session.beginDelivery()?.entry.sequence, 2)
    }
}
