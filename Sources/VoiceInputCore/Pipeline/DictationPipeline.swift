import Foundation

/// Audio capture as seen by the pipeline. `Recorder` is the production implementation.
public protocol AudioRecording: AnyObject {
    func start() throws
    func stop() -> AudioClip
}

/// Destination for per-dictation metrics. `Metrics` is the production implementation.
public protocol MetricsSink: Sendable {
    func record(_ m: DictationMetric)
}

extension Recorder: AudioRecording {}
extension Metrics: MetricsSink {}

public enum DictationState: Sendable, Equatable { case idle, recording, processing }

/// Orchestrates push-to-talk: record -> transcribe -> (optional) clean -> insert -> metrics.
/// A failure in cleanup never loses the transcript: the raw text is inserted instead.
/// Every stage after recording is bounded by a wall-clock timeout, so the pipeline always
/// returns to `.idle`.
@MainActor
public final class DictationPipeline {
    public private(set) var state: DictationState = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    public var onStateChange: ((DictationState) -> Void)?
    public var isCleanupEnabled: Bool
    /// The text most recently inserted (or left on the clipboard). Kept in memory only, so the
    /// user can correct it and teach the dictionary; never written to disk or the metrics log.
    public private(set) var lastInsertedText: String?

    private let recorder: AudioRecording
    private let transcriber: Transcriber
    /// Replaceable at runtime (cleanup mode changes from the menu).
    public var cleaner: Cleaner
    private let inserter: TextInserter
    private let metrics: MetricsSink
    private let language: String?
    public var cleanerTimeout: TimeInterval
    private let transcriptionTimeout: TimeInterval
    private let transcriptionTimeoutPerAudioSecond: TimeInterval
    private let insertTimeout: TimeInterval
    private let minimumDuration: TimeInterval
    private let startBlocker: () -> String?
    private let notify: (String) -> Void
    private var currentTask: Task<Void, Never>?

    /// - Parameters:
    ///   - startBlocker: returns a user-facing reason when recording must not start
    ///     (e.g. missing permission, model still loading).
    ///   - transcriptionTimeout: base wall-clock limit for transcription; the effective limit
    ///     grows by `transcriptionTimeoutPerAudioSecond` per second of audio, so a long recording
    ///     (up to the 120 s cap) is not discarded just because inference is slower than 15 s.
    ///   - insertTimeout: wall-clock limit for the insert stage.
    ///   - notify: user-facing messages (errors, clipboard fallback).
    public init(
        recorder: AudioRecording,
        transcriber: Transcriber,
        cleaner: Cleaner,
        inserter: TextInserter,
        metrics: MetricsSink,
        isCleanupEnabled: Bool = true,
        language: String? = "ja",
        cleanerTimeout: TimeInterval = 3.0,
        transcriptionTimeout: TimeInterval = 15.0,
        transcriptionTimeoutPerAudioSecond: TimeInterval = 0.5,
        insertTimeout: TimeInterval = 5.0,
        minimumDuration: TimeInterval = 0.3,
        startBlocker: @escaping () -> String? = { nil },
        notify: @escaping (String) -> Void
    ) {
        self.recorder = recorder
        self.transcriber = transcriber
        self.cleaner = cleaner
        self.inserter = inserter
        self.metrics = metrics
        self.isCleanupEnabled = isCleanupEnabled
        self.language = language
        self.cleanerTimeout = cleanerTimeout
        self.transcriptionTimeout = transcriptionTimeout
        self.transcriptionTimeoutPerAudioSecond = transcriptionTimeoutPerAudioSecond
        self.insertTimeout = insertTimeout
        self.minimumDuration = minimumDuration
        self.startBlocker = startBlocker
        self.notify = notify
    }

    public func handle(_ event: HotkeyEvent) {
        switch event {
        case .pressed: startRecording()
        case .released: stopAndProcess()
        }
    }

    /// Suspends until the in-flight dictation (if any) has finished.
    public func waitUntilIdle() async {
        await currentTask?.value
    }

