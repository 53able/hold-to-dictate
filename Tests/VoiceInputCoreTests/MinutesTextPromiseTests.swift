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

    // docs/usage.md「議事録」2: 無音時間で確定するとき、部屋の環境音と短い物音は無音として数える。
    func testRoomNoiseBetweenSentencesStillCountsAsSilence() async throws {
        // 実マイクの録音と同じ大きさの環境音。30ミリ秒の物音を1回含む。
        var noise = (0..<40_000).map { $0.isMultiple(of: 2) ? Float(0.004) : -0.004 }
        for index in 20_300..<20_780 { noise[index] = 0.012 }

        // 認識器が進み具合を知らせる間隔が変わっても、結果は同じ。
        for step in [40_000, 8_161, 1_600, 960, 441] {
            let (typed, audio) = try await typeTwoSentences(between: noise, progressStep: step)

            XCTAssertEqual(typed, "一つ目の報告です。\n\n二つ目の報告です。", "step: \(step)")
            XCTAssertEqual(audio, noise, "環境音も回収用に残す。step: \(step)")
        }
    }

    // docs/usage.md「議事録」2: 部屋の環境音があっても、設定した無音時間で改行と空行を入れる。
    func testPausesInANoisyRoomBecomeALineBreakAndABlankLine() async throws {
        let recording = Self.tone(0.05, 16_000) + Self.tone(0.003, 16_000)
            + Self.tone(0.05, 16_000) + Self.tone(0.003, 40_000)
            + Self.tone(0.05, 16_000) + Self.tone(0.003, 16_000)

        let typed = try await typeInSilenceMode(recording, WholeStreamRecognition(["一つ目です。", "二つ目です。", "三つ目です。"]))

        XCTAssertEqual(typed, "一つ目です。\n二つ目です。\n\n三つ目です。")
    }

    // docs/usage.md「議事録」2: 認識が次の発話の開始を実際より早く返しても、環境音と短い物音のある間を無音として数える。
    func testEarlyPhraseStartInANoisyRoomStillBreaksTheLine() async throws {
        // 0.9秒の間に対し、開始が0.22秒早い。早い開始をそのまま使うと改行の0.8秒に届かない。
        let noise = Self.tone(0.003, 14_400)
        var knocked = noise
        for index in 7_200..<7_680 { knocked[index] = 0.012 }

        for gap in [noise, knocked] {
            let recording = Self.tone(0.05, 16_000) + gap + Self.tone(0.05, 16_000) + Self.tone(0.003, 16_000)
            let recognition = WholeStreamRecognition(["一つ目です。", "二つ目です。"], startsEarlyBy: 3_520)

            let typed = try await typeInSilenceMode(recording, recognition)

            XCTAssertEqual(typed, "一つ目です。\n二つ目です。", "knock: \(gap == knocked)")
        }
    }

    // docs/usage.md「議事録」2: 小さい声だけの発話でも、設定した無音時間で改行する。
    func testPauseBetweenQuietPhrasesStillBreaksTheLine() async throws {
        let recording = Self.tone(0.004, 16_000) + Self.tone(0, 14_400)
            + Self.tone(0.004, 16_000) + Self.tone(0, 16_000)
        let recognition = WholeStreamRecognition(["一つ目です。", "二つ目です。"],
                                                 startsEarlyBy: 3_520, audible: 0.003)

        let typed = try await typeInSilenceMode(recording, recognition)

        XCTAssertEqual(typed, "一つ目です。\n二つ目です。")
    }

    // docs/usage.md「議事録」2: 小さい声の後の物音は無音として数え、短い間に改行を足さない。
    func testKnockAfterAQuietPhraseDoesNotAddALineBreak() async throws {
        // 0.5秒の間の後に小さい声で話し、その後に物音が1回入る。
        let recording = Self.tone(0.05, 16_000) + Self.tone(0, 8_000) + Self.tone(0.004, 16_000)
            + Self.tone(0, 1_600) + Self.tone(0.012, 480) + Self.tone(0, 16_000)
        let recognition = WholeStreamRecognition(["一つ目です。", "二つ目です。"], audible: 0.003)

        let typed = try await typeInSilenceMode(recording, recognition)

        XCTAssertEqual(typed, "一つ目です。二つ目です。")
    }

    // docs/usage.md「議事録」2: 発話の後の短い物音は無音として数え、設定した無音時間で改行する。
    func testKnocksAfterAPhraseDoNotShortenThePause() async throws {
        // 実マイクで録れた形。1.1秒の間のうち、0.27秒後と0.45秒後に30ミリ秒の物音が入る。
        var gap = Self.tone(0.003, 17_600)
        for start in [4_320, 7_200] {
            for index in start..<(start + 480) { gap[index] = 0.007 }
        }
        let recording = Self.tone(0.05, 16_000) + gap + Self.tone(0.05, 16_000) + Self.tone(0.003, 16_000)

        let typed = try await typeInSilenceMode(recording, WholeStreamRecognition(["一つ目です。", "二つ目です。"]))

        XCTAssertEqual(typed, "一つ目です。\n二つ目です。")
    }

    // docs/usage.md「議事録」2: 短く途切れた語尾は発話に含め、短い間に改行を足さない。
    func testShortWordEndingIsNotCountedAsSilence() async throws {
        // 0.1秒の途切れの後に60ミリ秒の語尾があり、その0.7秒後に次の発話が始まる。
        let recording = Self.tone(0.05, 16_000) + Self.tone(0, 1_600) + Self.tone(0.05, 960)
            + Self.tone(0, 11_200) + Self.tone(0.05, 16_000) + Self.tone(0, 16_000)

        let typed = try await typeInSilenceMode(recording, WholeStreamRecognition(["一つ目です。", "二つ目です。"]))

        XCTAssertEqual(typed, "一つ目です。二つ目です。")
    }

    func testContinuousSpeechPastTwentySecondsReachesTheEditorWithoutSplitting() async throws {
        for seconds in [21, 45] {
            let input = TestCapture()
            let editor = Editor()
            let clock = FakeTime()
            let recognition = WholeStreamRecognition(["長い報告の末尾です。"])
            let coordinator = MinutesCoordinator(
                protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
                recorder: input, judge: nil, now: { clock.now })
            try coordinator.start(destination: Self.destination(editor), mode: .silence(.init()),
                                  transcriber: recognition, language: "ja")
            let frame = Self.tone(0.05, 1_600)
            for _ in 0..<(seconds * 10) {
                input.addSamples(frame)
                clock.now += .milliseconds(100)
                coordinator.update()
                try await Task.sleep(for: .milliseconds(1))
                guard coordinator.snapshot.isRecording else {
                    return XCTFail("Stopped before manual stop: \(String(describing: coordinator.snapshot.stopFailure))")
                }
            }
            coordinator.stop()
            await eventually {
                clock.now += .milliseconds(100)
                coordinator.update()
                return !coordinator.snapshot.isFinishing && coordinator.snapshot.undeliveredCount == 0
            }
            let sizes = await recognition.inputSizes
            XCTAssertEqual(sizes, [seconds * 16_000])
            XCTAssertEqual(editor.text, "長い報告の末尾です。")
        }
    }

    func testAmbientShortPhrasesAreNotTypedAndKeepTheirOriginalAudio() async throws {
        for (phrase, level, incremental) in [
            ("。", Float(0.001), false), ("い。", 0.0026, false),
            ("はい。", 0.0026, true), (" あ、い、う。 ", 0.001, true)
        ] {
            let samples = Self.tone(level, 3_200)
            let (coordinator, recognition, editor) = try await startShortPhraseRecording(samples)
            await recognition.send(phrase, range: 0..<3_200, revision: 1)
            XCTAssertNotNil(coordinator.snapshot.draft)
            await recognition.send(phrase, range: 0..<3_200, revision: 2, final: true,
                                   through: incremental ? 1_203 : 3_200)
            XCTAssertNil(coordinator.snapshot.draft)
            if incremental { await recognition.progress(through: 3_200, revision: 3) }
            await finishShortPhraseRecording(coordinator)
            XCTAssertNil(coordinator.confirmedMinutes)
            XCTAssertEqual(editor.text, "")
            XCTAssertEqual(coordinator.recovery()?.audio.flatMap { $0.clip.samples }, samples)
        }
    }

    func testShortPhraseRequiresThreeCompleteAudibleFramesInItsOwnRange() async throws {
        for count in [960, 1_439, 1_440] {
            // The phrase crosses a capture window, with louder input outside its range.
            let start = 1_127
            let samples = Self.tone(0.05, start) + Self.tone(0.02, count)
                + Self.tone(0.05, 3_200 - start - count)
            let (coordinator, recognition, editor) = try await startShortPhraseRecording(samples)
            await recognition.send("はい。", range: start..<(start + count), revision: 1,
                                   final: true, through: samples.count)
            await finishShortPhraseRecording(coordinator)
            let expected = count == 1_440 ? "はい。" : ""
            XCTAssertEqual(coordinator.confirmedMinutes ?? "", expected, "count: \(count)")
            XCTAssertEqual(editor.text, expected, "count: \(count)")
        }
    }

    func testShortPhraseWithoutOriginalAudioIsNotTyped() async throws {
        let (coordinator, recognition, editor) = try await startShortPhraseRecording(Self.tone(0, 3_200))
        await recognition.progress(through: 3_200, revision: 1)
        await recognition.send("はい。", range: 0..<3_200, revision: 2, final: true, through: 3_200)
        await finishShortPhraseRecording(coordinator)
        XCTAssertNil(coordinator.confirmedMinutes)
        XCTAssertEqual(editor.text, "")
        XCTAssertNil(coordinator.recovery())
    }

    func testQuietLongPhraseAndUnfilteredShortPhraseAreStillTyped() async throws {
        for (phrase, filter) in [("おはよう。", true), ("はい。", false)] {
            let (coordinator, recognition, editor) = try await startShortPhraseRecording(
                Self.tone(0.0026, 3_200), filtering: filter)
            await recognition.send(phrase, range: 0..<3_200, revision: 1, final: true, through: 3_200)
            await finishShortPhraseRecording(coordinator)
            XCTAssertEqual(coordinator.confirmedMinutes, phrase)
            XCTAssertEqual(editor.text, phrase)
        }
    }

    func testQuietShortPhraseAfterStreamRotationKeepsOnlyItsOwnAudio() async throws {
        let input = TestCapture()
        let editor = Editor()
        let clock = FakeTime()
        let recognition = WholeStreamRecognition(["一つ目の報告です。", "はい。"], filtersQuietShortPhrases: true)
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { clock.now })
        try coordinator.start(destination: Self.destination(editor), mode: .silence(.init()),
                              transcriber: recognition, language: "ja")
        input.addVoice()
        coordinator.update()
        input.addSamples(Self.tone(0, 4_800))
        coordinator.update()
        await eventually {
            clock.now += .milliseconds(100)
            coordinator.update()
            return coordinator.snapshot.draft == "一つ目の報告です。"
        }

        let noise = Self.tone(0.001, 3_200)
        input.addSamples(noise)
        clock.now += .milliseconds(200)
        coordinator.update()
        await finishShortPhraseRecording(coordinator)

        let sizes = await recognition.inputSizes
        XCTAssertEqual(sizes, [20_800, 3_200])
        XCTAssertEqual(coordinator.confirmedMinutes, "一つ目の報告です。")
        XCTAssertEqual(editor.text, "一つ目の報告です。")
        XCTAssertEqual(coordinator.recovery()?.audio.map(\.audioRange), [20_800..<24_000])
        XCTAssertEqual(coordinator.recovery()?.audio.flatMap { $0.clip.samples }, noise)
    }

    private func startShortPhraseRecording(_ samples: [Float], filtering: Bool = true) async throws
        -> (MinutesCoordinator, ControlledStreamingRecognition, Editor) {
        let input = TestCapture()
        let editor = Editor()
        let recognition = ControlledStreamingRecognition(filtersQuietShortPhrases: filtering)
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { ContinuousClock.now })
        try coordinator.start(destination: Self.destination(editor), mode: .silence(.init()),
                              transcriber: recognition, language: "ja")
        input.addSamples(samples)
        coordinator.update()
        await recognition.waitUntilReceived(samples.count)
        return (coordinator, recognition, editor)
    }

    private func finishShortPhraseRecording(_ coordinator: MinutesCoordinator) async {
        coordinator.stop()
        await eventually {
            coordinator.update()
            return !coordinator.snapshot.isFinishing && coordinator.snapshot.undeliveredCount == 0
        }
    }

    private static func tone(_ level: Float, _ count: Int) -> [Float] {
        (0..<count).map { $0.isMultiple(of: 2) ? level : -level }
    }

    /// オーバーレイがオフの議事録に録音を流し、入力先に届いた本文を返す。
    private func typeInSilenceMode(_ recording: [Float], _ recognition: WholeStreamRecognition) async throws -> String {
        let input = TestCapture()
        let editor = Editor()
        let clock = FakeTime()
        let coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: NotificationCenter(), permitsSleepOnly: true),
            recorder: input, judge: nil, now: { clock.now })
        try coordinator.start(destination: Self.destination(editor), mode: .silence(.init()),
                              transcriber: recognition, language: "ja")
        for start in stride(from: 0, to: recording.count, by: 1_600) {
            input.addSamples(Array(recording[start..<min(start + 1_600, recording.count)]))
            clock.now += .milliseconds(100)
            // 認識の切り替えが終わるのを待ちながら取り込む。
            for _ in 0..<3 { coordinator.update(); try await Task.sleep(for: .milliseconds(1)) }
        }
        coordinator.stop()
        await eventually {
            clock.now += .milliseconds(500)
            coordinator.update()
            return !coordinator.snapshot.isFinishing && coordinator.snapshot.undeliveredCount == 0
        }
        return editor.text
    }

    private static func destination(_ editor: Editor) -> MinutesDestination {
        MinutesDestination(displayName: "Editor", selection: { NSRange(location: 0, length: 0) },
                           confirmCaret: { _ in true }, isUserTyping: { false }, paste: { text, allowed in
            guard allowed() else { return false }
            editor.text += text
            return true
        })
    }

    // docs/usage.md「議事録」2: 認識できなかった発話は無音として数えない。
    func testUnrecognizedSpeechBetweenSentencesIsNotSilence() async throws {
        var speech = [Float](repeating: 0, count: 40_000)
        for index in 8_000..<32_000 { speech[index] = 0.03 }

        for step in [40_000, 1_600, 441] {
            let (typed, _) = try await typeTwoSentences(between: speech, progressStep: step)

            XCTAssertEqual(typed, "一つ目の報告です。二つ目の報告です。", "step: \(step)")
        }
    }

    /// 1秒の発話2つの間に2.5秒の音を挟む。改行0.8秒、段落2秒の既定値を使う。
    private func typeTwoSentences(
        between gap: [Float], progressStep: Int
    ) async throws -> (typed: String, unrecognized: [Float]) {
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
            recorder: input, judge: nil, now: { clock.now })
        try coordinator.start(destination: Self.destination(editor), mode: .silence(.init()),
                              transcriber: recognition, language: "ja")
        let voice = [Float](repeating: 0.05, count: 16_000)
        let recording = voice + gap + voice
        for start in stride(from: 0, to: recording.count, by: 8_000) {
            input.addSamples(Array(recording[start..<min(start + 8_000, recording.count)]))
            coordinator.update()
        }
        await recognition.waitUntilReceived(recording.count)
        let second = 16_000 + gap.count
        await recognition.send("一つ目の報告です。", range: 0..<16_000, revision: 1, final: true, through: 16_000)
        var revision = 2
        for offset in stride(from: 16_000 + progressStep, to: second, by: progressStep) {
            await recognition.progress(through: offset, revision: revision)
            revision += 1
        }
        await recognition.progress(through: second, revision: revision)
        await recognition.send("二つ目の報告です。", range: second..<recording.count, revision: revision + 1,
                               final: true, through: recording.count)
        coordinator.stop()
        await eventually {
            clock.now += .seconds(1)
            coordinator.update()
            return !coordinator.snapshot.isFinishing && coordinator.snapshot.undeliveredCount == 0
        }
        return (editor.text, coordinator.recovery()?.audio.flatMap { $0.clip.samples } ?? [])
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

    // docs/usage.md「議事録」2: 話題が変わると空行を入れ、同じ話題は間が空いても改行だけにする。
    // 認識結果の分かれ方が違っても、結果は同じ。
    func testBlankLinesFollowTheTopicHoweverRecognitionSplitsTheSpeech() async throws {
        let release = "来週のリリースは金曜日を予定しています。"
        // 次の題目を明言する文は、AI の答えによらず話題の変化とする。それ以外は AI が決める。
        let cases: [(opening: String, rest: String, judgedNew: Bool, blankLine: Bool)] = [
            ("次に", "予算について共有します", false, true),
            ("続いて", "採用の状況を報告します", true, true),
            ("次に", "エラーの件数を確認します", false, false),
            ("次に", "変更点についてレビューを依頼します", false, false),
            ("次に", "結果について報告書を作成します", false, false),
            ("次に", "障害について報告した担当者に連絡します", false, false),
            ("それでは", "この件について説明します", false, false),
        ]
        for item in cases {
            try await assertBreaks(after: release, opening: item.opening, rest: item.rest,
                                   judgedNew: item.judgedNew, blankLine: item.blankLine)
        }
    }

    private func assertBreaks(after release: String, opening: String, rest: String,
                              judgedNew: Bool, blankLine: Bool) async throws {
        let topic = opening + rest
        let splits: [[String]] = [
            ["配布手順は前回と同じです。", "\(topic)。"],
            ["配布手順は前回と同じです。\(topic)。"],
            ["配布手順は前回と同じです\(topic)"],
            // 助詞などで終わる断片は、次の認識結果と同じ文として扱う。
            ["配布手順は", "前回と同じです。", opening, "\(rest)。"],
        ]
        for pieces in splits {
            let session = try await Session.start(self, judge: { request in
                try await MinutesJudge.clearSentenceDecision(for: request) { _, sentence in
                    XCTAssertEqual(MinutesConfirmation.layoutUnits(of: sentence).count, 1, "境界は1つずつ判定する")
                    return judgedNew && sentence.hasPrefix(topic)
                } ?? .wait
            })

            // 1文目の後に3秒の間を置き、残りは間を置かずに続ける。
            try await session.speak([release])
            for (index, piece) in pieces.enumerated() {
                let start = 56_000 + index * 6_000
                await session.recognize(piece, range: start..<(start + 6_000), revision: index + 2)
                session.coordinator.update()
            }
            await session.finish()

            let end = pieces.last?.hasSuffix("。") == true ? "。" : ""
            let expected = "\(release)\n配布手順は前回と同じです\(end)\(blankLine ? "\n\n" : "\n")\(topic)\(end)"
            XCTAssertEqual(session.editor.text, expected, "\(pieces)")
            XCTAssertEqual(session.coordinator.confirmedMinutes, expected, "\(pieces)")
        }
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

/// Apple SpeechAnalyzer と同じく、入力を閉じたときに全体を1件の認識結果として返す。
private actor WholeStreamRecognition: MinutesStreamingTranscriber {
    nonisolated var needsQuietRotation: Bool { true }
    nonisolated let filtersQuietShortPhrases: Bool
    private var texts: [String]
    /// Apple SpeechAnalyzer は発話の開始を実際より早く返すことがある。
    private let startsEarlyBy: Int
    private let audible: Float
    private(set) var inputSizes: [Int] = []

    init(_ texts: [String], filtersQuietShortPhrases: Bool = false, startsEarlyBy: Int = 0, audible: Float = 0.02) {
        self.texts = texts
        self.filtersQuietShortPhrases = filtersQuietShortPhrases
        self.startsEarlyBy = startsEarlyBy
        self.audible = audible
    }

    func prepare() async throws {}
    func transcribe(_ clip: AudioClip, language: String?) async throws -> String { "" }

    func transcribeMinutes(_ input: AsyncStream<AudioClip>, language: String?,
                           onUpdate: @escaping @MainActor @Sendable (MinutesStreamingUpdate) -> Void) async throws {
        var samples: [Float] = []
        for await clip in input { samples += clip.samples }
        inputSizes.append(samples.count)
        var piece: MinutesConfirmation.Piece?
        let firstAudible = samples.firstIndex(where: { abs($0) > audible }).map { max(0, $0 - startsEarlyBy) }
        let start = filtersQuietShortPhrases && !samples.isEmpty ? 0 : firstAudible
        if let first = start, !texts.isEmpty {
            piece = .init(audioRange: first..<samples.count, text: texts.removeFirst())
        }
        await onUpdate(.init(piece: piece, isPhraseFinal: piece != nil, revision: 1, processedThrough: samples.count))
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
