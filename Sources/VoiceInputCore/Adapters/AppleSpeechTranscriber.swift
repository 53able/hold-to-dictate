#if compiler(>=6.2)
import AVFoundation
import CoreMedia
import DictationCore
import Speech

/// A single Japanese recognition stream per key press, including pauses.
@available(macOS 26, *)
@MainActor
final class AppleSpeechTranscriber: MinutesStreamingTranscriber, MinutesTimedTranscriber, LiveAudioInput {
    private enum Failure: LocalizedError {
        case unavailable, format, input
        var errorDescription: String? {
            switch self {
            case .unavailable: return "日本語の音声認識を利用できません。別のモデルを選んでください。"
            case .format: return "日本語の音声認識が録音形式に対応していません。"
            case .input: return "音声データを変換できませんでした。"
            }
        }
    }

    private var recording: Recording?

    nonisolated var needsQuietRotation: Bool { true }
    nonisolated var filtersQuietShortPhrases: Bool { true }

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

    /// Use bounded clips with a speech boundary established by the caller.
    /// Finishing these clips makes the model finalize a phrase even on systems
    /// where the indefinite stream only emits volatile Japanese results.
    func transcribeTimed(_ clip: AudioClip, language: String?) async throws -> [MinutesConfirmation.Piece] {
        guard !clip.samples.isEmpty else { return [] }
        let input = AsyncStream<AudioClip> { continuation in
            continuation.yield(clip)
            continuation.finish()
        }
        var pieces: [MinutesConfirmation.Piece] = []
        try await transcribeMinutes(input, language: language) { update in
            if update.isPhraseFinal, let piece = update.piece {
                pieces.append(piece)
            }
        }
        guard pieces.allSatisfy({ $0.audioRange.upperBound <= clip.samples.count }),
              zip(pieces, pieces.dropFirst()).allSatisfy({
                  $0.audioRange.upperBound <= $1.audioRange.lowerBound
              }) else { throw Failure.input }
        return pieces
    }

    func transcribeMinutes(
        _ input: AsyncStream<AudioClip>, language: String?,
        onUpdate: @escaping @MainActor @Sendable (MinutesStreamingUpdate) -> Void
    ) async throws {
        let module = SpeechTranscriber(locale: try await Self.locale(),
                                       preset: .timeIndexedProgressiveTranscription)
        let format = try await Self.format(for: module)
        let pcm = try MinutesPCMConversion(format: format)
        let analyzer = SpeechAnalyzer(modules: [module])
        let preparedAudio = input.map { try await pcm.prepare($0) }

        try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await analyzer.prepareToAnalyze(in: format)
                let finalRevision = try await withThrowingTaskGroup(of: Int?.self) { group in
                    group.addTask {
                        do {
                            let lastSample = try await analyzer.analyzeSequence(preparedAudio)
                            try Task.checkCancellation()
                            if let lastSample {
                                try await analyzer.finalizeAndFinish(through: lastSample)
                            } else {
                                await analyzer.cancelAndFinishNow()
                            }
                            return nil
                        } catch {
                            await analyzer.cancelAndFinishNow()
                            throw error
                        }
                    }
                    group.addTask {
                        do {
                            var revision = 0
                            for try await result in module.results {
                                try Task.checkCancellation()
                                revision += 1
                                let text = String(result.text.characters)
                                let piece = try Self.timedPiece(text, range: result.range)
                                let update = MinutesStreamingUpdate(
                                    piece: piece, isPhraseFinal: result.isFinal, revision: revision,
                                    processedThrough: Self.sampleOffset(result.resultsFinalizationTime)
                                )
                                await onUpdate(update)
                            }
                            return revision
                        } catch {
                            await analyzer.cancelAndFinishNow()
                            throw error
                        }
                    }
                    var lastRevision = 0
                    for try await revision in group {
                        if let revision { lastRevision = revision }
                    }
                    return lastRevision
                }
                try Task.checkCancellation()
                onUpdate(MinutesStreamingUpdate(piece: nil, isPhraseFinal: false,
                                                revision: finalRevision + 1,
                                                processedThrough: await pcm.convertedSamples))
            } catch {
                await analyzer.cancelAndFinishNow()
                throw error
            }
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    nonisolated static func sampleOffset(_ time: CMTime) -> Int? {
        guard time.isNumeric, time.epoch == 0, time >= .zero else { return nil }
        let sampleTime = CMTimeConvertScale(time, timescale: 16_000, method: .roundHalfAwayFromZero)
        guard sampleTime.isNumeric else { return nil }
        return Int(exactly: sampleTime.value)
    }

    nonisolated static func timedPiece(_ text: String, range: CMTimeRange) throws -> MinutesConfirmation.Piece? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard let start = sampleOffset(range.start), let end = sampleOffset(range.end), start < end else {
            throw Failure.input
        }
        return MinutesConfirmation.Piece(audioRange: start..<end, text: text)
    }

    /// The analyzer pulls converted chunks directly. There is no second audio
    /// queue between the caller's bounded input and the analyzer.
    private actor MinutesPCMConversion {
        let source: AVAudioFormat
        let format: AVAudioFormat
        let converter: AVAudioConverter
        private(set) var convertedSamples = 0

        init(format: AVAudioFormat) throws {
            guard let source = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
                  let converter = AVAudioConverter(from: source, to: format) else { throw Failure.format }
            self.source = source
            self.format = format
            self.converter = converter
        }

        func prepare(_ clip: AudioClip) throws -> AnalyzerInput {
            try Task.checkCancellation()
            guard let frames = AVAudioFrameCount(exactly: clip.samples.count), frames > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frames),
                  let destination = buffer.floatChannelData?[0],
                  let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)
            else { throw Failure.input }
            buffer.frameLength = frames
            destination.update(from: clip.samples, count: clip.samples.count)
            try converter.convert(to: output, from: buffer)
            guard output.frameLength == frames else { throw Failure.input }
            convertedSamples += clip.samples.count
            return AnalyzerInput(buffer: output)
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
