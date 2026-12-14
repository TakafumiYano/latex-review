import AppKit
import CryptoKit
import Foundation
import PDFKit
import SwiftUI

private struct MixedTextCase { let file: String; let quote: String; let replacement: String }
private struct MixedFixture {
    let name: String; let pages: Int; let a: MixedTextCase; let b: MixedTextCase
    let caption: String; let figureHeight: CGFloat
}
private struct MixedStoredComment: Decodable {
    let id: String; let text: String; let anchor: ReviewAnchor
    let source: SourceCandidate?; let imageFile: String?
}

/// Real Tectonic, production SwiftUI/PDFKit/model/API, isolated copies only.
/// Regions use the visible production overlay's mouse handlers, never beginDraft
/// or captureRegion fallbacks. Text uses programmatic PDFKit character selections
/// and the production Coordinator. A bundled test-only fake Codex executable
/// verifies the real subprocess protocol; no OS/HID injection or real LLM calls.
@MainActor
private final class MixedReviewWorkflowRunner {
    let model = ReviewModel.shared
    let fixtures: URL
    let output: URL
    let fakeCodexConfig: URL
    let codexOnly: Bool
    let window: NSWindow
    var phase = "initialization"
    var results: [[String: Any]] = []
    var interactions: [[String: Any]] = []

