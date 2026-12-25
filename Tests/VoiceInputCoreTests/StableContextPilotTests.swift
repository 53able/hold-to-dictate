#if compiler(>=6.2)
import AVFoundation
import DictationCore
import XCTest
@testable import VoiceInputCore

@available(macOS 26, *)
@MainActor
final class StableContextPilotTests: XCTestCase {
    private typealias Piece = MinutesConfirmation.Piece

    private struct Candidate: Sendable {
        let pieces: [Piece]
        let stableCount: Int
        var stable: [Piece] { Array(pieces.prefix(stableCount)) }
    }

    private actor PairCollector {
        private var previous: Candidate?
        private(set) var pairs: [(initial: Candidate, updated: Candidate)] = []

        func observe(_ request: MinutesConfirmation.Request) {
            let current = Candidate(pieces: request.pieces, stableCount: request.stableCount)
            defer { previous = current }
            guard pairs.count < 8, let prior = previous, prior.stable == current.stable,
                  prior.pieces.count > prior.stableCount, current.pieces.count > current.stableCount,
                  !current.pieces.starts(with: prior.pieces), pairs.last?.initial.stable != current.stable else { return }
            pairs.append((prior, current))
        }
    }

    private struct Observation {
        let choice: Int?
        let disposition: MinutesConfirmation.Resolution?
        let elapsed: Duration
    }

    private struct RecordedPiece: Codable {
        let start: Int
        let end: Int
        let text: String

        var piece: Piece { Piece(audioRange: start..<end, text: text) }

        init(_ piece: Piece) {
            start = piece.audioRange.lowerBound
            end = piece.audioRange.upperBound
            text = piece.text
        }
    }

    private struct RecordedRequest: Codable {
        let atMs: Int
        let stableCount: Int
        let previousText: String?
        let pieces: [RecordedPiece]

        var candidate: Candidate { Candidate(pieces: pieces.map(\.piece), stableCount: stableCount) }
    }

    private struct Boundary: Hashable {
        let spanStart: Int
        let end: Int
    }

    private enum GoldOutcome: String, Hashable {
        case correct, early, missed, wrongBoundary, correctWait, error, deadline, unlabelled
    }

    private actor DelayedCollector {
        private(set) var requests: [RecordedRequest] = []

        func observe(_ request: MinutesConfirmation.Request, since start: ContinuousClock.Instant) {
            let duration = start.duration(to: .now).components
            let atMs = Int(duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000)
            requests.append(RecordedRequest(atMs: atMs, stableCount: request.stableCount,
                                            previousText: request.previousText,
                                            pieces: request.pieces.map(RecordedPiece.init)))
        }
    }

