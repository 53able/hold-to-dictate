import Foundation

/// Permission state shown in the menu.
public enum PermissionKind: String, CaseIterable, Sendable {
    case microphone, accessibility, inputMonitoring
}
public enum PermissionStatus: Sendable, Equatable { case granted, denied, notDetermined }
