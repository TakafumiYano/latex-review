# LaTeXレビュー — Macネイティブ版

SwiftUIとAppKitで画面を構成し、PDFKitでPDF表示と選択を扱います。ブラウザを起動せず、MacのアプリとしてLaTeX原稿へのコメント、Codexへの修正依頼、更新PDFの確認を行います。

## ビルド

XcodeまたはSwiftコンパイラを含む開発環境が必要です。プロジェクトのルートで実行します。

```sh
bash native/build-app.sh
```

出力先は `dist/LaTeX Review.app` です。ビルドしたMacのアーキテクチャを選び、同梱Nodeの要件に合わせてmacOS 13.5以降を対象にします。別のNodeを指定した場合は、その実行ファイルの最低OS要件も確認してアプリの要件に反映します。コンパイルと署名が成功した後で完成品を置き換えるため、途中で失敗しても以前のアプリは残ります。

Node.jsは、Codexのローカル実行環境、ChatGPTアプリ、PATHの順に探して同梱します。任意の単体実行可能ファイルを指定する場合は `LATEX_REVIEW_NODE=/絶対パス/node` を設定してください。システム以外の動的ライブラリに依存するNodeは、単独では動かないためビルド時に検出して停止します。

`LATEX_REVIEW_DIST_DIR` で出力フォルダを変更できます。ビルドスクリプトはApplicationsフォルダへのインストールを行いません。

Git機能版を既存版と並べて試す場合は次を使います。

```sh
LATEX_REVIEW_VARIANT=git-preview LATEX_REVIEW_DIST_DIR="$PWD/dist/git-preview" bash native/build-app.sh
```

`LaTeX Review Git.app` を作り、別のbundle IDと `~/Library/Application Support/LaTeX Review Git/` を使います。既存アプリの設定・サンプルとは分離されます。文書を開くとその文書内の `.latex-review` は共用になるため、同じ原稿を複数のアプリから同時に編集しないでください。

## 同梱内容と保存先

- SwiftUI / PDFKitのネイティブ実行ファイル
- Node.jsランタイム
- 原稿編集とコンパイルを扱うローカル処理サービス
- 日本語のサンプルLaTeX原稿

ブラウザ版の画面、PDF.js、node_modules、既存コメントやユーザー設定は同梱しません。アプリの処理サービスはループバック接続を使います。App Transport SecurityのHTTP例外はローカル接続に限定しています。

サンプル原稿は書き込み可能なアプリ用フォルダへコピーして利用します。実際の文書のコメントとコンパイル情報は、その文書フォルダ内の `.latex-review` に保存されます。「Git」画面で有効にした原稿は `.git` に履歴を保存します。コメントと一時ビルドはGit管理対象に含めません。

## 実行に必要なもの

Codex CLIとログイン済みの利用環境、およびTectonicまたはTeX Liveのlatexmkが必要です。これらの認証情報やコンパイラはアプリへコピーしません。TectonicはXeTeX系のため、LuaLaTeX専用文書を扱う場合はTeX Liveと適切なlatexmk設定を用意してください。

このビルドは手元のMac向けのアドホック署名です。Developer ID署名や公証を行った配布版ではありません。

起動時にmacOSのフォルダへのアクセス確認が表示された場合は、原稿フォルダへのアクセスを許可してください。処理サービスの起動は最大120秒待ちます。失敗した場合は画面上部に理由を表示し、「再接続」で再試行できます。表示を閉じた後もステータスバーから再接続できます。同じ原稿への再接続では、保存済みコメントと編集中のコメントを保持します。

## 画像・長文のサンプルを開く

Macアプリで `⌘O` を押し、開発フォルダ内のメイン原稿を選びます。

- `examples/image-review/main.tex`: 外部PNG画像と日本語キャプションを含む1ページの文書。
- `examples/research-review/main.tex`: 「逆問題と計測・画像再構成の技術概観」を題材にした、30ページ・外部PNG 26点・参考文献25件の文書。

