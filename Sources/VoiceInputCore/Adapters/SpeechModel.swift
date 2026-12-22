import DictationCore
import Foundation
#if compiler(>=6.2)
import Speech
#endif

/// Which model recognizes speech. Chosen from the menu and persisted; a change applies
/// from the next launch because the model is loaded once at startup.
public enum SpeechModel: String, CaseIterable, Sendable {
    /// `openai_whisper-small`: the default.
    case standard
    /// `large-v3-turbo` (632 MB): fewer recognition errors, about twice the recognition time.
    case accurate

    case apple

    static var availableModels: [SpeechModel] {
        #if compiler(>=6.2)
        if #available(macOS 26, *), SpeechTranscriber.isAvailable { return allCases }
        #endif
        return [.standard, .accurate]
    }

    public var whisperKitName: String? {
        switch self {
        case .apple: return nil
        case .standard: return "openai_whisper-small"
        case .accurate: return "openai_whisper-large-v3-v20240930_turbo_632MB"
        }
    }

    @MainActor func makeTranscriber() -> Transcriber {
        if let whisperKitName { return WhisperKitTranscriber(model: whisperKitName) }
        #if compiler(>=6.2)
        if #available(macOS 26, *) { return AppleSpeechTranscriber() }
        #endif
        return WhisperKitTranscriber()
    }

    /// Shown while this model loads. Only the high-accuracy model has a slow first load.
    var loadingHint: String? {
        self == .accurate ? "初回は数分かかります" : nil
    }

    public var menuTitle: String {
        switch self {
        case .apple: return "Apple SpeechAnalyzer（日本語・高速・試験提供）"
        case .standard: return "標準（small・高速・既定）"
        case .accurate: return "高精度（large-v3-turbo・認識時間 約2倍・初回に約630MB取得）"
        }
    }

    static let defaultsKey = "speechModel"

    public static func load(from defaults: UserDefaults = .standard) -> SpeechModel {
        guard let model = defaults.string(forKey: defaultsKey).flatMap(SpeechModel.init(rawValue:)),
              availableModels.contains(model) else { return .standard }
        return model
    }

    public func save(to defaults: UserDefaults = .standard) { defaults.set(rawValue, forKey: Self.defaultsKey) }
}
