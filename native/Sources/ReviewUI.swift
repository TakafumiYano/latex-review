import AppKit
import PDFKit
import SwiftUI

@MainActor
struct ReviewRootView: View {
    @ObservedObject var model: ReviewModel
    @StateObject private var navigation = PDFReviewNavigation()
    @State private var selectionMode: PDFReviewSelectionMode = .text
    @State private var commentFilter: ReviewCommentFilter = .active
    @State private var logsExpanded = false
    @State private var diagnosticsNotice = DiagnosticsStore.shared.previousSessionNotice

    private var project: ReviewProject? { model.state?.project }
    private var comments: [ReviewComment] { model.state?.comments ?? [] }
    private var job: ReviewJob? { model.state?.job }
    private var working: Bool { model.busy || job?.status == "running" }
    private var canAnnotate: Bool { model.pdfDocument != nil && !working && project?.pdfStale != true }
    private var eligibleComments: [ReviewComment] {
        comments.filter { $0.status != "resolved" && $0.status != "running" && !model.isStale($0) }
    }
    private var visibleComments: [ReviewComment] {
        comments.filter { comment in
            switch commentFilter {
            case .active: return comment.status != "resolved"
            case .review: return comment.status == "review"
            case .all: return true
            }
        }
    }
    private var projectTitle: String {
        guard let project else { return "ローカルのLaTeX原稿をレビュー" }
        return URL(fileURLWithPath: project.root).lastPathComponent + " / " + project.mainFile
    }

