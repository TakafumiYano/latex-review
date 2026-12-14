import AppKit
import Foundation
import PDFKit
import SwiftUI

/// Exercises the production editor/model with real TeX in an isolated project.
/// Uses PDFKit selections, never Codex or a user's original manuscript.
@MainActor
final class DirectTextEditSmokeRunner {
    let model = ReviewModel.shared
    let window: NSWindow
    let project: URL
    let output: URL
    var report: [String: Any] = ["codexInvocations": 0,
        "interactionScope": "Production model and rendered SwiftUI editor with PDFKit selections and real Tectonic; no mouse automation."]

    init() throws {
        let env = ProcessInfo.processInfo.environment
        guard let p = env["LATEX_REVIEW_TEXT_PROJECT"], let o = env["LATEX_REVIEW_TEST_OUTPUT"],
              let s = env["LATEX_REVIEW_SUPPORT_DIR"], !FileManager.default.fileExists(atPath: s),
              FileManager.default.fileExists(atPath: p + "/main.tex") else {
            throw ReviewFailure(message: "未使用のテスト用原稿とSUPPORT_DIR、TEST_OUTPUTが必要です。")
        }
        project = URL(fileURLWithPath: p).resolvingSymlinksInPath()
        output = URL(fileURLWithPath: o)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        window = NSWindow(contentRect: NSRect(x: 80, y: 100, width: 1240, height: 820),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "文章の直接修正 — ネイティブ検証"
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

    func readyPDF() async throws {
        try await wait("PDF更新") { !model.busy && model.state?.project?.pdfStale == false && model.currentPDFIsLoaded }
        await model.loadPDFIfNeeded()
    }

    func manualBuild() async throws {
        model.build()
        try await readyPDF()
    }

    func pdfBytes() throws -> Data {
        let metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: project.appendingPathComponent(".latex-review/project.json"))) as? [String: Any]
        guard let build = metadata?["build"] as? [String: Any], let path = build["pdfFile"] as? String else {
            throw ReviewFailure(message: "PDF保存先を確認できません。")
        }
        return try Data(contentsOf: project.appendingPathComponent(path))
    }

