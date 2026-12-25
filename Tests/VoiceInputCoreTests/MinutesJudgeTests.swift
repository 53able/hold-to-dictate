import XCTest
import DictationCore
@testable import VoiceInputCore

final class MinutesJudgeTests: XCTestCase {
    func testExplicitWaitCannotCommitEvenWithConflictingPrefix() throws {
        guard case .wait = try MinutesJudge.decision(disposition: .waitForContinuation, prefixCount: 2,
                                                    breaks: [.paragraph, .sameLine], unitCounts: [1, 1, 1], stableCount: 3) else {
            return XCTFail("A wait disposition must never confirm")
        }
    }

    func testDecisionCanSelectOnlyStablePrefixAndSeparator() throws {
        guard case let .confirm(count, leadingBreak, internalBreaks) =
            try MinutesJudge.decision(disposition: .commitCompleteUtterance, prefixCount: 2,
                                      breaks: [.paragraph, .sameLine], unitCounts: [1, 1, 1], stableCount: 3) else {
            return XCTFail("Expected confirmation of two pieces")
        }
        XCTAssertEqual(count, 2)
        XCTAssertEqual(leadingBreak.rawValue, "\n\n")
        XCTAssertEqual(internalBreaks, [.sameLine])

        for invalid in [-1, 0, 4] {
            XCTAssertThrowsError(try MinutesJudge.decision(disposition: .commitCompleteUtterance, prefixCount: invalid,
                                                           breaks: [.line], unitCounts: [1, 1, 1], stableCount: 3)) {
                XCTAssertEqual($0 as? MinutesJudge.Failure, .invalidDecision)
            }
        }
    }
    func testLargeSnapshotKeepsLookaheadOutsideConfirmablePrefix() throws {
        let tail = String(repeating: "話", count: 3_000)
        let input = try MinutesJudge.prepareInput(previousText: nil, pieces: ["完結した文。", "後続の文", tail],
                                                  stableCount: 3)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: input.data) as? [String: Any])
        XCTAssertEqual(object["pieces"] as? [[String]], [["完結した文。"], ["後続の文"]])
        XCTAssertEqual(object["omittedTail"] as? Bool, true)
        XCTAssertEqual(input.confirmableCount, 1)
        XCTAssertThrowsError(try MinutesJudge.prepareInput(previousText: nil, pieces: ["続きを", tail], stableCount: 2)) {
            XCTAssertEqual($0 as? MinutesJudge.Failure, .candidateTooLarge)
        }
    }

    func testEndingHintIsAdvisoryAndDoesNotStripConnectingClauses() {
        XCTAssertEqual(MinutesJudge.endingHint("確認できますか？ "), MinutesJudge.endingHint("確認できます"))
        XCTAssertNotEqual(MinutesJudge.endingHint("確認できますが、"), MinutesJudge.endingHint("確認できます"))
    }

    func testClearPrefixUsesTheWholeSentenceAndExcludesUnstableSpeech() throws {
        let complete = try MinutesJudge.prepareInput(previousText: nil,
            pieces: ["日程は", "明日です", "次の議題です。"], stableCount: 2)
        XCTAssertEqual(complete.clearPrefixCount, 2)
        let unfinished = try MinutesJudge.prepareInput(previousText: nil,
            pieces: ["日程は", "明日です"], stableCount: 1)
        XCTAssertEqual(unfinished.clearPrefixCount, 0)
    }

    func testPromptKeepsSentenceCandidatesWithinTheirRecognitionPiece() throws {
        let input = try MinutesJudge.prepareInput(previousText: "始めます。", pieces: ["あ。今週の予定です。", "次の報告"],
                                                  stableCount: 1)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: input.data) as? [String: Any])
        XCTAssertEqual(object["pieces"] as? [[String]], [["あ。", "今週の予定です。"], ["次の報告"]])
        XCTAssertEqual(input.confirmableCount, 1)
        XCTAssertThrowsError(try MinutesJudge.decision(disposition: .commitCompleteUtterance, prefixCount: 1,
                                                       breaks: [.line], unitCounts: [2], stableCount: 1))
    }

    func testClearEndingIsConfirmedWithoutTheModel() async throws {
        var confirmation = MinutesConfirmation(mode: .contextual)
        XCTAssertEqual(confirmation.replaceCandidate([
            .init(audioRange: 0..<16_000, text: "会議を始めます。"),
            .init(audioRange: 16_000..<32_000, text: "最初に")
        ], stableCount: 1, revision: 1), .accepted)
        let request = try XCTUnwrap(confirmation.beginJudgment())
        guard case .confirm(1, .line, _) = try await MinutesJudge().decide(request) else {
            return XCTFail("A clear ending must be confirmed")
        }
    }
}

@MainActor
final class JapaneseMinutesEvaluationTests: XCTestCase {
    func testContextualLayoutOnDevice() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HTD_JAPANESE_LAYOUT_EVAL"] == "1")
        let judge = MinutesJudge()
        try XCTSkipUnless(judge.isAvailable)

