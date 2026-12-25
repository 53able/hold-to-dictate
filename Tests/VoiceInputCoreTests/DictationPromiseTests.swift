import DictationCore
import XCTest

@MainActor
final class DictationPromiseTests: XCTestCase {
    // README.md「最初の音声入力」3 と docs/usage.md「音声入力の設定」: 認識結果を整形して貼り付ける。
    func testCleanedTextIsPastedExactlyOnceAndDictationReturnsToIdle() async {
        let inserter = DictationInserter()
        let pipeline = makePipeline(
            recognizer: DictationRecognizer { _ in "えーと、こんにちは" },
            cleanup: { $0.replacingOccurrences(of: "えーと、", with: "") + "。" },
            inserter: inserter
        )

        await dictate(pipeline)

        let texts = await inserter.texts
        XCTAssertEqual(texts, ["こんにちは。"])
    }

    // docs/usage.md「音声入力の設定」: 整形が失敗した場合は認識結果の原文を貼り付ける。
    func testRawTranscriptIsPastedWhenCleanupFails() async {
        let inserter = DictationInserter()
        let pipeline = makePipeline(
            recognizer: DictationRecognizer { _ in "録音した内容" },
            cleanup: { _ in throw DictationFailure() },
            inserter: inserter
        )

        await dictate(pipeline)

        let texts = await inserter.texts
        XCTAssertEqual(texts, ["録音した内容"])
    }

    // README.md「最初の音声入力」3: 貼り付けるのはそのとき話した内容の認識結果。
    func testEmptyOrFailedRecognitionPastesNoStaleTextAndNextDictationWorks() async {
        let inserter = DictationInserter()
        let recorder = DictationRecorder(samples: speech(0.1))
        let pipeline = makePipeline(
            recorder: recorder,
            recognizer: DictationRecognizer { clip in
                switch clip.samples.first {
                case 0.1: return "前回"
                case 0.2: return " \n"
                case 0.3: throw DictationFailure()
                default: return "復帰"
                }
            },
            inserter: inserter
        )

        await dictate(pipeline)
        recorder.samples = speech(0.2)
        await dictate(pipeline)
        recorder.samples = speech(0.3)
        await dictate(pipeline)
        let beforeRecovery = await inserter.texts
        XCTAssertEqual(beforeRecovery, ["前回"])

        recorder.samples = speech(0.4)
        await dictate(pipeline)
        let afterRecovery = await inserter.texts
        XCTAssertEqual(afterRecovery, ["前回", "復帰"])
    }

    // docs/usage.md「音声入力の設定」: どれかの区間の認識に失敗した場合は録音全体を処理し直す。
    func testWholeRecordingIsReprocessedWhenAnEarlySegmentFails() async {
        let inserter = DictationInserter()
        // 渡された音声に含まれる発話で結果が決まる。区間が黙って落ちると結果が欠ける。
        let recognizer = DictationRecognizer(failFirst: true) { clip in
            switch (clip.samples.contains(0.1), clip.samples.contains(0.2)) {
            case (true, true): return "録音全体"
            case (true, false): return "前半"
            default: return "後半"
            }
        }
        let pipeline = makePipeline(
            recorder: DictationRecorder(samples: twoPhrases()),
            recognizer: recognizer,
            inserter: inserter,
            incremental: true
        )

        pipeline.handle(.pressed)
        await waitForRecognition(recognizer)
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        let texts = await inserter.texts
        XCTAssertEqual(texts, ["録音全体"])
    }

    // docs/usage.md「音声入力の設定」: 録音中に区間を認識しておき、離した後は最後の区間だけを処理する。
    func testSegmentRecognizedBeforeReleaseIsReusedAfterRelease() async {
        let inserter = DictationInserter()
        let recognizer = DictationRecognizer { clip in
            switch (clip.samples.contains(0.1), clip.samples.contains(0.2)) {
            case (true, false): return "前半"
            case (false, true): return "後半"
            default: return "区間を再利用していない"
            }
        }
        let pipeline = makePipeline(
            recorder: DictationRecorder(samples: twoPhrases()),
            recognizer: recognizer,
            inserter: inserter,
            incremental: true
        )

        pipeline.handle(.pressed)
        await waitForRecognition(recognizer)
        let beforeRelease = await inserter.texts
        XCTAssertEqual(beforeRelease, [])
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()

        let texts = await inserter.texts
        XCTAssertEqual(texts, ["前半、後半"])
    }

