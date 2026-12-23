import Foundation

/// Orchestrates push-to-talk: record -> transcribe -> (optional) clean -> insert -> metrics.
/// A failure in cleanup never loses the transcript: the raw text is inserted instead.
/// Every stage after recording is bounded by a wall-clock timeout, so the pipeline always
/// returns to `.idle`.
///
/// Incremental mode (`incrementalEnabled`): while the key is held, a monitor polls the recorder,
/// and each stretch of speech closed by a pause (`SegmentPlanner`) is transcribed and cleaned on
/// a serial queue. On release only the tail after the last pause is still to do. If any segment
/// fails to transcribe, the precomputed results are dropped and the whole clip is processed in
/// one pass as before, so no text is lost.
@MainActor
public final class DictationPipeline {
    public private(set) var state: DictationState = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    public var onStateChange: ((DictationState) -> Void)?
    /// Changed only through `apply(_:)`. `incrementalEnabled` and the recognizer are read when a
    /// recording starts. The cleanup settings are read when a segmented incremental recording
    /// starts, or at key release otherwise (incremental off, or a live-input recognizer); either
    /// way a dictation never mixes two settings.
    public private(set) var settings: DictationSettings
    public var isCleanupEnabled: Bool { settings.isCleanupEnabled }
    /// Process pause-separated segments while recording.
    public var incrementalEnabled: Bool { settings.incrementalEnabled }
    public var cleaner: Cleaner { settings.cleaner }
    public var cleanerTimeout: TimeInterval { settings.cleanerTimeout }
    /// Silence that closes a segment in incremental mode. Read when a recording starts.
    public var pauseDuration: TimeInterval
    /// A segment is processed already after this much silence, before `pauseDuration` is reached.
    /// The result is used if the pause goes on or the key is released without further speech, and
    /// dropped if speech resumes (measured: roughly halves the wait after release). nil turns it
    /// off. Read at every scan, so it is meant to be set before recording.
    public var speculativeDelay: TimeInterval?
    /// The text most recently inserted (or left on the clipboard). Kept in memory only, so the
    /// user can correct it and teach the dictionary; never written to disk or the metrics log.
    public private(set) var lastInsertedText: String?

    /// The recognizer of the recording in progress and, in incremental mode, its live input; fixed
    /// at its start even if the settings change.
    private var recording: (transcriber: Transcriber, liveInput: LiveAudioInput?)?
    private let recorder: AudioRecording
    private let inserter: TextInserter
    private let metrics: MetricsSink
    private let language: String?
    /// Transcription limit for a clip of the given length (see `effectiveTranscriptionTimeout`).
    private let transcriptionLimit: @Sendable (TimeInterval) -> TimeInterval
    private let insertTimeout: TimeInterval
    private let minimumDuration: TimeInterval
    private let segmentPollInterval: TimeInterval
    private let startBlocker: () -> String?
    private let notify: (String) -> Void
    private var currentTask: Task<Void, Never>?
    /// The incremental work of the recording in progress; nil when idle or incremental is off.
    private var session: IncrementalSegmenter?
    /// Polls the recording in progress for pauses (incremental mode).
    private var monitor: Task<Void, Never>?