        let cases: [(previous: String?, phrase: String, expected: String)] = [
            ("来週のリリースは金曜日を予定しています。", "配布手順は前回と同じです。", "\n配布手順は前回と同じです。"),
            ("配布手順は前回と同じです。", "次に予算について共有します。", "\n\n次に予算について共有します。"),
            (nil, "あ。よろしくお願いします。", "あ。よろしくお願いします。"),
            ("申請は今日までですか。", "はい。", "\nはい。")
        ]
        for example in cases {
            var confirmation = MinutesConfirmation(mode: .contextual)
            if let previous = example.previous {
                confirmation.replaceCandidate([.init(audioRange: 0..<16_000, text: previous)],
                                              stableCount: 1, revision: 1)
                let request = try XCTUnwrap(confirmation.beginJudgment())
                confirmation.resolve(request, decision: .confirm(pieceCount: 1, leadingBreak: .line)) { _, _ in true }
            }
            confirmation.replaceCandidate([.init(audioRange: 64_000..<80_000, text: example.phrase)],
                                          stableCount: 1, revision: 2)
            let request = try XCTUnwrap(confirmation.beginJudgment())
            let decision = try await judge.decide(request)
            var output = ""
            XCTAssertEqual(confirmation.resolve(request, decision: decision) { text, _ in
                output = text
                return true
            }, .queued, example.phrase)
            XCTAssertEqual(output, example.expected)
        }
    }

    func testSplitJapaneseBoundaries() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HTD_JAPANESE_EVAL"] != nil)
        let judge = MinutesJudge()
        try XCTSkipUnless(judge.isAvailable)
        let cases = [
            ("日程は", "明日です", 2),
            ("来週の会議については", "水曜日に変更します", 2),
            ("参加者がそろったら", "始めましょう", 2),
            ("予算については", "まだ決まっていません", 2),
            ("資料については", "確認が取れ次第", 0),
            ("もし明日", "雨が降ったら", 0),
            ("準備は終わりました", "次の議題は", 1),
            ("資料を共有します", "その前に", 1)
        ]
        for (index, example) in cases.enumerated() {
            var confirmation = MinutesConfirmation(mode: .contextual)
            XCTAssertEqual(confirmation.replaceCandidate([
                .init(audioRange: 0..<16_000, text: example.0),
                .init(audioRange: 16_000..<32_000, text: example.1)
            ], stableCount: 2, revision: 1), .accepted)
            let request = try XCTUnwrap(confirmation.beginJudgment())
            let count: Int
            switch try await judge.decide(request) {
            case .wait: count = 0
            case .confirm(let prefix, _, _): count = prefix
            }
            XCTAssertEqual(count, example.2, "case \(index + 1)")
        }
    }

    func testDeviceJapaneseBoundaries() async throws {
        guard let corpus = ProcessInfo.processInfo.environment["HTD_JAPANESE_EVAL"] else {
            throw XCTSkip("Set HTD_JAPANESE_EVAL to baseline or conversational for on-device evaluation")
        }
        let judge = MinutesJudge()
        try XCTSkipUnless(judge.isAvailable, "On-device model unavailable")
        let baseline: [(String, String)] = [
            ("書類は受付に預けました", "書類を受付に預けたあと"),
            ("その件は私が対応します", "私がその件を担当する場合"),
            ("価格は据え置きです", "価格は据え置きですが"),
            ("来週の便に空きがあります", "来週の便に空きがあれば"),
            ("まだ結論は出ていません", "まだ結論が出ていないので"),
            ("担当者はもう到着しましたか", "担当者が到着するまでに"),
            ("予定表を更新してください", "予定表を更新するにあたり"),
            ("追加の費用は発生しません", "追加の費用が発生した場合は"),
            ("準備は全部終わりました", "準備が全部終わったところで"),
            ("議題を一つ追加します", "議題を一つ追加した理由は"),
            ("会場までの道順を教えてください", "会場までの道順を調べてから"),
            ("先方はすでに承知しています", "先方がすでに承知しているなら"),
            ("受付の開始を十時に変更します", "受付の開始を十時に変更した結果"),
            ("資料の二枚目を見てください", "資料の二枚目を見ながら"),
            ("この数値は見積もりです", "この数値は見積もりとはいえ"),
            ("朝一番に折り返します", "朝一番に折り返すつもりでしたけれど"),
            ("工事が終わるまで通行できません", "工事が終わるまでの間は"),
            ("同時に二件処理しました", "同時に二件処理したおかげで"),
            ("次の金曜日までお待ちください", "次の金曜日までに提出するものは"),
            ("その説明で納得しました", "その説明で納得できなかった理由として"),
            ("代替品はすぐに届きます", "代替品が届き次第"),
            ("報告書に署名がありません", "報告書に署名がなかったので"),
            ("搬入口は北側です", "搬入口の位置に関しては"),
            ("現地集合で大丈夫ですか", "現地集合で問題がなければ"),
            ("配送先を教えていただけますか", "配送先を変更するときは"),
            ("試験項目は二十件です", "試験項目を二十件に絞ったところ"),
            ("入力先を変えないでください", "入力先を変えないようにするには"),
            ("電源を入れておいてください", "電源を入れておかないと"),
            ("添付ファイルが開きません", "添付ファイルを開こうとした際に"),
            ("昼休みのあとで連絡します", "昼休みが終わったあとで"),
            ("床は濡れていません", "床が濡れていないことを確認してから"),
            ("昨日の記録は変更不要です", "昨日の記録を見直した結果"),
            ("通知は届きませんでした", "通知が届かなかったにもかかわらず"),
            ("次に何をすればいいですか", "次の操作を始める前に"),
            ("帽子を忘れないでください", "帽子が準備できているなら"),
            ("立替金は支払い済みです", "立替金の支払いに必要な書類は"),
            ("申込みの受付は終了しました", "申込みの受付が終了したため"),
            ("二番目の案に賛成です", "二番目の案にも利点はありますが"),
            ("問題が起きたら電話します", "問題が起きたら"),
            ("端末の再起動をお願いします", "端末を再起動すれば")
        ]
        let conversational: [(String, String)] = [
            ("来期は採用を増やす", "来期の採用を増やすなら"),
            ("決算は黒字だった", "決算は黒字だったものの"),
            ("今の案で進めよう", "今の案で進めようと思ったのですが"),
            ("資料は届いた？", "資料が届いたかどうか"),
            ("そこは変更しなくていい", "そこを変更しなくても"),
            ("参加者は全員そろった", "参加者が全員そろったら"),
            ("締め切りを延ばせるかな", "締め切りを延ばせるかどうかは"),
            ("それでお願いできますか？", "それでお願いしますと伝えたところ"),
            ("あ、金曜ではなく木曜です", "あ、金曜ではなく"),
            ("明日は休みですね", "明日は休みですから"),
            ("先に進みましょう", "先に進みましょうという意見について"),
            ("予備は残っていませんでした", "予備が残っていませんでしたので"),
            ("質問は以上です。", "質問は以上ですが、"),
            ("いったん保留にします", "いったん保留にしますと言われたので"),
            ("この数字で合っていますか", "この数字で合っていますかと聞かれたときに"),
            ("少し音が遠いです", "少し音が遠くて"),
            ("午後なら参加できます", "午後なら参加できますけど"),
            ("今日はここで終わりましょう", "今日はここで終わりにする前に"),
            ("画面を共有してください", "画面を共有してくださいという依頼が"),
            ("では、また明日お願いします", "では、また明日の打ち合わせで確認する点は")
        ]
        XCTAssertTrue(["baseline", "conversational"].contains(corpus))
        let pairs = corpus == "baseline" ? baseline : conversational
        var times: [Bool:[Double]] = [:]
        var hits: [Bool:Int] = [:]
        var failures = 0
        for (index, pair) in pairs.enumerated() {
            for (text, expected) in [(pair.0, true), (pair.1, false)] {
                var confirmation = MinutesConfirmation(mode: .contextual)
                XCTAssertTrue(confirmation.replaceCandidate([.init(audioRange: 0..<16_000, text: text)],
                                                           stableCount: 1, revision: 1) == .accepted)
                let request = try XCTUnwrap(confirmation.beginJudgment())
                let start = ContinuousClock.now
                do {
                    let correct: Bool
                    switch try await judge.decide(request) {
                    case .confirm(let n, _, _): correct = expected && n == 1
                    case .wait: correct = !expected
                    }
                    if correct { hits[expected, default: 0] += 1 }
                    else { print("mismatch", expected ? "complete" : "continuing", index + 1) }
                } catch {
                    failures += 1
                    print("failure", expected ? "complete" : "continuing", index + 1, error)
                }
                let duration = start.duration(to: .now).components
                times[expected, default: []].append(Double(duration.seconds) + Double(duration.attoseconds) / 1e18)
            }
        }
        func p95(_ values: [Double]) -> Double { values.sorted()[Int(ceil(Double(values.count) * 0.95)) - 1] }
        let complete = times[true, default: []]
        let continuing = times[false, default: []]
        print("complete", hits[true,default:0], "/", complete.count, "p95", p95(complete))
        print("continuing", hits[false,default:0], "/", continuing.count, "p95", p95(continuing))
        print("aggregate", "failures", failures, "p95", p95(complete + continuing),
              "max", (complete + continuing).max() ?? 0)
        for label in [true, false] {
            XCTAssertGreaterThanOrEqual(Double(hits[label, default: 0]) / Double(pairs.count), 0.90)
        }
        XCTAssertEqual(failures, 0)
        XCTAssertLessThanOrEqual(p95(complete + continuing), 2)
    }
}
