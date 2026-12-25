import AppKit
import DictationCore
import XCTest
@testable import VoiceInputCore

final class MinutesPresentationTests: XCTestCase {
    func testDefaultAndDraggedFramesStayInTheUsableDisplayArea() {
        let visible = NSRect(x: -1280, y: 24, width: 1280, height: 760)
        let initial = MinutesOverlay.positionedFrame(size: NSSize(width: 390, height: 152),
                                                      previousFrame: nil, within: visible)
        XCTAssertEqual(initial.midX, visible.midX)
        XCTAssertEqual(initial.minY, visible.minY + 36)
        XCTAssertTrue(visible.contains(initial))

        let dragged = NSRect(x: -210, y: 695, width: 300, height: 42)
        let expanded = MinutesOverlay.positionedFrame(size: NSSize(width: 390, height: 152),
                                                       previousFrame: dragged, within: visible)
        XCTAssertEqual(expanded.maxX, visible.maxX)
        XCTAssertEqual(expanded.maxY, visible.maxY)
        XCTAssertTrue(visible.contains(expanded))
    }

    @MainActor
    func testPreviewAndWarningResizeWithoutChangingAnchorOrTakingFocus() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { throw XCTSkip("AppKit panel layout requires a display") }
        var captured: NSPanel?
        let overlay = MinutesOverlay(showPanel: { captured = $0 })
        defer { overlay.hide() }

