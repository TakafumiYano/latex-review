import AppKit
import CryptoKit
import Foundation
import PDFKit
import SwiftUI

@MainActor
final class ImageProjectSmokeRunner {
    private let model = ReviewModel.shared
    private let window: NSWindow
    private let output: URL
    private let projectURL: URL
    private let support: URL
    private let imageRect: NSRect
    private let instruction = "図1のキャプションを、青い点がノイズを含む観測値、オレンジ色の実線が正弦波モデルによる最小二乗近似を表すと分かる日本語に修正してください。本文や画像ファイルは変更しないでください。"
    private var report: [String: Any] = [:]

    init() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let supportPath = environment["LATEX_REVIEW_SUPPORT_DIR"], !supportPath.isEmpty,
              let outputPath = environment["LATEX_REVIEW_TEST_OUTPUT"], !outputPath.isEmpty,
              let projectPath = environment["LATEX_REVIEW_IMAGE_PROJECT"], !projectPath.isEmpty,
              let rawRect = environment["LATEX_REVIEW_IMAGE_RECT"] else {
            throw ReviewFailure(message: "SUPPORT_DIR、TEST_OUTPUT、IMAGE_PROJECT、IMAGE_RECTの各LATEX_REVIEW環境変数が必要です。")
        }
        let values = rawRect.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard values.count == 4, values.allSatisfy(\.isFinite), values[2] > 8, values[3] > 8 else {
            throw ReviewFailure(message: "LATEX_REVIEW_IMAGE_RECTはPDFの左下原点のx,y,width,height（points）で指定してください。")
        }
        imageRect = NSRect(x: values[0], y: values[1], width: values[2], height: values[3])
        support = URL(fileURLWithPath: supportPath, isDirectory: true).standardizedFileURL
        output = URL(fileURLWithPath: outputPath, isDirectory: true).standardizedFileURL
        projectURL = URL(fileURLWithPath: projectPath, isDirectory: true).resolvingSymlinksInPath()
        let normalSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LaTeX Review", isDirectory: true).standardizedFileURL
        guard support != normalSupport,
              !FileManager.default.fileExists(atPath: support.appendingPathComponent("Demo").path) else {
            throw ReviewFailure(message: "未使用のテスト専用SUPPORT_DIRを指定してください。")
        }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        window = NSWindow(contentRect: NSRect(x: 80, y: 50, width: 1320, height: 900),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "画像入りLaTeX — ネイティブ統合テスト"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ReviewRootView(model: model))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        report = ["status": "running", "startedAt": ISO8601DateFormatter().string(from: Date()),
                  "project": projectURL.path, "supportDirectory": support.path,
                  "imageRectPDFPoints": values, "screenshotMethod": "screencapture window ID"]
    }

    private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw ReviewFailure(message: message) }
    }

    private func waitUntil(_ label: String, timeout: TimeInterval = 150,
                           checkErrors: Bool = true, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return }
            if checkErrors, let error = model.errorMessage { throw ReviewFailure(message: "\(label): \(error)") }
            if checkErrors, model.state?.job?.status == "failed" {
                throw ReviewFailure(message: "\(label): \(model.state?.job?.error ?? "処理失敗")")
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw ReviewFailure(message: "\(label)が\(Int(timeout))秒以内に完了しませんでした。")
    }

    private func descendants<T: NSView>(of type: T.Type, in root: NSView?) -> [T] {
        guard let root else { return [] }
        return (root as? T).map { [$0] } ?? [] + root.subviews.flatMap { descendants(of: type, in: $0) }
    }

    private func compact(_ text: String) -> String { text.components(separatedBy: .whitespacesAndNewlines).joined() }

    private func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func caption(_ source: String) throws -> (text: String, body: String) {
        let text = source as NSString
        let expression = try NSRegularExpression(pattern: #"\\caption(?:\[[^\]]*\])?\s*\{"#)
        guard let match = expression.firstMatch(in: source, range: NSRange(location: 0, length: text.length)) else {
            throw ReviewFailure(message: "LaTeX原稿にキャプションがありません。")
        }
        let start = NSMaxRange(match.range)
        var index = start, depth = 1
        while index < text.length {
            let value = text.character(at: index)
            if value == 92 { index += 2; continue }
            if value == 123 { depth += 1 }
            if value == 125 { depth -= 1; if depth == 0 { break } }
            index += 1
        }
        guard depth == 0 else { throw ReviewFailure(message: "キャプションの括弧を読み取れません。") }
        let value = text.substring(with: NSRange(location: start, length: index - start))
        let body = text.replacingCharacters(in: NSRange(location: match.range.location, length: index + 1 - match.range.location), with: "<CAPTION>")
        return (value, body)
    }

    private func screenshot(_ filename: String) throws {
        window.makeKeyAndOrderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.displayIfNeeded()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-l", String(window.windowNumber), output.appendingPathComponent(filename).path]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run(); task.waitUntilExit()
        guard task.terminationStatus == 0,
              let data = try? Data(contentsOf: output.appendingPathComponent(filename)),
              let bitmap = NSBitmapImageRep(data: data) else {
            throw ReviewFailure(message: "ウインドウIDを指定したスクリーンショットを取得できません。")
        }
        report["screenshot"] = filename
        report["screenshotPixels"] = [bitmap.pixelsWide, bitmap.pixelsHigh]
    }

    private func event(_ type: NSEvent.EventType, at point: NSPoint, number: Int) throws -> NSEvent {
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil,
                                             eventNumber: number, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
            throw ReviewFailure(message: "範囲選択のマウスイベントを作れません。")
        }
        return event
    }

    private func selectRegion(view: PDFView, overlay: PDFRegionOverlay, page: PDFPage, buildID: String?) async throws {
        let controls = descendants(of: NSSegmentedControl.self, in: window.contentView)
        if let picker = controls.first(where: { $0.segmentCount == 2 }) {
            let targetIndex = (0..<picker.segmentCount).first(where: { picker.label(forSegment: $0)?.contains("範囲") == true }) ?? 1
            picker.selectedSegment = targetIndex
            picker.setSelected(true, forSegment: targetIndex)
            _ = picker.sendAction(picker.action, to: picker.target)
            for _ in 0..<3 { if overlay.isEnabled { break }; try await Task.sleep(nanoseconds: 1_000_000_000) }
        }
        report["modePickerActionVerified"] = overlay.isEnabled
        view.go(to: imageRect, on: page)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let regionInView = view.convert(imageRect, from: page)
        let start = view.convert(NSPoint(x: regionInView.minX, y: regionInView.maxY), to: nil)
        let end = view.convert(NSPoint(x: regionInView.maxX, y: regionInView.minY), to: nil)
        if overlay.isEnabled {
            NSApp.postEvent(try event(.leftMouseDown, at: start, number: 10), atStart: false)
            try await Task.sleep(nanoseconds: 1_000_000_000)
            NSApp.postEvent(try event(.leftMouseDragged, at: end, number: 11), atStart: false)
            try await Task.sleep(nanoseconds: 1_000_000_000)
            NSApp.postEvent(try event(.leftMouseUp, at: end, number: 12), atStart: false)
            for _ in 0..<5 { if model.draftAnchor?.kind == "region" { break }; try await Task.sleep(nanoseconds: 1_000_000_000) }
        }
        if model.draftAnchor?.kind == "region", model.draftImageData != nil {
            report["selectionPath"] = "production mode picker + posted native down/drag/up"
            report["nativeRegionGestureVerified"] = true
            return
        }

        // This fallback still exercises the production coordinate conversion,
        // crop generation, coordinator callback, and model flow. It does not
        // claim to verify native event routing or the picker binding.
        model.closeDraft()
        overlay.isEnabled = true
        overlay.mouseDown(with: try event(.leftMouseDown, at: start, number: 20))
        overlay.mouseDragged(with: try event(.leftMouseDragged, at: end, number: 21))
        overlay.mouseUp(with: try event(.leftMouseUp, at: end, number: 22))
        if model.draftAnchor?.kind == "region", model.draftImageData != nil {
            report["selectionPath"] = "production PDFRegionOverlay mouse handlers called directly"
            report["nativeRegionGestureVerified"] = false
            report["productionRegionHandlersVerified"] = true
            return
        }

        let bounds = page.bounds(for: .mediaBox)
        guard let rect = PDFReviewGeometry.normalizedRect(imageRect, pageBounds: bounds),
              let image = PDFReviewGeometry.pngDataURL(page: page, rect: imageRect) else {
            throw ReviewFailure(message: "画像の選択範囲をコメントに変換できません。")
        }
        model.beginDraft(anchor: ReviewAnchor(kind: "region", page: (view.document?.index(for: page) ?? 0) + 1,
                                             rects: [rect], buildId: buildID, pageWidth: Double(bounds.width),
                                             pageHeight: Double(bounds.height), rotation: page.rotation), imageData: image)
        report["selectionPath"] = "PDFReviewGeometry + model.beginDraft fallback"
        report["nativeRegionGestureVerified"] = false
        report["productionRegionHandlersVerified"] = false
    }

    private func exercise() async throws {
        let sourceURL = projectURL.appendingPathComponent("main.tex")
        let imageURL = projectURL.appendingPathComponent("images/measurement.png")
        let originalSource = try String(contentsOf: sourceURL, encoding: .utf8)
        let originalImage = try Data(contentsOf: imageURL)
        let originalCaption = try caption(originalSource)
        try require(originalCaption.text == "観測データ。", "テスト前の図1キャプションが想定と異なります。")
        try require(NSBitmapImageRep(data: originalImage) != nil, "プロジェクトの画像をPNGとして読み込めません。")
        report["originalImageSHA256"] = digest(originalImage)
        await model.start()
        try await waitUntil("バックエンドの初期化") { model.state != nil && !model.busy }
        model.openProjectURL(projectURL)
        try await waitUntil("画像入りPDFの生成") {
            model.state?.project?.root == projectURL.path && model.pdfDocument != nil &&
            model.state?.project?.pdfStale == false && !model.busy
        }
        guard let document = model.pdfDocument, let project = model.state?.project,
              let captionSelection = document.findString("観測データ。", withOptions: []).first,
              let page = captionSelection.pages.first else {
            throw ReviewFailure(message: "PDFに図1のキャプションがありません。")
        }
        try require(page.bounds(for: .mediaBox).contains(imageRect), "指定した画像範囲がPDFページからはみ出しています。")
        report["imagePage"] = document.index(for: page) + 1
        report["initialBuildId"] = project.pdfBuildId ?? ""
        report["initialCompile"] = "passed"
        try await waitUntil("ネイティブPDFビュー", timeout: 20) {
            descendants(of: PDFView.self, in: window.contentView).contains(where: { $0.document === document })
        }
        guard let view = descendants(of: PDFView.self, in: window.contentView).first(where: { $0.document === document }),
              let overlay = descendants(of: PDFRegionOverlay.self, in: window.contentView).first else {
            throw ReviewFailure(message: "PDFKitの領域選択ビューがありません。")
        }
        try await selectRegion(view: view, overlay: overlay, page: page, buildID: project.pdfBuildId)
        try await waitUntil("画像範囲コメントの作成", timeout: 20) {
            model.draftAnchor?.kind == "region" && model.draftImageData != nil
        }
        guard let cropped = model.draftImageData,
              let croppedData = Data(base64Encoded: String(cropped.dropFirst("data:image/png;base64,".count))),
              let bitmap = NSBitmapImageRep(data: croppedData), let anchor = model.draftAnchor,
              let normalized = anchor.rects.first else {
            throw ReviewFailure(message: "領域コメントにPNG画像が添付されていません。")
        }
        let actualRect = PDFReviewGeometry.pageRect(from: normalized, pageBounds: page.bounds(for: .mediaBox))
        let rectangleError = max(abs(actualRect.minX - imageRect.minX), abs(actualRect.minY - imageRect.minY),
                                 abs(actualRect.width - imageRect.width), abs(actualRect.height - imageRect.height))
        try require(rectangleError < 2, "ドラッグした範囲と保存された範囲の対応がずれています。")
        try croppedData.write(to: output.appendingPathComponent("selected-image-region.png"))
        report["selectedRegionPNG"] = ["width": bitmap.pixelsWide, "height": bitmap.pixelsHigh,
                                        "path": "selected-image-region.png", "sha256": digest(croppedData)]
        report["regionCoordinateErrorPoints"] = Double(rectangleError)
        model.draftText = instruction
        try await Task.sleep(nanoseconds: 1_000_000_000)
        try screenshot("image-comment-draft.png")
        model.saveComment()
        try await waitUntil("PNG付きコメントの保存", timeout: 30) {
            model.state?.comments.contains(where: { $0.text == instruction && $0.hasImage == true }) == true && !model.busy
        }
        guard let saved = model.state?.comments.first(where: { $0.text == instruction && $0.hasImage == true }) else {
            throw ReviewFailure(message: "保存した画像コメントがありません。")
        }
        report["commentHasImage"] = saved.hasImage == true
        report["commentId"] = saved.id
        if let source = saved.source {
            report["sourceCandidate"] = ["file": source.file, "line": source.line, "method": source.method, "confidence": source.confidence]
        }
        let commentsData = try Data(contentsOf: projectURL.appendingPathComponent(".latex-review/comments.json"))
        let persisted = try JSONSerialization.jsonObject(with: commentsData) as? [[String: Any]]
        guard let stored = persisted?.first(where: { $0["id"] as? String == saved.id }),
              let imageFile = stored["imageFile"] as? String else {
            throw ReviewFailure(message: "画像コメントがディスクに保存されていません。")
        }
        let storedPNG = try Data(contentsOf: projectURL.appendingPathComponent(imageFile))
        try require(storedPNG == croppedData, "コメントのPNGデータが保存時に変わりました。")
        report["persistedCommentImageMatchesCrop"] = true
        try require(model.state?.environment.codex == true, "Codex CLIを利用できません。")
        model.selectedCommentIDs = [saved.id]
        model.revise()
        try await waitUntil("画像コメントによるCodex修正と再コンパイル") {
            model.state?.job?.type == "revise" && model.state?.job?.status == "completed" &&
            model.state?.project?.pdfBuildId != project.pdfBuildId && !model.busy
        }
        let updatedSource = try String(contentsOf: sourceURL, encoding: .utf8)
        let updatedCaption = try caption(updatedSource)
        let keywords = ["青", "点", "ノイズ", "観測", "オレンジ", "実線", "正弦波", "モデル", "最小二乗", "近似"]
        try require(updatedCaption.text != originalCaption.text, "キャプションが変更されていません。")
        try require(keywords.allSatisfy { compact(updatedCaption.text).contains($0) }, "修正したキャプションに必要な説明が不足しています。")
        try require(updatedCaption.body == originalCaption.body, "キャプション以外のLaTeX本文が変更されました。")
        let updatedImage = try Data(contentsOf: imageURL)
        try require(updatedImage == originalImage, "元のPNG画像が変更されました。")
        try await waitUntil("修正後のPDFKit表示", timeout: 30) {
            compact(model.pdfDocument?.string ?? "").contains(compact(updatedCaption.text))
        }
        try require(model.pdfDocument !== document, "PDFKitが更新後のPDFへ切り替わっていません。")
        try require(model.state?.comments.first(where: { $0.id == saved.id })?.status == "review", "コメントが修正確認待ちになっていません。")
        let updatedCommentImage = try Data(contentsOf: projectURL.appendingPathComponent(imageFile))
        try require(updatedCommentImage == storedPNG, "Codex実行で添付PNGが変更されました。")
        report["codexRevision"] = "passed"
        report["updatedCaption"] = updatedCaption.text
        report["updatedBuildId"] = model.state?.project?.pdfBuildId ?? ""
        report["pdfKitContainsUpdatedCaption"] = true
        report["bodyOutsideCaptionUnchanged"] = true
        report["originalPNGUnchanged"] = true
        report["updatedImageSHA256"] = digest(updatedImage)
        report["commentPNGUnchanged"] = true
        try await Task.sleep(nanoseconds: 1_000_000_000)
        try screenshot("image-review-updated.png")
    }

    func run() async {
        var passed = false
        do { try await exercise(); passed = true }
        catch { report["error"] = error.localizedDescription; try? screenshot("image-review-failure.png") }
        let pid = model.backend.process?.processIdentifier
        await model.stop()
        do {
            try await waitUntil("バックエンド終了", timeout: 10, checkErrors: false) { model.backend.process?.isRunning != true }
            if let pid { try require(Darwin.kill(pid, 0) != 0 && errno == ESRCH, "バックエンドが終了していません。") }
            report["backendStopped"] = true
        } catch { passed = false; report["backendStopped"] = false; report["shutdownError"] = error.localizedDescription }
        report["status"] = passed ? "passed" : "failed"
        report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
        let reportURL = output.appendingPathComponent("image-project-report.json")
        do { try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: reportURL) }
        catch { passed = false; FileHandle.standardError.write(Data("画像テストのレポート保存に失敗しました。\n".utf8)) }
        let summary: [String: Any] = ["status": passed ? "passed" : "failed", "report": reportURL.path,
                                      "nativeRegionGestureVerified": report["nativeRegionGestureVerified"] ?? false]
        if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]) {
            FileHandle.standardOutput.write(data); FileHandle.standardOutput.write(Data([10]))
        }
        window.orderOut(nil)
        Darwin.exit(passed ? 0 : 1)
    }
}

@main
struct ImageProjectSmoke {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        do {
            let runner = try ImageProjectSmokeRunner()
            Task { @MainActor in await runner.run() }
            app.run()
        } catch {
            FileHandle.standardError.write(Data("画像プロジェクトのテストを開始できません: \(error.localizedDescription)\n".utf8))
            Darwin.exit(1)
        }
    }
}
