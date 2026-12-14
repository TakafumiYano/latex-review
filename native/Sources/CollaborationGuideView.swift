import AppKit
import SwiftUI

/// A reusable, read-only window. Opening help never starts a backend request,
/// changes the selected project, or dismisses an editor or Git sheet.
@MainActor
enum CollaborationGuideWindow {
    private static var window: NSWindow?

    static func show() {
        DiagnosticsStore.shared.record("ui.action", fields: ["operation": "guide.open"])
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let guideWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        guideWindow.title = "共同編集の使い方"
        guideWindow.appearance = NSAppearance(named: .darkAqua)
        guideWindow.backgroundColor = NSColor(ReviewStyle.window)
        guideWindow.identifier = NSUserInterfaceItemIdentifier("collaboration.guide.window")
        guideWindow.isReleasedWhenClosed = false
        guideWindow.minSize = NSSize(width: 700, height: 550)
        guideWindow.contentView = NSHostingView(rootView: CollaborationGuideView {
            guideWindow.close()
        })
        guideWindow.center()
        window = guideWindow
        guideWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor
struct CollaborationGuideView: View {
    var close: () -> Void
    @State private var section: CollaborationGuideSection = .overview
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "person.2.crop.square.stack")
                    .font(.system(size: 28)).foregroundStyle(ReviewStyle.accent)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Gitで原稿を共同編集").font(.title2.weight(.semibold))
                    Text("各自のブランチで編集し、確認した変更を main に取り込みます。")
                        .font(.callout).foregroundStyle(ReviewStyle.mutedText)
                }
                Spacer(minLength: 0)
            }.padding(22).background(ReviewStyle.toolbar)
            Divider()
            HStack(spacing: 0) {
                navigation
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(section.title).font(.title2.weight(.semibold))
                            Text(section.subtitle).foregroundStyle(ReviewStyle.mutedText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if section == .overview { overview }
                        else {
                            ForEach(Array(section.cards.enumerated()), id: \.offset) { index, card in
                                guideCard(card, number: section == .troubleshooting ? nil : index + 1)
                            }
                        }
                        if !section.links.isEmpty {
                            Divider()
                            Text("公式の操作手順").font(.headline)
                            VStack(alignment: .leading, spacing: 12) {
                                ForEach(section.links, id: \.url) { item in
                                    if let url = URL(string: item.url) {
                                        Link(destination: url) {
                                            Label(item.title, systemImage: "arrow.up.right.square")
                                        }
                                        .accessibilityHint("ブラウザでGitHubの公式ヘルプを開きます")
                                    }
                                }
                            }
                        }
                    }
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(24)
                }
                .id(section)
                .accessibilityIdentifier("collaboration.guide.content")
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(ReviewStyle.window)
            }
            Divider()
            HStack {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(CollaborationGuideSection.allText, forType: .string)
                    copied = true
                } label: {
                    Label(copied ? "コピーしました" : "使い方をコピー", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .accessibilityIdentifier("collaboration.guide.copy")
                Spacer()
                Button("閉じる", action: close)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("collaboration.guide.close")
            }.padding(16).background(ReviewStyle.toolbar)
        }
        .frame(minWidth: 680, minHeight: 520)
        .background(ReviewStyle.window)
        .reviewTheme()
    }

    private var navigation: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("共同編集ガイド").font(.caption.weight(.medium)).foregroundStyle(ReviewStyle.mutedText)
                .padding(.horizontal, 11).padding(.bottom, 5)
            ForEach(CollaborationGuideSection.allCases) { item in
                Button {
                    section = item
                } label: {
                    Label(item.title, systemImage: item.icon)
                        .font(.system(size: 13, weight: section == item ? .semibold : .regular))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 11).padding(.vertical, 11)
                        .background(section == item ? ReviewStyle.sidebarSelection : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(section == item ? ReviewStyle.accent : Color.clear, lineWidth: 2))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(section == item ? ReviewStyle.accent : ReviewStyle.text)
                .accessibilityIdentifier("collaboration.guide.section.\(item.rawValue)")
                .accessibilityValue(section == item ? "表示中" : "")
            }
            Spacer()
            Text("main：確認済みの原稿\n作業ブランチ：編集中の原稿")
                .font(.caption).foregroundStyle(ReviewStyle.mutedText).lineSpacing(4)
                .padding(.horizontal, 11)
        }
        .padding(12).padding(.vertical, 10)
        .frame(width: 174)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(ReviewStyle.sidebar)
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(spacing: 0) {
                role("LaTeX Review Git", icon: "doc.richtext",
                     detail: "PDFにコメント → Codexで改稿 → PDFを確認 → コミット。作業ブランチも作れます。")
                Divider().padding(.leading, 46)
                role("GitHub Desktop", icon: "arrow.up.arrow.down",
                     detail: "共有原稿を取得（Clone）し、変更を送信（Push）・受信（Pull）します。")
                Divider().padding(.leading, 46)
                role("GitHub", icon: "person.2",
                     detail: "原稿を非公開で共有。Pull Requestで相談・レビューし、変更を統合します。")
            }
            .padding(14)
            .background(ReviewStyle.card, in: RoundedRectangle(cornerRadius: 10))
            guideCard(.init(title: "コミットとPushは別の操作です",
                            body: "コミットは自分のMacに変更を記録する操作です。相手に渡すにはGitHub DesktopからPushします。この版のアプリにはGitHubへの送受信・マージ機能はありません。"))
            guideCard(.init(title: "各自のコピーで作業します",
                            body: "各自が自分のMacの別フォルダに原稿をCloneします。共有フォルダ内の同じ作業コピーを同時に編集せず、それぞれのブランチで変更を作ります。変更はPull Request単位で取り込みます。"))
            guideCard(.init(title: "共同レビューはPull Requestへ",
                            body: "アプリのコメントと生成PDFは相手へ自動同期されません。相手に伝える相談やレビュー結果はPull Requestに書きます。PDFは各自で再生成し、必要に応じて確認用PDFを別途共有します。"))
        }
    }

    private func role(_ title: String, icon: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 13) {
            Image(systemName: icon).font(.system(size: 18)).foregroundStyle(ReviewStyle.accent)
                .frame(width: 24).padding(.top, 2)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(ReviewStyle.mutedText).fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
    }

    private func guideCard(_ card: CollaborationGuideCard, number: Int? = nil) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if let number {
                Text(String(number)).font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(ReviewStyle.accent).frame(width: 27, height: 27)
                    .background(ReviewStyle.selectionFill, in: Circle())
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(card.title).font(.headline)
                Text(card.body).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct CollaborationGuideCard {
    let title: String
    let body: String
}

private struct CollaborationGuideLink {
    let title: String
    let url: String
}

private enum CollaborationGuideSection: String, CaseIterable, Identifiable {
    case overview, setup, workflow, troubleshooting
    var id: String { rawValue }
    var title: String {
        switch self {
        case .overview: return "はじめに"
        case .setup: return "初回の準備"
        case .workflow: return "毎回の編集"
        case .troubleshooting: return "困ったとき"
        }
    }
    var icon: String {
        switch self {
        case .overview: return "book.closed"
        case .setup: return "folder.badge.plus"
        case .workflow: return "arrow.triangle.branch"
        case .troubleshooting: return "questionmark.circle"
        }
    }
    var subtitle: String {
        switch self {
        case .overview: return "このアプリ・GitHub Desktop・GitHubを組み合わせて使います。"
        case .setup: return "原稿専用のリポジトリを作り、共同編集する人を招待します。"
        case .workflow: return "最新版から作業を始め、PDFを確認してから変更を共有します。"
        case .troubleshooting: return "同期されるものと、切替・競合の扱いを確認してください。"
        }
    }
    var cards: [CollaborationGuideCard] {
        switch self {
        case .overview: return []
        case .setup: return [
            .init(title: "各自の環境を用意する", body: "各自のMacにLaTeX Review Git、Git、GitHub Desktop、Codexとログイン済みの利用環境、原稿に合うTeXコンパイラを用意します。GitHub Desktopでは自分のGitHubアカウントにログインします。"),
            .init(title: "原稿用のフォルダをGit管理する", body: "アプリの開発ソースとは別に、原稿専用のリポジトリを用意します（例：research-paper）。フォルダ直下に main.tex を置き、図・文献・スタイルもそろえます。アプリでそのフォルダを開き、「Git」→「Git管理を開始」。自分の作者名とメールを設定し、原稿・図・文献・.gitignore を初回コミットします。"),
            .init(title: "GitHubへ非公開で共有する", body: "GitHub Desktopで「File → Add Local Repository」を選び、同じ原稿フォルダを登録します。「Publish repository」で自分の個人アカウントを選び、「Keep this code private」をオンにして作成します。既に共有済みのリポジトリなら、その登録を利用します。"),
            .init(title: "共同作業者を招待する", body: "GitHubで原稿リポジトリの設定を開き、共同作業者として相手のGitHubアカウントを招待します。相手は招待を承諾します。"),
            .init(title: "相手が自分のMacへCloneする", body: "相手はGitHub Desktopで共有リポジトリをCloneします。取得したGitルートフォルダをアプリで開き、PDFを生成します。作者名・メールは相手自身の設定を使います。必要なフォント、コンパイラ、組版手順は原稿のREADMEに記録して共有すると再現しやすくなります。")
        ]
        case .workflow: return [
            .init(title: "mainの最新版を取得する", body: "入力中コメントを保存し、原稿の変更をコミットして、改稿・コンパイルの終了を待ちます。main に切り替え、GitHub Desktopで「Fetch origin」→更新があれば「Pull origin」を実行します。アプリの「Git → 更新」と「PDFを更新」（⌘R）を押します。"),
            .init(title: "作業ブランチを作る", body: "アプリの「Git → ブランチ」で、main から作業ブランチを作ります。例：codex/author-overview、codex/friend-figures。人・作業ごとに別の名前を使います。ブランチ作成前は未コミットの変更がない状態にします。"),
            .init(title: "編集し、PDFを確認してコミットする", body: "PDFにコメントし、Codexへ修正を依頼します。更新PDFの本文・数式・図表を確認し、「Git → 変更」で記録するファイルを選び、説明を付けてコミットします。章や節ごとに担当を分けると変更を確認しやすくなります。"),
            .init(title: "作業ブランチを送る", body: "GitHub Desktopで同じ原稿・作業ブランチを選びます。初回は「Publish branch」、以後は「Push origin」で変更を送信します。アプリでコミットしただけでは、相手には届きません。"),
            .init(title: "Pull Requestで確認して統合する", body: "GitHub Desktopの「Preview Pull Request」から、取り込み先を main にしてPull Requestを作ります。確認する人はDesktopでその作業ブランチを取得・切替し、アプリでPDFを更新して内容を読みます。相談や修正依頼はPull Requestに記録し、確認できたらGitHubでマージします。"),
            .init(title: "全員が統合版を取得する", body: "各自が main に戻り、GitHub Desktopで「Fetch origin」→「Pull origin」を実行します。アプリの「Git → 更新」と「PDFを更新」（⌘R）で統合後の原稿を確認します。次の作業も、この最新版から新しいブランチを作って始めます。")
        ]
        case .troubleshooting: return [
            .init(title: "相手のコメントやPDFが表示されない", body: "Gitで共有するのは、コミットした .tex、図、文献、スタイルなどです。.latex-review 内のアプリのコメント・切り抜き・処理ログ・生成PDFは同期しません。レビューの会話はPull Requestに書き、PDFは各自で再生成します。原稿一式の共有ZIPにもGit履歴は入りません。"),
            .init(title: "Pull後も古いPDFが表示される", body: "外部から取得した原稿は自動でコンパイルされません。アプリの「PDFを更新」（⌘R）を押してください。「Git」画面も「更新」で読み直します。古いPDFに付けたコメントの位置は、必要に応じて選び直します。"),
            .init(title: "ブランチを切り替えられない", body: "未保存コメントを保存するか閉じ、原稿の変更をコミットし、実行中の改稿・コンパイルの終了を待ってください。アプリの切替保護は、GitHub Desktopなどから行う外部操作には適用されません。外部で切り替える前も同じ準備を行います。"),
            .init(title: "同じ箇所を編集して競合した", body: "マージを完了する前に、外部エディタなどで両者の変更を読み、残す内容を整理します。競合を解消した原稿をコンパイルし、本文・参照・図表を確認してから統合してください。この版のアプリには競合解消の画面はありません。"),
            .init(title: "ステージ済みの変更があると表示される", body: "外部Gitツールでステージした変更は、そのツールでコミットするかステージを解除して整理します。アプリは既存のステージ内容を勝手に含めたり消したりしません。その後「Git → 更新」で再確認します。"),
            .init(title: "Gitルートではないと表示される", body: "Cloneしたフォルダの直下を開いてください。親フォルダのリポジトリの一部、submodule、linked worktreeはこの版では操作できません。独立した通常のCloneを使います。"),
            .init(title: "ブランチ未選択（detached HEAD）と表示される", body: "外部Gitで過去のコミットを直接開くと、ブランチから離れた状態になる場合があります。変更がなければ、現在の位置からアプリで新しいブランチを作ります。未コミットの変更がある場合は、外部Gitで現在の位置から作業ブランチを作り、内容を保持してからアプリの状態を更新してください。")
        ]
        }
    }
    var links: [CollaborationGuideLink] {
        switch self {
        case .setup: return [
            .init(title: "GitHub Desktopへ既存の原稿を登録する", url: "https://docs.github.com/en/desktop/adding-and-cloning-repositories/adding-a-repository-from-your-local-computer-to-github-desktop"),
            .init(title: "個人リポジトリへ共同作業者を招待する", url: "https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/repository-access-and-collaboration/inviting-collaborators-to-a-personal-repository")
        ]
        case .workflow: return [
            .init(title: "GitHub Desktopで変更を送受信する", url: "https://docs.github.com/en/desktop/working-with-your-remote-repository-on-github-or-github-enterprise/syncing-your-branch-in-github-desktop"),
            .init(title: "Pull Requestを作成する", url: "https://docs.github.com/en/desktop/working-with-your-remote-repository-on-github-or-github-enterprise/creating-an-issue-or-pull-request-from-github-desktop")
        ]
        default: return []
        }
    }
    static var allText: String {
        let introduction = """
        Gitで原稿を共同編集

        LaTeX Review Git：PDFへのコメント、Codex改稿、PDF確認、コミット、ローカルブランチ作成。
        GitHub Desktop：Clone、Push、Pull。
        GitHub：非公開の原稿共有、Pull Requestでの相談・レビュー、マージ。

        コミットは手元への記録、PushはGitHubへの送信です。各自のMacの別フォルダへCloneし、作業ブランチで編集します。確認済みの原稿をmainへ取り込みます。
        """
        return ([introduction] + allCases.filter { $0 != .overview }.map { section in
            ([section.title, section.subtitle] + section.cards.enumerated().map { index, card in
                "\(index + 1). \(card.title)\n\(card.body)"
            } + section.links.map { "\($0.title)\n\($0.url)" }).joined(separator: "\n\n")
        }).joined(separator: "\n\n――――――\n\n")
    }
}
