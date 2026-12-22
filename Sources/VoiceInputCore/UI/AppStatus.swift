import Foundation

/// Model and hotkey status shown in the menu bar. The only owner of these flags; every change
/// goes through one of the transition methods below.
struct AppStatus: Equatable {
    private(set) var modelReady = false
    private(set) var modelError: String?
    private(set) var modelLoading = false
    private(set) var hotkeyRunning = false
    /// Last hotkey start error, kept so the same failure is announced only once.
    private(set) var hotkeyError: String?

    /// Returns false (and changes nothing) while a load is already in progress.
    mutating func modelLoadStarted() -> Bool {
        guard !modelLoading else { return false }
        modelLoading = true
        modelError = nil
        return true
    }

    /// The speech model was replaced: the new one is not loaded yet, and any load still running
    /// belongs to the old one.
    mutating func modelSwitched() {
        modelReady = false
        modelError = nil
        modelLoading = false
    }

    mutating func modelLoadSucceeded() {
        modelReady = true
        modelLoading = false
    }

    mutating func modelLoadFailed(_ message: String) {
        modelError = message
        modelLoading = false
    }

    mutating func hotkeyStarted() {
        hotkeyRunning = true
        hotkeyError = nil
    }

    mutating func hotkeyStopped() {
        hotkeyRunning = false
    }

    /// Returns true when `message` differs from the last recorded failure (i.e. it should be shown).
    mutating func hotkeyFailed(_ message: String) -> Bool {
        guard hotkeyError != message else { return false }
        hotkeyError = message
        return true
    }
}
