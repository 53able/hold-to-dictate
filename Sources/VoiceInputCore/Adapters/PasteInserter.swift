import DictationCore
import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// Full copy of a pasteboard's items (every type's data), used to restore the
/// user's clipboard after a synthetic paste.
struct PasteboardSnapshot {
    private let items: [[(type: NSPasteboard.PasteboardType, data: Data)]]

    /// Stops reading once `isWanted` is false; the partial snapshot must then be discarded.
    static func capture(from pasteboard: NSPasteboard, while isWanted: () -> Bool = { true }) -> PasteboardSnapshot {
        let items = (pasteboard.pasteboardItems ?? []).map { item in
            (isWanted() ? item.types : []).compactMap { type in
                isWanted() ? item.data(forType: type).map { (type: type, data: $0) } : nil
            }
        }
        return PasteboardSnapshot(items: items)
    }

    /// Replaces the pasteboard contents with the captured items.
    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let restored = items.compactMap { entries -> NSPasteboardItem? in
            guard !entries.isEmpty else { return nil }
            let item = NSPasteboardItem()
            for entry in entries { item.setData(entry.data, forType: entry.type) }
            return item
        }
        if !restored.isEmpty { pasteboard.writeObjects(restored) }
    }
}

/// Grants the clipboard to one paste at a time, from the capture until the restoration. A
/// restoration outlives the `insert` that scheduled it. An overlapping paste would capture the
/// borrowed text as the user's clipboard, or replace text the previous target has not read yet.
/// `NSPasteboard` also crashes when one paste reads it while another writes.
private final class ClipboardTurn: @unchecked Sendable {
    private let lock = NSLock()
    private var isTaken = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        await withCheckedContinuation { continuation in
            let granted = lock.withLock {
                if isTaken { waiters.append(continuation) }
                defer { isTaken = true }
                return !isTaken
            }
            if granted { continuation.resume() }
        }
    }

    /// Hands the turn to the longest waiting paste, if any.
    func release() {
        let next = lock.withLock {
            isTaken = !waiters.isEmpty
            return waiters.isEmpty ? nil : waiters.removeFirst()
        }
        next?.resume()
    }

    /// Captures the clipboard during the caller's turn. The read blocks for as long as the app that
    /// owns the data does not respond, so after `timeout` the turn passes to the next paste. Then
    /// returns nil once the read ends, and the caller no longer has the turn.
    func capture(from pasteboard: NSPasteboard, timeout: TimeInterval) -> PasteboardSnapshot? {
        let outcome = FirstClaim()
        let watchdog = Task.detached {
            do { try await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000)) }
            catch { return }  // the capture finished first
            if outcome.claim() { self.release() }
        }
        let snapshot = PasteboardSnapshot.capture(from: pasteboard, while: { !outcome.isClaimed })
        watchdog.cancel()
        return outcome.claim() ? snapshot : nil
    }

    /// Settles whether the capture or its timeout came first.
    private final class FirstClaim: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        var isClaimed: Bool { lock.withLock { claimed } }
        func claim() -> Bool { lock.withLock { defer { claimed = true }; return !claimed } }
    }
}

/// The user's clipboard while a transcript is borrowing its place.
private final class ClipboardLoan: @unchecked Sendable {
    private struct Loan {
        let pasteboard: NSPasteboard
        let snapshot: PasteboardSnapshot
        let changeCount: Int
        var due: DispatchTime
    }

    private let lock = NSLock()
    private var loan: Loan?

    /// Replaces the clipboard through `write` and returns its new change count. Locked together, so
    /// an app that exits meanwhile cannot miss the loan.
    func begin(_ snapshot: PasteboardSnapshot, on pasteboard: NSPasteboard, delay: TimeInterval,
               write: () -> Void) -> Int {
        lock.withLock {
            write()
            let changeCount = pasteboard.changeCount
            loan = Loan(pasteboard: pasteboard, snapshot: snapshot, changeCount: changeCount, due: .now() + delay)
            return changeCount
        }
    }

    /// Restarts the delay once Cmd+V is posted.
    func extend(by delay: TimeInterval) { lock.withLock { loan?.due = .now() + delay } }

    /// Leaves the borrowed text on the clipboard for good.
    func forget() { lock.withLock { loan = nil } }

    /// Restores the clipboard at most once, unless something newer was copied. Holds the lock
    /// throughout, so an exiting app also waits for a restoration already in progress.
    func giveBack() {
        lock.withLock {
            guard let loan else { return }
            if loan.pasteboard.changeCount == loan.changeCount { loan.snapshot.restore(to: loan.pasteboard) }
            self.loan = nil
        }
    }

