import DictationCore
import Foundation

@MainActor
protocol MinutesAudioCapturing: AnyObject {
    func start(id: UUID, pendingSampleLimit: Int) throws
    func drain(id: UUID, maxSamples: Int) -> ContinuousAudioWindow?
    func peek(id: UUID, from offset: Int, maxSamples: Int) -> ContinuousAudioWindow?
    func status(id: UUID) -> ContinuousRecordingStatus?
    func sealForProtection(id: UUID)
    func stop(id: UUID, protected: Bool)
}

extension ContinuousRecorder: MinutesAudioCapturing {}

@MainActor
public final class MinutesCoordinator {
    public typealias Judge = @Sendable (MinutesConfirmation.Request) async throws -> MinutesConfirmation.Decision
    typealias ActivityFactory = @MainActor (
        @escaping (MinutesVoiceActivityUpdate) -> Void, @escaping () -> Void
    ) throws -> any MinutesVoiceActivity

    public enum StartError: LocalizedError {
        case protectionUnavailable, sessionBusy, judgmentUnavailable

        public var errorDescription: String? {
            switch self {
            case .protectionUnavailable: return "画面ロックの監視を確認できないため、議事録を開始できません。"
            case .sessionBusy: return "前の議事録の処理または回収が残っています。"
            case .judgmentUnavailable: return "端末内AIの確定判断を利用できません。"
            }
        }
    }

    public enum StopReason: Sendable, Equatable {
        case manual, inactivity, duration, protection, capacity, recoveryCapacity, recognition
    }

    /// Stable diagnostic categories for replay. Never store an underlying error or transcript.
    enum StopFailure: String {
        case captureStartFailed, captureFailed
        case batchTimeout, batchFailed, batchInvalidTranscript
        case streamCloseTimeout, streamInputDiscontinuity, streamInputTerminated
        case streamInvalidPiece, streamInvalidProgress, streamInvalidCandidate
        case streamFailed, streamEndedEarly, streamRotationIncomplete
        case captureBacklog, assemblerLimit, streamUnresolvedLimit, streamInputBacklog
        case candidateTooLarge, batchInvalidCandidate, confirmedOutputRejected, recoveryAudioLimit
    }

    /// Opt-in replay observations. No transcript, prompt, or audio payload is exposed.
    enum ReplayEvent {
        enum RecognitionEnd: String, Equatable {
            case normal, recovery, protection
        }

        enum JudgmentOutcome: String, Equatable {
            case waiting, queued, stale, queueRejected, error, cancelled, timedOut
        }

        case stableHead(Range<Int>?, at: ContinuousClock.Instant)
        case judgmentStarted(id: UUID, sequence: Int, revision: Int, final: Bool,
                             stable: Range<Int>, at: ContinuousClock.Instant, deadline: ContinuousClock.Instant)
        case judgmentDeadline(id: UUID, at: ContinuousClock.Instant)
        case judgmentInvalidated(id: UUID, reason: MinutesConfirmation.ReplayInvalidation, at: ContinuousClock.Instant)
        case judgmentResolved(id: UUID, outcome: JudgmentOutcome, at: ContinuousClock.Instant)
        case candidateDiagnostics(MinutesConfirmation.ReplayCandidateDiagnostics)
        /// A nil id marks confirmation by rules.
        case confirmed(id: UUID?, range: Range<Int>, at: ContinuousClock.Instant)
        case recognitionEnded(RecognitionEnd)
        case finished(stableCandidate: Bool, volatileCandidate: Bool)
    }

    public struct Snapshot: Equatable {
        public let isRecording: Bool
        public let isFinishing: Bool
        public let allowsRecording: Bool
        public let startedAt: ContinuousClock.Instant?
        public let warning: MinutesStopPolicy.Warning?
        public let stopReason: StopReason?
        let stopFailure: StopFailure?
        /// The editor receiving confirmed text, or nil when text stays in the app only.
        public let destinationName: String?
        public let pendingCount: Int
        /// Confirmed entries waiting for the editor to regain focus.
        public let undeliveredCount: Int
        /// Text was pasted but the editor did not show the expected caret movement.
        public let hasUnverifiedDelivery: Bool
        /// Entries that will never be sent because sleep or quitting the editor ended delivery.
        public let abandonedCount: Int
        public let activityMonitoringDegraded: Bool
        public let draft: String?
        public let hasRecovery: Bool
        /// Safe for quit confirmation while protected. No body, count or destination is exposed.
        public let hasRetainedContent: Bool
        public let hasUnrecognizedAudio: Bool
        public let judgmentFailed: Bool
    }

    public struct Recovery {
        public let pending: [String]
        public let draft: String?
        public let audio: [ContinuousAudioWindow]
    }

    private final class Run {
        let id = UUID()
        let destination: (any MinutesTextDestination)?
        var nextDelivery: ContinuousClock.Instant
        var hasUnverifiedDelivery = false
        /// Sleep protection and quitting the editor both end delivery for good.
        @MainActor var activeDestination: (any MinutesTextDestination)? {
            guard !protected, let destination, destination.isAvailable else { return nil }
            return destination
        }
        let transcriber: any Transcriber
        let language: String?
        let prepare: MinutesConfirmation.Transform
        let transform: MinutesConfirmation.Transform
        var session: MinutesSession
        var confirmation: MinutesConfirmation
        var policy: MinutesStopPolicy
        var pieces: [MinutesConfirmation.Piece] = []
        var revision = 0
        var frontier = 0
        var assembler = MinutesAudioAssembler()
        var stream: StreamingRun?
        var activity: (any MinutesVoiceActivity)?
        var activitySubmittedThrough = 0
        var activityClassifiedThrough = 0
        var lastActivitySubmission: ContinuousClock.Instant?
        var lastQualifiedActivity: ContinuousClock.Instant?
        var qualifiedActivityThrough: Int?
        /// The latest evidence that someone was speaking, for contextual confirmation.
        var lastSpeech: ContinuousClock.Instant
        /// `lastSpeech` without loudness, which cannot tell speech from other sounds.
        var lastVerifiedSpeech: ContinuousClock.Instant
        var confidentNonSpeech: Range<Int>?
        var ambientEvidence: Range<Int>?
        var stationaryAmbience = MinutesStationaryAmbience()
        var corroboratedAmbience: [Range<Int>] = []

        func observeAmbience(_ window: ContinuousAudioWindow) {
            let eligible = ambientEvidence.flatMap { evidence -> Range<Int>? in
                let start = evidence.lowerBound + MinutesCoordinator.sampleRate
                let end = evidence.upperBound - MinutesCoordinator.sampleRate / 2
                return start < end ? start..<end : nil
            }
            for range in stationaryAmbience.observe(window, eligible: eligible) {
                if let last = corroboratedAmbience.last, last.upperBound == range.lowerBound {
                    corroboratedAmbience[corroboratedAmbience.count - 1] = last.lowerBound..<range.upperBound
                } else {
                    corroboratedAmbience.append(range)
                }
            }
        }

        func releaseAmbience(through end: Int) {
            corroboratedAmbience.removeAll { $0.upperBound <= end }
        }
        var activityMonitoringDegraded = false
        var processing: ContinuousAudioWindow?
        var processingDeadline: ContinuousClock.Instant?
        var retainedAudio: [ContinuousAudioWindow] = []
        private var recoveryBudget = MinutesRecoveryBudget()
        private var audibleSound = MinutesAudibleSound()

        func preserveGaps(_ gaps: [ContinuousAudioWindow], alignedSpeech: [Range<Int>] = []) -> Bool {
            guard recoveryBudget.admit(gaps: gaps.map(\.audioRange), alignedSpeech: alignedSpeech) else { return false }
            retainedAudio.append(contentsOf: gaps)
            // Recovery keeps the whole gap. Only its audible parts interrupt a pause.
            for gap in gaps {
                audibleSound.observe(gap).forEach { confirmation.recordUnrecognizedAudio($0) }
            }
            return true
        }

        var captureStopRequested = false
        var stopReason: StopReason?
        var stopFailure: StopFailure?
        var starting = true
        var protected = false
        var finished = false
        var judgmentInvalidated = false
        var judgmentFailed = false
        var finalJudgmentRequested = false
        var judgmentDeadline: ContinuousClock.Instant?
        var judgmentTimedOut = false
        var contextualDeadline: ContinuousClock.Instant?
        var judgmentRetried = false
        var replayRequestCount = 0
        var replayInvalidationReported = false
        var replayStableHead: MinutesConfirmation.Piece?
        var replayRecognitionReported = false

        init(destination: (any MinutesTextDestination)?, transcriber: any Transcriber, language: String?,
             mode: MinutesConfirmation.Mode, now: ContinuousClock.Instant,
             prepare: @escaping MinutesConfirmation.Transform,
             transform: @escaping MinutesConfirmation.Transform) {
            self.prepare = prepare
            self.transform = transform
            self.destination = destination
            nextDelivery = now
            lastSpeech = now
            lastVerifiedSpeech = now
            self.transcriber = transcriber
            self.language = language
            session = MinutesSession()
            confirmation = MinutesConfirmation(mode: mode)
            policy = MinutesStopPolicy(startedAt: now, monitorInactivityFromStart: false)
        }

