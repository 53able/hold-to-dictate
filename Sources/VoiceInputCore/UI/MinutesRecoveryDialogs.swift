import AppKit

/// Owns one minutes interaction, including any follow-up confirmation or save panel.
@MainActor
final class MinutesRecoveryDialogs {
    private let modalWindow: @MainActor () -> NSWindow?
    private let abortModal: @MainActor () -> Void
    private var interaction: UUID?
    private var invalidated = false
    private var window: NSWindow?
    private var clearContents: (() -> Void)?
    private var dismissalTimer: Timer?
    private var acknowledgedScreenLock = false

    init(modalWindow: @escaping @MainActor () -> NSWindow? = { NSApplication.shared.modalWindow },
         abortModal: @escaping @MainActor () -> Void = { NSApplication.shared.abortModal() }) {
        self.modalWindow = modalWindow
        self.abortModal = abortModal
    }

    /// Require acknowledgment before the first recording in this app launch.
    func confirmScreenLockNotice(present: (NSAlert) -> NSApplication.ModalResponse) -> Bool {
        guard interaction == nil else { return false }
        if acknowledgedScreenLock { return true }
        guard let id = begin() else { return false }
        defer { end(id) }
        let alert = NSAlert()
        alert.messageText = "議事録の録音を開始"
        alert.informativeText = "画面をロックしても録音が続く場合があります。録音を終了するには、議事録メニューで停止してください。"
        alert.addButton(withTitle: "キャンセル")
        alert.addButton(withTitle: "録音を開始")
        guard run(alert.window, for: id, present: { present(alert) }) == .alertSecondButtonReturn else {
            return false
        }
        acknowledgedScreenLock = true
        return true
    }

    func begin() -> UUID? {
        guard interaction == nil else { return nil }
        let id = UUID()
        interaction = id
        invalidated = false
        return id
    }

    func isCurrent(_ id: UUID) -> Bool {
        interaction == id && !invalidated
    }

    func end(_ id: UUID) {
        if interaction == id { interaction = nil }
    }

    func run(_ window: NSWindow, for id: UUID, clear: (() -> Void)? = nil,
             present: () -> NSApplication.ModalResponse) -> NSApplication.ModalResponse? {
        guard isCurrent(id), self.window == nil, modalWindow() == nil else { return nil }
        self.window = window
        clearContents = clear
        defer {
            clearContents?()
            clearContents = nil
            self.window = nil
            dismissalTimer?.invalidate()
            dismissalTimer = nil
        }
        let response = present()
        return isCurrent(id) ? response : nil
    }

    func invalidate() {
        guard interaction != nil, !invalidated else { return }
        invalidated = true
        clearContents?()
        clearContents = nil
        guard let window else { return }
        window.orderOut(nil)
        if modalWindow() === window {
            abortModal()
        } else {
            // AppKit can put another modal over a save panel. Hide this window
            // immediately and abort its loop when it becomes the active modal again.
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else {
                        timer.invalidate()
                        return
                    }
                    guard let owned = self.window, self.modalWindow() === owned else { return }
                    timer.invalidate()
                    self.abortModal()
                }
            }
            dismissalTimer = timer
            RunLoop.main.add(timer, forMode: .modalPanel)
        }
    }
}
