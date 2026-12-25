import DictationCore
import XCTest

final class SentenceEndingTests: XCTestCase {
    func testSplitsOnlyAtClearSentenceEndings() {
        let cases: [(text: String, sentences: [String])] = [
            ("今日は晴れです。明日は雨です。", ["今日は晴れです。", "明日は雨です。"]),
            ("終わりましたか？ はい、終わりました。次です", ["終わりましたか？", "はい、終わりました。", "次です"]),
            ("始めます！？次の議題です。", ["始めます！？", "次の議題です。"]),
            ("確認します。ところで別件です。", ["確認します。", "ところで別件です。"]),
            ("まずですね。次に進みます。", ["まずですね。次に進みます。"]),
            ("「行きます。」と言いました。", ["「行きます。」と言いました。"]),
            ("行くか。どうか分かりません。", ["行くか。どうか分かりません。"]),
            ("行きますか。どうか分かりません。", ["行きますか。どうか分かりません。"]),
            ("行きます。と伝えてください。", ["行きます。と伝えてください。"]),
            ("Yahoo!ニュースを見ました。", ["Yahoo!ニュースを見ました。"]),
            ("3.5です。", ["3.5です。"]),
            // A line must not start with a closing bracket or a comma.
            ("【重要です。】次です。", ["【重要です。】次です。"]),
            ("始めます。、続けます。", ["始めます。、続けます。"]),
            ("日程については", ["日程については"]),
            ("  ", [])
        ]
        for example in cases {
            XCTAssertEqual(SentenceEnding.split(example.text), example.sentences, example.text)
            // Only the whitespace between sentences may disappear.
            XCTAssertEqual(SentenceEnding.split(example.text).joined(),
                           example.text.filter { $0 != " " }, example.text)
        }
    }
}
