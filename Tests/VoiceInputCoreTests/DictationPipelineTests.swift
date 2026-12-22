import XCTest
@testable import DictationCore
@testable import VoiceInputCore

private struct TestError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class FakeRecorder: AudioRecording {
    var clip: AudioClip
    /// What `snapshot()` returns; tests grow it to simulate audio arriving while the key is held.
    var snapshotSamples: [Float] = []
    var startError: Error?
    private(set) var startCount = 0
    init(seconds: Double) { clip = Self.makeClip(seconds: seconds) }
    static func makeClip(seconds: Double) -> AudioClip {
        AudioClip(samples: [Float](repeating: 0.1, count: Int(seconds * 16_000)))
    }
    func start() throws {
        startCount += 1
        if let startError { throw startError }
    }
    func stop() -> AudioClip { clip }
    func snapshot() -> [Float] { snapshotSamples }
}

private final class FakeTranscriber: Transcriber, @unchecked Sendable {
    var result: Result<String, Error> = .success("えーと今日は晴れです")
    /// Seconds to stall before answering. Deliberately ignores task cancellation.
    var stallSeconds: Double?
    /// When set, answers per clip instead of `result`.
    var responder: ((AudioClip) throws -> String)?
    private let lock = NSLock()
    private var clips: [AudioClip] = []
    var callCount: Int { lock.lock(); defer { lock.unlock() }; return clips.count }
    var transcribedDurations: [Double] { lock.lock(); defer { lock.unlock() }; return clips.map(\.duration) }
    func prepare() async throws {}
    func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        lock.withLock { clips.append(clip) }
        if let stallSeconds {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + stallSeconds) { c.resume() }
            }
        }
        if let responder { return try responder(clip) }
        return try result.get()
    }
}

private final class FakeCleaner: Cleaner, @unchecked Sendable {
    enum Behavior { case returns(String), throwsError, sleeps(seconds: Double), custom((String) throws -> String) }
    var behavior: Behavior
    private let lock = NSLock()
    private var calls = 0
    var callCount: Int { lock.lock(); defer { lock.unlock() }; return calls }
    init(_ behavior: Behavior) { self.behavior = behavior }
    func clean(_ text: String) async throws -> String {
        lock.withLock { calls += 1 }
        switch behavior {
        case .returns(let s): return s
        case .custom(let f): return try f(text)
        case .throwsError: throw TestError(message: "cleaner boom")
        case .sleeps(let seconds):
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return "never"
        }
    }
}

private final class FakeInserter: TextInserter, @unchecked Sendable {
    var outcome: InsertOutcome = .pasted
    private(set) var inserted: [String] = []
    func insert(_ text: String) async -> InsertOutcome {
        inserted.append(text)
        return outcome
    }
}

private final class FakeMetrics: MetricsSink, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [DictationMetric] = []
    var records: [DictationMetric] { lock.lock(); defer { lock.unlock() }; return items }
    func record(_ m: DictationMetric) { lock.lock(); items.append(m); lock.unlock() }
}

@MainActor
final class DictationPipelineTests: XCTestCase {
    private var recorder: FakeRecorder!
    private var transcriber: FakeTranscriber!
    private var inserter: FakeInserter!
    private var metrics: FakeMetrics!
    private var notices: [String] = []

    override func setUp() async throws {
        recorder = FakeRecorder(seconds: 1.0)
        transcriber = FakeTranscriber()
        inserter = FakeInserter()
        metrics = FakeMetrics()
        notices = []
    }

    private func makePipeline(
        cleaner: FakeCleaner = FakeCleaner(.returns("今日は晴れです。")),
        cleanupEnabled: Bool = true,
        timeout: TimeInterval = 3.0,
        transcriptionTimeout: TimeInterval = 15.0,
        perAudioSecond: TimeInterval = 0,
        incremental: Bool = true,
        speculativeDelay: TimeInterval? = 0.25,  // the production default
        pollInterval: TimeInterval = 0.1,
        blocker: @escaping () -> String? = { nil }
    ) -> DictationPipeline {
        DictationPipeline(
            recorder: recorder,
            transcriber: transcriber,
            cleaner: cleaner,
            inserter: inserter,
            metrics: metrics,
            isCleanupEnabled: cleanupEnabled,
            incrementalEnabled: incremental,
            speculativeDelay: speculativeDelay,
            cleanerTimeout: timeout,
            transcriptionTimeout: transcriptionTimeout,
            transcriptionTimeoutPerAudioSecond: perAudioSecond,
            segmentPollInterval: pollInterval,
            startBlocker: blocker,
            notify: { [unowned self] in self.notices.append($0) }
        )
    }

