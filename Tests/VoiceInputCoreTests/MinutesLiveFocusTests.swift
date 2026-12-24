import AppKit
import XCTest
@testable import VoiceInputCore

final class MinutesLiveFocusTests: XCTestCase {
    @MainActor
    func testOverlayPreservesForegroundApplicationAndPasteboard() async throws {
        guard ProcessInfo.processInfo.environment["HTD_MINUTES_LIVE_FOCUS"] == "1" else {
            throw XCTSkip("Set HTD_MINUTES_LIVE_FOCUS=1 to briefly display the real minutes overlay")
        }
        let workspace = NSWorkspace.shared
        let testProcess = ProcessInfo.processInfo.processIdentifier
        guard let foreground = workspace.frontmostApplication?.processIdentifier,
              foreground != testProcess else {
            throw XCTSkip("A separate foreground application is required")
        }
        let application = NSApplication.shared
        guard NSScreen.main != nil, workspace.frontmostApplication?.processIdentifier == foreground else {
            throw XCTSkip("A display and stable foreground application are required")
        }

        let visibleWindows = Set(application.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        let pasteboard = NSPasteboard.general
        let initialChangeCount = pasteboard.changeCount
        let overlay = MinutesOverlay()
        defer { overlay.hide() }

        func checkForeground() {
            XCTAssertEqual(workspace.frontmostApplication?.processIdentifier, foreground)
            XCTAssertEqual(pasteboard.changeCount, initialChangeCount)
        }

        overlay.render(status: "議事録表示テスト", draft: nil, activityNote: nil,
                       warning: nil, showPreview: true)
        let panel = try XCTUnwrap(application.windows.first(where: {
            $0 is NSPanel && $0.isVisible && $0.styleMask.contains(.nonactivatingPanel)
                && !visibleWindows.contains(ObjectIdentifier($0))
        }))
        checkForeground()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.isKeyWindow)
        checkForeground()

        overlay.render(status: "議事録表示テスト", draft: "表示確認用の仮テキスト", activityNote: nil,
                       warning: nil, showPreview: true)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.isKeyWindow)
        checkForeground()

        overlay.hide()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(panel.isVisible)
        checkForeground()
    }
}