    /// Blocks until the target app has had its time to read the clipboard, then restores it.
    func giveBackWhenDue() {
        guard let due = lock.withLock({ loan?.due }) else { return }
        let now = DispatchTime.now()
        if due > now { Thread.sleep(forTimeInterval: Double(due.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9) }
        giveBack()
    }
}

/// Inserts text by temporarily placing it on the clipboard and posting Cmd+V.
public final class PasteInserter: TextInserter, @unchecked Sendable {
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    /// Shared by all inserters: dictation and minutes borrow the same clipboard.
    private static let clipboardTurn = ClipboardTurn()
    private static let clipboardLoan = ClipboardLoan()

    private let pasteboard: NSPasteboard
    private let secureInputCheck: @Sendable () -> Bool
    private let ownAppFrontmostCheck: @Sendable () -> Bool
    private let keystroke: @Sendable () -> Bool
    private let pasteDelay: TimeInterval
    private let captureTimeout: TimeInterval

    /// - Parameters:
    ///   - ownAppFrontmostCheck: true when this app is the frontmost app (e.g. after a Dock click),
    ///     where Cmd+V would go nowhere. The default is evaluated on the main thread.
    ///   - keystroke: posts Cmd+V; returns false if the event could not be created.
    ///   - pasteDelay: time to let the target app read the clipboard before restoring. Reading the
    ///     pasteboard does not bump `changeCount`, so the only protection against restoring too
    ///     early (the target would then paste the user's OLD clipboard, e.g. a password) is this
    ///     delay. Slow targets (Electron apps, loaded terminals) need several hundred ms.
    ///   - captureTimeout: how long an unresponsive clipboard owner can hold up later pastes.
    public init(
        pasteboard: NSPasteboard = .general,
        secureInputCheck: @escaping @Sendable () -> Bool = { SecureInputGuard.isActive },
        ownAppFrontmostCheck: @escaping @Sendable () -> Bool = PasteInserter.isOwnAppFrontmost,
        keystroke: @escaping @Sendable () -> Bool = PasteInserter.postCommandV,
        pasteDelay: TimeInterval = 0.5,
        captureTimeout: TimeInterval = 5
    ) {
        self.pasteboard = pasteboard
        self.secureInputCheck = secureInputCheck
        self.ownAppFrontmostCheck = ownAppFrontmostCheck
        self.keystroke = keystroke
        self.pasteDelay = pasteDelay
        self.captureTimeout = captureTimeout
    }

    /// Returns once Cmd+V is posted. The previous clipboard is restored `pasteDelay` later in the
    /// background, so the next dictation does not have to wait for it.
    public func insert(_ text: String) async -> InsertOutcome {
        guard !text.isEmpty else { return .pasted }
        await Self.clipboardTurn.acquire()
        var hasTurn = true
        defer { if hasTurn { Self.clipboardTurn.release() } }
        // The caller may have given up while an earlier paste held the clipboard.
        if Task.isCancelled { return .leftOnClipboard(reason: "cancelled") }

        if secureInputCheck() {
            // Intentionally NOT marked transient and the previous clipboard is NOT restored:
            // the text stays on the clipboard so the user can paste it manually once the
            // secure field is left. The original clipboard contents are lost on this path.
            return leaveOnClipboard(text, reason: "secure-input")
        }

        // Capturing a large or promised clipboard can take seconds. If the caller already gave up
        // (pipeline timeout), do not touch the clipboard and do not type into whatever app is
        // frontmost by now. The clipboard is untouched, so there is nothing to restore; the
        // caller discards this outcome after a timeout.
        if Task.isCancelled { return .leftOnClipboard(reason: "cancelled") }
        guard let snapshot = Self.clipboardTurn.capture(from: pasteboard, timeout: captureTimeout) else {
            hasTurn = false
            return .leftOnClipboard(reason: "cancelled")
        }
        if Task.isCancelled { return .leftOnClipboard(reason: "cancelled") }
        let ownAppFrontmost = ownAppFrontmostCheck()
        if Task.isCancelled { return .leftOnClipboard(reason: "cancelled") }
        if ownAppFrontmost {
            // Same semantics as the secure-input path: Cmd+V would be delivered to this app, so
            // keep the text on the clipboard (not transient, previous clipboard not restored).
            // Checked after the capture, which can take seconds, so it reflects the app that
            // would actually receive the keystroke.
            return leaveOnClipboard(text, reason: "own-app-frontmost")
        }
        placeTransient(text, borrowingFrom: snapshot)

        guard keystroke() else {
            // Same as the secure-input path: leave the text for a manual paste (original lost).
            Self.clipboardLoan.forget()
            return .leftOnClipboard(reason: "event-failed")
        }

        hasTurn = false
        scheduleRestore()
        return .pasted
    }