    private func dictate(_ pipeline: DictationPipeline) async {
        pipeline.handle(.pressed)
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()
    }

    func testHappyPathPastesCleanedTextAndRecordsMetric() async {
        let pipeline = makePipeline()
        await dictate(pipeline)

        XCTAssertEqual(inserter.inserted, ["今日は晴れです。"])
        XCTAssertTrue(notices.isEmpty)
        XCTAssertEqual(pipeline.state, .idle)
        let m = try? XCTUnwrap(metrics.records.first)
        XCTAssertEqual(metrics.records.count, 1)
        XCTAssertEqual(m?.outcome, "pasted")
        XCTAssertEqual(m?.cleanerUsed, true)
        XCTAssertEqual(m?.cleanerFellBack, false)
        XCTAssertEqual(m?.charCount, "今日は晴れです。".count)
        XCTAssertEqual(m?.audioSeconds ?? 0, 1.0, accuracy: 0.001)
        XCTAssertNotNil(m?.recordStopToTranscribedMs)
        XCTAssertNotNil(m?.cleanupMs)
        XCTAssertNotNil(m?.insertMs)
        XCTAssertNotNil(m?.releaseToOutputMs)
    }

    func testCleanupDisabledPastesRawAndSkipsCleaner() async {
        let cleaner = FakeCleaner(.returns("unused"))
        let pipeline = makePipeline(cleaner: cleaner, cleanupEnabled: false)
        await dictate(pipeline)

        XCTAssertEqual(inserter.inserted, ["えーと今日は晴れです"])
        XCTAssertEqual(cleaner.callCount, 0)
        XCTAssertEqual(metrics.records.first?.cleanerUsed, false)
        XCTAssertNil(metrics.records.first?.cleanupMs)
    }

    func testCleanerErrorFallsBackToRaw() async {
        let pipeline = makePipeline(cleaner: FakeCleaner(.throwsError))
        await dictate(pipeline)

        XCTAssertEqual(inserter.inserted, ["えーと今日は晴れです"])
        XCTAssertEqual(metrics.records.first?.outcome, "pasted")
        XCTAssertEqual(metrics.records.first?.cleanerUsed, true)
        XCTAssertEqual(metrics.records.first?.cleanerFellBack, true)
    }

