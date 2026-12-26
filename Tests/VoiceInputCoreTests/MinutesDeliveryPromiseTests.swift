import AppKit
import XCTest
@testable import VoiceInputCore

@MainActor
final class MinutesDeliveryPromiseTests: XCTestCase {
    // docs/usage.md「議事録」1・5: カーソル位置に入力し、移動を確認できなければ「反映未確認」とする。
    func testTextIsWrittenAtTheCaretAndCountsAsWrittenOnlyWhenTheCaretMoves() async {
        let editor = FakeEditor(text: "前後", caret: 1)
        let written = await editor.destination.insert("会議👋", isAuthorized: { true })
        XCTAssertEqual(written, .written)
        XCTAssertEqual(editor.text, "前会議👋後")

        editor.movesCaret = false
        let unconfirmed = await editor.destination.insert("続き", isAuthorized: { true })
        XCTAssertEqual(unconfirmed, .unverified)
    }

    // docs/usage.md「議事録」3: 別の欄・選択中・キー入力直後は保留し、戻ると順番どおりに入力する(停止後も)。
    func testTextHeldWhileAwaySelectingOrTypingArrivesInOrderOnReturn() async throws {
        let editor = FakeEditor()
        editor.focused = false
        let minutes = try await Minutes(editor.destination)
        await minutes.say("日程を決めます")
        await minutes.say("担当も決めます")

        await minutes.tick()
        XCTAssertEqual(editor.text, "")
        XCTAssertEqual(minutes.coordinator.snapshot.undeliveredCount, 2)

        editor.focused = true
        editor.selectedLength = 1
        await minutes.tick()
        XCTAssertEqual(editor.text, "")

        editor.selectedLength = 0
        editor.typing = true
        await minutes.tick()
        XCTAssertEqual(editor.text, "")

        minutes.coordinator.stop()
        editor.typing = false
        await minutes.tickUntil { minutes.coordinator.snapshot.undeliveredCount == 0 }
        XCTAssertEqual(editor.text.components(separatedBy: .newlines).filter { !$0.isEmpty },
                       ["日程を決めます", "担当も決めます"])
    }

    // docs/usage.md「議事録」5: 反映未確認の文は二重入力を避けるため再送しない。
    func testUnconfirmedTextIsNeverSentAgainAndStaysInTheApp() async throws {
        let editor = FakeEditor()
        editor.movesCaret = false
        let minutes = try await Minutes(editor.destination)
        await minutes.say("日程を決めます")
        await minutes.tickUntil { !editor.text.isEmpty }

        await minutes.tick()
        minutes.coordinator.stop()
        await minutes.tick()

        XCTAssertEqual(editor.text, "日程を決めます")
        XCTAssertTrue(minutes.coordinator.snapshot.hasUnverifiedDelivery)
        XCTAssertEqual(minutes.coordinator.recovery()?.pending, ["日程を決めます"])
    }

    // docs/usage.md「議事録」4: 手動でコピーした分は自動入力しない。
    func testManuallyCopiedTextIsNotTypedAutomatically() async throws {
        let editor = FakeEditor()
        editor.focused = false
        let minutes = try await Minutes(editor.destination)
        await minutes.say("日程を決めます")

        minutes.coordinator.confirmedMinutesCopied(try XCTUnwrap(minutes.coordinator.confirmedMinutes))
        editor.focused = true
        await minutes.tick()
        minutes.coordinator.stop()
        await minutes.tick()

        XCTAssertEqual(editor.text, "")
    }