    /// Pastes only if `isAllowed` still holds just before Cmd+V. Returns false when nothing was
    /// sent; the previous clipboard is then restored instead of being replaced by `text`.
    /// Returns after `pasteDelay`, when the caller can check whether the target took the text.
    func paste(_ text: String, ifAllowed isAllowed: @MainActor @Sendable () -> Bool) async -> Bool {
        await Self.clipboardTurn.acquire()
        var hasTurn = true
        defer { if hasTurn { Self.clipboardTurn.release() } }
        let initialChangeCount = pasteboard.changeCount
        guard let snapshot = Self.clipboardTurn.capture(from: pasteboard, timeout: captureTimeout) else {
            hasTurn = false
            return false
        }
        // The capture can take seconds. Check first so a held paste leaves the clipboard untouched,
        // and never replace something copied during the capture.
        guard await isAllowed(), pasteboard.changeCount == initialChangeCount else { return false }
        let changeCountAfterWrite = placeTransient(text, borrowingFrom: snapshot)
        guard await isAllowed(), pasteboard.changeCount == changeCountAfterWrite, keystroke() else {
            Self.clipboardLoan.giveBack()
            return false
        }
        hasTurn = false
        await scheduleRestore().value
        return true
    }

    /// Call when the app is about to exit: blocks for up to `pasteDelay` if a paste is still
    /// borrowing the clipboard, because the background restoration would die with the process.
    static func restoreClipboardBeforeExit() { clipboardLoan.giveBackWhenDue() }

    /// Suspends until the clipboard borrowed by earlier pastes has been given back.
    static func waitForClipboardRestoration() async {
        await clipboardTurn.acquire()
        clipboardTurn.release()
    }

    @discardableResult
    private func placeTransient(_ text: String, borrowingFrom snapshot: PasteboardSnapshot) -> Int {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: Self.transientType)
        return Self.clipboardLoan.begin(snapshot, on: pasteboard, delay: pasteDelay) {
            // Keep the borrowed clipboard off the user's other devices (Universal Clipboard).
            pasteboard.prepareForNewContents(with: .currentHostOnly)
            pasteboard.writeObjects([item])
        }
    }

    /// Takes over the caller's clipboard turn and releases it after the restoration.
    @discardableResult
    private func scheduleRestore() -> Task<Void, Never> {
        // Restoring is only safe after the target app has read the pasteboard for the paste;
        // restoring earlier would make it paste the previous clipboard instead of `text`.
        // The Cmd+V was already posted, so this wait must survive cancellation. A detached task is
        // not cancelled together with the caller.
        let delay = UInt64(max(0, pasteDelay) * 1_000_000_000)
        Self.clipboardLoan.extend(by: pasteDelay)
        return Task.detached {
            try? await Task.sleep(nanoseconds: delay)
            Self.clipboardLoan.giveBack()
            Self.clipboardTurn.release()
        }
    }

    private func leaveOnClipboard(_ text: String, reason: String) -> InsertOutcome {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return .leftOnClipboard(reason: reason)
    }

    /// True when this process is the frontmost app. NSWorkspace is read on the main thread.
    @Sendable public static func isOwnAppFrontmost() -> Bool {
        onMain { NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier }
    }

    private static func onMain<T>(_ body: () -> T) -> T {
        Thread.isMainThread ? body() : DispatchQueue.main.sync(execute: body)
    }

    /// ANSI 'V' virtual key, used when the active layout has no Latin 'v' (e.g. Cyrillic).
    private static let fallbackVKeyCode: CGKeyCode = 9

    /// Posts Cmd+V to the session event tap. The V key is resolved from the current keyboard
    /// layout; the event flags are set to exactly Command (any physically held Option is cleared).
    @Sendable public static func postCommandV() -> Bool {
        let keyCode = vKeyCode()
        let source = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
        return true
    }

    /// Virtual key that types "v" with no modifiers on the current layout, or 9 if none does.
    /// TIS must be called on the main thread.
    static func vKeyCode() -> CGKeyCode {
        onMain { resolveVKeyCode() }
    }

    private static func resolveVKeyCode() -> CGKeyCode {
        guard let sourceRef = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let dataRef = TISGetInputSourceProperty(sourceRef, kTISPropertyUnicodeKeyLayoutData)
        else { return fallbackVKeyCode }
        let layoutData = Unmanaged<CFData>.fromOpaque(dataRef).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(layoutData) else { return fallbackVKeyCode }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let keyboardType = UInt32(LMGetKbdType())

        for code in 0..<UInt16(128) {
            var deadKeyState: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(
                layout, code, UInt16(kUCKeyActionDown), 0, keyboardType,
                OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeyState,
                chars.count, &length, &chars
            )
            if status == noErr, length == 1, chars[0] == 0x76 { return CGKeyCode(code) }
        }
        return fallbackVKeyCode
    }
}