原稿を開くと、必要に応じてPDFを生成します。長文サンプルはXeTeX系の日本語組版を使うため、「…」→「コンパイル方法」で「自動選択」または「Tectonic」を選びます。図は生成済みで、閲覧・コンパイルにPythonは不要です。

長文では目次からページを移動し、本文を選択してコメントしたり、「範囲を囲む」で図に指示したりできます。原本を残す場合は `research-review` フォルダ全体をコピーして試してください。元の `.tex` と `sections/`、`images/`、`references.tex` をそろえて開く必要があります。図の生成条件・限界は `notes.json`、参照資料は `sources.json` にあります。

画像・長文サンプルはアプリへ同梱していません。「サンプル原稿を開く」メニューが開くのは、短い日本語サンプルの編集可能コピーです。

## 原稿一式のZIP共有

ツールバーの共有ボタン、または「ファイル」→「原稿一式をZIPに書き出す…」（`⌘⇧E`）から書き出せます。PDFがない場合や原稿が更新されている場合は、先にコンパイルします。同梱するファイルを確認・選択し、「保存先を選ぶ…」でZIPを保存します。保存ダイアログをキャンセルすると確認画面へ戻ります。

ZIPの `source/` は選択した原稿・図・文献等、`preview/` は最新の組版済みPDF、`README.txt` はメイン原稿と組版コマンドの説明です。プロジェクト内の相対配置を保持します。アプリ内コメント・切り抜き画像・処理ログ・一時ビルドは共有しません。原稿中の `%` コメントは原稿の一部としてそのまま渡ります。

Gitの `.git` もZIP対象外です。Git画面の「共同編集の使い方」、または「ヘルプ」→「共同編集の使い方…」から、原稿の共有設定とブランチでの共同編集手順を確認できます。説明はアプリ内に保存され、原稿の状態にかかわらず別ウィンドウで参照できます。本文の閲覧にインターネット接続は不要です。GitHubへの送受信とマージはGitHub Desktop・GitHubで行います。

参照関係の完全な自動解析ではないため、不要な候補を外し、必要な補助ファイルを選んでください。外部ファイルとシンボリックリンク先、システムフォントやTeX環境は同梱されません。確認後にファイルやPDFが変わった場合は再確認が必要です。上限は候補とPDFの合計256MiB、候補5,000ファイルです。ZIP生成はNode標準ライブラリで行い、日本語ファイル名をUTF-8で記録します。

## 使用しているソフトウェア