        func enqueue(_ text: String, range: Range<Int>) -> Bool {
            guard case .queued = session.confirm(text, audioRange: range) else { return false }
            return true
        }
    }

    @MainActor
    private final class StreamingRun {
        let input: AsyncStream<AudioClip>.Continuation
        let baseOffset: Int
        let needsQuietRotation: Bool
        private let filtersQuietShortPhrases: Bool
        var submittedThrough: Int
        var processedThrough: Int
        var latestRevision = -1
        var volatilePiece: MinutesConfirmation.Piece?
        var unresolvedAudio: [ContinuousAudioWindow] = []
        var finalizedSpeechRanges: [Range<Int>] = []
        var suppressedRanges: [Range<Int>] = []
        var discardedPhraseRanges: [Range<Int>] = []
        var inputDeadline: ContinuousClock.Instant?
        var rotating = false
        var cancellingTimedOutRotation = false
        var completed = false
        private(set) var speechEnvelope: Range<Int>?
        private var firstEnergyOffset: Int?
        private var quietSamples = 0
        private var heardEnergy = false
        private var onset = MinutesAudibleOnset()
        private var speechEnd = MinutesSpeechEnd()
        private var lowEnergyFrames = 0
        private var silentFrames = 0

        private static let rotationWindowSize = 320

        // Avoid cutting a short word or a leading noise into a stream of its own.
        var canUseShortPause: Bool {
            guard let firstEnergyOffset else { return false }
            return submittedThrough - firstEnergyOffset >= 19_200 // 1.2 s at 16 kHz
        }

        func rotationFrameSize(shortPause: Bool) -> Int? {
            guard needsQuietRotation, heardEnergy else { return nil }
            return shortPause || submittedThrough - baseOffset >= 6 * 16_000 ? Self.rotationWindowSize : nil
        }

        init(input: AsyncStream<AudioClip>.Continuation, baseOffset: Int,
             transcriber: any MinutesStreamingTranscriber) {
            self.input = input
            self.baseOffset = baseOffset
            needsQuietRotation = transcriber.needsQuietRotation
            filtersQuietShortPhrases = transcriber.filtersQuietShortPhrases
            submittedThrough = baseOffset
            processedThrough = baseOffset
        }

        /// Stabilize only the recognizer at acoustic gaps. Output policy is
        /// evaluated independently on the resulting stable phrase.
        func shouldRotate(after clip: AudioClip, minimumQuietSamples: Int) -> Bool {
            guard needsQuietRotation else { return false }
            let frameSize = 480
            for start in stride(from: 0, to: clip.samples.count, by: frameSize) {
                onset.observe(clip.samples[start..<min(start + frameSize, clip.samples.count)])
            }
            let threshold = MinutesAudioAssembler.boundaryThreshold(
                after: heardEnergy ? submittedThrough - baseOffset : 0, heardSpeech: onset.isConfirmed
            )
            func isQuiet(_ range: Range<Int>) -> Bool {
                let power = clip.samples[range].reduce(Float(0)) { $0 + $1 * $1 } / Float(range.count)
                return power < threshold * threshold
            }
            let clipStart = submittedThrough - clip.samples.count
            for start in stride(from: 0, to: clip.samples.count, by: frameSize) {
                let frame = start..<min(start + frameSize, clip.samples.count)
                speechEnd.observe((clipStart + frame.lowerBound)..<(clipStart + frame.upperBound), isLoud: !isQuiet(frame))
            }
            var trailingQuiet = 0
            var end = clip.samples.count
            while end > 0 {
                let start = max(0, end - frameSize)
                if !isQuiet(start..<end) { break }
                trailingQuiet += end - start
                end = start
            }
            if end > 0, !heardEnergy {
                heardEnergy = true
                let first = stride(from: 0, to: clip.samples.count, by: frameSize).first {
                    !isQuiet($0..<min($0 + frameSize, clip.samples.count))
                }
                firstEnergyOffset = submittedThrough - clip.samples.count + (first ?? 0)
            }
            quietSamples = end == 0 ? quietSamples + trailingQuiet : trailingQuiet
            if heardEnergy {
                let earlierPause = corroboratedPause(in: clip)
                let pause = max(quietSamples, earlierPause)
                guard pause >= minimumQuietSamples else { return false }
                // Apple can assign the whole analyzed clip (including quiet)
                // to one result. Preserve the raw progress watermark and use
                // acoustic bounds only for the phrase's pause calculations.
                // Room noise can reach the energy threshold, so prefer where sustained audible
                // sound began. Without one (a lone knock, a very quiet voice), keep the first energy.
                // Sounds up to 300 ms apart count as one, so a knock just before speech starts it.
                // Spikes after the phrase delay the rotation but not the measured end.
                let pauseStart = min(submittedThrough - pause, speechEnd.end ?? .max)
                let audible = onset.soundStart.map { baseOffset + $0 }.flatMap { $0 < pauseStart ? $0 : nil }
                if let start = audible ?? firstEnergyOffset, start < pauseStart {
                    speechEnvelope = start..<pauseStart
                }
                return true
            }
            // A silent analyzer may emit no progress until EOF. Closing at a
            // bounded quiet interval keeps the main five-minute timer usable.
            return quietSamples >= 8 * 16_000
        }

        /// Between 6 and 12 seconds, the higher boundary ceiling is safe
        /// only with a sustained pause corroborated by genuinely quiet frames.
        /// Score complete 20 ms transport windows so a following word is
        /// never already in the old stream when the pause becomes actionable.
        private func corroboratedPause(in clip: AudioClip) -> Int {
            let frameSize = Self.rotationWindowSize
            guard submittedThrough - baseOffset - clip.samples.count >= 6 * 16_000,
                  clip.samples.count == frameSize else {
                lowEnergyFrames = 0
                silentFrames = 0
                return 0
            }
            let power = clip.samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(frameSize)
            let ceiling = MinutesAudioAssembler.boundaryThreshold(after: 12 * 16_000)
            guard power < ceiling * ceiling else {
                lowEnergyFrames = 0
                silentFrames = 0
                return 0
            }
            lowEnergyFrames += 1
            let silence = SpeechGate.silenceRMSThreshold
            if power < silence * silence { silentFrames += 1 }
            return lowEnergyFrames >= 15 && silentFrames >= 9 ? lowEnergyFrames * frameSize : 0
        }

        var unresolvedSampleCount: Int {
            submittedThrough - (unresolvedAudio.first?.audioRange.lowerBound ?? submittedThrough)
        }

        func shouldDiscardFinalPhrase(_ text: String, in range: Range<Int>) -> Bool {
            guard filtersQuietShortPhrases, text.lazy.filter({ !$0.isWhitespace && !$0.isPunctuation })
                .prefix(4).count < 4 else { return false }
            return !SpeechGate.hasAudibleSpeech(originalAudio(in: range)?.clip.samples ?? [])
        }

        private func originalAudio(in range: Range<Int>) -> ContinuousAudioWindow? {
            // The recorder windows form a contiguous tail, shortened as progress advances.
            guard let first = unresolvedAudio.first, let last = unresolvedAudio.last else { return nil }
            let available = range.clamped(to: first.audioRange.lowerBound..<last.audioRange.upperBound)
            guard !available.isEmpty else { return nil }
            var samples: [Float] = []
            samples.reserveCapacity(available.count)
            for window in unresolvedAudio where window.audioRange.overlaps(available) {
                let overlap = available.clamped(to: window.audioRange)
                let start = overlap.lowerBound - window.audioRange.lowerBound
                samples.append(contentsOf: window.clip.samples[start..<(start + overlap.count)])
            }
            return ContinuousAudioWindow(audioRange: available, clip: AudioClip(samples: samples))
        }

        func releaseFinalizedAudio(in run: Run) -> Bool {
            let through = min(processedThrough, volatilePiece?.audioRange.lowerBound ?? processedThrough)
            guard let first = unresolvedAudio.first, first.audioRange.lowerBound < through else { return true }

            // A recognizer watermark can advance even when no text covers
            // the input. Preserve gaps with unaccounted acoustic evidence.
            let releasedRange = first.audioRange.lowerBound..<through
            let coverage = MinutesAudioCoverage.excluding(suppressedRanges, from: finalizedSpeechRanges)
            var gaps = MinutesAudioCoverage.uncoveredSound(
                in: releasedRange, windows: unresolvedAudio, covered: coverage + run.corroboratedAmbience
            )
            // Suppressed phrases remain recoverable even below the usual noise floor.
            let discarded = discardedPhraseRanges.map { $0.clamped(to: releasedRange) }
                .filter { !$0.isEmpty }.sorted { $0.lowerBound < $1.lowerBound }
            for range in discarded {
                let kept = gaps.map(\.audioRange).sorted { $0.lowerBound < $1.lowerBound }
                let missing = MinutesAudioCoverage.excluding(kept, from: [range])
                gaps.append(contentsOf: missing.compactMap { originalAudio(in: $0) })
            }
            if !discarded.isEmpty { gaps.sort { $0.audioRange.lowerBound < $1.audioRange.lowerBound } }
            let alignedSpeech = MinutesAudioCoverage.excluding(discarded, from: coverage).compactMap { range -> Range<Int>? in
                let overlap = range.clamped(to: releasedRange)
                return overlap.isEmpty ? nil : overlap
            }
            guard run.preserveGaps(gaps, alignedSpeech: alignedSpeech) else { return false }
            run.releaseAmbience(through: through)
            finalizedSpeechRanges.removeAll { $0.upperBound <= through }
            suppressedRanges.removeAll { $0.upperBound <= through }
            discardedPhraseRanges.removeAll { $0.upperBound <= through }
            unresolvedAudio.removeAll { $0.audioRange.upperBound <= through }
            if let first = unresolvedAudio.first, first.audioRange.lowerBound < through {
                let offset = through - first.audioRange.lowerBound
                unresolvedAudio[0] = ContinuousAudioWindow(
                    audioRange: through..<first.audioRange.upperBound,
                    clip: AudioClip(samples: Array(first.clip.samples.dropFirst(offset)))
                )
            }
            return true
        }

    }

