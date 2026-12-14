import AppKit
import SwiftUI

@MainActor
final class ReviewAppDelegate: NSObject, NSApplicationDelegate {
    private var quitting = false
    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = DiagnosticsStore.shared
        NSApp.appearance = NSAppearance(named: .darkAqua)
        for window in NSApp.windows { ReviewStyle.applyWindowAppearance(window) }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitting { return .terminateLater }
        if ReviewModel.shared.preventTerminationForTextEdit() { return .terminateCancel }
        quitting = true
        Task { @MainActor in
            await ReviewModel.shared.stop()
            DiagnosticsStore.shared.markCleanExit()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct LaTeXReviewApplication: App {
    @NSApplicationDelegateAdaptor(ReviewAppDelegate.self) private var delegate
    @StateObject private var model = ReviewModel.shared
    var body: some Scene {
        WindowGroup("LaTeXレビュー") {
            ReviewRootView(model: model)
                .frame(minWidth: 960, minHeight: 640)
                .task { await model.start() }
                .onOpenURL { model.openProjectURL($0) }
        }
        .defaultSize(width: 1280, height: 800)
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            CommandGroup(after: .sidebar) {
                Button(model.showingPageNavigator ? "ページ一覧を隠す" : "ページ一覧を表示") { model.showingPageNavigator.toggle() }
                    .keyboardShortcut("1", modifiers: [.command, .option])
                Button(model.showingCommentInspector ? "コメントを隠す" : "コメントを表示") { model.showingCommentInspector.toggle() }
                    .keyboardShortcut("0", modifiers: [.command, .option])
            }
            CommandGroup(replacing: .newItem) {
                Button("原稿を開く…") { model.openProjectPanel() }.keyboardShortcut("o").disabled(model.busy)
                Button("サンプル原稿を開く") { model.openDemo() }.disabled(model.busy || model.state == nil)
                Divider()
                Button("PDFを更新") { model.build() }.keyboardShortcut("r").disabled(model.busy || model.state?.project == nil)
                Button("原稿一式をZIPに書き出す…") { model.openProjectExport() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(model.busy || model.state?.project == nil || model.showingProjectExport || model.showingSource || model.showingGit)
            }
            CommandMenu("レビュー") {
                Button("文書全体にコメント") { model.documentComment() }.keyboardShortcut("n", modifiers: [.command, .shift]).disabled(model.busy || model.state?.project == nil)
                Button("コメントを保存") { model.saveComment() }.keyboardShortcut(.return, modifiers: .command).disabled(model.busy || model.showingTextEdit || model.draftAnchor == nil)
                Button("選択したコメントをCodexへ") { model.revise() }.keyboardShortcut(.return, modifiers: [.command, .shift]).disabled(model.busy || model.selectedCommentIDs.isEmpty)
                Divider()
                Button("処理を停止") { model.cancelJob() }.disabled(model.state?.job?.status != "running")
            }
            CommandMenu("Git") {
                Button("原稿のGit管理…") { model.openGitPanel() }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                    .disabled(model.state?.project == nil || model.showingGit || model.showingSource || model.showingProjectExport)
                Divider()
                Button("共同編集の使い方…") { CollaborationGuideWindow.show() }
            }
            CommandGroup(replacing: .help) {
                Button("共同編集の使い方…") { CollaborationGuideWindow.show() }
                Divider()
                Button("診断情報を書き出す…") { DiagnosticsWindow.show() }
            }
        }
    }
}