    init() throws {
        let env = ProcessInfo.processInfo.environment
        guard let f = env["LATEX_REVIEW_MIXED_FIXTURES"], let o = env["LATEX_REVIEW_TEST_OUTPUT"],
              let s = env["LATEX_REVIEW_SUPPORT_DIR"], let fake = env["LATEX_REVIEW_FAKE_CODEX_CONFIG"],
              !FileManager.default.fileExists(atPath: s) else {
            throw ReviewFailure(message: "Fresh isolated fixture, output and support paths are required")
        }
        fixtures = URL(fileURLWithPath: f).resolvingSymlinksInPath(); output = URL(fileURLWithPath: o)
        fakeCodexConfig = URL(fileURLWithPath: fake)
        codexOnly = env["MIXED_CODEX_ONLY"] == "1"
        guard let executable = Bundle.main.resourceURL?.appendingPathComponent("runtime/codex"),
              FileManager.default.isExecutableFile(atPath: executable.path),
              try String(contentsOf: executable, encoding: .utf8).contains("LATEX_REVIEW_TEST_FAKE_CODEX") else {
            throw ReviewFailure(message: "This test must use its isolated fake Codex executable")
        }
        let settings = URL(fileURLWithPath: s).appendingPathComponent("Settings")
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["root": fixtures.appendingPathComponent("demo").path])
            .write(to: settings.appendingPathComponent("settings.json"))
        for name in ["demo", "image-review", "research-review", "codex-stale", "codex-pending"] {
            let meta = fixtures.appendingPathComponent(name + "/.latex-review")
            try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["mainFile": "main.tex", "engine": "tectonic"])
                .write(to: meta.appendingPathComponent("project.json"))
        }
        window = NSWindow(contentRect: NSRect(x: 70, y: 80, width: 1320, height: 880),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "文章修正と範囲コメント — 隔離統合検証"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ReviewRootView(model: model))
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }

    func require(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw ReviewFailure(message: message) }
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(240)
        while Date() < deadline {
            if predicate() { return }
            if let error = model.errorMessage { throw ReviewFailure(message: label + ": " + error) }
            if model.state?.job?.status == "failed" { throw ReviewFailure(message: model.state?.job?.error ?? label) }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw ReviewFailure(message: "Timed out: " + label)
    }
    func settle() async throws {
        for _ in 0..<4 {
            window.contentView?.layoutSubtreeIfNeeded(); window.contentView?.displayIfNeeded()
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
    func descendants<T: NSView>(_ type: T.Type, _ root: NSView?) -> [T] {
        guard let root else { return [] }
        return ((root as? T).map { [$0] } ?? []) + root.subviews.flatMap { descendants(type, $0) }
    }
    func container() throws -> PDFReviewContainer {
        guard let result = descendants(PDFReviewContainer.self, window.contentView).first(where: { $0.pdfView.document === model.pdfDocument }) else {
            throw ReviewFailure(message: "Visible production PDFReviewContainer is missing")
        }
        return result
    }
    func isOpen(_ directory: URL) -> Bool {
        guard let root = model.state?.project?.root else { return false }
        return URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL.path == directory.resolvingSymlinksInPath().standardizedFileURL.path
    }
    func compact(_ value: String) -> String { value.filter { !$0.isWhitespace } }
    func selection(_ quote: String) throws -> PDFSelection {
        guard let document = model.pdfDocument else { throw ReviewFailure(message: "PDF is not loaded") }
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index), let text = page.string else { continue }
            var normalized = "", starts: [Int] = [], ends: [Int] = [], offset = 0
            for scalar in text.unicodeScalars {
                let value = String(scalar), length = value.utf16.count
                if !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    normalized += value; starts += Array(repeating: offset, count: length); ends += Array(repeating: offset + length, count: length)
                }
                offset += length
            }
            let range = (normalized as NSString).range(of: compact(quote))
            guard range.location != NSNotFound else { continue }
            guard let selected = page.selection(for: NSRange(location: starts[range.location], length: ends[NSMaxRange(range) - 1] - starts[range.location])) else { continue }
            try require(compact(selected.string ?? "") == compact(quote), "PDFKit selected unexpected text")
            return selected
        }
        throw ReviewFailure(message: "Cannot locate PDF text: " + quote)
    }
    func sourceSnapshot(_ directory: URL) throws -> [String: Data] {
        guard let iterator = FileManager.default.enumerator(atPath: directory.path) else { throw ReviewFailure(message: "Cannot enumerate fixture") }
        var result: [String: Data] = [:]
        while let relative = iterator.nextObject() as? String {
            if relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { iterator.skipDescendants(); continue }
            let file = directory.appendingPathComponent(relative)
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { result[relative] = try Data(contentsOf: file) }
        }
        return result
    }
    func assertSource(_ directory: URL, original: [String: Data], replacements: [(MixedTextCase, String)]) throws {
        var expected = original
        for (item, replacement) in replacements {
            guard let data = expected[item.file], let text = String(data: data, encoding: .utf8) else { throw ReviewFailure(message: "Missing source fixture") }
            try require(text.components(separatedBy: item.quote).count == 2, "Expected source span is not unique")
            expected[item.file] = Data(text.replacingOccurrences(of: item.quote, with: replacement).utf8)
        }
        try require(try sourceSnapshot(directory) == expected, "Source or image bytes changed outside requested spans")
    }
    func pdfSnapshot(_ directory: URL) throws -> (id: String, bytes: Data) {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(".latex-review/project.json"))) as? [String: Any]
        guard let build = object?["build"] as? [String: Any], let id = build["id"] as? String, let file = build["pdfFile"] as? String else { throw ReviewFailure(message: "Missing PDF metadata") }
        return (id, try Data(contentsOf: directory.appendingPathComponent(file)))
    }
    func compileCount() throws -> Int {
        let logs = try FileManager.default.contentsOfDirectory(at: DiagnosticsStore.shared.sessionDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("backend-") && $0.pathExtension == "jsonl" }
        var count = 0
        for log in logs {
            for line in try String(contentsOf: log, encoding: .utf8).split(separator: "\n") {
                if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], object["event"] as? String == "build.started" { count += 1 }
            }
        }
        return count
    }
    func assertPDF(_ directory: URL, _ before: (id: String, bytes: Data), _ count: Int) throws {
        let now = try pdfSnapshot(directory)
        try require(now.id == before.id && now.bytes == before.bytes && model.state?.project?.pdfBuildId == before.id, "An implicit PDF update occurred")
        try require(try compileCount() == count, "An implicit compiler invocation occurred")
    }
    func comment(_ id: String) throws -> ReviewComment {
        guard let value = model.state?.comments.first(where: { $0.id == id }) else { throw ReviewFailure(message: "Comment identity was lost") }
        return value
    }
    func commentAssets(_ directory: URL) throws -> [String: Data] {
        let data = try Data(contentsOf: directory.appendingPathComponent(".latex-review/comments.json"))
        let stored = try JSONDecoder().decode([MixedStoredComment].self, from: data)
        var result: [String: Data] = ["comments.json": data]
        for item in stored {
            guard let image = item.imageFile else { throw ReviewFailure(message: "Region comment is missing its saved image") }
            let bytes = try Data(contentsOf: directory.appendingPathComponent(image))
            try require(bytes.starts(with: [0x89, 0x50, 0x4e, 0x47]) && NSImage(data: bytes) != nil, "Saved region image is invalid")
            result[item.id] = bytes
        }
        return result
    }

    func switchMode(_ mode: PDFReviewSelectionMode, label: String) async throws {
        model.selectPDFMode(mode); try require(model.selectionMode == mode, "Mode switch was unexpectedly rejected")
        try await settle(); try await checkScroll(label)
    }
    func checkScroll(_ label: String) async throws {
        let visible = try container(), view = visible.pdfView
        view.autoScales = false; view.scaleFactor = 1.45
        try await settle()
        guard let scroll = view.documentView?.enclosingScrollView, let documentView = scroll.documentView else { throw ReviewFailure(message: "PDF scroll view is missing") }
        let distance = documentView.bounds.height - scroll.contentView.bounds.height
        try require(distance > 40, "Fixture has no vertical scroll range")
        scroll.contentView.scroll(to: NSPoint(x: max(0, (documentView.bounds.width - scroll.contentView.bounds.width) / 2), y: distance * 0.4))
        scroll.reflectScrolledClipView(scroll.contentView); try await settle()
        let before = scroll.contentView.bounds.origin
        let point = scroll.contentView.convert(NSPoint(x: scroll.contentView.bounds.midX, y: scroll.contentView.bounds.midY), to: nil)
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -4, wheel2: 0, wheel3: 0), let content = window.contentView else { throw ReviewFailure(message: "Cannot create wheel event") }
        let screen = window.convertPoint(toScreen: point)
        cg.location = CGPoint(x: screen.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - screen.y)
        cg.timestamp = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
        guard let event = NSEvent(cgEvent: cg), let target = content.hitTest(content.superview?.convert(point, from: nil) ?? point) else { throw ReviewFailure(message: "No wheel hit target") }
        if model.selectionMode == .region { try require(target === visible.regionOverlay, "Region overlay is not active over the PDF") }
        target.scrollWheel(with: event); try await settle()
        let after = scroll.contentView.bounds.origin
        try require(abs(after.y - before.y) > 1, "PDF did not scroll after mode switch: " + label)
        interactions.append(["step": label, "mode": model.selectionMode.rawValue, "scrollBefore": [before.x, before.y], "scrollAfter": [after.x, after.y], "scale": view.scaleFactor, "handler": String(describing: type(of: target))])
    }

    func textParent(_ mode: PDFReviewSelectionMode, navigation: PDFReviewNavigation) -> PDFReviewView {
        PDFReviewView(document: model.pdfDocument, comments: [], buildID: model.state?.project?.pdfBuildId,
                      selectionMode: mode, interactionsEnabled: mode == .text && model.canSelectPDFText,
                      navigation: navigation, onSelection: { [weak self] anchor, image in self?.model.handlePDFSelection(anchor: anchor, imageData: image) },
                      onError: { [weak self] message in self?.model.errorMessage = message })
    }
    func textEditor(_ quote: String, expected: String, file: String) async throws {
        try await switchMode(.text, label: phase + ": text mode")
        let selected = try selection(quote), visible = try container().pdfView
        visible.go(to: selected); visible.setCurrentSelection(selected, animate: false); try await settle()
        let navigation = PDFReviewNavigation(), testContainer = PDFReviewContainer(frame: NSRect(x: 0, y: 0, width: 700, height: 700))
        testContainer.pdfView.document = model.pdfDocument
        let coordinator = textParent(.text, navigation: navigation).makeCoordinator()
        coordinator.install(testContainer); defer { coordinator.tearDown() }
        testContainer.pdfView.setCurrentSelection(selected, animate: false)
        coordinator.captureTextSelection(force: true)
        try await wait("text editor") { model.showingTextEdit && model.textEditPreparation != nil && !model.textEditLoading }
        try require(model.textEditPreparation?.supported == true, "Text preparation rejected: " + (model.textEditPreparation?.reason ?? "unknown"))
        try require(model.textEditPreparation?.original == expected && model.textEditPreparation?.file == file, "Text selection resolved to a wrong source span")
    }
    func saveText(_ item: MixedTextCase, expected: String, replacement: String) async throws {
        try await textEditor(item.quote, expected: expected, file: item.file)
        model.textEditReplacement = replacement
        model.selectPDFMode(.region)
        try require(model.selectionMode == .text && model.showingTextEdit && model.textEditReplacement == replacement, "Mode change discarded a text editor draft")
        try await model.applyTextEdit(); try await wait("save source") { !model.busy && !model.showingTextEdit }
    }
    func queuedSelectionGuard(_ quote: String) async throws {
        try await switchMode(.text, label: "queued selection setup")
        let navigation = PDFReviewNavigation(), testContainer = PDFReviewContainer(frame: NSRect(x: 0, y: 0, width: 700, height: 700))
        testContainer.pdfView.document = model.pdfDocument
        let coordinator = textParent(.text, navigation: navigation).makeCoordinator()
        coordinator.install(testContainer); defer { coordinator.tearDown() }
        testContainer.pdfView.setCurrentSelection(try selection(quote), animate: false)
        coordinator.scheduleTextSelection()
        model.selectPDFMode(.region); coordinator.updateParent(textParent(.region, navigation: navigation))
        model.selectPDFMode(.text); coordinator.updateParent(textParent(.text, navigation: navigation))
        try await settle()
        try require(!model.showingTextEdit && !model.hasCommentDraft, "Queued selection survived mode round-trip")
        testContainer.pdfView.setCurrentSelection(try selection(quote), animate: false)
        coordinator.captureTextSelection(force: true)
        model.selectPDFMode(.region); coordinator.updateParent(textParent(.region, navigation: navigation))
        model.selectPDFMode(.text); coordinator.updateParent(textParent(.text, navigation: navigation))
        try await settle()
        try require(!model.showingTextEdit && !model.hasCommentDraft, "Queued model editor survived mode round-trip")
        try await checkScroll("queued selection mode round-trip")
    }

    func regionRect(_ quote: String) throws -> (PDFPage, NSRect) {
        let selected = try selection(quote)
        guard let page = selected.pages.first else { throw ReviewFailure(message: "Selection page is missing") }
        return (page, selected.bounds(for: page).insetBy(dx: -2, dy: -2).intersection(page.bounds(for: .mediaBox)))
    }
    func figureRect(_ fixture: MixedFixture) throws -> (PDFPage, NSRect) {
        let (page, caption) = try regionRect(fixture.caption), bounds = page.bounds(for: .mediaBox)
        return (page, NSRect(x: bounds.width * 0.13, y: caption.minY - 2, width: bounds.width * 0.74,
                             height: fixture.figureHeight).intersection(bounds))
    }
    func mouse(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { throw ReviewFailure(message: "Cannot create local mouse event") }
        return event
    }
    func drag(_ target: (PDFPage, NSRect), label: String) async throws {
        let container = try container(), view = container.pdfView, overlay = container.regionOverlay
        let page = target.0, rect = target.1, padding = rect.insetBy(dx: -12, dy: -15).intersection(page.bounds(for: .mediaBox))
        view.autoScales = false
        view.scaleFactor = min(1.15, view.bounds.width * 0.86 / padding.width, view.bounds.height * 0.76 / padding.height)
        view.go(to: padding, on: page); try await settle()
        try require(overlay.isEnabled, "Production region overlay is disabled")
        let displayed = view.convert(rect, from: page)
        try require(view.visibleRect.insetBy(dx: 2, dy: 2).contains(displayed), "Region endpoints are outside visible PDF")
        let start = view.convert(NSPoint(x: displayed.minX, y: displayed.maxY), to: nil)
        let end = view.convert(NSPoint(x: displayed.maxX, y: displayed.minY), to: nil)
        guard let content = window.contentView else { throw ReviewFailure(message: "Missing window content") }
        let hit = content.hitTest(content.superview?.convert(start, from: nil) ?? start)
        try require(hit === overlay, "Region drag start does not hit the production overlay")
        overlay.mouseDown(with: try mouse(.leftMouseDown, start))
        overlay.mouseDragged(with: try mouse(.leftMouseDragged, end))
        overlay.mouseUp(with: try mouse(.leftMouseUp, end))
        try await settle()
        try require(model.draftAnchor?.kind == "region" && model.draftImageData?.hasPrefix("data:image/png;base64,") == true,
                    "Production region mouse handlers did not create an image comment draft")
        interactions.append(["step": label, "regionPage": model.draftAnchor?.page ?? 0, "scale": view.scaleFactor,
                             "regionPath": "visible PDFRegionOverlay.mouseDown/mouseDragged/mouseUp -> production Coordinator -> model", "osHID": false])
    }
    func saveComment(_ text: String, existingID: String? = nil, pending: Bool, expectedFile: String? = nil) async throws -> String {
        guard let anchor = model.draftAnchor else { throw ReviewFailure(message: "Missing region draft") }
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(anchor))
        let source: SourceCandidate? = try await model.request("/api/anchor", method: "POST", body: ["anchor": object])
        if pending { try require(source == nil && model.draftSource == nil && model.draftSourceNotice != nil && model.errorMessage == nil,
                                 "Pending PDF was incorrectly mapped to current source lines or deferred mapping was not explained") }
        if let source, let expectedFile { try require(source.file == expectedFile, "Region mapped to a wrong source file") }
        let previous = Set(model.state?.comments.map(\.id) ?? [])
        model.draftText = text; model.saveComment()
        try await wait("save comment") { !model.busy && !model.hasCommentDraft }
        guard let saved = model.state?.comments.first(where: { existingID == $0.id || !previous.contains($0.id) }) else { throw ReviewFailure(message: "Comment save lost identity") }
        try require(saved.text == text && saved.hasImage == true, "Comment text or image was lost")
        if pending { try require(saved.source == nil && !model.isStale(saved), "Tracked pending PDF comment is stale or points to shifted source") }
        return saved.id
    }
    func screenshot(_ name: String) async throws {
        try await settle()
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), output.appendingPathComponent(name).path]
        try process.run(); process.waitUntilExit(); try require(process.terminationStatus == 0, "Cannot capture test window")
    }
}

