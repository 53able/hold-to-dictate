# ビルドとアーキテクチャ

[README に戻る](../README.md)

## ビルド

- Xcode（Swift 6 ツールチェーン。`swift-tools-version: 6.0`）

ソースからのアプリのビルド、アーキテクチャチェック、配布物の作成には uv が必要です。リポジトリのルートで以下のコマンドを実行してください。uv は `.python-version` で指定した系列の Python を使い、未導入なら初回実行時にダウンロードします。`env -u` はこの実行に限り、シェルで有効になっている仮想環境や Conda 環境の指定を外します。

```sh
env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --no-project python -I Scripts/build_app.py
open build/HoldToDictate.app
```

署名: 既定ではキーチェーン内の最初の "Apple Development" 証明書を使う。`SIGN_IDENTITY` で上書きできる。証明書が無いと ad-hoc 署名になり、再ビルドのたびに macOS の権限（TCC）が外れる。権限を維持するには固定の "Apple Development" 証明書で署名すること。

開発用: `swift build` / `swift test`。

## 構成

`Package.swift` のターゲットは 3 つ。

| ターゲット | 中身 | 依存 |
|---|---|---|
| `DictationCore`（`Sources/DictationCore`） | Domain + Application | なし（WhisperKit・AppKit を使わない） |
| `VoiceInputCore`（`Sources/VoiceInputCore`） | Adapters + UI | `DictationCore`、WhisperKit |
| `HoldToDictate`（`Sources/HoldToDictate`） | 実行ファイル。`main.swift` のみ | `VoiceInputCore` |

テストは `Tests/VoiceInputCoreTests`（`DictationCore` と `VoiceInputCore` を対象）。テストは、壊れると利用者に実害が出る約束だけを対象にし、各テストに根拠の文書の節をコメントで示す。実装の内部状態や過去の個別不具合のためのテストは追加しない。

| フォルダ | 役割 | 主な型 |
|---|---|---|
| `DictationCore/Domain` | 外部に依存しない純粋な値・規則 | `DictationState`、`AudioClip`、`CleanupMode`、`CleanupPolicy`、`SegmentPlanner`、`SpeechGate`、`TranscriptJoiner`、`SentenceEnding`、`CorrectionRules`、`DictionaryEntry`、`DictationMetric`、`HotkeyEvent`、`PermissionKind`、議事録の音声区切り・回収の規則（`MinutesAudioAssembler`、`MinutesAudioCoverage`、`MinutesStationaryAmbience`、`MinutesRecoveryBudget`） |
| `DictationCore/Application` | 認識から貼り付けまでの流れ。外部とのやり取りは `Ports.swift` のプロトコル経由 | `DictationPipeline`、`IncrementalSegmenter`、`SegmentRunner`、`CorrectionUseCase`、`DictationSettings`、`DictionaryTranscriber` / `DictionaryCleaner`、ポート（`Transcriber`、`Cleaner`、`TextInserter`、`AudioRecording`、`MetricsSink`、`MinutesTimedTranscriber` / `MinutesStreamingTranscriber`） |
| `VoiceInputCore/Adapters` | ポートの実装と OS・外部ライブラリとの接続 | `WhisperKitTranscriber`、`LocalCleaner`、`RuleCleaner`、`Recorder`、`PasteInserter`、`SecureInputGuard`、`HotkeyMonitor`、`PermissionManager`、`Metrics`、`UserDictionary` |
| `VoiceInputCore/UI` | メニューバーと起動処理。Adapters と Application を組み立てる | `VoiceInputApp`、`AppDelegate`、`UpdateController`、`MinutesController`、`MinutesCoordinator`、`MenuBarController`、`StatusPresenter`、`AppSettings`、`AppStatus` |

依存の向きは UI / Adapters → Application → Domain の一方向。内側の層（Domain / Application）は、Adapters の具象型や OS 固有の型（AppKit、WhisperKit など）を参照しない。次の 2 つで守る。

- コンパイラ: `DictationCore` ターゲットは依存を持たないため、WhisperKit や Adapters の型を参照するとビルドが通らない。
- `Scripts/check_architecture.py`: `Sources/DictationCore` の Domain / Application を走査し、禁止された `import`（AppKit、AVFoundation、WhisperKit、FoundationModels など）と、禁止シンボル（Adapters の具象型名、`UserDefaults`、`FileManager`、AppKit の型）の参照を検出する。既知の違反は `Scripts/architecture-allowlist.txt` に登録できる（登録した件数を超える違反と、該当しなくなった古いエントリは失敗扱い。現在は登録なし）。チェッカー自体の自己テストは `Scripts/test_check_architecture.py`。

CI（`.github/workflows/ci.yml`）はプルリクエストで `swift test`、チェッカーの自己テスト、アーキテクチャチェックを実行する。ローカルでは次のとおり。

```sh
swift test
env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --no-project python -I Scripts/test_check_architecture.py
env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --no-project python -I Scripts/check_architecture.py
```