    private enum StreamCompletion {
        case closed
        case cancelled
        case failed
    }

    private enum BatchError: Error {
        case missingOrInvalidTranscript
    }

    nonisolated static let judgmentTimeoutSeconds: TimeInterval = 4
    private static let contextualTimeout: Duration = .seconds(6)
    private nonisolated static let sampleRate = 16_000
    /// Longer than a pause for thought, so the contextual judgment normally decides first.
    private static let contextualSilence: Duration = .seconds(3)
    /// Repeated sounds other than speech must not hold text back forever.
    private static let loudnessExtension: Duration = .seconds(15)
    private let protection: MinutesProtection
    private let recorder: any MinutesAudioCapturing
    private let judge: Judge?
    private let judgmentPrewarming: (@MainActor (Bool) -> Void)?
    private let prepare: MinutesConfirmation.Transform
    private let transform: MinutesConfirmation.Transform
    private let activityFactory: ActivityFactory?
    private let now: () -> ContinuousClock.Instant
    private let automaticUpdates: Bool
    private var run: Run?
    private var ticker: Task<Void, Never>?
    private var recognition: Task<Void, Never>?
    private var recognitionID: UUID?
    private var judgment: Task<Void, Never>?
    private var judgmentID: UUID?
    /// One paste at a time, across runs, because each borrows the clipboard.
    private var isDelivering = false
    /// Lets the owner hold delivery while something else is pasting.
    var allowsDelivery: @MainActor () -> Bool = { true }
    var onReplayEvent: (@MainActor (ReplayEvent) -> Void)?
    var observesReplayCandidateChurn = false
    public var onChange: (@MainActor (Snapshot) -> Void)?

    public convenience init(protection: MinutesProtection, judge: Judge? = nil) {
        self.init(protection: protection, judge: judge, judgmentPrewarming: nil)
    }

    convenience init(protection: MinutesProtection, judge: Judge?,
                     judgmentPrewarming: (@MainActor (Bool) -> Void)?,
                     prepare: @escaping MinutesConfirmation.Transform = { $0 },
                     transform: @escaping MinutesConfirmation.Transform = { $0 }) {
        self.init(protection: protection, recorder: ContinuousRecorder(), judge: judge,
                  now: { ContinuousClock().now }, automaticUpdates: true,
                  activityFactory: { try SoundAnalysisMinutesVoiceActivity(onUpdate: $0, onFailure: $1) },
                  judgmentPrewarming: judgmentPrewarming, prepare: prepare, transform: transform)
    }

    init(protection: MinutesProtection, recorder: any MinutesAudioCapturing, judge: Judge?,
         now: @escaping () -> ContinuousClock.Instant, automaticUpdates: Bool = false,
         activityFactory: ActivityFactory? = nil, judgmentPrewarming: (@MainActor (Bool) -> Void)? = nil,
         prepare: @escaping MinutesConfirmation.Transform = { $0 },
         transform: @escaping MinutesConfirmation.Transform = { $0 }) {
        self.protection = protection
        self.recorder = recorder
        self.judge = judge
        self.judgmentPrewarming = judgmentPrewarming
        self.prepare = prepare
        self.transform = transform
        self.activityFactory = activityFactory
        self.now = now
        self.automaticUpdates = automaticUpdates
        protection.onChange = { [weak self] state in self?.protectionChanged(state) }
    }

    deinit {
        ticker?.cancel()
        recognition?.cancel()
        judgment?.cancel()
    }

    public var snapshot: Snapshot {
        let allowed = protection.state.allowsRecording
        let warning: MinutesStopPolicy.Warning?
        if let run, run.stopReason == nil, case .warning(let current) = run.policy.state {
            warning = current
        } else {
            warning = nil
        }
        return Snapshot(
            isRecording: run != nil && run?.stopReason == nil,
            isFinishing: run?.stopReason != nil && run?.finished == false,
            allowsRecording: allowed,
            startedAt: run?.policy.startedAt,
            warning: allowed ? warning : nil,
            stopReason: run?.stopReason,
            stopFailure: allowed ? run?.stopFailure : nil,
            destinationName: allowed ? run?.activeDestination?.displayName : nil,
            pendingCount: allowed ? (run?.session.pending.count ?? 0) : 0,
            undeliveredCount: allowed && run?.activeDestination != nil ? (run?.session.undelivered.count ?? 0) : 0,
            hasUnverifiedDelivery: allowed && run?.hasUnverifiedDelivery == true,
            abandonedCount: allowed && run?.destination != nil && run?.activeDestination == nil
                ? (run?.session.undelivered.count ?? 0) : 0,
            activityMonitoringDegraded: allowed && run?.stopReason == nil && run?.activityMonitoringDegraded == true,
            draft: allowed ? run?.session.draft : nil,
            hasRecovery: allowed && run.map(hasRecovery) == true,
            hasRetainedContent: run.map(hasRecovery) == true,
            hasUnrecognizedAudio: allowed && run?.retainedAudio.isEmpty == false,
            // With everything already sent, a failed boundary leaves no draft to recover.
            judgmentFailed: allowed && run?.judgmentFailed == true && run?.session.draft != nil
        )
    }

    public func start(mode: MinutesConfirmation.Mode,
                      transcriber: any Transcriber, language: String?) throws {
        try start(destination: nil, mode: mode, transcriber: transcriber, language: language)
    }

    func start(destination: (any MinutesTextDestination)?, mode: MinutesConfirmation.Mode,
               transcriber: any Transcriber, language: String?) throws {
        guard protection.state.allowsRecording else { throw StartError.protectionUnavailable }
        guard mode != .contextual || judge != nil else { throw StartError.judgmentUnavailable }
        guard recognition == nil, judgment == nil,
              run.map({ $0.finished && !hasRecovery($0) }) ?? true else { throw StartError.sessionBusy }
        let created = Run(destination: destination, transcriber: transcriber,
                          language: language, mode: mode, now: now(), prepare: prepare, transform: transform)
        if observesReplayCandidateChurn { created.confirmation.observeReplayCandidates() }
        run = created
        do {
            // Keep up to 10 seconds queued while the assembler or recognizer
            // owns up to 20 seconds. The capture cap still applies while they wait.
            try recorder.start(id: created.id, pendingSampleLimit: 160_000)
        } catch {
            created.starting = false
            if created.protected || !protection.state.allowsRecording {
                stopCapture(created, protected: true)
                publish()
            } else if recorder.status(id: created.id) != nil {
                // The input tap can have admitted audio before startup failed.
                beginStop(created, reason: .recognition, failure: .captureStartFailed)
            } else {
                run = nil
            }
            throw error
        }
        created.starting = false
        guard !created.protected, protection.state.allowsRecording else {
            stopCapture(created, protected: true)
            publish()
            throw StartError.protectionUnavailable
        }
        startVoiceActivity(created)
        guard !created.protected, protection.state.allowsRecording else {
            throw StartError.protectionUnavailable
        }
        if let streaming = transcriber as? any MinutesStreamingTranscriber {
            startStreaming(streaming, run: created)
        }
        prewarmJudgment(for: created)
        startTicker()
        publish()
    }

    public func stop() {
        guard let run, run.stopReason == nil else { return }
        beginStop(run, reason: .manual)
        update()
    }

    @discardableResult
    public func setMode(_ mode: MinutesConfirmation.Mode) -> Bool {
        guard mode != .contextual || judge != nil else { return false }
        guard let run, run.stopReason == nil, protection.state.allowsRecording else { return true }
        let changed = mode != run.confirmation.mode
        if changed, judgment != nil {
            run.judgmentInvalidated = true
            // Keep the deadline while the cancelled task still occupies the judgment slot.
            judgment?.cancel()
        }
        run.confirmation.setMode(mode)
        if changed {
            run.contextualDeadline = nil
            run.judgmentRetried = false
            if mode != .contextual { judgmentPrewarming?(false) }
        }
        run.judgmentFailed = mode == .contextual && judgment != nil && run.judgmentTimedOut
        confirmAvailable(run)
        if changed { prewarmJudgment(for: run) }
        publish()
        return true
    }

    public func respond(_ response: MinutesStopPolicy.Response, to warning: MinutesStopPolicy.Warning) {
        guard let run, run.stopReason == nil else { return }
        let time = now()
        let wasDisplayed = run.policy.state == .warning(warning)
        validateActivityEvidence(run, at: time)
        guard self.run === run, run.stopReason == nil else { publish(); return }
        let state = run.policy.respond(response, to: warning, at: time)
        if response == .stopNow, wasDisplayed, state == .recording, run.activityMonitoringDegraded {
            // A tap on the current inactivity warning still honors explicit Stop
            // when stale detector evidence has just withdrawn the warning.
            applyPolicy(run.policy.stop(at: time), run: run)
        } else {
            applyPolicy(state, run: run)
        }
        publish()
    }

