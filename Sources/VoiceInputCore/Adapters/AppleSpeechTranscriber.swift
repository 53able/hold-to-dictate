#if compiler(>=6.2)
import AVFoundation
import DictationCore
import Speech

/// A single Japanese recognition stream per key press, including pauses.
@available(macOS 26, *)
@MainActor
final class AppleSpeechTranscriber: Transcriber, LiveAudioInput {
    private enum Failure: LocalizedError {
        case unavailable, format, input
        var errorDescription: String? {
            switch self {
            case .unavailable: return "日本語の音声認識を利用できません。別のモデルを選んで再起動してください。"
            case .format: return "日本語の音声認識が録音形式に対応していません。"
            case .input: return "音声データを変換できませんでした。"
            }
        }
    }

    private var recording: Recording?

    private static func locale() async throws -> Locale {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ja-JP"))
        else { throw Failure.unavailable }
        return locale
    }

    private static func module() async throws -> SpeechTranscriber {
        SpeechTranscriber(locale: try await locale(), preset: .transcription)
    }

    func prepare() async throws {
        let locale = try await Self.locale()
        let module = SpeechTranscriber(locale: locale, preset: .transcription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        // `AssetInventory.status` reports `.supported`, not `.installed`, until the app reserves
        // the locale, even when its assets are on disk. Reserve first, then check.
        _ = try await AssetInventory.reserve(locale: locale)
        guard await AssetInventory.status(forModules: [module]) == .installed else { throw Failure.unavailable }
        _ = try await Self.format(for: module)
    }

    func beginRecording() {
        cancelRecording()
        recording = Recording()
    }

    func updateRecording(_ samples: [Float]) {
        recording?.appendNewSamples(samples)
    }

    func cancelRecording() {
        recording?.cancel()
        recording = nil
    }

    func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        try Task.checkCancellation()
        // With advance processing disabled the same stream starts only at key release.
        let active = recording ?? Recording()
        recording = nil
        active.appendNewSamples(clip.samples)
        active.input.finish()
        let task = active.task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    @MainActor private final class Recording {
        let input: AsyncStream<[Float]>.Continuation
        let task: Task<String, Error>
        private var sent = 0

        init() {
            let (stream, continuation) = AsyncStream<[Float]>.makeStream()
            input = continuation
            task = Task { try await recognize(stream) }
        }

        func appendNewSamples(_ samples: [Float]) {
            while sent < samples.count {
                let end = min(sent + 1600, samples.count)
                input.yield(Array(samples[sent..<end]))
                sent = end
            }
        }

        func cancel() {
            task.cancel()
            input.finish()
        }
    }

    // Recorder already resamples to mono 16 kHz. Only convert the PCM representation.
    private static func format(for module: SpeechTranscriber) async throws -> AVAudioFormat {
        guard let format = await module.availableCompatibleAudioFormats.first(where: {
            $0.sampleRate == 16_000 && $0.channelCount == 1
        }) else { throw Failure.format }
        return format
    }

    private static func recognize(_ samples: AsyncStream<[Float]>) async throws -> String {
        let module = try await module()
        let format = try await format(for: module)
        guard let source = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let converter = AVAudioConverter(from: source, to: format) else { throw Failure.format }
        let analyzer = SpeechAnalyzer(modules: [module])
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
        let results = Task {
            var text = ""
            for try await result in module.results where result.isFinal {
                text.append(contentsOf: result.text.characters)
            }
            return text
        }
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await analyzer.prepareToAnalyze(in: format)
                try await analyzer.start(inputSequence: stream)
                for await chunk in samples {
                    try Task.checkCancellation()
                    let frames = AVAudioFrameCount(chunk.count)
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frames),
                          let destination = buffer.floatChannelData?[0],
                          let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)
                    else { throw Failure.input }
                    buffer.frameLength = frames
                    destination.update(from: chunk, count: chunk.count)
                    try converter.convert(to: output, from: buffer)
                    input.yield(AnalyzerInput(buffer: output))
                }
                input.finish()
                try Task.checkCancellation()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                return try await results.value
            } catch {
                input.finish()
                results.cancel()
                if !Task.isCancelled { await analyzer.cancelAndFinishNow() }
                throw error
            }
        } onCancel: {
            results.cancel()
            input.finish()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}
#endif
