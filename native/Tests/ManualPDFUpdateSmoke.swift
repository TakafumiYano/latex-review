import AppKit
import Foundation
import PDFKit
import SwiftUI

private struct ManualPending: Decodable {
    let id: String
    let file: String
    let line: Int
    let original: String
    let replacement: String
    let anchor: ReviewAnchor
}
private struct ManualServiceState: Decodable { let textEditPending: [ManualPending]? }
private struct ManualCase { let file: String; let quote: String; let replacement: String }

/// Real Tectonic and production native model/PDFKit, isolated source copies only.
/// No OS/HID input, Codex request, user manuscript or ordinary app settings.
@MainActor
private final class ManualPDFUpdateRunner {
    let model = ReviewModel.shared
    let fixtures: URL
    let output: URL
    let window: NSWindow
    var records: [[String: Any]] = []
    var phase = "initialization"

    init() throws {
        let env = ProcessInfo.processInfo.environment
        guard let f = env["LATEX_REVIEW_MANUAL_FIXTURES"], let o = env["LATEX_REVIEW_TEST_OUTPUT"],
              let s = env["LATEX_REVIEW_SUPPORT_DIR"], !FileManager.default.fileExists(atPath: s),
              FileManager.default.fileExists(atPath: f + "/demo/main.tex"),
              FileManager.default.fileExists(atPath: f + "/image-review/main.tex") else {
            throw ReviewFailure(message: "Fresh isolated fixture/output/support paths are required")
        }
        fixtures = URL(fileURLWithPath: f).resolvingSymlinksInPath(); output = URL(fileURLWithPath: o)
        let settings = URL(fileURLWithPath: s).appendingPathComponent("Settings")
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["root": fixtures.appendingPathComponent("demo").path])
            .write(to: settings.appendingPathComponent("settings.json"))
        for name in ["demo", "image-review"] {
            let meta = fixtures.appendingPathComponent(name + "/.latex-review")
            try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["mainFile": "main.tex", "engine": "tectonic"])
                .write(to: meta.appendingPathComponent("project.json"))
        }
        window = NSWindow(contentRect: NSRect(x: 80, y: 100, width: 1280, height: 850),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "原稿を即保存・PDFを手動更新 — 隔離検証"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ReviewRootView(model: model))
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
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
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw ReviewFailure(message: "Timed out: \(label)")
    }
    func pending() async throws -> [ManualPending] {
        let state: ManualServiceState = try await model.request("/api/state")
        return state.textEditPending ?? []
    }
    func isOpen(_ project: URL) -> Bool {
        guard let path = model.state?.project?.root else { return false }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
            == project.resolvingSymlinksInPath().standardizedFileURL.path
    }
    func buildSnapshot(_ project: URL) throws -> (id: String, bytes: Data) {
        let data = try Data(contentsOf: project.appendingPathComponent(".latex-review/project.json"))
        guard let saved = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let build = saved["build"] as? [String: Any], let id = build["id"] as? String,
              let pdfFile = build["pdfFile"] as? String else { throw ReviewFailure(message: "Missing successful build metadata") }
        return (id, try Data(contentsOf: project.appendingPathComponent(pdfFile)))
    }
    func buildCount() throws -> Int {
        let files = try FileManager.default.contentsOfDirectory(at: DiagnosticsStore.shared.sessionDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("backend-") && $0.pathExtension == "jsonl" }
        var count = 0
        for file in files {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") {
                if let data = String(line).data(using: .utf8),
                   let item = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   item["event"] as? String == "build.started" { count += 1 }
            }
        }
        return count
    }
    func compact(_ value: String) -> String { value.filter { !$0.isWhitespace } }
    func anchor(_ quote: String) throws -> ReviewAnchor {
        guard let document = model.pdfDocument else { throw ReviewFailure(message: "PDF has not loaded") }
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index), let text = page.string else { continue }
            var normalized = "", offsets: [Int] = [], offset = 0
            for scalar in text.unicodeScalars {
                let character = String(scalar), count = character.utf16.count
                if !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    normalized += character; offsets += Array(repeating: offset, count: count)
                }
                offset += count
            }
            let found = (normalized as NSString).range(of: compact(quote))
            if found.location == NSNotFound { continue }
            let start = offsets[found.location], last = offsets[NSMaxRange(found) - 1]
            guard let selection = page.selection(for: NSRange(location: start, length: last - start + 1)), let selected = selection.string else { continue }
            try require(compact(selected) == compact(quote), "PDFKit selected different text")
            let bounds = page.bounds(for: .mediaBox)
            let rects = selection.selectionsByLine().compactMap { PDFReviewGeometry.normalizedRect($0.bounds(for: page), pageBounds: bounds) }
            try require(!rects.isEmpty, "PDFKit selection has no geometry")
            var result = ReviewAnchor(kind: "text", page: index + 1, rects: rects, quote: selected,
                buildId: model.state?.project?.pdfBuildId, pageWidth: bounds.width, pageHeight: bounds.height, rotation: page.rotation)
            if let context = PDFReviewGeometry.textContext(selection: selection, page: page, quote: selected) {
                result.before = context.before; result.after = context.after
            }
            return result
        }
        throw ReviewFailure(message: "Text not found in displayed PDF: \(quote)")
    }
    func save(anchor: ReviewAnchor, expectedCurrent: String, replacement: String) async throws {
        try await model.prepareTextEdit(anchor: anchor)
        try require(model.textEditPreparation?.supported == true, "Prepare rejected: \(model.textEditPreparation?.reason ?? model.textEditError ?? "unknown")")
        try require(model.textEditPreparation?.original == expectedCurrent, "Editor did not load the current source text")
        model.textEditReplacement = replacement; try await model.applyTextEdit()
        try await wait("saving source") { !model.busy && !model.showingTextEdit }
    }
    func assertPDF(_ project: URL, _ baseline: (id: String, bytes: Data), _ count: Int) throws {
        let current = try buildSnapshot(project)
        try require(current.id == baseline.id && current.bytes == baseline.bytes, "Saving source changed the PDF")
        try require(model.state?.project?.pdfBuildId == baseline.id, "Displayed PDF build ID changed")
        try require(try buildCount() == count, "An unexpected compiler invocation occurred")
    }
    func assertSources(_ project: URL, _ originals: [String: String], _ cases: [ManualCase], _ replacements: [Int: String]) throws {
        for (file, original) in originals {
            var expected = original
            for (index, replacement) in replacements.sorted(by: { $0.key < $1.key }) where cases[index].file == file {
                expected = expected.replacingOccurrences(of: cases[index].quote, with: replacement)
            }
            try require(try String(contentsOf: project.appendingPathComponent(file), encoding: .utf8) == expected, "Source differs outside requested spans: \(file)")
        }
    }
    func screenshot(_ filename: String) async throws {
        try await Task.sleep(nanoseconds: 600_000_000); window.contentView?.layoutSubtreeIfNeeded()
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), output.appendingPathComponent(filename).path]
        try process.run(); process.waitUntilExit()
        try require(process.terminationStatus == 0, "Cannot capture isolated test window")
    }

    func exerciseProject(_ name: String, cases: [ManualCase], initial: Bool) async throws {
        phase = "\(name): baseline"
        let project = fixtures.appendingPathComponent(name)
        var originals: [String: String] = [:]
        for file in Set(cases.map(\.file)) { originals[file] = try String(contentsOf: project.appendingPathComponent(file), encoding: .utf8) }
        let image = project.appendingPathComponent("images/measurement.png"), imageBytes = try? Data(contentsOf: image)
        if !initial {
            _ = try await model.transact("/api/project", body: ["root": project.path, "mainFile": "main.tex", "engine": "tectonic"])
            _ = try await model.transact("/api/build")
        }
        try await wait("baseline PDF") { !model.busy && model.state?.project?.pdfStale == false && model.currentPDFIsLoaded }
        try require(isOpen(project), "Wrong fixture opened: \(model.state?.project?.root ?? "none") != \(project.path)")
        model.selectPDFMode(.text); try require(model.canSelectPDFText, "Text editing is not ready")
        let baseline = try buildSnapshot(project), count = try buildCount()
        let anchors = try cases.map { try anchor($0.quote) }, overlap = try anchor(String(cases[0].quote.prefix(12)))
        try JSONEncoder().encode(anchors).write(to: output.appendingPathComponent("\(name)-baseline-anchors.json"))
        var replacements: [Int: String] = [:]
        for index in cases.indices {
            phase = "\(name): save \(index + 1)"
            try await save(anchor: anchors[index], expectedCurrent: cases[index].quote, replacement: cases[index].replacement)
            replacements[index] = cases[index].replacement
            try assertSources(project, originals, cases, replacements); try assertPDF(project, baseline, count)
            let saved = try await pending()
            try require(saved.count == index + 1, "Pending list did not gain exactly one distinct edit")
            try require(model.state?.project?.pdfStale == true && model.state?.project?.textEditReady == true,
                        "Tracked pending source must remain editable with the original PDF")
        }
        phase = "\(name): reopen pending editor"
        let savedItems = try await pending()
        guard let listed = savedItems.first(where: { $0.replacement == cases[2].replacement }) else {
            throw ReviewFailure(message: "Pending list is missing the saved replacement")
        }
        try await model.preparePendingTextEdit(id: listed.id)
        try require(model.textEditPreparation?.supported == true && model.textEditPreparation?.original == cases[2].replacement,
                    "Pending list entry did not reopen the current saved source")
        model.discardTextEdit()
        try assertSources(project, originals, cases, replacements); try assertPDF(project, baseline, count)
        phase = "\(name): partial overlap"
        var overlapRejected = false
        do { try await model.prepareTextEdit(anchor: overlap); overlapRejected = model.textEditPreparation?.supported == false }
        catch { overlapRejected = true }
        model.discardTextEdit()
        try require(overlapRejected, "A partially overlapping original selection was accepted")
        try assertSources(project, originals, cases, replacements); try assertPDF(project, baseline, count)

        phase = "\(name): re-edit original selection"
        let secondReplacement = cases[0].replacement + "この追記も即座に原稿へ保存します。"
        try await save(anchor: anchors[0], expectedCurrent: cases[0].replacement, replacement: secondReplacement)
        replacements[0] = secondReplacement
        try assertSources(project, originals, cases, replacements)
        let reedited = try await pending()
        try require(reedited.count == 3, "Re-editing added a duplicate pending item")
        try assertPDF(project, baseline, count)
        phase = "\(name): undo without build"
        try await model.undoTextEdit(); try await wait("undo source") { !model.busy }
        replacements[0] = cases[0].replacement
        try assertSources(project, originals, cases, replacements)
        let undone = try await pending()
        try require(undone.count == 3, "Undo lost earlier pending edits")
        try assertPDF(project, baseline, count)

        phase = "\(name): external source conflict"
        let main = project.appendingPathComponent("main.tex"), beforeExternal = try Data(contentsOf: main)
        // Keep the exact file, including sub-millisecond mtime, for the next
        // independent test. Rewriting its bytes alone invalidates stat evidence.
        let preserved = project.appendingPathComponent(".manual-external-source-backup")
        try FileManager.default.moveItem(at: main, to: preserved)
        var external = beforeExternal; external.append(Data("\n% isolated external edit\n".utf8))
        try external.write(to: main, options: .atomic)
        var externalRejected = false
        do {
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(anchors[0]))
            let result: TextEditPreparation = try await model.request("/api/text-edits/prepare", method: "POST", body: ["anchor": object])
            externalRejected = !result.supported
        } catch { externalRejected = true }
        try require(externalRejected, "External source changes were accepted as tracked edits")
        try require(try Data(contentsOf: main) == external, "Rejected prepare modified external source")
        try FileManager.default.removeItem(at: main)
        try FileManager.default.moveItem(at: preserved, to: main)
        try await model.refresh()
        try assertPDF(project, baseline, count)

        phase = "\(name): restart and reopen"
        let pendingIDs = try await pending().map(\.id), oldPID = model.backend.process?.processIdentifier
        await model.stop(); await model.start()
        try await wait("backend restart") { model.state != nil && !model.busy && model.baseURL != nil }
        try require(model.backend.process?.processIdentifier != oldPID, "Backend did not restart")
        let restarted = try await pending()
        try require(restarted.map(\.id) == pendingIDs, "Backend restart lost pending edit identities")
        model.openProjectURL(project)
        try await wait("native project reopen") { !model.busy && isOpen(project) && model.currentPDFIsLoaded }
        let reopened = try await pending()
        try require(reopened.map(\.id) == pendingIDs, "Project reopen lost pending edits")
        model.selectPDFMode(.text); try require(model.canSelectPDFText, "Pending PDF is not editable after restart/reopen")
        try assertSources(project, originals, cases, replacements); try assertPDF(project, baseline, count)
        if name == "demo" { try await screenshot("manual-pdf-pending.png") }

        phase = "\(name): one explicit PDF update"
        model.build()
        try await wait("manual PDF update") { !model.busy && model.state?.project?.pdfStale == false && model.currentPDFIsLoaded }
        let updated = try buildSnapshot(project)
        try require(updated.id != baseline.id && updated.bytes != baseline.bytes, "Manual update did not replace the PDF")
        try require(try buildCount() == count + 1, "Manual update must compile exactly once")
        let finished = try await pending()
        try require(finished.isEmpty, "Successful manual update did not clear pending edits")
        let pdfText = compact(model.pdfDocument?.string ?? "")
        for replacement in replacements.values { try require(pdfText.contains(compact(replacement)), "Updated PDF is missing saved text") }
        try assertSources(project, originals, cases, replacements)
        if let imageBytes { try require(try Data(contentsOf: image) == imageBytes, "Text editing changed an image") }
        records.append(["project": name, "passed": true, "consecutiveSaves": 3,
                        "laterSourceOffsetsPreserved": true, "originalSelectionLoadsCurrentReplacement": true,
                        "pendingListLoadsCurrentReplacement": true,
                        "undoWithoutCompile": true, "restartAndReopenRestoredPending": true,
                        "partialOverlapRejected": overlapRejected, "externalSourceChangeRejected": externalRejected,
                        "manualBuilds": 1, "baselineBuildID": baseline.id, "updatedBuildID": updated.id,
                        "compileCountAfterBaseline": count, "compileCountAfterManual": try buildCount(),
                        "sourceFiles": originals.keys.sorted(), "pendingCleared": true])
    }

    func run() async {
        var success = false
        var report: [String: Any] = ["scope": "Production native model/PDFKit, real Tectonic, two isolated copies. No OS/HID or Codex. Compiler counts use backend build.started events.", "fixtures": fixtures.path]
        do {
            phase = "start first baseline"; await model.start()
            let demo = [
                ManualCase(file: "main.tex", quote: "逆問題とは、観測データから原因を推定する問題です。", replacement: "逆問題では、観測データに含まれる情報と推定に用いる条件を区別しながら、原因を慎重に求めます。"),
                ManualCase(file: "main.tex", quote: "たとえば、体の外で測った磁場から、脳の中の電流の分布を考える問題があります。", replacement: "たとえば、頭の外で測った磁場から脳内の電流分布を推定します。"),
                ManualCase(file: "sections/model.tex", quote: "この例では、観測モデルを別のLaTeXファイルに分けてあります。", replacement: "この例では、観測モデルを別ファイルに分離して管理しています。")]
            try await exerciseProject("demo", cases: demo, initial: true)
            let image = [
                ManualCase(file: "main.tex", quote: "ノイズを含む観測値に、周期が既知の正弦波モデルを当てはめます。", replacement: "ノイズを含む観測値に対して、周期が既知の正弦波モデルを用い、説明できる成分と残差を比較します。"),
                ManualCase(file: "main.tex", quote: "ここでは、動作確認のために生成した60点の合成データを使います。", replacement: "ここでは、保存動作を確認するために生成した60点の合成データを使います。"),
                ManualCase(file: "main.tex", quote: "修正後は、図の色・凡例と説明文が一致しているかをPDF上で確認します。", replacement: "手動更新後は、図の色・凡例と説明文が一致しているかをPDF上で確認します。")]
            try await exerciseProject("image-review", cases: image, initial: false)
            try require(try buildCount() == 4, "Expected exactly two baseline and two manual builds")
            report["compilerInvocations"] = try buildCount(); success = true
        } catch { report["error"] = error.localizedDescription; model.discardTextEdit(); try? await screenshot("manual-pdf-failure.png") }
        report["phase"] = phase; report["projects"] = records; report["status"] = success ? "passed" : "failed"
        report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
        await model.stop(); DiagnosticsStore.shared.markCleanExit()
        let destination = output.appendingPathComponent("manual-pdf-update-report.json")
        try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: destination)
        FileHandle.standardOutput.write(Data("\(success ? "PASSED" : "FAILED"): \(destination.path)\n".utf8))
        window.orderOut(nil); Darwin.exit(success ? 0 : 1)
    }
}

@main
struct ManualPDFUpdateSmoke {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.regular)
        do { let runner = try ManualPDFUpdateRunner(); Task { @MainActor in await runner.run() }; NSApp.run() }
        catch { FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)); Darwin.exit(1) }
    }
}
