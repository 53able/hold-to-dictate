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
}
