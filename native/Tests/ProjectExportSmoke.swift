import AppKit
import CryptoKit
import Foundation
import PDFKit
import SwiftUI

/// Exercises the native export sheet and the production export methods against
/// an isolated copy of the 30-page fixture. It never invokes Codex.
@MainActor
final class ProjectExportSmokeRunner {
    private let model = ReviewModel.shared
    private let window: NSWindow
    private let project: URL
    private let output: URL
    private var report: [String: Any] = [:]

    init() throws {
        let env = ProcessInfo.processInfo.environment
        func required(_ name: String) throws -> URL {
            guard let value = env[name], !value.isEmpty else {
                throw ReviewFailure(message: "\(name)を指定してください。")
            }
            return URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        }
        let support = try required("LATEX_REVIEW_SUPPORT_DIR")
        project = try required("LATEX_REVIEW_EXPORT_PROJECT")
        output = try required("LATEX_REVIEW_TEST_OUTPUT")
        let normal = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LaTeX Review", isDirectory: true).resolvingSymlinksInPath()
        guard support != normal, !FileManager.default.fileExists(atPath: support.path) else {
            throw ReviewFailure(message: "通常のユーザーデータとは別の、未使用のSUPPORT_DIRが必要です。")
        }
        guard FileManager.default.fileExists(atPath: project.appendingPathComponent("main.tex").path),
              project.path != output.path, !output.path.hasPrefix(project.path + "/"),
              !support.path.hasPrefix(project.path + "/") else {
            throw ReviewFailure(message: "テスト原稿と出力・設定フォルダは分けてください。")
        }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 780),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "原稿ZIPの書き出し — ネイティブ検証"
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: ReviewRootView(model: model))
        hosting.frame = NSRect(x: 0, y: 0, width: 1240, height: 780)
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        if let screen = window.screen ?? NSScreen.main {
            let available = screen.visibleFrame.insetBy(dx: 20, dy: 20)
            var frame = window.frame
            frame.size.width = min(frame.width, available.width)
            frame.size.height = min(frame.height, available.height)
            frame.origin = NSPoint(x: available.midX - frame.width / 2, y: available.midY - frame.height / 2)
            window.setFrame(frame, display: true)
        }
        NSApp.activate(ignoringOtherApps: true)
        report = ["status": "running", "startedAt": ISO8601DateFormatter().string(from: Date()),
                  "project": project.path, "outputDirectory": output.path, "supportDirectory": support.path,
                  "codexInvocations": 0,
                  "interactionScope": "Native SwiftUI sheet, NSSavePanel presentation/cancellation, and production save methods with an explicit test output URL."]
    }

    private func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw ReviewFailure(message: message) }
    }

    private func waitUntil(_ label: String, timeout: TimeInterval = 150,
                           checkErrors: Bool = true, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            if checkErrors, let message = model.errorMessage { throw ReviewFailure(message: "\(label): \(message)") }
            if checkErrors, model.state?.job?.status == "failed" {
                throw ReviewFailure(message: "\(label): \(model.state?.job?.error ?? "処理失敗")")
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw ReviewFailure(message: "\(label)が時間内に完了しませんでした。")
    }

    private func sourceSnapshot() throws -> [String: Data] {
        var result: [String: Data] = [:]
        guard let enumerator = FileManager.default.enumerator(at: project,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]) else {
            throw ReviewFailure(message: "テスト原稿を列挙できません。")
        }
        for case let url as URL in enumerator {
            let attributes = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            if attributes.isSymbolicLink == true { enumerator.skipDescendants(); continue }
            if attributes.isDirectory == true && [".latex-review", ".git", "node_modules"].contains(url.lastPathComponent) {
                enumerator.skipDescendants(); continue
            }
            if attributes.isRegularFile == true {
                result[String(url.path.dropFirst(project.path.count + 1))] = try Data(contentsOf: url)
            }
        }
        return result
    }

    private func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func screenshot(_ name: String, sheet: Bool = false, targetWindow: NSWindow? = nil) throws {
        let target = targetWindow ?? (sheet ? (window.attachedSheet ?? window) : window)
        target.contentView?.layoutSubtreeIfNeeded()
        target.contentView?.displayIfNeeded()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", String(target.windowNumber), output.appendingPathComponent(name).path]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run(); task.waitUntilExit()
        try require(task.terminationStatus == 0, "ネイティブ画面を保存できませんでした。")
        report["lastScreenshot"] = name
    }

    private func exercise() async throws {
        let original = try sourceSnapshot()
        let commentsURL = project.appendingPathComponent(".latex-review/comments.json")
        let originalComments = try? Data(contentsOf: commentsURL)
        try require(original.keys.filter { $0.hasSuffix(".tex") }.count == 30, "30個の分割原稿を含むfixtureではありません。")
        try require(original.keys.filter { $0.hasSuffix(".png") }.count == 26, "26点のPNGを含むfixtureではありません。")
        await model.start()
        try await waitUntil("アプリの初期化") { model.state != nil && !model.busy }
        _ = try await model.transact("/api/project", body: ["root": project.path, "mainFile": "main.tex", "engine": "tectonic"])
        try require(model.state?.project?.pdfBuildId == nil, "未コンパイルのfixtureを指定してください。")
        model.documentComment()
        let draftText = "書き出し中も保持する、保存前のコメントです。"
        model.draftText = draftText
        let draftAnchor = model.draftAnchor

        try await model.prepareProjectExport()
        try await waitUntil("書き出し確認画面", timeout: 15) { model.showingProjectExport && window.attachedSheet != nil }
        guard let preparation = model.projectExport else { throw ReviewFailure(message: "書き出し一覧がありません。") }
        try require(model.state?.project?.pdfStale == false && model.state?.project?.pdfBuildId != nil, "最新PDFを生成できていません。")
        try await waitUntil("30ページPDFの表示", timeout: 15) { model.pdfDocument?.pageCount == 30 }
        let files = preparation.files
        let paths = Set(files.map(\.path))
        try require(files.filter { $0.path.hasSuffix(".tex") }.count == 30, "書き出し候補の原稿が不足しています。")
        try require(files.filter { $0.path.hasSuffix(".png") }.count == 26, "書き出し候補の図が不足しています。")
        try require(paths.contains("共有メモ.txt") && paths.contains("作業メモ.txt"), "補助ファイルを選択できません。")
        try require(!paths.contains(".env") && !paths.contains("old-build.log"), "秘密情報や処理ログが書き出し候補に含まれています。")
        try require(!paths.contains(where: { $0.split(separator: "/").contains(".latex-review") }), "内部コメントが書き出し候補に含まれています。")
        try require(files.first(where: { $0.path == "main.tex" })?.required == true, "メイン原稿が必須になっていません。")
        try require(model.selectedExportFiles.contains("main.tex"), "メイン原稿が選択されていません。")
        try require(!model.selectedExportFiles.contains("作業メモ.txt"), "補助メモが確認前に自動選択されています。")
        model.selectedExportFiles.insert("共有メモ.txt")
        model.selectedExportFiles.remove("作業メモ.txt")
        try require(model.draftText == draftText && model.draftAnchor == draftAnchor, "書き出し準備で入力中のコメントが失われました。")
        try await Task.sleep(nanoseconds: 600_000_000)
        try screenshot("project-export-sheet.png", sheet: true)
        report["automaticPDFBuild"] = true
        report["pdfPages"] = 30
        report["candidateFileCount"] = paths.count
        report["selectedFiles"] = model.selectedExportFiles.sorted()
        report["mainFileRequired"] = true
        report["privateFilesExcluded"] = true

        let archive = output.appendingPathComponent("共有用 原稿.zip")
        try require(!FileManager.default.fileExists(atPath: archive.path), "保存先には未使用のテスト出力フォルダを指定してください。")
        let selectedBeforePanel = model.selectedExportFiles
        let previewIDBeforePanel = model.projectExport?.id
        model.saveProjectExportPanel()
        try await waitUntil("保存先ダイアログ", timeout: 15) {
            model.showingExportSavePanel && NSApp.windows.contains(where: { $0 is NSSavePanel && $0.isVisible })
        }
        guard let savePanel = NSApp.windows.compactMap({ $0 as? NSSavePanel }).first(where: { $0.isVisible }) else {
            throw ReviewFailure(message: "このテストアプリの保存先ダイアログを取得できません。")
        }
        try await Task.sleep(nanoseconds: 600_000_000)
        try screenshot("project-export-save-panel.png", targetWindow: savePanel)
        report["savePanelPresented"] = true
        savePanel.cancel(nil)
        try await waitUntil("保存先ダイアログのキャンセル", timeout: 15) {
            !model.showingExportSavePanel && !savePanel.isVisible && model.showingProjectExport && window.attachedSheet != nil
        }
        try require(model.selectedExportFiles == selectedBeforePanel && model.projectExport?.id == previewIDBeforePanel,
                    "保存先のキャンセルでファイル選択が失われました。")
        try require(model.draftText == draftText && model.draftAnchor == draftAnchor,
                    "保存先のキャンセルで入力中のコメントが失われました。")
        try require(!FileManager.default.fileExists(atPath: archive.path), "保存先のキャンセルでZIPが作成されました。")
        report["savePanelCancellationPreservedSelection"] = true
        try await model.saveProjectExport(to: archive)
        try await waitUntil("確認画面の終了", timeout: 15) { !model.showingProjectExport && window.attachedSheet == nil }
        let archiveData = try Data(contentsOf: archive)
        try require(archiveData.count > 1000 && Array(archiveData.prefix(4)) == [0x50, 0x4b, 0x03, 0x04], "ZIP形式で保存されていません。")
        try require(model.lastExportedURL?.standardizedFileURL == archive.standardizedFileURL, "保存結果のURLが異なります。")
        try require(model.draftText == draftText && model.draftAnchor == draftAnchor, "ZIP保存で入力中のコメントが失われました。")
        report["archive"] = archive.path
        report["archiveBytes"] = archiveData.count
        report["archiveSHA256"] = sha256(archiveData)
        report["zipSaved"] = true
        try screenshot("project-export-saved.png")

        try await model.prepareProjectExport()
        try await waitUntil("再確認画面", timeout: 15) { model.showingProjectExport && window.attachedSheet != nil }
        model.closeProjectExport()
        try await waitUntil("書き出しのキャンセル", timeout: 15) { !model.showingProjectExport && window.attachedSheet == nil }
        try require(model.draftText == draftText && model.draftAnchor == draftAnchor, "キャンセルで入力中のコメントが失われました。")
        let finalSource = try sourceSnapshot()
        let finalComments = try? Data(contentsOf: commentsURL)
        try require(finalSource == original, "書き出しまたはキャンセルで原稿・図・補助ファイルが変更されました。")
        try require(finalComments == originalComments, "書き出しで保存済みコメントが変更されました。")
        report["cancelPreservedDraft"] = true
        report["allSourceBytesUnchanged"] = true
        report["savedCommentsBytesUnchanged"] = true
        report["sourceSHA256"] = original.mapValues(sha256)
        report["resultScope"] = "ZIP extraction, entry selection, and recompilation are checked separately by the caller."
    }

    func run() async {
        var passed = false
        do { try await exercise(); passed = true }
        catch { report["error"] = error.localizedDescription; try? screenshot("project-export-failure.png", sheet: true) }
        let backendPID = model.backend.process?.processIdentifier
        await model.stop()
        do {
            try await waitUntil("専用バックエンドの終了", timeout: 10, checkErrors: false) { model.backend.process?.isRunning != true }
            if let pid = backendPID { try require(Darwin.kill(pid, 0) != 0 && errno == ESRCH, "専用バックエンドが残っています。") }
            report["backendStopped"] = true
        } catch { passed = false; report["backendStopped"] = false; report["shutdownError"] = error.localizedDescription }
        report["status"] = passed ? "passed" : "failed"
        report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
        let reportURL = output.appendingPathComponent("project-export-report.json")
        do { try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: reportURL) }
        catch { passed = false; FileHandle.standardError.write(Data("書き出しテストのレポートを保存できませんでした。\n".utf8)) }
        if let data = try? JSONSerialization.data(withJSONObject: ["status": passed ? "passed" : "failed", "report": reportURL.path]) {
            FileHandle.standardOutput.write(data); FileHandle.standardOutput.write(Data([10]))
        }
        window.orderOut(nil)
        Darwin.exit(passed ? 0 : 1)
    }
}

@main
struct ProjectExportSmoke {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        do { let runner = try ProjectExportSmokeRunner(); Task { @MainActor in await runner.run() }; app.run() }
        catch { FileHandle.standardError.write(Data("書き出しテストを開始できません: \(error.localizedDescription)\n".utf8)); Darwin.exit(1) }
    }
}
