import AppKit
import ApplicationServices
import DictationCore

/// A fixed editor captured before the app takes focus. Call on the main actor,
/// after checking the recording session's lock and sleep protection state.
@MainActor
public final class MinutesDestination {
    public typealias Outcome = MinutesSession<MinutesDestination>.DeliveryOutcome

    public let displayName: String
    private let read: () -> Snapshot?
    private let readForWrite: () -> Snapshot?
    private let write: (String, () -> Bool) -> WriteResult
    private var expected: Snapshot
    private var uncertainResult: Snapshot?

    enum WriteResult {
        case skipped
        case accepted
        case inconclusive
    }

    struct Snapshot: Equatable {
        let text: String
        let selection: NSRange

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.selection == rhs.selection && lhs.text.utf16.elementsEqual(rhs.text.utf16)
        }

        func inserting(_ insertion: String) -> Self? {
            let length = text.utf16.count
            guard selection.length == 0, selection.location >= 0, selection.location <= length else { return nil }
            let offset = text.utf16.index(text.utf16.startIndex, offsetBy: selection.location)
            guard let index = String.Index(offset, within: text) else { return nil }
            return Self(
                text: text.replacingCharacters(in: index..<index, with: insertion),
                selection: NSRange(location: selection.location + insertion.utf16.count, length: 0)
            )
        }
    }

    init(
        displayName: String,
        initial: Snapshot,
        read: @escaping () -> Snapshot?,
        readForWrite: (() -> Snapshot?)? = nil,
        write: @escaping (String, () -> Bool) -> WriteResult
    ) {
        self.displayName = displayName
        expected = initial
        self.read = read
        self.readForWrite = readForWrite ?? read
        self.write = write
    }

    public static func captureFrontmost(isAuthorized: () -> Bool) -> MinutesDestination? {
        guard isAuthorized(), AXIsProcessTrusted(), !SecureInputGuard.isActive,
              let owner = NSWorkspace.shared.frontmostApplication,
              owner.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let target = Target(owner: owner),
              isAuthorized(),
              let initial = target.read(),
              isAuthorized(),
              initial.inserting("") != nil else { return nil }
        return MinutesDestination(
            displayName: owner.localizedName ?? "入力先",
            initial: initial,
            read: target.read,
            readForWrite: target.readForWrite,
            write: target.write
        )
    }

    /// Only a verified write advances the insertion point. Once a write has
    /// been attempted, a failed or unavailable readback requires reconciliation.
    public func insert(_ text: String, isAuthorized: () -> Bool) -> Outcome {
        guard uncertainResult == nil else { return .uncertain }
        guard isAuthorized(), !text.isEmpty, let after = expected.inserting(text), read() == expected,
              isAuthorized(), readForWrite() == expected, isAuthorized() else { return .deferred }
        switch write(text, isAuthorized) {
        case .skipped:
            return .deferred
        case .accepted where isAuthorized() && read() == after && isAuthorized():
            expected = after
            return .written
        case .accepted, .inconclusive:
            uncertainResult = after
            return .uncertain
        }
    }

    /// Call only after the user has explicitly resolved an uncertain delivery.
    /// A retry requires proof that the original text and caret are still intact.
    public func reconcile(alreadyWritten: Bool, isAuthorized: () -> Bool) -> Bool {
        guard isAuthorized(), let after = uncertainResult else { return false }
        let verified = alreadyWritten ? after : expected
        guard read() == verified, isAuthorized() else { return false }
        expected = verified
        uncertainResult = nil
        return true
    }

    @MainActor
    private struct Target {
        let owner: NSRunningApplication
        let launchDate: Date
        let app: AXUIElement
        let window: AXUIElement
        let editor: AXUIElement
        let document: String
        let supportsBackgroundWrite: Bool

        init?(owner: NSRunningApplication) {
            let app = AXUIElementCreateApplication(owner.processIdentifier)
            guard AXUIElementSetMessagingTimeout(app, 0.1) == .success else { return nil }
            guard let launchDate = owner.launchDate,
                  let editor = Self.element(app, kAXFocusedUIElementAttribute),
                  AXUIElementSetMessagingTimeout(editor, 0.1) == .success,
                  let window = Self.element(editor, kAXWindowAttribute),
                  AXUIElementSetMessagingTimeout(window, 0.1) == .success,
                  let document = Self.attribute(window, kAXDocumentAttribute) as? String,
                  !document.isEmpty else { return nil }

            self.owner = owner
            self.launchDate = launchDate
            self.app = app
            self.window = window
            self.editor = editor
            self.document = document
            supportsBackgroundWrite = Self.isVerifiedTextEdit(owner)
        }

        func read() -> Snapshot? {
            guard isCurrent,
                  Self.attribute(editor, kAXRoleAttribute) as? String == kAXTextAreaRole,
                  Self.attribute(editor, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
                  Self.canInsert(editor),
                  let snapshot = readTextAndSelection(),
                  isCurrent else { return nil }
            return snapshot
        }

        func readForWrite() -> Snapshot? {
            guard isCurrent else { return nil }
            return readTextAndSelection()
        }

        private func readTextAndSelection() -> Snapshot? {
            // Fetch the text and selection within one AX request. This reduces
            // the gap but AX still has no compare-and-set for the following write.
            let attributes = [kAXValueAttribute, kAXSelectedTextRangeAttribute, kAXSelectedTextRangesAttribute]
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(editor, attributes as CFArray, [], &values) == .success,
                  let entries = values as? [AnyObject], entries.count == attributes.count,
                  let text = entries[0] as? String,
                  CFGetTypeID(entries[1]) == AXValueGetTypeID() else { return nil }
            if let selections = entries[2] as? [Any], selections.count != 1 { return nil }
            var selection = CFRange()
            // The type ID check above establishes the concrete AXValue type.
            guard AXValueGetValue(entries[1] as! AXValue, .cfRange, &selection),
                  selection.location >= 0, selection.length == 0,
                  selection.location <= text.utf16.count else { return nil }
            return Snapshot(text: text, selection: NSRange(location: selection.location, length: 0))
        }

        func write(_ text: String, isAuthorized: () -> Bool) -> WriteResult {
            guard canReachOwner, isAuthorized() else { return .skipped }
            let result = AXUIElementSetAttributeValue(editor, kAXSelectedTextAttribute as CFString, text as CFString)
            return result == .success ? .accepted : .inconclusive
        }

        private var isCurrent: Bool {
            guard canReachOwner,
                  let focused = Self.element(app, kAXFocusedUIElementAttribute),
                  CFEqual(editor, focused),
                  let actualWindow = Self.element(editor, kAXWindowAttribute),
                  CFEqual(window, actualWindow),
                  Self.attribute(window, kAXDocumentAttribute) as? String == document else { return false }
            return true
        }

        private var canReachOwner: Bool {
            guard AXIsProcessTrusted(), !SecureInputGuard.isActive, !owner.isTerminated,
                  let running = NSRunningApplication(processIdentifier: owner.processIdentifier),
                  running.launchDate == launchDate else { return false }
            return supportsBackgroundWrite ||
                NSWorkspace.shared.frontmostApplication?.processIdentifier == owner.processIdentifier
        }

        private static func isVerifiedTextEdit(_ owner: NSRunningApplication) -> Bool {
            // The selected-text write and UTF-16 cursor readback were verified
            // in a scratch document with Finder active, on this app and OS build.
            guard owner.bundleIdentifier == "com.apple.TextEdit",
                  ProcessInfo.processInfo.operatingSystemVersionString == "Version 27.2.1 (Build 26B131)",
                  let url = owner.bundleURL,
                  url.standardizedFileURL.path == "/System/Applications/TextEdit.app",
                  let bundle = Bundle(url: url) else { return false }
            return bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String == "419"
        }

        private static func canInsert(_ editor: AXUIElement) -> Bool {
            var writable: DarwinBoolean = false
            return AXUIElementIsAttributeSettable(editor, kAXSelectedTextAttribute as CFString, &writable)
                == .success && writable.boolValue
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
    }
}
