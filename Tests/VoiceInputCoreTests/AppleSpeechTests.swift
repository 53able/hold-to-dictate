#if compiler(>=6.2)
import XCTest
import DictationCore
@testable import VoiceInputCore

final class AppleSpeechTests: XCTestCase {
    /// Opt in with a local 16 kHz mono Float32 Japanese speech fixture.
    @MainActor func testLocalJapaneseAudio() async throws {
        guard #available(macOS 26, *),
              let path = ProcessInfo.processInfo.environment["JAPANESE_SPEECH_PCM"]
        else { throw XCTSkip("Requires Japanese speech assets and JAPANESE_SPEECH_PCM") }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let engine = AppleSpeechTranscriber()
        try await engine.prepare()
        engine.beginRecording()
        engine.updateRecording(Array(samples.prefix(800)))
        engine.cancelRecording()
        engine.beginRecording()
        for end in stride(from: 1600, to: samples.count, by: 1600) {
            try await Task.sleep(for: .milliseconds(100))
            engine.updateRecording(Array(samples.prefix(end)))
        }
        let clip = AudioClip(samples: samples)
        let text = try await engine.transcribe(clip, language: "ja")
        XCTAssertFalse(text.isEmpty)
        let whole = try await engine.transcribe(clip, language: "ja")
        XCTAssertFalse(whole.isEmpty)
        if let expected = ProcessInfo.processInfo.environment["JAPANESE_SPEECH_EXPECTED"] {
            XCTAssertEqual(text, expected)
            XCTAssertEqual(whole, expected)
        }
    }
}
#endif