    var canRetryJudgment: Bool {
        guard let run else { return false }
        return run.stopReason == nil && run.judgmentFailed && protection.state.allowsRecording && judgment == nil
    }

    public func retryJudgment() {
        guard canRetryJudgment, let run else { return }
        run.judgmentFailed = false
        run.confirmation.retryJudgment()
        confirmAvailable(run)
        publish()
    }

    /// The current in-app transcript, including while capture is active.
    public var confirmedMinutes: String? {
        guard protection.state.allowsRecording, let run,
              !run.session.pending.isEmpty else { return nil }
        return run.session.pending.map(\.text).joined()
    }

    /// Call after the user copies the confirmed text. Sending the same text
    /// automatically as well would duplicate it.
    func confirmedMinutesCopied(_ text: String) {
        guard let run else { return }
        var remaining = text.utf8.count
        for entry in run.session.pending {
            remaining -= entry.text.utf8.count
            guard remaining >= 0 else { break }
            run.session.markDelivered(through: entry.sequence, verified: false)
        }
        publish()
    }

    public func recovery() -> Recovery? {
        guard let run, protection.state.allowsRecording, run.finished, hasRecovery(run) else { return nil }
        preserveRecorderAudio(run)
        return Recovery(
            pending: run.session.pending.map(\.text),
            draft: run.session.draft,
            audio: run.retainedAudio
        )
    }

    @discardableResult
    public func discardRecovery() -> Bool {
        guard let run, protection.state.allowsRecording, run.finished else { return false }
        preserveRecorderAudio(run)
        recognition?.cancel()
        judgment?.cancel()
        // Active slots remain occupied until their operations actually return.
        self.run = nil
        stopTicker()
        publish()
        return true
    }

    private func hasRecovery(_ run: Run) -> Bool {
        (!run.session.pending.isEmpty && !run.session.isFullyDelivered) || run.session.draft != nil ||
            !run.retainedAudio.isEmpty || run.processing != nil ||
            run.stream?.unresolvedAudio.isEmpty == false ||
            (run.finished && (recorder.status(id: run.id)?.pendingSampleCount ?? 0) > 0)
    }

    private func publish() { onChange?(snapshot) }

