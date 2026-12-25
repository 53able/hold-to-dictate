<img src="Resources/AppIcon.png" width="64" height="64" alt="HoldToDictate のアプリアイコン">

# hold-to-dictate

Option+Space を押している間だけ録音し、認識・整形したテキストをフォーカス中のアプリへ貼り付ける macOS メニューバー常駐アプリ。音声認識は WhisperKit または Apple SpeechAnalyzer によるローカル処理で、音声は外部へ送信しない。

## 要件

- macOS 14 以上
- Xcode（Swift 6 ツールチェーン。`swift-tools-version: 6.0`）。ソースからビルドする場合のみ。ビルド済みアプリには不要
- 次の 3 つの権限
  - マイク
  - アクセシビリティ（Cmd+V の送出）
  - 入力監視（グローバルホットキー）
- 初回起動時に WhisperKit のモデル（`openai_whisper-small`）をダウンロードする。ネットワークが必要。
- AI 整形は macOS 26 以上で Apple Foundation Models を使う（macOS 26 未満ではルール整形のみ）。整形が失敗・時間超過した場合は、ルール整形済みのテキストを使う。

## インストール（ビルド済みアプリ）

[Releases](https://github.com/53able/hold-to-dictate/releases) から最新の `HoldToDictate-<version>-macos.dmg` をダウンロードします。

```sh
shasum -a 256 -c HoldToDictate-<version>-macos.dmg.sha256   # 任意: 同じ Release の SHA-256 ファイルと照合
open HoldToDictate-<version>-macos.dmg                       # 開いたウィンドウで HoldToDictate.app を Applications へドラッグ
open /Applications/HoldToDictate.app
```

- 配布物はアドホック署名です。初回起動時に macOS が承認を求めた場合は、配布元を確認してから「プライバシーとセキュリティ」で承認します。
- 署名がバージョンごとに変わるため、更新のたびにマイク・アクセシビリティ・入力監視を再度許可する必要があります。
- Release には DMG と SHA-256 ファイルを添付します。アプリ内更新を有効にしたリリースには署名済みの更新情報も添付します。以前の `HoldToDictate-<version>-macos.zip` は添付しません。
- 動作確認は開発者の環境のみです（「既知の制限」を参照）。

## Apple SpeechAnalyzer（日本語・試験提供）

macOS 26 以上の対応環境では、メニューバーの「音声認識モデル」から「Apple SpeechAnalyzer」を選ぶと使えます。初回は日本語の認識データをダウンロードする場合があります。標準と高精度の設定は従来どおりです。

「先行処理（高速）」がオンのときは、録音中から音声を連続して認識し、キーを離すと全文を確定します。オフでは録音終了後にまとめて認識します。どちらも辞書と整形の設定が適用されます。長文の待ち時間を短くしたいときに向いていますが、同音異義語などの認識精度は音声によって変わります。

## ビルド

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

テストは `Tests/VoiceInputCoreTests`（`DictationCore` と `VoiceInputCore` を対象）。

| フォルダ | 役割 | 主な型 |
|---|---|---|
| `DictationCore/Domain` | 外部に依存しない純粋な値・規則 | `DictationState`、`AudioClip`、`CleanupMode`、`CleanupPolicy`、`SegmentPlanner`、`SpeechGate`、`TranscriptJoiner`、`CorrectionRules`、`DictionaryEntry`、`DictationMetric`、`HotkeyEvent`、`PermissionKind` |
| `DictationCore/Application` | 認識から貼り付けまでの流れ。外部とのやり取りは `Ports.swift` のプロトコル経由 | `DictationPipeline`、`IncrementalSegmenter`、`SegmentRunner`、`CorrectionUseCase`、`DictationSettings`、`DictionaryTranscriber` / `DictionaryCleaner`、ポート（`Transcriber`、`Cleaner`、`TextInserter`、`AudioRecording`、`MetricsSink`） |
| `VoiceInputCore/Adapters` | ポートの実装と OS・外部ライブラリとの接続 | `WhisperKitTranscriber`、`LocalCleaner`、`RuleCleaner`、`Recorder`、`PasteInserter`、`SecureInputGuard`、`HotkeyMonitor`、`PermissionManager`、`Metrics`、`UserDictionary` |
| `VoiceInputCore/UI` | メニューバーと起動処理。Adapters と Application を組み立てる | `VoiceInputApp`、`AppDelegate`、`MenuBarController`、`StatusPresenter`、`AppSettings`、`AppStatus` |

依存の向きは UI / Adapters → Application → Domain の一方向。内側の層（Domain / Application）は、Adapters の具象型や OS 固有の型（AppKit、WhisperKit など）を参照しない。次の 2 つで守る。

- コンパイラ: `DictationCore` ターゲットは依存を持たないため、WhisperKit や Adapters の型を参照するとビルドが通らない。
- `Scripts/check_architecture.py`: `Sources/DictationCore` の Domain / Application を走査し、禁止された `import`（AppKit、AVFoundation、WhisperKit、FoundationModels など）と、禁止シンボル（Adapters の具象型名、`UserDefaults`、`FileManager`、AppKit の型）の参照を検出する。既知の違反は `Scripts/architecture-allowlist.txt` に登録できる（登録した件数を超える違反と、該当しなくなった古いエントリは失敗扱い。現在は登録なし）。チェッカー自体の自己テストは `Scripts/test_check_architecture.py`。

CI（`.github/workflows/ci.yml`）はプルリクエストで `swift test`、チェッカーの自己テスト、アーキテクチャチェックを実行する。ローカルでは次のとおり。

```sh
swift test
env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --no-project python -I Scripts/test_check_architecture.py
env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --no-project python -I Scripts/check_architecture.py
```

## 使い方

1. 起動するとメニューバーに波形バーと入力カーソルのアイコンが出る（録音中は波形バーと赤いドットで、アイコン全体が赤）。メニューで 3 権限の状態（緑: 許可済み / 赤: 未許可）を確認し、赤い項目をクリックして許可する。
2. 「モデル読み込み中」が消えるまで待つ。
3. 入力したいアプリにフォーカスを置き、Option+Space を押している間話し、離す。認識結果が貼り付けられる。
4. メニューの「整形」で「整形なし／フィラー整形（AI・既定）／文章整形」を切り替える（設定は保存される）。AI 整形は 1 回あたり約 0.7〜1.5 秒の待ちが増える（M1 Pro での実測）。遅延を優先する場合は「整形なし」を選ぶ。文章整形は nihongo-skeleton-writing の単語・文の向き・敬語の考え方を端末内 AI への指示に取り入れた実験的モード。整形が失敗・時間超過した場合は、ルール整形済み、またはそれも不可なら認識結果の原文を貼り付ける。
5. WhisperKit では、メニューの「先行処理（高速）」（既定オン、設定は保存される）が有効な間は、録音中に 0.6 秒以上の間（無音）を見つけるたびに、そこまでの区間を先に認識・整形しておく。離した後は最後の区間だけを処理するので、長めの発話ほど待ちが短くなる。間が 0.25 秒続いた時点で、その区間を仮に処理し始める（間が 0.6 秒に達する、または離すまで発話が続かなければその結果を使い、発話が再開すれば捨てる）。どれかの区間の認識に失敗した場合は、録音全体をまとめて処理し直す。オフにすると、離した後に全体をまとめて処理する従来の動作になる。
6. メニューの「Dock に表示」で Dock アイコンの表示を切り替える（既定は Dock に表示。設定は保存され、すぐ反映される）。更新後は Dock にアイコンが表示されるようになる。
7. メニューの「音声認識モデル」で認識モデルを選べる（設定は保存され、選んだ時点で切り替わる。新しいモデルの読み込み中は録音できない）。既定は標準（small）。「高精度（large-v3-turbo）」は認識の誤りが少ない代わりに、認識にかかる時間が約 2 倍になる。初回は約 630MB のダウンロードと、数分かかるモデルの初期化が必要で、その間は録音できない。合成音声 48 文での比較（開発者環境、M1 Pro）では、文字誤り率が 7.1% から 2.4% に下がり、認識時間の中央値が約 480ms から約 940ms に増えた。実マイクでの評価はしていない。
8. Secure Input 中など貼り付けできない場合は、テキストをクリップボードに残してメニューバーに通知を出す。

### 議事録

1. 入力したいエディタの本文にカーソルを置き、Control+Option+Return（メニューの「議事録設定」で変更可）を押して開始する。同じキーで停止する。
2. 文が確定するたびに、その入力欄のカーソル位置へ自動で入力する。「オーバーレイ」がオンのときは端末内 AI が文の完結を判定し、続きを待つと判定した文も、発話が約 3 秒途切れた時点で確定する。オフのときは、設定した無音時間で確定する。録音中のメニューバーには入力先が「→ アプリ名」と出る。
3. 別のアプリや別の入力欄にいる間、文字を選択している間、キー入力の直後は入力を保留し、「入力待ち n件」と出す。元の入力欄に戻ると、順番どおりにまとめて入力する。停止後も続くが、Mac がスリープするか入力先のアプリを終了すると自動入力は終わり、残りはアプリ内からコピーする。
4. 本文はアプリ内にも残る。メニューの「アプリ内議事録を確認…」で確認・コピーできる。手動でコピーした分は、二重にならないよう自動入力しない。
5. 「自動入力なし」と出たときは入力先を特定できていない。複数行の入力欄以外、アクセシビリティに対応していないアプリ、ターミナル（改行でコマンドが実行され得るため）が該当する。「反映未確認」は貼り付けを送ったが結果を確認できなかった状態で、二重入力を避けるため再送しない。
6. 録音中に出続ける ⚠ は、未認識の音声がある、発話検出を利用できない、エディタへの反映を確認できない、のいずれかを示す（通知の表示中も約 6 秒間出る）。内容はアイコンにポインタを重ねるか、メニューを開くと確認できる。

0.3 秒未満の録音は無視する（長押し入力の場合）。

## メトリクス

1 回の発話ごとに 1 行の JSON を `~/Library/Logs/VoiceInput/metrics.jsonl` に追記する（メニューの「メトリクスログを開く」で Finder に表示）。主なフィールド:

- `releaseToOutputMs`: キーを離してから Cmd+V を送るまで。自分の貼り付け後のクリップボード復元待ち（0.5 秒）は含まないが、直前の貼り付けの復元が終わっていなければその残り時間は含む。復元待ちを含めていた以前の版のログとは、`insertMs` とあわせて約 500ms の差がある
- `recordStopToTranscribedMs` / `cleanupMs` / `insertMs`: 段階別の所要時間。先行処理では、離した後に実際に待った時間だけを数える。
  - `recordStopToTranscribedMs`: 離してから全区間の認識が終わるまで。区間は 1 つずつ順に処理するため、前の区間の整形待ちも含む。離す前に終わっていれば 0 に近い。
  - `cleanupMs`: 離した時点と最後の認識完了の遅い方から、全区間の整形が終わるまで。整形オフでは出力しない。
- `segmentCount`: 結果を組み立てた区間数（1 は全体を 1 回で処理）。`precomputedSegments`: 離した時点で認識・整形まで終わっていた区間数

  - `empty`: 音声が検出されなかった（無音・雑音）。貼り付け成功率の分母には含めない。
- `cleanerUsed` / `cleanerFellBack`: 整形の使用有無と原文へのフォールバック有無

集計例（p50 / p95）:

```sh
jq -s '[.[].releaseToOutputMs] | sort | {p50: .[length*0.5|floor], p95: .[length*0.95|floor]}' \
  ~/Library/Logs/VoiceInput/metrics.jsonl
```

## 手動受け入れテスト

事前に 3 権限を許可し、モデル読み込みの完了を確認する。ログは `metrics.jsonl` を使う。

### 基準 1: 貼り付け成功率（日本語 20 発話で 95% 以上）

1. 対象アプリ（TextEdit・Slack・Chrome の入力欄・ターミナル・VS Code）を用意する。
2. 各アプリで日本語の短文を発話し、貼り付けられたかを目視する。合計 20 件以上行う。
3. `metrics.jsonl` の `outcome == "pasted"` の割合（`empty` を除く）を集計し、目視結果と一致することを確認する。

### 基準 2: 遅延（整形なし/あり別に p50 1.5 秒以下、p95 3 秒以下）

1. 整形をオフにして 20 発話し、`releaseToOutputMs` の p50 / p95 を計算する。
2. 整形をオンにして同じ手順を繰り返す。
3. 2 回分のログは別ファイルへ退避するなどして混ざらないようにする（`cleanerUsed` で判別も可）。

### 基準 3: クリップボード復元（100%）

1. クリップボードに既知の文字列（例: `CLIPBOARD-TEST`）をコピーする。
2. 発話して貼り付ける。
3. 貼り付け後にクリップボードの内容が `CLIPBOARD-TEST` に戻っていることを、別のアプリへ Cmd+V して確認する。これを複数回行う。

### 基準 6: 認識精度（文字誤り率 10% 以下）

1. 手書きの正解文 20 件を用意し、それぞれ読み上げる。
2. 貼り付け結果を整形オフで記録し、正解文との文字誤り率（編集距離 / 正解文字数）を計算する。
3. 平均が 10% を超える場合は、`Transcriber` protocol の別実装（クラウド STT など）への切り替えを検討する。

## 既知の制限

- 実マイク・実アプリでの動作確認は未実施。自動テスト（`swift test`）では、音声入力パイプライン、貼り付け時の保護、署名付き更新の検証を確認する。実マイクでの録音、イベントタップ、実アプリへの貼り付け、モデル推論の確認は手動受け入れテストを参照。
- WhisperKit の先行処理は 0.6 秒以上の間で区切り、区間ごとに認識・整形する。文の途中で長く間を置くと、そこに句点が入ったり、前後のつながりを踏まえた整形にならなかったりすることがある。気になる場合はメニューの「先行処理（高速）」をオフにする。
- 通知はメニューバーのタイトル表示とメニュー内の 1 行で行い、システム通知は使わない。
- ホットキーは Option+Space 固定。Fn 単体キーは未対応。
- 貼り付けはクリップボード経由（退避 → 書き込み → Cmd+V → 復元）。クリップボード履歴ツールには TransientType を付与して残らないようにしているが、ツール側の対応次第。
- 議事録の自動入力は、実アプリでは未確認。貼り付け後にカーソルの移動を確認できないアプリでは再送せず、停止後もアプリ内に本文を残す。未保存の文書を開始後に保存した場合や、入力のたびに入力欄が作り直されるアプリでは、入力待ちのままになることがある。文書情報のないアプリではウインドウのタイトルで文書や会話の切り替えを見分けるため、タイトルが変わると入力待ちになり、タイトルが同じ別文書は区別できない。
- Secure Input が有効な間は貼り付けできず、クリップボードに残すのみ。
- 初回はモデルのダウンロードと読み込みに時間がかかる。
- 配布物は ad-hoc 署名のみで、公証はしていない（「インストール」を参照）。

## 個人辞書

- メニューの「直前の入力を訂正…」で正しい表記に直すと、変えた部分が「誤→正」として登録され、以後の認識結果と整形結果に自動で適用される。
- 1 文字だけの訂正は前後の文字を足して 4 文字で登録する（「は→が」が全文に効かないようにするため）。変更が 60% を超える書き直しは学習しない。
- 保存先は `~/Library/Application Support/VoiceInput/dictionary.json`。手で編集でき、メニューを開くたびに読み直す。JSON が壊れている間は上書きしない。
- 辞書にはあなたが確認した断片だけが入る。認識本文は保存しない。

## リリース

`main` への push で GitHub Actions（`.github/workflows/release.yml`）が `swift test` を実行し、成功すると [semantic-release](https://semantic-release.org) が次のバージョンを決めて Release を作ります。Release にはビルド済みの `HoldToDictate-<version>-macos.dmg` と SHA-256 ファイルが添付されます。

コミットメッセージは Conventional Commits に従います。

| 接頭辞 | バージョン |
|---|---|
| `fix:`、`perf:` | patch |
| `feat:` | minor |
| `feat!:` または本文に `BREAKING CHANGE:` | major |
| `docs:`、`chore:`、`test:`、`refactor:` など | リリースしない |

配布物は ad-hoc 署名です（Apple Developer ID での署名・公証はしていません）。

- 配布物の起動手順と制限は「インストール」を参照してください。
- ローカルで配布物を作るには `env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --no-project python -I Scripts/package_release.py <version>` を実行します（`dist/` に出力）。

### アプリ内アップデート

最初の対応版を DMG から書き込み可能な Applications フォルダに配置します。初回起動時に macOS が承認を求めた場合は、配布元を確認したうえで利用者自身が承認します。その後は起動時と起動中の定期チェックのほか、メニューバーの「アップデートを確認…」から確認できます。「バージョンに更新して再起動」を選ぶとダウンロードを開始します。再起動後にマイクなどの権限が必要な場合は、メニューに従って再許可してください。

配布時は更新用 Ed25519 鍵の32バイトの公開鍵を Base64 で GitHub Actions の変数 `UPDATE_PUBLIC_KEY` に登録し、対応する32バイトの秘密鍵を Base64 でシークレット `UPDATE_PRIVATE_KEY` に登録します。公開鍵は配布アプリに組み込まれます。鍵を設定したリリースには署名済みの `update.json` が添付されます。両方の設定が空の場合は従来の DMG 配布になります。既存の対応版は組み込まれた公開鍵を使うため、鍵の変更や紛失時には新しい対応版を DMG から導入する必要があります。


## ライセンス

[MIT License](LICENSE)。依存ライブラリ（WhisperKit など）は、それぞれのライセンスに従う。
