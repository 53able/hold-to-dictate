import XCTest
@testable import DictationCore

@MainActor
final class DictationBehaviorTests: XCTestCase {
    func testDictationInsertsCleanedTextOnceAndReturnsToIdle() async {
        let insertion = InsertionSpy()
        let pipeline = makePipeline(
            recognizer: Recognizer(.success("えーと、こんにちは")),
            cleanup: { $0.replacingOccurrences(of: "えーと、", with: "") + "。" },
            insertion: insertion
        )

        await dictate(pipeline)

        let texts = await insertion.texts
        XCTAssertEqual(texts, ["こんにちは。"])
    }

    func testCleanupFailurePreservesTheRawTranscript() async {
        let insertion = InsertionSpy()
        let pipeline = makePipeline(
            recognizer: Recognizer(.success("録音した内容")),
            cleanup: { _ in throw StubError.unavailable },
            insertion: insertion
        )

        await dictate(pipeline)

        let texts = await insertion.texts
        XCTAssertEqual(texts, ["録音した内容"])
    }

    func testEmptyAndFailedRecognitionDoNotInsertStaleTextAndNextDictationRecovers() async {
        let insertion = InsertionSpy()
        let pipeline = makePipeline(
            recognizer: Recognizer(.success("前回"), .success(" \n"), .failure(.unavailable), .success("復帰")),
            insertion: insertion
        )

        await dictate(pipeline)
        await dictate(pipeline)
        await dictate(pipeline)
        let beforeRecovery = await insertion.texts
        XCTAssertEqual(beforeRecovery, ["前回"])

        await dictate(pipeline)
        let afterRecovery = await insertion.texts
        XCTAssertEqual(afterRecovery, ["前回", "復帰"])
    }

    func testIncrementalDictationReusesTheSegmentRecognizedBeforeRelease() async throws {
        let speech = [Float](repeating: 0.1, count: 16_000)
        let pause = [Float](repeating: 0, count: 12_800)
        let samples = speech + pause + speech
        let recognizer = Recognizer(.success("前半"), .success("後半"))
        let insertion = InsertionSpy()
        let pipeline = makePipeline(
            recorder: RecorderStub(samples: samples),
            recognizer: recognizer,
            insertion: insertion,
            incremental: true
        )

        pipeline.handle(.pressed)
        pipeline.scanForSegments()
        await pipeline.waitForQueuedSegments()

        let beforeRelease = await recognizer.clipSizes
        XCTAssertEqual(beforeRelease.count, 1)
        XCTAssertLessThan(try XCTUnwrap(beforeRelease.first), samples.count)
        let prematureInsertions = await insertion.texts
        XCTAssertEqual(prematureInsertions, [])

        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        let clipSizes = await recognizer.clipSizes
        let texts = await insertion.texts
        XCTAssertEqual(clipSizes.count, 2)
        XCTAssertEqual(clipSizes.reduce(0, +), samples.count)
        XCTAssertEqual(texts, ["前半、後半"])
        XCTAssertEqual(pipeline.state, .idle)
    }

    private func makePipeline(
        recorder: RecorderStub = RecorderStub(samples: [Float](repeating: 0.1, count: 16_000)),
        recognizer: Recognizer,
        cleanup: (@Sendable (String) throws -> String)? = nil,
        insertion: InsertionSpy,
        incremental: Bool = false
    ) -> DictationPipeline {
        DictationPipeline(
            recorder: recorder,
            transcriber: recognizer,
            cleaner: CleanerStub(transform: cleanup ?? { _ in "unexpected cleanup" }),
            inserter: insertion,
            metrics: DiscardMetrics(),
            isCleanupEnabled: cleanup != nil,
            incrementalEnabled: incremental,
            speculativeDelay: nil,
            // The incremental test drives scans before the background poll can run.
            segmentPollInterval: 60,
            notify: { _ in }
        )
    }

    private func dictate(_ pipeline: DictationPipeline, file: StaticString = #filePath, line: UInt = #line) async {
        pipeline.handle(.pressed)
        XCTAssertEqual(pipeline.state, .recording, file: file, line: line)
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()
        XCTAssertEqual(pipeline.state, .idle, file: file, line: line)
    }
}

private enum StubError: Error {
    case unavailable, unexpectedTranscription
}

private final class RecorderStub: AudioRecording {
    let samples: [Float]

    init(samples: [Float]) { self.samples = samples }
    func start() throws {}
    func stop() -> AudioClip { AudioClip(samples: samples) }
    func snapshot() -> [Float] { samples }
}

private actor Recognizer: Transcriber {
    private let responses: [Result<String, StubError>]
    private(set) var clipSizes: [Int] = []

    init(_ responses: Result<String, StubError>...) { self.responses = responses }
    func prepare() async throws {}
    func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        let index = clipSizes.count
        clipSizes.append(clip.samples.count)
        guard index < responses.count else { throw StubError.unexpectedTranscription }
        return try responses[index].get()
    }
}

private struct CleanerStub: Cleaner {
    let transform: @Sendable (String) throws -> String
    func clean(_ text: String) async throws -> String { try transform(text) }
}

private actor InsertionSpy: TextInserter {
    private(set) var texts: [String] = []
    func insert(_ text: String) async -> InsertOutcome {
        texts.append(text)
        return .pasted
    }
}

private struct DiscardMetrics: MetricsSink {
    func record(_ m: DictationMetric) {}
}
