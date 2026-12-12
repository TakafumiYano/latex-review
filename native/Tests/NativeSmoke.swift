import AppKit
import Foundation
import PDFKit
import SwiftUI

@MainActor
final class NativeSmokeRunner {
    private let model = ReviewModel.shared
    private let window: NSWindow
    private let output: URL
    private let support: URL
    private let runCodex: Bool
    private let original = "逆問題とは、観測データから原因を推定する問題です。"
    private let replacement = "逆問題とは、観測されたデータを手掛かりに、そのデータを生み出した原因を推定する問題です。"
    private var report: [String: Any] = [:]

    init() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let supportPath = environment["LATEX_REVIEW_SUPPORT_DIR"], !supportPath.isEmpty,
              let outputPath = environment["LATEX_REVIEW_TEST_OUTPUT"], !outputPath.isEmpty else {
            throw ReviewFailure(message: "テスト専用のLATEX_REVIEW_SUPPORT_DIRとLATEX_REVIEW_TEST_OUTPUTが必要です。")
        }
        support = URL(fileURLWithPath: supportPath, isDirectory: true).standardizedFileURL
        output = URL(fileURLWithPath: outputPath, isDirectory: true).standardizedFileURL
        let normalSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LaTeX Review", isDirectory: true).standardizedFileURL
        guard support != normalSupport,
              !FileManager.default.fileExists(atPath: support.appendingPathComponent("Demo").path) else {
            throw ReviewFailure(message: "既存のユーザーデータを使わず、未使用のテスト専用保存先を指定してください。")
        }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        runCodex = environment["RUN_CODEX_NATIVE_E2E"] == "1"
        window = NSWindow(contentRect: NSRect(x: 100, y: 80, width: 1320, height: 900),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "LaTeXレビュー — ネイティブ統合テスト"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ReviewRootView(model: model))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        report = ["startedAt": ISO8601DateFormatter().string(from: Date()),
                  "supportDirectory": support.path,
                  "outputDirectory": output.path,
                  "codexRequested": runCodex,
                  "status": "running"]
    }

    private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw ReviewFailure(message: message) }
    }

    private func waitUntil(_ label: String, timeout: TimeInterval = 150,
                           checkErrors: Bool = true, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return }
            if checkErrors {
                if let error = model.errorMessage, !error.isEmpty { throw ReviewFailure(message: "\(label): \(error)") }
                if model.state?.job?.status == "failed" {
                    throw ReviewFailure(message: "\(label): \(model.state?.job?.error ?? "処理失敗")")
                }
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw ReviewFailure(message: "\(label)が\(Int(timeout))秒以内に完了しませんでした。")
    }

    private func pdfView(in view: NSView?) -> PDFView? {
        guard let view else { return nil }
        if let result = view as? PDFView { return result }
        for child in view.subviews { if let result = pdfView(in: child) { return result } }
        return nil
    }

    private func compact(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    private func captureWindow(named filename: String) throws {
        guard let content = window.contentView else { throw ReviewFailure(message: "画面を取得できません。") }
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
            throw ReviewFailure(message: "ネイティブ画面の画像を作成できません。")
        }
        content.cacheDisplay(in: content.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw ReviewFailure(message: "画面をPNGへ変換できません。")
        }
        try png.write(to: output.appendingPathComponent(filename))
        report["screenshot"] = filename
        report["screenshotPixels"] = [bitmap.pixelsWide, bitmap.pixelsHigh]
    }

    private func exercise() async throws {
        await model.start()
        try await waitUntil("サンプルPDFのコンパイル") {
            model.pdfDocument != nil && model.state?.project?.pdfStale == false && !model.busy
        }
        guard let document = model.pdfDocument, let project = model.state?.project else {
            throw ReviewFailure(message: "サンプル文書を読み込めませんでした。")
        }
        let expectedDemo = support.appendingPathComponent("Demo").resolvingSymlinksInPath().path
        try require(URL(fileURLWithPath: project.root).resolvingSymlinksInPath().path == expectedDemo,
                    "テスト専用のデモ原稿が選択されていません。")
        try require(document.pageCount >= 2, "サンプルのPDFページが不足しています。")
        try require(compact(document.string ?? "").contains(compact(original)), "PDFに検証対象の文章がありません。")
        report["initialCompile"] = "passed"
        report["initialPageCount"] = document.pageCount
        report["initialBuildId"] = project.pdfBuildId ?? ""
        report["backendPid"] = Int(model.backend.process?.processIdentifier ?? 0)

        try await waitUntil("PDFKitビューの表示", timeout: 20) { pdfView(in: window.contentView)?.document != nil }
        guard let view = pdfView(in: window.contentView),
              let selection = document.findString(original, withOptions: []).first,
              let page = selection.pages.first else {
            throw ReviewFailure(message: "PDFKitで対象文を選択できません。")
        }
        try require(selection.pages.count == 1, "対象文が複数ページにまたがっています。")
        view.go(to: selection)
        view.setCurrentSelection(selection, animate: false)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        report["pdfKitSelection"] = selection.string ?? ""
        report["nativePDFView"] = true

        // Queue an actual AppKit event so the production local event monitor can
        // finish the PDFKit selection through its normal mouse-up path.
        let location = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        if let event = NSEvent.mouseEvent(with: .leftMouseUp, location: location,
                                         modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil,
                                         eventNumber: 1, clickCount: 1, pressure: 0) {
            NSApp.postEvent(event, atStart: false)
        }
        for _ in 0..<5 {
            if model.draftAnchor != nil { break }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        if model.draftAnchor != nil {
            report["selectionPath"] = "PDFKit selection + posted native mouse-up"
            report["nativeSelectionGestureVerified"] = true
        } else {
            // Some headless/window-server contexts do not dispatch a synthetic
            // mouse-up. Preserve the narrower coverage explicitly in the report.
            let bounds = page.bounds(for: .mediaBox)
            let rects = selection.selectionsByLine().compactMap {
                PDFReviewGeometry.normalizedRect($0.bounds(for: page), pageBounds: bounds)
            }
            try require(!rects.isEmpty, "選択文の座標を取得できません。")
            let anchor = ReviewAnchor(kind: "text", page: document.index(for: page) + 1,
                                      rects: rects, quote: selection.string ?? original,
                                      buildId: project.pdfBuildId, pageWidth: Double(bounds.width),
                                      pageHeight: Double(bounds.height), rotation: page.rotation)
            model.beginDraft(anchor: anchor)
            report["selectionPath"] = "PDFKit selection + geometry + model.beginDraft fallback"
            report["nativeSelectionGestureVerified"] = false
        }
        try await waitUntil("コメント対象の原稿照合", timeout: 20) { model.draftAnchor != nil && model.draftSource != nil }
        guard let candidate = model.draftSource, let anchor = model.draftAnchor else {
            throw ReviewFailure(message: "コメント対象を特定できませんでした。")
        }
        try require(anchor.kind == "text", "本文選択が本文コメントになっていません。")
        try require(compact(anchor.quote).contains(compact(original)), "選択した文章とコメント対象が一致しません。")
        try require(candidate.file == "main.tex" && candidate.line > 0, "原稿の対応先がmain.texではありません。")
        report["sourceCandidate"] = ["file": candidate.file, "line": candidate.line,
                                     "confidence": candidate.confidence, "method": candidate.method]

        // Check PDF coordinate conversion and a real native crop, without
        // relying on screenshots of a browser or a mock PDF renderer.
        let bounds = page.bounds(for: .mediaBox)
        let crop = selection.bounds(for: page).insetBy(dx: -8, dy: -8).intersection(bounds)
        guard let normalized = PDFReviewGeometry.normalizedRect(crop, pageBounds: bounds) else {
            throw ReviewFailure(message: "図表範囲の正規化に失敗しました。")
        }
        let restored = PDFReviewGeometry.pageRect(from: normalized, pageBounds: bounds)
        let error = max(abs(crop.minX - restored.minX), abs(crop.minY - restored.minY),
                        abs(crop.width - restored.width), abs(crop.height - restored.height))
        try require(error < 0.01, "PDF座標の往復変換で位置が変わりました。")
        guard let imageURL = PDFReviewGeometry.pngDataURL(page: page, rect: crop),
              imageURL.hasPrefix("data:image/png;base64,"),
              let imageData = Data(base64Encoded: String(imageURL.dropFirst("data:image/png;base64,".count))),
              let image = NSBitmapImageRep(data: imageData) else {
            throw ReviewFailure(message: "選択範囲からPNG画像を生成できません。")
        }
        try require(image.pixelsWide > 1 && image.pixelsHigh > 1, "生成された選択画像が空です。")
        try imageData.write(to: output.appendingPathComponent("native-region.png"))
        report["geometryRoundTripMaxErrorPoints"] = Double(error)
        report["regionImage"] = ["file": "native-region.png", "width": image.pixelsWide, "height": image.pixelsHigh]

        let instruction = "選択した先頭の一文「\(original)」を「\(replacement)」に正確に置き換えてください。main.texのその一文だけを変更し、その他の本文・数式・組版設定は維持してください。"
        model.draftText = instruction
        try captureWindow(named: "native-draft.png")
        model.saveComment()
        try await waitUntil("ネイティブ画面からのコメント保存", timeout: 30) {
            model.state?.comments.contains(where: { $0.text == instruction }) == true && !model.busy
        }
        guard let saved = model.state?.comments.first(where: { $0.text == instruction }) else {
            throw ReviewFailure(message: "保存したコメントが見つかりません。")
        }
        try require(saved.source?.file == "main.tex" && saved.anchor.kind == "text", "保存したコメントの原稿対応が失われました。")
        report["commentSaved"] = true
        report["commentId"] = saved.id

        if runCodex {
            try require(model.state?.environment.codex == true, "Codex CLIを利用できません。")
            model.selectedCommentIDs = [saved.id]
            model.revise()
            try await waitUntil("Codex修正と更新PDFの表示") {
                model.state?.job?.type == "revise" && model.state?.job?.status == "completed" &&
                model.state?.project?.pdfBuildId != project.pdfBuildId &&
                compact(model.pdfDocument?.string ?? "").contains(compact(replacement)) && !model.busy
            }
            let source = try String(contentsOf: URL(fileURLWithPath: project.root).appendingPathComponent("main.tex"), encoding: .utf8)
            try require(source.contains(replacement), "Codexの修正がLaTeX原稿に保存されていません。")
            try require(!source.contains(original), "元の文章が置換されず残っています。")
            try require(model.state?.comments.first(where: { $0.id == saved.id })?.status == "review", "修正後のコメントが確認待ちになっていません。")
            report["codexRevision"] = "passed"
            report["updatedBuildId"] = model.state?.project?.pdfBuildId ?? ""
            report["updatedPDFContainsReplacement"] = true
            report["texContainsReplacement"] = true
        } else {
            report["codexRevision"] = "skipped: RUN_CODEX_NATIVE_E2E is not 1"
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        try captureWindow(named: "native-ui.png")
    }

    func run() async {
        var succeeded = false
        do { try await exercise(); succeeded = true }
        catch {
            report["error"] = error.localizedDescription
            try? captureWindow(named: "native-failure.png")
        }
        let backendPID = model.backend.process?.processIdentifier
        await model.stop()
        do {
            try await waitUntil("バックエンドの終了", timeout: 10, checkErrors: false) {
                model.backend.process?.isRunning != true
            }
            if let pid = backendPID {
                try require(Darwin.kill(pid, 0) != 0 && errno == ESRCH, "バックエンドプロセスが終了後も残っています。")
            }
            report["backendStopped"] = true
        } catch { succeeded = false; report["shutdownError"] = error.localizedDescription; report["backendStopped"] = false }
        report["status"] = succeeded ? "passed" : "failed"
        report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
        do {
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: output.appendingPathComponent("native-report.json"))
        } catch { succeeded = false; FileHandle.standardError.write(Data("レポート保存失敗: \(error.localizedDescription)\n".utf8)) }
        let summary: [String: Any] = ["status": succeeded ? "passed" : "failed", "report": output.appendingPathComponent("native-report.json").path,
                                      "codexRequested": runCodex, "nativeSelectionGestureVerified": report["nativeSelectionGestureVerified"] ?? false]
        if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]) {
            FileHandle.standardOutput.write(data); FileHandle.standardOutput.write(Data([10]))
        }
        window.orderOut(nil)
        Darwin.exit(succeeded ? 0 : 1)
    }
}

@main
struct NativeSmoke {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        do {
            let runner = try NativeSmokeRunner()
            Task { @MainActor in await runner.run() }
            app.run()
        } catch {
            FileHandle.standardError.write(Data("ネイティブテストを開始できません: \(error.localizedDescription)\n".utf8))
            Darwin.exit(1)
        }
    }
}