    // docs/usage.md「議事録」5: ターミナルは改行でコマンドが実行され得るため入力先にしない。
    func testTerminalAppsAreRejectedAsDestinations() {
        for terminal in ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
                         "com.github.wez.wezterm", "net.kovidgoyal.kitty", "org.alacritty",
                         "dev.warp.Warp-Stable", "co.zeit.hyper", "fun.tw93.kaku"] {
            XCTAssertTrue(MinutesDestination.isTerminal(terminal), terminal)
        }
        XCTAssertFalse(MinutesDestination.isTerminal("com.apple.TextEdit"))
    }

    // docs/usage.md「議事録」3: スリープまたは入力先の終了で自動入力は終わり、残りはアプリ内に残る。
    func testSleepOrQuittingTheEditorEndsTypingAndKeepsTheText() async throws {
        for sleeps in [true, false] {
            let editor = FakeEditor()
            editor.focused = false
            let destination = QuittableDestination(editor.destination)
            let minutes = try await Minutes(destination)
            await minutes.say("日程を決めます")

            if sleeps {
                minutes.center.post(name: NSWorkspace.willSleepNotification, object: nil)
                minutes.center.post(name: NSWorkspace.didWakeNotification, object: nil)
            } else {
                minutes.coordinator.stop()
                destination.isAvailable = false
                await minutes.tick()
            }
            editor.focused = true
            await minutes.tick()

            XCTAssertEqual(editor.text, "", "sleeps: \(sleeps)")
            XCTAssertEqual(minutes.coordinator.snapshot.undeliveredCount, 0, "sleeps: \(sleeps)")
            XCTAssertEqual(minutes.coordinator.snapshot.abandonedCount, 1, "sleeps: \(sleeps)")
            XCTAssertEqual(minutes.coordinator.recovery()?.pending, ["日程を決めます"], "sleeps: \(sleeps)")
        }
    }
}

/// 本物の `MinutesDestination` に、メモリ上の入力欄をつなぐ。
@MainActor
private final class FakeEditor {
    private(set) var text: String
    private var caret: Int
    var focused = true
    var selectedLength = 0
    var typing = false
    var movesCaret = true

    init(text: String = "", caret: Int = 0) {
        self.text = text
        self.caret = caret
    }

    private var selection: NSRange? {
        focused ? NSRange(location: caret, length: selectedLength) : nil
    }

    var destination: MinutesDestination {
        MinutesDestination(displayName: "エディタ", selection: { self.selection },
                           confirmCaret: { self.selection == $0 }, isUserTyping: { self.typing },
                           paste: { pasted, isAllowed in
            guard isAllowed() else { return false }
            let buffer = NSMutableString(string: self.text)
            buffer.insert(pasted, at: self.caret)
            self.text = buffer as String
            if self.movesCaret { self.caret += pasted.utf16.count }
            return true
        })
    }
}

/// 入力先アプリの終了を再現する。
@MainActor
private final class QuittableDestination: MinutesTextDestination {
    private let editor: MinutesDestination
    var isAvailable = true
    var displayName: String { editor.displayName }

    init(_ editor: MinutesDestination) { self.editor = editor }

    func insert(_ text: String, isAuthorized: @escaping @MainActor () -> Bool) async -> MinutesDeliveryOutcome {
        await editor.insert(text, isAuthorized: isAuthorized)
    }
}

/// 録音中の議事録。時計は手動で進める。
@MainActor
private final class Minutes {
    let center = NotificationCenter()
    private(set) var coordinator: MinutesCoordinator!
    private let capture = TestCapture()
    private let recognition = DelayedRecognition()
    private var instant = ContinuousClock().now

    init(_ destination: any MinutesTextDestination) async throws {
        coordinator = MinutesCoordinator(
            protection: MinutesProtection(notifications: center, permitsSleepOnly: true),
            recorder: capture, judge: nil, now: { [unowned self] in self.instant })
        try coordinator.start(destination: destination, mode: .silence(.init()),
                              transcriber: recognition, language: "ja")
    }

    /// 1文を話し、認識結果が本文に入るまで待つ。
    func say(_ sentence: String) async {
        capture.addVoice()
        coordinator.update()
        capture.addSilence()
        coordinator.update()
        await recognition.waitUntilStarted()
        await recognition.reply(sentence)
        await tickUntil { self.coordinator.confirmedMinutes?.contains(sentence) == true }
    }

    /// 時計を進め、予定された入力を実行させる。
    func tick() async {
        instant = instant.advanced(by: .seconds(2))
        coordinator.update()
        try? await Task.sleep(for: .milliseconds(20))
    }

    func tickUntil(_ done: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<20 {
            if done() { return }
            await tick()
        }
        XCTFail("Condition was not met", file: file, line: line)
    }
}