        overlay.render(status: "録音中", draft: nil, activityNote: nil, warning: nil, showPreview: true)
        let panel = try XCTUnwrap(captured)
        let compact = panel.frame
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.becomesKeyOnlyIfNeeded)
        XCTAssertTrue(panel.isMovableByWindowBackground)
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(compact.midX, screen.visibleFrame.midX, accuracy: 1)
        XCTAssertEqual(compact.minY, screen.visibleFrame.minY + 36, accuracy: 1)

        overlay.render(status: "認識中", draft: "準備中", activityNote: nil, warning: nil, showPreview: true)
        XCTAssertGreaterThan(panel.frame.width, compact.width)
        XCTAssertGreaterThan(panel.frame.height, compact.height)
        XCTAssertEqual(panel.frame.midX, compact.midX, accuracy: 1)
        XCTAssertEqual(panel.frame.minY, compact.minY, accuracy: 1)

        let now = ContinuousClock.now
        var policy = MinutesStopPolicy(startedAt: now.advanced(by: .seconds(-300)))
        guard case let .warning(warning) = policy.advance(to: now) else {
            return XCTFail("Expected an inactivity warning")
        }
        overlay.render(status: "録音中", draft: "準備中", activityNote: nil, warning: warning, showPreview: false)
        XCTAssertGreaterThan(panel.frame.height, compact.height)
        XCTAssertEqual(panel.frame.midX, compact.midX, accuracy: 1)
        XCTAssertEqual(panel.frame.minY, compact.minY, accuracy: 1)

        overlay.render(status: "録音中", draft: nil, activityNote: nil, warning: nil, showPreview: true)
        XCTAssertEqual(panel.frame, compact)
        XCTAssertFalse(panel.isKeyWindow)
    }

    @MainActor
    func testLongDraftShowsItsEndWithinThreeLines() throws {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let short = "来週のリリースは金曜日を予定しています"
        XCTAssertEqual(MinutesOverlay.draftTail(short, lines: 3, width: 347, font: font), short)

        let drafts = [(1...40).map { "\($0)番目の発話です" }.joined(),
                      (1...80).map { "sentence number \($0)" }.joined(separator: " ")]
        for long in drafts {
            let tail = MinutesOverlay.draftTail(long, lines: 3, width: 347, font: font)
            XCTAssertTrue(tail.hasPrefix("…"))
            XCTAssertTrue(long.hasSuffix(tail.dropFirst()), "The latest speech must stay visible")
            // It fills the lines: the result fits as it is, and is longer than two lines.
            XCTAssertEqual(MinutesOverlay.draftTail(tail, lines: 3, width: 347, font: font), tail)
            XCTAssertNotEqual(MinutesOverlay.draftTail(tail, lines: 2, width: 347, font: font), tail)
            // A label of the overlay's width wraps it into three lines, so it cuts nothing more.
            let label = NSTextField(wrappingLabelWithString: tail)
            label.preferredMaxLayoutWidth = 355
            let line = NSTextField(wrappingLabelWithString: "あ").fittingSize.height
            XCTAssertEqual(label.fittingSize.height, line * 3, accuracy: 1)
        }

        _ = NSApplication.shared
        var captured: NSPanel?
        let overlay = MinutesOverlay(showPanel: { captured = $0 })
        defer { overlay.hide() }
        overlay.render(status: "録音中", draft: drafts[0], activityNote: nil, warning: nil, showPreview: true)
        func labels(in view: NSView) -> [NSTextField] {
            ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(labels)
        }
        let content = try XCTUnwrap(captured?.contentView)
        let shown = try XCTUnwrap(labels(in: content).first { $0.stringValue.hasPrefix("…") })
        XCTAssertTrue(shown.stringValue.hasSuffix("40番目の発話です"))
        // The label of the overlay itself is three lines high, so the end is on screen.
        let line = NSTextField(wrappingLabelWithString: "あ").fittingSize.height
        XCTAssertEqual(shown.frame.height, line * 3, accuracy: 1)
        overlay.render(status: "録音中", draft: short, activityNote: nil, warning: nil, showPreview: true)
        let single = try XCTUnwrap(labels(in: content).first { $0.stringValue == short })
        XCTAssertEqual(single.frame.height, line, accuracy: 1)
    }

    @MainActor
    func testRecoveredTranscriptIsLargeScrollsAndCannotBeSelected() throws {
        let scroll = MinutesController.transcriptScrollView(String(repeating: "議事録の本文です。\n", count: 200))
        XCTAssertEqual(scroll.frame.size, NSSize(width: 560, height: 360))
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        XCTAssertFalse(text.isSelectable)
        XCTAssertFalse(text.isEditable)
        text.sizeToFit()
        XCTAssertGreaterThan(text.frame.height, scroll.contentSize.height, "A long transcript must scroll")
        XCTAssertLessThanOrEqual(text.frame.width, scroll.contentSize.width)
    }

    @MainActor
    func testWarningOnlyViewUsesDeadlineAndRejectsActionsFromReplacedButtons() throws {
        _ = NSApplication.shared
        var captured: NSPanel?
        let overlay = MinutesOverlay(showPanel: { captured = $0 })
        defer { overlay.hide() }
        let start = ContinuousClock.now
        var policy = MinutesStopPolicy(startedAt: start)
        let warnedAt = start.advanced(by: .seconds(300))
        guard case let .warning(first) = policy.advance(to: warnedAt) else {
            return XCTFail("Expected inactivity warning")
        }
        overlay.render(status: "録音中", draft: "表示しない本文", activityNote: nil,
                       warning: first, showPreview: false, now: warnedAt)
        let panel = try XCTUnwrap(captured)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        let content = try XCTUnwrap(panel.contentView)
        func descendants(of view: NSView) -> [NSView] {
            view.subviews + view.subviews.flatMap { descendants(of: $0) }
        }
        func button(_ title: String) throws -> NSButton {
            try XCTUnwrap(descendants(of: content).compactMap { $0 as? NSButton }.first { $0.title == title })
        }
        let labels = descendants(of: content).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(labels.contains("5分間、発話がありません。 あと30秒で停止します。"))
        XCTAssertFalse(labels.contains("表示しない本文"))
        let original = try button("続ける")
        overlay.render(status: "録音中", draft: nil, activityNote: nil,
                       warning: first, showPreview: false, now: warnedAt.advanced(by: .seconds(1)))
        XCTAssertTrue(try button("続ける") === original)

        _ = policy.respond(.continueRecording, to: first, at: warnedAt)
        let secondTime = warnedAt.advanced(by: .seconds(300))
        guard case let .warning(second) = policy.advance(to: secondTime) else {
            return XCTFail("Expected new inactivity warning")
        }
        overlay.render(status: "録音中", draft: nil, activityNote: nil,
                       warning: second, showPreview: false, now: secondTime)
        var responses: [(MinutesStopPolicy.Response, MinutesStopPolicy.Warning)] = []
        overlay.onResponse = { responses.append(($0, $1)) }
        original.sendAction(original.action, to: original.target)
        XCTAssertTrue(responses.isEmpty)
        try button("続ける").performClick(nil)
        try button("今すぐ停止").performClick(nil)
        XCTAssertEqual(responses.map { $0.0 }, [.continueRecording, .stopNow])
        XCTAssertEqual(responses.map { $0.1 }, [second, second])

        let last = try button("続ける")
        overlay.hide()
        last.sendAction(last.action, to: last.target)
        XCTAssertEqual(responses.count, 2)
    }

    @MainActor
    func testRecordingIndicatorSurvivesStatusAndNoticeUpdates() throws {
        _ = NSApplication.shared
        let statusBar = NSStatusBar.system
        let item = statusBar.statusItem(withLength: NSStatusItem.variableLength)
        defer { statusBar.removeStatusItem(item) }
        var toggleCount = 0
        let menu = MenuBarController(actions: .init(
            permissionClicked: { _ in }, cleanupModeSelected: { _ in }, speechModelSelected: { _ in },
            toggleIncremental: {}, toggleDock: {}, correctLastInput: {}, revealDictionary: {}, revealMetrics: {},
            installUpdate: {}, quit: {}, menuWillOpen: {}, toggleMinutes: { toggleCount += 1 }, toggleMinutesOverlay: {}, setMinutesSilence: { _ in },
            setMinutesShortcut: { _ in }, recoverMinutes: {}
        ), installedVersion: "test", statusItem: item)
        let button = try XCTUnwrap(item.button)
        let settings = AppSettings()
        menu.renderMinutes(recording: true, elapsed: nil, delivery: "→ エディタ", reason: nil, recovery: nil, settings: settings)
        menu.renderStatus(.init(icon: .idle, text: "待機中"), cleanupMode: .off, speechModel: .standard,
                          incrementalEnabled: false, dockVisible: false)
        XCTAssertTrue(button.title.contains("00:00"))
        XCTAssertEqual(button.image?.isTemplate, false)
        menu.showNotice("通知")
        menu.renderMinutes(recording: true, elapsed: "05:00", delivery: "→ エディタ", reason: nil, recovery: nil, settings: settings)
        XCTAssertTrue(button.title.contains("録音中 05:00"))
        XCTAssertTrue(button.title.contains("⚠︎"))
        XCTAssertEqual(button.imagePosition, .imageLeft)
        let stopItem = try XCTUnwrap(item.menu?.items.first { $0.title.hasPrefix("議事録を停止") })
        XCTAssertEqual(stopItem.state, .on)
        XCTAssertTrue(stopItem.isEnabled)
        XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(stopItem.action), to: stopItem.target, from: stopItem))
        XCTAssertEqual(toggleCount, 1)
        menu.renderMinutes(recording: false, elapsed: nil, delivery: "入力待ち 1件", reason: nil, recovery: nil, settings: settings)
        XCTAssertFalse(button.title.contains("録音中"))
        XCTAssertTrue(button.title.contains("入力待ち 1件"))
        XCTAssertEqual(button.image?.isTemplate, true)
    }
}
