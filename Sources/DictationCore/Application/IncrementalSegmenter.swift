import Foundation

/// Per-recording state of incremental processing, and its only owner and mutator. Owned by one
/// recording; once that recording ends it is either consumed (`finish`) or cancelled, never
/// reused, so results cannot leak into the next one.
///
/// Main actor: segment jobs are `Task {}`s created here, so they inherit the main actor and their
/// writes to `JobFlags` / `completedCount` cannot race with the scans. The transcription and
/// cleanup inside a job (`SegmentRunner.run`) run off the main actor.
@MainActor
final class IncrementalSegmenter {
    let config: SegmentConfig
    private let planner: SegmentPlanner
    /// Wall-clock limit for transcribing a clip of the given length.
    private let transcriptionTimeout: @Sendable (TimeInterval) -> TimeInterval
    private var scanState = SegmentPlanner.Scan()
    private var lastBoundary = 0
    private var jobs: [Task<SegmentOutcome, Never>] = []
    private var completedCount = 0
    /// A segment started before its pause was long enough to be certain (see `speculativeDelay`).
    private var speculative: SpeculativeSegment?

    init(config: SegmentConfig, planner: SegmentPlanner,
         transcriptionTimeout: @escaping @Sendable (TimeInterval) -> TimeInterval) {
        self.config = config
        self.planner = planner
        self.transcriptionTimeout = transcriptionTimeout
    }

    /// Whether anything was queued or speculated during the recording.
    var hasWork: Bool { !jobs.isEmpty || speculative != nil }

    /// Queues every newly closed segment of `samples` (the recording so far), and speculates on
    /// the open one after `speculativeDelay` of silence (nil: no speculation).
    func scan(_ samples: [Float], speculativeDelay: TimeInterval?) {
        while let boundary = planner.advance(&scanState, over: samples) {
            let start = min(lastBoundary, boundary)
            lastBoundary = boundary
            // A speculation covers this segment only if it ended at exactly this boundary.
            if let spec = speculative, spec.start == start, spec.end == boundary {
                promote(spec)
            } else {
                discardSpeculation()
                enqueueSegment(Array(samples[start..<boundary]))
            }
            speculative = nil
        }
        guard let delay = speculativeDelay else { return }
        let end = planner.speculativeEnd(scanState, delay: delay).flatMap { $0 <= samples.count ? $0 : nil }
        if let spec = speculative, spec.end != end {
            discardSpeculation()  // speech resumed, or the open segment changed
        }
        if speculative == nil, let end {
            let start = lastBoundary
            speculative = makeSegmentJob(Array(samples[start..<end]), start: start, end: end, counted: false)
        }
    }

    /// Suspends until every segment queued so far has finished.
    func waitForQueued() async {
        _ = await jobs.last?.value
        _ = await speculative?.job.value
    }

    /// Queues the tail after the last boundary and waits for every segment. Returns nil when the
    /// whole clip must be processed in one pass instead (a segment failed, or the wait ran out).
    func finish(clip: AudioClip) async -> (outcomes: [SegmentOutcome], precomputed: Int)? {
        let tailStart = min(lastBoundary, clip.samples.count)
        if tailStart < clip.samples.count {
            // A speculation that ended where the speech ended is the tail already, provided no
            // speech came after it.
            if let spec = speculative, spec.start == tailStart, spec.end <= clip.samples.count,
               SpeechGate.isSilent(Array(clip.samples[spec.end...])) {
                promote(spec)
                speculative = nil
            } else {
                discardSpeculation()
                // Nothing usable was computed yet: one pass over the clip, not a tail that would
                // have to be repeated over the whole clip if it failed.
                if jobs.isEmpty { return nil }
                enqueueSegment(Array(clip.samples[tailStart...]))
            }
        }
        if jobs.isEmpty { return nil }
        let precomputed = completedCount
        let jobs = self.jobs
        // Every job has its own timeouts; this caps the total wait after release at what a
        // single pass over the clip would be allowed, plus one cleanup allowance per pending segment.
        let pending = Double(jobs.count - precomputed)
        let limit = transcriptionTimeout(clip.duration)
            + (config.cleaner == nil ? 0 : config.cleanerTimeout * pending)
        do {
            let outcomes = try await raceWithTimeout(seconds: limit) { () -> [SegmentOutcome] in
                var results: [SegmentOutcome] = []
                for job in jobs { results.append(await job.value) }
                return results
            }
            guard !outcomes.contains(where: { $0.error != nil }) else { return nil }
            return (outcomes, precomputed)
        } catch {
            cancel()
            return nil
        }
    }

    /// Makes queued segments skip their work. A segment already inside the model finishes on its
    /// own timeouts; its result is dropped with this segmenter.
    func cancel() {
        jobs.forEach { $0.cancel() }
        discardSpeculation()
    }

    private func enqueueSegment(_ samples: [Float]) {
        let segment = makeSegmentJob(samples, start: 0, end: 0, counted: true)
        jobs.append(segment.job)
    }

    /// Creates the job for one segment, chained behind the jobs queued so far. `counted: false`
    /// is a speculative job: it counts as a precomputed segment only once promoted.
    private func makeSegmentJob(_ samples: [Float], start: Int, end: Int, counted: Bool) -> SpeculativeSegment {
        let clip = AudioClip(samples: samples)
        let timeout = transcriptionTimeout(clip.duration)
        let config = self.config
        let previous = jobs.last
        let flags = JobFlags(counted: counted)
        let job = Task { [weak self] () -> SegmentOutcome in
            // Serial: one segment at a time (parallel model sessions are slower, not faster).
            let before = await previous?.value
            if Task.isCancelled || before?.error != nil {
                return SegmentOutcome(error: "skipped")  // discarded, or a fallback is already certain
            }
            let outcome = await SegmentRunner.run(clip, config: config, transcriptionTimeout: timeout)
            flags.finished = true
            if flags.counted { self?.completedCount += 1 }
            return outcome
        }
        return SpeculativeSegment(start: start, end: end, job: job, flags: flags)
    }

    /// Makes a speculative segment a real one.
    private func promote(_ spec: SpeculativeSegment) {
        jobs.append(spec.job)
        spec.flags.counted = true
        if spec.flags.finished { completedCount += 1 }
    }

    private func discardSpeculation() {
        speculative?.job.cancel()
        speculative = nil
    }
}

/// Completion bookkeeping shared between a segment job and its segmenter (main actor only).
private final class JobFlags {
    var finished = false
    var counted: Bool
    init(counted: Bool) { self.counted = counted }
}

private struct SpeculativeSegment {
    let start: Int
    let end: Int
    let job: Task<SegmentOutcome, Never>
    let flags: JobFlags
}
