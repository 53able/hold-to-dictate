import XCTest
import DictationCore

final class MinutesSessionTests: XCTestCase {
    func testOnlyConfirmedTextIsAppendedInOrder() {
        var session = MinutesSession()
        session.setDraft("暫定文")
        XCTAssertTrue(session.pending.isEmpty)
        XCTAssertEqual(session.draft, "暫定文")

        session.confirm("同じ文", audioRange: 0..<10)
        XCTAssertEqual(session.confirm("同じ文", audioRange: 0..<10), .invalidOrAlreadyConfirmedRange)
        session.confirm("\n同じ文", audioRange: 12..<20)

        XCTAssertEqual(session.pending.map(\.sequence), [1, 2])
        XCTAssertEqual(session.pending.map(\.text), ["同じ文", "\n同じ文"])
    }

    func testDeliveryKeepsTheTranscriptAndNeverRewinds() {
        var session = MinutesSession()
        XCTAssertFalse(session.isFullyDelivered)
        session.confirm("一", audioRange: 0..<10)
        session.confirm("\n二", audioRange: 10..<20)
        session.markDelivered(through: 1, verified: true)
        XCTAssertEqual(session.undelivered.map(\.text), ["\n二"])
        XCTAssertFalse(session.isFullyDelivered)
        session.markDelivered(through: 2, verified: true)
        session.markDelivered(through: 1, verified: false)
        XCTAssertTrue(session.undelivered.isEmpty)
        XCTAssertTrue(session.isFullyDelivered)
        XCTAssertEqual(session.pending.map(\.text), ["一", "\n二"])

        session.confirm("三", audioRange: 20..<30)
        session.markDelivered(through: 3, verified: false)
        XCTAssertTrue(session.undelivered.isEmpty)
        XCTAssertFalse(session.isFullyDelivered)
    }

    func testCapacityAndClosingPreserveDraftAndPreviouslyConfirmedText() {
        var session = MinutesSession(pendingByteLimit: 3)
        session.confirm("あ", audioRange: 0..<10)
        XCTAssertEqual(session.confirm("い", audioRange: 10..<20), .capacityExceeded)
        session.setDraft("い")
        session.closeConfirmation()
        session.setDraft("late")
        XCTAssertEqual(session.confirm("late", audioRange: 20..<30), .closed)
        XCTAssertEqual(session.draft, "い")
        XCTAssertEqual(session.pending.map(\.text), ["あ"])
    }
}
