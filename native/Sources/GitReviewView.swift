import AppKit
import SwiftUI

struct ProjectGitStatus: Decodable {
    struct Author: Decodable { var name: String; var email: String }
    struct Change: Decodable, Identifiable {
        var path: String
        var code: String
        var staged: Bool
        var selectable: Bool
        var blockedReason: String?
        var id: String { path }
        var label: String {
            if code == "??" { return "追加" }
            if code.contains("D") { return "削除" }
            if code.contains("R") { return "移動" }
            if code.contains("A") { return "追加" }
            return "変更"
        }
    }
    struct Commit: Decodable, Identifiable {
        var id: String
        var shortId: String
        var message: String
        var author: String
        var date: String
    }
    var available: Bool
    var initialized: Bool
    var blockedReason: String?
    var branch: String?
    var head: String?
    var detached: Bool
    var clean: Bool
    var indexDirty: Bool
    var conflicts: Bool
    var snapshot: String
    var author: Author
    var changes: [Change]
    var branches: [String]
    var history: [Commit]
}

struct ProjectGitDiff: Decodable {
    var text: String
    var binary: Bool
    var truncated: Bool
}

@MainActor
struct GitReviewSheet: View {
    @ObservedObject var model: ReviewModel
    @State private var tab: GitTab = .changes
    @State private var selectedHistory: String?
    @State private var selectedBranch = ""
    @State private var authorExpanded = false

    private var status: ProjectGitStatus? { model.gitState }
    private var locked: Bool { model.busy || model.gitWorking || model.gitLoading }
    private var missingAuthor: Bool {
        (status?.author.name.isEmpty ?? true) || (status?.author.email.isEmpty ?? true)
    }
    private var selectable: Set<String> { Set(status?.changes.filter(\.selectable).map(\.path) ?? []) }
    private var branchBlocked: Bool { locked || model.gitBranchBlockedReason != nil || status?.head == nil }
    private var sheetSize: CGSize {
        let available = (NSApp.mainWindow?.screen ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width: 1100, height: 820)
        return CGSize(width: max(620, min(940, available.width - 64)),
                      height: max(440, min(690, available.height - 100)))
    }
    private var listHeight: CGFloat { max(120, sheetSize.height - 420) }
    private var sidebarColor: Color { ReviewStyle.window }
    private var contentColor: Color { ReviewStyle.card }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let error = model.gitError {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(ReviewStyle.warning)
                    ScrollView {
                        Text(verbatim: error).font(.system(size: 12)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 66)
                    Button { model.gitError = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help("エラー表示を閉じる")
                        .accessibilityLabel("エラー表示を閉じる")
                        .accessibilityIdentifier("git.error.dismiss")
                }
                .padding(12).background(ReviewStyle.warning.opacity(0.08))
                .accessibilityIdentifier("git.error.message")
                Divider()
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .font(.system(size: 13))
        .controlSize(.small)
        .background(sidebarColor)
        .reviewTheme()
        .frame(width: sheetSize.width, height: sheetSize.height)
        .interactiveDismissDisabled(model.gitWorking)
        .onChange(of: tab) { _ in
            // A diff belongs to its selected row, not to the newly opened tab.
            model.clearGitDiff()
            selectedHistory = nil
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 17, weight: .medium)).foregroundStyle(ReviewStyle.mutedText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("原稿のGit管理").font(.system(size: 13, weight: .semibold))
                Text(model.state?.project?.root ?? "")
                    .font(.caption).foregroundStyle(ReviewStyle.mutedText).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if let status, status.initialized {
                Label(status.detached ? "ブランチ未選択" : status.branch ?? "最初のコミット前", systemImage: "arrow.triangle.branch")
                    .font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(ReviewStyle.mutedText)
                    .frame(maxWidth: 240, alignment: .trailing)
                    .accessibilityIdentifier("git.currentBranch")
            }
            Button {
                model.performGitAction { try await model.refreshGit() }
            } label: { Label("更新", systemImage: "arrow.clockwise") }
                .disabled(model.gitLoading || model.gitWorking)
                .help("Gitの状態を更新")
                .accessibilityLabel("Gitの状態を更新")
                .accessibilityIdentifier("git.refresh")
        }.padding(.horizontal, 18).padding(.vertical, 14).background(ReviewStyle.toolbar)
    }

