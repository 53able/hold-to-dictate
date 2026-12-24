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
        var toggleMinutes: () -> Void
        var toggleMinutesOverlay: () -> Void
        var setMinutesSilence: (MinutesSilenceSettings) -> Void
        var setMinutesShortcut: (MinutesShortcut) -> Void
        var recoverMinutes: () -> Void
    }

    private let actions: Actions
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let latestVersionItem = NSMenuItem()
    private let updateItem = NSMenuItem()
    private let stateItem = NSMenuItem()
    private let notificationItem = NSMenuItem()
    private let minutesItem = NSMenuItem()
    private let minutesReason = NSMenuItem()
    private let recoveryItem = NSMenuItem()
    private let minutesSettings = MinutesSettingsMenu()
    private var recordingTitle = ""
    /// Where minutes are being entered, or how many entries still wait after recording stops.
    private var deliveryTitle = ""
    /// Explains the warning mark beside the recording time.
    private var recordingToolTip: String?
    private var statusView: StatusViewModel?
    private var renderedIcon: StatusIcon?
    private var noticeVisible = false
    private var cleanupItems: [CleanupMode: NSMenuItem] = [:]
    private var speechModelItems: [SpeechModel: NSMenuItem] = [:]
    private let incrementalItem = NSMenuItem()
    private let dockItem = NSMenuItem()
    private var permissionItems: [PermissionKind: NSMenuItem] = [:]
    private var bannerClearTask: Task<Void, Never>?

    init(actions: Actions, installedVersion: String, statusItem: NSStatusItem? = nil) {
        self.actions = actions
        self.statusItem = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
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

        minutesItem.target = self
        minutesItem.action = #selector(toggleMinutes)
        menu.addItem(minutesItem)
        minutesReason.isEnabled = false
        menu.addItem(minutesReason)
        recoveryItem.title = "アプリ内議事録を確認…"
        recoveryItem.target = self
        recoveryItem.action = #selector(recoverMinutes)
        recoveryItem.isHidden = true
        menu.addItem(recoveryItem)
        let minutesSettingsItem = NSMenuItem(title: "議事録設定", action: nil, keyEquivalent: "")
        minutesSettingsItem.submenu = minutesSettings.menu
        minutesSettings.onOverlay = actions.toggleMinutesOverlay
        minutesSettings.onSilence = actions.setMinutesSilence
        minutesSettings.onShortcut = actions.setMinutesShortcut
        menu.addItem(minutesSettingsItem)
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

    func renderMinutes(
        recording: Bool,
        elapsed: String?,
        delivery: String?,
        reason: String?,
        recovery: MinutesRecoveryDisplay?,
        settings: AppSettings
    ) {
        minutesItem.title = (recording ? "議事録を停止" : "議事録を開始") + "   " + settings.minutesShortcut.title
        minutesItem.state = recording ? .on : .off
        minutesItem.isEnabled = recording || reason == nil
        minutesReason.title = reason ?? ""
        minutesReason.isHidden = reason == nil
        recoveryItem.title = recovery.map { "アプリ内議事録を確認…（\($0.summary)）" } ?? "アプリ内議事録を確認…"
        recoveryItem.isHidden = recovery == nil
        recoveryItem.isEnabled = recovery != nil
        recordingTitle = recording ? " ● 録音中 " + (elapsed ?? "00:00")
            + (reason == nil ? "" : " ⚠︎") : ""
        deliveryTitle = delivery.map { " " + $0 } ?? ""
        recordingToolTip = recording ? reason : nil
        if !noticeVisible { statusItem.button?.toolTip = recordingToolTip }
        renderButtonTitle()
        minutesSettings.render(overlayEnabled: settings.minutesOverlay, silence: settings.minutesSilence,
                               shortcut: settings.minutesShortcut)
    }

    private func renderButtonTitle() {
        guard let button = statusItem.button else { return }
        button.imagePosition = .imageLeft
        button.title = recordingTitle + deliveryTitle + (noticeVisible ? " ⚠︎" : "")
        guard let icon = recordingTitle.isEmpty ? statusView?.icon : .recording else { return }
        let description = "HoldToDictate " + (recordingTitle.isEmpty ? statusView?.text ?? "" : "議事録を録音中")
        if renderedIcon != icon || button.image?.accessibilityDescription != description {
            button.image = statusImage(for: icon, accessibilityDescription: description)
            renderedIcon = icon
        }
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
        statusView = view
        renderButtonTitle()
    }

    /// Notifications are shown in the menu bar itself (title + menu line); this works for
    /// bundled and unbundled builds alike, unlike UNUserNotificationCenter.
    func showNotice(_ message: String) {
        notificationItem.title = "通知: \(message)"
        notificationItem.isHidden = false
        noticeVisible = true
        renderButtonTitle()
        statusItem.button?.toolTip = message
        bannerClearTask?.cancel()
        bannerClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            self?.noticeVisible = false
            self?.renderButtonTitle()
            self?.statusItem.button?.toolTip = self?.recordingToolTip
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
    @objc private func toggleMinutes() { actions.toggleMinutes() }
    @objc private func recoverMinutes() { actions.recoverMinutes() }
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

/// Text-free status for the menu, with recovery actions enabled only after the run finishes.
struct MinutesRecoveryDisplay {
    enum Action: Equatable {
        case copyConfirmed, copyDraft, saveAudio, retryJudgment, discard

        var title: String {
            switch self {
            case .copyConfirmed: return "確定文をコピー"
            case .copyDraft: return "下書きをコピー"
            case .saveAudio: return "未認識音声を保存…"
            case .retryJudgment: return "再判定"
            case .discard: return "議事録を破棄…"
            }
        }
    }

    let confirmedCount: Int
    let hasDraft: Bool
    let hasAudio: Bool
    let audioCount: Int?
    let canRecover: Bool
    let canRetry: Bool

    var summary: String {
        var text = "確定 \(confirmedCount)件・下書き \(hasDraft ? 1 : 0)件"
        if let audioCount {
            text += "・未認識音声 \(audioCount)区間"
        } else if hasAudio {
            text += "・未認識音声あり"
        }
        return text
    }

    var isVisible: Bool { confirmedCount > 0 || hasDraft || hasAudio || canRetry }

    var actions: [Action] {
        var actions: [Action] = []
        if confirmedCount > 0 { actions.append(.copyConfirmed) }
        if canRecover && hasDraft { actions.append(.copyDraft) }
        if canRecover && hasAudio { actions.append(.saveAudio) }
        if canRetry { actions.append(.retryJudgment) }
        if canRecover && isVisible { actions.append(.discard) }
        return actions
    }

    func canCopyConfirmed(_ displayed: String, current: String?) -> Bool {
        confirmedCount > 0 && !displayed.isEmpty && current?.utf8.starts(with: displayed.utf8) == true
    }

    func action(for response: NSApplication.ModalResponse) -> Action? {
        let index = response.rawValue - NSApplication.ModalResponse.alertSecondButtonReturn.rawValue
        let available = actions
        return available.indices.contains(index) ? available[index] : nil
    }
}
