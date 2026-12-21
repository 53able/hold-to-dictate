import XCTest
@testable import VoiceInputCore

final class AppSettingsTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "voiceinput.test.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        addTeardownBlock { d.removePersistentDomain(forName: suite) }
        return d
    }

    func testDefaultIsFiller() {
        XCTAssertEqual(AppSettings(defaults: makeDefaults()).cleanupMode, .filler)
    }

    func testMigratesLegacyBooleanSetting() {
        let on = makeDefaults(); on.set(true, forKey: "cleanupEnabled")
        XCTAssertEqual(AppSettings(defaults: on).cleanupMode, .filler)
        let off = makeDefaults(); off.set(false, forKey: "cleanupEnabled")
        XCTAssertEqual(AppSettings(defaults: off).cleanupMode, .off)
    }

    func testSavedModeWinsOverLegacySetting() {
        let d = makeDefaults()
        d.set(false, forKey: "cleanupEnabled")
        AppSettings(defaults: d).cleanupMode = .prose
        XCTAssertEqual(AppSettings(defaults: d).cleanupMode, .prose)
        XCTAssertEqual(d.string(forKey: "cleanupMode"), "prose")
    }

    func testIncrementalEnabledDefaultsOnAndPersists() {
        let d = makeDefaults()
        let settings = AppSettings(defaults: d)
        XCTAssertTrue(settings.incrementalEnabled)
        settings.incrementalEnabled = false
        XCTAssertFalse(AppSettings(defaults: d).incrementalEnabled)
        XCTAssertEqual(d.object(forKey: "incrementalEnabled") as? Bool, false)
    }
}
