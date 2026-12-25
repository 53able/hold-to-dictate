import AVFoundation
import CoreMedia
import DictationCore
import Foundation
import SoundAnalysis

struct MinutesVoiceActivityUpdate: Sendable, Equatable {
    enum State: Sendable, Equatable {
        case speech
        case nonSpeech
        case unknown
    }

    let audioRange: Range<Int>
    let state: State
    /// Stricter than the threshold used for the inactivity timer.
    let confidentlyNonSpeech: Bool
    let allowsAmbientCorroboration: Bool

    init(audioRange: Range<Int>, state: State, confidentlyNonSpeech: Bool = false,
         allowsAmbientCorroboration: Bool? = nil) {
        self.audioRange = audioRange
        self.state = state
        self.confidentlyNonSpeech = confidentlyNonSpeech
        self.allowsAmbientCorroboration = allowsAmbientCorroboration ?? confidentlyNonSpeech
    }
}

@MainActor
protocol MinutesVoiceActivity: AnyObject {
    func submit(_ window: ContinuousAudioWindow) throws
    func cancel()
}

/// Uses the bundled sound classifier independently of the selected recognizer.
/// The caller decides how to apply source-timed evidence to recording deadlines.
@MainActor
final class SoundAnalysisMinutesVoiceActivity: MinutesVoiceActivity {
    enum Failure: Error, Equatable {
        case unavailable
        case discontinuity
        case capacityExceeded
    }

    private static let maximumPendingSamples = 32_000
    private var worker: Worker?
    private var updatesTask: Task<Void, Never>?
    private var observations: AsyncStream<Observation>.Continuation?
    private var submittedThrough = 0
    private var classifiedThrough = 0
    private let onUpdate: (MinutesVoiceActivityUpdate) -> Void
    private let onFailure: () -> Void

    init(onUpdate: @escaping (MinutesVoiceActivityUpdate) -> Void, onFailure: @escaping () -> Void) throws {
        self.onUpdate = onUpdate
        self.onFailure = onFailure
        let (updates, continuation) = AsyncStream<Observation>.makeStream(bufferingPolicy: .bufferingOldest(16))
        observations = continuation
        let observer = Observer { observation in
            if case .dropped = continuation.yield(observation) { continuation.finish() }
        }
        worker = try Worker(observer: observer)
        updatesTask = Task { [weak self] in
            for await observation in updates {
                guard !Task.isCancelled else { return }
                self?.receive(observation)
            }
            if !Task.isCancelled { self?.receive(.failure) }
        }
    }

    deinit {
        updatesTask?.cancel()
        observations?.finish()
        worker?.cancel()
    }

    func submit(_ window: ContinuousAudioWindow) throws {
        guard let worker else { throw Failure.unavailable }
        guard window.audioRange.lowerBound == submittedThrough,
              !window.audioRange.isEmpty,
              window.audioRange.count == window.clip.samples.count else { throw Failure.discontinuity }
        guard window.audioRange.upperBound - classifiedThrough <= Self.maximumPendingSamples else {
            throw Failure.capacityExceeded
        }
        submittedThrough = window.audioRange.upperBound
        worker.submit(window)
    }

    func cancel() {
        worker?.cancel()
        worker = nil
        updatesTask?.cancel()
        updatesTask = nil
        observations?.finish()
        observations = nil
    }

    private func receive(_ result: Observation) {
        guard worker != nil else { return }
        switch result {
        case .failure:
            cancel()
            onFailure()
        case let .classification(range, confidence, typingConfidence):
            guard range.upperBound > classifiedThrough, range.upperBound <= submittedThrough else { return }
            classifiedThrough = range.upperBound
            let (state, confidentlyNonSpeech) = Self.classify(
                confidence: confidence, typingConfidence: typingConfidence
            )
            // Suspected typing can coexist with quiet speech. Never let that
            // evidence authorize discarding source PCM as stationary ambience.
            onUpdate(MinutesVoiceActivityUpdate(
                audioRange: range, state: state, confidentlyNonSpeech: confidentlyNonSpeech,
                allowsAmbientCorroboration: confidentlyNonSpeech && (0...0.3).contains(typingConfidence)
            ))
        }
    }

