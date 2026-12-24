import CoreGraphics
import DictationCore
import XCTest
@testable import VoiceInputCore

@MainActor
final class MinutesHotkeyTests: XCTestCase {
    private let modifiers: CGEventFlags = [.maskControl, .maskAlternate]

    func testBothConfiguredShortcutsSwallowKeySequenceAndToggleOncePerPress() async throws {
        for shortcut in MinutesShortcut.allCases {
            let monitor = HotkeyMonitor()
            monitor.minutesShortcut = shortcut
            var minutesToggles = 0
            var dictationEvents: [HotkeyEvent] = []
            monitor.onMinutesToggle = { minutesToggles += 1 }
            monitor.onEvent = { dictationEvents.append($0) }
            let key = shortcut.rawValue
            let otherKey = shortcut == .returnKey ? MinutesShortcut.space.rawValue : MinutesShortcut.returnKey.rawValue

            XCTAssertFalse(try handle(monitor, key: otherKey, flags: modifiers))
            XCTAssertFalse(try handle(monitor, key: otherKey, type: .keyUp))
            XCTAssertFalse(try handle(monitor, key: key, flags: modifiers, repeatKey: true))
            XCTAssertTrue(try handle(monitor, key: key, flags: modifiers))
            XCTAssertTrue(try handle(monitor, key: key, flags: modifiers, repeatKey: true))
            XCTAssertTrue(try handle(monitor, key: key, repeatKey: true))
            XCTAssertTrue(try handle(monitor, key: key, type: .keyUp))
            XCTAssertFalse(try handle(monitor, key: key, type: .keyUp))

            await drainMainQueue()
            XCTAssertEqual(minutesToggles, 1)
            XCTAssertTrue(dictationEvents.isEmpty)

            XCTAssertTrue(try handle(monitor, key: key, flags: modifiers))
            XCTAssertTrue(try handle(monitor, key: key, type: .keyUp, flags: modifiers))
            await drainMainQueue()
            XCTAssertEqual(minutesToggles, 2)
        }
    }

    func testOptionSpaceGoesOnlyToDictationWhenMinutesAlsoUsesSpace() async throws {
        let monitor = HotkeyMonitor()
        monitor.minutesShortcut = .space
        var dictationEvents: [HotkeyEvent] = []
        monitor.onEvent = { dictationEvents.append($0) }
        monitor.onMinutesToggle = { XCTFail("Option + Space must only control dictation") }
        let key = MinutesShortcut.space.rawValue

        XCTAssertTrue(try handle(monitor, key: key, flags: .maskAlternate))
        XCTAssertTrue(try handle(monitor, key: key, flags: .maskAlternate, repeatKey: true))
        XCTAssertFalse(try handle(monitor, key: key, type: .flagsChanged))
        XCTAssertTrue(try handle(monitor, key: key, type: .keyUp))
        await drainMainQueue()

        XCTAssertEqual(dictationEvents, [.pressed, .released])
    }

    func testDisabledMinutesShortcutAndConflictingModifiersPassThrough() async throws {
        let monitor = HotkeyMonitor()
        monitor.minutesShortcut = .space
        monitor.onEvent = { _ in XCTFail("Conflict must pass through") }
        let key = MinutesShortcut.space.rawValue

        XCTAssertFalse(try handle(monitor, key: key, flags: modifiers))
        XCTAssertFalse(try handle(monitor, key: key, flags: modifiers, repeatKey: true))
        XCTAssertFalse(try handle(monitor, key: key, type: .keyUp))

        monitor.onMinutesToggle = { XCTFail("Conflict must pass through") }
        for conflict in [modifiers.union(.maskCommand), modifiers.union(.maskShift), .maskControl] {
            XCTAssertFalse(try handle(monitor, key: key, flags: conflict))
            XCTAssertFalse(try handle(monitor, key: key, type: .keyUp))
        }
        await drainMainQueue()
    }