    private func startRecording() {
        guard state == .idle else { return }
        if let reason = startBlocker() {
            notify(reason)
            return
        }
        do {
            try recorder.start()
            state = .recording
        } catch {
            notify("録音を開始できません: \(Self.describe(error))")
        }
    }

    private func stopAndProcess() {
        guard state == .recording else { return }
        let releasedAt = Self.nowNanos()
        let clip = recorder.stop()
        guard clip.duration >= minimumDuration else {
            state = .idle
            return
        }
        state = .processing
        currentTask = Task { [weak self] in
            await self?.process(clip: clip, releasedAt: releasedAt)
            self?.state = .idle
        }
    }

    /// Base limit plus a per-audio-second allowance (15 s + 0.5 s/s: 75 s for a 120 s clip).
    func effectiveTranscriptionTimeout(forAudioSeconds seconds: TimeInterval) -> TimeInterval {
        transcriptionTimeout + max(0, seconds) * transcriptionTimeoutPerAudioSecond
    }

    private func process(clip: AudioClip, releasedAt: UInt64) async {
        var metric = DictationMetric(audioSeconds: clip.duration)

        let raw: String
        do {
            let transcriber = self.transcriber
            let language = self.language
            raw = try await raceWithTimeout(seconds: effectiveTranscriptionTimeout(forAudioSeconds: clip.duration)) {
                try await transcriber.transcribe(clip, language: language)
            }
        } catch {
            let message = Self.describe(error)
            metric.recordStopToTranscribedMs = Self.elapsedMs(since: releasedAt)
            metric.releaseToOutputMs = metric.recordStopToTranscribedMs
            metric.outcome = "error:\(message)"
            metrics.record(metric)
            notify("音声認識に失敗しました: \(message)")
            return
        }
        metric.recordStopToTranscribedMs = Self.elapsedMs(since: releasedAt)

        let transcript = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Silence / noise: nothing to insert. Still logged (outcome "empty") and shown, so the user
        // can tell "nothing was heard" from "the app did nothing".
        guard !transcript.isEmpty else {
            metric.releaseToOutputMs = Self.elapsedMs(since: releasedAt)
            metric.outcome = "empty"
            metrics.record(metric)
            notify("音声が検出されませんでした")
            return
        }

        var text = transcript
        if isCleanupEnabled {
            metric.cleanerUsed = true
            let started = Self.nowNanos()
            do {
                let cleaned = try await cleanWithTimeout(transcript)
                if cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    metric.cleanerFellBack = true
                } else {
                    text = cleaned
                }
            } catch {
                metric.cleanerFellBack = true
            }
            metric.cleanupMs = Self.elapsedMs(since: started)
        }

        let insertStarted = Self.nowNanos()
        let outcome: InsertOutcome
        do {
            let inserter = self.inserter
            let finalText = text
            outcome = try await raceWithTimeout(seconds: insertTimeout) { await inserter.insert(finalText) }
        } catch {
            let message = Self.describe(error)
            metric.insertMs = Self.elapsedMs(since: insertStarted)
            metric.releaseToOutputMs = Self.elapsedMs(since: releasedAt)
            metric.outcome = "error:insert \(message)"
            metrics.record(metric)
            notify("貼り付け処理が完了しませんでした: \(message)")
            return
        }
        metric.insertMs = Self.elapsedMs(since: insertStarted)
        metric.releaseToOutputMs = Self.elapsedMs(since: releasedAt)
        metric.charCount = text.count
        lastInsertedText = text
        switch outcome {
        case .pasted:
            metric.outcome = "pasted"
        case .leftOnClipboard(let reason):
            metric.outcome = "leftOnClipboard:\(reason)"
            notify("貼り付けできませんでした。テキストはクリップボードに残してあります (\(reason))")
        }
        metrics.record(metric)
    }

    private func cleanWithTimeout(_ text: String) async throws -> String {
        let cleaner = self.cleaner
        return try await raceWithTimeout(seconds: cleanerTimeout) { try await cleaner.clean(text) }
    }

    private static func nowNanos() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    private static func elapsedMs(since start: UInt64) -> Double {
        Double(nowNanos() &- start) / 1_000_000
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}
