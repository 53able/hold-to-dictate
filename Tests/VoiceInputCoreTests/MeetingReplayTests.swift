#if compiler(>=6.2)
import AVFoundation
import DictationCore
import XCTest
@testable import VoiceInputCore

/// Opt in with a local, mono 16 kHz recording. Never print the meeting text.
@available(macOS 26, *)
@MainActor
final class MeetingReplayTests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment

    private func fixture(requiresJudge: Bool = true) async throws -> (AVAudioFile, any MinutesTimedTranscriber) {
        guard let path = environment["HTD_MEETING_AUDIO"] else { throw XCTSkip("No meeting fixture") }
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
              file.length > 0, !requiresJudge || MinutesJudge().isAvailable else {
            throw ReplayError.invalidFixtureOrModel
        }
        let asr: any MinutesTimedTranscriber
        switch environment["HTD_MEETING_ENGINE"] {
        case "whisper": asr = WhisperKitTranscriber()
        case "apple", nil: asr = AppleSpeechTranscriber()
        default: throw ReplayError.invalidFixtureOrModel
        }
        try await asr.prepare()
        return (file, asr)
    }

    /// Opt-in measurement at the editor boundary. Never touches the system clipboard.
    private final class ReplayEditor: MinutesTextDestination {
        let displayName = "Replay"
        let isAvailable = true
        var start: ContinuousClock.Instant?
        private(set) var received = ""
        private(set) var firstInsert: ContinuousClock.Instant?
        private(set) var lastInsert: ContinuousClock.Instant?

        func insert(_ text: String, isAuthorized: @escaping @MainActor () -> Bool) async -> MinutesDeliveryOutcome {
            guard isAuthorized(), let start else { return .deferred }
            let at = ContinuousClock.now
            firstInsert = firstInsert ?? at
            lastInsert = at
            received += text
            print("meeting editor insert", start.duration(to: at), "chars", text.count)
            return .written
        }
    }

    private enum ReplayError: Error {
        case invalidFixtureOrModel
        case invalidReplayMode(String)
        case invalidDurationAction(String)
        case durationFixtureTooShort
        case noCandidate
        case invalidQuality30Fixture
    }

    private enum DurationAction: String {
        case extend, expire
    }

    /// Text of every final recognition result, whether or not it reaches the sentence judge.
    private final class RecognitionLog: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String] = []

        func record(_ pieces: [MinutesConfirmation.Piece]) {
            lock.lock(); defer { lock.unlock() }
            texts += pieces.map(\.text)
        }

        var multipleSentencePieces: Int {
            lock.lock(); defer { lock.unlock() }
            return texts.filter { $0.filter("。？！?!".contains).count >= 2 }.count
        }
    }

    private class LoggedTranscriber: MinutesTimedTranscriber, @unchecked Sendable {
        let base: any MinutesTimedTranscriber
        let log: RecognitionLog

        init(_ base: any MinutesTimedTranscriber, log: RecognitionLog) {
            self.base = base
            self.log = log
        }

        func prepare() async throws { try await base.prepare() }

        func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
            try await base.transcribe(clip, language: language)
        }

        func transcribeTimed(_ clip: AudioClip, language: String?) async throws -> [MinutesConfirmation.Piece] {
            let pieces = try await base.transcribeTimed(clip, language: language)
            log.record(pieces)
            return pieces
        }

        func transcribeAligned(_ clip: AudioClip, language: String?) async throws -> MinutesTimedResult {
            let result = try await base.transcribeAligned(clip, language: language)
            log.record(result.pieces)
            return result
        }
    }

    private final class LoggedStreamingTranscriber: LoggedTranscriber, MinutesStreamingTranscriber, @unchecked Sendable {
        let streaming: any MinutesStreamingTranscriber

        init(_ base: any MinutesTimedTranscriber, streaming: any MinutesStreamingTranscriber, log: RecognitionLog) {
            self.streaming = streaming
            super.init(base, log: log)
        }

        var needsQuietRotation: Bool { streaming.needsQuietRotation }

        func transcribeMinutes(
            _ input: AsyncStream<AudioClip>, language: String?,
            onUpdate: @escaping @MainActor @Sendable (MinutesStreamingUpdate) -> Void
        ) async throws {
            try await streaming.transcribeMinutes(input, language: language) { [log] update in
                if update.isPhraseFinal, let piece = update.piece { log.record([piece]) }
                onUpdate(update)
            }
        }
    }

    @MainActor
    private final class JudgmentDiagnostics {
        let judge = MinutesJudge()
        private var startedAt: ContinuousClock.Instant?
        private var latencyMilliseconds: [Int] = []
        private var outcomes: [String: Int] = [:]
        private var deadlineCount = 0
        private var maximumCandidateBytes = 0
        private var maximumPreviousBytes = 0
        private var maximumPieces = 0

        func decide(_ request: MinutesConfirmation.Request) async throws -> MinutesConfirmation.Decision {
            let candidateBytes = request.pieces.reduce(0) { $0 + $1.text.utf8.count }
            let previousBytes = request.previousText?.utf8.count ?? 0
            maximumCandidateBytes = max(maximumCandidateBytes, candidateBytes)
            maximumPreviousBytes = max(maximumPreviousBytes, previousBytes)
            maximumPieces = max(maximumPieces, request.pieces.count)
            let start = ContinuousClock.now
            startedAt = start
            var outcome = "unknownError"
            var completedDecision: MinutesConfirmation.Decision?
            defer {
                let latency = Self.milliseconds(since: start)
                latencyMilliseconds.append(latency)
                outcomes[outcome, default: 0] += 1
                let exceededDeadline = latency >= Int(MinutesCoordinator.judgmentTimeoutSeconds * 1_000)
                if exceededDeadline { deadlineCount += 1 }
                startedAt = nil
                let lastSample = request.pieces.last?.audioRange.upperBound ?? 0
                if let completedDecision { print("meeting boundary", lastSample, completedDecision) }
                print("meeting judgment", "sample", lastSample,
                      "outcome", outcome, "milliseconds", latency, "atOrOverDeadline", exceededDeadline,
                      "pieces", request.pieces.count, "stable", request.stableCount,
                      "candidateBytes", candidateBytes, "previousBytes", previousBytes)
            }

            do {
                let decision = try await judge.decide(request)
                completedDecision = decision
                switch decision {
                case .wait: outcome = "wait"
                case .confirm: outcome = "confirm"
                }
                return decision
            } catch let failure as MinutesJudge.Failure {
                switch failure {
                case .unavailable: outcome = "unavailable"
                case .invalidDecision: outcome = "invalidDecision"
                case .modelFailure: outcome = "modelFailure"
                case .candidateTooLarge: outcome = "candidateTooLarge"
                }
                throw failure
            } catch is CancellationError {
                outcome = "cancelled"
                throw CancellationError()
            }
        }

        func report() {
            let sorted = latencyMilliseconds.sorted()
            let p95Index = Int(ceil(Double(sorted.count) * 0.95)) - 1
            let p95 = sorted.indices.contains(p95Index) ? sorted[p95Index] : nil
            let counts = outcomes.keys.sorted().map { "\($0)=\(outcomes[$0, default: 0])" }
            print("meeting judgment summary", counts.joined(separator: " "),
                  "completed", sorted.count, "atOrOverDeadline", deadlineCount,
                  "p95Milliseconds", p95 ?? -1, "maxMilliseconds", sorted.last ?? -1,
                  "maxCandidateBytes", maximumCandidateBytes, "maxPreviousBytes", maximumPreviousBytes,
                  "maxPieces", maximumPieces, "pendingMilliseconds", startedAt.map(Self.milliseconds) ?? -1)
        }

        private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
            let duration = start.duration(to: .now).components
            return Int(duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000)
        }
    }

    @MainActor
    private final class Quality30Observations {
        typealias Event = MinutesCoordinator.ReplayEvent
        typealias Instant = ContinuousClock.Instant

        private struct Request {
            let sequence: Int
            let final: Bool
            let started: Instant
            let stable: Range<Int>
            var expired = false
            var outcome: Event.JudgmentOutcome?
            var invalidation: (reason: MinutesConfirmation.ReplayInvalidation, at: Instant)?
        }

        private var requests: [UUID: Request] = [:]
        private var stableHead: (range: Range<Int>, at: Instant)?
        private var waitingForCall: [Int] = []
        private var acceptedAfter: [Int] = []
        private var completedAfter: [Int] = []
        private var successfulAfter: [Int] = []
        private var lastConfirmedEnd = 0
        private var orderedConfirmations = true
        private var abandonedHeads = 0
        private var longestStableWait = 0
        private var recognitionEnds: [Event.RecognitionEnd] = []
        private var finished: (stable: Bool, volatile: Bool)?
        private var candidateDiagnostics: MinutesConfirmation.ReplayCandidateDiagnostics?
        private var invalidatedOccupancy: [Int] = []
        var recordingStart: Instant?


        func receive(_ event: Event) {
            switch event {
            case let .stableHead(range, at):
                if let previous = stableHead {
                    longestStableWait = max(longestStableWait, Self.ms(previous.at, at))
                    abandonedHeads += 1
                }
                stableHead = range.map { ($0, at) }
                print("meeting quality30 stable head", String(describing: range))
            case let .judgmentStarted(id, sequence, revision, final, stable, at, deadline):
                requests[id] = Request(sequence: sequence, final: final, started: at, stable: stable)
                if let head = stableHead, head.range.lowerBound == stable.lowerBound {
                    waitingForCall.append(Self.ms(head.at, at))
                }
                print("meeting quality30 request", sequence, "revision", revision, final ? "final" : "live",
                      "stable", stable, "budgetMs", Self.ms(at, deadline))
            case let .judgmentDeadline(id, at):
                guard let request = requests[id] else { return }
                requests[id]?.expired = true
                print("meeting quality30 deadline tick", request.sequence, "elapsedMs", Self.ms(request.started, at))
            case let .judgmentInvalidated(id, reason, at):
                requests[id]?.invalidation = (reason, at)
            case let .judgmentResolved(id, outcome, at):
                guard let request = requests[id] else { return }
                let millis = Self.ms(request.started, at)
                requests[id]?.outcome = outcome
                completedAfter.append(millis)
                if let invalidation = request.invalidation {
                    invalidatedOccupancy.append(Self.ms(invalidation.at, at))
                }
                if outcome == .queued || outcome == .waiting { successfulAfter.append(millis) }
                let timeoutSource = outcome == .timedOut
                    ? (request.expired ? "tick" : "return")
                    : "none"
                print("meeting quality30 resolution", request.sequence, outcome.rawValue,
                      "elapsedMs", millis, "timeoutSource", timeoutSource)
            case let .confirmed(id, range, at):
                let eligibleMs = stableHead.flatMap { range.contains($0.range.lowerBound) ? Self.ms($0.at, at) : nil }
                orderedConfirmations = orderedConfirmations && range.lowerBound >= lastConfirmedEnd
                lastConfirmedEnd = range.upperBound
                if let eligibleMs {
                    acceptedAfter.append(eligibleMs)
                    longestStableWait = max(longestStableWait, eligibleMs)
                    stableHead = nil
                }
                if let request = id.map({ requests[$0] }) ?? nil {
                    print("meeting quality30 confirmed", request.sequence, "range", range,
                          "recordingMs", recordingStart.map { Self.ms($0, at) } ?? -1,
                          "eligibleMs", eligibleMs ?? -1)
                } else if id == nil {
                    print("meeting quality30 confirmed by silence", "range", range, "eligibleMs", eligibleMs ?? -1)
                }
            case let .recognitionEnded(end):
                recognitionEnds.append(end)
                print("meeting quality30 recognition end", end.rawValue)
            case let .candidateDiagnostics(diagnostics):
                candidateDiagnostics = diagnostics
            case let .finished(stable, volatile):
                finished = (stable, volatile)
            }
        }

        func reportAndCheck(churn: Bool) {
            let completed = requests.values.filter { $0.outcome != nil }
            let failures = completed.filter {
                $0.expired || $0.outcome == .error || $0.outcome == .timedOut || $0.outcome == .queueRejected
            }
            let final = requests.values.filter(\.final).sorted { $0.sequence < $1.sequence }
            if let head = stableHead { longestStableWait = max(longestStableWait, Self.ms(head.at, .now)) }
            print("meeting quality30 totals", "requests", requests.count, "completed", completed.count,
                  "failedCompleted", failures.count, "pending", requests.count - completed.count,
                  "pendingExpired", requests.values.filter { $0.outcome == nil && $0.expired }.count,
                  "finalRequests", final.count, "stableWithdrawalsOrReplacements", abandonedHeads,
                  "longestStableWaitMs", longestStableWait)
            Self.report("eligible-to-request", waitingForCall)
            Self.report("request-to-resolution", completedAfter)
            Self.report("successful-request-to-resolution", successfulAfter)
            Self.report("eligible-to-confirmed", acceptedAfter)
            if churn { reportChurn() }
            if let request = final.last {
                print("meeting quality30 final", request.outcome?.rawValue ?? "pending")
                XCTAssertTrue(request.outcome == .queued || request.outcome == .waiting,
                              "Final judgment did not return an accepted contextual decision")
            } else if let finished {
                print("meeting quality30 final", finished.stable ? "missing" : finished.volatile ? "unstable" : "noCandidate")
                XCTAssertFalse(finished.stable, "Stable speech remained without a final judgment")
            }
            XCTAssertNotNil(finished, "Missing normal finish")
            XCTAssertEqual(recognitionEnds, [.normal], "Recognizer did not finish normally")
            XCTAssertTrue(orderedConfirmations, "Confirmed ranges overlap or were reordered")
            XCTAssertTrue(final.dropLast().allSatisfy { $0.outcome == .queued }, "Final judgment repeated without progress")
            XCTAssertEqual(requests.count, completed.count, "A judgment never returned")
        }

        private func reportChurn() {
            XCTAssertNotNil(candidateDiagnostics, "Candidate observations did not reach the report")
            guard let candidateDiagnostics else { return }
            var invalidations: [String: Int] = [:]
            var outcomes: [String: Int] = [:]
            var previousInvalidated: Range<Int>?
            var consecutiveSameSpan = 0
            for request in requests.values.sorted(by: { $0.sequence < $1.sequence }) {
                outcomes[request.outcome?.rawValue ?? "pending", default: 0] += 1
                let invalidated = request.invalidation != nil || request.outcome == .stale
                if invalidated {
                    invalidations[request.invalidation?.reason.rawValue ?? "unclassified", default: 0] += 1
                    if previousInvalidated == request.stable { consecutiveSameSpan += 1 }
                }
                previousInvalidated = invalidated ? request.stable : nil
            }
            print("meeting churn5 identicalUpdates", candidateDiagnostics.identicalUpdates,
                  "identicalResendsAfterWait", candidateDiagnostics.identicalResendsAfterWait,
                  "consecutiveInvalidationsSameStableSpan", consecutiveSameSpan)
            print("meeting churn5 invalidations", invalidations.keys.sorted().map { "\($0)=\(invalidations[$0] ?? 0)" }.joined(separator: " "))
            print("meeting churn5 outcomes", outcomes.keys.sorted().map { "\($0)=\(outcomes[$0] ?? 0)" }.joined(separator: " "))
            Self.report("invalidated-to-resolution", invalidatedOccupancy)
        }

        private static func report(_ label: String, _ values: [Int]) {
            let sorted = values.sorted()
            let index = Int(ceil(Double(sorted.count) * 0.95)) - 1
            print("meeting quality30", label, "count", sorted.count,
                  "p95Ms", sorted.indices.contains(index) ? sorted[index] : -1, "maxMs", sorted.last ?? -1)
        }

        private static func ms(_ start: Instant, _ end: Instant) -> Int {
            let duration = start.duration(to: end).components
            return Int(duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000)
        }
    }

    private func read(_ file: AVAudioFile, count: Int) throws -> [Float] {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                    frameCapacity: AVAudioFrameCount(count)))
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData?[0]),
                                         count: Int(buffer.frameLength)))
    }

    /// Independently replay labelled windows, retaining recognition failures in the denominator.
    func testLabelledBoundaries() async throws {
        guard let path = environment["HTD_MEETING_LABELS"] else { throw XCTSkip("No labels") }
        let (file, asr) = try await fixture()
        let rows = try String(contentsOfFile: path, encoding: .utf8).split(whereSeparator: \.isNewline)
        let judge = MinutesJudge()
        judge.setPrewarming(true)
        defer { judge.setPrewarming(false) }
        var totals = [0, 0], hits = [0, 0], errors = [0, 0]
        var timings: [Double] = []
        for (number, row) in rows.enumerated() {
            defer { if number + 1 < rows.count { judge.setPrewarming(true) } }
            let fields = row.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count == 3, let from = Int64(fields[0]), let to = Int64(fields[1]),
                  let label = Int(fields[2]), (0...1).contains(label), from >= 0, from < to,
                  to <= file.length / 16, to - from <= 20_000 else { throw ReplayError.invalidFixtureOrModel }
            file.framePosition = from * 16
            let samples = try read(file, count: Int(to - from) * 16)
            guard samples.count == Int(to - from) * 16 else { throw ReplayError.invalidFixtureOrModel }
            totals[label] += 1
            var stage = 0
            do {
                let pieces = try await asr.transcribeTimed(AudioClip(samples: samples), language: "ja")
                var confirmation = MinutesConfirmation(mode: .contextual)
                guard !pieces.isEmpty,
                      confirmation.replaceCandidate(pieces, stableCount: pieces.count, revision: 1) == .accepted,
                      let request = confirmation.beginJudgment() else { throw ReplayError.noCandidate }
                stage = 1
                let start = ContinuousClock.now
                let decision = try await judge.decide(request)
                let duration = start.duration(to: .now).components
                let seconds = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
                timings.append(seconds)
                let predicted: Int
                switch decision {
                case .wait: predicted = 0
                case .confirm(let count, _, _): predicted = count == pieces.count ? 1 : -1
                }
                if predicted == label && seconds < MinutesCoordinator.judgmentTimeoutSeconds {
                    hits[label] += 1
                } else {
                    print("meeting mismatch", number + 1, "expected", label, "actual", predicted)
                }
            } catch {
                try Task.checkCancellation()
                errors[stage] += 1
                print("meeting error", number + 1, "stage", stage, type(of: error))
            }
        }
        print("meeting wait/commit", hits, "of", totals, "ASR/AI errors", errors)
        let rank = Int(ceil(Double(timings.count) * 0.95))
        let p95 = try XCTUnwrap(timings.sorted().prefix(rank).last)
        print("meeting judge p95", p95)
        XCTAssertLessThanOrEqual(p95, 2)
        for label in 0...1 {
            XCTAssertGreaterThanOrEqual(totals[label], 20)
            XCTAssertGreaterThanOrEqual(Double(hits[label]) / Double(max(1, totals[label])), 0.90,
                                        label == 0 ? "Wait accuracy" : "Commit accuracy")
        }
    }

    /// Set HTD_MEETING_DURATION_ACTION to extend or expire with a fixture longer than 61 minutes.
    func testRealtimeReplay() async throws {
        let mode: MinutesConfirmation.Mode
        switch environment["HTD_MEETING_MODE"] {
        case nil, "contextual": mode = .contextual
        case "silence": mode = .silence(.init(lineTenths: 30))
        case let invalid?: throw ReplayError.invalidReplayMode(invalid)
        }
        let durationAction = try environment["HTD_MEETING_DURATION_ACTION"].map { value in
            guard let action = DurationAction(rawValue: value) else { throw ReplayError.invalidDurationAction(value) }
            return action
        }
        let (file, asr) = try await fixture(requiresJudge: mode == .contextual)
        let samplesPerSecond = 16_000
        let quality30 = environment["HTD_MEETING_QUALITY30"] != nil
        let churn5 = environment["HTD_MEETING_CHURN5"] != nil
        if quality30 || churn5 {
            guard quality30 != churn5,
                  environment[quality30 ? "HTD_MEETING_QUALITY30" : "HTD_MEETING_CHURN5"] == "1",
                  environment["HTD_MEETING_ENGINE"] == "apple",
                  mode == .contextual, durationAction == nil,
                  file.length == Int64((quality30 ? 1_800 : 300) * samplesPerSecond),
                  asr is any MinutesStreamingTranscriber else { throw ReplayError.invalidQuality30Fixture }
        }
        let warningSeconds = 3_600
        let stopSeconds = 3_660
        guard durationAction == nil || file.length > Int64(stopSeconds * samplesPerSecond) else {
            throw ReplayError.durationFixtureTooShort
        }
        let recognized = RecognitionLog()
        let logged: any MinutesTimedTranscriber
        if let streaming = asr as? any MinutesStreamingTranscriber {
            logged = LoggedStreamingTranscriber(asr, streaming: streaming, log: recognized)
        } else {
            logged = LoggedTranscriber(asr, log: recognized)
        }
        let judgments = JudgmentDiagnostics()
        let judge: MinutesCoordinator.Judge = { request in try await judgments.decide(request) }
        let capture = TestCapture()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: capture, judge: mode == .contextual ? judge : nil,
            now: { .now }, automaticUpdates: true,
            activityFactory: { try SoundAnalysisMinutesVoiceActivity(onUpdate: $0, onFailure: $1) },
            judgmentPrewarming: judgments.judge.setPrewarming
        )
        let qualityObservations = quality30 || churn5 ? Quality30Observations() : nil
        coordinator.observesReplayCandidateChurn = churn5
        var firstStable: ContinuousClock.Instant?
        coordinator.onReplayEvent = { event in
            qualityObservations?.receive(event)
            if case .stableHead(.some, let at) = event, firstStable == nil { firstStable = at }
        }
        let samplesPerMinute = 60 * samplesPerSecond
        var nextReport = samplesPerMinute
        var firstDraft = true
        var previousConfirmedCount = 0
        var lastConfirmationSample = 0
        var maxSamplesWithoutConfirmation = 0
        var judgmentFailures = 0
        var wasJudgmentFailed = false
        var durationWarning: (warning: MinutesStopPolicy.Warning, observedAt: ContinuousClock.Instant)?
        var extendedAt: ContinuousClock.Instant?
        var captureStoppedAt: ContinuousClock.Instant?
        capture.onStop = { captureStoppedAt = .now }
        coordinator.onChange = { state in
            if durationAction != nil, durationWarning == nil,
               let warning = state.warning, warning.reason == .duration {
                durationWarning = (warning, .now)
            }
            if firstDraft, state.draft != nil, let started = state.startedAt {
                firstDraft = false
                print("meeting first draft", started.duration(to: .now))
            }
            if state.judgmentFailed && !wasJudgmentFailed { judgmentFailures += 1 }
            wasJudgmentFailed = state.judgmentFailed
            guard state.pendingCount > previousConfirmedCount, let id = capture.id,
                  let position = capture.status(id: id)?.capturedThrough else { return }
            maxSamplesWithoutConfirmation = max(maxSamplesWithoutConfirmation, position - lastConfirmationSample)
            lastConfirmationSample = position
            previousConfirmedCount = state.pendingCount
        }
        let editor = environment["HTD_MEETING_EDITOR"] == "1" ? ReplayEditor() : nil
        try coordinator.start(destination: editor, mode: mode, transcriber: logged, language: "ja")
        editor?.start = coordinator.snapshot.startedAt
        qualityObservations?.recordingStart = coordinator.snapshot.startedAt
        defer { coordinator.stop() }
        let id = try XCTUnwrap(capture.id)
        let recordingStart = try XCTUnwrap(coordinator.snapshot.startedAt)
        let start = ContinuousClock.now
        while file.framePosition < file.length && coordinator.snapshot.isRecording {
            let samples = try read(file, count: 1_600)
            guard !samples.isEmpty else { break }
            try await Task.sleep(until: start.advanced(by: .microseconds(file.framePosition * 1_000_000 / 16_000)),
                                 clock: .continuous)
            guard coordinator.snapshot.isRecording else { break }
            capture.addSamples(samples)
            if durationAction == .extend, extendedAt == nil,
               let warning = coordinator.snapshot.warning, warning.reason == .duration {
                extendedAt = .now
                coordinator.respond(.continueRecording, to: warning)
                XCTAssertNil(coordinator.snapshot.warning)
                XCTAssertTrue(capture.stopRequests.isEmpty)
                coordinator.respond(.stopNow, to: warning)
                XCTAssertTrue(coordinator.snapshot.isRecording, "A stale warning stopped an extended session")
            }
            if file.framePosition >= nextReport, let captured = capture.status(id: id)?.capturedThrough,
               captured >= nextReport {
                let state = coordinator.snapshot
                print("meeting progress", "accepted seconds", Double(captured) / Double(samplesPerSecond),
                      "confirmed", state.pendingCount, "draft chars", state.draft?.count ?? 0,
                      "judgment failures", judgmentFailures)
                if quality30, nextReport == 1_800 * samplesPerSecond { judgments.report() }
                nextReport += samplesPerMinute
            }
        }
        if coordinator.snapshot.isRecording { coordinator.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while coordinator.snapshot.isFinishing && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        if let editor {
            while coordinator.snapshot.undeliveredCount > 0 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertTrue(editor.received == coordinator.confirmedMinutes, "Editor and in-app text differ")
            if let firstStable, let first = editor.firstInsert {
                print("meeting stable to first insert", firstStable.duration(to: first))
            }
            if let stopped = captureStoppedAt, let last = editor.lastInsert {
                print("meeting stop to last insert", max(.zero, stopped.duration(to: last)))
            }
        }
        let state = coordinator.snapshot
        let recovery = coordinator.recovery()
        let captured = try XCTUnwrap(capture.status(id: id)).capturedThrough
        let recoveredSamples = recovery?.audio.reduce(0) { $0 + $1.audioRange.count } ?? 0
        maxSamplesWithoutConfirmation = max(maxSamplesWithoutConfirmation, captured - lastConfirmationSample)
        print("meeting samples", captured, "of", file.length, "stop", String(describing: state.stopReason),
              "confirmed", state.pendingCount, "chars", coordinator.confirmedMinutes?.count ?? 0,
              "draft chars", state.draft?.count ?? 0, "audio samples", recoveredSamples)
        if let failure = state.stopFailure {
            print("meeting stop cause", failure.rawValue)
        }
        print("meeting quality", "recovered seconds", Double(recoveredSamples) / Double(samplesPerSecond),
              "judgment failures", judgmentFailures,
              "max seconds of accepted audio without confirmation",
              Double(maxSamplesWithoutConfirmation) / Double(samplesPerSecond))
        let minutes = coordinator.confirmedMinutes ?? ""
        let lines = minutes.split(separator: "\n").map(String.init)
        print("meeting layout", "newlines", minutes.filter { $0 == "\n" }.count,
              "blank lines", minutes.components(separatedBy: "\n\n").count - 1,
              "pieces with multiple sentences", recognized.multipleSentencePieces,
              "longest line", lines.map(\.count).max() ?? 0,
              "lines with multiple sentences", lines.filter { SentenceEnding.split($0).count >= 2 }.count,
              "lines of 3 characters or fewer", lines.filter { $0.count <= 3 }.count)
        if mode == .contextual { judgments.report() }
        if quality30 || churn5 {
            qualityObservations?.reportAndCheck(churn: churn5)
            XCTAssertEqual(capture.stopRequests, [false])
            XCTAssertNil(state.stopFailure)
        }
        try verifyRecoveredAudio(recovery?.audio ?? [], from: file, capturedThrough: captured)
        XCTAssertFalse(state.isFinishing)
        XCTAssertFalse(state.judgmentFailed)
        if let durationAction {
            let observed = try XCTUnwrap(durationWarning, "No duration warning")
            let stopAt = try XCTUnwrap(captureStoppedAt, "Capture did not stop")
            let warningElapsed = recordingStart.duration(to: observed.observedAt)
            let stopElapsed = recordingStart.duration(to: stopAt)
            print("meeting duration", durationAction.rawValue, "warning seconds", warningElapsed,
                  "capture stop seconds", stopElapsed, "stop requests", capture.stopRequests.count)
            XCTAssertTrue((.seconds(warningSeconds)...Duration.seconds(warningSeconds + 2)).contains(warningElapsed))
            XCTAssertEqual(observed.warning.deadline, recordingStart.advanced(by: .seconds(stopSeconds)))
            XCTAssertEqual(capture.stopRequests, [false])
            switch durationAction {
            case .extend:
                let extensionTime = try XCTUnwrap(extendedAt, "No extension")
                print("meeting duration extension seconds", recordingStart.duration(to: extensionTime))
                XCTAssertLessThan(extensionTime, observed.warning.deadline)
                XCTAssertGreaterThan(stopAt, observed.warning.deadline)
                XCTAssertEqual(state.stopReason, .manual)
                XCTAssertEqual(Int64(captured), file.length)
            case .expire:
                XCTAssertTrue((.seconds(stopSeconds)...Duration.seconds(stopSeconds + 2)).contains(stopElapsed))
                XCTAssertEqual(state.stopReason, .duration)
                XCTAssertGreaterThanOrEqual(captured, (stopSeconds - 2) * samplesPerSecond)
                XCTAssertLessThan(Int64(captured), file.length)
            }
        } else {
            XCTAssertEqual(state.stopReason, .manual)
            XCTAssertEqual(Int64(captured), file.length)
        }
        XCTAssertTrue(coordinator.confirmedMinutes?.isEmpty == false, "No confirmed text")
    }

    private func verifyRecoveredAudio(_ windows: [ContinuousAudioWindow], from file: AVAudioFile,
                                      capturedThrough: Int) throws {
        var previousEnd = 0
        for window in windows {
            let range = window.audioRange
            guard range.lowerBound >= previousEnd, range.upperBound <= capturedThrough, !range.isEmpty,
                  range.count == window.clip.samples.count, window.clip.sampleRate == 16_000 else {
                XCTFail("Invalid or overlapping recovery range \(range) after \(previousEnd)")
                return
            }
            file.framePosition = Int64(range.lowerBound)
            for offset in stride(from: 0, to: range.count, by: 16_000) {
                let count = min(16_000, range.count - offset)
                let expected = try read(file, count: count)
                let actual = window.clip.samples[offset..<(offset + count)]
                guard expected.elementsEqual(actual, by: { $0.bitPattern == $1.bitPattern }) else {
                    XCTFail("Recovery differs from source at sample range \((range.lowerBound + offset)..<(range.lowerBound + offset + count))")
                    return
                }
            }
            previousEnd = range.upperBound
        }
        print("meeting recovery verified ranges", windows.count)
    }
}
#endif
