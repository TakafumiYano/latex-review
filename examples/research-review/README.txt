逆問題と計測・画像再構成の技術概観
2026年12月12日作成 / LaTeX Review 長文サンプル

構成
- main.tex: メイン原稿。日本語・Tufte形式、全30ページ。
- sections/: テーマごとの分割原稿28ファイル。
- references.tex: 注釈付き参考文献25件。
- images/: 本資料用に作成した26点のPNG図版。
- make_figures.py / notes.json: 図の生成コードと計算条件・制限。
- sources.json: 使用資料の書誌情報・URL。
- root_sources.json / research_sources.json / make_references.py: 文献一覧の生成用データとコード。

開き方
MacのLaTeX Reviewで「開く」（⌘O）からmain.texを選択し、PDFを生成してください。
設定の組版エンジンはTectonicを選択できます。
ターミナルでは、このフォルダを作業場所にして次を実行します。

  tectonic --synctex --keep-logs --keep-intermediates main.tex

初回はTectonicがTeXパッケージやフォントを取得する場合があります。
PNGは同梱済みです。PDF生成にPythonは不要です。
図を再生成する場合のみ、Python 3・NumPy・Matplotlibが必要です。

  python3 make_figures.py

収録原稿は実際のCodex改稿後の状態です。
動作確認では、5ページの本文1文と24ページの図22のキャプションを変更し、
それ以外のLaTeX原稿および26点すべてのPNGが不変であることを確認しました。
ZIPにはアプリのコメント履歴や一時ビルドは含めていません。

内容について
公開一次資料を中心とした選択的な調査です。最新手法すべてを網羅する
システマティックレビューではありません。全図版は合成データまたは模式図で、
患者画像・実機測定結果・論文の性能追試ではありません。
