# メトリクスと手動受け入れテスト

[README に戻る](../README.md)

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

## 議事録の初回入力を計測する

Apple SpeechAnalyzer と端末内 AI が使える環境で、同じモノラル 16 kHz の日本語音声を実時間で再生する。入力先はテスト内の模擬エディタで、ほかのアプリやクリップボードには書き込まない。

```sh
HTD_MEETING_AUDIO=/path/to/sample.wav HTD_MEETING_ENGINE=apple HTD_MEETING_EDITOR=1 \
  swift test --filter MeetingReplayTests/testRealtimeReplay
```

`meeting first draft` は最初の下書き、最初の `meeting editor insert` は入力処理を呼び出すまでの録音開始からの経過時間。実アプリの描画や貼り付けの所要時間は含まない。テストでは停止後に、模擬エディタが受け取った全文とアプリ内の確定文が一致することも確認する。`meeting layout` は本文の改行の数、空行の数、文末の句読点を2つ以上含む認識結果の数（無音モードでも数える）、最長行の文字数、分割できる文を2つ以上含む行の数、3文字以下の行の数。文間に間を置かない音声を使うと、認識結果の中の分割を確認できる。例: 句点を抜いた原稿を `say -v Kyoko -r 260 -o sample.wav --data-format=LEI16@16000 -f script.txt` で合成する。通常の音声入力用の `releaseToOutputMs` はこの計測には使わない。

`meeting stable to first insert` は最初の認識確定から初回入力まで、`meeting stop to last insert` は停止から最後の入力までの時間。比較には同じ音声と認識エンジンを使う。

認識結果を固定して端末内 AI の改行・空行・短い発話の統合を検証する場合は、次のテストを使う。

```sh
HTD_JAPANESE_LAYOUT_EVAL=1 swift test --filter JapaneseMinutesEvaluationTests/testContextualLayoutOnDevice
```

## 手動受け入れテスト

事前に 3 権限を許可し、モデル読み込みの完了を確認する。ログは `metrics.jsonl` を使う。

### 議事録の改行と段落

1. 端末内 AI が利用できる Mac でオーバーレイをオンにする。TextEdit の空の書類にカーソルを置き、議事録を開始する。
2. 「来週のリリースは金曜日を予定しています」と話し、3秒間を空けて「配布手順は前回と同じです」と同じ話題を続ける。間を置かず「次に予算について共有します」と別の話題に移る。配布手順の前には空行がなく、予算の前には空行が1つ入ることを確認する。
3. 「あ。よろしくお願いします」と短く区切って発話する。続けて「申請は今日までですか」と質問し、少し間を空けて「はい」と答える。「あ。」は同じ行に残り、独立した返答は別の行になることを確認する。
4. 最後の発話の直後に停止する。TextEdit とアプリ内議事録の本文が一致することを確認し、認識エンジン、入力の遅れ、期待と異なった区切りを記録する。無音モードでも同じ原稿を使い、設定した無音時間で改行と空行が入ることを確認する。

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
