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

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let error = model.gitError {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    ScrollView {
                        Text(verbatim: error).font(.callout).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 66)
                    Button { model.gitError = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help("エラー表示を閉じる")
                        .accessibilityIdentifier("git.error.dismiss")
                }
                .padding(12).background(Color.orange.opacity(0.08))
                .accessibilityIdentifier("git.error.message")
                Divider()
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(width: 990, height: 720)
        .interactiveDismissDisabled(model.gitWorking)
        .onChange(of: tab) { _ in
            // A diff belongs to its selected row, not to the newly opened tab.
            model.clearGitDiff()
            selectedHistory = nil
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 25)).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 4) {
                Text("原稿のGit管理").font(.title2.weight(.semibold))
                Text(model.state?.project?.root ?? "")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if let status, status.initialized {
                Label(status.detached ? "ブランチ未選択" : status.branch ?? "最初のコミット前", systemImage: "arrow.triangle.branch")
                    .font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityIdentifier("git.currentBranch")
            }
            Button {
                model.performGitAction { try await model.refreshGit() }
            } label: { Label("更新", systemImage: "arrow.clockwise") }
                .disabled(model.gitLoading || model.gitWorking)
                .accessibilityIdentifier("git.refresh")
        }.padding(20)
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
                        }.pickerStyle(.segmented).frame(width: 340)
                        Spacer()
                        Label(status.clean ? "すべて記録済み" : "未記録の変更 \(status.changes.count)件",
                              systemImage: status.clean ? "checkmark.circle" : "pencil.circle")
                            .font(.callout).foregroundStyle(status.clean ? Color.green : Color.secondary)
                    }.padding(.horizontal, 20).padding(.vertical, 14)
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
        VStack(spacing: 16) {
            Image(systemName: "folder.badge.questionmark").font(.system(size: 40)).foregroundStyle(.secondary)
            Text("この原稿ではGit操作を開始できません").font(.headline)
            Text(verbatim: reason).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .textSelection(.enabled).frame(maxWidth: 610)
        }.padding(36)
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 20) {
            Label("原稿の変更を、区切りごとに記録します", systemImage: "clock.arrow.circlepath")
                .font(.title3.weight(.semibold))
            Text("原稿フォルダにGitリポジトリを作成します。修正後のPDFを確認し、原稿や画像を選んでコミットできます。試したい変更は、別のブランチで進められます。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            authorFields
            Text("作者名とメールアドレスはコミットの履歴に残ります。設定はこの原稿フォルダに保存します。")
                .font(.caption).foregroundStyle(.secondary)
            Button("Git管理を開始") {
                model.performGitAction { try await model.initializeGit(name: model.gitAuthorName, email: model.gitAuthorEmail) }
            }.buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(locked || model.gitAuthorName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.gitAuthorEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("git.initialize")
            Text("GitHubへのアップロードは行いません。アプリのコメント・処理ログ・生成途中のファイルは記録対象から除外します。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: 610).padding(32)
    }

    private var changesPane: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Toggle("すべて選択", isOn: Binding(
                        get: { !selectable.isEmpty && selectable.isSubset(of: model.selectedGitPaths) },
                        set: { model.selectedGitPaths = $0 ? selectable : [] }
                    )).toggleStyle(.checkbox).disabled(locked || selectable.isEmpty)
                    Spacer()
                    Text("\(model.selectedGitPaths.count)件選択").font(.caption).foregroundStyle(.secondary)
                }
                changeList
                if status?.indexDirty == true || status?.conflicts == true {
                    Text(status?.conflicts == true ? "競合を解決してからコミットしてください。" : "外部でステージした変更があります。外部のGitツールでコミットするか、ステージを解除してから操作してください。")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if status?.detached == true {
                    Text(status?.clean == true
                         ? "ブランチが選ばれていません。「ブランチ」で作業ブランチを作成してからコミットしてください。"
                         : "ブランチが選ばれていません。変更を残したまま外部のGitツールで現在位置からブランチを作成し、「更新」してください。")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                authorSettings
                Text("コミットメッセージ").font(.callout.weight(.medium))
                TextField("例：第2章の説明と図を更新", text: $model.gitCommitMessage)
                    .textFieldStyle(.roundedBorder).disabled(locked)
                    .accessibilityIdentifier("git.commit.message")
                Button("選択したファイルをコミット") {
                    model.performGitAction { try await model.commitGit(message: model.gitCommitMessage, paths: model.selectedGitPaths) }
                }.buttonStyle(.borderedProminent)
                    .disabled(locked || missingAuthor || model.selectedGitPaths.isEmpty || model.gitCommitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || status?.indexDirty == true || status?.conflicts == true || status?.detached == true)
                    .accessibilityIdentifier("git.commit")
            }.padding(16).frame(minWidth: 330, idealWidth: 365, maxWidth: 420)
            differencePane.frame(minWidth: 400)
        }
    }

    private var changeList: some View {
        ScrollView {
            if status?.changes.isEmpty == true {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle").font(.title).foregroundStyle(.green)
                    Text("未記録の変更はありません").font(.callout)
                    Text("原稿を修正したら「更新」で確認できます。")
                        .font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity).padding(.vertical, 35)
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
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: file.path).font(.system(size: 12, design: .monospaced))
                                        .lineLimit(2).truncationMode(.middle).foregroundStyle(.primary)
                                    Text(file.blockedReason ?? file.label).font(.caption2)
                                        .foregroundStyle(file.selectable ? Color.secondary : Color.orange)
                                        .fixedSize(horizontal: false, vertical: true)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(model.gitWorking || !file.selectable)
                        }.padding(9)
                        Divider()
                    }
                }
            }
        }.frame(maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.2)))
    }

    private var authorFields: some View {
        VStack(alignment: .leading, spacing: 9) {
            TextField("作者名", text: $model.gitAuthorName).accessibilityIdentifier("git.author.name")
            TextField("メールアドレス", text: $model.gitAuthorEmail).accessibilityIdentifier("git.author.email")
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
                    Text("この原稿に保存します").font(.caption2).foregroundStyle(.secondary)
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
            VStack(alignment: .leading, spacing: 12) {
                Text("コミット履歴").font(.headline)
                if status?.history.isEmpty == true {
                    Text("最初のコミットを作成すると、ここに履歴が表示されます。")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(status?.history ?? []) { commit in
                                Button {
                                    selectedHistory = commit.id
                                    model.performGitAction { try await model.loadGitDiff(commit: commit.id) }
                                } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(verbatim: commit.message).font(.callout.weight(.medium)).lineLimit(3)
                                        Text("\(commit.shortId) · \(commit.author)").font(.caption).foregroundStyle(.secondary)
                                        Text(formattedDate(commit.date)).font(.caption2).foregroundStyle(.secondary)
                                    }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                                        .background(selectedHistory == commit.id ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain).disabled(model.gitWorking)
                            }
                        }
                    }.frame(maxHeight: .infinity)
                }
                Divider()
                Text("過去の原稿から作業を始める").font(.callout.weight(.medium))
                Text("履歴を選び、新しいブランチを作成します。現在のブランチと履歴は残ります。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                TextField("codex/revision", text: $model.gitBranchName).textFieldStyle(.roundedBorder).disabled(locked)
                branchExplanation
                Button("この履歴からブランチを作成") {
                    guard let commit = selectedHistory else { return }
                    model.performGitAction { try await model.createGitBranch(name: model.gitBranchName, from: commit) }
                }.disabled(branchBlocked || selectedHistory == nil || model.gitBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("git.branch.fromHistory")
            }.padding(16).frame(minWidth: 330, idealWidth: 365, maxWidth: 420)
            differencePane.frame(minWidth: 400)
        }
    }

    private var branchesPane: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 14) {
                Text("ローカルブランチ").font(.headline)
                List(selection: $selectedBranch) {
                    ForEach(status?.branches ?? [], id: \.self) { branch in
                        HStack {
                            Label(branch, systemImage: "arrow.triangle.branch").lineLimit(2)
                            Spacer()
                            if branch == status?.branch { Text("現在").font(.caption).foregroundStyle(.secondary) }
                        }.tag(branch).padding(.vertical, 5)
                    }
                }.listStyle(.inset).disabled(locked)
                Button("選択したブランチに切り替え") {
                    model.performGitAction { try await model.switchGitBranch(to: selectedBranch) }
                }.disabled(branchBlocked || selectedBranch.isEmpty || selectedBranch == status?.branch)
                    .accessibilityIdentifier("git.branch.switch")
            }.padding(16).frame(minWidth: 330, idealWidth: 365, maxWidth: 420)
            VStack(alignment: .leading, spacing: 18) {
                Label("新しい作業ブランチ", systemImage: "arrow.triangle.branch").font(.title3.weight(.semibold))
                Text("現在のコミットからブランチを作成し、そのブランチに切り替えます。変更を記録してから、別の作業を始められます。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                TextField("codex/revision", text: $model.gitBranchName)
                    .textFieldStyle(.roundedBorder).disabled(locked).accessibilityIdentifier("git.branch.name")
                Button("ブランチを作成して切り替え") {
                    model.performGitAction { try await model.createGitBranch(name: model.gitBranchName) }
                }.buttonStyle(.borderedProminent)
                    .disabled(branchBlocked || model.gitBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("git.branch.create")
                branchExplanation
                Divider()
                Text("切り替え後は、そのブランチの原稿からPDFを再生成します。既存コメントは残ります。ページの位置は最新のPDFで選び直してください。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
            }.padding(28).frame(minWidth: 400, maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var branchExplanation: some View {
        if let reason = model.gitBranchBlockedReason {
            Text(reason).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        } else if status?.head == nil {
            Text("最初のコミットを作成してから、ブランチを作成してください。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var differencePane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(model.gitDiffTitle.isEmpty ? "差分プレビュー" : model.gitDiffTitle)
                    .font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Spacer()
                if model.gitDiffLoading { ProgressView().controlSize(.small) }
            }.padding(14)
            Divider()
            if let difference = model.gitDiff {
                if difference.binary || difference.truncated {
                    Text(difference.binary ? "画像などのバイナリファイルの変更を含みます。" : "差分が大きいため、一部を表示しています。")
                        .font(.caption).foregroundStyle(.secondary).padding(12)
                    Divider()
                }
                GeometryReader { viewport in
                    ScrollView([.horizontal, .vertical]) {
                        Text(verbatim: difference.text.isEmpty ? "表示できるテキスト差分はありません。" : difference.text)
                            .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            .fixedSize(horizontal: true, vertical: true)
                            .padding(14)
                            .frame(minWidth: viewport.size.width, minHeight: viewport.size.height, alignment: .topLeading)
                    }
                    .background(Color(nsColor: .textBackgroundColor))
                    .accessibilityIdentifier("git.diff")
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "doc.text.magnifyingglass").font(.largeTitle).foregroundStyle(.tertiary)
                    Text(tab == .history ? "コミットを選ぶと変更内容を表示します" : "ファイル名を選ぶと変更内容を表示します")
                        .font(.callout).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if model.gitWorking || model.gitLoading || model.state?.job?.status == "running" {
                ProgressView().controlSize(.small)
                Text(model.gitWorking ? "Git操作を実行しています…" : model.gitLoading ? "状態を確認しています…" : "PDFを更新しています…")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("原稿を修正 → PDFを確認 → ファイルを選んでコミット")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { CollaborationGuideWindow.show() } label: {
                Label("共同編集の使い方", systemImage: "questionmark.circle")
            }.accessibilityIdentifier("git.collaborationGuide")
            Button("閉じる") { model.closeGitPanel() }.keyboardShortcut(.cancelAction)
                .disabled(model.gitWorking).accessibilityIdentifier("git.close")
        }.padding(16)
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