    // README.md「最初の音声入力」: 0.3 秒未満の録音は無視する。
    func testRecordingShorterThanThreeTenthsOfASecondIsIgnored() async {
        let inserter = DictationInserter()
        let recorder = DictationRecorder(samples: [Float](repeating: 0.1, count: 4_799))
        let pipeline = makePipeline(
            recorder: recorder,
            recognizer: DictationRecognizer { _ in "認識結果" },
            inserter: inserter
        )

        await dictate(pipeline)
        let tooShort = await inserter.texts
        XCTAssertEqual(tooShort, [])

        recorder.samples = [Float](repeating: 0.1, count: 4_800)
        await dictate(pipeline)
        let longEnough = await inserter.texts
        XCTAssertEqual(longEnough, ["認識結果"])
    }

    private func speech(_ level: Float) -> [Float] {
        [Float](repeating: level, count: 16_000)
    }

    /// 1 秒の発話、0.8 秒の無音、1 秒の発話。
    private func twoPhrases() -> [Float] {
        speech(0.1) + [Float](repeating: 0, count: 12_800) + speech(0.2)
    }

    private func makePipeline(
        recorder: DictationRecorder = DictationRecorder(samples: [Float](repeating: 0.1, count: 16_000)),
        recognizer: DictationRecognizer,
        cleanup: (@Sendable (String) throws -> String)? = nil,
        inserter: DictationInserter,
        incremental: Bool = false
    ) -> DictationPipeline {
        DictationPipeline(
            recorder: recorder,
            transcriber: recognizer,
            cleaner: DictationCleaner(transform: cleanup ?? { $0 }),
            inserter: inserter,
            metrics: DictationMetricsDiscard(),
            isCleanupEnabled: cleanup != nil,
            incrementalEnabled: incremental,
            speculativeDelay: nil,
            segmentPollInterval: 0.01,
            notify: { _ in }
        )
    }

    private func dictate(_ pipeline: DictationPipeline) async {
        pipeline.handle(.pressed)
        pipeline.handle(.released)
        await pipeline.waitUntilIdle()
        XCTAssertEqual(pipeline.state, .idle)
    }

    /// キーを押している間の先行認識が始まるまで、最大 0.4 秒待つ。
    private func waitForRecognition(_ recognizer: DictationRecognizer) async {
        for _ in 0..<80 {
            if await recognizer.started { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("録音中に認識が始まらなかった")
    }
}

private struct DictationFailure: Error {}

private final class DictationRecorder: AudioRecording {
    var samples: [Float]

    init(samples: [Float]) { self.samples = samples }
    func start() throws {}
    func stop() -> AudioClip { AudioClip(samples: samples) }
    func snapshot() -> [Float] { samples }
}

private actor DictationRecognizer: Transcriber {
    private(set) var started = false
    private var failNext: Bool
    private let respond: @Sendable (AudioClip) throws -> String

    init(failFirst: Bool = false, respond: @escaping @Sendable (AudioClip) throws -> String) {
        failNext = failFirst
        self.respond = respond
    }

    func prepare() async throws {}

    func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        started = true
        if failNext {
            failNext = false
            throw DictationFailure()
        }
        return try respond(clip)
    }
}

private struct DictationCleaner: Cleaner {
    let transform: @Sendable (String) throws -> String
    func clean(_ text: String) async throws -> String { try transform(text) }
}

private actor DictationInserter: TextInserter {
    private(set) var texts: [String] = []

    func insert(_ text: String) async -> InsertOutcome {
        texts.append(text)
        return .pasted
    }
}

private struct DictationMetricsDiscard: MetricsSink {
    func record(_ m: DictationMetric) {}
}
