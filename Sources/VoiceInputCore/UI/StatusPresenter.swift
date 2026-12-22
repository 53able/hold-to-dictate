import DictationCore

enum StatusIcon: Equatable { case idle, recording, processing }

/// What the menu bar shows: the status-item icon, its tint, and the status line text.
struct StatusViewModel: Equatable {
    enum Tint: Equatable { case recording, none }
    let icon: StatusIcon
    let tint: Tint
    let text: String
}

enum StatusPresenter {
    /// `loadingHint` is appended while the model loads, e.g. a warning that the first load is slow.
    static func present(state: DictationState, status: AppStatus, loadingHint: String? = nil) -> StatusViewModel {
        switch state {
        case .recording:
            return StatusViewModel(icon: .recording, tint: .recording, text: "状態: 録音中")
        case .processing:
            return StatusViewModel(icon: .processing, tint: .none, text: "状態: 処理中")
        case .idle:
            let text: String
            if let modelError = status.modelError {
                text = "状態: モデル読み込み失敗 (\(modelError))"
            } else if !status.modelReady {
                text = "状態: モデル読み込み中" + (loadingHint.map { " (\($0))" } ?? "")
            } else if !status.hotkeyRunning {
                text = "状態: ホットキー待機中 (権限を許可してください)"
            } else {
                text = "状態: 待機中 (Option+Space で録音)"
            }
            return StatusViewModel(icon: .idle, tint: .none, text: text)
        }
    }
}
