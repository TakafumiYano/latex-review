# 操作記録付き診断情報の使い方

この機能は端末内で動作します。原稿・PDF・コメント本文・選択文字列・画像・HTTP本文・認証情報・生の標準エラーは診断ZIPに含めず、自動送信もしません。操作履歴は機能単位の記録で、画面録画や完全な操作再生ではありません。

## 利用者が書き出す

1. アプリの「ヘルプ」→「診断情報を書き出す…」を開きます。前回の異常終了に関する案内からも開けます。
2. 表示された内容を確認し、「書き出す内容を確認しました」にチェックします。
3. 「診断ZIPを保存…」で保存し、開発者に共有します。確認画面の時点の内容が保存されます。

バックエンドが停止していても、診断画面と書き出しは利用できます。ZIPには現在のセッションと前回の未確認セッション、対応が確認できたOSクラッシュレポートの技術項目を収録します。元の `.ips` は変更しません。原稿がないと再現できない場合は、機密情報を除いた最小の再現用文書を別途用意してください。

通常は `~/Library/Application Support/LaTeX Review Git/Diagnostics/`（標準版は `LaTeX Review`）に保存します。保管期間は7日、全体の目安は20MB、各プロセスのログは循環保存します。強制終了・電源断・保存失敗では末尾のイベントが残らない場合があります。OSレポートがない未終了セッションは「クラッシュ確定」とは扱いません。

## 開発者が解析する

リポジトリ直下で実行します。Python標準ライブラリだけを使い、ネットワーク接続は不要です。

```sh
python3 scripts/analyze-diagnostics.py /path/to/LaTeX-Review-Diagnostics.zip \
  --output /path/to/diagnostics-analysis.txt
```

配布時のシンボル保管先がある場合は、関数名・ソース行の復元も実行できます。macOSとXcode Command Line Toolsの `xcrun dwarfdump` / `atos` が必要です。

```sh
python3 scripts/analyze-diagnostics.py /path/to/LaTeX-Review-Diagnostics.zip \
  --symbols output/symbols \
  --output /path/to/diagnostics-analysis.txt
```

`--json` を付けると機械処理向けJSONになります。解析結果には開発側のdSYMに記録されたローカルパスが出る場合があります。解析結果を利用者向けZIPへ自動で戻したり、外部へ送信したりはしません。

解析はZIPを展開せずに読みます。パストラバーサル、リンク、未知のファイル形式、過大なZIP・メンバー数・展開サイズを拒否します。ZIP内のスクリプトやアプリは実行しません。`README.txt` に利用者が追記した文章も解析プログラムには取り込みません。

確認する順序は次のとおりです。

1. セッションのアプリ版・ビルドUUID・ソースのコミットとハッシュを特定する。
2. `action_id` / `request_id` / `job_id` でアプリ、バックエンド、TeX・Codex・Gitのイベントを照合する。`elapsed_ms` とプロセス内の `seq` も確認する。
3. クラッシュスタックと直前の開始・完了・失敗イベントを比較する。最後の操作だけで原因と断定しない。
4. 最小の再現ケースを作り、修正と回帰テストを追加する。

アプリのクラッシュ、バックエンド停止、コンパイルエラー、Codexの時間切れ、Gitエラーは別の種類です。応答停止でも診断ZIPは有用ですが、停止中のスタックが必要なら別途サンプル取得を行います。

## 配布ビルドとシンボルの対応

`native/build-app.sh` は配布する実行ファイルと一致するdSYM、`build-info.json`、実際に使ったソースのスナップショットを、開発側の次の場所に保存します。

```text
output/symbols/<binary_uuid>/<archive_id>/
  build-info.json
  LaTeXReview
  LaTeXReview.dSYM/
  source/
```

このフォルダは開発側で保管し、友人に渡すアプリZIPには含めません。後から同じソースをビルドし直したdSYMで代用しないでください。未コミット変更があるビルドでも、ソースハッシュとスナップショットで実際の配布内容を特定できます。

解析プログラムは `binary_uuid`・`archive_id`・`source_sha256` のすべてが一致するアーカイブを選び、さらにdSYMのUUIDとCPU種別を検証してから `atos` を呼び出します。ASLRのロードアドレスと `imageOffset` から実行時アドレスを計算します。一致しない場合は `unmatched` と表示し、別ビルドの行番号を推測しません。元の技術的なフレーム情報は解析結果にも残します。

検証コマンド：

```sh
python3 -m unittest discover -s tests -p test_diagnostics_analyzer.py -v
node --test tests/diagnostics.test.mjs
```