    private func startTicker() {
        guard automaticUpdates, ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.update()
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
            }
        }
    }

    private func stopTicker() {
        ticker?.cancel()
        ticker = nil
    }

    private func stopTickerIfDone(_ run: Run) {
        guard run.finished else { return }
        guard run.activeDestination == nil || run.session.undelivered.isEmpty else { return }
        stopTicker()
        // The editor may have quit since the last update.
        if run.destination != nil { publish() }
    }

    private func canDeliver(_ run: Run) -> Bool {
        self.run === run && run.activeDestination != nil && protection.state.allowsRecording && allowsDelivery()
    }

    private func deliver(_ run: Run, at time: ContinuousClock.Instant) {
        guard let destination = run.activeDestination, !isDelivering, time >= run.nextDelivery, canDeliver(run),
              let first = run.session.undelivered.first, let last = run.session.undelivered.last else { return }
        run.nextDelivery = time.advanced(by: .seconds(1))
        isDelivering = true
        let text = run.session.undelivered.map(\.text).joined()
        Task { [weak self] in
            let outcome = await destination.insert(text) { [weak self] in
                // Copying the text by hand while this waits also withdraws it.
                self?.canDeliver(run) == true && run.session.undelivered.first?.sequence == first.sequence
            }
            guard let self else { return }
            self.isDelivering = false
            if outcome != .deferred {
                run.session.markDelivered(through: last.sequence, verified: outcome == .written)
                if outcome == .unverified { run.hasUnverifiedDelivery = true }
            }
            if self.run === run { self.publish() }
        }
    }

    func update() {
        guard let run, protection.state.allowsRecording else { return }
        var now = now()
        if run.finished, run.destination != nil {
            // Only held text is left. It is sent when the editor regains focus.
            deliver(run, at: now)
            stopTickerIfDone(run)
            return
        }
        if run.stopReason == nil {
            validateActivityEvidence(run, at: now)
            applyPolicy(run.policy.advance(to: now), run: run)
        }
        if let deadline = run.processingDeadline, now >= deadline {
            beginStop(run, reason: .recognition, failure: .batchTimeout)
            finishWithoutFurtherRecognition(run)
        }
        if let deadline = run.judgmentDeadline, now >= deadline {
            run.judgmentDeadline = nil
            run.judgmentTimedOut = true
            run.judgmentFailed = run.confirmation.mode == .contextual
            if let judgmentID { onReplayEvent?(.judgmentDeadline(id: judgmentID, at: now)) }
            judgment?.cancel()
        }
        if run.stopReason == nil {
            feedVoiceActivity(run, at: now)
            now = self.now()
            validateActivityEvidence(run, at: now)
            applyPolicy(run.policy.advance(to: now), run: run)
            if let status = recorder.status(id: run.id), run.stopReason == nil {
                if status.capacityReached {
                    beginStop(run, reason: .capacity, failure: .captureBacklog)
                } else if status.captureFailed {
                    beginStop(run, reason: .recognition, failure: .captureFailed)
                }
            }
        }

        guard self.run === run, protection.state.allowsRecording else { return }
        if !run.finished {
            if let stream = run.stream {
                processStreaming(run, stream: stream, at: now)
            } else {
                processAudio(run)
            }
        }
        if let deadline = run.contextualDeadline, now >= deadline {
            confirmContextualByRules(run, at: now)
        }
        confirmAfterSilence(run, at: now)
        deliver(run, at: now)
        stopTickerIfDone(run)
        publish()
    }

    private func startStreaming(_ transcriber: any MinutesStreamingTranscriber, run: Run, baseOffset: Int = 0) {
        let (clips, input) = AsyncStream<AudioClip>.makeStream(bufferingPolicy: .bufferingOldest(100))
        let stream = StreamingRun(input: input, baseOffset: baseOffset, transcriber: transcriber)
        run.stream = stream
        let ticket = UUID()
        let language = run.language
        recognitionID = ticket
        recognition = Task { [weak self, weak run] in
            let completion: StreamCompletion
            do {
                try Task.checkCancellation()
                try await transcriber.transcribeMinutes(clips, language: language) { [weak self, weak run] update in
                    guard let run else { return }
                    self?.receivedStreamUpdate(update, run: run, stream: stream)
                }
                completion = .closed
            } catch is CancellationError {
                completion = .cancelled
            } catch {
                completion = .failed
            }
            guard let self, self.releaseRecognition(ticket), let run else { return }
            self.streamFinished(run, stream: stream, completion: completion)
        }
    }

    private func releaseRecognition(_ ticket: UUID) -> Bool {
        guard recognitionID == ticket else { return false }
        recognitionID = nil
        recognition = nil
        return true
    }

    private func processStreaming(_ run: Run, stream: StreamingRun, at now: ContinuousClock.Instant) {
        if stream.completed {
            finish(run)
            return
        }
        if let deadline = stream.inputDeadline {
            guard now >= deadline else { return }
            guard stream.rotating, run.stopReason == nil,
                  !stream.cancellingTimedOutRotation else {
                stopWithRecovery(run, reason: .recognition, failure: .streamCloseTimeout)
                return
            }
            // Wait for cancellation to drain before replacing the analyzer.
            // The existing recorder backlog limit still applies.
            stream.cancellingTimedOutRotation = true
            stream.inputDeadline = now.advanced(by: .seconds(2))
            guard applyStreamCandidate(stable: run.pieces, volatile: nil, run: run, stream: stream) else { return }
            updateDraft(run)
            recognition?.cancel()
            return
        }
        guard let status = recorder.status(id: run.id) else { return }
        let draining = run.stopReason != nil && !status.isRecording
        // An analyzer that finalizes at acoustic pauses also needs room for
        // longer uninterrupted speech. Keep the stream intact within the
        // same time budget as unrecognized audio.
        let unresolvedLimit = stream.needsQuietRotation
            ? MinutesRecoveryBudget.unrecognizedSampleLimit
            : MinutesAudioAssembler.sampleLimit
        // Catch up after a late UI tick. Use 20 ms input near the rotation
        // limit so a boundary can close before the next word is submitted.
        for _ in 0..<10 {
            guard let current = recorder.status(id: run.id) else { break }
            let room = unresolvedLimit - stream.unresolvedSampleCount
            if room <= 0, current.pendingSampleCount > 0 {
                stopWithRecovery(run, reason: .capacity, failure: .streamUnresolvedLimit)
                return
            }
            let shortPause = run.confirmation.mode == .contextual && run.activeDestination != nil && stream.canUseShortPause
            let windowSize = stream.rotationFrameSize(shortPause: shortPause) ?? Self.sampleRate / 10
            let fetchLimit = min(windowSize, room, recognitionAllowance(for: run, status: current))
            guard fetchLimit > 0, draining || current.pendingSampleCount >= fetchLimit,
                  let window = recorder.drain(id: run.id, maxSamples: fetchLimit) else { break }
            stream.unresolvedAudio.append(window)
            let clip: AudioClip
            let classifiedNonSpeech = isConfidentQuiet(window.audioRange, in: run)
            run.observeAmbience(window)
            observeLoudness(window, in: run)
            if classifiedNonSpeech {
                stream.suppressedRanges.append(window.audioRange)
                clip = AudioClip(samples: [Float](repeating: 0, count: window.audioRange.count))
            } else {
                clip = window.clip
            }
            guard window.audioRange.lowerBound == stream.submittedThrough else {
                stopWithRecovery(run, reason: .recognition, failure: .streamInputDiscontinuity)
                return
            }
            stream.submittedThrough = window.audioRange.upperBound
            switch stream.input.yield(clip) {
            case .enqueued:
                // 200 ms for live text, 300 ms normally, 150 ms near the unresolved limit.
                let normalPause = shortPause ? 3_200 : 4_800
                let acousticPause = stream.unresolvedSampleCount >= 12 * Self.sampleRate ? 2_400 : normalPause
                if !draining, stream.shouldRotate(after: clip, minimumQuietSamples: acousticPause) {
                    stream.rotating = true
                    closeStreamInput(stream, at: now)
                    return
                }
            case .dropped:
                stopWithRecovery(run, reason: .capacity, failure: .streamInputBacklog)
                return
            case .terminated:
                stopWithRecovery(run, reason: .recognition, failure: .streamInputTerminated)
                return
            @unknown default:
                stopWithRecovery(run, reason: .recognition, failure: .streamInputTerminated)
                return
            }
        }
        if !run.finished, draining, recorder.status(id: run.id)?.pendingSampleCount == 0 {
            closeStreamInput(stream, at: now)
        }
    }

    private func closeStreamInput(_ stream: StreamingRun, at now: ContinuousClock.Instant) {
        stream.inputDeadline = now.advanced(by: .seconds(4))
        stream.input.finish()
    }

    private func receivedStreamUpdate(_ update: MinutesStreamingUpdate, run: Run, stream: StreamingRun) {
        guard self.run === run, run.stream === stream, !run.protected, !run.finished,
              !stream.cancellingTimedOutRotation,
              protection.state.allowsRecording, update.revision > stream.latestRevision else { return }
        stream.latestRevision = update.revision
        var shouldReleaseAudio = update.processedThrough != nil
        if let local = update.piece {
            let localRange = local.audioRange
            guard localRange.lowerBound >= 0,
                  localRange.upperBound <= stream.submittedThrough - stream.baseOffset else {
                stopWithRecovery(run, reason: .recognition, failure: .streamInvalidPiece)
                return
            }
            let translated =
                (stream.baseOffset + localRange.lowerBound)..<(stream.baseOffset + localRange.upperBound)
            let range: Range<Int>
            if update.isPhraseFinal, let envelope = stream.speechEnvelope, translated.overlaps(envelope) {
                range = max(translated.lowerBound, envelope.lowerBound)..<min(translated.upperBound, envelope.upperBound)
            } else {
                range = translated
            }
            let piece = MinutesConfirmation.Piece(audioRange: range, text: local.text)
            let precedingEnd = run.pieces.last?.audioRange.upperBound ?? run.confirmation.confirmedThrough ?? 0
            guard !range.isEmpty, range.lowerBound >= precedingEnd,
                  range.upperBound <= stream.submittedThrough,
                  !piece.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                stopWithRecovery(run, reason: .recognition, failure: .streamInvalidPiece)
                return
            }
            if update.isPhraseFinal, stream.shouldDiscardFinalPhrase(local.text, in: translated) {
                guard applyStreamCandidate(stable: run.pieces, volatile: nil, run: run, stream: stream) else { return }
                stream.discardedPhraseRanges.append(translated)
                shouldReleaseAudio = true
            } else {
                var stable = run.pieces
                if update.isPhraseFinal { stable.append(piece) }
                let volatile = update.isPhraseFinal ? nil : piece
                guard applyStreamCandidate(stable: stable, volatile: volatile, run: run, stream: stream) else { return }
                if update.isPhraseFinal { stream.finalizedSpeechRanges.append(translated) }
                restartSilenceWithoutDetector(run)
            }
        } else if update.isPhraseFinal, stream.volatilePiece != nil {
            guard applyStreamCandidate(stable: run.pieces, volatile: nil, run: run, stream: stream) else { return }
        }
        if let processed = update.processedThrough {
            guard (0...(stream.submittedThrough - stream.baseOffset)).contains(processed) else {
                stopWithRecovery(run, reason: .recognition, failure: .streamInvalidProgress)
                return
            }
            stream.processedThrough = max(stream.processedThrough, stream.baseOffset + processed)
        }
        if shouldReleaseAudio {
            guard stream.releaseFinalizedAudio(in: run) else {
                stopWithRecovery(run, reason: .recoveryCapacity,
                                 failure: .recoveryAudioLimit)
                return
            }
            run.frontier = max(run.frontier, stream.processedThrough)
        }
        confirmAvailable(run)
        publish()
    }

    private func applyStreamCandidate(stable: [MinutesConfirmation.Piece], volatile: MinutesConfirmation.Piece?,
                                      run: Run, stream: StreamingRun) -> Bool {
        let candidate = stable + (volatile.map { [$0] } ?? [])
        run.revision += 1
        switch run.confirmation.replaceCandidate(candidate, stableCount: stable.count, revision: run.revision) {
        case .accepted:
            run.pieces = stable
            stream.volatilePiece = volatile
            if let reason = run.confirmation.replayInvalidation, let judgmentID {
                observeReplayInvalidation(reason, id: judgmentID, for: run, at: now())
            }
            return true
        case .capacityExceeded:
            stopWithRecovery(run, reason: .capacity, failure: .candidateTooLarge)
        case .invalid:
            stopWithRecovery(run, reason: .recognition, failure: .streamInvalidCandidate)
        }
        return false
    }

    private func streamFinished(_ run: Run, stream: StreamingRun, completion: StreamCompletion) {
        guard self.run === run, run.stream === stream else { return }
        guard !run.protected, !run.finished, protection.state.allowsRecording else { return }
        if stream.cancellingTimedOutRotation {
            finishTimedOutRotation(run, stream: stream, completion: completion)
            return
        }
        stream.completed = true
        guard completion == .closed, stream.inputDeadline != nil else {
            let failure: StopFailure = completion == .closed ? .streamEndedEarly : .streamFailed
            stopWithRecovery(run, reason: .recognition, failure: failure)
            return
        }
        if stream.rotating {
            // A successful close may retract a tentative phrase without a final
            // replacement. Keep its audio and remove only the tentative text.
            if stream.submittedThrough == stream.processedThrough,
               stream.volatilePiece != nil {
                guard applyStreamCandidate(stable: run.pieces, volatile: nil, run: run, stream: stream) else { return }
                guard run.preserveGaps(stream.unresolvedAudio) else {
                    stopWithRecovery(run, reason: .recoveryCapacity, failure: .recoveryAudioLimit)
                    return
                }
                stream.unresolvedAudio.removeAll()
            }
            guard stream.submittedThrough == stream.processedThrough, stream.unresolvedAudio.isEmpty,
                  let transcriber = run.transcriber as? any MinutesStreamingTranscriber else {
                stopWithRecovery(run, reason: .recognition, failure: .streamRotationIncomplete)
                return
            }
            if run.stopReason == nil || (recorder.status(id: run.id)?.pendingSampleCount ?? 0) > 0 {
                startStreaming(transcriber, run: run, baseOffset: stream.submittedThrough)
                publish()
                return
            }
        }
        // Keep unfinalized input for recovery when a normal close ends
        // without an authoritative watermark.
        run.retainedAudio.append(contentsOf: stream.unresolvedAudio)
        stream.unresolvedAudio.removeAll()
        finish(run)
        publish()
    }

    private func finishTimedOutRotation(_ run: Run, stream: StreamingRun, completion: StreamCompletion) {
        guard completion != .failed else {
            stopWithRecovery(run, reason: .recognition, failure: .streamFailed)
            return
        }
        let instant = now()
        if run.stopReason == nil {
            validateActivityEvidence(run, at: instant)
            applyPolicy(run.policy.advance(to: instant), run: run)
        }
        guard self.run === run, !run.protected, !run.finished, protection.state.allowsRecording else { return }
        guard run.stopReason == nil, let deadline = stream.inputDeadline, instant < deadline,
              let status = recorder.status(id: run.id), status.isRecording,
              let transcriber = run.transcriber as? any MinutesStreamingTranscriber else {
            stopWithRecovery(run, reason: .recognition, failure: .streamCloseTimeout)
            return
        }
        if status.capacityReached {
            stopWithRecovery(run, reason: .capacity, failure: .captureBacklog)
            return
        }
        if status.captureFailed {
            stopWithRecovery(run, reason: .recognition, failure: .captureFailed)
            return
        }
        // Final pieces stay intact. Audio still owned by the old analyzer
        // goes to recovery, and only unsent audio reaches the new analyzer.
        guard run.preserveGaps(stream.unresolvedAudio) else {
            stopWithRecovery(run, reason: .recoveryCapacity, failure: .recoveryAudioLimit)
            return
        }
        stream.unresolvedAudio.removeAll()
        restartSilenceWithoutDetector(run)
        startStreaming(transcriber, run: run, baseOffset: stream.submittedThrough)
        publish()
    }

    private func stopWithRecovery(_ run: Run, reason: StopReason, failure: StopFailure? = nil) {
        beginStop(run, reason: reason, failure: failure)
        finishWithoutFurtherRecognition(run)
        publish()
    }

    private func recognitionAllowance(for run: Run, status: ContinuousRecordingStatus) -> Int {
        guard run.activity != nil else { return Int.max }
        // A callback may append samples between the activity peek and the
        // recognition drain. Keep them for the next activity submission.
        let recognitionOffset = status.capturedThrough - status.pendingSampleCount
        var through = run.activitySubmittedThrough
        if let quiet = run.confidentNonSpeech,
           recognitionOffset >= quiet.lowerBound + Self.sampleRate {
            // Delay only the interior of sustained non-speech. A new speech or
            // uncertain observation immediately releases the pending raw samples.
            through = quiet.upperBound - Self.sampleRate / 2
        }
        return max(0, through - recognitionOffset)
    }

    private func isConfidentQuiet(_ range: Range<Int>, in run: Run) -> Bool {
        guard let quiet = run.confidentNonSpeech else { return false }
        return range.lowerBound >= quiet.lowerBound + Self.sampleRate &&
            range.upperBound <= quiet.upperBound - Self.sampleRate / 2
    }

    private func processAudio(_ run: Run) {
        guard let status = recorder.status(id: run.id) else { return }
        let draining = run.stopReason != nil && !status.isRecording
        let fetchLimit = min(Self.sampleRate, run.assembler.availableRoom,
                             recognitionAllowance(for: run, status: status))
        if fetchLimit > 0, (draining || status.pendingSampleCount >= fetchLimit),
           let window = recorder.drain(id: run.id, maxSamples: fetchLimit) {
            let classifiedNonSpeech = isConfidentQuiet(window.audioRange, in: run)
            run.observeAmbience(window)
            observeLoudness(window, in: run)
            run.assembler.append(window, confirmedQuiet: classifiedNonSpeech)
        }
        // Keep the recorder queue draining into the bounded assembler while
        // the current clip is transcribed. Start only one recognition at a time.
        guard recognition == nil, run.processing == nil else { return }
        let inputEnded = draining && recorder.status(id: run.id)?.pendingSampleCount == 0
        switch run.assembler.next(final: inputEnded) {
        case .utterance(let window, let speech, let masked):
            recognize(window, speech: speech, masked: masked, in: run)
        case .skipped(let window):
            let gaps = MinutesAudioCoverage.uncoveredSound(in: window.audioRange, windows: [window],
                                                           covered: run.corroboratedAmbience)
            guard run.preserveGaps(gaps) else {
                // This prefix has already left the assembler. Keep its source
                // audio once before the stop path collects the remaining tail.
                run.retainedAudio.append(contentsOf: gaps)
                stopWithRecovery(run, reason: .recoveryCapacity,
                                 failure: .recoveryAudioLimit)
                return
            }
            run.releaseAmbience(through: window.audioRange.upperBound)
            run.frontier = window.audioRange.upperBound
            confirmAvailable(run)
            if inputEnded && run.assembler.isEmpty { finish(run) }
        case .waiting:
            if inputEnded { finish(run) }
        case .unresolved:
            beginStop(run, reason: .capacity, failure: .assemblerLimit)
            finishWithoutFurtherRecognition(run)
        }
    }

    private func recognize(_ window: ContinuousAudioWindow, speech: Range<Int>, masked: [Range<Int>], in run: Run) {
        run.processing = window
        run.processingDeadline = now().advanced(by: .seconds(12))
        let transcriber = run.transcriber
        let language = run.language
        let ticket = UUID()
        recognitionID = ticket
        recognition = Task { [weak self, weak run] in
            let result: Result<MinutesTimedResult, Error>
            do {
                try Task.checkCancellation()
                if let timed = transcriber as? any MinutesTimedTranscriber {
                    let local = try await timed.transcribeAligned(window.clip, language: language)
                    result = .success(try Self.sessionAlignment(local, window: window))
                } else {
                    let text = try await transcriber.transcribe(window.clip, language: language)
                    let usable = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !usable.isEmpty else { throw BatchError.missingOrInvalidTranscript }
                    result = .success(.init(pieces: [.init(audioRange: speech, text: usable)]))
                }
            } catch {
                result = .failure(error)
            }
            guard let self, self.releaseRecognition(ticket), let run else { return }
            self.recognized(result, run: run, window: window, masked: masked)
        }
    }

    private static func sessionAlignment(
        _ local: MinutesTimedResult, window: ContinuousAudioWindow
    ) throws -> MinutesTimedResult {
        guard local.pieces.isEmpty == local.alignedSpeech.isEmpty else { throw BatchError.missingOrInvalidTranscript }
        let start = window.audioRange.lowerBound
        var end = 0
        let pieces = try local.pieces.map { piece -> MinutesConfirmation.Piece in
            let range = piece.audioRange
            guard !range.isEmpty, range.lowerBound >= end, range.upperBound <= window.clip.samples.count,
                  !piece.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw BatchError.missingOrInvalidTranscript
            }
            end = range.upperBound
            return .init(audioRange: (start + range.lowerBound)..<(start + range.upperBound), text: piece.text)
        }
        end = 0
        let alignedSpeech = try local.alignedSpeech.map { range in
            guard !range.isEmpty, range.lowerBound >= end, range.upperBound <= window.clip.samples.count else {
                throw BatchError.missingOrInvalidTranscript
            }
            end = range.upperBound
            return (start + range.lowerBound)..<(start + range.upperBound)
        }
        return MinutesTimedResult(pieces: pieces, alignedSpeech: alignedSpeech)
    }

    private func recognized(_ result: Result<MinutesTimedResult, Error>, run: Run,
                            window: ContinuousAudioWindow, masked: [Range<Int>]) {
        guard self.run === run else { return }
        guard !run.protected, !run.finished, protection.state.allowsRecording else { return }
        if let deadline = run.processingDeadline, now() >= deadline {
            stopWithRecovery(run, reason: .recognition, failure: .batchTimeout)
            return
        }
        // A missing alignment is confined to this batch. Preserve the entire clip
        // without inventing text or timestamps, and let the next batch proceed.
        let missingAlignment: Bool
        switch result {
        case .success(let batch): missingAlignment = batch.pieces.isEmpty
        case .failure(let error): missingAlignment = error is any MinutesClipRecoverableFailure
        }
        if missingAlignment {
            guard run.preserveGaps([window]) else {
                stopWithRecovery(run, reason: .recoveryCapacity, failure: .recoveryAudioLimit)
                return
            }
            run.releaseAmbience(through: window.audioRange.upperBound)
            run.processing = nil
            run.processingDeadline = nil
            publish()
            return
        }
        guard case .success(let batch) = result, !batch.pieces.isEmpty else {
            let failure: StopFailure
            if case .failure(let error) = result, !missingAlignment, !(error is BatchError) {
                failure = .batchFailed
            } else {
                failure = .batchInvalidTranscript
            }
            stopWithRecovery(run, reason: .recognition, failure: failure)
            return
        }

        let candidate = run.pieces + batch.pieces
        run.revision += 1
        switch run.confirmation.replaceCandidate(candidate, stableCount: candidate.count, revision: run.revision) {
        case .accepted:
            break
        case .invalid:
            stopWithRecovery(run, reason: .capacity, failure: .batchInvalidCandidate)
            return
        case .capacityExceeded:
            stopWithRecovery(run, reason: .capacity, failure: .candidateTooLarge)
            return
        }
        let coverage = MinutesAudioCoverage.excluding(masked, from: batch.alignedSpeech)
        let gaps = MinutesAudioCoverage.uncoveredSound(in: window.audioRange, windows: [window],
                                                        covered: coverage + run.corroboratedAmbience)
        guard run.preserveGaps(gaps, alignedSpeech: coverage) else {
            stopWithRecovery(run, reason: .recoveryCapacity,
                                 failure: .recoveryAudioLimit)
            return
        }
        run.releaseAmbience(through: window.audioRange.upperBound)
        run.processing = nil
        run.processingDeadline = nil
        run.pieces = candidate
        restartSilenceWithoutDetector(run)
        run.frontier = window.audioRange.upperBound
        confirmAvailable(run)
        publish()
    }

    private func confirmAvailable(_ run: Run, final: Bool = false) {
        guard !run.protected, !run.finished else { return }
        switch run.confirmation.mode {
        case .silence:
            var rejected = false
            run.confirmation.confirmSilence(through: run.frontier, final: final, prepare: run.prepare, transform: run.transform) { text, range in
                let accepted = run.enqueue(text, range: range)
                rejected = !accepted
                return accepted
            }
            updateDraft(run)
            if rejected {
                beginStop(run, reason: .capacity, failure: .confirmedOutputRejected)
                finishWithoutFurtherRecognition(run)
            }
        case .contextual:
            updateDraft(run)
            let head = run.confirmation.stableHead
            if let observe = onReplayEvent, run.replayStableHead != head {
                run.replayStableHead = head
                observe(.stableHead(run.replayStableHead?.audioRange, at: now()))
            }
            guard head != nil else { return }
            let started = now()
            let totalDeadline = run.contextualDeadline ?? started.advanced(by: Self.contextualTimeout)
            if started >= totalDeadline {
                confirmContextualByRules(run, at: started)
                return
            }
            if judgment != nil {
                run.contextualDeadline = totalDeadline
                return
            }
            guard let judge else { return }
            if final {
                if run.finalJudgmentRequested {
                    confirmContextualByRules(run, at: started, usePauseRules: false)
                    return
                }
                run.confirmation.retryJudgment()
            } else {
                // Leave the final recognition results to the judgment at EOF.
                guard run.stopReason == nil else { return }
            }
            guard let request = run.confirmation.beginJudgment() else { return }
            run.contextualDeadline = totalDeadline
            run.finalJudgmentRequested = final
            run.judgmentFailed = false
            let deadline = min(totalDeadline, started.advanced(by: .seconds(Self.judgmentTimeoutSeconds)))
            run.judgmentDeadline = deadline
            run.judgmentTimedOut = false
            let ticket = UUID()
            judgmentID = ticket
            run.replayInvalidationReported = false
            if let observe = onReplayEvent, let first = request.pieces.first,
               let last = request.pieces.prefix(request.stableCount).last {
                run.replayRequestCount += 1
                observe(.judgmentStarted(id: ticket, sequence: run.replayRequestCount, revision: request.revision,
                                         final: final, stable: first.audioRange.lowerBound..<last.audioRange.upperBound,
                                         at: started, deadline: deadline))
            }
            judgment = Task { [weak self, weak run] in
                let result: Result<MinutesConfirmation.Decision, Error>
                do {
                    try Task.checkCancellation()
                    result = .success(try await judge(request))
                } catch {
                    result = .failure(error)
                }
                guard let self, self.releaseJudgment(ticket), let run else { return }
                self.judged(result, request: request, ticket: ticket, run: run)
            }
        }
    }

    /// A normal wait can end after sustained silence while no inference is active.
    private func confirmAfterSilence(_ run: Run, at time: ContinuousClock.Instant) {
        guard run.stopReason == nil, !run.finished, judgment == nil,
              run.processing == nil, run.stream?.volatilePiece == nil, run.stream?.inputDeadline == nil,
              time - run.lastSpeech >= Self.contextualSilence else { return }
        confirmContextualByRules(run, at: time, usePauseRules: false)
    }

    private func confirmContextualByRules(_ run: Run, at time: ContinuousClock.Instant, usePauseRules: Bool = true) {
        guard !run.protected, !run.finished,
              let accepted = run.confirmation.confirmByRules(usePauseRules: usePauseRules, prepare: run.prepare, transform: run.transform,
                                                             enqueue: run.enqueue)
        else { return }
        guard accepted else {
            stopWithRecovery(run, reason: .capacity, failure: .confirmedOutputRejected)
            return
        }
        if judgment != nil {
            run.judgmentInvalidated = true
            judgment?.cancel()
        }
        run.contextualDeadline = nil
        run.judgmentRetried = false
        run.finalJudgmentRequested = false
        observeConfirmation(id: nil, for: run, at: time)
        run.judgmentFailed = false
        updateDraft(run)
    }

    /// Call before `updateDraft` drops the confirmed pieces.
    private func observeConfirmation(id: UUID?, for run: Run, at instant: ContinuousClock.Instant) {
        guard let onReplayEvent, let start = run.pieces.first?.audioRange.lowerBound,
              let end = run.confirmation.confirmedThrough, start < end else { return }
        onReplayEvent(.confirmed(id: id, range: start..<end, at: instant))
    }

    /// Without a working speech detector, silence can only be counted from the
    /// latest loud input, the recognizer's latest text, or its restart after it stalled.
    private func restartSilenceWithoutDetector(_ run: Run) {
        guard run.activity == nil || run.activityMonitoringDegraded else { return }
        run.lastSpeech = now()
        run.lastVerifiedSpeech = run.lastSpeech
    }

    /// The recognizer can stay behind while someone keeps talking. Use the
    /// highest boundary ceiling so ordinary room noise still counts as silence.
    private func observeLoudness(_ window: ContinuousAudioWindow, in run: Run) {
        let time = now()
        guard run.activity == nil || run.activityMonitoringDegraded,
              time - run.lastVerifiedSpeech < Self.loudnessExtension else { return }
        let samples = window.clip.samples
        let power = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(max(1, samples.count))
        let ceiling = MinutesAudioAssembler.boundaryThreshold(after: MinutesAudioAssembler.sampleLimit)
        if power >= ceiling * ceiling { run.lastSpeech = time }
    }

    private func releaseJudgment(_ ticket: UUID) -> Bool {
        guard judgmentID == ticket else { return false }
        judgmentID = nil
        judgment = nil
        return true
    }

    private func judged(_ result: Result<MinutesConfirmation.Decision, Error>,
                        request: MinutesConfirmation.Request, ticket: UUID, run: Run) {
        guard self.run === run else { return }
        let returned = now()
        let expired = run.judgmentTimedOut || run.judgmentDeadline.map { returned >= $0 } == true
        run.judgmentDeadline = nil
        guard !run.protected, !run.finished, protection.state.allowsRecording else {
            onReplayEvent?(.judgmentResolved(id: ticket, outcome: expired ? .timedOut : .stale, at: returned))
            return
        }
        if run.judgmentInvalidated {
            onReplayEvent?(.judgmentResolved(id: ticket, outcome: .stale, at: returned))
            run.judgmentInvalidated = false
            run.confirmation.abandon(request)
            run.judgmentFailed = false
            confirmAvailable(run)
            prewarmJudgment(for: run)
            publish()
            return
        }
        if expired {
            onReplayEvent?(.judgmentResolved(id: ticket, outcome: .timedOut, at: returned))
            handleJudgmentFailure(run, request: request, at: returned)
            prewarmJudgment(for: run)
            publish()
            return
        }
        switch result {
        case .failure(let error):
            onReplayEvent?(.judgmentResolved(id: ticket, outcome: error is CancellationError ? .cancelled : .error,
                                             at: returned))
            let failure = error as? MinutesJudge.Failure
            handleJudgmentFailure(run, request: request, at: returned,
                                  retryable: failure != .unavailable && failure != .candidateTooLarge)
        case .success(let decision):
            if observesReplayCandidateChurn, let reason = run.confirmation.replayInvalidation(for: decision) {
                observeReplayInvalidation(reason, id: ticket, for: run, at: returned)
            }
            let resolution = run.confirmation.resolve(request, decision: decision, prepare: run.prepare, transform: run.transform,
                                                      enqueue: run.enqueue)
            if resolution == .queued { observeConfirmation(id: ticket, for: run, at: now()) }
            let outcome: ReplayEvent.JudgmentOutcome
            switch resolution {
            case .waiting: outcome = .waiting
            case .queued: outcome = .queued
            case .stale: outcome = .stale
            case .queueRejected: outcome = .queueRejected
            }
            onReplayEvent?(.judgmentResolved(id: ticket, outcome: outcome, at: returned))
            // A confirmed prefix leaves a tail that still needs its own judgment at EOF.
            if resolution == .queued || resolution == .waiting {
                run.contextualDeadline = nil
                run.judgmentRetried = false
            }
            if resolution == .queued || resolution == .stale {
                run.finalJudgmentRequested = false
            }
            if resolution == .queueRejected {
                beginStop(run, reason: .capacity, failure: .confirmedOutputRejected)
                finishWithoutFurtherRecognition(run)
            }
        }
        updateDraft(run)
        confirmAvailable(run)
        prewarmJudgment(for: run)
        publish()
    }

    private func handleJudgmentFailure(_ run: Run, request: MinutesConfirmation.Request,
                                       at time: ContinuousClock.Instant, retryable: Bool = true) {
        let canRetry = run.confirmation.canRetry(request)
        run.confirmation.abandon(request)
        if !canRetry {
            run.judgmentFailed = false
            run.finalJudgmentRequested = false
            confirmAvailable(run)
            return
        }
        run.judgmentFailed = true
        if retryable, !run.judgmentRetried, let deadline = run.contextualDeadline, time < deadline {
            run.judgmentRetried = true
            run.finalJudgmentRequested = false
            run.confirmation.retryJudgment()
            confirmAvailable(run)
        } else {
            confirmContextualByRules(run, at: time)
        }
    }

    private func observeReplayInvalidation(_ reason: MinutesConfirmation.ReplayInvalidation, id: UUID,
                                           for run: Run, at instant: ContinuousClock.Instant) {
        guard !run.replayInvalidationReported, let onReplayEvent else { return }
        run.replayInvalidationReported = true
        onReplayEvent(.judgmentInvalidated(id: id, reason: reason, at: instant))
    }

    private func prewarmJudgment(for run: Run) {
        guard run.stopReason == nil, !run.protected, protection.state.allowsRecording,
              run.confirmation.mode == .contextual, judgment == nil else { return }
        judgmentPrewarming?(true)
    }

    private func updateDraft(_ run: Run) {
        if let end = run.confirmation.confirmedThrough {
            run.pieces.removeAll { $0.audioRange.upperBound <= end }
        }
        run.session.setDraft(run.confirmation.draft(prepare: run.prepare, run.transform))
    }

    private func beginStop(_ run: Run, reason: StopReason, failure: StopFailure? = nil) {
        if run.stopFailure == nil, !run.protected {
            run.stopFailure = failure ?? (recorder.status(id: run.id)?.captureFailed == true ? .captureFailed : nil)
        }
        guard run.stopReason == nil else { return }
        run.stopReason = reason
        stopCapture(run, protected: false)
        if run.stopFailure == nil, !run.protected, recorder.status(id: run.id)?.captureFailed == true {
            run.stopFailure = .captureFailed
        }
        judgmentPrewarming?(false)
        stopVoiceActivity(run)
        if let deadline = run.processingDeadline {
            run.processingDeadline = min(deadline, now().advanced(by: .seconds(4)))
        }
        if !run.protected { startTicker() }
    }

    private func stopCapture(_ run: Run, protected: Bool) {
        guard !run.captureStopRequested else { return }
        run.captureStopRequested = true
        recorder.stop(id: run.id, protected: protected)
    }

    private func observeRecognitionEnd(_ end: ReplayEvent.RecognitionEnd, for run: Run) {
        guard let observe = onReplayEvent, !run.replayRecognitionReported else { return }
        run.replayRecognitionReported = true
        observe(.recognitionEnded(end))
    }

    private func finish(_ run: Run) {
        observeRecognitionEnd(.normal, for: run)
        confirmAvailable(run, final: true)
        guard !run.finished else { return }
        if run.confirmation.mode == .contextual, run.confirmation.stableHead != nil { return }
        run.session.closeConfirmation()
        run.finished = true
        if let diagnostics = run.confirmation.replayCandidateDiagnostics {
            onReplayEvent?(.candidateDiagnostics(diagnostics))
        }
        onReplayEvent?(.finished(stableCandidate: !run.pieces.isEmpty,
                                 volatileCandidate: run.stream?.volatilePiece != nil))
    }

    private func finishWithoutFurtherRecognition(_ run: Run) {
        observeRecognitionEnd(run.protected ? .protection : .recovery, for: run)
        if let processing = run.processing {
            run.retainedAudio.append(processing)
            run.processing = nil
            recognition?.cancel()
        }
        run.processingDeadline = nil
        if let stream = run.stream {
            stream.input.finish()
            recognition?.cancel()
            run.retainedAudio.append(contentsOf: stream.unresolvedAudio)
            stream.unresolvedAudio.removeAll()
        }
        if let unresolved = run.assembler.takeUnresolved() {
            run.retainedAudio.append(unresolved)
        }
        run.session.closeConfirmation()
        run.finished = true
    }

    private func preserveRecorderAudio(_ run: Run) {
        while let window = recorder.drain(id: run.id, maxSamples: Self.sampleRate) {
            run.retainedAudio.append(window)
        }
    }

    private func protectionChanged(_ state: MinutesProtection.State) {
        if !state.allowsRecording, let run {
            recorder.sealForProtection(id: run.id)
            run.protected = true
            if !run.finished {
                run.stopReason = .protection
                run.stopFailure = nil
            }
            // A synchronous protection callback can run inside start. Invalidate
            // the reservation now and close any late grant immediately on return.
            if !run.starting { stopCapture(run, protected: true) }
            judgmentPrewarming?(false)
            stopVoiceActivity(run)
            recognition?.cancel()
            judgment?.cancel()
            finishWithoutFurtherRecognition(run)
            stopTicker()
        }
        publish()
    }

    private func startVoiceActivity(_ run: Run) {
        guard protection.state.allowsRecording else { return }
        guard let activityFactory else {
            suspendInactivity(run, at: now())
            return
        }
        let detector = try? activityFactory({ [weak self, weak run] update in
            guard let run else { return }
            self?.receivedVoiceActivity(update, run: run)
        }, { [weak self, weak run] in
            guard let run else { return }
            self?.voiceActivityFailed(run)
        })
        if run.stopReason == nil, protection.state.allowsRecording {
            run.activity = detector
            if detector == nil { suspendInactivity(run, at: now()) }
        } else {
            detector?.cancel()
        }
    }

    private func validateActivityEvidence(_ run: Run, at time: ContinuousClock.Instant) {
        guard run.stopReason == nil, run.activity != nil, protection.state.allowsRecording else { return }
        expireActivityEvidence(run, at: time)
        guard run.stopReason == nil else { return }
        if let status = recorder.status(id: run.id),
           run.activitySubmittedThrough < status.capturedThrough - status.pendingSampleCount {
            voiceActivityFailed(run)
            return
        }
        if let previous = run.lastActivitySubmission,
           run.activityClassifiedThrough < run.activitySubmittedThrough,
           time - previous > .seconds(1) {
            voiceActivityFailed(run)
        }
    }

    private func feedVoiceActivity(_ run: Run, at time: ContinuousClock.Instant) {
        guard let activity = run.activity, run.stopReason == nil, protection.state.allowsRecording else { return }
        guard let audio = recorder.peek(id: run.id, from: run.activitySubmittedThrough,
                                        maxSamples: Self.sampleRate) else { return }
        guard self.run === run, run.stopReason == nil, run.activity != nil, protection.state.allowsRecording else { return }
        guard audio.audioRange.lowerBound == run.activitySubmittedThrough else {
            voiceActivityFailed(run)
            return
        }
        run.activitySubmittedThrough = audio.audioRange.upperBound
        run.lastActivitySubmission = time
        do {
            try activity.submit(audio)
        } catch {
            voiceActivityFailed(run)
        }
    }

    private func receivedVoiceActivity(_ update: MinutesVoiceActivityUpdate, run: Run) {
        guard self.run === run, run.activity != nil, run.stopReason == nil,
              protection.state.allowsRecording,
              let submittedAt = run.lastActivitySubmission,
              update.audioRange.lowerBound >= 0, !update.audioRange.isEmpty,
              update.audioRange.upperBound > run.activityClassifiedThrough,
              update.audioRange.upperBound <= run.activitySubmittedThrough else { return }
        run.activityClassifiedThrough = update.audioRange.upperBound
        let observedAt = now()
        expireActivityEvidence(run, at: observedAt)
        guard run.stopReason == nil,
              observedAt - submittedAt <= .seconds(1),
              let capturedThrough = recorder.status(id: run.id)?.capturedThrough,
              capturedThrough - update.audioRange.upperBound <= Self.sampleRate else { return }

        let speaking: Bool
        switch update.state {
        case .speech:
            speaking = true
            run.lastSpeech = observedAt
            run.lastVerifiedSpeech = observedAt
        case .nonSpeech: speaking = false
        case .unknown:
            suspendInactivity(run, at: observedAt)
            publish()
            return
        }
        if let previous = run.qualifiedActivityThrough, update.audioRange.lowerBound > previous {
            suspendInactivity(run, at: observedAt)
        }
        guard run.stopReason == nil else { return }
        if update.confidentlyNonSpeech, update.state == .nonSpeech {
            if let quiet = run.confidentNonSpeech, update.audioRange.lowerBound <= quiet.upperBound {
                run.confidentNonSpeech = quiet.lowerBound..<update.audioRange.upperBound
            } else {
                run.confidentNonSpeech = update.audioRange
            }
        } else {
            run.confidentNonSpeech = nil
        }
        if update.allowsAmbientCorroboration, update.state == .nonSpeech {
            if let previous = run.ambientEvidence, update.audioRange.lowerBound <= previous.upperBound {
                run.ambientEvidence = previous.lowerBound..<update.audioRange.upperBound
            } else {
                run.ambientEvidence = update.audioRange
            }
        } else {
            run.ambientEvidence = nil
        }
        run.activityMonitoringDegraded = false
        run.lastQualifiedActivity = observedAt
        run.qualifiedActivityThrough = update.audioRange.upperBound
        applyPolicy(run.policy.speechChanged(isSpeaking: speaking, at: observedAt), run: run)
        publish()
    }

    private func expireActivityEvidence(_ run: Run, at time: ContinuousClock.Instant) {
        let lastEvidence = run.lastQualifiedActivity ?? run.policy.startedAt
        if time - lastEvidence > .seconds(1), !run.activityMonitoringDegraded {
            suspendInactivity(run, at: time)
        }
    }

    private func suspendInactivity(_ run: Run, at time: ContinuousClock.Instant) {
        run.activityMonitoringDegraded = true
        run.lastQualifiedActivity = nil
        run.qualifiedActivityThrough = nil
        run.confidentNonSpeech = nil
        run.ambientEvidence = nil
        applyPolicy(run.policy.suspendInactivity(at: time), run: run)
    }

    private func voiceActivityFailed(_ run: Run) {
        guard self.run === run, run.stopReason == nil, let detector = run.activity else { return }
        run.activity = nil
        suspendInactivity(run, at: now())
        detector.cancel()
        publish()
    }

    private func stopVoiceActivity(_ run: Run) {
        let detector = run.activity
        run.activity = nil
        run.confidentNonSpeech = nil
        detector?.cancel()
    }

    private func applyPolicy(_ state: MinutesStopPolicy.State, run: Run) {
        guard case .stopped(let reason) = state else { return }
        switch reason {
        case .manual: beginStop(run, reason: .manual)
        case .inactivity: beginStop(run, reason: .inactivity)
        case .duration: beginStop(run, reason: .duration)
        }
    }

}
