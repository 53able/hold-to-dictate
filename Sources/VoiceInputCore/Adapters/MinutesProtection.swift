import AppKit

/// A provider must verify explicit screen locking and report the initial state
/// when observation starts. Display sleep and user switching are separate events.
@MainActor
public protocol MinutesLockProvider: AnyObject {
    func observe(_ report: @escaping @MainActor (MinutesProtection.LockState) -> Void)

    /// Read the current session lock state, bypassing cached observations.
    /// Return unavailable if a fresh, verified measurement cannot be made.
    func readCurrentLockState() -> MinutesProtection.LockState
}

public extension MinutesLockProvider {
    func readCurrentLockState() -> MinutesProtection.LockState { .unavailable }
}

@MainActor
public final class MinutesProtection {
    public enum LockState: Equatable, Sendable {
        case unavailable
        case locked
        case unlocked
    }

    public struct State: Equatable, Sendable {
        public fileprivate(set) var lock: LockState = .unavailable
        public fileprivate(set) var isSleeping = false

        fileprivate var permitsSleepOnly = false

        public var allowsRecording: Bool {
            !isSleeping && (lock == .unlocked || (permitsSleepOnly && lock == .unavailable))
        }
    }

    public private(set) var state = State()
    /// Transitions are delivered synchronously on the main actor. A receiver
    /// must close recording and delivery before suspending on lock or sleep.
    public var onChange: (@MainActor (State) -> Void)?

    private let notifications: NotificationCenter
    private let lockProvider: (any MinutesLockProvider)?
    private var observers: [any NSObjectProtocol] = []
    private var sleepGeneration: UInt = 0
    private var readingLockState = false
    private var closingForUnpairedWake = false

    public convenience init(lockProvider: (any MinutesLockProvider)? = nil, permitsSleepOnly: Bool = false) {
        self.init(notifications: NSWorkspace.shared.notificationCenter, lockProvider: lockProvider, permitsSleepOnly: permitsSleepOnly)
    }

    init(notifications: NotificationCenter, lockProvider: (any MinutesLockProvider)? = nil, permitsSleepOnly: Bool = false) {
        state.permitsSleepOnly = permitsSleepOnly
        self.notifications = notifications
        self.lockProvider = lockProvider

        observe(NSWorkspace.willSleepNotification, sleeping: true)
        observe(NSWorkspace.didWakeNotification, sleeping: false)
        self.lockProvider?.observe { [weak self] lock in
            self?.observedLock(lock)
        }
    }

    deinit {
        for observer in observers {
            notifications.removeObserver(observer)
        }
    }

    private func observe(_ name: Notification.Name, sleeping: Bool) {
        observers.append(notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sleepChanged(sleeping)
            }
        })
    }

    private func sleepChanged(_ sleeping: Bool) {
        if closingForUnpairedWake {
            // Keep protection closed during its synchronous callback. A newer
            // sleep notification takes precedence over the wake being processed.
            if sleeping { sleepGeneration &+= 1 }
            return
        }
        if sleeping, state.isSleeping { return }
        if sleeping || !state.isSleeping { sleepGeneration &+= 1 }

        if !sleeping, state.allowsRecording {
            // A wake without a preceding sleep notification still invalidates
            // any recording or action that was active before the wake.
            let generation = sleepGeneration
            closingForUnpairedWake = true
            transitionSleepState(to: true)
            closingForUnpairedWake = false
            guard generation == sleepGeneration else { return }
        }

        transitionSleepState(to: sleeping)
        if !sleeping { refreshLockAfterSleep() }
    }

    private func transitionSleepState(to sleeping: Bool) {
        var updated = state
        updated.isSleeping = sleeping
        if updated.lock == .unlocked { updated.lock = .unavailable }
        transition(to: updated)
    }

    private func observedLock(_ lock: LockState) {
        if lock == .unlocked {
            guard !state.isSleeping else { return }
            if sleepGeneration != 0 {
                refreshLockAfterSleep()
                return
            }
        }
        var updated = state
        updated.lock = lock
        transition(to: updated)
    }

    private func refreshLockAfterSleep() {
        guard !readingLockState else { return }
        readingLockState = true
        defer { readingLockState = false }
        let generation = sleepGeneration
        let previous = state
        let current = lockProvider?.readCurrentLockState() ?? .unavailable
        guard generation == sleepGeneration, state == previous, !state.isSleeping else { return }
        // A provider that cannot sample the session cannot clear a known lock.
        if state.lock == .locked, current == .unavailable { return }
        var updated = state
        updated.lock = current
        transition(to: updated)
    }

    private func transition(to updated: State) {
        guard state != updated else { return }
        state = updated
        onChange?(updated)
    }
}
