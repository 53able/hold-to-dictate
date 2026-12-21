import Foundation

/// Which Whisper model recognizes speech. Chosen from the menu and persisted; a change applies
/// from the next launch because the model is loaded once at startup.
public enum SpeechModel: String, CaseIterable, Sendable {
    /// `openai_whisper-small`: the default, lowest latency.
    case standard
    /// `large-v3-turbo` (632 MB): fewer recognition errors, about twice the recognition time.
    case accurate

    public var whisperKitName: String {
        switch self {
        case .standard: return "openai_whisper-small"
        case .accurate: return "openai_whisper-large-v3-v20240930_turbo_632MB"
        }
    }

    public var menuTitle: String {
        switch self {
        case .standard: return "標準（small・高速・既定）"
        case .accurate: return "高精度（large-v3-turbo・認識時間 約2倍・初回に約630MB取得）"
        }
    }

    static let defaultsKey = "speechModel"

    public static func load(from defaults: UserDefaults = .standard) -> SpeechModel {
        defaults.string(forKey: defaultsKey).flatMap(SpeechModel.init(rawValue:)) ?? .standard
    }

    public func save(to defaults: UserDefaults = .standard) { defaults.set(rawValue, forKey: Self.defaultsKey) }
}
