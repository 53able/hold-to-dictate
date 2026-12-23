import XCTest
@testable import DictationCore

final class CorrectionRulesTests: XCTestCase {
    func testApplyPrefersLongestMatchAndDoesNotCascade() {
        let entries = [
            DictionaryEntry(wrong: "ありがと", right: "AAA"),
            DictionaryEntry(wrong: "ありがとう", right: "感謝"),
            DictionaryEntry(wrong: "感謝", right: "XX"),
        ]
        XCTAssertEqual(CorrectionRules.apply("ありがとうございます", entries: entries), "感謝ございます")
    }

    func testUnusableEntriesAreIgnored() {
        XCTAssertFalse(CorrectionRules.isUsable(DictionaryEntry(wrong: "あ", right: "い")))
        XCTAssertFalse(CorrectionRules.isUsable(DictionaryEntry(wrong: "同じ", right: "同じ")))
        XCTAssertEqual(CorrectionRules.apply("あいう", entries: [DictionaryEntry(wrong: "あ", right: "x")]), "あいう")
    }

    func testExtractPairsLearnsSubstitutionOnly() {
        let pairs = CorrectionRules.extractPairs(original: "今日はクロードを使う", corrected: "今日はClaudeを使う")
        XCTAssertTrue(pairs.contains { $0.right.contains("Claude") && $0.wrong.contains("クロード") })
        XCTAssertTrue(CorrectionRules.extractPairs(original: "abc", corrected: "abc").isEmpty)
    }

    func testExtractPairsIgnoresNearTotalRewrite() {
        XCTAssertTrue(CorrectionRules.extractPairs(original: "おはようございます", corrected: "全く違う文章です").isEmpty)
    }
}

final class TranscriptJoinerTests: XCTestCase {
    func testJoinSkipsEmptyAndSpacesOnlyAsciiJunctions() {
        XCTAssertEqual(TranscriptJoiner.join(["hello", " ", "world", "日本語"]), "hello world日本語")
    }

    func testDictationSegmentsGetCommaBetweenBareJapaneseClauses() {
        XCTAssertEqual(TranscriptJoiner.joinDictationSegments(["共有します", "リリースは"]), "共有します、リリースは")
        XCTAssertEqual(TranscriptJoiner.joinDictationSegments(["共有します。", "リリースは"]), "共有します。リリースは")
    }
}

final class SpeechGateTests: XCTestCase {
    func testSilenceAndSingleClickAreNotSpeech() {
        XCTAssertTrue(SpeechGate.isSilent([Float](repeating: 0, count: 16_000)))
        var click = [Float](repeating: 0, count: 16_000)
        for i in 0..<480 { click[i] = 0.5 }
        XCTAssertTrue(SpeechGate.isSilent(click))
    }

    func testSustainedToneIsSpeech() {
        XCTAssertFalse(SpeechGate.isSilent([Float](repeating: 0.1, count: 16_000)))
    }
}

final class SegmentPlannerTests: XCTestCase {
    private func tone(_ sec: Double) -> [Float] { [Float](repeating: 0.1, count: Int(sec * 16_000)) }
    private func silence(_ sec: Double) -> [Float] { [Float](repeating: 0, count: Int(sec * 16_000)) }

    func testBoundaryAfterSpeechThenPause() {
        let samples = tone(1.0) + silence(0.8) + tone(1.0)
        let b = SegmentPlanner().boundaries(in: samples)
        XCTAssertEqual(b.count, 1)
        // inside the pause, tailPadding (0.2 s) after the last speech frame
        XCTAssertEqual(Double(b[0]) / 16_000, 1.2, accuracy: 0.05)
    }

    func testShortPauseOrNoSpeechYieldsNoBoundary() {
        XCTAssertTrue(SegmentPlanner().boundaries(in: tone(1.0) + silence(0.3) + tone(1.0)).isEmpty)
        XCTAssertTrue(SegmentPlanner().boundaries(in: silence(3.0)).isEmpty)
    }

    func testScanIsResumable() {
        let samples = tone(1.0) + silence(0.8) + tone(1.0)
        let planner = SegmentPlanner()
        var scan = SegmentPlanner.Scan()
        XCTAssertNil(planner.advance(&scan, over: Array(samples.prefix(20_000))))
        XCTAssertEqual(planner.advance(&scan, over: samples), planner.boundaries(in: samples).first)
    }
}

final class CleanupPolicyTests: XCTestCase {
    func testModelTimeoutAlwaysBelowPipelineTimeout() {
        for mode in CleanupMode.allCases where mode.usesModel {
            XCTAssertLessThan(CleanupPolicy.modelTimeout(mode)!, CleanupPolicy.pipelineTimeout(mode))
        }
        XCTAssertNil(CleanupPolicy.modelTimeout(.off))
    }
}

final class TimeoutRaceTests: XCTestCase {
    func testOperationWinsWhenFast() async throws {
        let v = try await raceWithTimeout(seconds: 2) { 42 }
        XCTAssertEqual(v, 42)
    }

    func testTimesOutEvenIfOperationIgnoresCancellation() async {
        do {
            _ = try await raceWithTimeout(seconds: 0.1) { () -> Int in
                await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }  // never resumes
                return 0
            }
            XCTFail("expected timeout")
        } catch {
            XCTAssertTrue(error is OperationTimeoutError)
        }
    }
}

// MARK: - Pipeline