    func testCaptureDelayedBoundaryRequests() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["HTD_STABLE_CONTEXT_AUDIO"], let trace = env["HTD_STABLE_CONTEXT_TRACE"] else {
            throw XCTSkip("Opt-in real delay capture")
        }
        let traceURL = URL(fileURLWithPath: trace)
        XCTAssertFalse(FileManager.default.fileExists(atPath: traceURL.path))
        let model = MinutesJudge()
        guard model.isAvailable else { throw XCTSkip("The on-device judgment model is unavailable") }
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let endpoint: Int64 = 155 * 16_000
        XCTAssertGreaterThanOrEqual(file.length, endpoint)
        let apple = AppleSpeechTranscriber()
        try await apple.prepare()
        let capture = TestCapture()
        let collector = DelayedCollector()
        let start = ContinuousClock.now
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: capture, judge: { request in
                await collector.observe(request, since: start)
                return try await model.decide(request)
            }, now: { .now }, automaticUpdates: true,
            activityFactory: { try SoundAnalysisMinutesVoiceActivity(onUpdate: $0, onFailure: $1) },
            judgmentPrewarming: model.setPrewarming
        )
        try coordinator.start(mode: .contextual, transcriber: apple, language: "ja")
        defer { coordinator.stop() }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1_600))
        while file.framePosition < endpoint, coordinator.snapshot.isRecording {
            try file.read(into: buffer, frameCount: 1_600)
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            try await Task.sleep(until: start.advanced(by: .microseconds(file.framePosition * 1_000_000 / 16_000)),
                                 clock: .continuous)
            capture.addSamples(samples)
        }
        XCTAssertEqual(file.framePosition, endpoint)
        coordinator.stop()
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while coordinator.snapshot.isFinishing && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let requests = await collector.requests
        XCTAssertFalse(requests.isEmpty)
        try JSONEncoder().encode(requests).write(to: traceURL, options: .withoutOverwriting)
        print("stable-context delayed capture requests", requests.count)
    }

    func testLabelledDelayedBoundaries() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let trace = env["HTD_STABLE_CONTEXT_TRACE"], let labels = env["HTD_STABLE_CONTEXT_LABELS"] else {
            throw XCTSkip("Opt-in comparison of labelled delayed boundaries")
        }
        let model = MinutesJudge()
        guard model.isAvailable else { throw XCTSkip("The on-device judgment model is unavailable") }
        let requests = try JSONDecoder().decode([RecordedRequest].self, from: Data(contentsOf: URL(fileURLWithPath: trace)))
        var gold: [Boundary: Bool] = [:]
        for row in try String(contentsOfFile: labels, encoding: .utf8).split(whereSeparator: \.isNewline) {
            let fields = row.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count == 3, let start = Int(fields[0]), let end = Int(fields[1]),
                  let expected = Int(fields[2]), start >= 0, start < end, (0...1).contains(expected) else {
                XCTFail("Invalid delayed boundary label: \(row)")
                return
            }
            XCTAssertNil(gold.updateValue(expected == 1, forKey: Boundary(spanStart: start, end: end)))
        }
        var candidatesByBoundary: [Boundary: [RecordedRequest]] = [:]
        var observedPrefixes: Set<Boundary> = []
        for request in requests {
            guard request.stableCount > 0, request.stableCount <= request.pieces.count else { continue }
            let start = request.pieces[0].start
            for piece in request.pieces.prefix(request.stableCount) {
                observedPrefixes.insert(Boundary(spanStart: start, end: piece.end))
            }
            let boundary = Boundary(spanStart: start, end: request.pieces[request.stableCount - 1].end)
            if gold[boundary] != nil { candidatesByBoundary[boundary, default: []].append(request) }
        }
        XCTAssertFalse(candidatesByBoundary.isEmpty)
        let missing = Set(gold.keys).subtracting(observedPrefixes).map(\.end).sorted()
        XCTAssertTrue(missing.isEmpty, "Recognized prefixes missing labelled ends: \(missing)")
        print("stable-context delayed label coverage", "furthestStableEnd", candidatesByBoundary.count,
              "prefixOnlyEnds", Set(gold.keys).subtracting(candidatesByBoundary.keys).intersection(observedPrefixes).map(\.end).sorted(),
              "labels", gold.count)

        var selected: [RecordedRequest] = []
        for candidates in candidatesByBoundary.values {
            let initial = try XCTUnwrap(candidates.first)
            selected.append(initial)
            if let changed = candidates.dropFirst().first(where: {
                $0.candidate.stable == initial.candidate.stable && $0.candidate.pieces != initial.candidate.pieces
            }) {
                selected.append(changed)
            }
        }
        selected.sort { $0.atMs < $1.atMs }
        var totals: [String: [GoldOutcome: Int]] = [:]
        var firstCorrect: [String: [Boundary: Int]] = [:]
        var firstEligible: [Boundary: Int] = [:]
        for (index, request) in selected.enumerated() {
            let candidate = request.candidate
            let head = candidate.pieces[0].audioRange.lowerBound
            let stableEnd = try XCTUnwrap(candidate.stable.last).audioRange.upperBound
            let offered = candidate.stable.map { Boundary(spanStart: head, end: $0.audioRange.upperBound) }
            let hasGold = offered.contains { gold[$0] == true }
            for boundary in offered where gold[boundary] == true {
                firstEligible[boundary] = min(firstEligible[boundary] ?? request.atMs, request.atMs)
            }
            let (full, stable) = try await pair(candidate, revised: candidate, index: index, model: model,
                                                previousText: request.previousText)
            for (variant, result) in [("full", full), ("stable", stable)] {
                let outcome: GoldOutcome
                let end: Int?
                let duration = result.elapsed.components
                let elapsedMs = Int(duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000)
                if elapsedMs >= Int(MinutesCoordinator.judgmentTimeoutSeconds * 1_000) {
                    outcome = .deadline
                    end = nil
                } else if let choice = result.choice {
                    if choice == 0 {
                        if hasGold {
                            outcome = .missed
                        } else {
                            outcome = offered.allSatisfy { gold[$0] == false } ? .correctWait : .unlabelled
                        }
                        end = nil
                    } else if offered.indices.contains(choice - 1) {
                        let boundary = offered[choice - 1]
                        end = boundary.end
                        switch gold[boundary] {
                        case true?:
                            outcome = .correct
                            let readyAt = request.atMs + elapsedMs
                            firstCorrect[variant, default: [:]][boundary] = min(
                                firstCorrect[variant]?[boundary] ?? readyAt, readyAt)
                        case false?: outcome = .early
                        case nil: outcome = .unlabelled
                        }
                    } else {
                        outcome = .wrongBoundary
                        end = nil
                    }
                } else {
                    outcome = .error
                    end = nil
                }
                totals[variant, default: [:]][outcome, default: 0] += 1
                print("stable-context delayed attempt", index + 1, variant, "start", head, "stableEnd", stableEnd,
                      "startMs", request.atMs, "lookahead", candidate.pieces.count - candidate.stableCount,
                      "eligible", hasGold, "end", end ?? -1, "outcome", outcome.rawValue, "elapsedMs", elapsedMs)
            }
        }
        for variant in ["full", "stable"] {
            print("stable-context delayed totals", variant, "attempts", selected.count,
                  (totals[variant] ?? [:]).map { "\($0.key.rawValue)=\($0.value)" }.sorted().joined(separator: " "))
            for boundary in firstEligible.keys.sorted(by: { $0.end < $1.end }) {
                let attempt = try XCTUnwrap(firstEligible[boundary])
                print("stable-context delayed first", variant, "end", boundary.end,
                      "eligibleAttemptMs", attempt, "correctReadyMs", firstCorrect[variant]?[boundary] ?? -1)
            }
        }
        XCTAssertEqual(Set(gold.keys.filter { gold[$0] == true }), Set(firstEligible.keys))
    }

    func testPairedJudgments() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["HTD_STABLE_CONTEXT_AUDIO"] else { throw XCTSkip("Opt-in paired hypothesis pilot") }
        let model = MinutesJudge()
        guard model.isAvailable else { throw XCTSkip("The on-device judgment model is unavailable") }
        let realPairs = try await recordPairs(URL(fileURLWithPath: path))
        XCTAssertFalse(realPairs.isEmpty, "No Apple Speech snapshots with provisional context changes")

        let examples: [(stable: String, tentative: String, expected: Int)] = [
            ("では、会議は火曜日に開きます。", "次に、経費について", 1),
            ("予算は変更しません。", "次の議題に移ります", 1),
            ("この案に賛成します。", "という意見もありましたが、私は反対です", 0),
            ("明日から運用を始めます。", "と言いましたが、訂正します。来月からです", 0),
            ("追加費用がかかるなら", "この案は見送ります", 0),
            ("今月中に提出できます。", "かどうか確認してください", 0)
        ]
        var fullWrong = 0
        var stableWrong = 0
        var fullErrors = 0
        var stableErrors = 0
        for (i, row) in examples.enumerated() {
            let c = Candidate(pieces: [
                Piece(audioRange: 0..<16_000, text: row.stable),
                Piece(audioRange: 16_000..<32_000, text: row.tentative)
            ], stableCount: 1)
            let (full, reduced) = try await pair(c, revised: c, index: i, model: model)
            if let choice = full.choice { fullWrong += choice == row.expected ? 0 : 1 } else { fullErrors += 1 }
            if let choice = reduced.choice { stableWrong += choice == row.expected ? 0 : 1 } else { stableErrors += 1 }
            print("stable-context labelled", i + 1, "expected", row.expected,
                  "full", full.choice ?? -1, "stable", reduced.choice ?? -1)
        }
        print("stable-context labelled totals", examples.count, "fullWrong", fullWrong, "stableWrong", stableWrong,
              "fullErrors", fullErrors, "stableErrors", stableErrors)

        var fullStale = 0
        var bothProposedSameConfirmation = 0
        var bothProposedSameAndReducedQueued = 0
        var sameAndReducedQueuedWithinDeadline = 0
        var reducedOnlyConfirmation = 0
        var fullOnlyConfirmation = 0
        for (i, entry) in realPairs.enumerated() {
            let (full, reduced) = try await pair(entry.initial, revised: entry.updated, index: i, model: model)
            if full.disposition == .stale { fullStale += 1 }
            if let count = full.choice, count > 0, reduced.choice == count {
                bothProposedSameConfirmation += 1
                if reduced.disposition == .queued {
                    bothProposedSameAndReducedQueued += 1
                    if reduced.elapsed < .seconds(MinutesCoordinator.judgmentTimeoutSeconds) {
                        sameAndReducedQueuedWithinDeadline += 1
                    }
                }
            }
            if (reduced.choice ?? 0) > 0, full.choice == 0 { reducedOnlyConfirmation += 1 }
            if (full.choice ?? 0) > 0, reduced.choice == 0 { fullOnlyConfirmation += 1 }
            print("stable-context Apple pair", i + 1, "inputStablePieces", entry.initial.stableCount,
                  "full", full.choice ?? -1, String(describing: full.disposition),
                  "stable", reduced.choice ?? -1, String(describing: reduced.disposition),
                  "fullTime", full.elapsed, "stableTime", reduced.elapsed)
        }
        print("stable-context Apple totals", realPairs.count, "fullStale", fullStale,
              "bothProposedSameConfirmation", bothProposedSameConfirmation,
              "sameConfirmationReducedQueued", bothProposedSameAndReducedQueued,
              "sameConfirmationReducedQueuedWithinDeadline", sameAndReducedQueuedWithinDeadline,
              "stableConfirmedFullWaited", reducedOnlyConfirmation, "fullConfirmedStableWaited", fullOnlyConfirmation)
    }

    private func pair(_ initial: Candidate, revised: Candidate, index: Int, model: MinutesJudge,
                      previousText: String? = nil)
    async throws -> (Observation, Observation) {
        if index.isMultiple(of: 2) {
            let full = try await judge(initial, revised: revised, reduced: false, model: model, previousText: previousText)
            return (full, try await judge(initial, revised: revised, reduced: true, model: model, previousText: previousText))
        }
        let reduced = try await judge(initial, revised: revised, reduced: true, model: model, previousText: previousText)
        return (try await judge(initial, revised: revised, reduced: false, model: model, previousText: previousText), reduced)
    }

    private func judge(_ initial: Candidate, revised: Candidate, reduced: Bool, model: MinutesJudge, previousText: String?)
    async throws -> Observation {
        var confirmation = MinutesConfirmation(mode: .contextual)
        if let previousText {
            let previous = Piece(audioRange: 0..<1, text: previousText)
            XCTAssertEqual(confirmation.replaceCandidate([previous], stableCount: 1, revision: 0), .accepted)
            let seed = try XCTUnwrap(confirmation.beginJudgment())
            XCTAssertEqual(confirmation.resolve(seed, decision: .confirm(pieceCount: 1, leadingBreak: .line)) { _, _ in true }, .queued)
        }
        XCTAssertEqual(confirmation.replaceCandidate(reduced ? initial.stable : initial.pieces,
                                                     stableCount: initial.stableCount, revision: 1), .accepted)
        let request = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(request.previousText, previousText)
        // Replay one observed update before resolving. Measure each prompt separately from production scheduling.
        XCTAssertEqual(confirmation.replaceCandidate(reduced ? revised.stable : revised.pieces,
                                                     stableCount: revised.stableCount, revision: 2), .accepted)
        let start = ContinuousClock.now
        let decision: MinutesConfirmation.Decision
        do {
            decision = try await model.decide(request)
        } catch {
            try Task.checkCancellation()
            return Observation(choice: nil, disposition: nil, elapsed: start.duration(to: .now))
        }
        let elapsed = start.duration(to: .now)
        let choice: Int
        switch decision {
        case .wait: choice = 0
        case .confirm(let count, _, _): choice = count
        }
        return Observation(choice: choice, disposition: confirmation.resolve(request, decision: decision) { _, _ in true },
                           elapsed: elapsed)
    }

    private func recordPairs(_ url: URL) async throws -> [(initial: Candidate, updated: Candidate)] {
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let apple = AppleSpeechTranscriber()
        try await apple.prepare()
        let capture = TestCapture()
        let collector = PairCollector()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: capture, judge: { request in
                await collector.observe(request)
                return .wait
            }, now: { .now }, automaticUpdates: true
        )
        try coordinator.start(mode: .contextual, transcriber: apple, language: "ja")
        defer { coordinator.stop() }
        let start = ContinuousClock.now
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1_600))
        while file.framePosition < min(file.length, 45 * 16_000), coordinator.snapshot.isRecording {
            try file.read(into: buffer, frameCount: 1_600)
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            try await Task.sleep(until: start.advanced(by: .microseconds(file.framePosition * 1_000_000 / 16_000)),
                                 clock: .continuous)
            capture.addSamples(samples)
        }
        coordinator.stop()
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while coordinator.snapshot.isFinishing && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        return await collector.pairs
    }
}
#endif
