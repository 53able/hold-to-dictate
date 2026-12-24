import AVFoundation
import DictationCore
import Foundation

public struct ContinuousAudioWindow: Sendable {
    public let audioRange: Range<Int>
    public let clip: AudioClip
}

public struct ContinuousRecordingStatus: Sendable {
    /// True until the microphone has stopped, including during backpressure shutdown.
    public let isRecording: Bool
    public let capacityReached: Bool
    public let captureFailed: Bool
    public let pendingSampleCount: Int
    public let capturedThrough: Int
}

/// Owns only audio that awaits the caller. Stopping seals admission; already
/// admitted audio stays in order and can be drained even after stop.
struct ContinuousAudioBuffer {
    private let sampleLimit: Int
    private var samples: ArraySlice<Float> = []
    private var nextOffset = 0
    private(set) var capacityReached = false

    init(sampleLimit: Int) {
        self.sampleLimit = max(1, sampleLimit)
    }

    /// Returns true exactly on the transition to capacity reached.
    mutating func append(_ input: [Float]) -> Bool {
        guard !capacityReached else { return false }
        let room = sampleLimit - samples.count
        samples.append(contentsOf: input.prefix(room))
        capacityReached = samples.count == sampleLimit
        return capacityReached
    }

    mutating func drain(maxSamples: Int) -> ContinuousAudioWindow? {
        guard let window = peek(from: nextOffset, maxSamples: maxSamples) else { return nil }
        samples.removeFirst(window.audioRange.count)
        nextOffset = window.audioRange.upperBound
        if samples.isEmpty {
            samples = []
        } else if samples.startIndex >= 8192, samples.startIndex >= samples.count {
            samples = ArraySlice(Array(samples))
        }
        return window
    }

    /// Copies a retained range without advancing the recognition consumer.
    func peek(from offset: Int, maxSamples: Int) -> ContinuousAudioWindow? {
        guard offset >= nextOffset, maxSamples > 0 else { return nil }
        let relative = offset - nextOffset
        guard relative < samples.count else { return nil }
        let count = min(samples.count - relative, maxSamples)
        let start = samples.startIndex + relative
        let clip = AudioClip(samples: Array(samples[start..<(start + count)]))
        return ContinuousAudioWindow(audioRange: offset..<(offset + count), clip: clip)
    }

    var count: Int { samples.count }
    var endOffset: Int { nextOffset + samples.count }
    var isEmpty: Bool { samples.isEmpty }
}

/// Streaming microphone capture for meeting minutes. The caller owns exclusion
/// with standard dictation and drains from one consumer to preserve ordering.
public final class ContinuousRecorder: @unchecked Sendable {
    private struct Capture {
        let id: UUID
        var buffer: ContinuousAudioBuffer
        var accepting = true
        var isRecording = true
        var protected = false
        var captureFailed = false
        var inputProgress = ContinuousInputProgress()
    }

    private enum StartFailure: LocalizedError {
        case protected

        var errorDescription: String? {
            "Recording start was interrupted by lock or sleep."
        }
    }

    private let stateLock = NSLock()
    private let lifecycleLock = NSLock()
    private let conversionLock = NSLock()
    private let stopQueue = DispatchQueue(label: "HoldToDictate.continuous-recording")
    private var capture: Capture?
    /// A protection event can arrive before start acquires the lifecycle lock.
    private var sealedStartID: UUID?
    // Engine resources are accessed only under lifecycleLock.
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var configurationObserver: NSObjectProtocol?
    private var inputWatchdog: DispatchSourceTimer?

    public init() {}