    nonisolated static func classify(confidence: Double) -> MinutesVoiceActivityUpdate.State {
        classify(confidence: confidence, typingConfidence: 0).0
    }

    nonisolated static func classify(confidence: Double, typingConfidence: Double)
        -> (MinutesVoiceActivityUpdate.State, confidentlyNonSpeech: Bool) {
        guard (0...1).contains(confidence) else { return (.unknown, false) }
        if confidence >= 0.65 { return (.speech, false) }
        // Typing can nudge the speech score into the bottom of the uncertainty band.
        // Use an independent, strong positive typing result only near that boundary.
        if confidence <= 0.36, (0.67...1).contains(typingConfidence) { return (.nonSpeech, true) }
        if confidence <= 0.35 { return (.nonSpeech, confidence <= 0.27) }
        return (.unknown, false)
    }

    private enum Observation: Sendable {
        case classification(Range<Int>, Double, typingConfidence: Double)
        case failure
    }

    private final class Observer: NSObject, SNResultsObserving {
        let publish: @Sendable (Observation) -> Void

        init(publish: @escaping @Sendable (Observation) -> Void) {
            self.publish = publish
        }

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult,
                  let start = offset(result.timeRange.start),
                  let end = offset(result.timeRange.end), end > start,
                  let speech = result.classifications.first(where: { $0.identifier == "speech" }) else {
                publish(.failure)
                return
            }
            let typingConfidence = result.classifications.reduce(0.0) { maximum, classification in
                switch classification.identifier {
                case "typing", "typing_computer_keyboard": return max(maximum, classification.confidence)
                default: return maximum
                }
            }
            publish(.classification(start..<end, speech.confidence, typingConfidence: typingConfidence))
        }

        func request(_ request: SNRequest, didFailWithError error: Error) { publish(.failure) }
        func requestDidComplete(_ request: SNRequest) { publish(.failure) }

        private func offset(_ time: CMTime) -> Int? {
            guard time.isNumeric, time.epoch == 0, time >= .zero else { return nil }
            let scaled = CMTimeConvertScale(time, timescale: 16_000, method: .roundHalfAwayFromZero)
            guard scaled.isNumeric else { return nil }
            return Int(exactly: scaled.value)
        }
    }

    /// Framework submissions run serially off the caller's actor. The caller
    /// admits at most two seconds of audio that has not produced a result.
    private final class Worker: @unchecked Sendable {
        private let queue = DispatchQueue(label: "hold-to-dictate.minutes-voice-activity")
        private let analyzer: SNAudioStreamAnalyzer
        private let format: AVAudioFormat
        private let observer: Observer
        private let cancellation = NSLock()
        private var cancelled = false

        init(observer: Observer) throws {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) else {
                throw Failure.unavailable
            }
            let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
            guard request.knownClassifications.contains("speech") else { throw Failure.unavailable }
            request.windowDuration = CMTime(value: 1, timescale: 2)
            request.overlapFactor = 0.5
            analyzer = SNAudioStreamAnalyzer(format: format)
            self.format = format
            self.observer = observer
            try analyzer.add(request, withObserver: observer)
        }

        func submit(_ window: ContinuousAudioWindow) {
            queue.async { [self] in
                guard cancellation.withLock({ !cancelled }) else { return }
                let frames = AVAudioFrameCount(window.clip.samples.count)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
                      let samples = buffer.floatChannelData?[0] else {
                    observer.publish(.failure)
                    return
                }
                buffer.frameLength = frames
                samples.update(from: window.clip.samples, count: Int(frames))
                analyzer.analyze(buffer, atAudioFramePosition: AVAudioFramePosition(window.audioRange.lowerBound))
            }
        }

        func cancel() {
            cancellation.withLock { cancelled = true }
            queue.async { [self] in analyzer.removeAllRequests() }
        }
    }
}
