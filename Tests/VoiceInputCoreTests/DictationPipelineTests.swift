import XCTest
@testable import VoiceInputCore

private struct TestError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class FakeRecorder: AudioRecording {
    var clip: AudioClip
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
}

private final class FakeTranscriber: Transcriber, @unchecked Sendable {
    var result: Result<String, Error> = .success("えーと今日は晴れです")
    /// Seconds to stall before answering. Deliberately ignores task cancellation.
    var stallSeconds: Double?
    private(set) var callCount = 0
    func prepare() async throws {}
    func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        callCount += 1
        if let stallSeconds {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + stallSeconds) { c.resume() }
            }
        }
        return try result.get()
    }
}

private final class FakeCleaner: Cleaner, @unchecked Sendable {
    enum Behavior { case returns(String), throwsError, sleeps(seconds: Double) }
    var behavior: Behavior
    private(set) var callCount = 0
    init(_ behavior: Behavior) { self.behavior = behavior }
    func clean(_ text: String) async throws -> String {
        callCount += 1
        switch behavior {
        case .returns(let s): return s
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
        blocker: @escaping () -> String? = { nil }
    ) -> DictationPipeline {
        DictationPipeline(
            recorder: recorder,
            transcriber: transcriber,
            cleaner: cleaner,
            inserter: inserter,
            metrics: metrics,
            isCleanupEnabled: cleanupEnabled,
            cleanerTimeout: timeout,
            transcriptionTimeout: transcriptionTimeout,
            transcriptionTimeoutPerAudioSecond: perAudioSecond,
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
}
