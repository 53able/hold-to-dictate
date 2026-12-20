import Carbon.HIToolbox

/// Reports whether Secure Event Input is enabled (password fields, some terminals).
/// While it is active, synthetic key events are not delivered to the target app.
public enum SecureInputGuard {
    public static var isActive: Bool { IsSecureEventInputEnabled() }
}
