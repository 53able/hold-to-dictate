import DictationCore
import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// Full copy of a pasteboard's items (every type's data), used to restore the
/// user's clipboard after a synthetic paste.
struct PasteboardSnapshot {
    private let items: [[(type: NSPasteboard.PasteboardType, data: Data)]]

    static func capture(from pasteboard: NSPasteboard) -> PasteboardSnapshot {
        let items = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                item.data(forType: type).map { (type: type, data: $0) }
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

/// Inserts text by temporarily placing it on the clipboard and posting Cmd+V.
public final class PasteInserter: TextInserter, @unchecked Sendable {
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    private let pasteboard: NSPasteboard
    private let secureInputCheck: @Sendable () -> Bool
    private let ownAppFrontmostCheck: @Sendable () -> Bool
    private let keystroke: @Sendable () -> Bool
    private let pasteDelay: TimeInterval

    /// - Parameters:
    ///   - ownAppFrontmostCheck: true when this app is the frontmost app (e.g. after a Dock click),
    ///     where Cmd+V would go nowhere. The default is evaluated on the main thread.
    ///   - keystroke: posts Cmd+V; returns false if the event could not be created.
    ///   - pasteDelay: time to let the target app read the clipboard before restoring. Reading the
    ///     pasteboard does not bump `changeCount`, so the only protection against restoring too
    ///     early (the target would then paste the user's OLD clipboard, e.g. a password) is this
    ///     delay. Slow targets (Electron apps, loaded terminals) need several hundred ms.
    public init(
        pasteboard: NSPasteboard = .general,
        secureInputCheck: @escaping @Sendable () -> Bool = { SecureInputGuard.isActive },
        ownAppFrontmostCheck: @escaping @Sendable () -> Bool = PasteInserter.isOwnAppFrontmost,
        keystroke: @escaping @Sendable () -> Bool = PasteInserter.postCommandV,
        pasteDelay: TimeInterval = 0.5
    ) {
        self.pasteboard = pasteboard
        self.secureInputCheck = secureInputCheck
        self.ownAppFrontmostCheck = ownAppFrontmostCheck
        self.keystroke = keystroke
        self.pasteDelay = pasteDelay
    }

    public func insert(_ text: String) async -> InsertOutcome {
        guard !text.isEmpty else { return .pasted }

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
        let snapshot = PasteboardSnapshot.capture(from: pasteboard)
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
        let changeCountAfterWrite = placeTransient(text)

        guard keystroke() else {
            // Same as the secure-input path: leave the text for a manual paste (original lost).
            return .leftOnClipboard(reason: "event-failed")
        }

        await restoreAfterPaste(snapshot, changeCount: changeCountAfterWrite)
        return .pasted
    }

    /// Pastes only if `isAllowed` still holds just before Cmd+V. Returns false when nothing was
    /// sent; the previous clipboard is then restored instead of being replaced by `text`.
    func paste(_ text: String, ifAllowed isAllowed: @MainActor @Sendable () -> Bool) async -> Bool {
        let initialChangeCount = pasteboard.changeCount
        let snapshot = PasteboardSnapshot.capture(from: pasteboard)
        // The capture can take seconds. Check first so a held paste leaves the clipboard untouched,
        // and never replace something copied during the capture.
        guard await isAllowed(), pasteboard.changeCount == initialChangeCount else { return false }
        let changeCountAfterWrite = placeTransient(text)
        guard await isAllowed(), pasteboard.changeCount == changeCountAfterWrite, keystroke() else {
            if pasteboard.changeCount == changeCountAfterWrite { snapshot.restore(to: pasteboard) }
            return false
        }
        await restoreAfterPaste(snapshot, changeCount: changeCountAfterWrite)
        return true
    }

    private func placeTransient(_ text: String) -> Int {
        // Keep the borrowed clipboard off the user's other devices (Universal Clipboard).
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: Self.transientType)
        pasteboard.writeObjects([item])
        return pasteboard.changeCount
    }

    private func restoreAfterPaste(_ snapshot: PasteboardSnapshot, changeCount: Int) async {
        // Restoring is only safe after the target app has read the pasteboard for the paste;
        // restoring earlier would make it paste the previous clipboard instead of `text`.
        // The Cmd+V was already posted, so this wait must survive cancellation: restoring early
        // would let the target paste the previous clipboard. A detached task is not cancelled
        // together with the caller.
        let delay = UInt64(max(0, pasteDelay) * 1_000_000_000)
        await Task.detached { try? await Task.sleep(nanoseconds: delay) }.value

        if pasteboard.changeCount == changeCount {
            snapshot.restore(to: pasteboard)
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