Node.jsのライセンスはMITで、組み込まれた各コンポーネントにもそれぞれの条件があります。`Contents/Resources/runtime/NODE-LICENSE.txt` にライセンスを同梱します。[Node.js v24.22.3のライセンス](https://github.com/nodejs/node/blob/v24.22.3/LICENSE)を参照してください。

アイコンは `make-icon.swift` によりAppKitの図形描画から生成します。

## 検証

このMacでは、ネイティブ画面のPDFKit選択とAppKitの選択完了イベントからコメントを保存し、実際のCodexによる原稿修正、再コンパイル、更新されたPDFKit文書の本文確認まで通しました。座標の往復変換、範囲のPNG化、終了後に処理サービスが残らないことも確認済みです。結果は開発フォルダの `test-output/native-smoke/native-report.json`、実ウィンドウの表示確認は `test-output/native-window.png` にあります。

バックエンドの自動テストはプロジェクトのルートで実行します。Gitの検証は一時ディレクトリに実リポジトリを作り、実際のコミット、選択したファイルだけの記録、古い確認内容の拒否、ブランチ切替とPDFの更新を検査します。

```sh
node --test tests/*.test.mjs
```

ネイティブのテストには次のものがあります。テスト用コードは配布アプリへ含めません。

| ソース | 主な検査対象 |
| --- | --- |
| `native/Tests/GitProjectSmoke.swift` | 画像入り原稿のGit初期化・コミット・日本語差分、ブランチ切替と実PDF再生成、過去版の復元、未保存コメントの保護 |
| `native/Tests/NativeSmoke.swift` | 日本語の文字選択、コメント保存、実Codex修正、更新PDF |
| `native/Tests/ImageProjectSmoke.swift` | 外部画像の範囲選択、PNG添付、キャプション修正、本文・元画像の保持 |
| `native/Tests/LongDocumentSmoke.swift` | 30ページの表示・移動・リンク、別々の原稿に対応する本文/図コメント、修正と再コンパイル、PNGの保持、位置の選び直し |
| `native/Tests/ProjectExportSmoke.swift` | PDFの自動生成、同梱ファイルの選択、保存ダイアログのキャンセル、ZIP保存、原稿とコメントの保持 |
| `native/Tests/PDFSelectionRegression.swift` | 古いPDFの選択・ページ参照の拒否、更新直後の選択、日本語本文・画像選択、50回のPDF差し替え |
| `native/Tests/ErrorRecoverySmoke.swift` | エラー表示を60回開閉、30ページPDFと状態更新・ZIPシートとの併用、未保存コメントの保持（AX操作は `ErrorDismissHelper.swift`） |
| `native/Tests/BackendLifecycleRegression.swift` | 起動待ち、タイムアウト後の再起動、停止によるキャンセル、前回起動のタイマー遮断、異常終了通知 |
| `native/Tests/BackendReconnectSmoke.swift` | 実サービスの停止と再接続、原稿・PDF・保存済みコメント・未保存コメントの保持 |

0.2.1では、PDF更新前のページを `PDFDocument.index(for:)` に渡した際の `NSNotFound + 1` によるクラッシュを、ページ所属の検査と古い選択の破棄で修正しました。また、SwiftUIのモーダルエラー表示で起きたウィンドウ制約の再計算ループを避けるため、エラーを通常画面内の閉じられるパネルへ変更しました。どちらも旧版の隔離テストで再現し、修正版を同じ条件で検証しています。

Git機能のネイティブ検証は、上記の `git-preview` をビルド後、`bash native/Tests/run-git-smoke.sh` で実行できます。別の出力先を使う場合は、第一引数にアプリ、第二引数に未使用の結果フォルダを指定します。システムの一時ディレクトリに原稿をコピーし、実Git・TeXとアプリの本番モデルを使います。SwiftUIの画面とスクリーンショットを確認しますが、操作呼び出しはモデル経由です。Codexは呼び出しません。結果は `test-output/git-native-*/git-project-report.json` に保存します。

改稿の統合テストは実際のCodexを呼び出して指定した原稿を書き換えます。ZIP共有のテストはCodexを呼び出しません。実行にはTeXコンパイラ、テスト専用のアプリバンドルと原稿コピーを使います。アプリバンドルには通常のビルドと同じResourcesを置き、`Sources/App.swift` の代わりに対象のテストソースをエントリポイントとしてコンパイルします。

長文テストに必要な環境変数は次のとおりです。

| 変数 | 指定するもの |
| --- | --- |
| `LATEX_REVIEW_SUPPORT_DIR` | 通常のApplication Supportとは異なる未使用のテスト用フォルダ |
| `LATEX_REVIEW_TEST_OUTPUT` | 結果JSONとスクリーンショットの出力フォルダ |
| `LATEX_REVIEW_LONG_PROJECT` | 編集対象の長文プロジェクトフォルダ |
| `LATEX_REVIEW_LONG_MANIFEST` | 対象ページ、本文の置換前後、図のPDF座標、キャプションの置換前後を定義したJSON |

manifestは原稿と現在のPDFに一致させます。以前のテストで書き換えた原稿を再利用すると、置換前の文字列が存在せず検査に失敗します。

長文テストの結果は出力先の `long-document-report.json` で確認します。`status` が全体の成否、個々の `nativeGestureVerified` がネイティブイベントによる選択の検証結果です。直接ハンドラを呼ぶ代替経路は、実マウス操作の確認と区別して記録します。時間の記録は1回のローカル実行の観測値で、性能比較のベンチマークではありません。
