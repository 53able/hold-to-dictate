import Foundation
import DictationCore

public struct MetricsSummary: Sendable {
    public var p50ReleaseToOutputMs: Double?
    public var p95ReleaseToOutputMs: Double?
    public var pasteSuccessRate: Double
    public var count: Int
    /// Dictations where nothing was recognized (silence/noise). Not counted as paste failures.
    public var emptyCount: Int
}

/// Append-only JSONL log of dictation metrics.
public final class Metrics: @unchecked Sendable {
    private let fileURL: URL
    private let queue = DispatchQueue(label: "VoiceInput.Metrics")

    public init(fileURL: URL? = nil) {
        let url = fileURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/VoiceInput/metrics.jsonl")
        self.fileURL = url
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    public func record(_ m: DictationMetric) {
        queue.async { [fileURL] in
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard var data = try? encoder.encode(m) else { return }
            data.append(0x0A)
            let fm = FileManager.default
            if !fm.fileExists(atPath: fileURL.path) {
                fm.createFile(atPath: fileURL.path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }

    /// Blocks until all queued writes have completed.
    public func flush() {
        queue.sync {}
    }

    public static func summarize(_ ms: [DictationMetric]) -> MetricsSummary {
        let latencies = ms.compactMap(\.releaseToOutputMs).sorted()
        let pasted = ms.filter { $0.outcome == "pasted" }.count
        let empty = ms.filter { $0.outcome == "empty" }.count
        let attempts = ms.count - empty
        return MetricsSummary(
            p50ReleaseToOutputMs: nearestRank(latencies, percentile: 50),
            p95ReleaseToOutputMs: nearestRank(latencies, percentile: 95),
            pasteSuccessRate: attempts == 0 ? 0 : Double(pasted) / Double(attempts),
            count: ms.count,
            emptyCount: empty)
    }

    public static func load(from url: URL) -> [DictationMetric] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return data.split(separator: 0x0A).compactMap { line in
            try? decoder.decode(DictationMetric.self, from: Data(line))
        }
    }

    private static func nearestRank(_ sorted: [Double], percentile: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        let rank = Int((percentile / 100 * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }
}

extension Metrics: MetricsSink {}
