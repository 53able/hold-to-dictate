import AppKit

/// Checks for, verifies and installs app updates.
@MainActor
final class UpdateController {
    private var updateStatus: UpdateStatus
    private let show: (_ latest: String, _ candidate: String?, _ canInstall: Bool) -> Void
    private let isBusy: () -> Bool
    private let hasRetainedMinutes: () -> Bool
    private let showNotice: (String) -> Void
    private let updateSource: GitHubUpdateSource?
    private var updateCandidate: GitHubUpdateSource.Candidate?
    private var updateTimer: Timer?
    private(set) var isInstalling = false
    var isAvailable: Bool { updateSource != nil }

    private static func makeSource() -> GitHubUpdateSource? {
        guard let encoded = Bundle.main.object(forInfoDictionaryKey: "UpdatePublicKey") as? String,
              let key = Data(base64Encoded: encoded),
              let identifier = Bundle.main.bundleIdentifier,
              let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        else { return nil }
        return GitHubUpdateSource(publicKey: key, bundleIdentifier: identifier, currentVersion: version)
    }

    init(defaults: UserDefaults,
         show: @escaping (String, String?, Bool) -> Void,
         isBusy: @escaping () -> Bool,
         hasRetainedMinutes: @escaping () -> Bool,
         notify: @escaping (String) -> Void) {
        let source = Self.makeSource()
        updateSource = source
        updateStatus = UpdateStatus(defaults: defaults, isAvailable: source != nil)
        self.show = show
        self.isBusy = isBusy
        self.hasRetainedMinutes = hasRetainedMinutes
        showNotice = notify
    }

    /// Checks now and then once a day. Does nothing without an update key.
    func start() {
        guard updateSource != nil else { return }
        check(.automatic)
        updateTimer = Timer.scheduledTimer(withTimeInterval: 86_400, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check(.automatic) }
        }
    }

    func renderVersions() {
        show(updateStatus.versionText, updateCandidate?.manifest.version,
             !updateStatus.isChecking && !isInstalling)
    }

    func check(_ trigger: UpdateStatus.Trigger) {
        guard let updateSource, !isInstalling, updateStatus.begin(trigger) else { return }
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

    func install() {
        guard let updateSource, let candidate = updateCandidate, !isInstalling, !updateStatus.isChecking else { return }
        guard !isBusy() else {
            showNotice("音声入力の処理が完了してから更新してください")
            return
        }
        guard !hasRetainedMinutes() else {
            showNotice("議事録の回収を終えてから更新してください")
            return
        }
        isInstalling = true
        renderVersions()
        showNotice("アップデートを準備しています…")
        Task {
            defer {
                isInstalling = false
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
                guard !hasRetainedMinutes() else {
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
}
