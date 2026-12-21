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

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let permissions = PermissionManager()
    private let hotkey = HotkeyMonitor()
    private let transcriber = WhisperKitTranscriber(model: SpeechModel.load().whisperKitName)
    private let dictionary = UserDictionary()
    private let metricsURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/VoiceInput/metrics.jsonl")

    private var pipeline: DictationPipeline!
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let stateItem = NSMenuItem()
    private let notificationItem = NSMenuItem()
    private var cleanupItems: [CleanupMode: NSMenuItem] = [:]
    private var cleanupMode = CleanupMode.load()
    /// The model chosen in the menu; `transcriber` was created with the one stored at launch.
    private var speechModel = SpeechModel.load()
    private let launchSpeechModel = SpeechModel.load()
    private var speechModelItems: [SpeechModel: NSMenuItem] = [:]
    private let incrementalItem = NSMenuItem()
    private static let incrementalKey = "incrementalEnabled"
    private var permissionItems: [PermissionKind: NSMenuItem] = [:]

    private var modelReady = false
    private var modelError: String?
    private var modelLoading = false
    private var hotkeyRunning = false
    private var hotkeyError: String?
    private var pollTimer: Timer?
    private var bannerClearTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        pipeline = DictationPipeline(
            recorder: Recorder(),
            transcriber: DictionaryTranscriber(base: transcriber, dictionary: dictionary),
            cleaner: DictionaryCleaner(base: cleanupMode.makeCleaner(), dictionary: dictionary),
            inserter: PasteInserter(),
            metrics: Metrics(fileURL: metricsURL),
            isCleanupEnabled: cleanupMode != .off,
            incrementalEnabled: UserDefaults.standard.object(forKey: Self.incrementalKey) as? Bool ?? true,
            cleanerTimeout: cleanupMode.pipelineTimeout,
            startBlocker: { [weak self] in self?.recordingBlocker() },
            notify: { [weak self] message in self?.showNotice(message) }
        )
        pipeline.onStateChange = { [weak self] _ in self?.refreshStatus() }

        hotkey.onEvent = { [weak self] event in
            guard let self else { return }
            // Loads the cleanup model early. Its warmth lasts only a few seconds (measured), so the
            // pipeline warms it again right before each transcription (`Cleaner.prepare`).
            if event == .pressed, let style = self.cleanupMode.cleanerStyle { LocalCleaner.prewarm(style: style) }
            self.pipeline.handle(event)
        }

        buildStatusItem()
        refreshAll()
        startPermissionPolling()
        if let style = cleanupMode.cleanerStyle { LocalCleaner.prewarm(style: style) }
        loadModel()
    }

    private func loadModel() {
        guard !modelLoading else { return }
        modelLoading = true
        modelError = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.transcriber.prepare()
                self.modelReady = true
            } catch {
                self.modelError = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                self.showNotice("モデルの読み込みに失敗しました: \(self.modelError ?? "")")
            }
            self.modelLoading = false
            self.refreshStatus()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshAll()
        tryStartHotkey()
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkey.stop()
    }

    // MARK: - Menu construction

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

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

        let modelParent = NSMenuItem(title: "音声認識モデル（次回起動時に反映）", action: nil, keyEquivalent: "")
        let modelMenu = NSMenu()
        for model in SpeechModel.allCases {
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
        let quit = NSMenuItem(title: "終了", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
    }

    // MARK: - Refresh

    private func refreshAll() {
        refreshPermissions()
        refreshStatus()
    }

    private func refreshPermissions() {
        for kind in PermissionKind.allCases {
            guard let item = permissionItems[kind] else { continue }
            let granted = permissions.status(kind) == .granted
            let title = "● \(Self.label(for: kind)): \(granted ? "許可済み" : "未許可 (クリックで設定)")"
            item.attributedString(color: granted ? .systemGreen : .systemRed, title: title)
        }
    }

    private func refreshStatus() {
        for (mode, item) in cleanupItems { item.state = mode == cleanupMode ? .on : .off }
        for (model, item) in speechModelItems { item.state = model == speechModel ? .on : .off }
        incrementalItem.state = pipeline.incrementalEnabled ? .on : .off

        let symbol: String
        var tint: NSColor?
        let text: String
        switch pipeline.state {
        case .recording:
            symbol = "mic.fill"; tint = .systemRed; text = "状態: 録音中"
        case .processing:
            symbol = "waveform"; text = "状態: 処理中"
        case .idle:
            symbol = "mic"
            if let modelError {
                text = "状態: モデル読み込み失敗 (\(modelError))"
            } else if !modelReady {
                text = "状態: モデル読み込み中"
            } else if !hotkeyRunning {
                text = "状態: ホットキー待機中 (権限を許可してください)"
            } else {
                text = "状態: 待機中 (Option+Space で録音)"
            }
        }
        stateItem.title = text
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "HoldToDictate")
            button.image?.isTemplate = true
            button.contentTintColor = tint
        }
    }

    // MARK: - Hotkey

    /// Runs for the app's lifetime: starts the hotkey once permissions are granted and notices
    /// when they are revoked afterwards.
    private func startPermissionPolling() {
        tryStartHotkey()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshPermissions()
                if self.hotkeyRunning {
                    self.stopHotkeyIfPermissionRevoked()
                } else {
                    self.tryStartHotkey()
                }
            }
        }
    }

    private func stopHotkeyIfPermissionRevoked() {
        guard permissions.status(.accessibility) != .granted
                || permissions.status(.inputMonitoring) != .granted else { return }
        hotkey.stop()
        hotkeyRunning = false
        // A key release can no longer arrive; do not leave the recorder running.
        pipeline.handle(.released)
        showNotice("アクセシビリティ/入力監視の権限が取り消されたため、ホットキーを停止しました")
        refreshStatus()
    }

    private func tryStartHotkey() {
        guard !hotkeyRunning,
              permissions.status(.accessibility) == .granted,
              permissions.status(.inputMonitoring) == .granted else { return }
        do {
            try hotkey.start()
            hotkeyRunning = true
            hotkeyError = nil
            refreshStatus()
        } catch {
            let message = (error as? HotkeyError)?.description ?? "\(error)"
            if hotkeyError != message {
                hotkeyError = message
                showNotice(message)
            }
        }
    }

    // MARK: - Recording gate / notices

    /// Reason recording cannot start, or nil: model not ready, or microphone permission missing.
    /// Requests the mic permission on first use.
    private func recordingBlocker() -> String? {
        if let modelError {
            loadModel()  // retry; the next press succeeds if it works this time
            return "モデルの読み込みに失敗しました。再読み込みします: \(modelError)"
        }
        guard modelReady else { return "モデル読み込み中です。完了までお待ちください" }
        switch permissions.status(.microphone) {
        case .granted:
            return nil
        case .notDetermined:
            Task { [weak self] in
                guard let self else { return }
                await self.permissions.request(.microphone)
                self.refreshPermissions()
            }
            return "マイクの使用を許可してから、もう一度押してください"
        case .denied:
            return "マイク権限がありません。システム設定で許可してください"
        }
    }

    /// Notifications are shown in the menu bar itself (title + menu line); this works for
    /// bundled and unbundled builds alike, unlike UNUserNotificationCenter.
    private func showNotice(_ message: String) {
        notificationItem.title = "通知: \(message)"
        notificationItem.isHidden = false
        statusItem?.button?.title = " ⚠︎"
        statusItem?.button?.toolTip = message
        bannerClearTask?.cancel()
        bannerClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            self?.statusItem?.button?.title = ""
            self?.statusItem?.button?.toolTip = nil
        }
    }

    // MARK: - Actions

    func menuWillOpen(_ menu: NSMenu) {
        dictionary.reload()  // picks up hand edits of the dictionary file
        refreshAll()
        tryStartHotkey()
    }

    @objc private func permissionClicked(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = PermissionKind(rawValue: raw),
              permissions.status(kind) != .granted else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.permissions.request(kind)
            if kind != .microphone || self.permissions.status(kind) == .denied {
                self.permissions.openSettings(kind)
            }
            self.refreshAll()
        }
    }

    @objc private func cleanupModeSelected(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = CleanupMode(rawValue: raw) else { return }
        cleanupMode = mode
        mode.save()
        pipeline.isCleanupEnabled = mode != .off
        pipeline.cleaner = DictionaryCleaner(base: mode.makeCleaner(), dictionary: dictionary)
        pipeline.cleanerTimeout = mode.pipelineTimeout
        if let style = mode.cleanerStyle { LocalCleaner.prewarm(style: style) }
        refreshStatus()
    }

    /// The model is loaded once at launch, so the choice is stored and applies after a restart.
    @objc private func speechModelSelected(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let model = SpeechModel(rawValue: raw) else { return }
        speechModel = model
        model.save()
        if model != launchSpeechModel {
            showNotice("音声認識モデルを変更しました。アプリを再起動すると反映されます")
        }
        refreshStatus()
    }

    /// Takes effect from the next recording; one already in progress keeps its mode.
    @objc private func toggleIncremental() {
        pipeline.incrementalEnabled.toggle()
        UserDefaults.standard.set(pipeline.incrementalEnabled, forKey: Self.incrementalKey)
        refreshStatus()
    }

    /// Lets the user fix the last inserted text; the changed fragments become dictionary entries.
    @objc private func correctLastInput() {
        // The modal alert would take focus while a dictation could still paste into it.
        guard pipeline.state == .idle else {
            showNotice("処理が終わってから訂正してください")
            return
        }
        guard !dictionary.isFileUnreadable else {
            showNotice("辞書ファイルを読み込めません。JSON を直してから登録してください")
            return
        }
        guard let original = pipeline.lastInsertedText else {
            showNotice("訂正できる直前の入力がありません")
            return
        }
        let alert = NSAlert()
        alert.messageText = "直前の入力を訂正"
        alert.informativeText = "正しい表記に直してください。変えた部分が辞書に登録され、次回から自動で置き換わります。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 440, height: 24))
        field.stringValue = original
        alert.accessoryView = field
        alert.addButton(withTitle: "登録")
        alert.addButton(withTitle: "キャンセル")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let corrected = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let pairs = UserDictionary.extractPairs(original: original, corrected: corrected)
        guard !pairs.isEmpty else {
            showNotice(corrected == original ? "変更がないので登録しませんでした" : "置き換えの形で登録できる変更がありませんでした")
            return
        }
        let added = dictionary.add(pairs)
        let summary = pairs.prefix(3).map { "\($0.wrong)→\($0.right)" }.joined(separator: "、")
        showNotice("辞書に\(added)件登録: \(summary)")
    }

    @objc private func revealDictionary() {
        dictionary.ensureFileExists()
        if FileManager.default.fileExists(atPath: dictionary.fileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([dictionary.fileURL])
        } else {
            NSWorkspace.shared.open(dictionary.fileURL.deletingLastPathComponent())
        }
    }

    @objc private func revealMetrics() {
        if FileManager.default.fileExists(atPath: metricsURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([metricsURL])
        } else {
            NSWorkspace.shared.open(metricsURL.deletingLastPathComponent())
        }
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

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