    func testCleanerTimeoutFallsBackToRaw() async {
        let pipeline = makePipeline(cleaner: FakeCleaner(.sleeps(seconds: 5)), timeout: 0.05)
        let start = Date()
        await dictate(pipeline)

        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)
        XCTAssertEqual(inserter.inserted, ["えーと今日は晴れです"])
        XCTAssertEqual(metrics.records.first?.cleanerFellBack, true)
        XCTAssertEqual(metrics.records.first?.outcome, "pasted")
    }

    func testEmptyCleanerOutputFallsBackToRaw() async {
        let pipeline = makePipeline(cleaner: FakeCleaner(.returns("  ")))
        await dictate(pipeline)

        XCTAssertEqual(inserter.inserted, ["えーと今日は晴れです"])
        XCTAssertEqual(metrics.records.first?.cleanerFellBack, true)
    }

    func testTranscriberErrorDoesNotPasteAndNotifies() async {
        transcriber.result = .failure(TestError(message: "model missing"))
        let pipeline = makePipeline()
        await dictate(pipeline)

        XCTAssertTrue(inserter.inserted.isEmpty)
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices[0].contains("model missing"))
        XCTAssertEqual(metrics.records.count, 1)
        XCTAssertEqual(metrics.records.first?.outcome, "error:model missing")
        XCTAssertEqual(pipeline.state, .idle)
    }

    func testShortClipIsIgnoredSilently() async {
        recorder.clip = FakeRecorder.makeClip(seconds: 0.1)
        let pipeline = makePipeline()
        await dictate(pipeline)

        XCTAssertEqual(transcriber.callCount, 0)
        XCTAssertTrue(inserter.inserted.isEmpty)
        XCTAssertTrue(metrics.records.isEmpty)
        XCTAssertTrue(notices.isEmpty)
        XCTAssertEqual(pipeline.state, .idle)
    }

    func testEmptyTranscriptIsLoggedAsEmptyAndNotified() async {
        transcriber.result = .success("  ")
        let pipeline = makePipeline()
        await dictate(pipeline)

        XCTAssertTrue(inserter.inserted.isEmpty)
        XCTAssertEqual(metrics.records.map(\.outcome), ["empty"])
        XCTAssertEqual(notices, ["音声が検出されませんでした"])
        XCTAssertEqual(pipeline.state, .idle)
    }

    func testLeftOnClipboardNotifiesAndRecordsReason() async {
        inserter.outcome = .leftOnClipboard(reason: "secure input")
        let pipeline = makePipeline()
        await dictate(pipeline)

        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices[0].contains("クリップボード"))
        XCTAssertEqual(metrics.records.first?.outcome, "leftOnClipboard:secure input")
    }

    func testStartBlockerPreventsRecordingAndNotifies() {
        let pipeline = makePipeline(blocker: { "マイク権限がありません" })
        pipeline.handle(.pressed)

        XCTAssertEqual(recorder.startCount, 0)
        XCTAssertEqual(pipeline.state, .idle)
        XCTAssertEqual(notices, ["マイク権限がありません"])
    }

    func testRecorderStartFailureNotifiesAndStaysIdle() {
        recorder.startError = TestError(message: "no input device")
        let pipeline = makePipeline()
        pipeline.handle(.pressed)

        XCTAssertEqual(pipeline.state, .idle)
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices[0].contains("no input device"))
    }

    func testReleaseWithoutPressAndDoublePressAreIgnored() async {
        let pipeline = makePipeline()
        pipeline.handle(.released)
        XCTAssertEqual(pipeline.state, .idle)

        pipeline.handle(.pressed)
        pipeline.handle(.pressed)
        XCTAssertEqual(recorder.startCount, 1)
        XCTAssertEqual(pipeline.state, .recording)
        pipeline.handle(.released)
        XCTAssertEqual(pipeline.state, .processing)
        await pipeline.waitUntilIdle()
        XCTAssertEqual(inserter.inserted.count, 1)
    }

    // MARK: - F1: model readiness and transcription timeout

    func testRecordingIsBlockedWhileModelIsLoadingThenAllowed() async {
        var modelReady = false
        let pipeline = makePipeline(blocker: { modelReady ? nil : "モデル読み込み中" })

        pipeline.handle(.pressed)
        pipeline.handle(.released)
        XCTAssertEqual(recorder.startCount, 0)
        XCTAssertEqual(pipeline.state, .idle)
        XCTAssertEqual(notices, ["モデル読み込み中"])
        XCTAssertEqual(transcriber.callCount, 0)

        modelReady = true
        await dictate(pipeline)
        XCTAssertEqual(inserter.inserted, ["今日は晴れです。"])
    }

    func testTranscriptionTimeoutResetsToIdleAndAllowsNextDictation() async {
        transcriber.stallSeconds = 1.5
        let pipeline = makePipeline(transcriptionTimeout: 0.05)
        let start = Date()
        await dictate(pipeline)

        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
        XCTAssertEqual(pipeline.state, .idle)
        XCTAssertTrue(inserter.inserted.isEmpty)
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices[0].contains("音声認識に失敗"))
        XCTAssertTrue(metrics.records.first?.outcome.hasPrefix("error:") == true)

        transcriber.stallSeconds = nil
        await dictate(pipeline)
        XCTAssertEqual(pipeline.state, .idle)
        XCTAssertEqual(inserter.inserted, ["今日は晴れです。"])
        XCTAssertEqual(metrics.records.last?.outcome, "pasted")
    }

    func testTranscriptionTimeoutScalesWithAudioLength() {
        let pipeline = makePipeline(transcriptionTimeout: 15.0, perAudioSecond: 0.5)
        XCTAssertEqual(pipeline.effectiveTranscriptionTimeout(forAudioSeconds: 0), 15.0, accuracy: 1e-9)
        XCTAssertEqual(pipeline.effectiveTranscriptionTimeout(forAudioSeconds: 120), 75.0, accuracy: 1e-9)
        XCTAssertEqual(pipeline.effectiveTranscriptionTimeout(forAudioSeconds: -5), 15.0, accuracy: 1e-9)
    }

    // MARK: - F5: LocalCleaner timeout falls back to rule-cleaned text, not raw

    func testSlowModelFallsBackToRuleCleanedTextNotRaw() async throws {
        let raw = "えーと今日は晴れです"
        let ruleCleaned = try await RuleCleaner().clean(raw)
        XCTAssertNotEqual(ruleCleaned, raw, "precondition: rules must change this input")

        let slowModel: LocalCleaner.Refiner = { _ in
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { c.resume() }
            }
            return "never"
        }
        let cleaner = LocalCleaner(timeout: 0.05, refiner: slowModel)
        let pipeline = DictationPipeline(
            recorder: recorder, transcriber: transcriber, cleaner: cleaner, inserter: inserter,
            metrics: metrics, cleanerTimeout: 1.0, notify: { [unowned self] in self.notices.append($0) })

        let start = Date()
        await dictate(pipeline)

        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
        XCTAssertEqual(inserter.inserted, [ruleCleaned])
        XCTAssertEqual(metrics.records.first?.cleanerFellBack, false)
    }

    // MARK: - Incremental (pause-segmented) processing

    /// Segment A is spoken at amplitude 0.1, segment B at 0.3, so the fake transcriber can tell
    /// which audio it was given.
    private static func tone(_ seconds: Double, _ amplitude: Float) -> [Float] {
        [Float](repeating: amplitude, count: Int(seconds * 16_000))
    }
    private static let segmentA = tone(1.0, 0.1)
    private static let pause = tone(0.8, 0)
    private static let segmentB = tone(1.0, 0.3)
    /// A, pause, B: the snapshot taken mid-recording, and the final clip.
    private static let midRecording = segmentA + pause
    private static let fullRecording = segmentA + pause + segmentB

    private static func respondByAmplitude(_ clip: AudioClip) throws -> String {
        let peak = clip.samples.map(abs).max() ?? 0
        if clip.duration > 2.5 { return "全体" }  // the whole clip (fallback path)
        if peak >= 0.25 { return "晴れです" }
        if peak >= 0.05 { return "今日は" }
        return ""
    }

    private func makeIncrementalPipeline(cleaner: FakeCleaner = FakeCleaner(.custom { $0 + "。" }),
                                         transcriptionTimeout: TimeInterval = 15.0) -> DictationPipeline {
        recorder.clip = AudioClip(samples: Self.fullRecording)
        recorder.snapshotSamples = Self.midRecording
        transcriber.responder = Self.respondByAmplitude
        // The monitor is driven by hand (scanForSegments) so timing cannot make these flaky.
        return makePipeline(cleaner: cleaner, transcriptionTimeout: transcriptionTimeout, pollInterval: 1_000)
    }

    func testIncrementalJoinsSegmentsInOrder() async {
        let pipeline = makeIncrementalPipeline()
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(inserter.inserted, ["今日は。晴れです。"])
        XCTAssertEqual(metrics.records.first?.segmentCount, 2)
        XCTAssertEqual(metrics.records.first?.outcome, "pasted")
        XCTAssertEqual(metrics.records.first?.cleanerUsed, true)
        XCTAssertNotNil(metrics.records.first?.cleanupMs)
        XCTAssertNotNil(metrics.records.first?.recordStopToTranscribedMs)
        XCTAssertEqual(pipeline.state, .idle)
    }

    func testPrecomputedSegmentLeavesOnlyTheTailAfterRelease() async {
        let cleaner = FakeCleaner(.custom { $0 + "。" })
        let pipeline = makeIncrementalPipeline(cleaner: cleaner)
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        await pipeline.waitForQueuedSegments()
        XCTAssertEqual(transcriber.callCount, 1)
        XCTAssertEqual(cleaner.callCount, 1)

        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(transcriber.callCount, 2, "only the tail is transcribed after release")
        XCTAssertEqual(cleaner.callCount, 2)
        let durations = transcriber.transcribedDurations
        XCTAssertLessThan(durations[1], 1.8, "the tail, not the whole 2.8 s clip")
        XCTAssertEqual(durations[0] + durations[1], 2.8, accuracy: 0.001, "segments cover the clip exactly")
        XCTAssertEqual(inserter.inserted, ["今日は。晴れです。"])
        XCTAssertEqual(metrics.records.first?.segmentCount, 2)
        XCTAssertEqual(metrics.records.first?.precomputedSegments, 1)
    }

    func testSegmentTranscriptionFailureFallsBackToWholeClipOnce() async {
        let pipeline = makeIncrementalPipeline()
        transcriber.responder = { clip in
            if clip.duration > 2.5 { return "全体" }
            throw TestError(message: "segment boom")
        }
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(inserter.inserted, ["全体。"])
        XCTAssertTrue(notices.isEmpty)
        XCTAssertEqual(metrics.records.count, 1)
        XCTAssertEqual(metrics.records.first?.segmentCount, 1)
        XCTAssertEqual(metrics.records.first?.precomputedSegments, 0)
        XCTAssertEqual(pipeline.state, .idle)
    }

    func testSegmentCleanupFailureKeepsThatSegmentRaw() async {
        let cleaner = FakeCleaner(.custom { text in
            if text == "今日は" { throw TestError(message: "cleaner boom") }
            return text + "。"
        })
        let pipeline = makeIncrementalPipeline(cleaner: cleaner)
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(inserter.inserted, ["今日は、晴れです。"])
        XCTAssertEqual(metrics.records.first?.cleanerFellBack, true)
        XCTAssertEqual(metrics.records.first?.segmentCount, 2)
    }

    func testTooShortRecordingDiscardsSegmentsAndNextRecordingIsClean() async {
        let pipeline = makeIncrementalPipeline()
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        await pipeline.waitForQueuedSegments()
        recorder.clip = FakeRecorder.makeClip(seconds: 0.1)
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()
        XCTAssertEqual(pipeline.state, .idle)
        XCTAssertTrue(inserter.inserted.isEmpty)
        XCTAssertTrue(metrics.records.isEmpty)

        // Next recording: B only, no pause.
        recorder.snapshotSamples = []
        recorder.clip = AudioClip(samples: Self.segmentB)
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(inserter.inserted, ["晴れです。"])
        XCTAssertEqual(metrics.records.first?.segmentCount, 1)
        XCTAssertEqual(metrics.records.first?.precomputedSegments, 0)
    }

    func testIncrementalDisabledMatchesSinglePass() async {
        recorder.clip = AudioClip(samples: Self.fullRecording)
        recorder.snapshotSamples = Self.midRecording
        transcriber.responder = Self.respondByAmplitude
        let cleaner = FakeCleaner(.custom { $0 + "。" })
        let pipeline = makePipeline(cleaner: cleaner, incremental: false, pollInterval: 0.01)
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        try? await Task.sleep(nanoseconds: 50_000_000)
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(transcriber.callCount, 1)
        XCTAssertEqual(cleaner.callCount, 1)
        XCTAssertEqual(inserter.inserted, ["全体。"])
        XCTAssertEqual(metrics.records.first?.segmentCount, 1)
    }

    func testAllSegmentsEmptyIsLoggedAsEmpty() async {
        let cleaner = FakeCleaner(.custom { $0 + "。" })
        let pipeline = makeIncrementalPipeline(cleaner: cleaner)
        transcriber.responder = { _ in "" }
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertTrue(inserter.inserted.isEmpty)
        XCTAssertEqual(cleaner.callCount, 0)
        XCTAssertEqual(metrics.records.map(\.outcome), ["empty"])
        XCTAssertEqual(metrics.records.first?.segmentCount, 2)
        XCTAssertEqual(notices, ["音声が検出されませんでした"])
        XCTAssertEqual(pipeline.state, .idle)
    }

    func testHangingSegmentJobTimesOutAndReturnsToIdle() async {
        let pipeline = makeIncrementalPipeline(transcriptionTimeout: 0.05)
        transcriber.stallSeconds = 1.5
        let start = Date()
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
        XCTAssertEqual(pipeline.state, .idle)
        XCTAssertTrue(inserter.inserted.isEmpty)
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices[0].contains("音声認識に失敗"))
        XCTAssertTrue(metrics.records.first?.outcome.hasPrefix("error:") == true)
    }

    func testMonitorFindsSegmentsWhileRecording() async {
        recorder.clip = AudioClip(samples: Self.fullRecording)
        recorder.snapshotSamples = Self.midRecording
        transcriber.responder = Self.respondByAmplitude
        let pipeline = makePipeline(cleaner: FakeCleaner(.custom { $0 + "。" }), pollInterval: 0.01)
        pipeline.handle(.pressed)
        let deadline = Date().addingTimeInterval(2)
        while transcriber.callCount == 0 && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(transcriber.callCount, 1, "the monitor queued the first segment before release")
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(inserter.inserted, ["今日は。晴れです。"])
        XCTAssertEqual(metrics.records.first?.segmentCount, 2)
    }

    // MARK: - Speculative tail (a segment is started before its pause is long enough to be certain)

    private static let shortPause = tone(0.3, 0)  // past the 0.25 s delay, short of the 0.6 s pause
    private static let speculating = segmentA + shortPause

    private func makeSpeculativePipeline() -> DictationPipeline {
        transcriber.responder = { clip in
            if clip.duration > 2.2 { return "全体" }
            return try Self.respondByAmplitude(clip)
        }
        recorder.snapshotSamples = Self.speculating
        let pipeline = makePipeline(cleaner: FakeCleaner(.custom { $0 + "。" }),
                                    speculativeDelay: 0.25, pollInterval: 1_000)
        return pipeline
    }

    func testSpeculationIsPromotedWhenNothingFollows() async {
        let pipeline = makeSpeculativePipeline()
        recorder.clip = AudioClip(samples: Self.segmentA + Self.tone(0.5, 0))
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        await pipeline.waitForQueuedSegments()
        XCTAssertEqual(transcriber.callCount, 1, "started during the short pause")
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(transcriber.callCount, 1, "the speculative result is the tail: no second pass")
        XCTAssertEqual(inserter.inserted, ["今日は。"])
        XCTAssertEqual(metrics.records.first?.segmentCount, 1)
        XCTAssertEqual(metrics.records.first?.precomputedSegments, 1)
    }

    func testSpeculationIsDiscardedWhenSpeechResumesBeforeTheNextScan() async {
        let pipeline = makeSpeculativePipeline()
        recorder.clip = AudioClip(samples: Self.speculating + Self.segmentB)
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        await pipeline.waitForQueuedSegments()
        XCTAssertEqual(transcriber.callCount, 1)

        recorder.snapshotSamples = Self.speculating + Self.segmentB  // speech resumed
        pipeline.scanForSegments()
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(transcriber.callCount, 2)
        XCTAssertEqual(inserter.inserted, ["全体。"], "the whole utterance, not the speculative part")
        XCTAssertEqual(metrics.records.first?.segmentCount, 1)
        XCTAssertEqual(metrics.records.first?.precomputedSegments, 0)
    }

    func testSpeculationIsDiscardedWhenSpeechArrivesBetweenScanAndRelease() async {
        let pipeline = makeSpeculativePipeline()
        recorder.clip = AudioClip(samples: Self.speculating + Self.segmentB)
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        await pipeline.waitForQueuedSegments()
        pipeline.handle(.released)  // no scan in between: the release check must catch it
        await pipeline.waitUntilIdle()

        XCTAssertEqual(transcriber.callCount, 2, "the speculation was not reused")
        XCTAssertEqual(inserter.inserted, ["全体。"])
        XCTAssertEqual(metrics.records.first?.precomputedSegments, 0)
    }

    func testSpeculationBecomesTheSegmentWhenThePauseReachesItsLength() async {
        let pipeline = makeSpeculativePipeline()
        recorder.clip = AudioClip(samples: Self.fullRecording)
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        await pipeline.waitForQueuedSegments()
        XCTAssertEqual(transcriber.callCount, 1)

        recorder.snapshotSamples = Self.midRecording  // the pause has now reached 0.8 s
        pipeline.scanForSegments()
        await pipeline.waitForQueuedSegments()
        XCTAssertEqual(transcriber.callCount, 1, "the boundary reuses the speculation instead of redoing it")
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(transcriber.callCount, 2)
        XCTAssertEqual(inserter.inserted, ["今日は。晴れです。"])
        XCTAssertEqual(metrics.records.first?.segmentCount, 2)
        XCTAssertEqual(metrics.records.first?.precomputedSegments, 1)
        XCTAssertEqual(transcriber.transcribedDurations[0] + transcriber.transcribedDurations[1], 2.8,
                       accuracy: 0.001, "segments still cover the clip exactly")
    }

    func testNoSpeculationWhenDisabled() async {
        transcriber.responder = Self.respondByAmplitude
        recorder.snapshotSamples = Self.speculating
        recorder.clip = AudioClip(samples: Self.segmentA + Self.tone(0.5, 0))
        let pipeline = makePipeline(cleaner: FakeCleaner(.custom { $0 + "。" }), speculativeDelay: nil, pollInterval: 1_000)
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        await pipeline.waitForQueuedSegments()
        XCTAssertEqual(transcriber.callCount, 0)
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(transcriber.callCount, 1)
        XCTAssertEqual(inserter.inserted, ["今日は。"])
        XCTAssertEqual(metrics.records.first?.precomputedSegments, 0)
    }

    func testPromotingAnUnfinishedSpeculationLeavesItUncounted() async {
        let pipeline = makeSpeculativePipeline()
        transcriber.stallSeconds = 0.15
        recorder.clip = AudioClip(samples: Self.segmentA + Self.tone(0.5, 0))
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        pipeline.handle(.released)  // the speculative job is still running
        await pipeline.waitUntilIdle()

        XCTAssertEqual(transcriber.callCount, 1)
        XCTAssertEqual(inserter.inserted, ["今日は。"])
        XCTAssertEqual(metrics.records.first?.segmentCount, 1)
        XCTAssertEqual(metrics.records.first?.precomputedSegments, 0, "it finished after the release")
    }

    func testSpeculationAfterAnEarlierBoundaryChainsInOrder() async {
        let pipeline = makeSpeculativePipeline()
        let clip = Self.segmentA + Self.pause + Self.segmentB + Self.tone(0.5, 0)
        recorder.clip = AudioClip(samples: clip)
        recorder.snapshotSamples = Self.segmentA + Self.pause + Self.segmentB + Self.shortPause
        pipeline.handle(.pressed)
        pipeline.scanForSegments()  // boundary after A, speculation for B
        await pipeline.waitForQueuedSegments()
        XCTAssertEqual(transcriber.callCount, 2)
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(transcriber.callCount, 2, "no pass after the release")
        XCTAssertEqual(inserter.inserted, ["今日は。晴れです。"])
        XCTAssertEqual(metrics.records.first?.segmentCount, 2)
        XCTAssertEqual(metrics.records.first?.precomputedSegments, 2)
    }

    func testFailedSpeculationWithNothingElseQueuedRunsOneWholePass() async {
        let pipeline = makeSpeculativePipeline()
        transcriber.responder = { _ in throw TestError(message: "boom") }
        recorder.clip = AudioClip(samples: Self.speculating + Self.segmentB)  // speech resumed
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        await pipeline.waitForQueuedSegments()
        XCTAssertEqual(transcriber.callCount, 1)
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(transcriber.callCount, 2, "the speculation plus one whole pass, not a tail pass and a repeat")
        XCTAssertTrue(metrics.records.first?.outcome.hasPrefix("error:") == true)
    }

    // MARK: - Settings

    func testApplyReplacesTheSettings() {
        let pipeline = makePipeline(cleanupEnabled: true, timeout: 3.0, incremental: true)
        let other = FakeCleaner(.returns("unused"))
        pipeline.apply(DictationSettings(isCleanupEnabled: false, cleaner: other, cleanerTimeout: 1.5,
                                         incrementalEnabled: false, transcriber: transcriber))

        XCTAssertFalse(pipeline.isCleanupEnabled)
        XCTAssertTrue((pipeline.cleaner as? FakeCleaner) === other)
        XCTAssertEqual(pipeline.cleanerTimeout, 1.5)
        XCTAssertFalse(pipeline.incrementalEnabled)
        XCTAssertFalse(pipeline.settings.isCleanupEnabled)
        XCTAssertEqual(pipeline.settings.cleanerTimeout, 1.5)
        XCTAssertFalse(pipeline.settings.incrementalEnabled)
    }

    /// Incremental mode captures the cleanup settings when the recording starts.
    private func dictateIncrementally(_ pipeline: DictationPipeline) async {
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()
    }

    func testCleanerAppliedWhileRecordingTakesEffectFromTheNextRecording() async {
        let first = FakeCleaner(.custom { $0 + "。" })
        let second = FakeCleaner(.custom { $0 + "！" })
        let pipeline = makeIncrementalPipeline(cleaner: first)
        pipeline.handle(.pressed)
        var settings = pipeline.settings
        settings.cleaner = second
        pipeline.apply(settings)
        pipeline.scanForSegments()
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(inserter.inserted, ["今日は。晴れです。"], "the recording in progress keeps its cleaner")
        XCTAssertEqual(first.callCount, 2)
        XCTAssertEqual(second.callCount, 0)

        await dictateIncrementally(pipeline)
        XCTAssertEqual(inserter.inserted.count, 2)
        XCTAssertEqual(first.callCount, 2)
        XCTAssertEqual(second.callCount, 2)
    }

    func testCleanupDisabledWhileRecordingTakesEffectFromTheNextRecording() async {
        let cleaner = FakeCleaner(.custom { $0 + "。" })
        let pipeline = makeIncrementalPipeline(cleaner: cleaner)
        pipeline.handle(.pressed)
        var settings = pipeline.settings
        settings.isCleanupEnabled = false
        pipeline.apply(settings)
        pipeline.scanForSegments()
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(inserter.inserted, ["今日は。晴れです。"], "the recording in progress stays cleaned")
        XCTAssertEqual(metrics.records.first?.cleanerUsed, true)

        await dictateIncrementally(pipeline)
        XCTAssertEqual(metrics.records.count, 2)
        XCTAssertEqual(metrics.records.last?.cleanerUsed, false)
        XCTAssertEqual(cleaner.callCount, 2, "not called for the second recording")
    }

    func testIncrementalDisabledWhileRecordingTakesEffectFromTheNextRecording() async {
        let pipeline = makeIncrementalPipeline()
        pipeline.handle(.pressed)
        var settings = pipeline.settings
        settings.incrementalEnabled = false
        pipeline.apply(settings)
        pipeline.scanForSegments()
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        XCTAssertEqual(inserter.inserted, ["今日は。晴れです。"], "the recording in progress stays incremental")
        XCTAssertEqual(metrics.records.first?.segmentCount, 2)

        await dictateIncrementally(pipeline)

        XCTAssertEqual(inserter.inserted.last, "全体。")
        XCTAssertEqual(metrics.records.last?.segmentCount, 1)
    }
}

