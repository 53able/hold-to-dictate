import XCTest
@testable import DictationCore
@testable import VoiceInputCore

final class MetricsTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("metrics-\(UUID().uuidString)/metrics.jsonl")
    }

    private func metric(_ latency: Double?, outcome: String = "pasted") -> DictationMetric {
        DictationMetric(releaseToOutputMs: latency, outcome: outcome)
    }

    func testSummarizeEmpty() {
        let s = Metrics.summarize([])
        XCTAssertNil(s.p50ReleaseToOutputMs)
        XCTAssertNil(s.p95ReleaseToOutputMs)
        XCTAssertEqual(s.pasteSuccessRate, 0)
        XCTAssertEqual(s.count, 0)
    }

    func testSummarizeNearestRank() {
        let ms = (1...10).map { metric(Double($0) * 100) }
        let s = Metrics.summarize(ms)
        XCTAssertEqual(s.p50ReleaseToOutputMs, 500)   // ceil(0.5*10)=5th
        XCTAssertEqual(s.p95ReleaseToOutputMs, 1000)  // ceil(0.95*10)=10th
        XCTAssertEqual(s.count, 10)
        XCTAssertEqual(s.pasteSuccessRate, 1.0)
    }

    func testSummarizeIgnoresNilLatencyAndComputesSuccessRate() {
        let ms = [
            metric(300),
            metric(100),
            metric(nil, outcome: "error:boom"),
            metric(200, outcome: "leftOnClipboard:secure input"),
        ]
        let s = Metrics.summarize(ms)
        XCTAssertEqual(s.p50ReleaseToOutputMs, 200)  // sorted [100,200,300], rank 2
        XCTAssertEqual(s.p95ReleaseToOutputMs, 300)
        XCTAssertEqual(s.pasteSuccessRate, 0.5)
        XCTAssertEqual(s.count, 4)
    }

    func testSingleSamplePercentiles() {
        let s = Metrics.summarize([metric(42)])
        XCTAssertEqual(s.p50ReleaseToOutputMs, 42)
        XCTAssertEqual(s.p95ReleaseToOutputMs, 42)
    }

    func testRecordAndLoadRoundTrip() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let metrics = Metrics(fileURL: url)
        let ts = Date(timeIntervalSince1970: 1_700_000_000)
        metrics.record(DictationMetric(timestamp: ts, audioSeconds: 2.5, releaseToOutputMs: 850,
                                       outcome: "pasted", cleanerUsed: true, charCount: 12))
        metrics.record(DictationMetric(timestamp: ts, outcome: "error:x"))
        metrics.flush()

        let loaded = Metrics.load(from: url)
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[0].timestamp, ts)
        XCTAssertEqual(loaded[0].audioSeconds, 2.5)
        XCTAssertEqual(loaded[0].releaseToOutputMs, 850)
        XCTAssertEqual(loaded[0].outcome, "pasted")
        XCTAssertTrue(loaded[0].cleanerUsed)
        XCTAssertEqual(loaded[0].charCount, 12)
        XCTAssertNil(loaded[1].releaseToOutputMs)

        let text = try? String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(text?.split(separator: "\n").count, 2)
    }

    func testAppendAcrossInstances() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let a = Metrics(fileURL: url)
        a.record(metric(1)); a.flush()
        let b = Metrics(fileURL: url)
        b.record(metric(2)); b.flush()
        XCTAssertEqual(Metrics.load(from: url).count, 2)
    }

    func testLoadMissingFileAndSkipsCorruptLines() throws {
        XCTAssertTrue(Metrics.load(from: tempURL()).isEmpty)

        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let metrics = Metrics(fileURL: url)
        metrics.record(metric(5)); metrics.flush()
        let handle = try FileHandle(forWritingTo: url)
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: Data("not json\n".utf8))
        try handle.close()
        metrics.record(metric(6)); metrics.flush()
        XCTAssertEqual(Metrics.load(from: url).count, 2)
    }

    func testEmptyDictationsAreNotCountedAsPasteFailures() {
        let ms = [DictationMetric(outcome: "pasted"), DictationMetric(outcome: "empty"), DictationMetric(outcome: "empty")]
        let s = Metrics.summarize(ms)
        XCTAssertEqual(s.pasteSuccessRate, 1.0)
        XCTAssertEqual(s.emptyCount, 2)
        XCTAssertEqual(s.count, 3)
        XCTAssertEqual(Metrics.summarize([DictationMetric(outcome: "empty")]).pasteSuccessRate, 0)
    }
}
