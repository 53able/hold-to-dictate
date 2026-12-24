import AppKit
import XCTest
@testable import VoiceInputCore

final class MinutesProtectionTests: XCTestCase {
    @MainActor
    func testSleepOnlyModeAllowsStartWithoutLockProviderButDisallowsCaptureDuringSleep() {
        let center = NotificationCenter()
        let protection = MinutesProtection(notifications: center, permitsSleepOnly: true)
        var allowed: [Bool] = []
        protection.onChange = { allowed.append($0.allowsRecording) }
        XCTAssertEqual(protection.state.lock, .unavailable)
        XCTAssertTrue(protection.state.allowsRecording)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(protection.state.allowsRecording)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(protection.state.allowsRecording)
        XCTAssertEqual(allowed, [false, true])
    }

    @MainActor
    func testWakeWithoutSleepClosesAndReopensSleepOnlyProtection() {
        let center = NotificationCenter()
        let protection = MinutesProtection(notifications: center, permitsSleepOnly: true)
        var allowed: [Bool] = []
        protection.onChange = { state in
            allowed.append(state.allowsRecording)
            guard !state.allowsRecording else { return }
            center.post(name: NSWorkspace.didWakeNotification, object: nil)
            XCTAssertFalse(protection.state.allowsRecording)
        }
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(protection.state.allowsRecording)
        XCTAssertEqual(allowed, [false, true])
    }

    @MainActor
    func testNewSleepDuringUnpairedWakePreventsReopening() {
        let center = NotificationCenter()
        let protection = MinutesProtection(notifications: center, permitsSleepOnly: true)
        protection.onChange = { state in
            guard !state.allowsRecording else { return }
            center.post(name: NSWorkspace.willSleepNotification, object: nil)
        }
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertFalse(protection.state.allowsRecording)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(protection.state.allowsRecording)
    }

    @MainActor
    func testWithoutValidatedProviderRemainsUnavailableAfterWake() {
        let center = NotificationCenter()
        let protection = MinutesProtection(notifications: center)
        XCTAssertFalse(protection.state.allowsRecording)

        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertTrue(protection.state.isSleeping)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertFalse(protection.state.isSleeping)
        XCTAssertEqual(protection.state.lock, .unavailable)
        XCTAssertFalse(protection.state.allowsRecording)
    }

    @MainActor
    func testSleepAndLockRemainIndependent() {
        let center = NotificationCenter()
        let provider = LockProvider(initial: .unlocked)
        let protection = MinutesProtection(notifications: center, lockProvider: provider)
        var allowed: [Bool] = []
        protection.onChange = { allowed.append($0.allowsRecording) }
        XCTAssertTrue(protection.state.allowsRecording)

        provider.send(.locked)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(protection.state.lock, .locked)
        XCTAssertFalse(protection.state.allowsRecording)

        provider.send(.unlocked)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        provider.send(.locked)
        provider.send(.unlocked, current: .unavailable)
        XCTAssertFalse(protection.state.allowsRecording)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertFalse(protection.state.allowsRecording)
        provider.send(.unlocked)
        XCTAssertTrue(protection.state.allowsRecording)
        provider.send(.unavailable)
        provider.send(.unavailable)
        XCTAssertEqual(allowed, [false, false, false, true, false, false, false, true, false])
    }

    @MainActor
    func testWakeAndQueuedUnlockStayProtectedUntilAConfirmedSample() {
        let center = NotificationCenter()
        let provider = LockProvider(initial: .unlocked)
        let protection = MinutesProtection(notifications: center, lockProvider: provider)
        XCTAssertTrue(protection.state.allowsRecording)

        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        provider.send(.unlocked, current: .unavailable)
        XCTAssertFalse(protection.state.allowsRecording)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertFalse(protection.state.allowsRecording)

        provider.send(.unlocked, current: .locked)
        XCTAssertEqual(protection.state.lock, .locked)
        XCTAssertFalse(protection.state.allowsRecording)
        provider.send(.unlocked, current: .unavailable)
        XCTAssertFalse(protection.state.allowsRecording)
        provider.send(.unlocked)
        XCTAssertTrue(protection.state.allowsRecording)
    }

    @MainActor
    func testWakeWithoutSleepNotificationStillInvalidatesUnlock() {
        let center = NotificationCenter()
        let provider = LockProvider(initial: .unlocked)
        let protection = MinutesProtection(notifications: center, lockProvider: provider)
        provider.current = .unavailable

        center.post(name: NSWorkspace.didWakeNotification, object: nil)

        XCTAssertEqual(protection.state.lock, .unavailable)
        XCTAssertFalse(protection.state.allowsRecording)
    }

    @MainActor
    private final class LockProvider: MinutesLockProvider {
        var current: MinutesProtection.LockState
        var report: (@MainActor (MinutesProtection.LockState) -> Void)?

        init(initial: MinutesProtection.LockState) {
            current = initial
        }

        func observe(_ report: @escaping @MainActor (MinutesProtection.LockState) -> Void) {
            self.report = report
            report(current)
        }

        func readCurrentLockState() -> MinutesProtection.LockState { current }

        func send(_ state: MinutesProtection.LockState, current: MinutesProtection.LockState? = nil) {
            self.current = current ?? state
            report?(state)
        }
    }
}