    func testDisablingCallbackAfterDispatchStillSwallowsOwnedRepeatAndRelease() async throws {
        let monitor = HotkeyMonitor()
        let key = monitor.minutesShortcut.rawValue
        var calls = 0
        monitor.onMinutesToggle = { calls += 1 }
        XCTAssertTrue(try handle(monitor, key: key, flags: modifiers))
        await drainMainQueue()
        monitor.onMinutesToggle = nil
        XCTAssertTrue(try handle(monitor, key: key, flags: modifiers, repeatKey: true))
        XCTAssertTrue(try handle(monitor, key: key, type: .keyUp))
        XCTAssertFalse(try handle(monitor, key: key, flags: modifiers))
        await drainMainQueue()
        XCTAssertEqual(calls, 1)
    }

    func testReconfiguringShortcutDuringHoldStillSwallowsBothReleaseEvents() async throws {
        let monitor = HotkeyMonitor()
        var calls = 0
        monitor.onMinutesToggle = { calls += 1 }
        XCTAssertTrue(try handle(monitor, key: MinutesShortcut.returnKey.rawValue, flags: modifiers))
        monitor.minutesShortcut = .space
        XCTAssertTrue(try handle(monitor, key: MinutesShortcut.space.rawValue, flags: modifiers))
        XCTAssertTrue(try handle(monitor, key: MinutesShortcut.returnKey.rawValue, repeatKey: true))
        XCTAssertTrue(try handle(monitor, key: MinutesShortcut.returnKey.rawValue, type: .keyUp))
        XCTAssertTrue(try handle(monitor, key: MinutesShortcut.space.rawValue, type: .keyUp))
        await drainMainQueue()
        XCTAssertEqual(calls, 2)
    }

    func testQueuedToggleCannotCrossDisableAndReenable() async throws {
        let monitor = HotkeyMonitor()
        let key = monitor.minutesShortcut.rawValue
        var calls = 0
        monitor.onMinutesToggle = { XCTFail("Disabled callback ran after wake") }
        XCTAssertTrue(try handle(monitor, key: key, flags: modifiers))
        monitor.onMinutesToggle = nil
        monitor.onMinutesToggle = { calls += 1 }
        XCTAssertTrue(try handle(monitor, key: key, repeatKey: true))
        XCTAssertTrue(try handle(monitor, key: key, type: .keyUp))
        await drainMainQueue()
        XCTAssertEqual(calls, 0)

        XCTAssertTrue(try handle(monitor, key: key, flags: modifiers))
        XCTAssertTrue(try handle(monitor, key: key, type: .keyUp))
        await drainMainQueue()
        XCTAssertEqual(calls, 1)
    }

    func testRefreshingEnabledCallbackDeliversQueuedToggleToCurrentHandler() async throws {
        let monitor = HotkeyMonitor()
        let key = monitor.minutesShortcut.rawValue
        var calls = 0
        monitor.onMinutesToggle = { XCTFail("Replaced callback ran after refresh") }
        XCTAssertTrue(try handle(monitor, key: key, flags: modifiers))
        monitor.onMinutesToggle = { calls += 1 }
        await drainMainQueue()
        XCTAssertEqual(calls, 1)
    }

    func testSettingsDefaultAndPersistShortcutSelection() throws {
        let suite = "MinutesHotkeyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.minutesShortcut, .returnKey)
        XCTAssertFalse(settings.minutesOverlay)

        settings.minutesShortcut = .space
        settings.minutesOverlay = true
        let reopened = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(reopened.minutesShortcut, .space)
        XCTAssertTrue(reopened.minutesOverlay)

        reopened.minutesShortcut = .returnKey
        XCTAssertEqual(settings.minutesShortcut, .returnKey)
    }

    private func handle(_ monitor: HotkeyMonitor, key: Int64, type: CGEventType = .keyDown,
                        flags: CGEventFlags = [], repeatKey: Bool = false) throws -> Bool {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key),
                                          keyDown: type != .keyUp))
        event.flags = flags
        event.setIntegerValueField(.keyboardEventAutorepeat, value: repeatKey ? 1 : 0)
        return monitor.handle(type: type, event: event)
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
