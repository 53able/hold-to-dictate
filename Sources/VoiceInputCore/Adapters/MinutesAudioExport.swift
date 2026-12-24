import AVFoundation
import Darwin
import DictationCore

enum MinutesAudioExport {
    enum Failure: Error {
        case unavailable
        case invalidAudio
        case invalidPath
    }

    /// Encode on the destination volume and publish only a complete WAV.
    /// The caller keeps the original audio for an explicit retry if this fails.
    static func write(_ clips: [AudioClip], to destination: URL, isAuthorized: () -> Bool) throws {
        guard destination.isFileURL, destination.pathExtension.lowercased() == "wav" else {
            throw Failure.invalidPath
        }
        guard isAuthorized() else { throw Failure.unavailable }
        guard clips.contains(where: { !$0.samples.isEmpty }),
              let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) else {
            throw Failure.invalidAudio
        }
        let directory = destination.deletingLastPathComponent()
            .appendingPathComponent(".hold-to-dictate-\(UUID().uuidString)", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let temporary = directory.appendingPathComponent("audio.wav")
        try encode(clips, format: format, to: temporary, isAuthorized: isAuthorized)
        guard isAuthorized() else { throw Failure.unavailable }

        // This uses a single same-volume rename even when replacing a file.
        // It never opens the selected destination for partial output.
        try temporary.withUnsafeFileSystemRepresentation { source in
            try destination.withUnsafeFileSystemRepresentation { target in
                guard let source, let target else { throw Failure.invalidPath }
                guard rename(source, target) == 0 else {
                    let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                    throw POSIXError(code)
                }
            }
        }
    }

    private static func encode(
        _ clips: [AudioClip], format: AVAudioFormat, to temporary: URL, isAuthorized: () -> Bool
    ) throws {
        let file = try AVAudioFile(forWriting: temporary, settings: format.settings)
        defer {
            if #available(macOS 15.0, *) { file.close() }
        }
        for clip in clips where !clip.samples.isEmpty {
            guard isAuthorized() else { throw Failure.unavailable }
            guard clip.sampleRate == format.sampleRate,
                  let length = AVAudioFrameCount(exactly: clip.samples.count),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length),
                  let channel = buffer.floatChannelData?[0] else { throw Failure.invalidAudio }
            buffer.frameLength = length
            clip.samples.withUnsafeBufferPointer { input in
                if let base = input.baseAddress { channel.update(from: base, count: input.count) }
            }
            try file.write(from: buffer)
        }
    }
}
