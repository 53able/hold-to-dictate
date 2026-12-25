import DictationCore
import XCTest

final class MinutesConfirmationTests: XCTestCase {
    typealias Confirmation = MinutesConfirmation

    func testPublishedPrefixStaysInContextUntilBoundaryWithoutBeingQueuedTwice() throws {
        var confirmation = Confirmation(mode: .contextual)
        var output: [String] = []
        let enqueue: (String, Range<Int>) -> Bool = { text, _ in output.append(text); return true }
        let head = Confirmation.Piece(audioRange: 0..<10, text: "VS")
        let tail = Confirmation.Piece(audioRange: 10..<20, text: "Code")
        let next = Confirmation.Piece(audioRange: 20..<30, text: "次の話")
        confirmation.replaceCandidate([head], stableCount: 1, revision: 1)
        XCTAssertFalse(confirmation.publishStableSpeech { _, _ in false })
        XCTAssertEqual(confirmation.draft, "VS")
        XCTAssertTrue(confirmation.publishStableSpeech(enqueue: enqueue))
        let first = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(confirmation.resolve(first, decision: .wait, enqueue: enqueue), .waiting)
        XCTAssertEqual(confirmation.replaceCandidate([head, tail], stableCount: 1, revision: 2), .accepted)
        XCTAssertNil(confirmation.beginJudgment(), "Volatile changes need no new judgment after publication")
        XCTAssertEqual(confirmation.draft, "Code")
        XCTAssertEqual(confirmation.replaceCandidate([tail], stableCount: 1, revision: 3), .invalid)
        XCTAssertEqual(confirmation.replaceCandidate([head, tail], stableCount: 2, revision: 3), .accepted)
        XCTAssertTrue(confirmation.publishStableSpeech(enqueue: enqueue))
        let second = try XCTUnwrap(confirmation.beginJudgment())
        XCTAssertEqual(second.pieces, [head, tail])
        XCTAssertEqual(confirmation.resolve(second, decision: .confirm(pieceCount: 1, leadingBreak: .line),
                                            enqueue: enqueue), .queued)
        XCTAssertNil(confirmation.draft)
        XCTAssertTrue(confirmation.confirmAfterSilence(enqueue: enqueue) == true)
        confirmation.replaceCandidate([next], stableCount: 1, revision: 4)
        XCTAssertTrue(confirmation.publishStableSpeech(enqueue: enqueue))
        confirmation.setMode(.silence(.init()))
        confirmation.confirmSilence(through: 30, final: true, enqueue: enqueue)
        XCTAssertEqual(output, ["VS", " Code", "\n次の話"])
    }

    /// Text sent to the editor when no judgment resolves, all at once or piece by piece.
    private func published(_ pieces: [Confirmation.Piece], oneByOne: Bool) -> String {
        var confirmation = Confirmation(mode: .contextual)
        var output = ""
        for count in (oneByOne ? 1 : pieces.count)...pieces.count {
            XCTAssertEqual(confirmation.replaceCandidate(Array(pieces.prefix(count)), stableCount: count, revision: count),
                           .accepted)
            XCTAssertTrue(confirmation.publishStableSpeech { text, _ in output += text; return true })
        }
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
            XCTAssertEqual(published(pieces, oneByOne: true), expected)
            XCTAssertEqual(published(pieces, oneByOne: false), expected)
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

    func testLongPauseAfterClearEndingStartsParagraphWhetherOrNotItWasConfirmed() throws {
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
                XCTAssertTrue(confirmation.publishStableSpeech(enqueue: enqueue))
                if confirmsFirst {
                    let request = try XCTUnwrap(confirmation.beginJudgment())
                    XCTAssertEqual(confirmation.resolve(request, decision: .confirm(pieceCount: 1, leadingBreak: .line),
                                                        enqueue: enqueue), .queued)
                }
                if let gap = example.unrecognized { confirmation.recordUnrecognizedAudio(gap) }
                XCTAssertEqual(confirmation.replaceCandidate([first, next], stableCount: 2, revision: 2), .accepted)
                XCTAssertTrue(confirmation.publishStableSpeech(enqueue: enqueue))
                let separator = confirmsFirst ? example.confirmed : example.pending
                XCTAssertEqual(output, [example.first, separator + next.text], "\(example), confirmed: \(confirmsFirst)")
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

    func testContextualModeBreaksLinesInsideOneRecognitionResult() throws {
        let first = Confirmation.Piece(audioRange: 0..<16_000, text: "会議を始めます。資料を共有します。")
        let second = Confirmation.Piece(audioRange: 16_000..<32_000, text: "次の議題です。以上です。")
        var confirmation = Confirmation(mode: .contextual)
        var output: [String] = []
        let enqueue: (String, Range<Int>) -> Bool = { text, _ in output.append(text); return true }
        confirmation.replaceCandidate([first], stableCount: 1, revision: 1)
        XCTAssertTrue(confirmation.publishStableSpeech(enqueue: enqueue))
        confirmation.replaceCandidate([first, second], stableCount: 2, revision: 2)
        XCTAssertTrue(confirmation.publishStableSpeech(enqueue: enqueue))
        XCTAssertEqual(output, ["会議を始めます。\n資料を共有します。", "\n次の議題です。\n以上です。"])
        // The judge still sees what the recognizer returned.
        XCTAssertEqual(try XCTUnwrap(confirmation.beginJudgment()).pieces, [first, second])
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

    func testInsertedLineBreaksDoNotExceedTheSessionAtTheDraftByteLimit() {
        let text = "始めます。続けます。"
        let piece = Confirmation.Piece(audioRange: 0..<16_000, text: text)
        var confirmation = Confirmation(mode: .contextual, draftByteLimit: text.utf8.count)
        var session = MinutesSession()
        XCTAssertEqual(confirmation.replaceCandidate([piece], stableCount: 1, revision: 1), .accepted)
        XCTAssertTrue(confirmation.publishStableSpeech { text, range in
            if case .queued = session.confirm(text, audioRange: range) { return true }
            return false
        })
        XCTAssertEqual(session.pending.map(\.text), ["始めます。\n続けます。"])
    }
}
