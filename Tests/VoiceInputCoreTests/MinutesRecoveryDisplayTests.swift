import AppKit
import XCTest
@testable import VoiceInputCore

final class MinutesRecoveryDisplayTests: XCTestCase {
    func testLiveStatusShowsCountsButOnlyOffersCopyAndRetry() {
        let display = MinutesRecoveryDisplay(confirmedCount: 3, hasDraft: true, hasAudio: true,
                                             audioCount: nil, canRecover: false, canRetry: true)

        XCTAssertEqual(display.summary, "確定 3件・下書き 1件・未認識音声あり")
        XCTAssertEqual(display.actions, [.copyConfirmed, .retryJudgment])
        XCTAssertTrue(display.isVisible)
    }

    func testStoppedRecoveryOffersIndependentCopySaveAndDiscardActions() {
        let display = MinutesRecoveryDisplay(confirmedCount: 2, hasDraft: true, hasAudio: true,
                                             audioCount: 4, canRecover: true, canRetry: false)

        XCTAssertEqual(display.summary, "確定 2件・下書き 1件・未認識音声 4区間")
        XCTAssertNil(display.action(for: .alertFirstButtonReturn))
        XCTAssertNil(display.action(for: .abort))
        XCTAssertEqual(display.action(for: .alertSecondButtonReturn), .copyConfirmed)
        XCTAssertEqual(display.action(for: .alertThirdButtonReturn), .copyDraft)
        XCTAssertEqual(display.action(for: .init(rawValue: 1003)), .saveAudio)
        XCTAssertEqual(display.action(for: .init(rawValue: 1004)), .discard)
    }

    func testCopyUsesTheDisplayedPrefixWhenConfirmationAdvances() {
        let display = MinutesRecoveryDisplay(confirmedCount: 1, hasDraft: true, hasAudio: false,
                                             audioCount: nil, canRecover: false, canRetry: false)

        XCTAssertTrue(display.canCopyConfirmed("確認しました。", current: "確認しました。\n次の議題です。"))
        XCTAssertFalse(display.canCopyConfirmed("確認しました。", current: "次の議題です。"))
        XCTAssertFalse(display.canCopyConfirmed("確認しました。", current: nil))
        XCTAssertFalse(display.canCopyConfirmed("", current: "確認しました。"))
    }

    func testAudioOnlyRecoveryHasNoClipboardAction() {
        let display = MinutesRecoveryDisplay(confirmedCount: 0, hasDraft: false, hasAudio: true,
                                             audioCount: 1, canRecover: true, canRetry: false)

        XCTAssertTrue(display.isVisible)
        XCTAssertEqual(display.actions, [.saveAudio, .discard])
        XCTAssertNil(display.action(for: .init(rawValue: 1003)))
    }

    func testEmptyStateHidesRecoveryAndOffersNoAction() {
        let display = MinutesRecoveryDisplay(confirmedCount: 0, hasDraft: false, hasAudio: false,
                                             audioCount: nil, canRecover: false, canRetry: false)

        XCTAssertFalse(display.isVisible)
        XCTAssertTrue(display.actions.isEmpty)
    }
}
