import AppKit
import Foundation
import PDFKit
import SwiftUI

/// Uses the production SwiftUI sheet/model and real Git + TeX against an isolated
/// copy of examples/image-review. It never invokes Codex or modifies a user repo.
@MainActor
final class GitProjectSmokeRunner {
    let model = ReviewModel.shared
    let window: NSWindow
    let project: URL
    let output: URL
    var report: [String: Any] = ["codexInvocations": 0,
        "interactionScope": "Production model operations and rendered SwiftUI sheet; not mouse automation."]

    init() throws {
        let env = ProcessInfo.processInfo.environment
        guard let p = env["LATEX_REVIEW_GIT_PROJECT"], let o = env["LATEX_REVIEW_TEST_OUTPUT"],
              let s = env["LATEX_REVIEW_SUPPORT_DIR"],
              !FileManager.default.fileExists(atPath: s),
              !FileManager.default.fileExists(atPath: p + "/.git"),
              FileManager.default.fileExists(atPath: p + "/main.tex") else {
            throw ReviewFailure(message: "未使用のSUPPORT_DIR、Git未管理のテスト用原稿コピーとTEST_OUTPUTが必要です。")
        }
        project = URL(fileURLWithPath: p).resolvingSymlinksInPath()
        output = URL(fileURLWithPath: o)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        window = NSWindow(contentRect: NSRect(x: 80, y: 100, width: 1240, height: 820),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Git管理 — ネイティブ検証"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ReviewRootView(model: model))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        report["project"] = project.path
    }

    func require(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw ReviewFailure(message: message) }
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            if predicate() { return }
            if let error = model.errorMessage { throw ReviewFailure(message: "\(label): \(error)") }
            if model.state?.job?.status == "failed" { throw ReviewFailure(message: model.state?.job?.error ?? label) }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw ReviewFailure(message: "\(label)が時間内に完了しませんでした。")
    }
    func screenshot(_ name: String) async throws {
        try await Task.sleep(nanoseconds: 500_000_000)
        let target = window.attachedSheet ?? window
        target.contentView?.layoutSubtreeIfNeeded()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(target.windowNumber), output.appendingPathComponent(name).path]
        try process.run(); process.waitUntilExit()
        try require(process.terminationStatus == 0, "スクリーンショット保存に失敗しました。")
    }
    func readyPDF() async throws {
        try await wait("PDF生成") { !model.busy && model.state?.project?.pdfStale == false && model.pdfDocument != nil }
        await model.loadPDFIfNeeded()
        // Allow the job-completion refresh queued by the production poller to
        // begin, then await it before issuing a separate explicit refresh.
        try await Task.sleep(nanoseconds: 300_000_000)
        try await wait("Git状態の更新") { !model.gitLoading }
    }
    func exercise() async throws {
        report["phase"] = "open and compile"
        let main = project.appendingPathComponent("main.tex")
        let image = project.appendingPathComponent("images/measurement.png")
        let original = try String(contentsOf: main, encoding: .utf8)
        let originalImage = try Data(contentsOf: image)
        await model.start()
        try await wait("起動") { model.state != nil && !model.busy }
        _ = try await model.transact("/api/project", body: ["root": project.path, "mainFile": "main.tex", "engine": "tectonic"])
        _ = try await model.transact("/api/build")
        try await readyPDF()
        try require(model.pdfDocument?.pageCount == 1, "画像入りPDFのページ数が異なります。")
        let initialBuild = model.state?.project?.pdfBuildId ?? ""
        _ = try await model.transact("/api/comments", body: ["text": "この図の説明を確認します。", "anchor": ["kind": "text", "page": 1, "quote": "観測とモデル", "buildId": initialBuild, "rects": [["x": 0.1, "y": 0.1, "width": 0.2, "height": 0.02]]]])
        let commentID = model.state?.comments.first?.id

        model.openGitPanel()
        report["phase"] = "initialize and initial commit"
        try await wait("Git画面") { model.showingGit && model.gitState != nil && !model.gitLoading && window.attachedSheet != nil }
        try require(model.gitState?.initialized == false, "テスト原稿が既にGit管理されています。")
        try await screenshot("git-initialize.png")
        try await model.initializeGit(name: "LaTeX Review Test", email: "latex-review-test@example.invalid")
        try require(model.gitState?.initialized == true, "Git管理を開始できません。")
        let initialPaths = (model.gitState?.changes ?? []).filter { $0.selectable }.map(\.path)
        try require(initialPaths.contains("main.tex") && initialPaths.contains("images/measurement.png"), "原稿と画像が候補にありません。")
        try require(!initialPaths.contains(where: { $0.hasPrefix(".latex-review/") }), "内部コメントが管理候補に入りました。")
        try await model.commitGit(message: "画像入り原稿の初版", paths: Set(initialPaths))
        guard let initialCommit = model.gitState?.head, let originalBranch = model.gitState?.branch else {
            throw ReviewFailure(message: "初回コミット情報がありません。")
        }
        try require(model.gitState?.clean == true, "初回コミット後に変更が残っています。")
        report["phase"] = "create working branch"
        try await model.createGitBranch(name: "codex/native-smoke")
        try await readyPDF()
        try await model.refreshGit()
        try require(model.gitState?.branch == "codex/native-smoke", "作業ブランチへ切り替わりません。")
        try require(model.state?.project?.pdfBuildId != initialBuild, "同内容のブランチ切替でPDFが再生成されません。")
        try require(model.state?.comments.first?.id == commentID && model.state?.comments.first?.stale == true, "コメントの保持・位置の無効化に失敗しました。")

        let revised = original.replacingOccurrences(of: "\\section{観測とモデル}", with: "\\section{観測とモデル（改訂版）}")
        report["phase"] = "working difference and dirty switch protection"
        try revised.write(to: main, atomically: true, encoding: .utf8)
        try await model.refreshGit()
        try await model.loadGitDiff(path: "main.tex")
        try require(model.gitDiff?.text.contains("改訂版") == true, "日本語差分が表示されません。")
        try await screenshot("git-changes.png")
        var dirtySwitchRejected = false
        do { try await model.switchGitBranch(to: originalBranch) } catch { dirtySwitchRejected = true }
        try require(dirtySwitchRejected, "未コミット変更があるのにブランチ切替できました。")
        try require(try String(contentsOf: main, encoding: .utf8) == revised, "切替拒否時に原稿が変わりました。")
        try await model.commitGit(message: "見出しを改訂", paths: ["main.tex"])
        report["phase"] = "commit revised source and compile"
        _ = try await model.transact("/api/build")
        try await readyPDF()
        try require(model.pdfDocument?.string?.contains("改訂版") == true, "改訂版PDFの本文が異なります。")
        try await model.refreshGit()
        try await model.loadGitDiff(commit: model.gitState?.head)
        try require(model.gitDiff?.text.contains("改訂版") == true, "履歴の差分がありません。")

        model.closeGitPanel()
        report["phase"] = "draft protection"
        model.documentComment()
        model.draftText = "切替前に保存するコメント"
        model.openGitPanel()
        try await wait("Git再表示") { model.showingGit && !model.gitLoading }
        var draftSwitchRejected = false
        do { try await model.switchGitBranch(to: originalBranch) } catch { draftSwitchRejected = true }
        try require(draftSwitchRejected && model.draftText == "切替前に保存するコメント", "未保存コメントが保護されません。")
        model.closeGitPanel(); model.closeDraft(); model.openGitPanel()
        try await wait("Git再読込") { model.showingGit && !model.gitLoading }
        try await model.createGitBranch(name: "codex/restore-initial", from: initialCommit)
        report["phase"] = "restore historical branch and PDF"
        try await readyPDF()
        try require(try String(contentsOf: main, encoding: .utf8) == original, "過去の版の原稿が復元されません。")
        try require(model.pdfDocument?.string?.contains("改訂版") == false, "過去の版のPDFに切り替わりません。")
        try require(try Data(contentsOf: image) == originalImage, "画像が変わりました。")
        try await model.switchGitBranch(to: "codex/native-smoke")
        report["phase"] = "return to revised branch"
        try await readyPDF()
        try require(model.pdfDocument?.string?.contains("改訂版") == true, "作業ブランチへ戻したPDFが異なります。")
        try await model.refreshGit()
        try await screenshot("git-final.png")
        report.merge(["initialized": true, "selectedCommit": true, "japaneseDiff": true,
            "historyDiff": true, "dirtySwitchRejected": dirtySwitchRejected, "draftSwitchRejected": draftSwitchRejected,
            "historyBranchRestoredSourceAndPDF": true, "commentsPreservedAndStale": true,
            "imageBytesUnchanged": true, "pdfPages": model.pdfDocument?.pageCount ?? 0,
            "branch": model.gitState?.branch ?? "", "historyCount": model.gitState?.history.count ?? 0]) { _, new in new }
    }
    func run() async {
        var passed = false
        do { try await exercise(); passed = true }
        catch { report["error"] = error.localizedDescription; try? await screenshot("git-failure.png") }
        await model.stop()
        report["status"] = passed ? "passed" : "failed"
        report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
        let url = output.appendingPathComponent("git-project-report.json")
        try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: url)
        FileHandle.standardOutput.write(Data("\(passed ? "PASSED" : "FAILED"): \(url.path)\n".utf8))
        window.orderOut(nil)
        Darwin.exit(passed ? 0 : 1)
    }
}

@main
struct GitProjectSmoke {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.regular)
        do { let runner = try GitProjectSmokeRunner(); Task { @MainActor in await runner.run() }; NSApp.run() }
        catch { FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)); Darwin.exit(1) }
    }
}
