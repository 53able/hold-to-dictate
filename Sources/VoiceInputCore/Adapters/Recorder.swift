import AVFoundation
import Foundation
import DictationCore

/// Accumulates 16 kHz mono samples up to a fixed cap to bound memory.
public struct SampleBuffer: Sendable {
    public static let sampleRate = 16_000
    public static let defaultMaxSeconds = 120

    public let maxSamples: Int
    public private(set) var samples: [Float] = []
    /// True once any audio had to be dropped because the cap was reached.
    public private(set) var didTruncate = false

    public init(maxSamples: Int = SampleBuffer.defaultMaxSeconds * SampleBuffer.sampleRate) {
        self.maxSamples = max(0, maxSamples)
    }

    public var isFull: Bool { samples.count >= maxSamples }

    /// Records that incoming audio was discarded without being appended (buffer already full).
    public mutating func markTruncated() { didTruncate = true }

    /// Appends as many samples as fit under the cap. Returns the number actually appended.
    @discardableResult
    public mutating func append(_ newSamples: [Float]) -> Int {
        let room = maxSamples - samples.count
        guard room > 0 else {
            if !newSamples.isEmpty { didTruncate = true }
            return 0
        }
        let taken = min(room, newSamples.count)
        if taken < newSamples.count { didTruncate = true }
        if taken == newSamples.count {
            samples.append(contentsOf: newSamples)
        } else {
            samples.append(contentsOf: newSamples[0..<taken])
        }
        return taken
    }
}

public enum RecorderError: Error, LocalizedError {
    case alreadyRecording
    case noInputDevice
    case unsupportedInputFormat(String)
    case engineFailed(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            return "Recording is already in progress."
        case .noInputDevice:
            return "No audio input device is available (input format has zero sample rate or channels)."
        case .unsupportedInputFormat(let detail):
            return "Cannot convert the input audio format to 16 kHz mono: \(detail)"
        case .engineFailed(let detail):
            return "Audio engine failed to start: \(detail)"
        }
    }
}

/// Captures microphone audio via AVAudioEngine and converts it to 16 kHz mono Float32.
public final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var buffer = SampleBuffer()
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var recording = false
    private var truncated = false

    public init() {}

    /// True if the last (or current) recording hit the 120 s cap and audio was dropped.
    public var didTruncate: Bool {
        lock.lock(); defer { lock.unlock() }
        return truncated || buffer.didTruncate
    }

    public var isRecording: Bool {
        lock.lock(); defer { lock.unlock() }
        return recording
    }

    public func start() throws {
        lock.lock()
        if recording {
            lock.unlock()
            throw RecorderError.alreadyRecording
        }
        // Reserve the slot so concurrent start() calls cannot both proceed.
        recording = true
        buffer = SampleBuffer()
        truncated = false
        lock.unlock()

        let engine = AVAudioEngine()
        var activeConverter: AVAudioConverter?
        var activeTargetFormat: AVAudioFormat?
        do {
            let input = engine.inputNode
            let hwFormat = input.outputFormat(forBus: 0)
            let (converter, targetFormat) = try MicrophoneResampler.make(inputFormat: hwFormat)

            activeConverter = converter
            activeTargetFormat = targetFormat
            let ratio = targetFormat.sampleRate / hwFormat.sampleRate
            input.installTap(onBus: 0, bufferSize: 4096, format: hwFormat) { [weak self] pcm, _ in
                self?.handle(pcm, converter: converter, targetFormat: targetFormat, ratio: ratio)
            }
            engine.prepare()
            do {
                try engine.start()
            } catch {
                input.removeTap(onBus: 0)
                throw RecorderError.engineFailed(error.localizedDescription)
            }
        } catch {
            lock.lock(); recording = false; lock.unlock()
            throw error
        }

        lock.lock()
        self.engine = engine
        self.converter = activeConverter
        self.targetFormat = activeTargetFormat
        lock.unlock()
    }

    /// Copy of the samples captured so far in the current recording (empty when idle). The copy is
    /// made under the lock so the audio thread never has to copy the shared buffer on its next append.
    public func snapshot() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return buffer.samples.withUnsafeBufferPointer { Array($0) }
    }

    public func stop() -> AudioClip {
        lock.lock()
        let engine = self.engine
        let converter = self.converter
        let targetFormat = self.targetFormat
        self.engine = nil
        self.converter = nil
        self.targetFormat = nil
        lock.unlock()

        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        if let converter, let targetFormat { flush(converter, targetFormat: targetFormat) }

        lock.lock()
        let samples = buffer.samples
        truncated = buffer.didTruncate
        buffer = SampleBuffer()
        recording = false
        lock.unlock()
        return AudioClip(samples: samples)
    }

    private func flush(_ converter: AVAudioConverter, targetFormat: AVAudioFormat) {
        guard let chunk = MicrophoneResampler.flush(converter, targetFormat: targetFormat) else { return }
        lock.lock()
        buffer.append(chunk)
        lock.unlock()
    }

    // Runs on the audio thread.
    private func handle(_ pcm: AVAudioPCMBuffer, converter: AVAudioConverter,
                        targetFormat: AVAudioFormat, ratio: Double) {
        lock.lock()
        let full = buffer.isFull
        if full { buffer.markTruncated() }
        lock.unlock()
        guard !full,
              let chunk = MicrophoneResampler.convert(pcm, converter: converter,
                                                     targetFormat: targetFormat, ratio: ratio) else { return }

        lock.lock()
        buffer.append(chunk)
        lock.unlock()
    }
}

extension Recorder: AudioRecording {}

/// The two recording modes use the same microphone format and conversion.
enum MicrophoneResampler {
    static func make(inputFormat: AVAudioFormat) throws -> (AVAudioConverter, AVAudioFormat) {
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw RecorderError.noInputDevice
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(SampleBuffer.sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw RecorderError.unsupportedInputFormat("cannot create 16 kHz mono target format")
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw RecorderError.unsupportedInputFormat("\(inputFormat)")
        }
        return (converter, targetFormat)
    }

    static func convert(_ pcm: AVAudioPCMBuffer, converter: AVAudioConverter,
                        targetFormat: AVAudioFormat, ratio: Double) -> [Float]? {
        let capacity = AVAudioFrameCount((Double(pcm.frameLength) * ratio).rounded(.up)) + 32
        var supplied = false
        return output(converter, format: targetFormat, capacity: capacity) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return pcm
        }
    }

    static func flush(_ converter: AVAudioConverter, targetFormat: AVAudioFormat) -> [Float]? {
        output(converter, format: targetFormat, capacity: 4096) { _, inputStatus in
            inputStatus.pointee = .endOfStream
            return nil
        }
    }

    private static func output(_ converter: AVAudioConverter, format: AVAudioFormat,
                               capacity: AVAudioFrameCount, input: @escaping AVAudioConverterInputBlock) -> [Float]? {
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var error: NSError?
        let status = converter.convert(to: out, error: &error, withInputFrom: input)
        guard status != .error, error == nil else { return nil }
        guard out.frameLength > 0 else { return [] }
        guard let channel = out.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
    }
}
