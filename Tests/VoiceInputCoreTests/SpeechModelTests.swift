import DictationCore
import XCTest
@testable import VoiceInputCore

final class SpeechModelTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "SpeechModelTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testDefaultsToStandardSmall() {
        XCTAssertEqual(SpeechModel.load(from: makeDefaults()), .standard)
        XCTAssertEqual(SpeechModel.standard.whisperKitName, "openai_whisper-small")
    }

    func testRoundTrip() {
        let defaults = makeDefaults()
        SpeechModel.accurate.save(to: defaults)
        XCTAssertEqual(SpeechModel.load(from: defaults), .accurate)
        XCTAssertEqual(SpeechModel.accurate.whisperKitName, "openai_whisper-large-v3-v20240930_turbo_632MB")
    }

    func testUnknownStoredValueFallsBackToStandard() {
        let defaults = makeDefaults()
        defaults.set("bogus", forKey: SpeechModel.defaultsKey)
        XCTAssertEqual(SpeechModel.load(from: defaults), .standard)
    }
}

extension SpeechModelTests {
    @MainActor func testAppleModelSelectionAndCompatibility() async {
        let defaults = makeDefaults()
        SpeechModel.apple.save(to: defaults)
        XCTAssertNil(SpeechModel.apple.whisperKitName)
        let selected = SpeechModel.load(from: defaults)
        XCTAssertEqual(selected, SpeechModel.availableModels.contains(.apple) ? .apple : .standard)
        XCTAssertEqual(selected.makeTranscriber() is LiveAudioInput, selected == .apple)
    }
}
