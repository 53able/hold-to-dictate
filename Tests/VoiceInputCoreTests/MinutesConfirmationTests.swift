import DictationCore
import XCTest

final class MinutesConfirmationTests: XCTestCase {
    typealias Confirmation = MinutesConfirmation

    func testWaitKeepsDraftAndOnlyConfirmedPrefixIsQueued() throws {
        var confirmation = Confirmation(mode: .contextual)
        var output: [String] = []
        let enqueue: (String, Range<Int>) -> Bool = { text, _ in output.append(text); return true }
        let head = Confirmation.Piece(audioRange: 0..<10, text: "VS")
        let tail = Confirmation.Piece(audioRange: 10..<20, text: "Code")
        confirmation.replaceCandidate([head], stableCount: 1, revision: 1)
        let first = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.resolve(first, decision: .wait, enqueue: enqueue), .waiting)
        XCTAssertTrue(output.isEmpty)
        XCTAssertEqual(confirmation.draft, "VS")
        XCTAssertEqual(confirmation.replaceCandidate([head, tail], stableCount: 2, revision: 2), .accepted)
        let second = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.resolve(second, decision: .confirm(pieceCount: 1, leadingBreak: .line),
                                            enqueue: enqueue), .queued)
        XCTAssertEqual(confirmation.draft, "Code")
        let third = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(third.previousText, "VS")
        XCTAssertEqual(confirmation.resolve(third, decision: .confirm(pieceCount: 1, leadingBreak: .sameLine),
                                            enqueue: enqueue), .queued)
        XCTAssertNil(confirmation.draft)
        XCTAssertEqual(output, ["VS", " Code"])
    }

    private func formattedByRules(_ pieces: [Confirmation.Piece]) -> String {
        var confirmation = Confirmation(mode: .contextual)
        var output = ""
        XCTAssertEqual(confirmation.replaceCandidate(pieces, stableCount: pieces.count, revision: 1), .accepted)
        XCTAssertEqual(confirmation.confirmByRules { text, _ in output += text; return true }, true)
        return output
    }

    func testClearSentenceEndingsBreakLinesWithoutAJudgment() {
        let cases = [
            (["会議を始めます。", "資料を共有します。", "日程については"],
             "会議を始めます。\n資料を共有します。\n日程については"),
            (["賛成します。", "という意見も"], "賛成します。という意見も"),
            (["昨日話した", "内容は"], "昨日話した内容は"),
            (["VS", "Code"], "VS Code"),
            (["会議を始めます。", "ところで、次の議題は"], "会議を始めます。\nところで、次の議題は")
        ]
        for (texts, expected) in cases {
            let pieces = texts.enumerated().map { index, text in
                Confirmation.Piece(audioRange: (index * 10)..<(index * 10 + 10), text: text)
            }
            XCTAssertEqual(formattedByRules(pieces), expected)
        }
    }

    func testSentencesConfirmedTogetherBreakLinesOnlyInContextualMode() throws {
        let pieces = [Confirmation.Piece(audioRange: 0..<10, text: "会議を始めます。"),
                      Confirmation.Piece(audioRange: 10..<20, text: "資料を共有します。")]
        var output: [String] = []
        let enqueue: (String, Range<Int>) -> Bool = { text, _ in output.append(text); return true }
        var contextual = Confirmation(mode: .contextual)
        contextual.replaceCandidate(pieces, stableCount: 2, revision: 1)
        let request = try XCTUnwrap(contextual.beginJudgment())
        contextual.resolve(request, decision: .confirm(pieceCount: 2, leadingBreak: .line), enqueue: enqueue)
        var silence = Confirmation(mode: .silence(.init()))
        silence.replaceCandidate(pieces, stableCount: 2, revision: 1)
        silence.confirmSilence(through: 20, final: true, enqueue: enqueue)
        XCTAssertEqual(output, ["会議を始めます。\n資料を共有します。", "会議を始めます。資料を共有します。"])
    }

    func testModelParagraphSurvivesWithoutALongPause() throws {
        let pieces = [Confirmation.Piece(audioRange: 0..<10, text: "会議を始めます。"),
                      Confirmation.Piece(audioRange: 10..<20, text: "次の議題です。")]
        var confirmation = Confirmation(mode: .contextual)
        var output: [String] = []
        let enqueue: (String, Range<Int>) -> Bool = { text, _ in output.append(text); return true }
        confirmation.replaceCandidate([pieces[0]], stableCount: 1, revision: 1)
        confirmation.resolve(try XCTUnwrap(confirmation.beginJudgment()),
                             decision: .confirm(pieceCount: 1, leadingBreak: .line), enqueue: enqueue)
        confirmation.replaceCandidate([pieces[1]], stableCount: 1, revision: 2)
        confirmation.resolve(try XCTUnwrap(confirmation.beginJudgment()),
                             decision: .confirm(pieceCount: 1, leadingBreak: .paragraph), enqueue: enqueue)
        XCTAssertEqual(output, ["会議を始めます。", "\n\n次の議題です。"])
    }

    func testFallbackAppliesTwoSecondThresholdAndRespectsUnrecognizedAudio() throws {
        // Unrecognized audio leaves less than two seconds of quiet on either side in the fourth case.
        let cases: [(first: String, nextStart: Int, unrecognized: Range<Int>?, confirmed: String, pending: String)] = [
            ("会議を始めます。", 48_000, nil, "\n\n", "\n\n"),
            ("会議を始めます。", 47_999, nil, "\n", "\n"),
            ("日程については", 48_000, nil, "\n", ""),
            ("会議を始めます。", 64_000, 40_000..<44_000, "\n", "\n"),
            ("会議を始めます。", 76_000, 40_000..<44_000, "\n\n", "\n\n")
        ]
        for example in cases {
            for confirmsFirst in [true, false] {
                let first = Confirmation.Piece(audioRange: 0..<16_000, text: example.first)
                let next = Confirmation.Piece(audioRange: example.nextStart..<(example.nextStart + 16_000), text: "次の議題は")
                var confirmation = Confirmation(mode: .contextual)
                var output: [String] = []
                let enqueue: (String, Range<Int>) -> Bool = { text, _ in output.append(text); return true }
                confirmation.replaceCandidate([first], stableCount: 1, revision: 1)
                if confirmsFirst {
                    let request = try XCTUnwrap(confirmation.beginJudgment())
                    XCTAssertEqual(confirmation.resolve(request, decision: .confirm(pieceCount: 1, leadingBreak: .line),
                                                        enqueue: enqueue), .queued)
                }
                if let gap = example.unrecognized { confirmation.recordUnrecognizedAudio(gap) }
                XCTAssertEqual(confirmation.replaceCandidate([first, next], stableCount: 2, revision: 2), .accepted)
                let separator = confirmsFirst ? example.confirmed : example.pending
                XCTAssertEqual(confirmation.confirmByRules(enqueue: enqueue), true)
                XCTAssertEqual(output.joined(), example.first + separator + next.text, "\(example), confirmed: \(confirmsFirst)")
            }
        }
    }

    func testReplayCountsOnlyContinuouslyIdenticalResendsAfterValidWait() throws {
        let head = Confirmation.Piece(audioRange: 0..<100, text: "発話")
        let tail = Confirmation.Piece(audioRange: 100..<200, text: "が")
        let changedTail = Confirmation.Piece(audioRange: 100..<200, text: "か\u{3099}")
        var confirmation = Confirmation(mode: .contextual)
        confirmation.observeReplayCandidates()
        confirmation.replaceCandidate([head, tail], stableCount: 1, revision: 1)
        let first = try XCTUnwrap(confirmation.beginJudgment())
        confirmation.replaceCandidate([head, tail], stableCount: 1, revision: 2)
        XCTAssertEqual(confirmation.resolve(first, decision: .wait) { _, _ in false }, .waiting)
        let second = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.replayCandidateDiagnostics?.identicalUpdates, 1)
        XCTAssertEqual(confirmation.replayCandidateDiagnostics?.identicalResendsAfterWait, 1)

        confirmation.replaceCandidate([head, changedTail], stableCount: 1, revision: 3)
        confirmation.replaceCandidate([head, tail], stableCount: 1, revision: 4)
        XCTAssertEqual(confirmation.replayInvalidation, .provisionalChange)
        XCTAssertEqual(confirmation.resolve(second, decision: .wait) { _, _ in false }, .stale)
        let restored = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.replayCandidateDiagnostics?.identicalResendsAfterWait, 1)
        XCTAssertEqual(confirmation.resolve(restored, decision: .wait) { _, _ in false }, .waiting)

        confirmation.retryJudgment()
        let retry = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.replayCandidateDiagnostics?.identicalResendsAfterWait, 1)
        XCTAssertEqual(confirmation.resolve(retry, decision: .wait) { _, _ in false }, .waiting)
        confirmation.replaceCandidate([head, tail], stableCount: 2, revision: 5)
        XCTAssertNotNil(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.replayCandidateDiagnostics?.identicalUpdates, 1)
        XCTAssertEqual(confirmation.replayCandidateDiagnostics?.identicalResendsAfterWait, 1)
    }

    func testReplayDistinguishesStableRangeChangeFromReductionAndAppend() throws {
        let head = Confirmation.Piece(audioRange: 0..<100, text: "発話")
        let tail = Confirmation.Piece(audioRange: 100..<200, text: "続き")
        var confirmation = Confirmation(mode: .contextual)
        confirmation.observeReplayCandidates()
        confirmation.replaceCandidate([head], stableCount: 1, revision: 1)
        let first = try XCTUnwrap(confirmation.beginJudgment())
        confirmation.replaceCandidate([head, tail], stableCount: 2, revision: 2)
        XCTAssertNil(confirmation.replayInvalidation)
        XCTAssertEqual(confirmation.resolve(first, decision: .wait) { _, _ in false }, .waiting)
        let second = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.replayCandidateDiagnostics?.identicalResendsAfterWait, 0)

        confirmation.replaceCandidate([head, tail], stableCount: 1, revision: 3)
        XCTAssertEqual(confirmation.replayInvalidation(for: .confirm(pieceCount: 2, leadingBreak: .line)),
                       .stableCountReduction)
        XCTAssertEqual(confirmation.resolve(second, decision: .confirm(pieceCount: 2, leadingBreak: .line)) { _, _ in false }, .stale)
        XCTAssertNotNil(confirmation.beginJudgment())
        let changedRange = Confirmation.Piece(audioRange: 1..<100, text: head.text)
        confirmation.replaceCandidate([changedRange, tail], stableCount: 1, revision: 4)
        XCTAssertEqual(confirmation.replayInvalidation, .stableChange)
    }

    func testSilenceThresholdsAndPrefixOnlyParagraphSeparator() {
        var confirmation = Confirmation(mode: .silence(.init()))
        var output: [String] = []
        let enqueue: (String, Range<Int>) -> Bool = { text, _ in
            output.append(text)
            return true
        }
        let first = Confirmation.Piece(audioRange: 0..<16_000, text: "日程については")
        let second = Confirmation.Piece(audioRange: 28_799..<32_000, text: "来週決めます。")
        XCTAssertEqual(confirmation.replaceCandidate([first, second], stableCount: 2, revision: 1), .accepted)
        XCTAssertEqual(confirmation.confirmSilence(through: 44_799, final: false, enqueue: enqueue), 0)
        XCTAssertEqual(confirmation.confirmSilence(through: 44_800, final: false, enqueue: enqueue), 1)
        XCTAssertEqual(output, ["日程については来週決めます。"])
        let third = Confirmation.Piece(audioRange: 64_000..<68_000, text: "次の議題です。")
        XCTAssertEqual(confirmation.replaceCandidate([first, second, third], stableCount: 3, revision: 2), .accepted)
        XCTAssertEqual(confirmation.confirmSilence(through: 68_000, final: true, enqueue: enqueue), 1)
        XCTAssertEqual(output, ["日程については来週決めます。", "\n\n次の議題です。"])
        XCTAssertEqual(confirmation.confirmSilence(through: 500_000, final: true, enqueue: enqueue), 0)
    }

    func testPresetAndSettingsKeepParagraphAboveLine() {
        XCTAssertEqual(MinutesSilenceSettings(preset: .slow).lineTenths, 18)
        XCTAssertEqual(MinutesSilenceSettings(lineTenths: 99, paragraphTenths: -1).lineTenths, 30)
        XCTAssertEqual(MinutesSilenceSettings(lineTenths: 99, paragraphTenths: -1).paragraphTenths, 31)
    }

    func testContextualOutputProgressesDuringAppendOnlyUpdates() throws {
        let first = Confirmation.Piece(audioRange: 0..<10, text: "会議を始めます。")
        var confirmation = Confirmation(mode: .contextual)
        XCTAssertEqual(confirmation.replaceCandidate([first], stableCount: 1, revision: 0), .accepted)
        let request = try XCTUnwrap(confirmation.beginJudgment())

        for revision in 1...5 {
            let tail = Confirmation.Piece(audioRange: 10..<(10 + revision), text: "続き" + String(revision))
            XCTAssertEqual(confirmation.replaceCandidate([first, tail], stableCount: 1, revision: revision), .accepted)
            XCTAssertNil(confirmation.beginJudgment())
        }

        XCTAssertEqual(confirmation.resolve(request, decision: .confirm(pieceCount: 1, leadingBreak: .line)) {
            XCTAssertEqual($0, first.text)
            XCTAssertEqual($1, first.audioRange)
            return true
        }, .queued)
        XCTAssertEqual(confirmation.draft, "続き5")
        XCTAssertEqual(confirmation.resolve(request, decision: .confirm(pieceCount: 1, leadingBreak: .line)) { _, _ in
            XCTFail("Cannot apply the same judgment again")
            return true
        }, .stale)
    }

    func testCorrectionInvalidatesSnapshotEvenIfTextReturnsToOriginal() throws {
        let first = Confirmation.Piece(audioRange: 0..<10, text: "原文")
        let correction = Confirmation.Piece(audioRange: 0..<10, text: "訂正")
        var confirmation = Confirmation(mode: .contextual)
        confirmation.replaceCandidate([first], stableCount: 1, revision: 0)
        let request = try XCTUnwrap(confirmation.beginJudgment())
        confirmation.replaceCandidate([correction], stableCount: 1, revision: 1)
        confirmation.replaceCandidate([first], stableCount: 1, revision: 2)
        XCTAssertEqual(confirmation.resolve(request, decision: .confirm(pieceCount: 1, leadingBreak: .line)) { _, _ in
            XCTFail("The affected prefix was revised in flight")
            return true
        }, .stale)
        XCTAssertEqual(confirmation.beginJudgment()?.revision, 2)
    }

    func testVolatileLookaheadCorrectionOrRetractionInvalidatesJudgment() throws {
        let stable = Confirmation.Piece(audioRange: 0..<10, text: "行きます")
        let lookahead = Confirmation.Piece(audioRange: 10..<20, text: "次の議題です")
        let correction = Confirmation.Piece(audioRange: 10..<20, text: "と伝えてください")

        for updated in [[stable, correction], [stable]] {
            var confirmation = Confirmation(mode: .contextual)
            confirmation.replaceCandidate([stable, lookahead], stableCount: 1, revision: 0)
            let request = try XCTUnwrap(confirmation.beginJudgment())
            confirmation.replaceCandidate(updated, stableCount: 1, revision: 1)
            XCTAssertEqual(confirmation.resolve(request, decision: .confirm(pieceCount: 1, leadingBreak: .line)) { _, _ in
                XCTFail("Changed context invalidates even an unchanged stable prefix")
                return true
            }, .stale)
            XCTAssertEqual(confirmation.beginJudgment()?.pieces, updated)
        }
    }

    func testUnrecognizedAudioInterruptsLineAndParagraphSilence() {
        var confirmation = Confirmation(mode: .silence(.init()))
        let first = Confirmation.Piece(audioRange: 0..<16_000, text: "一つ目")
        let second = Confirmation.Piece(audioRange: 50_000..<60_000, text: "二つ目")
        var output: [String] = []
        let enqueue: (String, Range<Int>) -> Bool = { text, _ in
            output.append(text)
            return true
        }
        confirmation.replaceCandidate([first], stableCount: 1, revision: 0)
        confirmation.recordUnrecognizedAudio(20_000..<32_000)
        XCTAssertEqual(confirmation.confirmSilence(through: 40_000, final: false, enqueue: enqueue), 0)
        XCTAssertEqual(confirmation.confirmSilence(through: 44_800, final: false, enqueue: enqueue), 1)
        confirmation.replaceCandidate([second], stableCount: 1, revision: 1)
        XCTAssertEqual(confirmation.confirmSilence(through: 60_000, final: true, enqueue: enqueue), 1)
        XCTAssertEqual(output, ["一つ目", "\n二つ目"])
    }

    func testWaitingNeverFallsBackToSilenceAndModeChangeInvalidatesRequest() throws {
        let first = Confirmation.Piece(audioRange: 0..<10, text: "日程については")
        var confirmation = Confirmation(mode: .contextual)
        confirmation.replaceCandidate([first], stableCount: 1, revision: 0)
        let request = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.resolve(request, decision: .wait) { _, _ in
            XCTFail("Wait must not queue output")
            return true
        }, .waiting)
        XCTAssertNil(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.confirmSilence(through: 60_000, final: true) { _, _ in
            XCTFail("Contextual mode must not confirm by elapsed time")
            return true
        }, 0)
        confirmation.retryJudgment()
        let retry = try XCTUnwrap(confirmation.beginJudgment())
        confirmation.setMode(.silence(.init()))
        confirmation.setMode(.contextual)
        XCTAssertNil(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.resolve(retry, decision: .confirm(pieceCount: 1, leadingBreak: .line)) { _, _ in
            XCTFail("Policy transitions must invalidate old judgment")
            return true
        }, .stale)
    }

    func testRejectedQueueAndOversizeRevisionPreserveDraft() throws {
        let first = Confirmation.Piece(audioRange: 0..<10, text: "原文")
        let large = Confirmation.Piece(audioRange: 10..<20, text: "容量超過")
        var confirmation = Confirmation(mode: .contextual, draftByteLimit: 8)
        confirmation.replaceCandidate([first], stableCount: 1, revision: 0)
        let request = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.resolve(request, decision: .confirm(pieceCount: 1, leadingBreak: .line)) { _, _ in false },
                       .queueRejected)
        XCTAssertEqual(confirmation.replaceCandidate([first, large], stableCount: 2, revision: 1), .capacityExceeded)
        XCTAssertEqual(confirmation.draft, first.text)
        confirmation.retryJudgment()
        XCTAssertEqual(confirmation.beginJudgment()?.revision, 0)
    }

    func testModelCanLayOutMultipleSentencesInsideOneRecognitionResult() throws {
        let piece = Confirmation.Piece(audioRange: 0..<16_000, text: "あ。よろしくお願いします。次は予算です。")
        var confirmation = Confirmation(mode: .contextual)
        var output: [String] = []
        let enqueue: (String, Range<Int>) -> Bool = { text, _ in output.append(text); return true }
        confirmation.replaceCandidate([piece], stableCount: 1, revision: 1)
        let request = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.resolve(request,
            decision: .confirm(pieceCount: 1, leadingBreak: .line, internalBreaks: [.sameLine, .paragraph]),
            enqueue: enqueue), .queued)
        XCTAssertEqual(output, ["あ。よろしくお願いします。\n\n次は予算です。"])
    }

    func testMalformedModelLayoutDoesNotConsumeTheDraft() throws {
        let piece = Confirmation.Piece(audioRange: 0..<16_000, text: "始めます。次の議題です。")
        var confirmation = Confirmation(mode: .contextual)
        confirmation.replaceCandidate([piece], stableCount: 1, revision: 1)
        let request = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.resolve(request,
            decision: .confirm(pieceCount: 1, leadingBreak: .line, internalBreaks: [])) { _, _ in
                XCTFail("Invalid layout must not be sent")
                return false
            }, .stale)
        XCTAssertEqual(confirmation.draft, piece.text)
    }

    func testSilenceModeKeepsOneRecognitionResultOnOneLine() {
        var confirmation = Confirmation(mode: .silence(.init()))
        var output: [String] = []
        let piece = Confirmation.Piece(audioRange: 0..<16_000, text: "会議を始めます。資料を共有します。")
        confirmation.replaceCandidate([piece], stableCount: 1, revision: 1)
        XCTAssertEqual(confirmation.confirmSilence(through: 16_000, final: true) { text, _ in
            output.append(text); return true
        }, 1)
        XCTAssertEqual(output, [piece.text])
    }

    func testTextAtTheDraftByteLimitIsStillSentAfterSplitting() {
        let text = "始めます。続けます。"
        let piece = Confirmation.Piece(audioRange: 0..<16_000, text: text)
        var confirmation = Confirmation(mode: .contextual, draftByteLimit: text.utf8.count)
        var session = MinutesSession()
        XCTAssertEqual(confirmation.replaceCandidate([piece], stableCount: 1, revision: 1), .accepted)
        XCTAssertEqual(confirmation.confirmByRules { text, range in
            if case .queued = session.confirm(text, audioRange: range) { return true }
            return false
        }, true)
        XCTAssertEqual(session.pending.map(\.text), ["始めます。\n続けます。"])
    }

    private func dictionary(_ pairs: KeyValuePairs<String, String>) -> Confirmation.Transform {
        let entries = pairs.map { DictionaryEntry(wrong: $0.key, right: $0.value) }
        return { CorrectionRules.apply(parts: $0, entries: entries) }
    }

    func testDictionaryMatchesAcrossPartsAndKeepsTheirCount() {
        let entries = [DictionaryEntry(wrong: "スカイタイム", right: "スカイダイブ"),
                       DictionaryEntry(wrong: "えっとです。", right: " ")]
        XCTAssertEqual(CorrectionRules.apply(parts: ["スカイ", "タイムです"], entries: entries), ["スカイダイブ", "です"])
        XCTAssertEqual(CorrectionRules.apply(parts: ["", "えっと", "です。", ""], entries: entries), ["", " ", "", ""])
        XCTAssertEqual(CorrectionRules.apply(parts: [], entries: entries), [])
        XCTAssertEqual(CorrectionRules.apply("スカイタイムを始めます", entries: entries), "スカイダイブを始めます")
        XCTAssertEqual(CorrectionRules.apply("", entries: entries), "")
    }

    func testSpacingAndWordsFollowTheTextAfterTheDictionary() {
        let cases: [([String], KeyValuePairs<String, String>, String)] = [
            (["ブイエス", "Code"], ["ブイエス": "VS"], "VS Code"),
            (["VS", "コードを開きます"], ["コード": "Code"], "VS Codeを開きます"),
            (["スカイ", "タイムを始めます。"], ["スカイタイム": "スカイダイブ"], "スカイダイブを始めます。"),
            // The space between two English words is part of what an entry matches.
            (["clawed", "code を使う"], ["clawed code": "Claude Code"], "Claude Code を使う"),
            (["we go to", "day one"], ["today": "Today"], "we go to day one"),
            // A space that the entry brings stays, and is not doubled.
            (["エーアイ", "開発"], ["エーアイ": "AI "], "AI 開発"),
            (["私は", "エーアイ"], ["エーアイ": " AI"], "私は AI"),
            (["エーアイ", "Code"], ["エーアイ": "AI "], "AI Code"),
            // A word is not matched across a line break.
            (["始めます。", "予定を話します。"], ["ます。予定": "ます。本日の予定"], "始めます。\n予定を話します。")
        ]
        for (texts, pairs, expected) in cases {
            var confirmation = Confirmation(mode: .contextual)
            var output = ""
            let pieces = texts.enumerated().map { index, text in
                Confirmation.Piece(audioRange: (index * 10)..<(index * 10 + 10), text: text)
            }
            confirmation.replaceCandidate(pieces, stableCount: pieces.count, revision: 1)
            // The draft has no line breaks yet, so only there the last entry still matches.
            if !expected.contains("\n") { XCTAssertEqual(confirmation.draft(dictionary(pairs)), expected) }
            XCTAssertEqual(confirmation.confirmByRules(transform: dictionary(pairs)) { text, _ in
                output += text; return true
            }, true)
            XCTAssertEqual(output, expected)
        }
    }

    func testSentenceEmptiedByTheTransformLeavesOneBreak() throws {
        let cases: [([Confirmation.Break], String)] = [
            ([.line, .line], "始めます。\n次の話です。"),
            ([.paragraph, .line], "始めます。\n\n次の話です。"),
            ([.line, .paragraph], "始めます。\n\n次の話です。"),
            ([.sameLine, .line], "始めます。\n次の話です。"),
            ([.sameLine, .sameLine], "始めます。次の話です。")
        ]
        for (breaks, expected) in cases {
            var confirmation = Confirmation(mode: .contextual)
            var output = ""
            let piece = Confirmation.Piece(audioRange: 0..<10, text: "始めます。えっとです。次の話です。")
            confirmation.replaceCandidate([piece], stableCount: 1, revision: 1)
            let request = try XCTUnwrap(confirmation.beginJudgment())
            XCTAssertEqual(confirmation.resolve(
                request, decision: .confirm(pieceCount: 1, leadingBreak: .line, internalBreaks: breaks),
                transform: dictionary(["えっとです。": " "])) { text, _ in output += text; return true }, .queued)
            XCTAssertEqual(output, expected)
        }
    }

    func testTextEmptiedEntirelySendsNothingAndKeepsItsBreakForTheNextText() throws {
        let transform = dictionary(["えっとです。": " "])
        var confirmation = Confirmation(mode: .contextual)
        var output: [String] = []
        var ranges: [Range<Int>] = []
        let enqueue: (String, Range<Int>) -> Bool = { text, range in
            output.append(text); ranges.append(range); return true
        }
        let texts = ["えっとです。", "始めます。", "えっとです。", "次の話です。"]
        let breaks: [Confirmation.Break] = [.line, .line, .paragraph, .sameLine]
        for (index, text) in texts.enumerated() {
            let piece = Confirmation.Piece(audioRange: (index * 10)..<(index * 10 + 10), text: text)
            confirmation.replaceCandidate([piece], stableCount: 1, revision: index + 1)
            XCTAssertEqual(confirmation.draft(transform), index % 2 == 0 ? nil : text)
            let request = try XCTUnwrap(confirmation.beginJudgment())
            XCTAssertEqual(request.previousText, index < 2 ? nil : "始めます。")
            XCTAssertEqual(confirmation.resolve(
                request, decision: .confirm(pieceCount: 1, leadingBreak: breaks[index]),
                transform: transform, enqueue: enqueue), .queued)
            XCTAssertNil(confirmation.draft)
        }
        // Nothing precedes the first text, and the paragraph break of the dropped text is kept.
        XCTAssertEqual(output, ["始めます。", "\n\n次の話です。"])
        XCTAssertEqual(ranges, [10..<20, 30..<40])
    }

    func testSilenceModeDropsTextEmptiedByTheTransform() {
        var confirmation = Confirmation(mode: .silence(.init()))
        var output: [String] = []
        let texts = ["ブイエス", "Codeを開きます。えっとです。", "the API", "えっと", "PDF"]
        let pieces = texts.enumerated().map { index, text in
            Confirmation.Piece(audioRange: (index * 16_000)..<((index + 1) * 16_000), text: text)
        }
        confirmation.replaceCandidate(pieces, stableCount: pieces.count, revision: 1)
        XCTAssertEqual(confirmation.confirmSilence(
            through: 80_000, final: true, transform: dictionary(["ブイエス": "VS", "えっとです。": " ", "えっと": " "])
        ) { text, _ in
            output.append(text); return true
        }, 1)
        // The entry asks for a space where it matched inside a text. A text that is only that space is dropped.
        XCTAssertEqual(output, ["VS Codeを開きます。 the API PDF"])
    }
}
