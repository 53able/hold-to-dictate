import AppKit

/// Applies the activation policy for the Dock setting. Returns whether AppKit accepted it.
@MainActor
func applyDockPolicy(visible: Bool) -> Bool {
    NSApplication.shared.setActivationPolicy(visible ? .regular : .accessory)
}

/// Menu-bar entry point. `Sources/VoiceInput/main.swift` calls `VoiceInputApp.run()`.
public enum VoiceInputApp {
    public static func run() {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            _ = applyDockPolicy(visible: AppSettings().dockVisible)
            // NSApplication.delegate is weak: keep the delegate alive for the whole run loop.
            let delegate = AppDelegate()
            app.delegate = delegate
            withExtendedLifetime(delegate) { app.run() }
        }
    }
}
