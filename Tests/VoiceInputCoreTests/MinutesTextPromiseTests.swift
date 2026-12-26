import DictationCore
import Foundation
import XCTest
@testable import VoiceInputCore

@MainActor
final class MinutesTextPromiseTests: XCTestCase {
    // docs/usage.md「議事録」2: 変換中と判定待ちの発話は下書きに表示し、入力しない。
    func testSpeechThatIsNotConfirmedNeverReachesTheEditor() async throws {
        let model = DelayedJudgment()
        let session = try await Session.start(self, judge: { await model.evaluate($0) })

        await session.recognize("日程は明日です。", range: 0..<8_000, revision: 1)
        session.coordinator.update()
        await model.waitUntilStarted()
        await session.recognize("今日は", range: 8_000..<12_000, revision: 2, final: false)
        await eventually { session.coordinator.update(); return session.coordinator.snapshot.draft?.contains("今日は") == true }
        XCTAssertEqual(session.editor.text, "", "判定待ちと変換中の発話は入力しない")

        await model.reply(.confirm(pieceCount: 1, leadingBreak: .line))
        await eventually { session.coordinator.update(); return !session.editor.text.isEmpty }
        for _ in 0..<5 { session.coordinator.update(); await Task.yield() }
        XCTAssertEqual(session.editor.text, "日程は明日です。")
    }

    // docs/usage.md「議事録」2・3: 確定した文は順番どおりに入力する。
    func testConfirmedSentencesReachTheEditorOnceEachInSpokenOrder() async throws {
        let session = try await Session.start(self, judge: Session.lineBreaks)

        try await session.speak(["一つ目です。", "二つ目です。", "三つ目です。"])
        await session.finish()

        XCTAssertEqual(session.editor.text, "一つ目です。\n二つ目です。\n三つ目です。")
    }

    // docs/usage.md「議事録」2: 判定できない場合は句読点で改行し、文末の後に2秒以上の無音があれば空行を入れる。
    func testWithoutAJudgmentPunctuationBreaksLinesAndTwoSecondsOfSilenceAddsABlankLine() async throws {
        let session = try await Session.start(self, judge: { _ in throw MinutesJudge.Failure.unavailable })

        try await session.speak(["会議を始めます。", "資料を共有します。", "次の議題です。"],
                                ranges: [0..<8_000, 8_000..<16_000, 48_000..<64_000])
        await session.finish()

        XCTAssertEqual(session.editor.text, "会議を始めます。\n資料を共有します。\n\n次の議題です。")
    }

    // docs/usage.md「議事録」2: 録音を停止した場合も、確定した認識結果を入力する。
    func testStoppingTypesRecognizedSpeechEvenWhileTheJudgmentSaysToWait() async throws {
        let session = try await Session.start(self, judge: { _ in .wait })

        await session.recognize("日程については", range: 0..<12_000, revision: 1)
        session.coordinator.update()
        XCTAssertEqual(session.editor.text, "")
        await session.finish()

        XCTAssertEqual(session.editor.text, "日程については")
    }

    // docs/usage.md「議事録」2: 独立した文や返答は改行し、話題が変わると空行を入れる。
    func testIndependentSentencesGetANewLineAndANewTopicGetsABlankLine() async throws {
        let session = try await Session.start(self, judge: { request in
            let topicChanged = request.pieces[0].text == "次は予算についてです。"
            return .confirm(pieceCount: request.stableCount, leadingBreak: topicChanged ? .paragraph : .line)
        })

        try await session.speak(["来週リリースします。", "次は予算についてです。", "申請は今日までです。"])
        await session.finish()

        XCTAssertEqual(session.editor.text, "来週リリースします。\n\n次は予算についてです。\n申請は今日までです。")
    }

    // docs/usage.md「議事録」2: 個人辞書は、入力する本文とアプリ内の本文に適用する。
    func testTheDictionaryCorrectsBothTheTypedTextAndTheKeptMinutes() async throws {
        let entries = [DictionaryEntry(wrong: "スカイタイム", right: "スカイダイブ")]
        let session = try await Session.start(self, judge: Session.lineBreaks,
                                              transform: { CorrectionRules.apply(parts: $0, entries: entries) })

        try await session.speak(["スカイタイムを始めます。", "次もスカイタイムです。"])
        await session.finish()

        let expected = "スカイダイブを始めます。\n次もスカイダイブです。"
        XCTAssertEqual(session.editor.text, expected)
        XCTAssertEqual(session.coordinator.confirmedMinutes, expected)
    }

    // docs/usage.md「議事録」2: 同じ行に続く認識結果をまたぐ語も置き換える。
    func testAPhraseSplitAcrossRecognitionResultsIsCorrected() async throws {
        let entries = [DictionaryEntry(wrong: "スカイタイム", right: "スカイダイブ")]
        let session = try await Session.start(self, judge: { request in
            request.stableCount < 2 ? .wait : .confirm(pieceCount: 2, leadingBreak: .line)
        }, transform: { CorrectionRules.apply(parts: $0, entries: entries) })

        await session.recognize("今日はスカイ", range: 0..<8_000, revision: 1)
        await session.recognize("タイムです。", range: 8_000..<16_000, revision: 2)
        await session.finish()

        XCTAssertEqual(session.editor.text, "今日はスカイダイブです。")
    }