    func selection(_ quote: String) -> PDFSelection? {
        guard let document = model.pdfDocument else { return nil }
        let needle = quote.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.map(String.init).joined()
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index), let source = page.string else { continue }
            var text = "", offsets: [Int] = [], offset = 0
            for scalar in source.unicodeScalars {
                let string = String(scalar), length = string.utf16.count
                if !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    text += string
                    offsets += Array(repeating: offset, count: length)
                }
                offset += length
            }
            let range = (text as NSString).range(of: needle)
            if range.location != NSNotFound {
                let start = offsets[range.location], last = offsets[NSMaxRange(range) - 1]
                return page.selection(for: NSRange(location: start, length: last - start + 1))
            }
        }
        return nil
    }

    func anchor(_ quote: String) throws -> ReviewAnchor {
        guard let document = model.pdfDocument,
              let selection = selection(quote),
              let page = selection.pages.first,
              let rect = PDFReviewGeometry.normalizedRect(selection.bounds(for: page), pageBounds: page.bounds(for: .mediaBox)) else {
            throw ReviewFailure(message: "PDFに選択する文章がありません: \(quote)")
        }
        let bounds = page.bounds(for: .mediaBox)
        let lines = selection.selectionsByLine().compactMap { PDFReviewGeometry.normalizedRect($0.bounds(for: page), pageBounds: bounds) }
        return ReviewAnchor(kind: "text", page: document.index(for: page) + 1,
            rects: lines.isEmpty ? [rect] : lines, quote: selection.string ?? quote, buildId: model.state?.project?.pdfBuildId,
            pageWidth: bounds.width, pageHeight: bounds.height, rotation: page.rotation)
    }

    func screenshot(_ name: String) async throws {
        try await Task.sleep(nanoseconds: 500_000_000)
        let target = window.attachedSheet ?? window
        target.contentView?.layoutSubtreeIfNeeded()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(target.windowNumber), output.appendingPathComponent(name).path]
        try process.run(); process.waitUntilExit()
        try require(process.terminationStatus == 0, "画面を保存できませんでした。")
    }

    func exercise() async throws {
        let file = project.appendingPathComponent("main.tex")
        let original = try Data(contentsOf: file)
        let image = project.appendingPathComponent("images/measurement.png")
        let originalImage = try Data(contentsOf: image)
        let quote = "ここでは、動作確認のために生成した60点の合成データを使います。"
        let replacement = "ここでは、編集内容を確認するために生成した60点の合成データを使用します。"
        report["phase"] = "compile original"
        await model.start()
        try await wait("起動") { model.state != nil && !model.busy }
        _ = try await model.transact("/api/project", body: ["root": project.path, "mainFile": "main.tex", "engine": "tectonic"])
        _ = try await model.transact("/api/build")
        try await readyPDF()
        try require(model.selectionMode == .region, "初期モードが範囲コメントではありません。")
        var region = try anchor(quote); region.kind = "region"
        model.handlePDFSelection(anchor: region, imageData: nil)
        try require(model.draftAnchor?.kind == "region" && !model.showingTextEdit, "範囲選択がコメントに入りません。")
        model.closeDraft()

        // Simulate a document last compiled by 0.4.x without the content-SHA
        // evidence needed for direct editing. Only an explicit PDF update may rebuild.
        let legacyBuild = model.state?.project?.pdfBuildId
        let legacyPDF = try pdfBytes()
        let metadata = project.appendingPathComponent(".latex-review/project.json")
        var stored = try JSONSerialization.jsonObject(with: Data(contentsOf: metadata)) as! [String: Any]
        var build = stored["build"] as! [String: Any]
        build.removeValue(forKey: "contentFingerprint"); stored["build"] = build
        try JSONSerialization.data(withJSONObject: stored).write(to: metadata, options: .atomic)
        _ = try await model.transact("/api/project", body: ["root": project.path, "mainFile": "main.tex", "engine": "tectonic"])
        try require(model.state?.project?.textEditReady == false, "旧PDFの準備状態を判定できません。")
        report["phase"] = "legacy PDF waits for explicit update"
        model.selectPDFMode(.text)
        try await Task.sleep(nanoseconds: 300_000_000)
        try require(!model.busy && model.state?.project?.pdfBuildId == legacyBuild && !model.canSelectPDFText,
                    "モード切替で旧PDFが自動更新されました。")
        try require(try pdfBytes() == legacyPDF, "モード切替でPDFが変更されました。")
        try await manualBuild()
        try await wait("文字修正モードの準備") { model.canSelectPDFText && !model.busy }
        try require(model.state?.project?.pdfBuildId != legacyBuild, "明示的な更新で旧PDFが更新されません。")
        try require(try Data(contentsOf: file) == original, "モード切替で原稿が変更されました。")
        report["legacyPDFWaitsForManualUpdate"] = true
        report["regionSelectionOpensCommentOnly"] = true
        try await screenshot("selection-modes.png")
        let originalBuild = model.state?.project?.pdfBuildId
        let originalPDF = try pdfBytes()
        let selected = try anchor(quote)
        model.handlePDFSelection(anchor: selected, imageData: nil)
        model.selectPDFMode(.region)
        model.selectPDFMode(.text)
        try await Task.sleep(nanoseconds: 200_000_000)
        try require(!model.showingTextEdit, "モード切替前の文字選択から編集画面が開きました。")
        report["queuedTextEditCancelledOnModeChange"] = true
        report["selectedQuote"] = selected.quote
        try JSONEncoder().encode(selected).write(to: output.appendingPathComponent("selected-anchor.json"))
        model.handlePDFSelection(anchor: selected, imageData: nil)
        try await wait("文章の編集位置の確認") { model.textEditPreparation != nil && !model.textEditLoading }
        try require(model.showingTextEdit && model.textEditPreparation?.supported == true, "通常の文章を編集できません: \(model.textEditPreparation?.reason ?? model.textEditError ?? "理由なし")")
        try require(model.draftAnchor == nil, "文字選択がコメントdraftを作成しています。")
        report["textSelectionOpensEditorWithoutComment"] = true
        try require(model.textEditPreparation?.file == "main.tex", "対象ファイルが異なります。")
        model.textEditReplacement = replacement
        model.requestCloseTextEdit()
        try require(model.showingTextEdit && model.textEditDiscardConfirmation && model.textEditReplacement == replacement,
                    "未保存の文章を閉じる操作で入力が失われました。")
        model.textEditDiscardConfirmation = false
        report["unsavedClosePreservedInput"] = true
        try await wait("編集画面") { window.attachedSheet != nil }
        try await screenshot("text-edit-before-save.png")

        report["phase"] = "save source then explicitly compile revised PDF"
        try await model.applyTextEdit()
        let expected = String(data: original, encoding: .utf8)!.replacingOccurrences(of: quote, with: replacement)
        try require(try Data(contentsOf: file) == Data(expected.utf8), "保存直後の原稿が期待する文章と異なります。")
        try require(model.state?.project?.pdfBuildId == originalBuild && model.state?.project?.pdfStale == true,
                    "原稿保存でPDFが自動更新されました。")
        try require(try pdfBytes() == originalPDF, "原稿保存でPDFのバイトが変更されました。")
        report["saveChangedSourceWithoutBuild"] = true
        try await manualBuild()
        try require(model.state?.project?.pdfBuildId != originalBuild, "PDFの版が更新されません。")
        try require(selection(replacement) != nil, "修正した文章がPDFへ反映されません。")
        try require(model.state?.textEditUndo != nil, "元に戻す情報がありません。")
        try require(try Data(contentsOf: image) == originalImage, "画像が変更されました。")
        try await screenshot("text-edit-updated-pdf.png")
        report["ordinaryTextUpdatedPDF"] = true

        report["phase"] = "undo source then explicitly compile original PDF"
        let revisedBuild = model.state?.project?.pdfBuildId
        let revisedPDF = try pdfBytes()
        try await model.undoTextEdit()
        try require(try Data(contentsOf: file) == original, "取り消し後の原稿バイトが元と異なります。")
        try require(model.state?.project?.pdfBuildId == revisedBuild, "取り消しでPDFが自動更新されました。")
        try require(try pdfBytes() == revisedPDF, "取り消しでPDFのバイトが変更されました。")
        report["undoChangedSourceWithoutBuild"] = true
        try await manualBuild()
        try require(selection(quote) != nil, "元の文章がPDFへ戻りません。")
        try require(model.state?.textEditUndo == nil, "取り消し済みの履歴が残っています。")
        report["undoRestoredExactSourceAndPDF"] = true
        report["imageBytesUnchanged"] = true
        report["pdfPages"] = model.pdfDocument?.pageCount ?? 0
        try await screenshot("text-edit-restored-pdf.png")

        report["phase"] = "compile literal punctuation"
        let freshSelection = try anchor(quote)
        try await model.prepareTextEdit(anchor: freshSelection)
        try require(model.textEditPreparation?.supported == true, "取り消し後に再編集できません。")
        model.textEditReplacement = "保存する文字は50% & # _ $ { } \\ ^ ~ です。"
        let punctuationBuild = model.state?.project?.pdfBuildId
        let punctuationPDF = try pdfBytes()
        try await model.applyTextEdit()
        let escaped = try String(contentsOf: file, encoding: .utf8)
        try require(escaped.contains("50\\% \\& \\# \\_ \\$ \\{ \\} \\textbackslash{} \\textasciicircum{} \\textasciitilde{}"), "LaTeX記号が文字として保存されません。")
        try require(model.state?.project?.pdfBuildId == punctuationBuild, "記号保存でPDFが自動更新されました。")
        try require(try pdfBytes() == punctuationPDF, "記号保存でPDFのバイトが変更されました。")
        try await manualBuild()
        try require(model.pdfDocument?.string?.contains("50%") == true, "記号を含む文章がPDFに表示されません。")
        let escapedBuild = model.state?.project?.pdfBuildId
        let escapedPDF = try pdfBytes()
        try await model.undoTextEdit()
        try require(try Data(contentsOf: file) == original, "記号の編集を取り消した原稿が異なります。")
        try require(model.state?.project?.pdfBuildId == escapedBuild, "記号取り消しでPDFが自動更新されました。")
        try require(try pdfBytes() == escapedPDF, "記号取り消しでPDFのバイトが変更されました。")
        try await manualBuild()
        report["literalPunctuationCompiled"] = true
    }

    func run() async {
        var passed = false
        do { try await exercise(); passed = true }
        catch { report["error"] = error.localizedDescription; try? await screenshot("text-edit-failure.png") }
        await model.stop()
        report["status"] = passed ? "passed" : "failed"
        report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
        let url = output.appendingPathComponent("direct-text-edit-report.json")
        try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: url)
        FileHandle.standardOutput.write(Data("\(passed ? "PASSED" : "FAILED"): \(url.path)\n".utf8))
        window.orderOut(nil)
        Darwin.exit(passed ? 0 : 1)
    }
}

@main
struct DirectTextEditSmoke {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.regular)
        do { let runner = try DirectTextEditSmokeRunner(); Task { @MainActor in await runner.run() }; NSApp.run() }
        catch { FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)); Darwin.exit(1) }
    }
}
