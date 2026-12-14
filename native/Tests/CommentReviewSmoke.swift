import AppKit
import Foundation
import PDFKit
import SwiftUI

/// Isolated native view + production model/backend + one real Tectonic build.
/// Buttons are pressed through this process's mounted AppKit NSButtons;
/// no OS/HID injection, external app control, or Codex invocation is used.
@MainActor
private final class CommentReviewRunner {
    let model = ReviewModel.shared
    let project: URL
    let output: URL
    let window: NSWindow
    var phase = "initialization"
    var checks: [String] = []
    var presses: [String] = []
    var geometry: [[String: Any]] = []
    let oldID = "11111111-1111-4111-8111-111111111111", currentID = "22222222-2222-4222-8222-222222222222", openID = "33333333-3333-4333-8333-333333333333"

    init() throws {
        let env = ProcessInfo.processInfo.environment
        guard let p = env["LATEX_REVIEW_COMMENT_FIXTURE"], let o = env["LATEX_REVIEW_TEST_OUTPUT"],
              let s = env["LATEX_REVIEW_SUPPORT_DIR"], !FileManager.default.fileExists(atPath: s),
              FileManager.default.fileExists(atPath: p + "/main.tex"),
              env["LATEX_REVIEW_CODEX_SENTINEL"] != nil else {
            throw ReviewFailure(message: "Fresh isolated project/support/output and a Codex sentinel are required")
        }
        project = URL(fileURLWithPath: p).resolvingSymlinksInPath(); output = URL(fileURLWithPath: o)
        let settings = URL(fileURLWithPath: s).appendingPathComponent("Settings")
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["root": project.path]).write(to: settings.appendingPathComponent("settings.json"))
        let metadata = project.appendingPathComponent(".latex-review")
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["mainFile": "main.tex", "engine": "tectonic"])
            .write(to: metadata.appendingPathComponent("project.json"))
        window = NSWindow(contentRect: NSRect(x: 80, y: 100, width: 1280, height: 850),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "コメントの確認 — 隔離検証"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ReviewRootView(model: model))
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }

    func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw ReviewFailure(message: message) }
    }
    func settle() async throws { try await Task.sleep(nanoseconds: 350_000_000); window.contentView?.layoutSubtreeIfNeeded() }
    func wait(_ label: String, timeout: TimeInterval = 180, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return }
            if let error = model.errorMessage ?? model.commentReviewError { throw ReviewFailure(message: "\(label): \(error)") }
            if model.state?.job?.status == "failed" { throw ReviewFailure(message: model.state?.job?.error ?? label) }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw ReviewFailure(message: "Timed out: \(label)")
    }
    func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(views) }
    func pdfView() throws -> PDFView {
        guard let root = window.contentView, let view = views(root).compactMap({ $0 as? PDFView }).first else {
            throw ReviewFailure(message: "Production PDFKit view is not mounted")
        }
        return view
    }
    func inspectorFrame() throws -> NSRect {
        guard let root = window.contentView, let split = views(root).compactMap({ $0 as? NSSplitView })
            .first(where: { $0.bounds.width > root.bounds.width * 0.8 }),
              let pane = split.subviews.filter({ $0.bounds.width >= 300 }).max(by: {
                  $0.convert($0.bounds, to: nil).midX < $1.convert($1.bounds, to: nil).midX
              }) else { throw ReviewFailure(message: "Missing native split-view inspector") }
        return pane.convert(pane.bounds, to: nil)
    }
    func nativeButton(_ identifier: String) throws -> NSButton {
        let pane = try inspectorFrame()
        guard let root = window.contentView else { throw ReviewFailure(message: "Missing test view") }
        let candidates = views(root).compactMap { $0 as? NSButton }.filter { button in
            let frame = button.convert(button.bounds, to: nil)
            var ancestor = button.superview
            while let view = ancestor { if view is NSButton { return false }; ancestor = view.superview }
            return !button.isHiddenOrHasHiddenAncestor && button.visibleRect.width > 0 && button.visibleRect.height > 0
                && frame.width > 1 && frame.height > 1 && pane.contains(NSPoint(x: frame.midX, y: frame.midY))
        }
        let trace: [[String: Any]] = candidates.map { ["class": NSStringFromClass(type(of: $0)), "title": $0.title,
            "frame": NSStringFromRect($0.convert($0.bounds, to: nil)), "enabled": $0.isEnabled] }
        try? JSONSerialization.data(withJSONObject: ["requested": identifier, "pane": NSStringFromRect(pane), "buttons": trace], options: [.prettyPrinted])
            .write(to: output.appendingPathComponent("native-button-geometry.json"))
        let point: NSPoint
        switch identifier {
        case "review.comments.pending.inspect": point = NSPoint(x: pane.minX + 80, y: pane.maxY - 61)
        case "review.comment.inspector.back": point = NSPoint(x: pane.minX + 60, y: pane.maxY - 21)
        case "review.comment.inspector.previous": point = NSPoint(x: pane.minX + 35, y: pane.maxY - 61)
        case "review.comment.inspector.next": point = NSPoint(x: pane.maxX - 35, y: pane.maxY - 61)
        case "review.comment.inspector.confirm": point = NSPoint(x: pane.midX, y: pane.minY + 28)
        case "review.comment.inspector.referencePage":
            guard let button = candidates.filter({
                let frame = $0.convert($0.bounds, to: nil)
                return frame.midY < pane.maxY - 90 && frame.midY > pane.minY + 80
            }).max(by: { $0.convert($0.bounds, to: nil).midY < $1.convert($1.bounds, to: nil).midY }) else {
                throw ReviewFailure(message: "Missing native reference-page button")
            }
            return button
        default: throw ReviewFailure(message: "Unknown test control: \(identifier)")
        }
        guard let button = candidates.first(where: { $0.convert($0.bounds, to: nil).insetBy(dx: -3, dy: -3).contains(point) }) else {
            throw ReviewFailure(message: "Missing native button at \(point): \(identifier)")
        }
        return button
    }
    func press(_ identifier: String) async throws {
        try await settle()
        if identifier == "review.comment.inspector.confirm" {
            // SwiftUI's prominent button is rendered by a hosting view, not an
            // NSButton. Route local events through our own NSApplication/window.
            // Queue the release first so a native tracking loop cannot hang.
            try require(model.canConfirmReviewedComment, "Confirm is disabled")
            let pane = try inspectorFrame(), point = NSPoint(x: pane.midX, y: pane.minY + 28)
            guard let root = window.contentView, let hit = root.hitTest(root.convert(point, from: nil)),
                  !hit.isDescendant(of: try pdfView()) else { throw ReviewFailure(message: "Confirm does not hit the inspector") }
            let timestamp = ProcessInfo.processInfo.systemUptime
            guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: timestamp,
                windowNumber: window.windowNumber, context: nil, eventNumber: 701, clickCount: 1, pressure: 1),
                  let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: timestamp + 0.02,
                windowNumber: window.windowNumber, context: nil, eventNumber: 702, clickCount: 1, pressure: 0) else {
                throw ReviewFailure(message: "Cannot create local button events")
            }
            NSApp.postEvent(up, atStart: true); NSApp.sendEvent(down)
        } else {
            let button = try nativeButton(identifier)
            try require(button.isEnabled, "Disabled native control: \(identifier)")
            button.performClick(nil)
        }
        presses.append(identifier); try await settle()
    }
    func comment(_ id: String) throws -> ReviewComment {
        guard let value = model.state?.comments.first(where: { $0.id == id }) else { throw ReviewFailure(message: "Missing comment \(id)") }
        return value
    }
    func snapshot() throws -> (id: String, bytes: Data) {
        let data = try Data(contentsOf: project.appendingPathComponent(".latex-review/project.json"))
        guard let metadata = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let build = metadata["build"] as? [String: Any], let id = build["id"] as? String,
              let file = build["pdfFile"] as? String else { throw ReviewFailure(message: "Missing baseline PDF") }
        return (id, try Data(contentsOf: project.appendingPathComponent(file)))
    }
    func diagnostics() throws -> [[String: Any]] {
        let files = try FileManager.default.contentsOfDirectory(at: DiagnosticsStore.shared.sessionDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("backend-") && $0.pathExtension == "jsonl" }
        return try files.flatMap { file in
            try String(contentsOf: file, encoding: .utf8).split(separator: "\n").compactMap { line in
                guard let data = String(line).data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }
        }
    }
    func storedComments() throws -> [ReviewComment] {
        try JSONDecoder().decode([ReviewComment].self, from: Data(contentsOf: project.appendingPathComponent(".latex-review/comments.json")))
    }
    func seed(_ buildID: String) throws {
        let longInstruction = (1...9).map { "\($0). 正則化の説明について、観測から分かることと追加条件に依存することを区別してください。具体例を保ち、結論を断定しすぎない文章にしてください。" }.joined(separator: "\n\n")
        let longResult = (1...15).map { "確認点 \($0)：観測への一致と、推定に用いる条件を分けて説明しました。本文の言い換えを行い、数式と表の意味は保持しています。現在のPDFを読み、意図した説明になっているか確認してください。" }.joined(separator: "\n\n")
        let old = ReviewComment(id: oldID, text: longInstruction,
            anchor: ReviewAnchor(kind: "region", page: 2, rects: [ReviewRect(x: 0.7, y: 0.81, width: 0.2, height: 0.13)],
                quote: "条件を加えて解を選ぶことと、新しい観測情報を得ることは同じではありません。", buildId: "historical-build-before-current"),
            source: SourceCandidate(file: "main.tex", line: 58, excerpt: "保存時の原稿候補です。", confidence: "low", method: "saved"),
            status: "review", result: longResult, createdAt: "2026-12-01T00:00:00Z")
        let current = ReviewComment(id: currentID, text: "逆問題の定義が具体的になっているか確認してください。",
            anchor: ReviewAnchor(kind: "region", page: 1, rects: [ReviewRect(x: 0.12, y: 0.25, width: 0.72, height: 0.08)],
                quote: "逆問題とは、観測データから原因を推定する問題です。", buildId: buildID),
            source: nil, status: "review", result: "観測から原因を推定するという関係を明記しました。", createdAt: "2026-12-01T00:01:00Z")
        let open = ReviewComment(id: openID, text: "このコメントはまだCodexへ依頼していません。",
            anchor: ReviewAnchor(kind: "document", quote: "", buildId: buildID), source: nil,
            status: "open", result: nil, createdAt: "2026-12-01T00:02:00Z")
        try JSONEncoder().encode([old, current, open]).write(to: project.appendingPathComponent(".latex-review/comments.json"))
    }
    func screenshot(_ name: String) async throws {
        try await settle()
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), output.appendingPathComponent(name).path]
        try process.run(); process.waitUntilExit()
        try require(process.terminationStatus == 0, "Cannot capture isolated test window")
    }
    func assertControlsVisible(_ label: String) throws {
        let pdf = try pdfView(), visible = pdf.convert(pdf.visibleRect, to: nil)
        try require(visible.width >= 350 && visible.height > 300 && !pdf.isHiddenOrHasHiddenAncestor, "PDF is not visibly beside review")
        try require(window.attachedSheet == nil, "Review opened a modal sheet")
        var record: [String: Any] = ["state": label, "window": NSStringFromRect(window.frame), "pdfVisible": NSStringFromRect(visible)]
        for suffix in ["back", "previous", "next", "confirm"] {
            let frame: NSRect
            if suffix == "confirm" {
                let pane = try inspectorFrame()
                let expected = NSRect(x: pane.minX + 14, y: pane.minY + 14, width: pane.width - 28, height: 28)
                guard let root = window.contentView, let hit = root.hitTest(root.convert(NSPoint(x: expected.midX, y: expected.midY), from: nil)),
                      !hit.isDescendant(of: pdf) else { throw ReviewFailure(message: "Missing prominent confirm hit target") }
                record["confirmHitView"] = NSStringFromClass(type(of: hit))
                record["confirmVisibilityEvidence"] = "Fixed footer frame, hit-test and actual rendered screenshots; activation uses process-local NSEvents"
                frame = window.convertToScreen(expected)
            } else {
                let element = try nativeButton("review.comment.inspector." + suffix)
                frame = window.convertToScreen(element.convert(element.bounds, to: nil))
            }
            try require(frame.width > 0 && frame.height > 0 && window.frame.insetBy(dx: -1, dy: -1).contains(frame), "Review control outside window: \(suffix)")
            record[suffix] = NSStringFromRect(frame)
        }
        geometry.append(record)
    }

    func run() async {
        var success = false
        var report: [String: Any] = ["scope": "Own native NSWindow; NSButton.performClick for global entry/back/previous/next/reference-page. Prominent confirm receives process-local NSEvents in this test window; per-card entry invokes model.startCommentReview directly (not an input click). Production backend/PDFKit, one real Tectonic build. No OS/HID or Codex.", "fixture": project.path]
        do {
            phase = "baseline build"; await model.start()
            try await wait("baseline") { !model.busy && model.currentPDFIsLoaded && model.state?.project?.pdfStale == false }
            let baseline = try snapshot(), source = try Data(contentsOf: project.appendingPathComponent("main.tex"))
            try require(model.pdfDocument?.pageCount == 2, "Expected the two-page demo")
            let firstPID = model.backend.process?.processIdentifier
            await model.stop(); try seed(baseline.id); await model.start()
            try await wait("seeded review comments") { !model.busy && model.currentPDFIsLoaded && model.state?.comments.count == 3 }
            try require(model.backend.process?.processIdentifier != firstPID, "Backend did not restart")
            try require(model.pendingReviewCount == 2 && model.canOpenCommentReview, "Pending queue or readiness is wrong")
            try require(model.isStale(try comment(oldID)) && !model.isStale(try comment(currentID)), "Seeded old/current PDF evidence is wrong")
            let selected: Set<String> = [oldID, currentID, openID]
            model.selectedCommentIDs = selected
            let pdf = try pdfView(); guard let page1 = pdf.document?.page(at: 0), let page2 = pdf.document?.page(at: 1),
                let clip = pdf.documentView?.enclosingScrollView?.contentView else { throw ReviewFailure(message: "Missing PDF pages/scroll view") }
            pdf.go(to: page2); try await settle(); let page2Origin = clip.bounds.origin
            pdf.go(to: page1); try await settle(); let page1Origin = clip.bounds.origin
            phase = "pending queue and historical page"
            try await screenshot("comment-list-visible-confirm.png")
            try await press("review.comments.pending.inspect")
            try require(model.reviewingCommentID == oldID && model.reviewCount == 2, "Global entry did not snapshot review-only queue")
            try require(!model.canMoveReviewPrevious && model.canMoveReviewNext, "Queue edge controls are wrong")
            try require(model.selectedCommentIDs == selected, "Entering review changed Codex selection")
            try require(abs(clip.bounds.origin.y - page1Origin.y) < 2, "Historical comment auto-navigated to obsolete geometry")
            try await press("review.comment.inspector.referencePage")
            try require(abs(clip.bounds.origin.y - page2Origin.y) < 2, "Historical reference did not use whole-page navigation")
            try require(!(0..<(pdf.document?.pageCount ?? 0)).contains { index in
                pdf.document?.page(at: index)?.annotations.contains { $0.contents == model.reviewedComment?.text } == true
            }, "Historical comment drew an obsolete highlight")
            try assertControlsVisible("wide historical comment")
            try await screenshot("comment-review-wide.png")
            checks.append("pending queue opens two review comments; old PDF anchor is page-reference only")

            phase = "narrow long content"
            window.setContentSize(NSSize(width: 960, height: 760)); try await settle()
            try assertControlsVisible("narrow historical comment")
            try await screenshot("comment-review-narrow-top.png")
            guard let root = window.contentView, let inspectorScroll = views(root).compactMap({ $0 as? NSScrollView }).first(where: {
                !$0.isDescendant(of: pdf) && ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height + 200
            }), let document = inspectorScroll.documentView else { throw ReviewFailure(message: "Long review content has no independent scroll view") }
            let start = inspectorScroll.contentView.bounds.origin
            inspectorScroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, document.bounds.height - inspectorScroll.contentView.bounds.height)))
            inspectorScroll.reflectScrolledClipView(inspectorScroll.contentView); try await settle()
            try require(abs(inspectorScroll.contentView.bounds.origin.y - start.y) > 100, "Long review content did not scroll")
            try assertControlsVisible("narrow long result scrolled")
            try await screenshot("comment-review-narrow-result.png")
            checks.append("long comment/result scroll independently at 960px; PDF and fixed review controls remain visible")

            phase = "previous next close reopen"
            try await press("review.comment.inspector.next")
            try require(model.reviewingCommentID == currentID && !model.canMoveReviewNext && model.canMoveReviewPrevious, "Next did not reach last pending item")
            try await press("review.comment.inspector.previous")
            try require(model.reviewingCommentID == oldID, "Previous did not restore first item")
            try await press("review.comment.inspector.back")
            try require(!model.isReviewingComment && model.selectedCommentIDs == selected, "Closing review changed selection")
            try await screenshot("comment-list-visible-confirm-narrow.png")
            model.startCommentReview(try comment(currentID)); try await settle()
            try require(model.reviewingCommentID == currentID && model.reviewCount == 3, "Per-card entry did not use all-comment queue")
            try await press("review.comment.inspector.next")
            try require(model.reviewingCommentID == openID && !model.canConfirmReviewedComment, "Unprocessed comment can be confirmed")
            var rejected = false
            do { try await model.confirmReviewedAndAdvance() } catch { rejected = true }
            try require(rejected && (try comment(openID)).status == "open", "Open comment confirmation was not rejected")
            try await press("review.comment.inspector.back")
            checks.append("model per-card/native global entries, native previous/next/back preserve selection; open item is read-only")

            phase = "unsaved draft protection"
            model.documentComment(); model.draftText = "保存していない確認用のコメントを保持してください。"
            let draft = model.draftAnchor, draftText = model.draftText
            try require(!model.canOpenCommentReview, "Unsaved draft did not disable review")
            model.startPendingReview(); model.startCommentReview(try comment(currentID))
            try require(!model.isReviewingComment && model.draftAnchor == draft && model.draftText == draftText,
                        "Review discarded or replaced an unsaved comment draft")
            model.closeDraft(); try require(!model.hasCommentDraft, "Cannot close fixture draft")
            checks.append("unsaved comment draft blocks both review entry points without losing text")

            phase = "confirm persist and advance"
            try await press("review.comments.pending.inspect")
            try await press("review.comment.inspector.confirm")
            try await wait("first confirmation", timeout: 15) { !model.commentReviewSaving && model.reviewingCommentID == self.currentID }
            try require((try comment(oldID)).status == "resolved", "First confirmation did not update model")
            try require(try storedComments().first(where: { $0.id == oldID })?.status == "resolved", "First confirmation was not persisted")
            try require(model.selectedCommentIDs == [currentID, openID], "Resolving changed unrelated Codex selections")
            try require(model.reviewCount == 2 && model.canMoveReviewPrevious, "Resolved queue item was prematurely removed")
            try await press("review.comment.inspector.previous")
            try require(model.reviewingCommentID == oldID && !model.canConfirmReviewedComment, "Resolved item cannot be revisited read-only")
            try await press("review.comment.inspector.next")
            try await press("review.comment.inspector.confirm")
            try await wait("last confirmation", timeout: 15) { !model.commentReviewSaving && !model.isReviewingComment }
            try require(model.pendingReviewCount == 0 && (try comment(currentID)).status == "resolved", "Final confirmation did not close queue")
            try require(model.selectedCommentIDs == [openID], "Final confirmation lost unrelated selected comment")
            let saved = try storedComments()
            try require(saved.count == 3 && saved.filter { $0.status == "resolved" }.count == 2 && saved.last?.status == "open", "Persisted statuses are wrong")
            checks.append("confirm action wrapper persists resolved status, advances to next review item, keeps queue history, closes at end")

            phase = "backend restart and no compile"
            await model.stop(); await model.start()
            try await wait("restored statuses") { !model.busy && model.currentPDFIsLoaded && model.state?.comments.filter { $0.status == "resolved" }.count == 2 }
            try require(model.pendingReviewCount == 0 && (try comment(openID)).status == "open", "Review state did not survive restart")
            model.startPendingReview(); try require(!model.isReviewingComment, "Empty pending queue opened")
            model.startCommentReview(try comment(oldID)); try await settle()
            try require(model.reviewedComment?.result == saved.first?.result && model.reviewedComment?.anchor == saved.first?.anchor,
                        "Review changed saved result or historical quote/geometry")
            model.closeCommentReview()
            let final = try snapshot(), events = try diagnostics()
            let builds = events.filter { $0["event"] as? String == "build.started" }.count
            try require(builds == 1, "Review unexpectedly compiled PDF: \(builds)")
            try require(final.id == baseline.id && final.bytes == baseline.bytes, "Review changed PDF/build identity")
            try require(try Data(contentsOf: project.appendingPathComponent("main.tex")) == source, "Review changed LaTeX source")
            try require(!FileManager.default.fileExists(atPath: ProcessInfo.processInfo.environment["LATEX_REVIEW_CODEX_SENTINEL"]!), "Review launched Codex")
            checks.append("backend restart preserves statuses/content; source and PDF bytes unchanged; one baseline compile and zero Codex")
            report["compilerInvocations"] = builds; report["codexInvocations"] = 0
            report["baselineBuildID"] = baseline.id; report["commentStatuses"] = saved.map { ["id": $0.id, "status": $0.status] }
            success = true
        } catch { report["error"] = error.localizedDescription; try? await screenshot("comment-review-failure.png") }
        report["phase"] = phase; report["status"] = success ? "passed" : "failed"
        report["checks"] = checks; report["nativeButtonPresses"] = presses; report["layoutGeometry"] = geometry
        report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
        await model.stop(); DiagnosticsStore.shared.markCleanExit()
        let file = output.appendingPathComponent("comment-review-report.json")
        try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: file)
        FileHandle.standardOutput.write(Data("\(success ? "PASSED" : "FAILED"): \(file.path)\n".utf8))
        window.orderOut(nil); Darwin.exit(success ? 0 : 1)
    }
}

@main
struct CommentReviewSmoke {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.regular)
        do { let runner = try CommentReviewRunner(); Task { @MainActor in await runner.run() }; NSApp.run() }
        catch { FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)); Darwin.exit(1) }
    }
}