@MainActor
private extension MixedReviewWorkflowRunner {
    func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    func exerciseCodexDispatch(pending: Bool) async throws {
        let name = pending ? "codex-pending" : "codex-stale", directory = fixtures.appendingPathComponent(pending ? "codex-pending" : "codex-stale")
        let direct = MixedTextCase(file: "main.tex", quote: "ここでは、動作確認のために生成した60点の合成データを使います。",
                                   replacement: "ここでは、保存済みの本文修正を保ちながら60点の合成データを使います。")
        let originalCaption = "青い点はノイズを含む観測値を、オレンジ色の実線は正弦波モデルによる最小二乗近似を表す。"
        let revisedCaption = "青い点は観測値、オレンジ色の実線は正弦波モデルの近似を示す。"
        let captionEdit = MixedTextCase(file: "main.tex", quote: originalCaption, replacement: revisedCaption)
        let fixture = MixedFixture(name: name, pages: 1, a: direct, b: direct,
                                   caption: "青い点はノイズを含む観測値を、", figureHeight: 195)
        let original = try sourceSnapshot(directory), interactionStart = interactions.count
        phase = name + ": baseline"
        _ = try await model.transact("/api/project", body: ["root": directory.path, "mainFile": "main.tex", "engine": "tectonic"])
        model.build()
        try await wait("Codex fixture PDF") { !model.busy && model.currentPDFIsLoaded && model.state?.project?.pdfStale == false }
        try require(isOpen(directory) && model.pdfDocument?.pageCount == 1, "Wrong Codex fixture PDF")
        let baseline = try pdfSnapshot(directory), baselineCount = try compileCount()
        let instruction = "図の説明を「" + revisedCaption + "」に変更してください。保存済みの本文修正は保持してください。"
        if pending {
            phase = name + ": save direct text before comment"
            try await saveText(direct, expected: direct.quote, replacement: direct.replacement)
            try assertPDF(directory, baseline, baselineCount)
        }
        phase = name + ": capture and save image comment"
        try await switchMode(.region, label: phase)
        try await drag(figureRect(fixture), label: name + " image comment")
        let id = try await saveComment(instruction, pending: pending, expectedFile: "main.tex")
        let saved = try comment(id)
        let captured = try commentAssets(directory)
        guard let imageBytes = captured[id] else { throw ReviewFailure(message: "Dispatch image is missing") }
        try imageBytes.write(to: output.appendingPathComponent(name + "-saved-comment.png"))
        model.selectedCommentIDs = [id]
        if !pending {
            phase = name + ": edit then rebuild without reanchor"
            try await saveText(direct, expected: direct.quote, replacement: direct.replacement)
            try assertPDF(directory, baseline, baselineCount)
            try require(model.selectedCommentIDs == Set([id]), "Pending source change removed a dispatchable comment selection")
            model.build()
            try await wait("manual build before stale dispatch") { !model.busy && model.currentPDFIsLoaded && model.state?.project?.pdfStale == false }
            let stale = try comment(id)
            try require(model.isStale(stale) && stale.anchor == saved.anchor, "Fixture did not preserve an old PDF comment after rebuild")
            try require(model.selectedCommentIDs == Set([id]), "PDF rebuild removed a saved comment from the selection")
        }
        try assertSource(directory, original: original, replacements: [(direct, direct.replacement)])
        let beforeDispatch = try pdfSnapshot(directory), countBeforeDispatch = try compileCount()
        try require(countBeforeDispatch == baselineCount + (pending ? 0 : 1), "Unexpected pre-dispatch compile")
        try require(model.pendingTextEdits.count == (pending ? 1 : 0), "Wrong pending state before dispatch")
        try await model.refresh(); try await settle()
        let readyComment = try comment(id)
        try require(model.canReviseComment(readyComment) && model.selectedDispatchCommentIDs == Set([id]) && model.canDispatchComments,
                    "Saved comment is not eligible/selected/dispatchable without reanchoring")
        try require(readyComment.anchor == saved.anchor && readyComment.text == saved.text, "Refresh changed saved comment evidence")
        try require(model.state?.environment.codex == true, "Isolated fake CLI was not discovered")
        let witnessURL = output.appendingPathComponent(name + "-fake-codex-witness.json")
        let sourceBefore = try Data(contentsOf: directory.appendingPathComponent("main.tex"))
        let storedComments = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(".latex-review/comments.json"))) as? [[String: Any]]
        let storedSource = storedComments?.first(where: { $0["id"] as? String == id })?["source"] ?? NSNull()
        let config: [String: Any] = ["testOnly": true, "project": directory.path, "witness": witnessURL.path,
            "expectedBuildID": beforeDispatch.id, "expectedCompileCount": countBeforeDispatch, "expectedPendingCount": pending ? 1 : 0,
            "sourceBeforeSHA256": digest(sourceBefore),
            "comment": ["id": id, "instruction": instruction, "anchor": try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved.anchor)),
                        "source": storedSource, "imageSHA256": digest(imageBytes)],
            "directEdit": ["file": direct.file, "original": direct.quote, "replacement": direct.replacement],
            "edit": ["file": "main.tex", "original": originalCaption, "replacement": revisedCaption]]
        try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]).write(to: fakeCodexConfig, options: .atomic)
        try await screenshot(name + "-before-dispatch.png")
        phase = name + ": native model dispatch to real fake-CLI subprocess"
        model.revise()
        try await wait("Codex revision and PDF update") {
            !model.busy && model.state?.job?.type == "revise" && model.state?.job?.status == "completed"
                && model.currentPDFIsLoaded && model.state?.project?.pdfBuildId != beforeDispatch.id
        }
        let witness = try JSONSerialization.jsonObject(with: Data(contentsOf: witnessURL)) as? [String: Any]
        try require(witness?["status"] as? String == "passed" && witness?["noPrecompile"] as? Bool == true,
                    "Fake CLI did not verify saved evidence and the no-precompile invariant")
        try require(witness?["compileCountAtLaunch"] as? Int == countBeforeDispatch && witness?["buildIDAtLaunch"] as? String == beforeDispatch.id,
                    "An implicit build happened before the CLI process read the request")
        try require(try compileCount() == countBeforeDispatch + 1, "Codex workflow must compile exactly once after editing")
        try assertSource(directory, original: original, replacements: [(direct, direct.replacement), (captionEdit, revisedCaption)])
        let currentPDF = try pdfSnapshot(directory)
        try require(currentPDF.bytes != beforeDispatch.bytes && model.pendingTextEdits.isEmpty && model.state?.project?.pdfStale == false,
                    "Codex did not update the PDF or clear the applied pending edits")
        let text = compact(model.pdfDocument?.string ?? "")
        try require(text.contains(compact(direct.replacement)) && text.contains(compact(revisedCaption)), "Updated PDF lost the direct edit or caption change")
        let completed = try comment(id)
        try require(completed.status == "review" && completed.anchor == saved.anchor && completed.text == instruction
                    && completed.result?.contains(id) == true, "Codex completion lost comment evidence or review status")
        let afterAssets = try commentAssets(directory)
        try require(afterAssets[id] == imageBytes, "Codex workflow changed the saved comment image")
        try await screenshot(name + "-after-codex.png")
        results.append(["project": name, "passed": true, "pageCount": 1, "fakeCodexSubprocess": true,
                        "staleCommentWithoutReanchor": !pending, "pendingTextAndCommentWithoutPrecompile": pending,
                        "eligibleAndSelectionPreserved": true, "savedQuoteAndImagePassedToCLI": true,
                        "sourceOutsideSelectedSpansUnchanged": true, "directTextPreserved": true, "updatedPDFContainsBothChanges": true,
                        "commentID": id, "commentStatus": completed.status, "imageBytesUnchanged": true,
                        "compileCountBeforeDispatch": countBeforeDispatch, "compileCountAfterDispatch": try compileCount(),
                        "witness": witnessURL.path, "interactionChecks": Array(interactions[interactionStart...])])
        print("PASSED project: \(name)"); fflush(stdout); writeReport(status: "running")
    }

    func exercise(_ fixture: MixedFixture, initial: Bool) async throws {
        let directory = fixtures.appendingPathComponent(fixture.name)
        phase = fixture.name + ": baseline"
        let original = try sourceSnapshot(directory)
        if !initial {
            _ = try await model.transact("/api/project", body: ["root": directory.path, "mainFile": "main.tex", "engine": "tectonic"])
            model.build()
        }
        try await wait("baseline PDF") { !model.busy && model.currentPDFIsLoaded && model.state?.project?.pdfStale == false }
        try require(isOpen(directory) && model.pdfDocument?.pageCount == fixture.pages, "Wrong project or PDF page count")
        try require(model.state?.comments.isEmpty == true, "Fixture already contains comments")
        let baseline = try pdfSnapshot(directory), baselineCompiles = try compileCount()
        let interactionStart = interactions.count
        try await queuedSelectionGuard(fixture.a.quote)
        try assertPDF(directory, baseline, baselineCompiles)

        phase = fixture.name + ": save A"
        try await saveText(fixture.a, expected: fixture.a.quote, replacement: fixture.a.replacement)
        try assertSource(directory, original: original, replacements: [(fixture.a, fixture.a.replacement)])
        try assertPDF(directory, baseline, baselineCompiles)
        try require(model.pendingTextEdits.count == 1 && model.state?.project?.pdfReviewReady == true,
                    "Tracked text edit does not allow review of the displayed PDF")

        phase = fixture.name + ": region text comment and draft guard"
        try await switchMode(.region, label: phase)
        try await drag(regionRect(fixture.a.quote), label: "pending A text region")
        try require(compact(model.draftAnchor?.quote ?? "").contains(compact(fixture.a.quote)), "Text region quote does not contain the intended sentence")
        let draftAnchor = model.draftAnchor, draftImage = model.draftImageData
        let firstText = "本文の説明を確認してください。"
        model.draftText = firstText
        model.selectPDFMode(.text)
        try require(model.selectionMode == .region && model.draftAnchor == draftAnchor && model.draftText == firstText && model.draftImageData == draftImage,
                    "Switching modes lost an unsaved comment draft")
        model.dismissError()
        try await checkScroll("unsaved comment rejects text mode")
        try await drag(figureRect(fixture), label: "second drag while draft is dirty")
        try require(model.draftAnchor == draftAnchor && model.draftText == firstText && model.draftImageData == draftImage,
                    "A second region drag overwrote the unsaved comment draft")
        let firstID = try await saveComment(firstText, pending: true)
        try assertPDF(directory, baseline, baselineCompiles)

        phase = fixture.name + ": save B"
        try await saveText(fixture.b, expected: fixture.b.quote, replacement: fixture.b.replacement)
        try assertSource(directory, original: original, replacements: [(fixture.a, fixture.a.replacement), (fixture.b, fixture.b.replacement)])
        try assertPDF(directory, baseline, baselineCompiles)

        phase = fixture.name + ": region figure comment"
        try await switchMode(.region, label: phase)
        try await drag(figureRect(fixture), label: "pending A+B figure region")
        let secondText = "この図と本文の対応を確認してください。"
        let secondID = try await saveComment(secondText, pending: true)
        let assetsBeforeEdit = try commentAssets(directory)
        try require(firstID != secondID && model.state?.comments.count == 2, "Distinct comments lost their identities")
        try assetsBeforeEdit[firstID]?.write(to: output.appendingPathComponent(fixture.name + "-text-comment.png"))
        try assetsBeforeEdit[secondID]?.write(to: output.appendingPathComponent(fixture.name + "-figure-comment.png"))

        phase = fixture.name + ": edit comment"
        model.edit(try comment(firstID)); try await settle()
        try await checkScroll("edit existing comment")
        let revisedComment = "本文の説明と図の対応を合わせて確認してください。"
        let editedID = try await saveComment(revisedComment, existingID: firstID, pending: true)
        let assetsAfterEdit = try commentAssets(directory)
        try require(editedID == firstID && assetsAfterEdit[firstID] == assetsBeforeEdit[firstID] && assetsAfterEdit[secondID] == assetsBeforeEdit[secondID],
                    "Editing comment text changed identities or captured image bytes")

        phase = fixture.name + ": undo B"
        try await model.undoTextEdit(); try await wait("undo text") { !model.busy }
        try assertSource(directory, original: original, replacements: [(fixture.a, fixture.a.replacement)])
        try assertPDF(directory, baseline, baselineCompiles)
        try require(model.pendingTextEdits.count == 1 && model.state?.comments.count == 2, "Text undo lost comments or the earlier pending edit")
        try require(try commentAssets(directory) == assetsAfterEdit, "Text undo modified saved comments or images")

        phase = fixture.name + ": re-edit A from unchanged PDF"
        let finalA = fixture.a.replacement + "条件を確認します。"
        try await saveText(fixture.a, expected: fixture.a.replacement, replacement: finalA)
        try assertSource(directory, original: original, replacements: [(fixture.a, finalA)])
        try assertPDF(directory, baseline, baselineCompiles)
        try require(model.pendingTextEdits.count == 1, "Re-edit added a duplicate pending item")

        phase = fixture.name + ": reanchor comment before PDF update"
        model.reanchor(try comment(firstID)); try await settle()
        try await checkScroll("reanchor pending comment")
        try await drag(regionRect(fixture.b.quote), label: "pending reanchor to B")
        try require(model.draftText == revisedComment && model.editingCommentID == firstID, "Reanchoring lost comment identity or instruction")
        _ = try await saveComment(revisedComment, existingID: firstID, pending: true)
        let commentsBeforeRestart = try commentAssets(directory)
        let pendingIDs = model.pendingTextEdits.map(\.id), commentIDs = Set(model.state?.comments.map(\.id) ?? [])
        let oldPID = model.backend.process?.processIdentifier
        try await screenshot(fixture.name + "-pending-mixed.png")

        phase = fixture.name + ": restart and reopen"
        await model.stop(); await model.start()
        try await wait("restart") { !model.busy && model.currentPDFIsLoaded }
        try require(model.backend.process?.processIdentifier != oldPID, "Backend did not restart")
        model.openProjectURL(directory)
        try await wait("native reopen") { !model.busy && isOpen(directory) && model.currentPDFIsLoaded }
        try require(model.pendingTextEdits.map(\.id) == pendingIDs && Set(model.state?.comments.map(\.id) ?? []) == commentIDs,
                    "Restart/reopen lost text edits or comments")
        try require(try commentAssets(directory) == commentsBeforeRestart, "Restart/reopen changed comment text, anchors or image bytes")
        try require(model.state?.comments.allSatisfy { !model.isStale($0) && $0.source == nil } == true,
                    "Pending comments became stale or acquired shifted source links")
        try assertSource(directory, original: original, replacements: [(fixture.a, finalA)])
        try assertPDF(directory, baseline, baselineCompiles)
        try await switchMode(.region, label: "region after reopen")

        phase = fixture.name + ": one manual PDF update"
        model.build()
        try await wait("manual PDF update") { !model.busy && model.currentPDFIsLoaded && model.state?.project?.pdfStale == false }
        let updated = try pdfSnapshot(directory), afterBuildCount = try compileCount()
        try require(updated.id != baseline.id && updated.bytes != baseline.bytes && afterBuildCount == baselineCompiles + 1,
                    "Manual PDF update did not compile exactly once")
        try require(model.pendingTextEdits.isEmpty && model.pdfDocument?.pageCount == fixture.pages && compact(model.pdfDocument?.string ?? "").contains(compact(finalA)),
                    "Manual update lost saved text, changed page count or retained pending edits")
        try require(model.state?.comments.allSatisfy { model.isStale($0) } == true, "Old PDF comments were not marked stale after rebuild")
        try assertSource(directory, original: original, replacements: [(fixture.a, finalA)])

        phase = fixture.name + ": reanchor on fresh PDF"
        model.reanchor(try comment(firstID)); try await settle()
        try await checkScroll("fresh PDF reanchor mode")
        try await drag(regionRect(finalA), label: "fresh reanchor to updated A")
        _ = try await saveComment(revisedComment, existingID: firstID, pending: false, expectedFile: fixture.a.file)
        let freshFirst = try comment(firstID), staleSecond = try comment(secondID)
        try require(!model.isStale(freshFirst) && model.isStale(staleSecond), "Reanchoring refreshed the wrong comment")
        try require(freshFirst.anchor.buildId == updated.id, "Fresh reanchor retained the old PDF build ID")

        phase = fixture.name + ": new edit and comment loop after rebuild"
        try await saveText(fixture.b, expected: fixture.b.quote, replacement: fixture.b.replacement)
        try assertSource(directory, original: original, replacements: [(fixture.a, finalA), (fixture.b, fixture.b.replacement)])
        try assertPDF(directory, updated, afterBuildCount)
        try await switchMode(.region, label: phase)
        try await drag(regionRect(fixture.b.quote), label: "new PDF pending B region")
        let thirdID = try await saveComment("更新したPDFでも範囲コメントを続けます。", pending: true)
        try require(Set([firstID, secondID, thirdID]).count == 3 && model.state?.comments.count == 3 && model.pendingTextEdits.count == 1,
                    "New text/comment loop lost state")
        let finalFirst = try comment(firstID), finalSecond = try comment(secondID), finalThird = try comment(thirdID)
        try require(!model.isStale(finalFirst) && model.isStale(finalSecond) && !model.isStale(finalThird),
                    "Comment freshness no longer follows each PDF version")
        try require(model.state?.comments.allSatisfy { model.sourceForComment($0) == nil } == true,
                    "A previously mapped comment exposed an obsolete source link during new pending edits")
        _ = try commentAssets(directory)
        try assertPDF(directory, updated, afterBuildCount)
        try await screenshot(fixture.name + "-new-loop.png")
        results.append(["project": fixture.name, "passed": true, "pageCount": fixture.pages,
                        "sourceOutsideSelectedSpansUnchanged": true, "commentIDs": [firstID, secondID, thirdID],
                        "commentImagesPersisted": true, "draftGuard": true, "queuedModeCallbacksRejected": true,
                        "nullSourceWhilePending": true, "restartAndNativeReopen": true,
                        "oldCommentsStaleAfterBuild": true, "freshReanchorOnlyUpdatesOneComment": true,
                        "pendingAfterNewLoop": 1, "compileCountAfterBaseline": baselineCompiles,
                        "compileCountAfterManual": afterBuildCount, "manualBuilds": 1,
                        "interactionChecks": Array(interactions[interactionStart...])])
        print("PASSED project: \(fixture.name)"); fflush(stdout)
        writeReport(status: "running")
    }

    func writeReport(status: String, error: String? = nil) {
        var report: [String: Any] = ["status": status, "phase": phase, "projects": results, "interactions": interactions,
            "fixtureRoot": fixtures.path, "realCodexInvocations": 0,
            "codexOnly": codexOnly, "plannedWorkflows": codexOnly ? 2 : 5,
            "skippedWorkflows": codexOnly ? ["demo", "image-review", "research-review"] : [],
            "bootstrapOnlyBuilds": codexOnly ? 1 : 0,
            "fakeCodexSubprocessesPassed": results.filter { $0["fakeCodexSubprocess"] as? Bool == true }.count,
            "scope": "Real Tectonic and production SwiftUI/PDFKit/model/API. Region selections call visible production overlay mouse handlers with local NSEvents; no direct region capture/model draft fallback. Text selections use programmatic PDFKit ranges and production Coordinator. Wheel events use hit-tested responder handlers and assert actual clip movement. Two isolated fake Codex executable cases verify the actual subprocess prompt/image protocol; no real LLM requests or OS/HID injection."]
        if let error { report["error"] = error }
        if let count = try? compileCount() { report["compilerInvocations"] = count }
        try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("mixed-review-workflow-report.json"), options: .atomic)
    }
    func run() async {
        var success = false
        do {
            await model.start()
            let demo = MixedFixture(name: "demo", pages: 2,
                a: MixedTextCase(file: "main.tex", quote: "逆問題とは、観測データから原因を推定する問題です。", replacement: "逆問題では、観測から原因を推定する条件を明示します。"),
                b: MixedTextCase(file: "main.tex", quote: "たとえば、体の外で測った磁場から、脳の中の電流の分布を考える問題があります。", replacement: "たとえば、頭の外で測った磁場から脳内の電流分布を推定します。"),
                caption: "順問題と逆問題の関係。", figureHeight: 95)
            let image = MixedFixture(name: "image-review", pages: 1,
                a: MixedTextCase(file: "main.tex", quote: "ノイズを含む観測値に、周期が既知の正弦波モデルを当てはめます。", replacement: "観測値には、周期を固定した正弦波モデルを当てはめます。"),
                b: MixedTextCase(file: "main.tex", quote: "ここでは、動作確認のために生成した60点の合成データを使います。", replacement: "ここでは、保存動作を確認するための60点の合成データを使います。"),
                caption: "青い点はノイズを含む観測値を、", figureHeight: 195)
            let research = MixedFixture(name: "research-review", pages: 30,
                a: MixedTextCase(file: "sections/p15.tex", quote: "測定できる角度を狭めると、画像の境界は向きによって観測されやすさが変わります。", replacement: "測定角度を狭めると、境界の見えやすさは向きによって変わります。"),
                b: MixedTextCase(file: "sections/p28.tex", quote: "未評価の装置、ノイズ、対象集団、校正誤差を明示します。", replacement: "未評価の装置や対象集団と、雑音や校正誤差の条件を明示します。"),
                caption: "合成ファントムと投影の関係。", figureHeight: 170)
            if codexOnly {
                try await wait("isolated bootstrap PDF") { !model.busy && model.currentPDFIsLoaded && model.state?.project?.pdfStale == false }
                try require(try compileCount() == 1, "Expected one isolated startup PDF build")
            } else {
                try await exercise(demo, initial: true)
                try await exercise(image, initial: false)
                try await exercise(research, initial: false)
                try require(try compileCount() == 6, "Expected three initial and three manual compiles only")
            }
            try await exerciseCodexDispatch(pending: false)
            try await exerciseCodexDispatch(pending: true)
            let expectedBuilds = codexOnly ? 6 : 11
            try require(try compileCount() == expectedBuilds, "Unexpected compile count for the selected workflow set")
            success = true; writeReport(status: "passed")
        } catch {
            writeReport(status: "failed", error: error.localizedDescription)
            model.discardTextEdit(); try? await screenshot("mixed-review-failure.png")
        }
        await model.stop(); DiagnosticsStore.shared.markCleanExit()
        print("\(success ? "PASSED" : "FAILED"): \(output.appendingPathComponent("mixed-review-workflow-report.json").path)")
        window.orderOut(nil); Darwin.exit(success ? 0 : 1)
    }
}

@main
struct MixedReviewWorkflowSmoke {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.regular)
        do { let runner = try MixedReviewWorkflowRunner(); Task { @MainActor in await runner.run() }; NSApp.run() }
        catch { FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)); Darwin.exit(1) }
    }
}
