import DictationCore
import Foundation
import XCTest
@testable import VoiceInputCore

final class DictionaryPromiseTests: XCTestCase {
    private var directory: URL!
    private var fileURL: URL { directory.appendingPathComponent("dictionary.json") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    // docs/usage.md「個人辞書」
    func test_訂正を誤と正の組で登録し以後の認識結果と整形結果に適用する() async throws {
        let dictionary = UserDictionary(fileURL: fileURL)

        let outcome = correct(dictionary, "明日は帰社します", to: "明日は記者します")

        XCTAssertEqual(outcome, .registered(added: 1, summary: "は帰社し→は記者し"))
        let apply: @Sendable (String) -> String = { dictionary.apply($0) }
        let recognized = try await DictionaryTranscriber(base: EchoTranscriber(text: "彼は帰社した"), apply: apply)
            .transcribe(AudioClip(samples: []), language: "ja")
        let cleaned = try await DictionaryCleaner(base: EchoCleaner(), apply: apply).clean("次は帰社して")
        XCTAssertEqual(recognized, "彼は記者した")
        XCTAssertEqual(cleaned, "次は記者して")
        XCTAssertEqual(UserDictionary(fileURL: fileURL).apply("彼は帰社した"), "彼は記者した")
    }

    // docs/usage.md「個人辞書」
    func test_1文字の訂正は4文字で登録し他の同じ文字を書き換えない() {
        let dictionary = UserDictionary(fileURL: fileURL)

        _ = correct(dictionary, "私は猫です", to: "私が猫です")

        XCTAssertEqual(dictionary.entries, [DictionaryEntry(wrong: "私は猫で", right: "私が猫で")])
        XCTAssertEqual(dictionary.apply("今日は晴れ"), "今日は晴れ")
    }

    // docs/usage.md「個人辞書」
    func test_6割を超える書き直しは学習しない() {
        let dictionary = UserDictionary(fileURL: fileURL)

        let outcome = correct(dictionary, "きょうはあめ", to: "本日は雨天")

        XCTAssertEqual(outcome, .nothingReplaceable)
        XCTAssertEqual(dictionary.apply("きょうはあめ"), "きょうはあめ")
        XCTAssertEqual(UserDictionary(fileURL: fileURL).entries, [])
    }

    // docs/usage.md「個人辞書」
    func test_壊れたJSONの辞書ファイルは上書きしない() throws {
        let broken = Data("[{\"wrong\": \"帰社\",".utf8)
        try broken.write(to: fileURL)
        let dictionary = UserDictionary(fileURL: fileURL)

        XCTAssertEqual(dictionary.add([DictionaryEntry(wrong: "帰社", right: "記者")]), 0)
        dictionary.ensureFileExists()
        XCTAssertEqual(correct(dictionary, "明日は帰社します", to: "明日は記者します"), .dictionaryUnreadable)
        XCTAssertEqual(try Data(contentsOf: fileURL), broken)
    }

    private func correct(_ dictionary: UserDictionary, _ original: String, to corrected: String) -> CorrectionUseCase.Outcome {
        let useCase = CorrectionUseCase(isDictionaryUnreadable: { dictionary.isFileUnreadable },
                                        add: { dictionary.add($0) })
        switch useCase.begin(lastInsertedText: original) {
        case .stop(let outcome): return outcome
        case .proceed(let text): return useCase.submit(original: text, corrected: corrected)
        }
    }
}

private struct EchoTranscriber: Transcriber {
    let text: String
    func prepare() async throws {}
    func transcribe(_ clip: AudioClip, language: String?) async throws -> String { text }
}

private struct EchoCleaner: Cleaner {
    func clean(_ text: String) async throws -> String { text }
    func prepare() {}
}
