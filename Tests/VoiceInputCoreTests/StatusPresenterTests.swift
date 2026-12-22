import XCTest
@testable import DictationCore
@testable import VoiceInputCore

final class StatusPresenterTests: XCTestCase {
    private enum Model: CaseIterable { case failed, loading, ready }

    private func makeStatus(_ model: Model, hotkeyRunning: Bool) -> AppStatus {
        var status = AppStatus()
        switch model {
        case .failed:
            _ = status.modelLoadStarted()
            status.modelLoadFailed("ディスク不足")
        case .loading:
            _ = status.modelLoadStarted()
        case .ready:
            _ = status.modelLoadStarted()
            status.modelLoadSucceeded()
        }
        if hotkeyRunning { status.hotkeyStarted() }
        return status
    }

    private func expectedIdleText(_ model: Model, hotkeyRunning: Bool) -> String {
        switch model {
        case .failed: return "状態: モデル読み込み失敗 (ディスク不足)"
        case .loading: return "状態: モデル読み込み中"
        case .ready: return hotkeyRunning ? "状態: 待機中 (Option+Space で録音)" : "状態: ホットキー待機中 (権限を許可してください)"
        }
    }

    func testEveryCombination() {
        for model in Model.allCases {
            for hotkeyRunning in [false, true] {
                let status = makeStatus(model, hotkeyRunning: hotkeyRunning)
                let context = "\(model), hotkeyRunning=\(hotkeyRunning)"
                XCTAssertEqual(StatusPresenter.present(state: .recording, status: status),
                               StatusViewModel(symbol: "mic.fill", tint: .recording, text: "状態: 録音中"), context)
                XCTAssertEqual(StatusPresenter.present(state: .processing, status: status),
                               StatusViewModel(symbol: "waveform", tint: .none, text: "状態: 処理中"), context)
                XCTAssertEqual(StatusPresenter.present(state: .idle, status: status),
                               StatusViewModel(symbol: "mic", tint: .none,
                                               text: expectedIdleText(model, hotkeyRunning: hotkeyRunning)), context)
            }
        }
    }

    func testLoadingHintIsShownOnlyWhileLoading() {
        let hint = "初回は数分かかります"
        XCTAssertEqual(StatusPresenter.present(state: .idle, status: makeStatus(.loading, hotkeyRunning: true), loadingHint: hint).text,
                       "状態: モデル読み込み中 (初回は数分かかります)")
        XCTAssertEqual(StatusPresenter.present(state: .idle, status: makeStatus(.ready, hotkeyRunning: true), loadingHint: hint).text,
                       "状態: 待機中 (Option+Space で録音)")
        XCTAssertEqual(SpeechModel.accurate.loadingHint, hint)
        XCTAssertNil(SpeechModel.standard.loadingHint)
    }

    func testModelErrorTakesPrecedenceOverReadiness() {
        // A retry after success that fails again still shows the error, as before.
        var status = makeStatus(.ready, hotkeyRunning: true)
        _ = status.modelLoadStarted()
        status.modelLoadFailed("再失敗")
        XCTAssertEqual(StatusPresenter.present(state: .idle, status: status).text, "状態: モデル読み込み失敗 (再失敗)")
    }
}

final class AppStatusTests: XCTestCase {
    func testModelLoadIsNotStartedTwice() {
        var status = AppStatus()
        XCTAssertTrue(status.modelLoadStarted())
        XCTAssertTrue(status.modelLoading)
        XCTAssertFalse(status.modelLoadStarted())
        status.modelLoadFailed("x")
        XCTAssertFalse(status.modelLoading)
        XCTAssertEqual(status.modelError, "x")
        XCTAssertFalse(status.modelReady)
        XCTAssertTrue(status.modelLoadStarted())
        XCTAssertNil(status.modelError)  // cleared when a retry starts
        status.modelLoadSucceeded()
        XCTAssertTrue(status.modelReady)
        XCTAssertFalse(status.modelLoading)
    }

    func testHotkeyFailureIsReportedOncePerMessage() {
        var status = AppStatus()
        XCTAssertTrue(status.hotkeyFailed("a"))
        XCTAssertFalse(status.hotkeyFailed("a"))
        XCTAssertTrue(status.hotkeyFailed("b"))
        XCTAssertFalse(status.hotkeyRunning)
        status.hotkeyStarted()
        XCTAssertTrue(status.hotkeyRunning)
        XCTAssertNil(status.hotkeyError)
        status.hotkeyStopped()
        XCTAssertFalse(status.hotkeyRunning)
        XCTAssertTrue(status.hotkeyFailed("b"))  // reset by the successful start
    }
}
