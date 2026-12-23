import DictationCore
import AppKit

/// Owns the status item and its menu: builds the items, renders plain values into them, and
/// forwards clicks to `Actions`. Holds no app state of its own besides the notice banner.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    struct Actions {
        var permissionClicked: (PermissionKind) -> Void
        var cleanupModeSelected: (CleanupMode) -> Void
        var speechModelSelected: (SpeechModel) -> Void
        var toggleIncremental: () -> Void
        var toggleDock: () -> Void
        var correctLastInput: () -> Void
        var revealDictionary: () -> Void
        var revealMetrics: () -> Void
        var checkForUpdates: (() -> Void)?
        var installUpdate: () -> Void
        var quit: () -> Void
        var menuWillOpen: () -> Void
    }

    private let actions: Actions
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let latestVersionItem = NSMenuItem()
    private let updateItem = NSMenuItem()
    private let stateItem = NSMenuItem()
    private let notificationItem = NSMenuItem()
    private var cleanupItems: [CleanupMode: NSMenuItem] = [:]
    private var speechModelItems: [SpeechModel: NSMenuItem] = [:]
    private let incrementalItem = NSMenuItem()
    private let dockItem = NSMenuItem()
    private var permissionItems: [PermissionKind: NSMenuItem] = [:]
    private var bannerClearTask: Task<Void, Never>?

    init(actions: Actions, installedVersion: String) {
        self.actions = actions
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        buildMenu(installedVersion: installedVersion)
    }

    // MARK: - Menu construction

    private func buildMenu(installedVersion: String) {
        menu.delegate = self
        menu.autoenablesItems = false

        stateItem.isEnabled = false
        menu.addItem(stateItem)
        menu.addItem(.separator())

        for kind in PermissionKind.allCases {
            let item = NSMenuItem(title: "", action: #selector(permissionClicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = kind.rawValue
            permissionItems[kind] = item
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let cleanupParent = NSMenuItem(title: "整形", action: nil, keyEquivalent: "")
        let cleanupMenu = NSMenu()
        for mode in CleanupMode.allCases {
            let item = NSMenuItem(title: mode.menuTitle, action: #selector(cleanupModeSelected(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            cleanupItems[mode] = item
            cleanupMenu.addItem(item)
        }
        cleanupParent.submenu = cleanupMenu
        menu.addItem(cleanupParent)

        let modelParent = NSMenuItem(title: "音声認識モデル", action: nil, keyEquivalent: "")
        let modelMenu = NSMenu()
        for model in SpeechModel.availableModels {
            let item = NSMenuItem(title: model.menuTitle, action: #selector(speechModelSelected(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = model.rawValue
            speechModelItems[model] = item
            modelMenu.addItem(item)
        }
        modelParent.submenu = modelMenu
        menu.addItem(modelParent)

        incrementalItem.title = "先行処理（高速）"
        incrementalItem.action = #selector(toggleIncremental)
        incrementalItem.target = self
        menu.addItem(incrementalItem)

        dockItem.title = "Dock に表示"
        dockItem.action = #selector(toggleDock)
        dockItem.target = self
        menu.addItem(dockItem)

        let correctItem = NSMenuItem(title: "直前の入力を訂正…", action: #selector(correctLastInput), keyEquivalent: "")
        correctItem.target = self
        menu.addItem(correctItem)
        let dictItem = NSMenuItem(title: "辞書ファイルを開く", action: #selector(revealDictionary), keyEquivalent: "")
        dictItem.target = self
        menu.addItem(dictItem)

        let logItem = NSMenuItem(title: "メトリクスログを開く", action: #selector(revealMetrics), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)

        notificationItem.isEnabled = false
        notificationItem.isHidden = true
        menu.addItem(notificationItem)

        menu.addItem(.separator())
        let installedVersionItem = NSMenuItem(
            title: "現在のバージョン  \(installedVersion)", action: nil, keyEquivalent: ""
        )
        installedVersionItem.isEnabled = false
        menu.addItem(installedVersionItem)
        latestVersionItem.isEnabled = false
        menu.addItem(latestVersionItem)
        if actions.checkForUpdates != nil {
            let check = NSMenuItem(title: "アップデートを確認…", action: #selector(checkForUpdates), keyEquivalent: "")
            check.target = self
            menu.addItem(check)
            updateItem.target = self
            updateItem.action = #selector(installUpdate)
            updateItem.isHidden = true
            menu.addItem(updateItem)
        }
        let quit = NSMenuItem(title: "終了", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
    }

    func renderVersions(latest: String, candidate: String?, canInstall: Bool) {
        latestVersionItem.title = "最新バージョン  \(latest)"
        updateItem.isHidden = candidate == nil
        updateItem.isEnabled = canInstall && candidate != nil
        if let candidate { updateItem.title = "\(candidate) に更新して再起動" }
    }

    // MARK: - Rendering

    func renderPermissions(_ statuses: [PermissionKind: PermissionStatus]) {
        for kind in PermissionKind.allCases {
            guard let item = permissionItems[kind], let status = statuses[kind] else { continue }
            let granted = status == .granted
            let title = "● \(Self.label(for: kind)): \(granted ? "許可済み" : "未許可 (クリックで設定)")"
            item.attributedString(color: granted ? .systemGreen : .systemRed, title: title)
        }
    }

    func renderStatus(_ view: StatusViewModel, cleanupMode: CleanupMode, speechModel: SpeechModel, incrementalEnabled: Bool, dockVisible: Bool) {
        for (mode, item) in cleanupItems { item.state = mode == cleanupMode ? .on : .off }
        for (model, item) in speechModelItems { item.state = model == speechModel ? .on : .off }
        incrementalItem.state = incrementalEnabled ? .on : .off
        dockItem.state = dockVisible ? .on : .off

        stateItem.title = view.text
        if let button = statusItem.button {
            button.image = statusImage(for: view.icon, accessibilityDescription: "HoldToDictate " + view.text)
        }
    }

    /// Notifications are shown in the menu bar itself (title + menu line); this works for
    /// bundled and unbundled builds alike, unlike UNUserNotificationCenter.
    func showNotice(_ message: String) {
        notificationItem.title = "通知: \(message)"
        notificationItem.isHidden = false
        statusItem.button?.title = " ⚠︎"
        statusItem.button?.toolTip = message
        bannerClearTask?.cancel()
        bannerClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            self?.statusItem.button?.title = ""
            self?.statusItem.button?.toolTip = nil
        }
    }

    // MARK: - Actions

    func menuWillOpen(_ menu: NSMenu) {
        actions.menuWillOpen()
    }

    @objc private func permissionClicked(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let kind = PermissionKind(rawValue: raw) else { return }
        actions.permissionClicked(kind)
    }

    @objc private func cleanupModeSelected(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = CleanupMode(rawValue: raw) else { return }
        actions.cleanupModeSelected(mode)
    }

    @objc private func speechModelSelected(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let model = SpeechModel(rawValue: raw) else { return }
        actions.speechModelSelected(model)
    }

    @objc private func toggleIncremental() { actions.toggleIncremental() }
    @objc private func toggleDock() { actions.toggleDock() }
    @objc private func correctLastInput() { actions.correctLastInput() }
    @objc private func revealDictionary() { actions.revealDictionary() }
    @objc private func revealMetrics() { actions.revealMetrics() }
    @objc private func checkForUpdates() { actions.checkForUpdates?() }
    @objc private func installUpdate() { actions.installUpdate() }
    @objc private func quit() { actions.quit() }

    private static func label(for kind: PermissionKind) -> String {
        switch kind {
        case .microphone: return "マイク"
        case .accessibility: return "アクセシビリティ"
        case .inputMonitoring: return "入力監視"
        }
    }
}

private extension NSMenuItem {
    func attributedString(color: NSColor, title: String) {
        let text = NSMutableAttributedString(string: title)
        text.addAttribute(.foregroundColor, value: color, range: NSRange(location: 0, length: 1))
        attributedTitle = text
        self.title = title
    }
}
