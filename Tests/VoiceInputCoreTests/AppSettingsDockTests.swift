import XCTest
@testable import VoiceInputCore

final class AppSettingsDockTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "AppSettingsDockTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testDefaultsToVisibleWhenUnset() {
        XCTAssertTrue(AppSettings(defaults: defaults).dockVisible)
    }

    func testPersistsFalseAndTrue() {
        AppSettings(defaults: defaults).dockVisible = false
        XCTAssertFalse(AppSettings(defaults: defaults).dockVisible)
        AppSettings(defaults: defaults).dockVisible = true
        XCTAssertTrue(AppSettings(defaults: defaults).dockVisible)
    }

    func testStringFalseIsNotTreatedAsFalse() {
        // `defaults write ... dockVisible false` without -bool stores a String; `as? Bool` fails,
        // so the value falls back to the default (true).
        defaults.set("false", forKey: "dockVisible")
        XCTAssertTrue(AppSettings(defaults: defaults).dockVisible)
    }
}