@MainActor
private final class FakeLiveInput: LiveAudioInput {
    var events: [String] = []
    func beginRecording() { events.append("begin") }
    func updateRecording(_ samples: [Float]) { events.append("samples=\(samples.count)") }
    func cancelRecording() { events.append("cancel") }
}

extension DictationPipelineTests {
    func testLiveInputCancelsShortPressAndFinalizesNextClipOnce() async {
        let live = FakeLiveInput()
        let pipeline = DictationPipeline(
            recorder: recorder, transcriber: transcriber, liveInput: live,
            cleaner: FakeCleaner(.returns("整形済み")), inserter: inserter, metrics: metrics,
            segmentPollInterval: 60, notify: { XCTFail($0) })
        recorder.clip = FakeRecorder.makeClip(seconds: 0.1)
        pipeline.handle(.pressed)
        pipeline.handle(.released)
        XCTAssertEqual(live.events, ["begin", "cancel"])
        XCTAssertEqual(transcriber.callCount, 0)

        recorder.clip = FakeRecorder.makeClip(seconds: 2)
        recorder.snapshotSamples = Array(recorder.clip.samples.prefix(1600))
        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()
        XCTAssertEqual(live.events, ["begin", "cancel", "begin", "samples=1600"])
        XCTAssertEqual(transcriber.transcribedDurations, [2])
        XCTAssertEqual(inserter.inserted, ["整形済み"])
    }

    func testLiveInputDisabledUsesWholeClipOnly() async {
        let live = FakeLiveInput()
        let pipeline = DictationPipeline(
            recorder: recorder, transcriber: transcriber, liveInput: live,
            cleaner: FakeCleaner(.returns("整形済み")), inserter: inserter, metrics: metrics,
            incrementalEnabled: false, notify: { XCTFail($0) })
        pipeline.handle(.pressed)
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()
        XCTAssertTrue(live.events.isEmpty)
        XCTAssertEqual(transcriber.transcribedDurations, [1])
    }
}
