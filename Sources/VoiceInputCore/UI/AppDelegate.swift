import DictationCore
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let permissions = PermissionManager()
    private let hotkey = HotkeyMonitor()
    private var transcriber: Transcriber
    private let dictionary = UserDictionary()
    private let metricsURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/VoiceInput/metrics.jsonl")

    private var pipeline: DictationPipeline!
    private var menuBar: MenuBarController!
    private let settings: AppSettings
    private var minutes: MinutesController!
    private var cleanupMode: CleanupMode
    /// The model chosen in the menu; `transcriber` is the one loaded (or loading) for it.
    private var speechModel: SpeechModel

    override init() {
        let settings = AppSettings()
        self.settings = settings
        self.cleanupMode = settings.cleanupMode
        let speechModel = SpeechModel.load()
        self.speechModel = speechModel
        self.transcriber = speechModel.makeTranscriber()
        super.init()
    }

    private var status = AppStatus()
    /// Bumped on every model switch, so a load started for an earlier recognizer is recognised as stale.
    private var modelGeneration = 0

    /// The current recognizer with the user dictionary applied to its output.
    private var dictionaryTranscriber: Transcriber {
        DictionaryTranscriber(base: transcriber, apply: { [dictionary] in dictionary.apply($0) })
    }
    private lazy var updates = UpdateController(
        defaults: settings.defaults,
        show: { [weak self] in self?.menuBar.renderVersions(latest: $0, candidate: $1, canInstall: $2) },
        isBusy: { [weak self] in
            guard let self else { return true }
            return self.pipeline.state != .idle || self.minutes.snapshot.isRecording || self.minutes.snapshot.isFinishing
        },
        hasRetainedMinutes: { [weak self] in self?.minutes.snapshot.hasRetainedContent ?? true },
        notify: { [weak self] in self?.showNotice($0) }
    )
    private var pollTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        pipeline = DictationPipeline(
            recorder: Recorder(),
            transcriber: dictionaryTranscriber,
            liveInput: transcriber as? LiveAudioInput,
            cleaner: DictionaryCleaner(base: cleanupMode.makeCleaner(), apply: { [dictionary] in dictionary.apply($0) }),
            inserter: PasteInserter(),
            metrics: Metrics(fileURL: metricsURL),
            isCleanupEnabled: cleanupMode != .off,
            incrementalEnabled: settings.incrementalEnabled,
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

        menuBar = MenuBarController(
            actions: makeMenuActions(),
            installedVersion: UpdateStatus.installedVersion(info: Bundle.main.infoDictionary ?? [:])
        )
        minutes = MinutesController(
            menuBar: menuBar, settings: settings, hotkey: hotkey, permissions: permissions,
            isDictationIdle: { [weak self] in self?.pipeline.state == .idle },
            microphoneBlocker: { [weak self] in self?.microphoneBlocker() },
            transcriber: { [unowned self] in self.transcriber },
            // The cleanup mode of dictation also decides whether minutes drop fillers.
            transform: MinutesController.textTransform(
                removesFillers: { [settings] in settings.cleanupMode != .off },
                dictionary: { [dictionary] in dictionary.apply(parts: $0) }),
            notify: { [weak self] in self?.showNotice($0) }
        )
        minutes.refresh()
        updates.renderVersions()
        refreshAll()
        startPermissionPolling()
        updates.start()
        if let style = cleanupMode.cleanerStyle { LocalCleaner.prewarm(style: style) }
        loadModel()
    }

    private func loadModel() {
        guard status.modelLoadStarted() else { return }
        let generation = modelGeneration
        let loadingTranscriber = transcriber
        Task { [weak self] in
            guard let self else { return }
            do {
                try await loadingTranscriber.prepare()
                // The user may have switched models meanwhile (even away and back, which makes a
                // new recognizer of the same model); this result is then stale.
                guard self.modelGeneration == generation else { return }
                self.status.modelLoadSucceeded()
            } catch {
                guard self.modelGeneration == generation else { return }
                let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                self.status.modelLoadFailed(message)
                self.showNotice("モデルの読み込みに失敗しました: \(message)")
            }
            self.refreshStatus()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshAll()
        tryStartHotkey()
    }

    func applicationWillTerminate(_ notification: Notification) {
        minutes?.stopTimer()
        hotkey.stop()
        PasteInserter.restoreClipboardBeforeExit()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let snapshot = minutes.snapshot
        guard snapshot.isRecording || snapshot.isFinishing || snapshot.hasRetainedContent else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "アプリを終了しますか？"
        alert.informativeText = snapshot.isRecording || snapshot.isFinishing
            ? "議事録の録音・処理を終了します。アプリ内の確定文、下書き、未認識音声は失われます。"
            : "アプリ内に残っている確定文、下書き、未認識音声は失われます。"
        alert.addButton(withTitle: "戻る")
        alert.addButton(withTitle: "終了する")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    private func makeMenuActions() -> MenuBarController.Actions {
        MenuBarController.Actions(
            permissionClicked: { [weak self] in self?.permissionClicked($0) },
            cleanupModeSelected: { [weak self] in self?.cleanupModeSelected($0) },
            speechModelSelected: { [weak self] in self?.speechModelSelected($0) },
            toggleIncremental: { [weak self] in self?.toggleIncremental() },
            toggleDock: { [weak self] in self?.toggleDock() },
            correctLastInput: { [weak self] in self?.correctLastInput() },
            revealDictionary: { [weak self] in self?.revealDictionary() },
            revealMetrics: { [weak self] in self?.revealMetrics() },
            checkForUpdates: updates.isAvailable ? { [weak self] in self?.updates.check(.manual) } : nil,
            installUpdate: { [weak self] in self?.updates.install() },
            quit: { NSApplication.shared.terminate(nil) },
            menuWillOpen: { [weak self] in self?.menuWillOpen() },
            toggleMinutes: { [weak self] in self?.minutes.toggleFromMenu() },
            toggleMinutesOverlay: { [weak self] in self?.minutes.toggleOverlay() },
            setMinutesSilence: { [weak self] in self?.minutes.setSilence($0) },
            setMinutesShortcut: { [weak self] in self?.minutes.setShortcut($0) },
            recoverMinutes: { [weak self] in self?.minutes.recover() }
        )
    }

    // MARK: - Refresh

    private func refreshAll() {
        refreshPermissions()
        refreshStatus()
    }

    private func refreshPermissions() {
        var statuses: [PermissionKind: PermissionStatus] = [:]
        for kind in PermissionKind.allCases { statuses[kind] = permissions.status(kind) }
        menuBar.renderPermissions(statuses)
    }

    private func refreshStatus() {
        menuBar.renderStatus(
            StatusPresenter.present(state: pipeline.state, status: status, loadingHint: speechModel.loadingHint),
            cleanupMode: cleanupMode,
            speechModel: speechModel,
            incrementalEnabled: pipeline.incrementalEnabled,
            dockVisible: settings.dockVisible
        )
        minutes?.refresh()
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
                if self.status.hotkeyRunning {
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
        status.hotkeyStopped()
        // A key release can no longer arrive; do not leave the recorder running.
        pipeline.handle(.released)
        showNotice("アクセシビリティ/入力監視の権限が取り消されたため、ホットキーを停止しました")
        refreshStatus()
    }

    private func tryStartHotkey() {
        guard !status.hotkeyRunning,
              permissions.status(.accessibility) == .granted,
              permissions.status(.inputMonitoring) == .granted else { return }
        do {
            try hotkey.start()
            status.hotkeyStarted()
            refreshStatus()
        } catch {
            let message = (error as? HotkeyError)?.description ?? "\(error)"
            if status.hotkeyFailed(message) {
                showNotice(message)
            }
        }
    }

    // MARK: - Recording gate / notices

    /// Reason recording cannot start, or nil: model not ready, or microphone permission missing.
    /// Requests the mic permission on first use.
    private func recordingBlocker() -> String? {
        if minutes.snapshot.isRecording || minutes.snapshot.isFinishing {
            return "議事録が停止するまで音声入力を開始できません"
        }
        return microphoneBlocker()
    }

    private func microphoneBlocker() -> String? {
        if updates.isInstalling { return "アップデートが完了するまでお待ちください" }
        if let modelError = status.modelError {
            loadModel()  // retry; the next press succeeds if it works this time
            return "モデルの読み込みに失敗しました。再読み込みします: \(modelError)"
        }
        guard status.modelReady else { return "モデル読み込み中です。完了までお待ちください" }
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

    private func showNotice(_ message: String) {
        menuBar?.showNotice(message)
    }

    // MARK: - Menu actions

    private func menuWillOpen() {
        updates.check(.menu)
        dictionary.reload()  // picks up hand edits of the dictionary file
        refreshAll()
        tryStartHotkey()
    }

    private func permissionClicked(_ kind: PermissionKind) {
        guard permissions.status(kind) != .granted else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.permissions.request(kind)
            if kind != .microphone || self.permissions.status(kind) == .denied {
                self.permissions.openSettings(kind)
            }
            self.refreshAll()
        }
    }

    private func cleanupModeSelected(_ mode: CleanupMode) {
        cleanupMode = mode
        settings.cleanupMode = mode
        var dictationSettings = pipeline.settings
        dictationSettings.isCleanupEnabled = mode != .off
        dictationSettings.cleaner = DictionaryCleaner(base: mode.makeCleaner(), apply: { [dictionary] in dictionary.apply($0) })
        dictationSettings.cleanerTimeout = mode.pipelineTimeout
        pipeline.apply(dictationSettings)
        if let style = mode.cleanerStyle { LocalCleaner.prewarm(style: style) }
        refreshStatus()
    }

    /// Switches the recognizer right away. The new model loads in the background and recording is
    /// blocked until it is ready; a dictation already in progress finishes with the old one.
    private func speechModelSelected(_ model: SpeechModel) {
        guard model != speechModel else { return }
        speechModel = model
        model.save()
        transcriber = model.makeTranscriber()
        var dictationSettings = pipeline.settings
        dictationSettings.transcriber = dictionaryTranscriber
        dictationSettings.liveInput = transcriber as? LiveAudioInput
        pipeline.apply(dictationSettings)
        modelGeneration += 1
        status.modelSwitched()
        loadModel()
        refreshStatus()
    }

    private func toggleDock() {
        let newValue = !settings.dockVisible
        if applyDockPolicy(visible: newValue) {
            settings.dockVisible = newValue
            refreshStatus()
        } else {
            showNotice("Dock の表示を切り替えられませんでした")
        }
    }

    /// Takes effect from the next recording; one already in progress keeps its mode.
    private func toggleIncremental() {
        var dictationSettings = pipeline.settings
        dictationSettings.incrementalEnabled.toggle()
        pipeline.apply(dictationSettings)
        settings.incrementalEnabled = pipeline.incrementalEnabled
        refreshStatus()
    }

    /// Lets the user fix the last inserted text; the changed fragments become dictionary entries.
    private func correctLastInput() {
        // The modal alert would take focus while a dictation could still paste into it.
        guard pipeline.state == .idle else {
            showNotice("処理が終わってから訂正してください")
            return
        }
        let correction = CorrectionUseCase(
            isDictionaryUnreadable: { [dictionary] in dictionary.isFileUnreadable },
            add: { [dictionary] in dictionary.add($0) }
        )
        let original: String
        switch correction.begin(lastInsertedText: pipeline.lastInsertedText) {
        case .proceed(let text):
            original = text
        case .stop(let outcome):
            showNotice(Self.notice(for: outcome))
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

        showNotice(Self.notice(for: correction.submit(original: original, corrected: field.stringValue)))
    }

    private static func notice(for outcome: CorrectionUseCase.Outcome) -> String {
        switch outcome {
        case .dictionaryUnreadable: return "辞書ファイルを読み込めません。JSON を直してから登録してください"
        case .noPreviousInput: return "訂正できる直前の入力がありません"
        case .unchanged: return "変更がないので登録しませんでした"
        case .nothingReplaceable: return "置き換えの形で登録できる変更がありませんでした"
        case .registered(let added, let summary): return "辞書に\(added)件登録: \(summary)"
        }
    }

    private func revealDictionary() {
        dictionary.ensureFileExists()
        if FileManager.default.fileExists(atPath: dictionary.fileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([dictionary.fileURL])
        } else {
            NSWorkspace.shared.open(dictionary.fileURL.deletingLastPathComponent())
        }
    }

    private func revealMetrics() {
        if FileManager.default.fileExists(atPath: metricsURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([metricsURL])
        } else {
            NSWorkspace.shared.open(metricsURL.deletingLastPathComponent())
        }
    }
}