    @ViewBuilder private var content: some View {
        if let status {
            if let reason = status.blockedReason {
                unavailable(reason)
            } else if !status.available {
                unavailable("Gitが見つかりません。Gitをインストールし、アプリを開き直してください。")
            } else if !status.initialized {
                introduction
            } else {
                VStack(spacing: 0) {
                    HStack {
                        Picker("Gitの表示", selection: $tab) {
                            ForEach(GitTab.allCases) { value in Text(value.title).tag(value) }
                        }.pickerStyle(.segmented).labelsHidden().frame(width: 270)
                            .accessibilityIdentifier("git.tabs")
                        Spacer()
                        Label(status.clean ? "すべて記録済み" : "未記録の変更 \(status.changes.count)件",
                              systemImage: status.clean ? "checkmark.circle" : "pencil.circle")
                            .font(.system(size: 11)).foregroundStyle(status.clean ? ReviewStyle.success : ReviewStyle.mutedText)
                            .lineLimit(1)
                    }.padding(.horizontal, 18).padding(.vertical, 10)
                    Divider()
                    switch tab {
                    case .changes: changesPane
                    case .history: historyPane
                    case .branches: branchesPane
                    }
                }
            }
        } else if model.gitLoading {
            ProgressView("Gitの状態を確認しています…")
        } else {
            unavailable("Gitの状態を読み込めませんでした。「更新」で再試行してください。")
        }
    }

