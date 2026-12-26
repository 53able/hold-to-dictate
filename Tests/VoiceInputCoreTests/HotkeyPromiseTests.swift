import CoreGraphics
import DictationCore
import XCTest
@testable import VoiceInputCore

/// イベントタップは設置せず、合成したキーイベントを直接渡す。
@MainActor
final class HotkeyPromiseTests: XCTestCase {
    private let controlOption: CGEventFlags = [.maskControl, .maskAlternate]

    // 根拠: docs/usage.md「議事録」1・9
    func testMinutesShortcutIsHiddenFromOtherAppsAndTogglesOncePerPress() async throws {
        for shortcut in MinutesShortcut.allCases {
            let monitor = HotkeyMonitor()
            monitor.minutesShortcut = shortcut
            var toggles = 0
            monitor.onMinutesToggle = { toggles += 1 }
            monitor.onEvent = { _ in XCTFail("The minutes shortcut must not start dictation") }
            let key = shortcut.rawValue

            for press in 1...2 {
                XCTAssertTrue(try swallows(monitor, key, flags: controlOption))
                XCTAssertTrue(try swallows(monitor, key, flags: controlOption, repeating: true))
                // 修飾キーを先に離しても、残りのキーは他のアプリに渡さない。
                XCTAssertTrue(try swallows(monitor, key, repeating: true))
                XCTAssertTrue(try swallows(monitor, key, type: .keyUp))
                await drainMainQueue()
                XCTAssertEqual(toggles, press)
            }
        }
    }

    // 根拠: README.md の Option+Space の説明と docs/usage.md「議事録」1・9
    func testOptionSpaceReachesOnlyDictation() async throws {
        let monitor = HotkeyMonitor()
        monitor.minutesShortcut = .space
        var events: [HotkeyEvent] = []
        monitor.onEvent = { events.append($0) }
        monitor.onMinutesToggle = { XCTFail("Option+Space must not toggle minutes") }
        let space = MinutesShortcut.space.rawValue

        XCTAssertTrue(try swallows(monitor, space, flags: .maskAlternate))
        XCTAssertTrue(try swallows(monitor, space, flags: .maskAlternate, repeating: true))
        XCTAssertTrue(try swallows(monitor, space, type: .keyUp))
        await drainMainQueue()

        XCTAssertEqual(events, [.pressed, .released])
    }

    // 根拠: docs/usage.md「議事録」1・9
    func testInactiveShortcutsPassThroughToOtherApps() async throws {
        let monitor = HotkeyMonitor()
        monitor.onEvent = { _ in XCTFail("An inactive shortcut must not start dictation") }
        let returnKey = MinutesShortcut.returnKey.rawValue
        let space = MinutesShortcut.space.rawValue

        // 議事録が使えない間。
        XCTAssertFalse(try swallows(monitor, returnKey, flags: controlOption))
        XCTAssertFalse(try swallows(monitor, returnKey, type: .keyUp))

        monitor.onMinutesToggle = { XCTFail("An inactive shortcut must not toggle minutes") }
        // 選んでいない側のキーと、余分な修飾キー付き。
        for (key, flags) in [(space, controlOption),
                             (returnKey, controlOption.union(.maskCommand)),
                             (returnKey, controlOption.union(.maskShift)),
                             (returnKey, .maskControl)] {
            XCTAssertFalse(try swallows(monitor, key, flags: flags))
            XCTAssertFalse(try swallows(monitor, key, type: .keyUp))
        }
        await drainMainQueue()
    }

    private func swallows(_ monitor: HotkeyMonitor, _ key: Int64, type: CGEventType = .keyDown,
                          flags: CGEventFlags = [], repeating: Bool = false) throws -> Bool {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key),
                                          keyDown: type != .keyUp))
        event.flags = flags
        event.setIntegerValueField(.keyboardEventAutorepeat, value: repeating ? 1 : 0)
        return monitor.handle(type: type, event: event)
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
