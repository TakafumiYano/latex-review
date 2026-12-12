# 受取側のCodex向けセットアップ手順

対象: LaTeX レビュー 0.3.2 / Apple silicon / macOS用。2026年12月12日作成。

この手順は、ユーザーがこのアプリのセットアップを依頼した場合に実行する作業手順です。ユーザーのMacを実際に確認して進めてください。配布者のMacのパス・ログイン状態・開発環境は前提にしません。

## 完了させること

1. アプリを受取側のMacに配置する。
2. アプリから使えるCodex CLIとLaTeXコンパイラを用意する。
3. ユーザー自身のCodexログインを確認する。
4. テスト用サンプルを開き、PDFを生成する。
5. アプリ経由のコメント1件で原稿を修正し、再生成されたPDFを確認する。

説明だけで終了せず、利用できるツールで実行してください。既に満たされている項目は再インストールせずに確認だけで進めます。本人のログイン・パスワード入力・macOSの許可などが必要な場合だけ、具体的な操作をユーザーに案内します。実行環境の承認要求には従い、認証情報をチャットに貼らせたり認証ファイルを表示したりしないでください。

## 1. 配布物とMacを確認する

このファイルと同じフォルダに、次のファイルがあります。

- `LaTeX Review.app`: アプリ本体。Node.js・バックエンド・日本語サンプルを含む。
- `はじめに.txt`: ユーザー向け案内。
- `Codexへの依頼文.txt`: この作業の依頼文。

作業フォルダを確認し、配布フォルダとアプリの絶対パスを確定してください。別の場所から開始した場合は、ユーザーが指定した展開先を使います。

```sh
pwd -P
sw_vers -productVersion
uname -m
sysctl -n hw.optional.arm64
```

アプリはarm64専用、最低OS指定はmacOS 13.5です。Intel Macやそれ以前のOSでは、この配布物でのセットアップを完了できません。Rosetta内で `uname -m` がx86_64でも、`hw.optional.arm64` が1ならApple siliconです。最低OS指定は、各OS版での実機検証済みという意味ではありません。

以下では `LATEX_REVIEW_PACKAGE` を展開フォルダ、`LATEX_REVIEW_APP` を配置先アプリの絶対パスとして使います。空白を含むため、シェルでは必ず引用します。既存の `HOME` や `CODEX_HOME` は書き換えません。

```sh
# 展開した配布フォルダをカレントディレクトリにして実行する。
LATEX_REVIEW_PACKAGE="$(pwd -P)"
codesign --verify --deep --strict "$LATEX_REVIEW_PACKAGE/LaTeX Review.app"
```

署名検証が失敗したら、その結果を報告し、正常なZIPの再取得を案内します。このアプリはアドホック署名で、AppleのDeveloper ID署名・公証はありません。アプリ内のファイル変更や再署名で検査を通す対応はしないでください。

## 2. アプリを配置する

まず `/Applications/LaTeX Review.app` と `~/Applications/LaTeX Review.app` を確認します。既存の同じ版が正常なら再利用できます。新規の場合は、管理者権限を必要としない `~/Applications/LaTeX Review.app` を標準の配置先にします。

```sh
# 配置先が存在しないことを確認した新規インストールの場合のみ。
LATEX_REVIEW_APP="$HOME/Applications/LaTeX Review.app"
mkdir -p "$HOME/Applications"
test ! -e "$LATEX_REVIEW_APP" && ditto "$LATEX_REVIEW_PACKAGE/LaTeX Review.app" "$LATEX_REVIEW_APP"
codesign --verify --deep --strict "$LATEX_REVIEW_APP"
```

既存版を置き換える場合は、実行中の処理と未保存コメントがないことを確認して通常終了し、旧アプリを別名で保存してから置き換えます。状態を確認できないときは、保存と終了だけをユーザーに依頼してください。処理中のアプリを強制終了しません。

`~/Library/Application Support/LaTeX Review` と、各原稿内の `.latex-review` はユーザーデータです。再インストールのために削除しないでください。

## 3. Codex CLIとLaTeX環境を用意する

既存の実行ファイル、版、利用できるオプションを先に確認します。Codexデスクトップを使用できることだけでは、このアプリが呼び出すCLIの存在・ログイン状態は確定しません。

```sh
command -v codex
command -v tectonic
command -v latexmk
command -v brew
```

このアプリは起動時に次の順序で実行ファイルを探します。通常のターミナルのPATHと異なることがあります。

1. アプリ内の `Contents/Resources/runtime`（Node.jsを同梱）。
2. `/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS`。
3. ユーザーの `~/.cache/codex-runtimes/codex-primary-runtime/dependencies` 内の実行ファイル。
4. `/Library/TeX/texbin`、`/opt/homebrew/bin`、`/usr/local/bin`、`~/.local/bin`。
5. アプリ起動時に引き継いだPATH。

存在する候補からアプリが実際に使うCLIを特定し、その絶対パスで `--version`、`exec --help`、`login status` を確認します。`exec` の `--json`、`--ephemeral`、`--skip-git-repo-check`、`--sandbox workspace-write`、`--image` を使えることが必要です。Homebrewの新しいCLIより、既存ChatGPT内のCLIが先に選ばれる場合もあります。

