import AppKit
import ApplicationServices

enum MinutesDeliveryOutcome: Equatable, Sendable {
    /// The caret moved past the inserted text.
    case written
    /// Nothing was sent, so the text can be tried again.
    case deferred
    /// The paste was sent but could not be confirmed. Sending it again could duplicate text.
    case unverified
}

@MainActor
protocol MinutesTextDestination: AnyObject {
    var displayName: String { get }
    /// False once the editor has quit and can never accept text again.
    var isAvailable: Bool { get }
    func insert(_ text: String, isAuthorized: @escaping @MainActor () -> Bool) async -> MinutesDeliveryOutcome
}

/// The multi-line text field that had focus when the minutes started. Text is
/// pasted at its caret, and only while that same field has focus.
@MainActor
final class MinutesDestination: MinutesTextDestination {
    typealias Paste = @MainActor (String, @escaping @MainActor @Sendable () -> Bool) async -> Bool

    let displayName: String
    /// The selection while the field can accept text, or nil while it cannot.
    private let selection: @MainActor () -> NSRange?
    /// Whether the paste left the caret at the given position in the same field.
    private let confirmCaret: @MainActor (NSRange) -> Bool
    private let isUserTyping: @MainActor () -> Bool
    private let paste: Paste
    private let owner: NSRunningApplication?

    init(displayName: String, owner: NSRunningApplication? = nil,
         selection: @escaping @MainActor () -> NSRange?,
         confirmCaret: @escaping @MainActor (NSRange) -> Bool,
         isUserTyping: @escaping @MainActor () -> Bool,
         paste: @escaping Paste) {
        self.displayName = displayName
        self.owner = owner
        self.selection = selection
        self.confirmCaret = confirmCaret
        self.isUserTyping = isUserTyping
        self.paste = paste
    }

    var isAvailable: Bool { owner?.isTerminated != true }

    static func captureFrontmost() -> MinutesDestination? {
        guard let owner = NSWorkspace.shared.frontmostApplication,
              owner.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !isTerminal(owner.bundleIdentifier),
              let field = FocusedField(owner: owner), field.selection() != nil else { return nil }
        let inserter = PasteInserter()
        return MinutesDestination(
            displayName: owner.localizedName ?? "入力先",
            owner: owner,
            selection: field.selection,
            confirmCaret: field.confirmCaret,
            isUserTyping: {
                // Hardware events only, so the app's own Cmd+V does not count.
                CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) < 1
            },
            paste: { await inserter.paste($0, ifAllowed: $1) }
        )
    }

    /// Returns focus after this app showed a dialog on top of the editor.
    func reactivateOwner() {
        guard let owner else { return }
        NSApplication.shared.yieldActivation(to: owner)
        owner.activate()
    }

    func insert(_ text: String, isAuthorized: @escaping @MainActor () -> Bool) async -> MinutesDeliveryOutcome {
        // A paste replaces selected text, so wait until nothing is selected.
        guard !text.isEmpty, isAuthorized(), !isUserTyping(),
              let before = selection(), before.length == 0 else { return .deferred }
        let sent = await paste(text) { [selection, isUserTyping] in
            isAuthorized() && !isUserTyping() && selection() == before
        }
        guard sent else { return .deferred }
        let expected = NSRange(location: before.location + text.utf16.count, length: 0)
        return confirmCaret(expected) ? .written : .unverified
    }

    /// A pasted line break can run a command in a terminal.
    static func isTerminal(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return [
            "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "com.github.wez.wezterm",
            "net.kovidgoyal.kitty", "org.alacritty", "dev.warp.Warp-Stable", "co.zeit.hyper", "fun.tw93.kaku"
        ].contains(bundleIdentifier)
    }
}

/// Accessibility identity of one focused text area. It reads the selection,
/// never the text.
@MainActor
private final class FocusedField {
    private let owner: NSRunningApplication
    private let app: AXUIElement
    private let window: AXUIElement
    private let field: AXUIElement
    private let document: String?
    private var title: String?

    init?(owner: NSRunningApplication) {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(owner.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.1)
        guard let field = Self.element(app, kAXFocusedUIElementAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(field, 0.1)
        guard Self.attribute(field, kAXRoleAttribute) as? String == kAXTextAreaRole,
              Self.attribute(field, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              // xterm.js, used by the terminals built into VS Code and other editors.
              (Self.attribute(field, "AXDOMClassList") as? [String])?.contains("xterm-helper-textarea") != true,
              let window = Self.element(field, kAXWindowAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.1)
        self.owner = owner
        self.app = app
        self.window = window
        self.field = field
        document = Self.attribute(window, kAXDocumentAttribute) as? String
        title = Self.attribute(window, kAXTitleAttribute) as? String
    }

    /// Apps can reuse one text area for several files or conversations. Where the
    /// window names no document, its title is the only sign of such a switch.
    func selection() -> NSRange? {
        guard document != nil || Self.attribute(window, kAXTitleAttribute) as? String == title else { return nil }
        return selectionIgnoringTitle()
    }

    /// Unsaved documents can be titled after their first line, so a title changed
    /// by the app's own paste is accepted once the caret confirms that paste.
    func confirmCaret(_ expected: NSRange) -> Bool {
        guard selectionIgnoringTitle() == expected else { return false }
        title = Self.attribute(window, kAXTitleAttribute) as? String
        return true
    }

    private func selectionIgnoringTitle() -> NSRange? {
        guard !owner.isTerminated, !SecureInputGuard.isActive,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == owner.processIdentifier,
              !isKeyboardFocusInAnotherApp,
              let focused = Self.element(app, kAXFocusedUIElementAttribute), CFEqual(focused, field),
              let current = Self.element(field, kAXWindowAttribute), CFEqual(current, window),
              Self.attribute(window, kAXDocumentAttribute) as? String == document,
              // Marked text belongs to an unfinished input method conversion.
              (Self.range(field, "AXTextInputMarkedRange")?.length ?? 0) == 0 else { return nil }
        return Self.range(field, kAXSelectedTextRangeAttribute)
    }

    /// Launcher panels take the keyboard without becoming the frontmost app.
    private var isKeyboardFocusInAnotherApp: Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.1)
        guard let focused = Self.element(system, kAXFocusedUIElementAttribute) else { return false }
        // Compare with the field's own process, since web content can belong to a helper process.
        var focusedProcess: pid_t = 0, fieldProcess: pid_t = 0
        guard AXUIElementGetPid(focused, &focusedProcess) == .success,
              AXUIElementGetPid(field, &fieldProcess) == .success else { return false }
        return focusedProcess != fieldProcess
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func range(_ element: AXUIElement, _ name: String) -> NSRange? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }
}