    /// - Parameters:
    ///   - startBlocker: returns a user-facing reason when recording must not start
    ///     (e.g. missing permission, model still loading).
    ///   - transcriptionTimeout: base wall-clock limit for transcription; the effective limit
    ///     grows by `transcriptionTimeoutPerAudioSecond` per second of audio, so a long recording
    ///     (up to the 120 s cap) is not discarded just because inference is slower than 15 s.
    ///   - insertTimeout: wall-clock limit for the insert stage.
    ///   - segmentPollInterval: how often the recording is checked for pauses (incremental mode).
    ///   - notify: user-facing messages (errors, clipboard fallback).
    public init(
        recorder: AudioRecording,
        transcriber: Transcriber,
        liveInput: LiveAudioInput? = nil,
        cleaner: Cleaner,
        inserter: TextInserter,
        metrics: MetricsSink,
        isCleanupEnabled: Bool = true,
        incrementalEnabled: Bool = true,
        pauseDuration: TimeInterval = 0.6,
        speculativeDelay: TimeInterval? = 0.25,
        language: String? = "ja",
        cleanerTimeout: TimeInterval = CleanupPolicy.pipelineTimeout(.filler),
        transcriptionTimeout: TimeInterval = 15.0,
        transcriptionTimeoutPerAudioSecond: TimeInterval = 0.5,
        insertTimeout: TimeInterval = 5.0,
        minimumDuration: TimeInterval = 0.3,
        segmentPollInterval: TimeInterval = 0.1,
        startBlocker: @escaping () -> String? = { nil },
        notify: @escaping (String) -> Void
    ) {
        self.recorder = recorder
        self.inserter = inserter
        self.metrics = metrics
        self.settings = DictationSettings(isCleanupEnabled: isCleanupEnabled, cleaner: cleaner,
                                          cleanerTimeout: cleanerTimeout, incrementalEnabled: incrementalEnabled,
                                          transcriber: transcriber, liveInput: liveInput)
        self.pauseDuration = pauseDuration
        self.speculativeDelay = speculativeDelay
        self.language = language
        self.transcriptionLimit = { seconds in
            transcriptionTimeout + max(0, seconds) * transcriptionTimeoutPerAudioSecond
        }
        self.insertTimeout = insertTimeout
        self.minimumDuration = minimumDuration
        self.segmentPollInterval = segmentPollInterval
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

    /// Replaces the settings. A dictation already using its settings keeps them (see `settings`).
    public func apply(_ settings: DictationSettings) {
        self.settings = settings
    }

    private func startRecording() {
        guard state == .idle else { return }
        if let reason = startBlocker() {
            notify(reason)
            return
        }
        do {
            try recorder.start()
            recording = (settings.transcriber, incrementalEnabled ? settings.liveInput : nil)
            state = .recording
        } catch {
            notify("録音を開始できません: \(SegmentRunner.describe(error))")
            return
        }
        guard incrementalEnabled else { return }
        let interval = UInt64(max(0.001, segmentPollInterval) * 1_000_000_000)
        if let liveInput = recording?.liveInput {
            liveInput.beginRecording()
        } else {
            session = IncrementalSegmenter(config: currentConfig(transcriber: settings.transcriber),
                                           planner: SegmentPlanner(pauseDuration: pauseDuration),
                                           transcriptionTimeout: transcriptionLimit)
        }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled, let self, self.state == .recording else { return }
                self.scanForSegments()
            }
        }
    }

    private func stopAndProcess() {
        guard state == .recording else { return }
        let recording = self.recording
        self.recording = nil
        let releasedAt = SegmentRunner.nowNanos()
        let session = self.session
        self.session = nil
        monitor?.cancel()
        monitor = nil
        let clip = recorder.stop()
        guard clip.duration >= minimumDuration else {
            session?.cancel()
            recording?.liveInput?.cancelRecording()
            state = .idle
            return
        }
        state = .processing
        let config = session?.config ?? currentConfig(transcriber: recording?.transcriber ?? settings.transcriber)
        currentTask = Task { [weak self] in
            await self?.process(clip: clip, releasedAt: releasedAt, session: session, config: config)
            self?.state = .idle
        }
    }

    /// Base limit plus a per-audio-second allowance (15 s + 0.5 s/s: 75 s for a 120 s clip).
    func effectiveTranscriptionTimeout(forAudioSeconds seconds: TimeInterval) -> TimeInterval {
        transcriptionLimit(seconds)
    }

    // MARK: - Incremental segments

    /// Takes a snapshot of the recording and queues every newly closed segment. Called by the
    /// monitor; internal so tests can drive it without timing.
    func scanForSegments() {
        if let liveInput = recording?.liveInput {
            if state == .recording { liveInput.updateRecording(recorder.snapshot()) }
            return
        }
        session?.scan(recorder.snapshot(), speculativeDelay: speculativeDelay)
    }

    /// Suspends until every segment queued so far in the current recording has finished.
    func waitForQueuedSegments() async {
        await session?.waitForQueued()
    }

    // MARK: - Processing

    private func process(clip: AudioClip, releasedAt: UInt64, session: IncrementalSegmenter?, config: SegmentConfig) async {
        var metric = DictationMetric(audioSeconds: clip.duration)

        var outcomes: [SegmentOutcome]
        var precomputed = 0
        if let session, session.hasWork,
           let finished = await session.finish(clip: clip) {
            outcomes = finished.outcomes
            precomputed = finished.precomputed
        } else {
            session?.cancel()
            let whole = await SegmentRunner.run(
                clip, config: config,
                transcriptionTimeout: effectiveTranscriptionTimeout(forAudioSeconds: clip.duration))
            if let message = whole.error {
                metric.recordStopToTranscribedMs = Self.elapsedMs(since: releasedAt)
                metric.releaseToOutputMs = metric.recordStopToTranscribedMs
                metric.outcome = "error:\(message)"
                metric.segmentCount = 1
                metric.precomputedSegments = 0
                metrics.record(metric)
                notify("音声認識に失敗しました: \(message)")
                return
            }
            outcomes = [whole]
        }
        metric.segmentCount = outcomes.count
        metric.precomputedSegments = precomputed

        // Only time after the release counts: work finished while recording cost the user nothing.
        let transcribedAt = max(releasedAt, outcomes.map(\.transcribedAt).max() ?? releasedAt)
        let finishedAt = max(transcribedAt, outcomes.map(\.finishedAt).max() ?? transcribedAt)
        metric.recordStopToTranscribedMs = Self.ms(from: releasedAt, to: transcribedAt)

        let text = TranscriptJoiner.joinDictationSegments(outcomes.map(\.text))
        // Silence / noise: nothing to insert. Still logged (outcome "empty") and shown, so the user
        // can tell "nothing was heard" from "the app did nothing".
        guard !text.isEmpty else {
            metric.releaseToOutputMs = Self.elapsedMs(since: releasedAt)
            metric.outcome = "empty"
            metrics.record(metric)
            notify("音声が検出されませんでした")
            return
        }

        if config.cleaner != nil {
            metric.cleanerUsed = true
            metric.cleanerFellBack = outcomes.contains(where: \.cleanerFellBack)
            metric.cleanupMs = Self.ms(from: transcribedAt, to: finishedAt)
        }

        let insertStarted = SegmentRunner.nowNanos()
        let outcome: InsertOutcome
        do {
            let inserter = self.inserter
            let finalText = text
            outcome = try await raceWithTimeout(seconds: insertTimeout) { await inserter.insert(finalText) }
        } catch {
            let message = SegmentRunner.describe(error)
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

    private func currentConfig(transcriber: Transcriber) -> SegmentConfig {
        SegmentConfig(transcriber: transcriber, cleaner: isCleanupEnabled ? cleaner : nil,
                      language: language, cleanerTimeout: cleanerTimeout)
    }

    nonisolated private static func elapsedMs(since start: UInt64) -> Double {
        ms(from: start, to: SegmentRunner.nowNanos())
    }

    nonisolated private static func ms(from start: UInt64, to end: UInt64) -> Double {
        Double(end &- start) / 1_000_000
    }
}
