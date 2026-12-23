import Foundation
import XCTest
@testable import VoiceInputCore

final class UpdateStatusTests: XCTestCase {
    private func withDefaults(_ run: (UserDefaults) -> Void) {
        let name = "UpdateStatusTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        run(defaults)
    }

    func testInstalledVersionUsesMarketingVersionAndFallsBackToBuild() {
        XCTAssertEqual(UpdateStatus.installedVersion(info: [
            "CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "1",
        ]), "0.1.0")
        XCTAssertEqual(UpdateStatus.installedVersion(info: [
            "CFBundleShortVersionString": "", "CFBundleVersion": "1",
        ]), "1")
        XCTAssertEqual(UpdateStatus.installedVersion(info: [:]), "不明")
    }

    func testFailedCheckShowsLastSuccessfulVersionAcrossLaunches() {
        withDefaults { defaults in
            var status = UpdateStatus(defaults: defaults, isAvailable: true)
            XCTAssertEqual(status.versionText, "確認中…")
            XCTAssertTrue(status.begin(.menu))
            XCTAssertNil(status.failed())
            XCTAssertEqual(status.versionText, "取得できません")

            XCTAssertTrue(status.begin(.menu))
            XCTAssertNil(status.succeeded(version: "1.2.4", installed: "1.2.3", canInstall: true, requiresNewerOS: false))
            XCTAssertEqual(status.versionText, "1.2.4")

            status = UpdateStatus(defaults: defaults, isAvailable: true)
            XCTAssertTrue(status.begin(.manual))
            XCTAssertEqual(status.failed(), "アップデートを確認できませんでした")
            XCTAssertEqual(status.versionText, "1.2.4（前回確認時）")

            XCTAssertTrue(status.begin(.menu))
            XCTAssertNil(status.succeeded(version: "1.2.5", installed: "1.2.3", canInstall: true, requiresNewerOS: false))
            XCTAssertEqual(status.versionText, "1.2.5")
        }
    }

    func testOverlappingTriggersUseOneCheckAndAnswerManualRequest() {
        withDefaults { defaults in
            var status = UpdateStatus(defaults: defaults, isAvailable: true)
            XCTAssertTrue(status.begin(.menu))
            XCTAssertFalse(status.begin(.menu))
            XCTAssertFalse(status.begin(.manual))
            XCTAssertFalse(status.begin(.manual))
            XCTAssertTrue(status.isChecking)
            XCTAssertEqual(
                status.succeeded(version: "1.2.4", installed: "1.2.3", canInstall: true, requiresNewerOS: false),
                "バージョン 1.2.4 を利用できます"
            )
            XCTAssertFalse(status.isChecking)
            XCTAssertTrue(status.begin(.automatic))
            XCTAssertNil(status.succeeded(version: "1.2.4", installed: "1.2.3", canInstall: true, requiresNewerOS: false))
            XCTAssertTrue(status.begin(.menu))
            XCTAssertNil(status.succeeded(version: "1.2.5", installed: "1.2.3", canInstall: true, requiresNewerOS: false))
        }
    }

    func testManualNoticeDistinguishesEqualOlderAndOSIncompatibleVersions() {
        withDefaults { defaults in
            var status = UpdateStatus(defaults: defaults, isAvailable: true)
            XCTAssertTrue(status.begin(.manual))
            XCTAssertEqual(
                status.succeeded(version: "1.2.4", installed: "1.2.4", canInstall: false, requiresNewerOS: false),
                "最新バージョンです"
            )
            XCTAssertTrue(status.begin(.manual))
            XCTAssertEqual(
                status.succeeded(version: "1.2.3", installed: "1.2.4", canInstall: false, requiresNewerOS: false),
                "公開されている最新バージョンは 1.2.3 です"
            )
            XCTAssertTrue(status.begin(.manual))
            XCTAssertEqual(
                status.succeeded(version: "1.2.5", installed: "1.2.4", canInstall: false, requiresNewerOS: true),
                "バージョン 1.2.5 には新しい macOS が必要です"
            )
        }
    }
}
