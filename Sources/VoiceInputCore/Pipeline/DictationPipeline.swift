import Foundation

/// Audio capture as seen by the pipeline. `Recorder` is the production implementation.
public protocol AudioRecording: AnyObject {
    func start() throws
    func stop() -> AudioClip
    /// Samples captured so far in the current recording. Each call returns a prefix of the clip
    /// that `stop()` will return.
    func snapshot() -> [Float]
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
    public var isCleanupEnabled: Bool
    /// Process pause-separated segments while recording. Read when a recording starts.
    public var incrementalEnabled: Bool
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
    private let segmentPollInterval: TimeInterval
    private let startBlocker: () -> String?
    private let notify: (String) -> Void
    private var currentTask: Task<Void, Never>?
    /// The incremental work of the recording in progress; nil when idle or incremental is off.
    private var session: IncrementalSession?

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
        cleaner: Cleaner,
        inserter: TextInserter,
        metrics: MetricsSink,
        isCleanupEnabled: Bool = true,
        incrementalEnabled: Bool = true,
        pauseDuration: TimeInterval = 0.6,
        speculativeDelay: TimeInterval? = 0.25,
        language: String? = "ja",
        cleanerTimeout: TimeInterval = 3.0,
        transcriptionTimeout: TimeInterval = 15.0,
        transcriptionTimeoutPerAudioSecond: TimeInterval = 0.5,
        insertTimeout: TimeInterval = 5.0,
        minimumDuration: TimeInterval = 0.3,
        segmentPollInterval: TimeInterval = 0.1,
        startBlocker: @escaping () -> String? = { nil },
        notify: @escaping (String) -> Void
    ) {
        self.recorder = recorder
        self.transcriber = transcriber
        self.cleaner = cleaner
        self.inserter = inserter
        self.metrics = metrics
        self.isCleanupEnabled = isCleanupEnabled
        self.incrementalEnabled = incrementalEnabled
        self.pauseDuration = pauseDuration
        self.speculativeDelay = speculativeDelay
        self.language = language
        self.cleanerTimeout = cleanerTimeout
        self.transcriptionTimeout = transcriptionTimeout
        self.transcriptionTimeoutPerAudioSecond = transcriptionTimeoutPerAudioSecond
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
            return
        }
        guard incrementalEnabled else { return }
        let session = IncrementalSession(config: currentConfig(), planner: SegmentPlanner(pauseDuration: pauseDuration))
        self.session = session
        let interval = UInt64(max(0.001, segmentPollInterval) * 1_000_000_000)
        session.monitor = Task { [weak self, weak session] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled, let self, let session, self.session === session else { return }
                self.scanForSegments()
            }
        }
    }

    private func stopAndProcess() {
        guard state == .recording else { return }
        let releasedAt = Self.nowNanos()
        let session = self.session
        self.session = nil
        session?.monitor?.cancel()
        let clip = recorder.stop()
        guard clip.duration >= minimumDuration else {
            session?.cancel()
            state = .idle
            return
        }
        state = .processing
        let config = session?.config ?? currentConfig()
        currentTask = Task { [weak self] in
            await self?.process(clip: clip, releasedAt: releasedAt, session: session, config: config)
            self?.state = .idle
        }
    }

    /// Base limit plus a per-audio-second allowance (15 s + 0.5 s/s: 75 s for a 120 s clip).
    func effectiveTranscriptionTimeout(forAudioSeconds seconds: TimeInterval) -> TimeInterval {
        transcriptionTimeout + max(0, seconds) * transcriptionTimeoutPerAudioSecond
    }

    // MARK: - Incremental segments

    /// Takes a snapshot of the recording and queues every newly closed segment. Called by the
    /// monitor; internal so tests can drive it without timing.
    func scanForSegments() {
        guard let session else { return }
        let samples = recorder.snapshot()
        while let boundary = session.planner.advance(&session.scan, over: samples) {
            let start = min(session.lastBoundary, boundary)
            session.lastBoundary = boundary
            // A speculation covers this segment only if it ended at exactly this boundary.
            if let spec = session.speculative, spec.start == start, spec.end == boundary {
                session.promote(spec)
            } else {
                session.discardSpeculation()
                enqueueSegment(Array(samples[start..<boundary]), in: session)
            }
            session.speculative = nil
        }
        guard let delay = speculativeDelay else { return }
        let end = session.planner.speculativeEnd(session.scan, delay: delay).flatMap { $0 <= samples.count ? $0 : nil }
        if let spec = session.speculative, spec.end != end {
            session.discardSpeculation()  // speech resumed, or the open segment changed
        }
        if session.speculative == nil, let end {
            let start = session.lastBoundary
            session.speculative = makeSegmentJob(Array(samples[start..<end]), start: start, end: end, in: session, counted: false)
        }
    }

    /// Suspends until every segment queued so far in the current recording has finished.
    func waitForQueuedSegments() async {
        _ = await session?.jobs.last?.value
        _ = await session?.speculative?.job.value
    }

    private func enqueueSegment(_ samples: [Float], in session: IncrementalSession) {
        let segment = makeSegmentJob(samples, start: 0, end: 0, in: session, counted: true)
        session.jobs.append(segment.job)
    }

    /// Creates the job for one segment, chained behind the jobs queued so far. `counted: false`
    /// is a speculative job: it counts as a precomputed segment only once promoted.
    private func makeSegmentJob(_ samples: [Float], start: Int, end: Int, in session: IncrementalSession,
                                counted: Bool) -> SpeculativeSegment {
        let clip = AudioClip(samples: samples)
        let timeout = effectiveTranscriptionTimeout(forAudioSeconds: clip.duration)
        let config = session.config
        let previous = session.jobs.last
        let flags = JobFlags(counted: counted)
        let job = Task { [weak session] () -> SegmentOutcome in
            // Serial: one segment at a time (parallel model sessions are slower, not faster).
            let before = await previous?.value
            if Task.isCancelled || before?.error != nil {
                return SegmentOutcome(error: "skipped")  // discarded, or a fallback is already certain
            }
            let outcome = await Self.runSegment(clip, config: config, transcriptionTimeout: timeout)
            flags.finished = true
            if flags.counted { session?.completedCount += 1 }
            return outcome
        }
        return SpeculativeSegment(start: start, end: end, job: job, flags: flags)
    }

    /// Queues the tail after the last boundary and waits for every segment. Returns nil when the
    /// whole clip must be processed in one pass instead (a segment failed, or the wait ran out).
    private func finishSegments(of session: IncrementalSession, clip: AudioClip) async -> (outcomes: [SegmentOutcome], precomputed: Int)? {
        let tailStart = min(session.lastBoundary, clip.samples.count)
        if tailStart < clip.samples.count {
            // A speculation that ended where the speech ended is the tail already, provided no
            // speech came after it.
            if let spec = session.speculative, spec.start == tailStart, spec.end <= clip.samples.count,
               WhisperKitTranscriber.isSilent(Array(clip.samples[spec.end...])) {
                session.promote(spec)
                session.speculative = nil
            } else {
                session.discardSpeculation()
                // Nothing usable was computed yet: one pass over the clip, not a tail that would
                // have to be repeated over the whole clip if it failed.
                if session.jobs.isEmpty { return nil }
                enqueueSegment(Array(clip.samples[tailStart...]), in: session)
            }
        }
        if session.jobs.isEmpty { return nil }
        let precomputed = session.completedCount
        let jobs = session.jobs
        // Every job has its own timeouts; this caps the total wait after release at what a
        // single pass over the clip would be allowed, plus one cleanup allowance per pending segment.
        let pending = Double(jobs.count - precomputed)
        let limit = effectiveTranscriptionTimeout(forAudioSeconds: clip.duration)
            + (session.config.cleaner == nil ? 0 : session.config.cleanerTimeout * pending)
        do {
            let outcomes = try await raceWithTimeout(seconds: limit) { () -> [SegmentOutcome] in
                var results: [SegmentOutcome] = []
                for job in jobs { results.append(await job.value) }
                return results
            }
            guard !outcomes.contains(where: { $0.error != nil }) else { return nil }
            return (outcomes, precomputed)
        } catch {
            session.cancel()
            return nil
        }
    }

    // MARK: - Processing

    private func process(clip: AudioClip, releasedAt: UInt64, session: IncrementalSession?, config: SegmentConfig) async {
        var metric = DictationMetric(audioSeconds: clip.duration)

        var outcomes: [SegmentOutcome]
        var precomputed = 0
        if let session, !session.jobs.isEmpty || session.speculative != nil,
           let finished = await finishSegments(of: session, clip: clip) {
            outcomes = finished.outcomes
            precomputed = finished.precomputed
        } else {
            session?.cancel()
            let whole = await Self.runSegment(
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

        let text = WhisperKitTranscriber.joinDictationSegments(outcomes.map(\.text))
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

    private func currentConfig() -> SegmentConfig {
        SegmentConfig(transcriber: transcriber, cleaner: isCleanupEnabled ? cleaner : nil,
                      language: language, cleanerTimeout: cleanerTimeout)
    }

    /// Transcribes `clip` and, if a cleaner is set and the transcript is not empty, cleans it.
    /// A failed or empty cleanup keeps the raw transcript (`cleanerFellBack`).
    nonisolated private static func runSegment(_ clip: AudioClip, config: SegmentConfig,
                                               transcriptionTimeout: TimeInterval) async -> SegmentOutcome {
        let raw: String
        do {
            let transcriber = config.transcriber
            let language = config.language
            // The cleaner's model stays warm for only a few seconds: warm it now, in parallel
            // with the transcription, rather than at key press.
            config.cleaner?.prepare()
            raw = try await raceWithTimeout(seconds: transcriptionTimeout) {
                try await transcriber.transcribe(clip, language: language)
            }
        } catch {
            return SegmentOutcome(error: describe(error))
        }
        // A discarded segment must not go on to take the warmed cleanup session.
        if Task.isCancelled { return SegmentOutcome(error: "skipped") }
        let transcribedAt = nowNanos()
        let transcript = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty, let cleaner = config.cleaner else {
            return SegmentOutcome(text: transcript, transcribedAt: transcribedAt, finishedAt: transcribedAt)
        }
        var text = transcript
        var fellBack = false
        do {
            let cleaned = try await raceWithTimeout(seconds: config.cleanerTimeout) { try await cleaner.clean(transcript) }
            if cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fellBack = true
            } else {
                text = cleaned
            }
        } catch {
            fellBack = true
        }
        return SegmentOutcome(text: text, cleanerFellBack: fellBack,
                              transcribedAt: transcribedAt, finishedAt: nowNanos())
    }

    nonisolated private static func nowNanos() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    nonisolated private static func elapsedMs(since start: UInt64) -> Double {
        ms(from: start, to: nowNanos())
    }

    nonisolated private static func ms(from start: UInt64, to end: UInt64) -> Double {
        Double(end &- start) / 1_000_000
    }

    nonisolated private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}

/// Settings captured for one dictation, so a menu change mid-recording cannot mix modes.
struct SegmentConfig: Sendable {
    let transcriber: Transcriber
    /// nil when cleanup is off.
    let cleaner: Cleaner?
    let language: String?
    let cleanerTimeout: TimeInterval
}

/// Result of transcribing (and cleaning) one segment. `error` set means transcription failed.
struct SegmentOutcome: Sendable {
    var text = ""
    var cleanerFellBack = false
    var error: String?
    var transcribedAt: UInt64 = 0
    var finishedAt: UInt64 = 0
}

/// Per-recording state of incremental processing. Owned by one recording; once that recording
/// ends it is either consumed or cancelled, never reused, so results cannot leak into the next one.
@MainActor
final class IncrementalSession {
    let config: SegmentConfig
    let planner: SegmentPlanner
    var scan = SegmentPlanner.Scan()
    var lastBoundary = 0
    var jobs: [Task<SegmentOutcome, Never>] = []
    var completedCount = 0
    /// A segment started before its pause was long enough to be certain (see `speculativeDelay`).
    var speculative: SpeculativeSegment?
    var monitor: Task<Void, Never>?

    init(config: SegmentConfig, planner: SegmentPlanner) {
        self.config = config
        self.planner = planner
    }

    /// Stops polling and makes queued segments skip their work. A segment already inside the
    /// model finishes on its own timeouts; its result is dropped with this session.
    func cancel() {
        monitor?.cancel()
        jobs.forEach { $0.cancel() }
        discardSpeculation()
    }

    /// Makes a speculative segment a real one.
    func promote(_ spec: SpeculativeSegment) {
        jobs.append(spec.job)
        spec.flags.counted = true
        if spec.flags.finished { completedCount += 1 }
    }

    func discardSpeculation() {
        speculative?.job.cancel()
        speculative = nil
    }
}

/// Completion bookkeeping shared between a segment job and its session (main actor only).
final class JobFlags {
    var finished = false
    var counted: Bool
    init(counted: Bool) { self.counted = counted }
}

struct SpeculativeSegment {
    let start: Int
    let end: Int
    let job: Task<SegmentOutcome, Never>
    let flags: JobFlags
}
