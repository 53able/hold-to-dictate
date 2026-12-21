import AppKit

/// Menu-bar entry point. `Sources/VoiceInput/main.swift` calls `VoiceInputApp.run()`.
public enum VoiceInputApp {
    public static func run() {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            // NSApplication.delegate is weak: keep the delegate alive for the whole run loop.
            let delegate = AppDelegate()
            app.delegate = delegate
            withExtendedLifetime(delegate) { app.run() }
        }
    }
}