private final class FakeRecorder: AudioRecording {
    var clip: AudioClip
    init(seconds: Double) { clip = AudioClip(samples: [Float](repeating: 0.1, count: Int(seconds * 16_000))) }
    func start() throws {}
    func stop() -> AudioClip { clip }
    func snapshot() -> [Float] { clip.samples }
}
private struct FakeTranscriber: Transcriber {
    let text: String
    func prepare() async throws {}
    func transcribe(_ clip: AudioClip, language: String?) async throws -> String { text }
}
@MainActor
private final class FakeLiveInput: LiveAudioInput {
    private(set) var recordingsStarted = 0
    func beginRecording() { recordingsStarted += 1 }
    func updateRecording(_ samples: [Float]) {}
    func cancelRecording() {}
}
private struct FakeCleaner: Cleaner {
    var result: Result<String, Error>
    func clean(_ text: String) async throws -> String { try result.get() }
}
private final class FakeInserter: TextInserter, @unchecked Sendable {
    var inserted: [String] = []
    func insert(_ text: String) async -> InsertOutcome { inserted.append(text); return .pasted }
}
private final class FakeMetrics: MetricsSink, @unchecked Sendable {
    var recorded: [DictationMetric] = []
    func record(_ m: DictationMetric) { recorded.append(m) }
}
private struct Boom: Error {}

@MainActor
final class DictationPipelineTests: XCTestCase {
    private func run(seconds: Double = 1, transcript: String, cleaner: Result<String, Error>,
                     cleanup: Bool = true) async -> (inserted: [String], notes: [String], metrics: [DictationMetric], state: DictationState) {
        let inserter = FakeInserter(), metrics = FakeMetrics()
        var notes: [String] = []
        let p = DictationPipeline(
            recorder: FakeRecorder(seconds: seconds), transcriber: FakeTranscriber(text: transcript),
            cleaner: FakeCleaner(result: cleaner), inserter: inserter, metrics: metrics,
            isCleanupEnabled: cleanup, incrementalEnabled: false, notify: { notes.append($0) })
        p.handle(.pressed)
        XCTAssertEqual(p.state, .recording)
        p.handle(.released)
        await p.waitUntilIdle()
        return (inserter.inserted, notes, metrics.recorded, p.state)
    }

    func testCleanedTextIsInserted() async {
        let r = await run(transcript: "えーと こんにちは", cleaner: .success("こんにちは。"))
        XCTAssertEqual(r.inserted, ["こんにちは。"])
        XCTAssertEqual(r.state, .idle)
        XCTAssertEqual(r.metrics.first?.outcome, "pasted")
    }

    func testCleanerFailureFallsBackToRawTranscript() async {
        let r = await run(transcript: "こんにちは", cleaner: .failure(Boom()))
        XCTAssertEqual(r.inserted, ["こんにちは"])
        XCTAssertEqual(r.metrics.first?.cleanerFellBack, true)
    }

    func testCleanupDisabledInsertsRawTranscript() async {
        let r = await run(transcript: "こんにちは", cleaner: .success("使われない"), cleanup: false)
        XCTAssertEqual(r.inserted, ["こんにちは"])
    }

    func testEmptyTranscriptInsertsNothingAndNotifies() async {
        let r = await run(transcript: "  ", cleaner: .success("x"))
        XCTAssertTrue(r.inserted.isEmpty)
        XCTAssertEqual(r.metrics.first?.outcome, "empty")
        XCTAssertFalse(r.notes.isEmpty)
    }

    func testTooShortRecordingIsDiscarded() async {
        let r = await run(seconds: 0.1, transcript: "こんにちは", cleaner: .success("x"))
        XCTAssertTrue(r.inserted.isEmpty)
        XCTAssertTrue(r.metrics.isEmpty)
        XCTAssertEqual(r.state, .idle)
    }

    func testModelSwitchPreservesInFlightIncrementalRecording() async {
        await assertModelSwitchKeepsInFlightRecording(incremental: true)
    }

    func testModelSwitchPreservesInFlightWholeClipRecording() async {
        await assertModelSwitchKeepsInFlightRecording(incremental: false)
    }

    func testModelSwitchPreservesInFlightRecordingWithLiveInput() async {
        let liveInput = FakeLiveInput()
        await assertModelSwitchKeepsInFlightRecording(incremental: true, liveInput: liveInput)
        XCTAssertEqual(liveInput.recordingsStarted, 1)
    }

    private func assertModelSwitchKeepsInFlightRecording(
        incremental: Bool, liveInput: FakeLiveInput? = nil, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let inserter = FakeInserter()
        let pipeline = DictationPipeline(
            recorder: FakeRecorder(seconds: 1), transcriber: FakeTranscriber(text: "旧モデル"),
            liveInput: liveInput, cleaner: FakeCleaner(result: .failure(Boom())),
            inserter: inserter, metrics: FakeMetrics(), isCleanupEnabled: false, incrementalEnabled: incremental,
            notify: { XCTFail("Unexpected notice: \($0)", file: file, line: line) }
        )
        pipeline.handle(.pressed)
        XCTAssertEqual(pipeline.state, .recording, file: file, line: line)

        var settings = pipeline.settings
        settings.transcriber = FakeTranscriber(text: "新モデル")
        settings.liveInput = nil
        pipeline.apply(settings)

        pipeline.handle(.released)
        await pipeline.waitUntilIdle()
        XCTAssertEqual(inserter.inserted, ["旧モデル"], file: file, line: line)

        pipeline.handle(.pressed)
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()
        XCTAssertEqual(inserter.inserted.last, "新モデル", file: file, line: line)
    }
}
