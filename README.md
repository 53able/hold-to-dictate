<img src="Resources/AppIcon.png" width="64" height="64" alt="HoldToDictate のアプリアイコン">

# hold-to-dictate

Option+Space を押している間だけ録音し、認識・整形したテキストをフォーカス中のアプリへ貼り付ける macOS メニューバー常駐アプリ。音声認識は WhisperKit または Apple SpeechAnalyzer によるローカル処理で、音声は外部へ送信しない。

## インストール

macOS 14 以上が必要です。初回起動時には音声認識モデル（`openai_whisper-small`）をダウンロードするため、ネットワークに接続してください。

[Releases](https://github.com/53able/hold-to-dictate/releases) から最新の `HoldToDictate-<version>-macos.dmg` をダウンロードします。

```sh
shasum -a 256 -c HoldToDictate-<version>-macos.dmg.sha256   # 任意: 同じ Release の SHA-256 ファイルと照合
open HoldToDictate-<version>-macos.dmg                       # 開いたウィンドウで HoldToDictate.app を Applications へドラッグ
open /Applications/HoldToDictate.app
```

配布物はアドホック署名です。macOS が承認を求めた場合は、配布元を確認してから「プライバシーとセキュリティ」で承認してください。更新後はマイク・アクセシビリティ・入力監視を再度許可してください。

## 最初の音声入力

1. メニューバーのアイコンを開き、マイク・アクセシビリティ・入力監視を許可します。赤い項目をクリックすると許可に進めます。
2. 「モデル読み込み中」が消えるまで待ちます。
3. 入力したい欄にカーソルを置き、Option+Space を押している間に話します。キーを離すと認識結果が貼り付けられます。

0.3 秒未満の録音は無視する（長押し入力の場合）。
Secure Input 中など貼り付けできない場合は、テキストをクリップボードに残してメニューバーに通知を出す。

## ドキュメント

- [使い方と設定](docs/usage.md) — 認識モデル、整形、議事録、個人辞書、アプリ内アップデート、既知の制限
- [ビルドとアーキテクチャ](docs/development.md) — ソースからのビルド、ターゲット構成、CI
- [メトリクスと手動受け入れテスト](docs/testing.md) — ログの見方、遅延や認識精度の測り方
- [リリース手順](docs/release.md) — DMG の作成、バージョン管理、更新情報への署名

## ライセンス

[MIT License](LICENSE)。依存ライブラリ（WhisperKit など）は、それぞれのライセンスに従う。