    // docs/usage.md「議事録」2: 明らかなフィラーは除き、短い返答は残す。フィラーだけの文は入力しない。
    func testFillersAreRemovedAndAFillerOnlyUtteranceIsNotTyped() async throws {
        let session = try await Session.start(self, judge: Session.lineBreaks,
                                              prepare: MinutesController.fillerRemoval { true })

        await session.recognize("えっと。", range: 0..<8_000, revision: 1)
        session.coordinator.update()
        await session.recognize("えーと、はい。", range: 8_000..<16_000, revision: 2)
        await session.finish()

        XCTAssertEqual(session.editor.text, "はい。")
    }

    // docs/usage.md「議事録」2: フィラーは辞書より先に除き、辞書で全体が空になっても戻さない。
    func testRemovedFillersStayRemovedWhenTheDictionaryWouldEraseTheRest() async throws {
        let entries = [DictionaryEntry(wrong: "消す語。", right: " ")]
        let session = try await Session.start(self, judge: Session.lineBreaks,
                                              prepare: MinutesController.fillerRemoval { true },
                                              transform: { CorrectionRules.apply(parts: $0, entries: entries) })

        try await session.speak(["えっと、消す語。"])
        await session.finish()

        XCTAssertEqual(session.editor.text, "消す語。")
    }

    // docs/usage.md「議事録」2: 置き換えると本文全体が空になる場合は、元の本文のまま入力する。
    func testAPhraseTheDictionaryWouldEraseEntirelyIsTypedUnchanged() async throws {
        let entries = [DictionaryEntry(wrong: "えっとです。", right: " ")]
        let session = try await Session.start(self, judge: Session.lineBreaks,
                                              transform: { CorrectionRules.apply(parts: $0, entries: entries) })

        try await session.speak(["えっとです。"])
        await session.finish()

        XCTAssertEqual(session.editor.text, "えっとです。")
        XCTAssertEqual(session.coordinator.confirmedMinutes, "えっとです。")
    }
}

/// 貼り付けを受け取るだけの入力先。
@MainActor
private final class Editor {
    var text = ""
}

@MainActor
private final class FakeTime {
    var now = ContinuousClock.now
}

/// 録音を開始した議事録一式。認識結果と判定はテストが与える。
@MainActor
private struct Session {
    let coordinator: MinutesCoordinator
    let recognition: ControlledStreamingRecognition
    let editor: Editor
    let clock: FakeTime
    let test: XCTestCase

    static let lineBreaks: MinutesCoordinator.Judge = {
        .confirm(pieceCount: $0.stableCount, leadingBreak: .line)
    }

    static func start(_ test: XCTestCase, judge: @escaping MinutesCoordinator.Judge,
                      prepare: @escaping MinutesConfirmation.Transform = { $0 },
                      transform: @escaping MinutesConfirmation.Transform = { $0 }) async throws -> Session {
        let input = TestCapture()
        let recognition = ControlledStreamingRecognition()
        let editor = Editor()
        let clock = FakeTime()
        let destination = MinutesDestination(displayName: "Editor",
                                             selection: { NSRange(location: 0, length: 0) },
                                             confirmCaret: { _ in true }, isUserTyping: { false },
                                             paste: { text, allowed in
            guard allowed() else { return false }
            editor.text += text
            return true
        })
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: judge, now: { clock.now }, prepare: prepare, transform: transform)
        try coordinator.start(destination: destination, mode: .contextual,
                              transcriber: recognition, language: "ja")
        // 発話1秒と無音4秒を取り込み、テストが使う音声の範囲を用意する。
        input.addVoice()
        coordinator.update()
        for _ in 0..<4 {
            input.addSilence()
            coordinator.update()
        }
        await recognition.waitUntilReceived(80_000)
        return Session(coordinator: coordinator, recognition: recognition, editor: editor, clock: clock, test: test)
    }

    func recognize(_ text: String, range: Range<Int>, revision: Int, final: Bool = true) async {
        await recognition.send(text, range: range, revision: revision, final: final,
                               through: final ? range.upperBound : nil)
    }

    /// 1文ずつ認識させ、入力先に届くのを待ってから次へ進む。
    func speak(_ sentences: [String],
               ranges: [Range<Int>] = [0..<8_000, 8_000..<16_000, 16_000..<24_000]) async throws {
        for (index, sentence) in sentences.enumerated() {
            let typed = editor.text
            await recognize(sentence, range: ranges[index], revision: index + 1)
            await test.eventually {
                clock.now += .seconds(1)
                coordinator.update()
                return editor.text != typed
            }
        }
    }

    func finish() async {
        coordinator.stop()
        await test.eventually {
            clock.now += .seconds(1)
            coordinator.update()
            return !coordinator.snapshot.isFinishing && coordinator.snapshot.undeliveredCount == 0
        }
    }
}
