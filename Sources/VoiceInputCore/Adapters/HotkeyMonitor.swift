import CoreGraphics
import Foundation
import DictationCore

/// Dedicated toggle choices use the same exact modifiers. Virtual key codes
/// are physical keys, independent of the current keyboard layout.
public enum MinutesShortcut: Int64, CaseIterable {
    case returnKey = 36
    case space = 49

    var title: String { self == .returnKey ? "⌃⌥↩" : "⌃⌥Space" }
}

/// Pure push-to-talk logic for Option+Space, independent of any event tap.
struct HotkeyStateMachine {
    static let spaceKeyCode: Int64 = 49

    enum Input {
        /// `optionHeld` is true only when Option is down without other modifiers.
        case keyDown(keyCode: Int64, optionHeld: Bool, isRepeat: Bool)
        case keyUp(keyCode: Int64)
        case flagsChanged(optionHeld: Bool)
    }

    struct Output: Equatable {
        var event: HotkeyEvent?
        /// True when the originating key event must not reach other apps.
        var swallow: Bool
    }

    /// Hotkey is currently held (between `.pressed` and `.released`).
    private(set) var isActive = false
    /// A Space keyDown was swallowed and its keyUp (and repeats) must be swallowed too.
    private var spaceSwallowed = false

    mutating func handle(_ input: Input) -> Output {
        switch input {
        case let .keyDown(keyCode, optionHeld, isRepeat):
            guard keyCode == Self.spaceKeyCode else { return Output(event: nil, swallow: false) }
            // Auto-repeats of a swallowed Space (including after a reset that lost the keyUp).
            if spaceSwallowed && isRepeat { return Output(event: nil, swallow: true) }
            // A fresh (non-repeat) keyDown means any earlier keyUp was missed; start over.
            spaceSwallowed = false
            guard optionHeld, !isRepeat else { return Output(event: nil, swallow: false) }
            isActive = true
            spaceSwallowed = true
            return Output(event: .pressed, swallow: true)

        case let .keyUp(keyCode):
            guard keyCode == Self.spaceKeyCode, spaceSwallowed else {
                return Output(event: nil, swallow: false)
            }
            spaceSwallowed = false
            let wasActive = isActive
            isActive = false
            return Output(event: wasActive ? .released : nil, swallow: true)

        case let .flagsChanged(optionHeld):
            guard isActive, !optionHeld else { return Output(event: nil, swallow: false) }
            isActive = false
            return Output(event: .released, swallow: false)
        }
    }

    /// Drops all state (tap disabled or stopped). Returns `.released` if the key was held.
    /// - Parameter keepSwallowingSpace: when the tap was only temporarily disabled the user may
    ///   still be holding Space; keep swallowing its auto-repeats until the next Space keyUp so
    ///   no stray space leaks into the focused app.
    mutating func reset(keepSwallowingSpace: Bool = false) -> HotkeyEvent? {
        let wasActive = isActive
        isActive = false
        if !keepSwallowingSpace { spaceSwallowed = false }
        return wasActive ? .released : nil
    }
}

public enum HotkeyError: Error, CustomStringConvertible {
    case eventTapCreationFailed

    public var description: String {
        switch self {
        case .eventTapCreationFailed:
            return "Failed to create the keyboard event tap. Grant Accessibility and Input Monitoring "
                + "permissions in System Settings > Privacy & Security, then try again."
        }
    }
}

/// Push-to-talk hotkey (Option+Space) backed by a session CGEventTap on the main run loop.
/// Space keyDown/keyUp for the hotkey are swallowed so no stray space is typed.
/// `start()` retains the monitor until `stop()` is called.
///
/// The tap callback only classifies the event and returns immediately; `onEvent` is delivered
/// asynchronously on the main queue (FIFO, so `.pressed` always precedes `.released`). Handlers
/// may therefore do slow work (e.g. start the audio engine) without stalling system key events.
@MainActor
public final class HotkeyMonitor {
    public var onEvent: ((HotkeyEvent) -> Void)?
    public var onMinutesToggle: (() -> Void)? {
        didSet {
            // A disabled interval invalidates presses queued before it.
            if oldValue != nil, onMinutesToggle == nil { minutesToggleGeneration &+= 1 }
        }
    }
    public var minutesShortcut: MinutesShortcut = .returnKey

    private var machine = HotkeyStateMachine()
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var retainedSelf: Unmanaged<HotkeyMonitor>?
    private var swallowedMinutesKeys: Set<Int64> = []
    private var minutesToggleGeneration: UInt64 = 0

    public init() {}

    public func start() throws {
        guard tap == nil else { return }

        let mask: CGEventMask =
            (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
            | (CGEventMask(1) << CGEventType.flagsChanged.rawValue)

        let retained = Unmanaged.passRetained(self)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: hotkeyTapCallback,
            userInfo: retained.toOpaque()
        ) else {
            retained.release()
            throw HotkeyError.eventTapCreationFailed
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)

        tap = port
        runLoopSource = source
        retainedSelf = retained
    }

    public func stop() {
        guard let port = tap else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        CFMachPortInvalidate(port)
        tap = nil
        runLoopSource = nil
        let pending = machine.reset()
        swallowedMinutesKeys.removeAll()
        retainedSelf?.release()
        retainedSelf = nil
        if let pending { deliver(pending) }
    }

    /// Queues `onEvent` on the main queue so the tap callback never runs handler code.
    private func deliver(_ event: HotkeyEvent) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onEvent?(event) }
        }
    }

    /// Returns true if the event must be swallowed.
    func handle(type: CGEventType, event: CGEvent) -> Bool {
        let input: HotkeyStateMachine.Input
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let port = tap { CGEvent.tapEnable(tap: port, enable: true) }
            // Key-up events may have been missed while disabled.
            if let pending = machine.reset(keepSwallowingSpace: true) { deliver(pending) }
            return false
        case .keyDown:
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if isRepeat, swallowedMinutesKeys.contains(key) { return true }
            if !isRepeat { swallowedMinutesKeys.remove(key) }
            if !isRepeat, onMinutesToggle != nil, key == minutesShortcut.rawValue,
               event.flags.contains([.maskControl, .maskAlternate]),
               event.flags.isDisjoint(with: [.maskCommand, .maskShift]) {
                swallowedMinutesKeys.insert(key)
                let generation = minutesToggleGeneration
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.minutesToggleGeneration == generation else { return }
                        self.onMinutesToggle?()
                    }
                }
                return true
            }
            input = .keyDown(
                keyCode: key,
                optionHeld: Self.isOptionOnly(event.flags),
                isRepeat: isRepeat
            )
        case .keyUp:
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            if swallowedMinutesKeys.remove(key) != nil { return true }
            input = .keyUp(keyCode: key)
        case .flagsChanged:
            input = .flagsChanged(optionHeld: Self.isOptionOnly(event.flags))
        default:
            return false
        }

        let output = machine.handle(input)
        if let hotkeyEvent = output.event { deliver(hotkeyEvent) }
        return output.swallow
    }

    private static func isOptionOnly(_ flags: CGEventFlags) -> Bool {
        flags.contains(.maskAlternate)
            && flags.isDisjoint(with: [.maskCommand, .maskControl, .maskShift])
    }
}

/// The tap is installed on the main run loop, so this always runs on the main thread.
private func hotkeyTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
    let swallow = MainActor.assumeIsolated { monitor.handle(type: type, event: event) }
    return swallow ? nil : Unmanaged.passUnretained(event)
}