    private func unavailable(_ reason: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "folder.badge.questionmark").font(.system(size: 28, weight: .light)).foregroundStyle(ReviewStyle.mutedText)
                .accessibilityHidden(true)
            Text("この原稿ではGit操作を開始できません").font(.system(size: 13, weight: .semibold))
            Text(verbatim: reason).foregroundStyle(ReviewStyle.mutedText).multilineTextAlignment(.center)
                .textSelection(.enabled).frame(maxWidth: 610)
        }.padding(28)
    }

    private var introduction: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label("原稿の変更を、区切りごとに記録します", systemImage: "clock.arrow.circlepath")
                    .font(.system(size: 13, weight: .semibold))
                Text("原稿フォルダにGitリポジトリを作成します。修正後のPDFを確認し、原稿や画像を選んでコミットできます。試したい変更は、別のブランチで進められます。")
                    .foregroundStyle(ReviewStyle.mutedText).fixedSize(horizontal: false, vertical: true)
                authorFields
                Text("作者名とメールアドレスはコミットの履歴に残ります。設定はこの原稿フォルダに保存します。")
                    .font(.caption).foregroundStyle(ReviewStyle.mutedText)
                Button("Git管理を開始") {
                    model.performGitAction { try await model.initializeGit(name: model.gitAuthorName, email: model.gitAuthorEmail) }
                }.buttonStyle(ReviewPrimaryButtonStyle())
                    .disabled(locked || model.gitAuthorName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.gitAuthorEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("git.initialize")
                Text("GitHubへのアップロードは行いません。アプリのコメント・処理ログ・生成途中のファイルは記録対象から除外します。")
                    .font(.caption).foregroundStyle(ReviewStyle.mutedText).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: 500, alignment: .leading).padding(28)
                .frame(maxWidth: .infinity)
        }
    }

    private var changesPane: some View {
        HSplitView {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Toggle("すべて選択", isOn: Binding(
                            get: { !selectable.isEmpty && selectable.isSubset(of: model.selectedGitPaths) },
                            set: { model.selectedGitPaths = $0 ? selectable : [] }
                        )).toggleStyle(.checkbox).disabled(locked || selectable.isEmpty)
                        Spacer()
                        Text("\(model.selectedGitPaths.count)件選択").font(.caption).foregroundStyle(ReviewStyle.mutedText)
                    }
                    changeList.frame(height: listHeight)
                    if status?.indexDirty == true || status?.conflicts == true {
                        Text(status?.conflicts == true ? "競合を解決してからコミットしてください。" : "外部でステージした変更があります。外部のGitツールでコミットするか、ステージを解除してから操作してください。")
                            .font(.caption).foregroundStyle(ReviewStyle.warning).fixedSize(horizontal: false, vertical: true)
                    }
                    if status?.detached == true {
                        Text(status?.clean == true
                             ? "ブランチが選ばれていません。「ブランチ」で作業ブランチを作成してからコミットしてください。"
                             : "ブランチが選ばれていません。変更を残したまま外部のGitツールで現在位置からブランチを作成し、「更新」してください。")
                            .font(.caption).foregroundStyle(ReviewStyle.warning).fixedSize(horizontal: false, vertical: true)
                    }
                    authorSettings
                    Divider().padding(.vertical, 2)
                    Text("コミットメッセージ").font(.system(size: 11, weight: .semibold)).foregroundStyle(ReviewStyle.mutedText)
                    TextField("例：第2章の説明と図を更新", text: $model.gitCommitMessage)
                        .textFieldStyle(.roundedBorder).disabled(locked)
                        .accessibilityLabel("コミットメッセージ")
                        .accessibilityIdentifier("git.commit.message")
                    Button("選択したファイルをコミット") {
                        model.performGitAction { try await model.commitGit(message: model.gitCommitMessage, paths: model.selectedGitPaths) }
                    }.buttonStyle(ReviewPrimaryButtonStyle())
                        .disabled(locked || missingAuthor || model.selectedGitPaths.isEmpty || model.gitCommitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || status?.indexDirty == true || status?.conflicts == true || status?.detached == true)
                        .accessibilityIdentifier("git.commit")
                }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minWidth: 270, idealWidth: 320, maxWidth: 370)
            .background(sidebarColor)
            differencePane.frame(minWidth: 300)
        }
    }

    private var changeList: some View {
        ScrollView {
            if status?.changes.isEmpty == true {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle").font(.system(size: 24, weight: .light)).foregroundStyle(ReviewStyle.success)
                        .accessibilityHidden(true)
                    Text("未記録の変更はありません").font(.callout)
                    Text("原稿を修正したら「更新」で確認できます。")
                        .font(.caption).foregroundStyle(ReviewStyle.mutedText)
                }.frame(maxWidth: .infinity).padding(.vertical, 28)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(status?.changes ?? []) { file in
                        HStack(alignment: .top, spacing: 8) {
                            Toggle("\(file.path)をコミット対象に選ぶ", isOn: Binding(
                                get: { model.selectedGitPaths.contains(file.path) },
                                set: { if $0 { model.selectedGitPaths.insert(file.path) } else { model.selectedGitPaths.remove(file.path) } }
                            )).toggleStyle(.checkbox).labelsHidden().disabled(locked || !file.selectable)
                            Button {
                                model.performGitAction { try await model.loadGitDiff(path: file.path) }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: file.path).font(.system(size: 12, design: .monospaced))
                                        .lineLimit(2).truncationMode(.middle).foregroundStyle(ReviewStyle.text)
                                    Text(file.blockedReason ?? file.label).font(.system(size: 11))
                                        .foregroundStyle(file.selectable ? ReviewStyle.mutedText : ReviewStyle.warning)
                                        .fixedSize(horizontal: false, vertical: true)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(model.gitWorking || !file.selectable)
                                .accessibilityLabel("\(file.path)の差分を表示")
                        }.padding(.horizontal, 10).padding(.vertical, 8)
                            .background(model.gitDiffTitle == file.path ? ReviewStyle.selectionFill : Color.clear)
                            .overlay(alignment: .leading) {
                                if model.gitDiffTitle == file.path { Rectangle().fill(ReviewStyle.accent).frame(width: 2) }
                            }
                        Divider().padding(.leading, 32)
                    }
                }
            }
        }.frame(maxHeight: .infinity)
            .background(contentColor)
            .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    private var authorFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("作者名", text: $model.gitAuthorName)
                .accessibilityLabel("作者名").accessibilityIdentifier("git.author.name")
            TextField("メールアドレス", text: $model.gitAuthorEmail)
                .accessibilityLabel("作者のメールアドレス").accessibilityIdentifier("git.author.email")
        }.textFieldStyle(.roundedBorder).disabled(locked)
    }

    private var authorSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                authorExpanded.toggle()
                if authorExpanded, let author = status?.author {
                    model.gitAuthorName = author.name; model.gitAuthorEmail = author.email
                }
            } label: {
                HStack {
                    Text(missingAuthor ? "コミットの作者を設定" : "作者：\(status?.author.name ?? "")")
                        .lineLimit(1).truncationMode(.middle)
                    Image(systemName: authorExpanded || missingAuthor ? "chevron.up" : "chevron.down")
                }.font(.caption)
            }.buttonStyle(.link).disabled(locked)
            if authorExpanded || missingAuthor {
                authorFields
                HStack {
                    Text("この原稿に保存します").font(.caption2).foregroundStyle(ReviewStyle.mutedText)
                    Spacer()
                    Button("作者を保存") {
                        model.performGitAction {
                            try await model.initializeGit(name: model.gitAuthorName, email: model.gitAuthorEmail)
                            authorExpanded = false
                        }
                    }.controlSize(.small)
                        .disabled(locked || model.gitAuthorName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.gitAuthorEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var historyPane: some View {
        HSplitView {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("コミット履歴").font(.system(size: 11, weight: .semibold)).foregroundStyle(ReviewStyle.mutedText)
                    if status?.history.isEmpty == true {
                        Text("最初のコミットを作成すると、ここに履歴が表示されます。")
                            .font(.callout).foregroundStyle(ReviewStyle.mutedText)
                        Spacer()
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 1) {
                                ForEach(status?.history ?? []) { commit in
                                    Button {
                                        selectedHistory = commit.id
                                        model.performGitAction { try await model.loadGitDiff(commit: commit.id) }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(verbatim: commit.message).font(.system(size: 13, weight: .medium)).lineLimit(3)
                                            Text("\(commit.shortId) · \(commit.author)").font(.caption).foregroundStyle(ReviewStyle.mutedText)
                                            Text(formattedDate(commit.date)).font(.system(size: 11)).foregroundStyle(ReviewStyle.mutedText)
                                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 9)
                                            .background(selectedHistory == commit.id ? ReviewStyle.selectionFill : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(selectedHistory == commit.id ? ReviewStyle.accent : Color.clear, lineWidth: 2))
                                            .contentShape(Rectangle())
                                    }.buttonStyle(.plain).disabled(model.gitWorking)
                                }
                            }
                        }.frame(height: listHeight)
                            .background(contentColor)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                    Divider()
                    Text("過去の原稿から作業を始める").font(.system(size: 11, weight: .semibold)).foregroundStyle(ReviewStyle.mutedText)
                    Text("履歴を選び、新しいブランチを作成します。現在のブランチと履歴は残ります。")
                        .font(.caption).foregroundStyle(ReviewStyle.mutedText).fixedSize(horizontal: false, vertical: true)
                    TextField("codex/revision", text: $model.gitBranchName).textFieldStyle(.roundedBorder).disabled(locked)
                        .accessibilityLabel("過去の履歴から作るブランチ名")
                    branchExplanation
                    Button("この履歴からブランチを作成") {
                        guard let commit = selectedHistory else { return }
                        model.performGitAction { try await model.createGitBranch(name: model.gitBranchName, from: commit) }
                    }.disabled(branchBlocked || selectedHistory == nil || model.gitBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("git.branch.fromHistory")
                }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minWidth: 270, idealWidth: 320, maxWidth: 370)
            .background(sidebarColor)
            differencePane.frame(minWidth: 300)
        }
    }

    private var branchesPane: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 10) {
                Text("ローカルブランチ").font(.system(size: 11, weight: .semibold)).foregroundStyle(ReviewStyle.mutedText)
                List(selection: $selectedBranch) {
                    ForEach(status?.branches ?? [], id: \.self) { branch in
                        HStack {
                            Label(branch, systemImage: "arrow.triangle.branch").lineLimit(2)
                            Spacer()
                            if branch == status?.branch { Text("現在").font(.system(size: 11)).foregroundStyle(ReviewStyle.mutedText) }
                        }.tag(branch).padding(.vertical, 3)
                    }
                }.listStyle(.inset).disabled(locked)
                    .accessibilityLabel("ローカルブランチ")
                Button("選択したブランチに切り替え") {
                    model.performGitAction { try await model.switchGitBranch(to: selectedBranch) }
                }.disabled(branchBlocked || selectedBranch.isEmpty || selectedBranch == status?.branch)
                    .accessibilityIdentifier("git.branch.switch")
            }.padding(14).frame(minWidth: 270, idealWidth: 320, maxWidth: 370)
                .background(sidebarColor)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Label("新しい作業ブランチ", systemImage: "arrow.triangle.branch").font(.system(size: 13, weight: .semibold))
                    Text("現在のコミットからブランチを作成し、そのブランチに切り替えます。変更を記録してから、別の作業を始められます。")
                        .foregroundStyle(ReviewStyle.mutedText).fixedSize(horizontal: false, vertical: true)
                    TextField("codex/revision", text: $model.gitBranchName)
                        .textFieldStyle(.roundedBorder).disabled(locked)
                        .accessibilityLabel("新しい作業ブランチ名").accessibilityIdentifier("git.branch.name")
                    Button("ブランチを作成して切り替え") {
                        model.performGitAction { try await model.createGitBranch(name: model.gitBranchName) }
                    }.buttonStyle(ReviewPrimaryButtonStyle())
                        .disabled(branchBlocked || model.gitBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("git.branch.create")
                    branchExplanation
                    Divider()
                    Text("切り替え後は、そのブランチの原稿からPDFを再生成します。既存コメントは残ります。ページの位置は最新のPDFで選び直してください。")
                        .font(.system(size: 11)).foregroundStyle(ReviewStyle.mutedText).fixedSize(horizontal: false, vertical: true)
                }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(minWidth: 300).background(contentColor)
        }
    }

    @ViewBuilder private var branchExplanation: some View {
        if let reason = model.gitBranchBlockedReason {
            Text(reason).font(.caption).foregroundStyle(ReviewStyle.warning).fixedSize(horizontal: false, vertical: true)
        } else if status?.head == nil {
            Text("最初のコミットを作成してから、ブランチを作成してください。")
                .font(.caption).foregroundStyle(ReviewStyle.mutedText)
        }
    }

    private var differencePane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(model.gitDiffTitle.isEmpty ? "差分プレビュー" : model.gitDiffTitle)
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Spacer()
                if model.gitDiffLoading { ProgressView().controlSize(.small) }
            }.padding(12)
            Divider()
            if let difference = model.gitDiff {
                if difference.binary || difference.truncated {
                    Text(difference.binary ? "画像などのバイナリファイルの変更を含みます。" : "差分が大きいため、一部を表示しています。")
                        .font(.system(size: 11)).foregroundStyle(ReviewStyle.mutedText).padding(12)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider()
                }
                GeometryReader { viewport in
                    ScrollView([.horizontal, .vertical]) {
                        Text(verbatim: difference.text.isEmpty ? "表示できるテキスト差分はありません。" : difference.text)
                            .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            .lineSpacing(2)
                            .fixedSize(horizontal: true, vertical: true)
                            .padding(14)
                            .frame(minWidth: viewport.size.width, minHeight: viewport.size.height, alignment: .topLeading)
                    }
                    .background(ReviewStyle.viewport)
                    .accessibilityIdentifier("git.diff")
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "doc.text.magnifyingglass").font(.system(size: 28, weight: .light)).foregroundStyle(ReviewStyle.mutedText)
                        .accessibilityHidden(true)
                    Text(tab == .history ? "コミットを選ぶと変更内容を表示します" : "ファイル名を選ぶと変更内容を表示します")
                        .font(.system(size: 12)).foregroundStyle(ReviewStyle.mutedText).multilineTextAlignment(.center)
                }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.background(ReviewStyle.viewport)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if model.gitWorking || model.gitLoading || model.state?.job?.status == "running" {
                ProgressView().controlSize(.small)
                Text(model.gitWorking ? "Git操作を実行しています…" : model.gitLoading ? "状態を確認しています…" : "PDFを更新しています…")
                    .font(.system(size: 11)).foregroundStyle(ReviewStyle.mutedText).lineLimit(1)
            } else {
                Text("原稿を修正 → PDFを確認 → ファイルを選んでコミット")
                    .font(.system(size: 11)).foregroundStyle(ReviewStyle.mutedText).lineLimit(1)
            }
            Spacer()
            Button { CollaborationGuideWindow.show() } label: {
                Label("共同編集の使い方", systemImage: "questionmark.circle")
            }.buttonStyle(.borderless).accessibilityIdentifier("git.collaborationGuide")
            Button("閉じる") { model.closeGitPanel() }.keyboardShortcut(.cancelAction)
                .disabled(model.gitWorking).accessibilityIdentifier("git.close")
        }.padding(.horizontal, 16).padding(.vertical, 12).background(ReviewStyle.toolbar)
    }

    private func formattedDate(_ value: String) -> String {
        guard let date = ISO8601DateFormatter().date(from: value) else { return value }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

private enum GitTab: String, CaseIterable, Identifiable {
    case changes, history, branches
    var id: String { rawValue }
    var title: String {
        switch self { case .changes: return "変更"; case .history: return "履歴"; case .branches: return "ブランチ" }
    }
}
