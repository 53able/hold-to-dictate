import DictationCore
import AppKit
import UniformTypeIdentifiers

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
    private let minutesProtection = MinutesProtection(permitsSleepOnly: true)
    private let minutesJudge = MinutesJudge()
    private lazy var minutes = MinutesCoordinator(
        protection: minutesProtection,
        judge: { [minutesJudge] in try await minutesJudge.decide($0) },
        judgmentPrewarming: minutesJudge.setPrewarming
    )
    private lazy var minutesOverlay = MinutesOverlay()
    private var minutesTimer: Timer?
    private let minutesDialogs = MinutesRecoveryDialogs()
    private var lastMinutesDeliveryProblem: String?
    private var lastMinutesStopReason: MinutesCoordinator.StopReason?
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
    private lazy var updateSource: GitHubUpdateSource? = {
        guard let encoded = Bundle.main.object(forInfoDictionaryKey: "UpdatePublicKey") as? String,
              let key = Data(base64Encoded: encoded),
              let identifier = Bundle.main.bundleIdentifier,
              let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        else { return nil }
        return GitHubUpdateSource(publicKey: key, bundleIdentifier: identifier, currentVersion: version)
    }()
    private var updateCandidate: GitHubUpdateSource.Candidate?
    private var updateTimer: Timer?
    private lazy var updateStatus = UpdateStatus(defaults: settings.defaults, isAvailable: updateSource != nil)
    private var installingUpdate = false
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
        minutes.allowsDelivery = { [weak self] in self?.pipeline.state == .idle }
        minutes.onChange = { [weak self] _ in self?.refreshMinutes() }
        minutesOverlay.onResponse = { [weak self] response, warning in
            self?.minutes.respond(response, to: warning)
        }
        refreshMinutes()
        renderVersions()
        refreshAll()
        startPermissionPolling()
        if updateSource != nil {
            checkForUpdates(.automatic)
            updateTimer = Timer.scheduledTimer(withTimeInterval: 86_400, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.checkForUpdates(.automatic) }
            }
        }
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
        minutesTimer?.invalidate()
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
            checkForUpdates: updateSource == nil ? nil : { [weak self] in self?.checkForUpdates(.manual) },
            installUpdate: { [weak self] in self?.installUpdate() },
            quit: { NSApplication.shared.terminate(nil) },
            menuWillOpen: { [weak self] in self?.menuWillOpen() },
            toggleMinutes: { [weak self] in self?.toggleMinutesFromMenu() },
            toggleMinutesOverlay: { [weak self] in self?.toggleMinutesOverlay() },
            setMinutesSilence: { [weak self] in self?.setMinutesSilence($0) },
            setMinutesShortcut: { [weak self] in self?.setMinutesShortcut($0) },
            recoverMinutes: { [weak self] in self?.recoverMinutes() }
        )
    }

    private func renderVersions() {
        menuBar.renderVersions(
            latest: updateStatus.versionText,
            candidate: updateCandidate?.manifest.version,
            canInstall: !updateStatus.isChecking && !installingUpdate
        )
    }

    private func checkForUpdates(_ trigger: UpdateStatus.Trigger) {
        guard let updateSource, !installingUpdate, updateStatus.begin(trigger) else { return }
        renderVersions()
        Task {
            let notice: String?
            do {
                let result = try await updateSource.check()
                updateCandidate = result.candidate
                notice = updateStatus.succeeded(
                    version: result.version,
                    installed: updateSource.currentVersion,
                    canInstall: result.candidate != nil,
                    requiresNewerOS: result.requiresNewerOS
                )
            } catch {
                updateCandidate = nil
                notice = updateStatus.failed()
            }
            renderVersions()
            if let notice { showNotice(notice) }
        }
    }

    private func installUpdate() {
        guard let updateSource, let candidate = updateCandidate, !installingUpdate, !updateStatus.isChecking else { return }
        guard pipeline.state == .idle, !minutes.snapshot.isRecording, !minutes.snapshot.isFinishing else {
            showNotice("音声入力の処理が完了してから更新してください")
            return
        }
        guard !minutes.snapshot.hasRetainedContent else {
            showNotice("議事録の回収を終えてから更新してください")
            return
        }
        installingUpdate = true
        renderVersions()
        showNotice("アップデートを準備しています…")
        Task {
            defer {
                installingUpdate = false
                renderVersions()
            }
            let result: GitHubUpdateSource.CheckResult
            do {
                result = try await updateSource.check()
            } catch {
                updateCandidate = nil
                _ = updateStatus.failed()
                showNotice("アップデートを確認できませんでした")
                return
            }
            _ = updateStatus.succeeded(
                version: result.version,
                installed: updateSource.currentVersion,
                canInstall: result.candidate != nil,
                requiresNewerOS: result.requiresNewerOS
            )
            guard let current = result.candidate, current.envelope == candidate.envelope else {
                updateCandidate = nil
                showNotice("更新内容が変わりました。アップデートを確認してください")
                return
            }
            do {
                let (download, response) = try await URLSession.shared.download(from: candidate.manifest.downloadURL)
                defer { try? FileManager.default.removeItem(at: download) }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.url?.scheme == "https" else { throw GitHubUpdateSource.FetchError.unexpectedResponse }
                let manifestFile = download.appendingPathExtension("manifest")
                try candidate.envelope.write(to: manifestFile, options: .atomic)
                defer { try? FileManager.default.removeItem(at: manifestFile) }
                guard !minutes.snapshot.hasRetainedContent else {
                    showNotice("議事録の回収を終えてから更新してください")
                    return
                }
                let helper = Process()
                helper.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/HoldToDictateUpdate")
                helper.arguments = [String(ProcessInfo.processInfo.processIdentifier), manifestFile.path, download.path]
                let readiness = Pipe()
                helper.standardOutput = readiness
                let reader = readiness.fileHandleForReading
                reader.readabilityHandler = { file in
                    let data = file.availableData
                    file.readabilityHandler = nil
                    guard data == Data("ready\n".utf8) else { return }
                    Task { @MainActor in NSApplication.shared.terminate(nil) }
                }
                defer { reader.readabilityHandler = nil }
                let status: Int32 = try await withCheckedThrowingContinuation { continuation in
                    helper.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                    do { try helper.run() }
                    catch { continuation.resume(throwing: error) }
                }
                if status != 0 { showNotice("アップデートに失敗しました。もう一度お試しください") }
            } catch {
                showNotice("アップデートに失敗しました。もう一度お試しください")
            }
        }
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
        refreshMinutes()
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
        if installingUpdate { return "アップデートが完了するまでお待ちください" }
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
        checkForUpdates(.menu)
        dictionary.reload()  // picks up hand edits of the dictionary file
        refreshAll()
        tryStartHotkey()
    }

    private var minutesMode: MinutesConfirmation.Mode {
        settings.minutesConfirmationMode
    }

    private func toggleMinutesFromMenu() {
        let snapshot = minutes.snapshot
        if snapshot.isRecording {
            minutes.stop()
            return
        }
        if let reason = minutesUnavailableReason {
            showNotice(reason)
            return
        }
        if let reason = microphoneBlocker() {
            showNotice(reason)
            return
        }
        // The dialog below takes focus, so capture the editor first.
        let destination = MinutesDestination.captureFrontmost()
        var showedDialog = false
        guard minutesDialogs.confirmScreenLockNotice(present: { alert in
            showedDialog = true
            NSApp.activate()
            return alert.runModal()
        }) else {
            if showedDialog { destination?.reactivateOwner() }
            return
        }
        // Other input or protection can change while the modal event loop is running.
        if let reason = minutesUnavailableReason ?? microphoneBlocker() {
            showNotice(reason)
            return
        }
        do {
            // The selected adapter exposes timed or streaming recognition.
            // The whole-clip dictionary wrapper only exposes Transcriber.
            try minutes.start(destination: destination, mode: minutesMode, transcriber: transcriber,
                              language: "ja")
            if showedDialog { destination?.reactivateOwner() }
            if destination == nil {
                showNotice(permissions.status(.accessibility) == .granted
                    ? "入力欄を特定できないため自動入力しません。文章は「アプリ内議事録を確認…」からコピーできます"
                    : "アクセシビリティが未許可のため自動入力しません。文章は「アプリ内議事録を確認…」からコピーできます")
            }
        } catch {
            showNotice((error as? LocalizedError)?.errorDescription ?? "議事録を開始できませんでした")
        }
    }

    private var minutesUnavailableReason: String? {
        let snapshot = minutes.snapshot
        if !snapshot.allowsRecording { return "Macがスリープから復帰してから開始してください" }
        if snapshot.isFinishing { return "議事録を終了しています…" }
        if snapshot.undeliveredCount > 0, let name = snapshot.destinationName {
            return "\(name)の入力欄に戻ると残り\(snapshot.undeliveredCount)件を入力します。入力されない場合はコピーし、議事録を破棄してください"
        }
        if snapshot.hasRecovery, let problem = minutesDeliveryProblem(for: snapshot) { return problem }
        if snapshot.hasRecovery { return "開始前に前回の議事録を確認し、必要な内容を保存してから破棄してください" }
        if settings.minutesOverlay && !minutesJudge.isAvailable {
            return "端末内AIを利用できません。議事録設定でオーバーレイをオフにすると無音設定で開始できます"
        }
        if pipeline.state != .idle { return "音声入力が完了してから開始してください" }
        return nil
    }

    private func minutesDeliveryProblem(for snapshot: MinutesCoordinator.Snapshot) -> String? {
        if snapshot.abandonedCount > 0 {
            return "自動入力が終了し、\(snapshot.abandonedCount)件が未入力です。「アプリ内議事録を確認…」からコピーできます"
        }
        if snapshot.hasUnverifiedDelivery {
            return "エディタへの反映を確認できない文があります。「アプリ内議事録を確認…」で照合してください"
        }
        return nil
    }

    private func refreshMinutes() {
        guard menuBar != nil else { return }
        let snapshot = minutes.snapshot
        if !snapshot.allowsRecording { minutesDialogs.invalidate() }
        if snapshot.isRecording { lastMinutesStopReason = nil }
        var stopNotice: String?
        if snapshot.allowsRecording, !snapshot.isFinishing,
           let reason = snapshot.stopReason, reason != lastMinutesStopReason {
            lastMinutesStopReason = reason
            let message: String
            switch reason {
            case .manual: message = "議事録を停止しました"
            case .inactivity: message = "発話がなかったため議事録を停止しました"
            case .duration: message = "継続確認に応答がなかったため議事録を停止しました"
            case .protection: message = "画面ロックまたはスリープにより議事録を停止しました"
            case .capacity: message = "処理待ちの上限に達したため議事録を停止しました"
            case .recoveryCapacity: message = "未認識音声の保存上限に達したため議事録を停止しました。停止後に音声を回収できます"
            case .recognition: message = "認識を続けられなかったため議事録を停止しました"
            }
            if snapshot.stopFailure == .captureFailed {
                stopNotice = "マイクの入力が途絶えたため議事録を停止しました。収録済みの内容は回収できます"
            } else if snapshot.stopFailure != nil, reason == .manual || reason == .inactivity || reason == .duration {
                stopNotice = message + "。最後まで音声を認識できませんでした。未認識の音声は回収できます"
            } else if snapshot.judgmentFailed {
                stopNotice = message + "。文章の確定に失敗しました。下書きを回収できます"
            } else if snapshot.draft != nil {
                stopNotice = message + "。確定しなかった下書きは自動入力していません。「アプリ内議事録を確認…」から回収できます"
            } else if snapshot.undeliveredCount > 0 {
                stopNotice = message + "。残り\(snapshot.undeliveredCount)件は元の入力欄にいる間に入力します"
            } else {
                stopNotice = message
            }
        }
        // Delivery can also fail after the stop notice, while held text waits for the editor.
        let problem = minutesDeliveryProblem(for: snapshot)
        let newProblem = snapshot.allowsRecording && !snapshot.isRecording && !snapshot.isFinishing
            && problem != lastMinutesDeliveryProblem ? problem : nil
        if snapshot.allowsRecording, !snapshot.isRecording, !snapshot.isFinishing {
            lastMinutesDeliveryProblem = problem
        } else if snapshot.isRecording {
            lastMinutesDeliveryProblem = nil
        }
        let notice = [stopNotice, newProblem].compactMap { $0 }.joined(separator: "。")
        if !notice.isEmpty { showNotice(notice) }
        let elapsed = snapshot.startedAt.map { startedAt in
            let seconds = max(0, Int(startedAt.duration(to: .now).components.seconds))
            return String(format: "%02d:%02d", seconds / 60, seconds % 60)
        }
        let notes = [
            snapshot.activityMonitoringDegraded ? "発話検出を利用できないため、5分間の無発話による自動停止は無効です" : nil,
            snapshot.hasUnrecognizedAudio ? "未認識の音声があります。停止後に回収できます" : nil,
            minutesDeliveryProblem(for: snapshot)
        ].compactMap { $0 }
        let activityNote = notes.isEmpty ? nil : notes.joined(separator: "・")
        let recovery = minutesRecoveryDisplay(for: snapshot)
        let delivery: String
        if snapshot.undeliveredCount > 0 {
            delivery = "入力待ち \(snapshot.undeliveredCount)件"
        } else if let name = snapshot.destinationName {
            delivery = "→ \(name)" + (snapshot.hasUnverifiedDelivery ? "（反映未確認）" : "")
        } else {
            delivery = "自動入力なし"
        }
        menuBar.renderMinutes(recording: snapshot.isRecording, elapsed: snapshot.isRecording ? elapsed : nil,
                              delivery: snapshot.isRecording || snapshot.undeliveredCount > 0 ? delivery : nil,
                              reason: snapshot.isRecording ? activityNote : minutesUnavailableReason,
                              recovery: recovery?.isVisible == true ? recovery : nil, settings: settings)

        if snapshot.allowsRecording, snapshot.isRecording {
            let result: String
            if snapshot.judgmentFailed {
                result = "文章の確定に失敗"
            } else if snapshot.draft != nil {
                result = "続き待ち・確定 \(snapshot.pendingCount)件"
            } else if snapshot.pendingCount > 0 {
                result = "記録済み \(snapshot.pendingCount)件"
            } else {
                result = "録音中"
            }
            let label = [result, delivery, elapsed].compactMap { $0 }.joined(separator: "  •  ")
            minutesOverlay.render(status: label, draft: snapshot.draft, activityNote: activityNote,
                                  warning: snapshot.warning,
                                  showPreview: settings.minutesOverlay)
        } else {
            minutesOverlay.hide()
        }

        if snapshot.isRecording, minutesTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshMinutes() }
            }
            RunLoop.main.add(timer, forMode: .common)
            minutesTimer = timer
        } else if !snapshot.isRecording {
            minutesTimer?.invalidate()
            minutesTimer = nil
        }

        hotkey.minutesShortcut = settings.minutesShortcut
        hotkey.onMinutesToggle = (snapshot.allowsRecording || snapshot.isRecording) ? { [weak self] in
            guard let self else { return }
            self.toggleMinutesFromMenu()
        } : nil
    }

    private func toggleMinutesOverlay() {
        if !settings.minutesOverlay && !minutesJudge.isAvailable {
            showNotice("文脈判定には端末内AIが必要です。オーバーレイはオフのままです")
            return
        }
        settings.minutesOverlay.toggle()
        minutes.setMode(minutesMode)
        refreshMinutes()
    }

    private func setMinutesSilence(_ settingsValue: MinutesSilenceSettings) {
        guard !settings.minutesOverlay else { return }
        settings.minutesSilence = settingsValue
        minutes.setMode(minutesMode)
        refreshMinutes()
    }

    private func setMinutesShortcut(_ shortcut: MinutesShortcut) {
        settings.minutesShortcut = shortcut
        refreshMinutes()
    }

    private func minutesRecoveryDisplay(for snapshot: MinutesCoordinator.Snapshot) -> MinutesRecoveryDisplay? {
        guard snapshot.allowsRecording else { return nil }
        let recovery = snapshot.hasRecovery && !snapshot.isRecording && !snapshot.isFinishing
            ? minutes.recovery() : nil
        return MinutesRecoveryDisplay(confirmedCount: snapshot.pendingCount, hasDraft: snapshot.draft != nil,
                                      hasAudio: snapshot.hasUnrecognizedAudio || recovery?.audio.isEmpty == false,
                                      audioCount: recovery?.audio.count, canRecover: recovery != nil,
                                      canRetry: minutes.canRetryJudgment)
    }

    private func recoverMinutes() {
        let snapshot = minutes.snapshot
        guard let display = minutesRecoveryDisplay(for: snapshot), display.isVisible,
              let interaction = minutesDialogs.begin() else { return }
        defer { minutesDialogs.end(interaction) }

        let confirmed = minutes.confirmedMinutes
        let draft = snapshot.draft
        let alert = NSAlert()
        alert.messageText = "アプリ内議事録"
        alert.informativeText = display.summary
        if snapshot.judgmentFailed {
            alert.informativeText += "\n文脈判定に失敗しました。下書きは保持されています。"
            if snapshot.isRecording && !display.canRetry {
                alert.informativeText += "\nAIの応答が終了してから、議事録を開き直すと再判定できます。"
            }
        } else if !display.canRecover && (display.hasDraft || display.hasAudio) {
            alert.informativeText += "\n下書きと未認識音声は停止後に回収できます。"
        }
        let transcriptView: NSTextView?
        if let confirmed {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 380, height: 160))
            scroll.hasVerticalScroller = true
            let text = NSTextView(frame: scroll.bounds)
            text.string = confirmed
            text.isEditable = false
            text.isSelectable = false
            scroll.documentView = text
            alert.accessoryView = scroll
            transcriptView = text
        } else {
            transcriptView = nil
        }
        alert.addButton(withTitle: "戻る")
        for action in display.actions { alert.addButton(withTitle: action.title) }
        guard let response = minutesDialogs.run(alert.window, for: interaction, clear: {
            transcriptView?.string = ""
        }, present: alert.runModal),
              let action = display.action(for: response), minutesRecoveryAuthorized(interaction) else { return }
        switch action {
        case .copyConfirmed:
            guard let confirmed, display.canCopyConfirmed(confirmed, current: minutes.confirmedMinutes) else {
                showNotice("確定文が更新されました。議事録を開き直してください")
                return
            }
            if copyMinutesText(confirmed, label: "確定文", interaction: interaction) {
                minutes.confirmedMinutesCopied(confirmed)
            }
        case .copyDraft:
            guard let draft, minutes.recovery()?.draft == draft else { return }
            copyMinutesText(draft, label: "下書き", interaction: interaction)
        case .saveAudio:
            saveMinutesAudio(interaction)
        case .retryJudgment:
            minutes.retryJudgment()
        case .discard:
            confirmDiscardMinutes(interaction)
        }
    }

    private func minutesRecoveryAuthorized(_ interaction: UUID) -> Bool {
        minutesProtection.state.allowsRecording && minutesDialogs.isCurrent(interaction)
    }

    @discardableResult
    private func copyMinutesText(_ text: String, label: String, interaction: UUID) -> Bool {
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string), minutesRecoveryAuthorized(interaction) else { return false }
        let board = NSPasteboard.general
        board.clearContents()
        let copied = board.writeObjects([item])
        showNotice(copied ? "\(label)をコピーしました" : "\(label)をコピーできませんでした。議事録から再試行できます")
        return copied
    }

    private func saveMinutesAudio(_ interaction: UUID) {
        guard minutesRecoveryAuthorized(interaction) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.nameFieldStringValue = "議事録の未認識音声.wav"
        guard minutesDialogs.run(panel, for: interaction, present: panel.runModal) == .OK,
              minutesRecoveryAuthorized(interaction), let url = panel.url,
              let recovery = minutes.recovery(), !recovery.audio.isEmpty else { return }
        do {
            try MinutesAudioExport.write(recovery.audio.map(\.clip), to: url) {
                self.minutesRecoveryAuthorized(interaction)
            }
            showNotice("未認識の音声を保存しました")
        } catch {
            guard minutesRecoveryAuthorized(interaction) else { return }
            showNotice("音声を保存できませんでした。回収画面から再試行できます")
        }
    }

    private func confirmDiscardMinutes(_ interaction: UUID) {
        guard minutesRecoveryAuthorized(interaction) else { return }
        let alert = NSAlert()
        alert.messageText = "アプリ内の議事録を破棄しますか？"
        alert.informativeText = "アプリ内に残っている確定文、下書き、未認識音声が失われます。"
        alert.addButton(withTitle: "戻る")
        alert.addButton(withTitle: "破棄")
        if minutesDialogs.run(alert.window, for: interaction, present: alert.runModal) == .alertSecondButtonReturn,
           minutesRecoveryAuthorized(interaction) {
            _ = minutes.discardRecovery()
        }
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