    var body: some View {
        VStack(spacing: 0) {
            if let notice = diagnosticsNotice {
                HStack(spacing: 12) {
                    Image(systemName: "stethoscope")
                    Text(notice).font(.callout)
                    Spacer()
                    Button("診断情報を確認") { DiagnosticsWindow.show() }
                    Button { diagnosticsNotice = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).accessibilityLabel("診断案内を閉じる")
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Color.accentColor.opacity(0.07))
                .accessibilityIdentifier("diagnostics.notice")
            }
            if let error = model.errorMessage {
                errorPanel(error)
            }
            HSplitView {
                documentPane
                    .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                commentsPane
                    .frame(minWidth: 330, idealWidth: 380, maxWidth: 500, maxHeight: .infinity)
            }
            if let job { jobPanel(job) }
            statusBar
        }
        .frame(minWidth: 800, minHeight: 580)
        .navigationTitle("LaTeX レビュー")
        .navigationSubtitle(projectTitle)
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { model.openProjectPanel() } label: { Label("原稿を開く", systemImage: "folder") }
                    .help("LaTeXプロジェクトのフォルダを開く")
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(working)
                Menu {
                    Button("サンプル原稿を開く") { model.openDemo() }
                    if let project {
                        Button("Finderでプロジェクトを表示") {
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: project.root)
                        }
                        Button("メインの原稿を見る") { showMainSource() }
                        Menu("コンパイル方法") {
                            Picker("コンパイル方法", selection: Binding(
                                get: { model.compiler },
                                set: { model.changeCompiler($0) }
                            )) {
                                Text("自動選択").tag("auto")
                                Text("Tectonic").tag("tectonic")
                                    .disabled(!(model.state?.environment.availableEngines?.contains("tectonic") ?? model.state?.environment.tectonic ?? false))
                                Text("latexmk").tag("latexmk")
                                    .disabled(!(model.state?.environment.availableEngines?.contains("latexmk") ?? model.state?.environment.latexmk ?? false))
                            }
                            .labelsHidden()
                        }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .help("プロジェクトの操作")
                .disabled(working)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { model.openGitPanel() } label: { Label("原稿のGit管理", systemImage: "arrow.triangle.branch") }
                    .help("変更のコミット・履歴・ブランチ")
                    .disabled(project == nil || model.showingGit || model.showingProjectExport || model.showingSource)
                    .accessibilityIdentifier("review.git.open")
                Button { model.openProjectExport() } label: { Label("原稿一式をZIPに書き出す", systemImage: "square.and.arrow.up") }
                    .help("PDF・原稿・画像をまとめて共有")
                    .disabled(project == nil || working || model.showingProjectExport || model.showingSource || model.showingGit)
                Button { model.documentComment() } label: { Label("全体にコメント", systemImage: "text.bubble") }
                    .disabled(project == nil || working)
                Button { model.build() } label: { Label("PDFを更新", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(project == nil || working)
            }
        }
        .sheet(isPresented: $model.showingSource) { sourceSheet }
        .sheet(isPresented: $model.showingProjectExport) {
            ProjectExportSheet(model: model)
        }
        .sheet(isPresented: $model.showingGit) {
            GitReviewSheet(model: model)
        }
        .onChange(of: job?.id) { _ in logsExpanded = job?.status == "running" }
        .onChange(of: job?.status) { status in
            if status == "completed" { logsExpanded = false }
            if status == "failed" { logsExpanded = true }
        }
        .onChange(of: project?.pdfBuildId) { _ in
            let eligible = Set(eligibleComments.map(\.id))
            model.selectedCommentIDs.formIntersection(eligible)
        }
    }

    // Keep failures inside the existing view hierarchy. Dismissing a SwiftUI
    // alert sheet while this window is updating can re-enter AppKit's constraint
    // pass. A bounded, non-modal panel also keeps the draft and project usable.
    private func errorPanel(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("操作を完了できませんでした", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                Spacer(minLength: 8)
                Button("診断情報") { DiagnosticsWindow.show() }.controlSize(.small)
                if model.backendRecoveryNeeded {
                    Button("再接続") { model.restartBackend() }
                        .controlSize(.small)
                        .disabled(model.startingBackend)
                }
                Button { model.dismissError() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("エラー表示を閉じる")
                    .accessibilityLabel("エラー表示を閉じる")
                    .accessibilityIdentifier("review.error.dismiss")
            }
            ScrollView {
                Text(message)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 64)
            .accessibilityIdentifier("review.error.message")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color.orange.opacity(0.08))
        .overlay(alignment: .bottom) { Divider() }
    }

    private var documentPane: some View {
        VStack(spacing: 0) {
            pdfToolbar
            Divider()
            if project?.pdfStale == true {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                    Text("原稿とPDFが一致していません。PDFを更新してから、新しい箇所にコメントしてください。")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout)
                .foregroundStyle(.orange)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.07))
                Divider()
            }
            if model.pdfDocument != nil {
                PDFReviewView(document: model.pdfDocument, comments: comments,
                              buildID: project?.pdfBuildId, selectionMode: selectionMode,
                              interactionsEnabled: canAnnotate, navigation: navigation,
                              onSelection: { anchor, imageData in model.beginDraft(anchor: anchor, imageData: imageData) },
                              onError: { message in model.errorMessage = message })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("LaTeX原稿のPDFプレビュー")
            } else {
                emptyDocument
            }
            Divider()
            HStack(spacing: 10) {
                Text(selectionMode == .text ? "本文を選択してコメントを追加" : "数式・図表をドラッグして囲んでコメント")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if project != nil {
                    Button("原稿を見る") { showMainSource() }
                        .font(.caption)
                        .buttonStyle(.link)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    private var pdfToolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                modePicker
                Spacer(minLength: 8)
                navigationControls
            }
            VStack(spacing: 8) {
                modePicker
                navigationControls
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var modePicker: some View {
        Picker("コメントの対象", selection: $selectionMode) {
            ForEach(PDFReviewSelectionMode.allCases) { mode in
                Label(mode.title, systemImage: mode.symbol).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 226)
        .disabled(model.pdfDocument == nil)
    }

    private var navigationControls: some View {
        HStack(spacing: 9) {
            Button { navigation.previousPage() } label: { Image(systemName: "chevron.left") }
                .help("前のページ")
                .disabled(navigation.pageNumber <= 1)
            Text(navigation.pageCount == 0 ? "— / —" : "\(navigation.pageNumber) / \(navigation.pageCount)")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 55)
            Button { navigation.nextPage() } label: { Image(systemName: "chevron.right") }
                .help("次のページ")
                .disabled(navigation.pageNumber >= navigation.pageCount)
            Divider().frame(height: 15)
            Button { navigation.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }
                .help("縮小")
            Button { navigation.fitPage() } label: {
                Text("\(Int(navigation.scale * 100))%")
                    .font(.caption.monospacedDigit())
                    .frame(minWidth: 38)
            }
            .help("ページをウインドウに合わせる")
            Button { navigation.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }
                .help("拡大")
        }
        .buttonStyle(.borderless)
        .disabled(model.pdfDocument == nil)
    }

    private var emptyDocument: some View {
        VStack(spacing: 18) {
            Spacer()
            if working {
                ProgressView().controlSize(.large)
                Text("PDFを準備しています…").font(.title3)
                Text(job?.phase ?? model.statusMessage).font(.callout).foregroundStyle(.secondary)
            } else {
                Image(systemName: "doc.richtext").font(.system(size: 56, weight: .ultraLight)).foregroundStyle(.secondary)
                Text("LaTeX原稿を開く").font(.title2)
                Text("PDFの本文を選択したり、数式や図表を囲んだりして、\n修正したい内容をコメントできます。")
                    .multilineTextAlignment(.center)
                    .font(.body)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("フォルダを選択…") { model.openProjectPanel() }.buttonStyle(.borderedProminent)
                    Button("サンプルを開く") { model.openDemo() }
                }
                if project != nil { Button("現在の原稿からPDFを生成") { model.build() } }
            }
            Spacer()
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var commentsPane: some View {
        VStack(spacing: 0) {
            HStack {
                Text("コメント").font(.title3.weight(.semibold))
                Text("\(comments.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
                Spacer()
                Button { model.documentComment() } label: { Image(systemName: "plus") }
                    .help("文書全体にコメント")
                    .disabled(project == nil || working)
            }
            .padding(16)
            Picker("コメントの表示", selection: $commentFilter) {
                Text("未完了 \(comments.filter { $0.status != "resolved" }.count)").tag(ReviewCommentFilter.active)
                Text("確認待ち \(comments.filter { $0.status == "review" }.count)").tag(ReviewCommentFilter.review)
                Text("すべて").tag(ReviewCommentFilter.all)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if let reanchor = model.reanchoringComment {
                            reanchorBanner(reanchor).id("reanchor")
                        }
                        if model.draftAnchor != nil { draftEditor.id("draft") }
                        ForEach(visibleComments) { comment in
                            NativeCommentCard(
                                model: model, comment: comment,
                                working: working,
                                onLocate: { if !model.isStale(comment) { navigation.reveal(comment.anchor) } },
                                onReanchor: {
                                    selectionMode = comment.anchor.kind == "region" ? .region : .text
                                    model.reanchor(comment)
                                    withAnimation { proxy.scrollTo("reanchor", anchor: .top) }
                                }
                            )
                            .id(comment.id)
                        }
                        if visibleComments.isEmpty && model.draftAnchor == nil && model.reanchoringComment == nil {
                            emptyComments
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.draftAnchor) { anchor in
                    if anchor != nil { withAnimation { proxy.scrollTo("draft", anchor: .top) } }
                }
                .onChange(of: model.reanchoringComment?.id) { id in
                    if id != nil { withAnimation { proxy.scrollTo("reanchor", anchor: .top) } }
                }
            }
            Divider()
            dispatchPanel
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var emptyComments: some View {
        VStack(spacing: 14) {
            Image(systemName: "text.bubble").font(.system(size: 34, weight: .light)).foregroundStyle(.tertiary)
            Text(commentFilter == .review ? "確認待ちのコメントはありません" : "コメントを追加してください")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text(commentFilter == .review ? "Codexの修正が終わると、ここで確認できます。" : "PDFで本文を選択するか、上の「＋」から文書全体に指示できます。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 42)
        .padding(.horizontal, 12)
    }

    private func reanchorBanner(_ comment: ReviewComment) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("対象箇所を選び直す", systemImage: "scope").font(.headline)
                Spacer()
                Button("取消") { model.reanchoringComment = nil }.font(.caption)
            }
            Text("最新のPDFで、対象の文字または範囲を選択してください。元のコメントを引き継ぎます。")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text(comment.text).font(.callout).lineLimit(3)
        }
        .padding(14)
        .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.accentColor.opacity(0.25)))
    }

    private var draftEditor: some View {
        NativeDraftEditor(model: model, working: working)
    }

    private var dispatchPanel: some View {
        VStack(spacing: 12) {
            HStack {
                Toggle("未完了をすべて選択", isOn: Binding(
                    get: { !eligibleComments.isEmpty && eligibleComments.allSatisfy { model.selectedCommentIDs.contains($0.id) } },
                    set: { selected in model.selectedCommentIDs = selected ? Set(eligibleComments.map(\.id)) : [] }
                ))
                .toggleStyle(.checkbox)
                .font(.callout)
                .disabled(working || eligibleComments.isEmpty)
                Spacer(minLength: 4)
                Text("\(model.selectedCommentIDs.count)件").font(.caption).foregroundStyle(.secondary)
            }
            Button { model.revise() } label: {
                Label(working ? "処理中…" : "選択したコメントをCodexへ", systemImage: "arrow.up.right")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(working || model.selectedCommentIDs.isEmpty)
            Text("原稿を修正し、PDFを再生成します。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(.bar)
    }

    private func jobPanel(_ job: ReviewJob) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                if job.status == "running" { ProgressView().controlSize(.small) }
                else { Image(systemName: job.status == "completed" ? "checkmark.circle.fill" : "exclamationmark.circle").foregroundStyle(job.status == "completed" ? Color.green : Color.orange) }
                Text(jobTitle(job)).font(.callout.weight(.medium))
                if job.status == "running" { Text(job.phase).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                Spacer()
                if job.status == "running" { Button("停止") { model.cancelJob() }.controlSize(.small) }
                Button(logsExpanded ? "ログを閉じる" : "ログを表示") { withAnimation { logsExpanded.toggle() } }
                    .font(.caption)
                    .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            if logsExpanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let error = job.error, !error.isEmpty { Text(error).foregroundStyle(.red).font(.callout) }
                        if let summary = job.summary, !summary.isEmpty { Text(reviewPlainText(summary)).font(.callout).textSelection(.enabled) }
                        Text(job.log.isEmpty ? "実行を準備しています…" : job.log.suffix(100).joined(separator: "\n"))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
                .frame(maxHeight: 180)
            }
        }
        .background(.bar)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Text(model.statusMessage.isEmpty ? "準備完了" : model.statusMessage)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if model.backendRecoveryNeeded && model.errorMessage == nil {
                Button("再接続") { model.restartBackend() }
                    .buttonStyle(.link)
                    .disabled(model.startingBackend)
            }
            if let url = model.lastExportedURL {
                Button("ZIPをFinderで表示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .buttonStyle(.link)
            }
            if let project { Text(project.engine == "auto" ? "自動コンパイル" : project.engine).foregroundStyle(.tertiary) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(.bar)
    }

    private var sourceSheet: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.sourceTitle).font(.headline)
                    Text("原稿 · 読み取り専用").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("閉じる") { model.showingSource = false }.keyboardShortcut(.cancelAction)
            }
            .padding(20)
            Divider()
            ScrollView([.horizontal, .vertical]) {
                Text(model.sourceText)
                    .font(.system(size: 13, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(20)
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
        .frame(width: 800, height: 590)
    }

    private func showMainSource() {
        guard let project else { return }
        model.showSource(SourceCandidate(file: project.mainFile, line: 1, excerpt: "", confidence: "", method: ""))
    }

    private func jobTitle(_ job: ReviewJob) -> String {
        let operation = job.type == "build" ? "PDFの生成" : "Codexによる修正"
        switch job.status {
        case "running": return operation + "を実行中"
        case "completed": return operation + "が完了しました"
        case "cancelled": return operation + "を停止しました"
        default: return operation + "を完了できませんでした"
        }
    }
}

@MainActor
private struct ProjectExportSheet: View {
    @ObservedObject var model: ReviewModel
    @State private var search = ""
    private var locked: Bool { model.busy || model.showingExportSavePanel }
    private var selectedCount: Int { model.projectExport?.files.filter { model.selectedExportFiles.contains($0.path) }.count ?? 0 }
    private var selectedBytes: Int64 {
        (model.projectExport?.files.filter { model.selectedExportFiles.contains($0.path) }.reduce(Int64(0)) { $0 + $1.size } ?? 0)
            + (model.projectExport?.pdf.size ?? 0)
    }
    private func size(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "doc.zipper")
                    .font(.system(size: 32, weight: .light)).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 6) {
                    Text("原稿一式をZIPに書き出す").font(.title2.weight(.semibold))
                    Text("相手が編集できるように、原稿・画像・最新PDFと組版手順をまとめます。")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(20)
            Divider()
            if let preview = model.projectExport {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(preview.pdf.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                            Text("最新PDF・必ず含める").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(size(preview.pdf.size)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                    HStack {
                        Text("同梱する原稿と関連ファイル").font(.headline)
                        Spacer()
                        Menu("選択") {
                            Button("おすすめの選択に戻す") {
                                model.selectedExportFiles = Set(preview.files.filter { $0.selected || $0.required }.map(\.path))
                            }
                            Button("すべて選択") { model.selectedExportFiles = Set(preview.files.map(\.path)) }
                        }
                        .disabled(locked)
                        .fixedSize()
                    }
                    TextField("ファイル名で絞り込む", text: $search)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("ZIPに含めるファイルを検索")
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(preview.files.filter { search.isEmpty || $0.path.localizedCaseInsensitiveContains(search) }) { file in
                                HStack(alignment: .center, spacing: 10) {
                                    Toggle(file.path, isOn: Binding(
                                        get: { model.selectedExportFiles.contains(file.path) },
                                        set: { chosen in
                                            if chosen || file.required { model.selectedExportFiles.insert(file.path) }
                                            else { model.selectedExportFiles.remove(file.path) }
                                        }
                                    ))
                                    .toggleStyle(.checkbox).labelsHidden()
                                    .disabled(file.required || locked)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(file.path).font(.system(size: 12, design: .monospaced))
                                            .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                                        if file.required {
                                            Text("メイン原稿・必須").font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer(minLength: 10)
                                    Text(size(file.size)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 8)
                                Divider()
                            }
                        }
                    }
                    .frame(height: 245)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.2)))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("選択した原稿 \(selectedCount)件 ＋ PDF　\(size(selectedBytes))（圧縮前）")
                            .font(.callout.monospacedDigit())
                        Text("アプリのコメント・処理ログは含みません。原稿内に記載したコメントはそのまま含まれます。")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if !preview.warnings.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(Array(preview.warnings.enumerated()), id: \.offset) { _, warning in
                                    Text(warning).font(.caption).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 58)
                    }
                    if let error = model.projectExportError {
                        ScrollView {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.callout).foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 70)
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 16)
            }
            Divider()
            HStack {
                if model.busy {
                    ProgressView().controlSize(.small)
                    Text("ZIPを作成しています…").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("キャンセル") { model.closeProjectExport() }
                    .keyboardShortcut(.cancelAction).disabled(locked)
                Button("保存先を選ぶ…") { model.saveProjectExportPanel() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(locked || model.projectExport == nil)
            }
            .padding(16)
        }
        .frame(width: 650)
        .interactiveDismissDisabled(locked)
    }
}

private enum ReviewCommentFilter: Hashable {
    case active
    case review
    case all
}

@MainActor
private struct NativeDraftEditor: View {
    @ObservedObject var model: ReviewModel
    let working: Bool
    @FocusState private var editorFocused: Bool

    private var target: String {
        guard let anchor = model.draftAnchor else { return "コメント" }
        if anchor.kind == "document" { return "文書全体" }
        return "\(anchor.page ?? 1)ページ · " + (anchor.kind == "region" ? "選択した範囲" : "選択した本文")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(target, systemImage: "square.and.pencil").font(.headline)
                Spacer()
                Button { model.closeDraft() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("入力を閉じる")
            }
            if let quote = model.draftAnchor?.quote, !quote.isEmpty {
                Text(quote).font(.callout).foregroundStyle(.secondary).lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 9)
                    .overlay(alignment: .leading) { Rectangle().fill(Color.accentColor.opacity(0.45)).frame(width: 2) }
            }
            if let image = draftImage {
                Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 120)
                    .padding(6).background(.white, in: RoundedRectangle(cornerRadius: 4))
                    .accessibilityLabel("選択したPDFの範囲")
            }
            if let source = model.draftSource, !source.file.isEmpty {
                Button { model.showSource(source) } label: {
                    Label("\(source.file):\(source.line)" + (source.confidence == "low" ? " · 候補" : ""), systemImage: "doc.text")
                        .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.link).font(.caption)
            }
            Text("修正したい内容").font(.callout.weight(.medium))
            TextEditor(text: $model.draftText)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(7)
                .frame(minHeight: 105, maxHeight: 180)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.25)))
                .focused($editorFocused)
                .accessibilityLabel("修正指示")
            HStack {
                Text("⌘ Returnで保存").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(model.editingCommentID == nil ? "コメントを保存" : "変更を保存") { model.saveComment() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(working || model.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .background(Color.accentColor.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.accentColor.opacity(0.4)))
        .onAppear { editorFocused = true }
    }

    private var draftImage: NSImage? {
        guard let value = model.draftImageData, let comma = value.firstIndex(of: ","),
              let data = Data(base64Encoded: String(value[value.index(after: comma)...])) else { return nil }
        return NSImage(data: data)
    }
}

