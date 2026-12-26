import AppKit
import DictationCore
import UniformTypeIdentifiers

/// The menu, overlay and recovery dialogs of the minutes use case.
@MainActor
final class MinutesController {
    private let menuBar: MenuBarController
    private let settings: AppSettings
    private let hotkey: HotkeyMonitor
    private let permissions: PermissionManager
    private let isDictationIdle: () -> Bool
    private let microphoneBlocker: () -> String?
    private let transcriber: () -> Transcriber
    private let showNotice: (String) -> Void
    private let minutesProtection = MinutesProtection(permitsSleepOnly: true)
    private let minutesJudge = MinutesJudge()
    private let minutes: MinutesCoordinator
    private let minutesOverlay = MinutesOverlay()
    private var minutesTimer: Timer?
    private let minutesDialogs = MinutesRecoveryDialogs()
    private var lastMinutesDeliveryProblem: String?
    private var lastMinutesStopReason: MinutesCoordinator.StopReason?

    var snapshot: MinutesCoordinator.Snapshot { minutes.snapshot }

    /// The step before the dictionary. It drops fillers while the setting allows it.
    nonisolated static func fillerRemoval(_ isEnabled: @escaping () -> Bool) -> MinutesConfirmation.Transform {
        { isEnabled() ? $0.map(RuleCleaner.removingFillers) : $0 }
    }

    init(menuBar: MenuBarController, settings: AppSettings, hotkey: HotkeyMonitor, permissions: PermissionManager,
         isDictationIdle: @escaping () -> Bool, microphoneBlocker: @escaping () -> String?,
         transcriber: @escaping () -> Transcriber, prepare: @escaping MinutesConfirmation.Transform,
         transform: @escaping MinutesConfirmation.Transform,
         notify: @escaping (String) -> Void) {
        self.menuBar = menuBar
        self.settings = settings
        self.hotkey = hotkey
        self.permissions = permissions
        self.isDictationIdle = isDictationIdle
        self.microphoneBlocker = microphoneBlocker
        self.transcriber = transcriber
        showNotice = notify
        minutes = MinutesCoordinator(
            protection: minutesProtection,
            judge: { [minutesJudge] in try await minutesJudge.decide($0) },
            judgmentPrewarming: minutesJudge.setPrewarming,
            prepare: prepare,
            transform: transform
        )
        minutes.allowsDelivery = isDictationIdle
        minutes.onChange = { [weak self] _ in self?.refresh() }
        minutesOverlay.onResponse = { [weak self] response, warning in
            self?.minutes.respond(response, to: warning)
        }
    }

    func stopTimer() {
        minutesTimer?.invalidate()
    }

    private var minutesMode: MinutesConfirmation.Mode {
        settings.minutesConfirmationMode
    }

    func toggleFromMenu() {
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
            try minutes.start(destination: destination, mode: minutesMode, transcriber: transcriber(),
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
        if !isDictationIdle() { return "音声入力が完了してから開始してください" }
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

    func refresh() {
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
                MainActor.assumeIsolated { self?.refresh() }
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
            self.toggleFromMenu()
        } : nil
    }

    func toggleOverlay() {
        settings.minutesOverlay.toggle()
        minutes.setMode(minutesMode)
        refresh()
    }

    func setSilence(_ settingsValue: MinutesSilenceSettings) {
        guard !settings.minutesOverlay else { return }
        settings.minutesSilence = settingsValue
        minutes.setMode(minutesMode)
        refresh()
    }

    func setShortcut(_ shortcut: MinutesShortcut) {
        settings.minutesShortcut = shortcut
        refresh()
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

    /// Large enough to read several paragraphs. The text stays unselectable: a copy has to go
    /// through the button, which records what was copied.
    static func transcriptScrollView(_ confirmed: String) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 560, height: 360))
        scroll.hasVerticalScroller = true
        let text = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        text.autoresizingMask = [.width]
        text.font = .systemFont(ofSize: NSFont.systemFontSize)
        text.textContainerInset = NSSize(width: 6, height: 6)
        text.string = confirmed
        text.isEditable = false
        text.isSelectable = false
        scroll.documentView = text
        return scroll
    }

    func recover() {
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
            let scroll = Self.transcriptScrollView(confirmed)
            alert.accessoryView = scroll
            transcriptView = scroll.documentView as? NSTextView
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
}
