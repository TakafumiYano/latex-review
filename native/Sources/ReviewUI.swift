import AppKit
import PDFKit
import SwiftUI

@MainActor
struct ReviewRootView: View {
    @ObservedObject var model: ReviewModel
    @StateObject private var navigation = PDFReviewNavigation()
    @State private var commentFilter: ReviewCommentFilter = .active
    @State private var logsExpanded = false
    @State private var commentSearch = ""
    @State private var diagnosticsNotice = DiagnosticsStore.shared.previousSessionNotice

    private var project: ReviewProject? { model.state?.project }
    private var comments: [ReviewComment] { model.state?.comments ?? [] }
    private var job: ReviewJob? { model.state?.job }
    private var working: Bool { model.busy || job?.status == "running" || model.showingTextEdit }
    private var canAnnotate: Bool {
        model.selectionMode == .region ? model.canSelectPDFRegion : model.canSelectPDFText
    }
    private var visibleComments: [ReviewComment] {
        comments.filter { comment in
            guard commentSearch.isEmpty || comment.text.localizedCaseInsensitiveContains(commentSearch)
                    || comment.anchor.quote.localizedCaseInsensitiveContains(commentSearch) else { return false }
            switch commentFilter {
            case .active: return comment.status != "resolved"
            case .review: return comment.status == "review"
            case .all: return true
            }
        }
    }
    private var projectTitle: String {
        guard let project else { return "LaTeXレビュー" }
        return URL(fileURLWithPath: project.mainFile).lastPathComponent
    }
    private var visibleEligibleIDs: Set<String> {
        Set(visibleComments.filter { model.canReviseComment($0) }.map(\.id))
    }
    private var hiddenSelectionCount: Int {
        model.selectedCommentIDs.subtracting(Set(visibleComments.map(\.id))).count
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
                .background(ReviewStyle.selectionFill)
                .accessibilityIdentifier("diagnostics.notice")
            }
            if let error = model.errorMessage {
                errorPanel(error)
            }
            if model.state?.textEditUndo != nil && model.pendingTextEdits.isEmpty { textEditStatus }
            HSplitView {
                if model.showingPageNavigator {
                    ReviewPageNavigator(navigation: navigation)
                        .frame(minWidth: 150, idealWidth: 172, maxWidth: 220)
                }
                documentPane
                    .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                if model.showingCommentInspector {
                    commentsPane
                        .frame(minWidth: 320, idealWidth: 350, maxWidth: 440, maxHeight: .infinity)
                }
            }
            if let job, job.status == "running" || job.status == "failed" || logsExpanded { jobPanel(job) }
            statusBar
        }
        .frame(minWidth: 860, minHeight: 560)
        .reviewTheme()
        .navigationTitle(projectTitle)
        .navigationSubtitle(project.map { URL(fileURLWithPath: $0.root).lastPathComponent } ?? "PDFから原稿をレビュー")
        .toolbarRole(.editor)
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { model.showingPageNavigator.toggle() } label: { Label("ページ一覧", systemImage: "sidebar.left") }
                    .help("ページ一覧を表示／非表示（⌥⌘1）")
                    .accessibilityLabel("ページ一覧を表示／非表示")
                    .accessibilityIdentifier("review.pages.toggle")
                Button { model.openProjectPanel() } label: { Label("原稿を開く", systemImage: "folder") }
                    .help("LaTeXプロジェクトのフォルダを開く")
                    .accessibilityLabel("原稿を開く")
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(working)
                Menu {
                    Button("サンプル原稿を開く") { model.openDemo() }
                    if let project {
                        Button("Finderでプロジェクトを表示") {
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: project.root)
                        }
                        Button("メインのLaTeXソースを確認") { showMainSource() }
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
                .accessibilityLabel("プロジェクトの操作")
                .disabled(working)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { model.build() } label: { Label("PDFを更新", systemImage: "arrow.clockwise") }
                    .help("原稿からPDFを更新（⌘R）")
                    .accessibilityLabel("PDFを更新")
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(project == nil || working)
                Button { model.openGitPanel() } label: { Label("原稿のGit管理", systemImage: "arrow.triangle.branch") }
                    .help("変更のコミット・履歴・ブランチ")
                    .disabled(project == nil || model.showingGit || model.showingProjectExport || model.showingSource)
                    .accessibilityIdentifier("review.git.open")
                    .accessibilityLabel("原稿のGit管理")
                Button { model.openProjectExport() } label: { Label("原稿一式をZIPに書き出す", systemImage: "square.and.arrow.up") }
                    .help("PDF・原稿・画像をまとめて共有")
                    .accessibilityLabel("原稿一式をZIPに書き出す")
                    .disabled(project == nil || working || model.showingProjectExport || model.showingSource || model.showingGit)
                Button { model.showingCommentInspector.toggle() } label: { Label("コメント", systemImage: "sidebar.right") }
                    .help("コメントを表示／非表示（⌥⌘0）")
                    .accessibilityLabel("コメントを表示／非表示")
                    .accessibilityIdentifier("review.inspector.toggle")
            }
        }
        .sheet(isPresented: $model.showingSource) { sourceSheet }
        .sheet(isPresented: $model.showingProjectExport) {
            ProjectExportSheet(model: model)
        }
        .sheet(isPresented: $model.showingGit) {
            GitReviewSheet(model: model)
        }
        .sheet(isPresented: $model.showingTextEdit) {
            TextEditSheet(model: model)
        }
        .onChange(of: job?.id) { _ in logsExpanded = job?.status == "running" }
        .onChange(of: job?.status) { status in
            if status == "completed" { logsExpanded = false }
            if status == "failed" { logsExpanded = true }
        }
        .onChange(of: project?.pdfBuildId) { _ in
            model.reconcileSelectedComments()
        }
        .onChange(of: project?.root) { _ in commentSearch = "" }
        .onChange(of: model.draftAnchor) { anchor in
            if anchor != nil { model.showingCommentInspector = true; commentSearch = "" }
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
                    .foregroundStyle(ReviewStyle.warning)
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
        .background(ReviewStyle.warning.opacity(0.08))
        .overlay(alignment: .bottom) { Divider().overlay(ReviewStyle.separator) }
    }

    private var documentPane: some View {
        VStack(spacing: 0) {
            pdfToolbar
            Divider().overlay(ReviewStyle.separator)
            if !model.pendingTextEdits.isEmpty {
                pendingPDFBanner
                Divider().overlay(ReviewStyle.separator)
            }
            if project != nil && (!model.canReviewPDF
                || (model.selectionMode == .text && model.textEditingNeedsPDFUpdate)) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                    Text("編集位置を確認するため、PDFを更新してください。")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("PDFを更新") { model.build() }.controlSize(.small).disabled(working)
                }
                .font(.callout)
                .foregroundStyle(ReviewStyle.warning)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ReviewStyle.warning.opacity(0.07))
                Divider().overlay(ReviewStyle.separator)
            }
            if model.pdfDocument != nil {
                PDFReviewView(document: model.pdfDocument, comments: comments,
                              pendingEdits: model.pendingTextEditsAreHistorical ? [] : model.pendingTextEdits.map { PDFPendingEditMark(id: $0.id, anchor: $0.anchor, replacement: $0.replacement) },
                              buildID: project?.pdfBuildId, selectionMode: model.selectionMode,
                              interactionsEnabled: canAnnotate, navigation: navigation,
                              onSelection: { anchor, imageData in model.handlePDFSelection(anchor: anchor, imageData: imageData) },
                              onError: { message in model.errorMessage = message })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("LaTeX原稿のPDFプレビュー")
            } else {
                emptyDocument
            }
            Divider().overlay(ReviewStyle.separator)
            HStack(spacing: 10) {
                Text(model.isReviewingComment ? "PDFをスクロールして、右のコメントや修正内容と照らし合わせてください" : model.selectionMode == .region ? (model.canReviewPDF ? (model.pendingTextEdits.isEmpty ? "文章や図表をドラッグで囲んで、コメントを追加します" : "表示中のPDFにコメントできます。文章修正の反映は「PDFを更新」で行います") : "「PDFを更新」後に範囲を選択できます") : model.textEditingNeedsPDFUpdate ? "「PDFを更新」後に文字を選択できます" : "文章を選択して原稿に保存。PDFはまとめて更新できます")
                    .font(.caption)
                    .foregroundStyle(ReviewStyle.mutedText)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if model.selectionMode == .text {
                    Button("選択した文章を修正") { navigation.editSelectedText() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .disabled(!model.canSelectPDFText || !navigation.hasSelection)
                        .help("選択中の文字を直接修正します。キーボードで選択した文字にも使えます")
                        .accessibilityIdentifier("review.selection.edit")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(ReviewStyle.panel)
        }
    }

    private var pdfToolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                selectionTool
                sourceButton
                Spacer(minLength: 8)
                navigationControls
            }
            VStack(spacing: 8) {
                HStack(spacing: 14) {
                    selectionTool
                    sourceButton
                    Spacer(minLength: 0)
                }
                navigationControls
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 42)
        .background(ReviewStyle.toolbar)
    }

    private var sourceButton: some View {
        Button { showMainSource() } label: {
            Label {
                Text("LaTeXソースを確認").font(.system(size: 12))
            } icon: {
                Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: 19))
            }
            .labelStyle(.titleAndIcon)
        }
        .buttonStyle(.borderless)
        .help("メインのLaTeXソースを確認（読み取り専用）")
        .accessibilityLabel("LaTeXソースを確認")
        .accessibilityIdentifier("review.source.open")
        .disabled(project == nil || model.showingSource || model.showingProjectExport || model.showingGit)
    }

    private var selectionTool: some View {
        HStack(spacing: 5) {
            selectionModeButton(.region, title: "範囲でコメント", help: "文章や図表をドラッグで囲んで、修正コメントを追加します")
            selectionModeButton(.text, title: "文章を修正", help: "修正する文章をドラッグで文字選択します。必要な場合は先にPDFを更新します")
        }
        .fixedSize()
    }

    private func selectionModeButton(_ mode: PDFReviewSelectionMode, title: String, help: String) -> some View {
        Toggle(isOn: Binding(get: { model.selectionMode == mode }, set: { selected in
            if selected || mode == .text && model.textEditingNeedsPDFUpdate { model.selectPDFMode(mode) }
        })) {
            Label {
                Text(title).font(.system(size: 12, weight: .medium))
            } icon: {
                Image(systemName: mode.symbol).font(.system(size: 19))
            }
            .labelStyle(.titleAndIcon)
        }
        .toggleStyle(.button)
        .tint(model.selectionMode == mode ? ReviewStyle.menuAccent : ReviewStyle.mutedText)
        .accentColor(model.selectionMode == mode ? ReviewStyle.menuAccent : ReviewStyle.mutedText)
        .disabled(project == nil || working || model.isReviewingComment || model.showingSource || model.showingGit || model.showingProjectExport)
        .help(help)
        .accessibilityLabel(title)
        .accessibilityIdentifier(mode == .region ? "review.selection.region" : "review.selection.text")
    }

    private var navigationControls: some View {
        HStack(spacing: 9) {
            Button { navigation.previousPage() } label: { Image(systemName: "chevron.left") }
                .help("前のページ")
                .accessibilityLabel("前のページ")
                .disabled(navigation.pageNumber <= 1)
            Text(navigation.pageCount == 0 ? "— / —" : "\(navigation.pageNumber) / \(navigation.pageCount)")
                .font(.callout.monospacedDigit())
                .foregroundStyle(ReviewStyle.mutedText)
                .frame(minWidth: 55)
            Button { navigation.nextPage() } label: { Image(systemName: "chevron.right") }
                .help("次のページ")
                .accessibilityLabel("次のページ")
                .disabled(navigation.pageNumber >= navigation.pageCount)
            Divider().overlay(ReviewStyle.separator).frame(height: 15)
            Button { navigation.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }
                .help("縮小")
                .accessibilityLabel("PDFを縮小")
            Button { navigation.fitPage() } label: {
                Text("\(Int(navigation.scale * 100))%")
                    .font(.caption.monospacedDigit())
                    .frame(minWidth: 38)
            }
            .help("ページをウインドウに合わせる")
            .accessibilityLabel("PDFをウインドウに合わせる")
            Button { navigation.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }
                .help("拡大")
                .accessibilityLabel("PDFを拡大")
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
                Text(job?.phase ?? model.statusMessage).font(.callout).foregroundStyle(ReviewStyle.mutedText)
            } else {
                Image(systemName: "doc.richtext").font(.system(size: 56, weight: .ultraLight)).foregroundStyle(ReviewStyle.mutedText)
                Text("LaTeX原稿を開く").font(.title2)
                Text("PDFの文章・数式・図表をドラッグして囲み、\n修正したい内容をコメントできます。")
                    .multilineTextAlignment(.center)
                    .font(.body)
                    .foregroundStyle(ReviewStyle.mutedText)
                HStack {
                    Button("フォルダを選択…") { model.openProjectPanel() }.buttonStyle(ReviewPrimaryButtonStyle())
                    Button("サンプルを開く") { model.openDemo() }
                }
                if project != nil { Button("現在の原稿からPDFを生成") { model.build() } }
            }
            Spacer()
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ReviewStyle.window)
    }

    @ViewBuilder
    private var commentsPane: some View {
        if model.isReviewingComment {
            CommentReviewPane(model: model, navigation: navigation)
        } else {
            commentsListPane
        }
    }

    private var commentsListPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Text(model.pendingTextEdits.isEmpty ? "コメント" : "修正とコメント").font(ReviewStyle.heading)
                Text("\(comments.count + model.pendingTextEdits.count)")
                    .font(ReviewStyle.caption.monospacedDigit())
                    .foregroundStyle(ReviewStyle.mutedText)
                Spacer()
                Button { model.documentComment() } label: { Image(systemName: "square.and.pencil") }
                    .help("文書全体にコメント")
                    .accessibilityLabel("文書全体にコメント")
                    .accessibilityIdentifier("review.comment.new")
                    .buttonStyle(.borderless)
                    .disabled(project == nil || working)
            }
            .padding(.horizontal, 14).frame(height: 42)
            Divider().overlay(ReviewStyle.separator)
            HStack {
                Button { model.startPendingReview() } label: {
                    Label("確認待ちを確認", systemImage: "eye")
                }
                .buttonStyle(.borderless)
                .disabled(!model.canOpenCommentReview || model.pendingReviewCount == 0)
                .accessibilityIdentifier("review.comments.pending.inspect")
                Spacer(minLength: 8)
                Text("\(model.pendingReviewCount)件")
                    .font(ReviewStyle.caption.monospacedDigit()).foregroundStyle(ReviewStyle.mutedText)
            }
            .font(ReviewStyle.body)
            .padding(.horizontal, 14).padding(.vertical, 9)
            Divider().overlay(ReviewStyle.separator)
            VStack(spacing: 10) {
                ReviewSearchField(text: $commentSearch).frame(height: 24)
                Picker("コメントの表示", selection: $commentFilter) {
                    Text("未完了 \(comments.filter { $0.status != "resolved" }.count)").tag(ReviewCommentFilter.active)
                    Text("確認待ち \(comments.filter { $0.status == "review" }.count)").tag(ReviewCommentFilter.review)
                    Text("すべて").tag(ReviewCommentFilter.all)
                }
                .pickerStyle(.segmented)
                // Native segments use light label text; the darker selection
                // surface keeps it readable while retaining keyboard behavior.
                .tint(ReviewStyle.sidebarSelection)
                .accentColor(ReviewStyle.sidebarSelection)
                .controlSize(.small)
                .labelsHidden()
                .accessibilityIdentifier("review.comments.filter")
            }
            .padding(12)
            Divider().overlay(ReviewStyle.separator)
            ScrollViewReader { proxy in
                ScrollView {
                    // Keep the focused draft mounted while scrollTo moves past
                    // pending edits; lazy remounts can loop focus and layout.
                    VStack(alignment: .leading, spacing: 0) {
                        if !model.pendingTextEdits.isEmpty { pendingTextList.id("pending-text") }
                        if let reanchor = model.reanchoringComment {
                            reanchorBanner(reanchor).padding(12).id("reanchor")
                        }
                        if model.draftAnchor != nil { draftEditor.padding(12).id("draft") }
                        ForEach(visibleComments) { comment in
                            NativeCommentCard(
                                model: model, comment: comment,
                                working: working,
                                onLocate: { if !model.isStale(comment) { navigation.reveal(comment.anchor) } },
                                onReanchor: {
                                    model.reanchor(comment)
                                    withAnimation { proxy.scrollTo("reanchor", anchor: .top) }
                                }
                            )
                            .id(comment.id)
                            Divider().overlay(ReviewStyle.separator).padding(.horizontal, 14)
                        }
                        if visibleComments.isEmpty && model.draftAnchor == nil && model.reanchoringComment == nil && model.pendingTextEdits.isEmpty {
                            emptyComments
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.draftAnchor) { anchor in
                    if anchor != nil { withAnimation { proxy.scrollTo("draft", anchor: .top) } }
                }
                .onChange(of: model.reanchoringComment?.id) { id in
                    if id != nil { withAnimation { proxy.scrollTo("reanchor", anchor: .top) } }
                }
                .onChange(of: model.pendingTextEdits.count) { count in
                    if count > 0 { withAnimation { proxy.scrollTo("pending-text", anchor: .top) } }
                }
            }
            Divider().overlay(ReviewStyle.separator)
            dispatchPanel
        }
        .background(ReviewStyle.sidebar)
    }

    private var emptyComments: some View {
        VStack(spacing: 14) {
            Image(systemName: commentSearch.isEmpty ? "text.bubble" : "magnifyingglass").font(.system(size: 28, weight: .light)).foregroundStyle(ReviewStyle.mutedText)
            Text(!commentSearch.isEmpty ? "一致するコメントはありません" : commentFilter == .review ? "確認待ちのコメントはありません" : "PDFからレビューを始める")
                .font(ReviewStyle.heading)
                .foregroundStyle(ReviewStyle.mutedText)
            Text(!commentSearch.isEmpty ? "検索する言葉や表示対象を変更してください。" : commentFilter == .review ? "Codexの修正が終わると、ここで確認できます。" : model.selectionMode == .text ? "修正する文章をドラッグで文字選択すると、\n文章の編集画面が開きます。\n数式はコメントで修正を依頼できます。" : "文章や図表をドラッグして囲み、\nコメントを追加できます。\n直接書き換えるときは「文章を修正」へ。")
                .font(.callout)
                .foregroundStyle(ReviewStyle.mutedText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 42)
        .padding(.horizontal, 12)
    }

    private var pendingPDFBanner: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Label(model.pendingTextEditsAreHistorical ? "保存した修正の記録 \(model.pendingTextEdits.count)件" : "PDF未反映 \(model.pendingTextEdits.count)件", systemImage: "doc.badge.clock")
                    .font(ReviewStyle.heading).foregroundStyle(ReviewStyle.accent)
                Spacer(minLength: 8)
                Button { model.restoreTextEdit() } label: { Image(systemName: "arrow.uturn.backward") }
                    .help("直前の文章修正を元に戻す")
                    .accessibilityLabel("直前の文章修正を元に戻す")
                    .accessibilityIdentifier("textEdit.undo")
                    .disabled(!model.canUndoTextEdit)
                Button("PDFを更新") { model.build() }
                    .disabled(working)
                    .accessibilityIdentifier("textEdit.pending.build")
            }
            .controlSize(.small)
            Text(model.pendingTextEditsAreHistorical
                 ? "原稿が変更されています。一覧は以前の修正記録です。PDFを更新して現在の内容を確認してください。"
                 : job?.status == "running" ? "原稿は保存済みです。PDFを更新しています…" : "原稿を保存しました。PDFは未更新です")
                .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(ReviewStyle.selectionFill)
        .accessibilityIdentifier("textEdit.pending.banner")
    }

    private var pendingTextList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.pendingTextEditsAreHistorical ? "以前に保存した修正 \(model.pendingTextEdits.count)件" : "PDF未反映の文章 \(model.pendingTextEdits.count)件").font(ReviewStyle.heading)
                .accessibilityIdentifier("textEdit.pending.heading")
            ForEach(model.pendingTextEdits) { pending in
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Label(model.pendingTextEditsAreHistorical ? "以前に保存した修正" : "原稿に保存済み", systemImage: model.pendingTextEditsAreHistorical ? "clock" : "checkmark.circle")
                            .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.accent)
                        Spacer(minLength: 8)
                        Button("再編集") { model.reeditPendingText(pending) }
                            .controlSize(.small).disabled(!model.canReeditPendingText)
                            .help(model.pendingTextEditsAreHistorical
                                  ? "現在の原稿とは異なる可能性があります。PDFを更新して最新の文章を選択してください。"
                                  : "現在の原稿に保存された文章を編集します。入力中のコメントは先に保存するか閉じてください")
                            .accessibilityIdentifier("textEdit.pending.reedit.\(pending.id)")
                    }
                    Text("\(pending.file):\(pending.line)").font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
                        .lineLimit(1).truncationMode(.middle)
                    Text(pending.original).font(ReviewStyle.body).foregroundStyle(ReviewStyle.mutedText).lineLimit(3).textSelection(.enabled)
                    Image(systemName: "arrow.down").font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText).accessibilityHidden(true)
                    Text(pending.replacement).font(ReviewStyle.body).lineLimit(4).textSelection(.enabled)
                }
                .padding(10)
                .background(ReviewStyle.selectionFill, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityIdentifier("textEdit.pending.\(pending.id)")
            }
            Divider().overlay(ReviewStyle.separator)
        }
        .padding(12)
    }

    private func reanchorBanner(_ comment: ReviewComment) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("対象箇所を選び直す", systemImage: "scope").font(.headline)
                Spacer()
                Button("取消") { model.reanchoringComment = nil }.font(.caption)
            }
            Text("最新のPDFで、対象の文章や図表をドラッグして囲んでください。元のコメントを引き継ぎます。")
                .font(.callout)
                .foregroundStyle(ReviewStyle.mutedText)
            Text(comment.text).font(.callout).lineLimit(3)
        }
        .padding(14)
        .background(ReviewStyle.selectionFill, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(ReviewStyle.accent, lineWidth: 2))
    }

    private var draftEditor: some View {
        NativeDraftEditor(model: model, working: working)
    }

    private var dispatchPanel: some View {
        VStack(spacing: 10) {
            HStack {
                Toggle("表示中の修正対象を選択", isOn: Binding(
                    get: { !visibleEligibleIDs.isEmpty && visibleEligibleIDs.isSubset(of: model.selectedCommentIDs) },
                    set: { selected in
                        if selected { model.selectedCommentIDs.formUnion(visibleEligibleIDs) }
                        else { model.selectedCommentIDs.subtract(visibleEligibleIDs) }
                    }
                ))
                .toggleStyle(.checkbox)
                .font(ReviewStyle.caption)
                .disabled(working || visibleEligibleIDs.isEmpty)
                Spacer(minLength: 4)
                Text(hiddenSelectionCount > 0 ? "\(model.selectedCommentIDs.count)件・非表示\(hiddenSelectionCount)件" : "\(model.selectedCommentIDs.count)件")
                    .font(.caption).foregroundStyle(ReviewStyle.mutedText)
            }
            Button { model.revise() } label: {
                Label(working ? "処理中…" : "Codexで修正", systemImage: "arrow.up")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 2)
            }
            .buttonStyle(ReviewPrimaryButtonStyle())
            .controlSize(.large)
            .accessibilityLabel("選択したコメントをCodexへ送って修正")
            .accessibilityIdentifier("review.revise")
            .disabled(!model.canDispatchComments)
            if model.hasCommentDraft {
                Text("入力中のコメントを保存するか閉じると、Codexへ依頼できます。")
                    .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if !model.pendingTextEdits.isEmpty || comments.contains(where: { model.isStale($0) && model.canReviseComment($0) }) {
                Text("保存された引用・範囲画像を使い、最新の原稿を修正します。PDFの更新や位置の選び直しは不要です。")
                    .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .background(ReviewStyle.sidebar)
    }

    private func jobPanel(_ job: ReviewJob) -> some View {
        VStack(spacing: 0) {
            Divider().overlay(ReviewStyle.separator)
            HStack(spacing: 10) {
                if job.status == "running" { ProgressView().controlSize(.small) }
                else { Image(systemName: job.status == "completed" ? "checkmark.circle.fill" : "exclamationmark.circle").foregroundStyle(job.status == "completed" ? ReviewStyle.success : ReviewStyle.warning) }
                Text(jobTitle(job)).font(.callout.weight(.medium))
                if job.status == "running" { Text(job.phase).font(.caption).foregroundStyle(ReviewStyle.mutedText).lineLimit(1) }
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
                        if let error = job.error, !error.isEmpty { Text(error).foregroundStyle(ReviewStyle.danger).font(.callout) }
                        if let summary = job.summary, !summary.isEmpty { Text(reviewPlainText(summary)).font(.callout).textSelection(.enabled) }
                        Text(job.log.isEmpty ? "実行を準備しています…" : job.log.suffix(100).joined(separator: "\n"))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(ReviewStyle.mutedText)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
                .frame(maxHeight: 180)
            }
        }
        .background(ReviewStyle.toolbar)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Image(systemName: model.backendRecoveryNeeded ? "exclamationmark.circle" : "doc.text")
                .accessibilityHidden(true)
            Text(model.statusMessage.isEmpty ? "準備完了" : model.statusMessage)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if job != nil {
                Button(logsExpanded ? "ログを閉じる" : "ログ") { logsExpanded.toggle() }
                    .buttonStyle(.borderless).accessibilityLabel("処理ログを表示／非表示")
            }
            if model.backendRecoveryNeeded && model.errorMessage == nil {
                Button("再接続") { model.restartBackend() }
                    .buttonStyle(.link)
                    .disabled(model.startingBackend)
            }
            if let url = model.lastExportedURL {
                Button("ZIPをFinderで表示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .buttonStyle(.link)
            }
            if let project { Text(project.engine == "auto" ? "自動" : project.engine).foregroundStyle(ReviewStyle.mutedText) }
        }
        .font(.caption)
        .foregroundStyle(ReviewStyle.mutedText)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(ReviewStyle.panel)
    }

    private var textEditStatus: some View {
        HStack(spacing: 10) {
            Image(systemName: project?.pdfStale == true ? "doc.badge.clock" : "checkmark.circle")
                .foregroundStyle(project?.pdfStale == true ? ReviewStyle.warning : ReviewStyle.mutedText)
            Text(project?.pdfStale == true
                 ? (job?.status == "running" ? "原稿は保存済みです。PDFを更新しています…" : "原稿を保存しました。PDFは未更新です")
                 : "文章の修正を保存し、PDFを更新しました。")
                .font(ReviewStyle.caption)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button("直前の文章修正を元に戻す") { model.restoreTextEdit() }
                .controlSize(.small)
                .disabled(!model.canUndoTextEdit)
                .accessibilityIdentifier("textEdit.undo")
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(ReviewStyle.panel)
        .accessibilityIdentifier("textEdit.status")
    }

    private var sourceSheet: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.sourceTitle).font(.headline)
                    Text("LaTeXソース · 読み取り専用").font(.caption).foregroundStyle(ReviewStyle.mutedText)
                }
                Spacer()
                Button("閉じる") { model.showingSource = false }.keyboardShortcut(.cancelAction)
            }
            .padding(20)
            Divider().overlay(ReviewStyle.separator)
            ScrollView([.horizontal, .vertical]) {
                Text(model.sourceText)
                    .font(.system(size: 13, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(20)
            }
            .background(ReviewStyle.textSurface)
        }
        .frame(width: min(800, (NSScreen.main?.visibleFrame.width ?? 960) - 80), height: min(590, (NSScreen.main?.visibleFrame.height ?? 720) - 100))
        .reviewTheme()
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
                    .font(.system(size: 32, weight: .light)).foregroundStyle(ReviewStyle.accent)
                VStack(alignment: .leading, spacing: 6) {
                    Text("原稿一式をZIPに書き出す").font(.title2.weight(.semibold))
                    Text("相手が編集できるように、原稿・画像・最新PDFと組版手順をまとめます。")
                        .font(.callout).foregroundStyle(ReviewStyle.mutedText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(20)
            Divider().overlay(ReviewStyle.separator)
            if let preview = model.projectExport {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(ReviewStyle.success)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(preview.pdf.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                            Text("最新PDF・必ず含める").font(.caption).foregroundStyle(ReviewStyle.mutedText)
                        }
                        Spacer()
                        Text(size(preview.pdf.size)).font(.caption.monospacedDigit()).foregroundStyle(ReviewStyle.mutedText)
                    }
                    .padding(12)
                    .background(ReviewStyle.mutedText.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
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
                                            Text("メイン原稿・必須").font(.caption2).foregroundStyle(ReviewStyle.mutedText)
                                        }
                                    }
                                    Spacer(minLength: 10)
                                    Text(size(file.size)).font(.caption.monospacedDigit()).foregroundStyle(ReviewStyle.mutedText)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 8)
                                Divider().overlay(ReviewStyle.separator)
                            }
                        }
                    }
                    .frame(height: 245)
                    .background(ReviewStyle.textSurface, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ReviewStyle.separator))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("選択した原稿 \(selectedCount)件 ＋ PDF　\(size(selectedBytes))（圧縮前）")
                            .font(.callout.monospacedDigit())
                        Text("アプリのコメント・処理ログは含みません。原稿内に記載したコメントはそのまま含まれます。")
                            .font(.caption).foregroundStyle(ReviewStyle.mutedText).fixedSize(horizontal: false, vertical: true)
                    }
                    if !preview.warnings.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(Array(preview.warnings.enumerated()), id: \.offset) { _, warning in
                                    Text(warning).font(.caption).foregroundStyle(ReviewStyle.mutedText)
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
                                .font(.callout).foregroundStyle(ReviewStyle.danger)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 70)
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 16)
            }
            Divider().overlay(ReviewStyle.separator)
            HStack {
                if model.busy {
                    ProgressView().controlSize(.small)
                    Text("ZIPを作成しています…").font(.callout).foregroundStyle(ReviewStyle.mutedText)
                }
                Spacer()
                Button("キャンセル") { model.closeProjectExport() }
                    .keyboardShortcut(.cancelAction).disabled(locked)
                Button("保存先を選ぶ…") { model.saveProjectExportPanel() }
                    .buttonStyle(ReviewPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(locked || model.projectExport == nil)
            }
            .padding(16)
        }
        .frame(width: 650)
        .reviewTheme()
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
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(target, systemImage: "square.and.pencil").font(ReviewStyle.heading)
                Spacer()
                Button { model.closeDraft() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("入力を閉じる")
                    .accessibilityLabel("コメントの入力を閉じる")
            }
            if let quote = model.draftAnchor?.quote, !quote.isEmpty {
                Text(quote).font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText).lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 9)
                    .overlay(alignment: .leading) { Rectangle().fill(ReviewStyle.accent.opacity(0.45)).frame(width: 2) }
            }
            if let image = draftImage {
                Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 120)
                    .padding(6).background(.white, in: RoundedRectangle(cornerRadius: 4))
                    .accessibilityLabel("選択したPDFの範囲")
            }
            if let notice = model.draftSourceNotice {
                Text(notice).font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
                    .accessibilityIdentifier("review.draft.sourceDeferred")
            } else if let source = model.draftSource, !source.file.isEmpty {
                Button { model.showSource(source) } label: {
                    Label("\(source.file):\(source.line)" + (source.confidence == "low" ? " · 候補" : ""), systemImage: "doc.text")
                        .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.link).font(.caption)
            }
            Text("修正したい内容").font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
            TextEditor(text: $model.draftText)
                .font(ReviewStyle.body)
                .scrollContentBackground(.hidden)
                .padding(7)
                .frame(minHeight: 120, maxHeight: 180)
                .background(ReviewStyle.textSurface, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ReviewStyle.separator))
                .focused($editorFocused)
                .accessibilityLabel("修正指示")
                .accessibilityIdentifier("review.draft.text")
            HStack {
                Text("⌘ Returnで保存").font(.caption).foregroundStyle(ReviewStyle.mutedText)
                Spacer()
                Button(model.editingCommentID == nil ? "コメントを保存" : "変更を保存") { model.saveComment() }
                    .buttonStyle(ReviewPrimaryButtonStyle())
                    .controlSize(.small)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(working || model.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(ReviewStyle.textSurface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ReviewStyle.accent.opacity(0.3)))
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
    @State private var hovered = false

    private var stale: Bool { model.isStale(comment) }
    private var selectable: Bool { !working && model.canReviseComment(comment) }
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
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Toggle("修正対象に選ぶ", isOn: Binding(
                    get: { selected },
                    set: { value in
                        if value { model.selectedCommentIDs.insert(comment.id) }
                        else { model.selectedCommentIDs.remove(comment.id) }
                    }
                ))
                .toggleStyle(.checkbox).labelsHidden().controlSize(.small)
                .disabled(!selectable)
                .accessibilityLabel(location + "のコメントを修正対象に選ぶ")
                Button(location, action: onLocate)
                    .font(ReviewStyle.caption.weight(.medium))
                    .buttonStyle(.borderless)
                    .disabled(stale || comment.anchor.kind == "document")
                Spacer(minLength: 3)
                Label(status, systemImage: statusSymbol)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(statusColor)
                Menu {
                    Button("コメントを編集") { model.edit(comment) }
                    if stale { Button("位置を選び直す", action: onReanchor) }
                    if comment.status == "resolved" {
                        Button("未完了に戻す") { model.reopen(comment) }
                    }
                    Divider().overlay(ReviewStyle.separator)
                    Button("コメントを削除", role: .destructive) { model.delete(comment) }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .frame(width: 20)
                .help("コメントの操作")
                .accessibilityLabel("コメントの操作")
                .disabled(working)
            }
            if comment.status != "resolved" {
                HStack {
                    Spacer(minLength: 0)
                    Button { model.resolve(comment) } label: {
                        Label("確認済みにする", systemImage: "checkmark")
                    }
                    .font(ReviewStyle.caption.weight(.medium))
                    .buttonStyle(ReviewPrimaryButtonStyle())
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(working)
                    .help("このコメントを確認済みにします")
                    .accessibilityIdentifier("review.comment.resolve.\(comment.id)")
                }
            }
            Text(comment.text)
                .font(ReviewStyle.body)
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { model.startCommentReview(comment) } label: {
                Label(comment.status == "review" || !(comment.result?.isEmpty ?? true) ? "修正内容を確認" : "コメントを確認", systemImage: "eye")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(ReviewStyle.body)
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!model.canOpenCommentReview)
            .help("PDFを表示したまま、コメントと修正内容を確認します")
            .accessibilityIdentifier("review.comment.inspect.\(comment.id)")
            if !comment.anchor.quote.isEmpty {
                Text(comment.anchor.quote)
                    .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText).lineLimit(2)
                    .padding(.leading, 8)
                    .overlay(alignment: .leading) { Rectangle().fill(ReviewStyle.separator).frame(width: 2) }
                    .help(comment.anchor.quote)
            }
            if let source = model.sourceForComment(comment), !source.file.isEmpty {
                Button { model.showSource(source) } label: {
                    Label("\(source.file):\(source.line)" + (source.confidence == "low" ? " · 候補" : ""), systemImage: "doc.text")
                        .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(ReviewStyle.mutedText)
            }
            if model.sourceMappingIsDeferred(for: comment.anchor) {
                Text(model.sourceMappingNotice(for: comment.anchor))
                    .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
            }
            if stale && comment.status != "resolved" {
                VStack(alignment: .leading, spacing: 5) {
                    Label("以前のPDFへのコメント", systemImage: "text.bubble")
                        .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
                    if model.canReviseComment(comment) {
                        Text("保存された引用・範囲画像を使って、そのままCodexへ依頼できます。")
                            .font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
                    }
                    Button(model.canReviseComment(comment) ? "位置を選び直す（任意）" : "位置を選び直す", action: onReanchor)
                        .buttonStyle(.borderless).font(ReviewStyle.caption)
                        .help(model.canReviseComment(comment)
                              ? "現在のPDF上でも位置を表示したい場合に選び直します。修正依頼には不要です。"
                              : "現在のPDFで対象を選び、修正に必要な引用や画像を追加します。")
                        .disabled(working)
                }
            }
            if let reason = comment.reviseBlockedReason, !model.canReviseComment(comment), comment.status != "resolved" {
                Text(reason).font(ReviewStyle.caption).foregroundStyle(ReviewStyle.mutedText)
            }
            if let result = comment.result, !result.isEmpty {
                DisclosureGroup("Codexの対応", isExpanded: $resultExpanded) {
                    Text(reviewPlainText(result))
                        .font(ReviewStyle.caption).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 5)
                }
                .font(ReviewStyle.caption)
            }
            HStack {
                Button("編集") { model.edit(comment) }
                    .foregroundStyle(ReviewStyle.mutedText)
                Spacer()
                if comment.status == "resolved" {
                    Button("未完了に戻す") { model.reopen(comment) }
                }
            }
            .font(ReviewStyle.caption).buttonStyle(.borderless).disabled(working)
        }
        .padding(.horizontal, 14).padding(.vertical, 13)
        .background(selected ? ReviewStyle.selectionFill : hovered ? ReviewStyle.cardHover : ReviewStyle.card)
        .onHover { hovered = $0 }
        .overlay(alignment: .leading) {
            if selected { Rectangle().fill(ReviewStyle.accent).frame(width: 2) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("review.comment.\(comment.id)")
    }

    private var statusSymbol: String {
        switch comment.status {
        case "running": return "arrow.triangle.2.circlepath"
        case "review": return "circle.dotted"
        case "resolved": return "checkmark.circle"
        case "failed": return "exclamationmark.circle"
        default: return "circle"
        }
    }
    private var statusColor: Color {
        switch comment.status {
        case "failed": return ReviewStyle.danger
        case "review": return ReviewStyle.warning
        case "running": return ReviewStyle.mutedText
        case "resolved": return ReviewStyle.success
        default: return ReviewStyle.mutedText
        }
    }

}

func reviewPlainText(_ value: String) -> String {
    value.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        .replacingOccurrences(of: #"`([^`]+)`"#, with: "$1", options: .regularExpression)
}
