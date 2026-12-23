import XCTest
@testable import VoiceInputCore

final class AppStatusTests: XCTestCase {
    func testSwitchAwayFromReadyModelRequiresLoadingAgain() {
        var status = AppStatus()
        XCTAssertTrue(status.modelLoadStarted())
        status.modelLoadSucceeded()
        status.hotkeyStarted()

        status.modelSwitched()

        XCTAssertFalse(status.modelReady)
        XCTAssertTrue(status.hotkeyRunning)
        XCTAssertTrue(status.modelLoadStarted())
        status.modelLoadSucceeded()
        XCTAssertTrue(status.modelReady)
    }

    func testSwitchWhileLoadingAllowsReplacementLoad() {
        var status = AppStatus()
        XCTAssertTrue(status.modelLoadStarted())
        XCTAssertFalse(status.modelLoadStarted())

        status.modelSwitched()

        XCTAssertTrue(status.modelLoadStarted())
        XCTAssertFalse(status.modelReady)
    }

    func testSwitchClearsPreviousModelsError() {
        var status = AppStatus()
        XCTAssertTrue(status.modelLoadStarted())
        status.modelLoadFailed("previous model failed")

        status.modelSwitched()

        XCTAssertNil(status.modelError)
        XCTAssertFalse(status.modelReady)
        XCTAssertTrue(status.modelLoadStarted())
    }
}