    /// Use a unique ID for every start request. Serialize reservation of a new
    /// session with the controller’s protection state before calling start.
    public func start(id: UUID, pendingSampleLimit: Int = 480_000) throws {
        try lifecycleLock.withLock {
            try stateLock.withLock {
                if sealedStartID == id {
                    sealedStartID = nil
                    throw StartFailure.protected
                }
                if let capture, capture.isRecording || !capture.buffer.isEmpty {
                    throw RecorderError.alreadyRecording
                }
                capture = Capture(id: id, buffer: ContinuousAudioBuffer(sampleLimit: pendingSampleLimit))
            }

            let engine = AVAudioEngine()
            let input = engine.inputNode
            let inputFormat = input.outputFormat(forBus: 0)
            do {
                let (converter, targetFormat) = try MicrophoneResampler.make(inputFormat: inputFormat)
                let ratio = targetFormat.sampleRate / inputFormat.sampleRate
                input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] pcm, _ in
                    self?.handle(pcm, id: id, converter: converter, targetFormat: targetFormat, ratio: ratio)
                }

                let observer = NotificationCenter.default.addObserver(
                    forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
                ) { [weak self] _ in
                    self?.interrupt(id: id)
                }
                engine.prepare()
                do {
                    if stateLock.withLock({ capture?.accepting == true }) {
                        try engine.start()
                    }
                } catch {
                    NotificationCenter.default.removeObserver(observer)
                    input.removeTap(onBus: 0)
                    engine.stop()
                    throw RecorderError.engineFailed(error.localizedDescription)
                }

                configurationObserver = observer
                self.engine = engine
                self.converter = converter
                self.targetFormat = targetFormat
                if stateLock.withLock({ capture?.accepting == false }) {
                    finishLocked(id: id, flush: true)
                } else {
                    startInputWatchdog(id: id)
                }
            } catch {
                stateLock.withLock {
                    capture?.accepting = false
                    capture?.captureFailed = true
                    capture?.isRecording = false
                }
                throw error
            }
        }
    }

    public func drain(id: UUID, maxSamples: Int) -> ContinuousAudioWindow? {
        stateLock.withLock {
            guard capture?.id == id else { return nil }
            return capture?.buffer.drain(maxSamples: maxSamples)
        }
    }

    public func peek(id: UUID, from offset: Int, maxSamples: Int) -> ContinuousAudioWindow? {
        stateLock.withLock {
            guard capture?.id == id, capture?.protected == false else { return nil }
            return capture?.buffer.peek(from: offset, maxSamples: maxSamples)
        }
    }

    public func status(id: UUID) -> ContinuousRecordingStatus? {
        stateLock.withLock {
            guard let capture, capture.id == id else { return nil }
            return ContinuousRecordingStatus(isRecording: capture.isRecording,
                                             capacityReached: capture.buffer.capacityReached,
                                             captureFailed: capture.captureFailed,
                                             pendingSampleCount: capture.buffer.count,
                                             capturedThrough: capture.buffer.endOffset)
        }
    }

    /// Close audio admission synchronously using only the state lock. The
    /// lifecycle operation can then stop a late engine grant without admitting
    /// samples while it waits. Each ID belongs to one start request.
    public func sealForProtection(id: UUID) {
        stateLock.withLock {
            if capture?.id == id {
                capture?.accepting = false
                capture?.protected = true
            } else {
                sealedStartID = id
            }
        }
    }

    /// A protected stop never flushes the converter into the admitted recording.
    public func stop(id: UUID, protected: Bool = false) {
        if protected {
            sealForProtection(id: id)
        } else {
            stateLock.withLock {
                guard capture?.id == id else { return }
                capture?.accepting = false
            }
        }
        lifecycleLock.withLock {
            finishLocked(id: id, flush: !protected)
        }
    }

    private func handle(_ pcm: AVAudioPCMBuffer, id: UUID, converter: AVAudioConverter,
                        targetFormat: AVAudioFormat, ratio: Double) {
        if pcm.frameLength > 0 {
            stateLock.withLock {
                guard capture?.id == id, capture?.accepting == true else { return }
                capture?.inputProgress.received(at: .now)
            }
        }
        let shouldStop = conversionLock.withLock {
            guard stateLock.withLock({ capture?.id == id && capture?.accepting == true }) else {
                return false
            }
            let samples = MicrophoneResampler.convert(pcm, converter: converter,
                                                     targetFormat: targetFormat, ratio: ratio)
            return accept(samples, id: id)
        }
        if shouldStop {
            // AVAudioEngine teardown cannot run on its own audio callback.
            stopQueue.async { [weak self] in self?.stop(id: id) }
        }
    }

    private func accept(_ samples: [Float]?, id: UUID) -> Bool {
        stateLock.withLock {
            guard capture?.id == id, capture?.accepting == true else { return false }
            guard let samples else {
                capture?.captureFailed = true
                capture?.accepting = false
                return true
            }
            if capture?.buffer.append(samples) == true {
                capture?.accepting = false
                return true
            }
            return false
        }
    }

    private func startInputWatchdog(id: UUID) {
        stateLock.withLock { capture?.inputProgress.received(at: .now) }
        let timer = DispatchSource.makeTimerSource(queue: stopQueue)
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        timer.setEventHandler { [weak self] in self?.interrupt(id: id, onlyIfStalled: true) }
        inputWatchdog = timer
        timer.resume()
    }

    private func interrupt(id: UUID, onlyIfStalled: Bool = false) {
        let sealed = stateLock.withLock {
            guard let capture, capture.id == id, capture.accepting,
                  !onlyIfStalled || capture.inputProgress.isStalled(at: .now) else { return false }
            self.capture?.captureFailed = true
            self.capture?.accepting = false
            return true
        }
        // Engine teardown from the configuration notification can deadlock.
        if sealed { stopQueue.async { [weak self] in self?.stop(id: id) } }
    }

    private func finishLocked(id: UUID, flush: Bool) {
        guard stateLock.withLock({ capture?.id == id && capture?.isRecording == true }) else { return }
        inputWatchdog?.cancel()
        inputWatchdog = nil
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        let allowTail = stateLock.withLock {
            flush && capture?.protected == false && capture?.buffer.capacityReached == false &&
                capture?.captureFailed == false
        }
        if allowTail, let converter, let targetFormat {
            let tail: [Float]? = conversionLock.withLock {
                guard stateLock.withLock({ capture?.protected == false }) else { return nil }
                return MicrophoneResampler.flush(converter, targetFormat: targetFormat)
            }
            stateLock.withLock {
                guard capture?.protected == false else { return }
                if let tail {
                    _ = capture?.buffer.append(tail)
                } else {
                    capture?.captureFailed = true
                }
            }
        }
        engine = nil
        converter = nil
        targetFormat = nil
        stateLock.withLock { capture?.isRecording = false }
    }
}


// Silence still produces input callbacks. Only the absence of PCM is a stall.
struct ContinuousInputProgress {
    private var lastInput: ContinuousClock.Instant?

    mutating func received(at time: ContinuousClock.Instant) { lastInput = time }

    func isStalled(at time: ContinuousClock.Instant) -> Bool {
        lastInput.map { time - $0 >= .seconds(3) } ?? false
    }
}