不足していてHomebrewが利用できる場合は、必要なものだけ導入します。

```sh
brew install --cask codex
brew install tectonic
```

Homebrewがない場合は、[Homebrew公式案内](https://brew.sh/)と、[Codex CLI公式案内](https://learn.chatgpt.com/docs/codex/cli)、[Tectonic公式案内](https://tectonic-typesetting.github.io/book/latest/installation/)を確認して、受取側の環境に合う方法で導入してください。Homebrew自体の導入に必要な本人操作があれば案内します。無関係なパッケージの一括更新は不要です。

仮想環境や独自パスにだけCLIがある場合は、実行に必要な環境も確認し、`~/.local/bin` に衝突しないリンクや最小限のラッパーを置く方法を検討できます。既存ファイルを上書きせず、単にターミナルのaliasを追加するだけで完了としないでください。アプリ内のコードは変更しません。

このサンプルではTectonicを推奨します。既存TeX Liveを使うなら、`fontspec`・`xeCJK`・Harano Aji・TeX Gyreを利用できるXeLaTeX設定が必要です。Tectonicがなく既存latexmkを使う場合は、後述するテスト用サンプルのコピー内だけに `.latexmkrc` を置き、例えば `$pdf_mode = 5;` としてXeLaTeXを選べます。設定値は [latexmkの公式マニュアル](https://tug.ctan.org/support/latexmk/latexmk.pdf#page=48)に記載されています。ユーザー全体のlatexmk設定は変更しません。

実行ファイルの検出結果はバックエンド起動時に決まります。導入・修正した後はアプリを通常終了して開き直してください。

## 4. ユーザー自身のCodexログインを確認する

アプリが使うCLIの絶対パスで `login status` を実行します。未ログインなら、そのCLIで `login` を開始し、ブラウザ等の認証画面をユーザー本人に完了してもらいます。CLIの版によって手順が異なる場合は `login --help` と公式案内を確認してください。

ログイン済みなら再認証は不要です。受取側のアカウントを利用し、配布者の認証情報や利用枠を引き継ぐ想定にしません。既存のモデル・プロバイダー・Codex設定を無断で初期化しないでください。

## 5. 起動し、テスト専用サンプルでPDFを作る

```sh
open "$LATEX_REVIEW_APP"
```

未公証アプリの起動をmacOSが止めた場合、配布元を信頼して利用する意思があるユーザーに、[Appleの公式手順](https://support.apple.com/ja-jp/102445)に沿って「システム設定」→「プライバシーとセキュリティ」→「このまま開く」を操作してもらいます。Gatekeeper全体の無効化や一括した隔離属性の削除は行いません。

原稿フォルダへのアクセス許可も本人に操作してもらいます。起動待ちは最大120秒です。エラーが残った場合は許可への対応後、「再接続」で再試行します。

実原稿ではなく、新しいテスト用フォルダを作り、アプリの `Contents/Resources/backend/examples/demo` をそこへ丸ごとコピーします。例えば `~/Documents/LaTeX Review Setup Test-<日時>` を使います。既存テストフォルダは再利用・上書きせず、アプリ同梱サンプル自体も変更しません。

アプリの「原稿を開く」から、そのコピーの `main.tex` を開きます。Tectonicがある場合は「…」→「コンパイル方法」→「Tectonic」を明示して「PDFを更新」を実行します。「自動選択」はlatexmkを優先するため、Tectonicも入れただけではサンプルが正しく組版されないことがあります。

初回はTeXパッケージを取得するため、数分かかる場合があります。コンパイル完了、PDFの表示、日本語や数式が読めることを確認します。

## 6. コメントから実際のCodex改稿を1回確認する

作業対象が手順5で作ったテスト用コピーであることを確認します。改稿前の原稿とPDFの状態をテスト用フォルダの外に記録します。

GUIを操作できる場合は、最初の節「逆問題とは」の本文を選び、次のテストコメントを保存します。

> 「逆問題とは」の説明に、天気の観測から大気の状態を推定する例を、初心者向けの日本語で一文だけ追加してください。他の節や数式は変えないでください。

そのコメントだけを選び「選択したコメントをCodexへ」を実行します。完了まで待ち、次を確認します。

- コメントへの対応説明が表示される。
- コピーした原稿に指定の一文が追加される。
- 再コンパイルされたPDFに同じ変更が現れる。
- 既存の日本語・数式と、別のユーザー原稿が保たれる。

これはユーザー自身のCodex利用枠を使う短いテストです。セットアップ担当のCodexが直接原稿を書き換えただけでは、アプリとの連携確認にはなりません。成功したテストを繰り返す必要はありません。

### GUI操作が使えない場合

できる範囲の設定を完了し、ユーザーに上記の最小限の画面操作を案内してください。必要に応じてアプリのローカルAPIで連携を確認できますが、APIでの成功とGUI操作の成功は区別して報告します。

APIを使う場合は、配置したアプリのPID、その子である `native-launcher.mjs` プロセス、当該子プロセスが待ち受ける `127.0.0.1` のポートを調べます。固定のポート番号は使いません。別アプリのサービスへ接続しないでください。

GET `/api/state` の `project`、`job`、`environment` を読み、既存ジョブが実行中なら完了を待ちます。POSTは `Content-Type: application/json` と適切にエンコードしたJSONを使います。

| 順序 | 操作 | 内容 |
| --- | --- | --- |
| 1 | POST `/api/project` | `root` に新しいテスト用フォルダの絶対パス、`mainFile` に `main.tex`、`engine` に `tectonic`（または準備した `latexmk`）を指定 |
| 2 | GET `/api/state` | `project.root` がテスト用フォルダと一致することを確認 |
| 3 | POST `/api/build` | `{}` を送り、GET `/api/state` で `job.status` が `completed` になるまで待つ |
| 4 | POST `/api/comments` | `text` に上記コメント、`anchor` に `{"kind":"document"}` を指定し、追加されたコメントIDを取得 |
| 5 | POST `/api/revise` | `{"commentIds":["追加されたID"]}` を送る |
| 6 | GET `/api/state` | 完了を待ち、新しい `project.pdfBuildId`、`pdfStale == false`、コメントの対応結果を確認 |
| 7 | GET `project.pdfUrl` | 返された相対URLで更新PDFを取得し、原稿差分とPDFの内容を確認 |

書き込み操作の前に対象がテスト用フォルダのままであることを再確認してください。APIによる文書全体コメントは、PDF上の文字選択の検証にはなりません。APIだけを確認した場合は、アプリ画面のPDF表示・文字選択が未確認であると報告します。

完了待ちでは数秒間隔で状態を確認し、`job.status` が `failed` または `cancelled` になったら待機を止めて理由を確認します。処理が進まないまま無期限に待ちません。バックエンドの上限は1回のコンパイル300秒、Codex実行900秒で、改稿後のコンパイルは別に行います。通信エラーや上限を超える停滞は、状態とログを確認してユーザーへ報告します。

## 7. テスト用コピーでGit管理を確認する

`git --version` を確認します。Gitがない場合は、Macの既存の開発環境やXcode Command Line Tools等を確認し、不足分だけ用意します。システムのインストール画面で本人操作が必要なら案内してください。

アプリの「Git」を開き、テスト原稿のルートが表示されることを確認します。既存の `git config user.name` と `git config user.email` を確認し、本人の作者情報を使います。不明なら質問し、配布者の名前・メールを流用しません。設定はテスト原稿のローカル設定に保存し、グローバル設定は変更しません。

「Git管理を開始」後、原稿・図・文献と `.gitignore` を選び、初回コミットを作ります。「ブランチ」で `codex/setup-test` を作成し、切替後のPDF再生成を確認します。履歴にコミットがあり、コメントと一時ビルドが管理対象から外れていることを確かめます。既に別のGitリポジトリ内にあるテストフォルダは、独立した新しい場所にコピーして試してください。

GitHubへの接続、push/pullやマージはこの版のアプリにはありません。このテストではリモートを設定せず、テスト専用コピー以外のGit状態を変更しません。

## 8. 結果をユーザーに伝える

最後に以下を簡潔に報告します。

- 配置したアプリの絶対パスとバージョン。
- 導入または再利用したCLI・コンパイラの場所と版。
- ログイン、PDF生成、コメント保存、実Codex改稿、更新PDFの確認結果。
- テスト用原稿フォルダの場所。
- 未確認の項目や、本人操作が残っている場合はその具体的な手順。

セットアップ結果を「完了」「失敗」「未確認」で区別し、GUIを確認できていないのに全操作確認済みと書かないでください。既存原稿・保存済みコメント・設定を保持したまま、アプリを利用できる状態で渡してください。Gitの確認結果も報告します。GitHubへの送信やリモート設定は行いません。

## 不具合の診断情報

0.3.2では「ヘルプ」→「診断情報を書き出す…」から、操作履歴・処理結果・ビルド情報・対応するmacOSクラッシュ情報を確認し、診断ZIPを保存できます。処理サービスが起動しない場合も、アプリ本体のこの画面は利用できます。

セットアップに失敗した場合は、行った操作と実際の結果を整理し、診断ZIPを調査に使えます。利用者が共有する内容を確認できるようにし、ユーザーから共有を依頼されていないファイルを外部へ送信しないでください。原稿・PDF・コメント本文・認証情報を診断ZIPへ追加しません。再現文書が必要なら、共有可能なテスト用サンプルを別に準備します。診断のためにアプリを意図的にクラッシュさせる必要はありません。

通常の診断履歴は `~/Library/Application Support/LaTeX Review/Diagnostics/` に最大7日・合計20MBを目安に保存します。前回の正常終了が確認できないという案内は、強制終了・電源断でも出るため、クラッシュの確定情報とは区別してください。認証ファイル、環境変数、Codexの生ログを丸ごと採取する方法には置き換えないでください。
