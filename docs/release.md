# リリース手順

[README に戻る](../README.md)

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

- 配布物の起動手順と制限は[インストール](../README.md#インストール)を参照してください。
- ローカルで配布物を作るには `env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --no-project python -I Scripts/package_release.py <version>` を実行します（`dist/` に出力）。
- Release には DMG と SHA-256 ファイルを添付します。アプリ内更新を有効にしたリリースには署名済みの更新情報も添付します。以前の `HoldToDictate-<version>-macos.zip` は添付しません。

## アプリ内アップデートの配布設定

配布時は更新用 Ed25519 鍵の32バイトの公開鍵を Base64 で GitHub Actions の変数 `UPDATE_PUBLIC_KEY` に登録し、対応する32バイトの秘密鍵を Base64 でシークレット `UPDATE_PRIVATE_KEY` に登録します。公開鍵は配布アプリに組み込まれます。鍵を設定したリリースには署名済みの `update.json` が添付されます。両方の設定が空の場合は従来の DMG 配布になります。既存の対応版は組み込まれた公開鍵を使うため、鍵の変更や紛失時には新しい対応版を DMG から導入する必要があります。