@MainActor
private struct NativeCommentCard: View {
    @ObservedObject var model: ReviewModel
    let comment: ReviewComment
    let working: Bool
    let onLocate: () -> Void
    let onReanchor: () -> Void
    @State private var resultExpanded = false

    private var stale: Bool { model.isStale(comment) }
    private var selectable: Bool { !working && !stale && comment.status != "resolved" && comment.status != "running" }
    private var selected: Bool { model.selectedCommentIDs.contains(comment.id) }
    private var location: String {
        comment.anchor.kind == "document" ? "文書全体" : "\(comment.anchor.page ?? 1)ページ · " + (comment.anchor.kind == "region" ? "範囲" : "本文")
    }
    private var status: String {
        switch comment.status {
        case "running": return "修正中"
        case "review": return "確認待ち"
        case "resolved": return "確認済み"
        case "failed": return "要確認"
        default: return "未対応"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Toggle("修正対象に選ぶ", isOn: Binding(
                    get: { selected },
                    set: { value in
                        if value { model.selectedCommentIDs.insert(comment.id) }
                        else { model.selectedCommentIDs.remove(comment.id) }
                    }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(!selectable)
                Button(location, action: onLocate)
                    .font(.caption)
                    .buttonStyle(.link)
                    .disabled(stale || comment.anchor.kind == "document")
                Spacer(minLength: 3)
                Text(status)
                    .font(.caption)
                    .foregroundStyle(comment.status == "review" ? Color.green : Color.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background((comment.status == "review" ? Color.green : Color.secondary).opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
            }
            if !comment.anchor.quote.isEmpty {
                Text(comment.anchor.quote)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(3)
                    .padding(.leading, 9)
                    .overlay(alignment: .leading) { Rectangle().fill(Color.orange.opacity(0.55)).frame(width: 2) }
            }
            Text(comment.text)
                .font(.system(size: 15))
                .lineSpacing(4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let source = comment.source, !source.file.isEmpty {
                Button { model.showSource(source) } label: {
                    Label("\(source.file):\(source.line)" + (source.confidence == "low" ? " · 候補" : ""), systemImage: "doc.text")
                        .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.link).font(.caption)
            }
            if stale && comment.status != "resolved" {
                VStack(alignment: .leading, spacing: 8) {
                    Text("PDFが更新されています。再度修正する場合は、対象の位置を選び直してください。")
                        .font(.caption).foregroundStyle(.orange)
                    Button("位置を選び直す", action: onReanchor)
                        .buttonStyle(.link).font(.callout)
                        .disabled(working)
                }
            }
            if let result = comment.result, !result.isEmpty {
                DisclosureGroup("Codexの対応", isExpanded: $resultExpanded) {
                    Text(reviewPlainText(result))
                        .font(.callout).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 7)
                }
                .font(.callout)
                .padding(10)
                .background(Color.secondary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6))
            }
            Divider()
            HStack(spacing: 12) {
                Button("編集") { model.edit(comment) }
                Button(role: .destructive) { model.delete(comment) } label: { Image(systemName: "trash") }
                    .help("このコメントを削除")
                Spacer(minLength: 4)
                if comment.status == "resolved" {
                    Button("未完了に戻す") { model.reopen(comment) }
                } else {
                    Button { model.resolve(comment) } label: { Label("確認済みにする", systemImage: "checkmark") }
                        .foregroundStyle(.green)
                }
            }
            .buttonStyle(.borderless)
            .font(.callout)
            .disabled(working)
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(selected ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.2), lineWidth: 1))
        .opacity(comment.status == "resolved" ? 0.7 : 1)
    }
}

private func reviewPlainText(_ value: String) -> String {
    value.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        .replacingOccurrences(of: #"`([^`]+)`"#, with: "$1", options: .regularExpression)
}
