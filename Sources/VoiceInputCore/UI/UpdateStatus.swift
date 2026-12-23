import Foundation

struct UpdateStatus {
    enum Trigger: Hashable { case automatic, menu, manual }

    private static let lastVersionKey = "lastVerifiedReleaseVersion"
    private let defaults: UserDefaults
    private(set) var versionText: String
    private var triggers: Set<Trigger> = []
    private var lastNotifiedVersion: String?

    var isChecking: Bool { !triggers.isEmpty }

    init(defaults: UserDefaults, isAvailable: Bool) {
        self.defaults = defaults
        versionText = isAvailable ? "確認中…" : "取得できません"
    }

    static func installedVersion(info: [String: Any]) -> String {
        for key in ["CFBundleShortVersionString", "CFBundleVersion"] {
            if let version = info[key] as? String, !version.isEmpty { return version }
        }
        return "不明"
    }

    /// Returns true only for the trigger that starts a new request.
    mutating func begin(_ trigger: Trigger) -> Bool {
        let shouldStart = !isChecking
        triggers.insert(trigger)
        return shouldStart
    }

    mutating func succeeded(version: String, installed: String, canInstall: Bool, requiresNewerOS: Bool) -> String? {
        defer { triggers.removeAll() }
        defaults.set(version, forKey: Self.lastVersionKey)
        versionText = version
        if canInstall,
           triggers.contains(.manual) || (triggers.contains(.automatic) && lastNotifiedVersion != version) {
            lastNotifiedVersion = version
            return "バージョン \(version) を利用できます"
        }
        guard triggers.contains(.manual) else { return nil }
        if requiresNewerOS {
            return "バージョン \(version) には新しい macOS が必要です"
        }
        if version == installed { return "最新バージョンです" }
        return "公開されている最新バージョンは \(version) です"
    }

    mutating func failed() -> String? {
        defer { triggers.removeAll() }
        if let previous = defaults.string(forKey: Self.lastVersionKey) {
            versionText = "\(previous)（前回確認時）"
        } else {
            versionText = "取得できません"
        }
        return triggers.contains(.manual) ? "アップデートを確認できませんでした" : nil
    }
}
