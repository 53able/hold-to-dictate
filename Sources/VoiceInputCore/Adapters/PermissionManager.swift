import DictationCore
import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics

/// Queries, requests, and deep-links the three permissions the app needs.
///
/// Accessibility and Input Monitoring expose no "not determined" state through
/// their APIs, so they report `.denied` until granted.
@MainActor
public final class PermissionManager {
    public init() {}

    public func status(_ k: PermissionKind) -> PermissionStatus {
        switch k {
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return .granted
            case .notDetermined: return .notDetermined
            default: return .denied
            }
        case .accessibility:
            return AXIsProcessTrusted() ? .granted : .denied
        case .inputMonitoring:
            return CGPreflightListenEventAccess() ? .granted : .denied
        }
    }

    /// Triggers the system prompt for the permission. For accessibility and
    /// input monitoring the user still has to enable the app in System Settings.
    public func request(_ k: PermissionKind) async {
        switch k {
        case .microphone:
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        case .accessibility:
            let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        case .inputMonitoring:
            _ = CGRequestListenEventAccess()
        }
    }

    public func openSettings(_ k: PermissionKind) {
        let pane: String
        switch k {
        case .microphone: pane = "Privacy_Microphone"
        case .accessibility: pane = "Privacy_Accessibility"
        case .inputMonitoring: pane = "Privacy_ListenEvent"
        }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }

    public var allGranted: Bool {
        PermissionKind.allCases.allSatisfy { status($0) == .granted }
    }
}
