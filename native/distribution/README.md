# 配布物に同梱する案内

LaTeX Review 0.6.5の配布ZIPに入れた案内の原本です。配布時は、この4ファイルをビルド済みの `LaTeX Review.app` と同じフォルダへコピーします。

- `はじめに.txt`: 利用者向けの導入案内。
- `Codexへの依頼文.txt`: 受取側のCodexへ貼り付ける依頼文。
- `CODEX_SETUP.md`: Codexが実行するセットアップ手順。
- `AGENTS.md.template`: 配布時に `AGENTS.md` という名前で配置する案内。ソースツリーでの作業指示としては使用しません。

0.6.5は、PDFコメント、Codex改稿、通常の文章の即保存と取り消し、未反映の記録、手動PDF更新、原稿ZIP書き出し、ローカルGit管理に対応します。GitHub送受信・マージ・共同コメント同期は未対応です。`git-preview` ビルドでは配布時にアプリ名を `LaTeX Review Git.app`、設定保存先を `LaTeX Review Git` に合わせて案内を置換します。

作成例（既存ZIPは上書きしません）:

```sh
python3 scripts/package-native.py 'dist/git-preview/LaTeX Review Git.app' 'output/app/LaTeX-Review-Git-0.6.5-AppleSilicon.zip'
```

日本語名をUTF-8で保存し、ZIPを展開したアプリの署名も検証します。Gitのソース履歴やユーザーの原稿は同梱しません。

アプリ内の「共同編集の使い方」に、GitHub Desktopを使う共有・レビューの手順も同梱しています。

0.3.2は「ヘルプ」→「診断情報を書き出す…」から操作履歴付きの診断ZIPを作成できます。記録は利用者のMac内に保存し、自動送信は行いません。配布ZIPには開発側のdSYM、ソースアーカイブ、利用者の診断履歴を同梱しません。
