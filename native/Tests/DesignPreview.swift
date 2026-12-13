import AppKit
import Foundation
import PDFKit
import SwiftUI

// A visual fixture of the production views in a real SwiftUI WindowGroup.
// It never starts the backend, calls Codex, or mutates a document.
@MainActor
final class DesignPreviewDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor
private final class DesignWindowObserver: NSObject {
    @objc func windowChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        let event = NSApp.currentEvent.map { String(describing: $0.type) } ?? "none"
        print("Window event \(notification.name.rawValue): \(NSStringFromRect(window.frame)); current event \(event)")
    }
}

@main
struct DesignPreviewApplication: App {
    @NSApplicationDelegateAdaptor(DesignPreviewDelegate.self) private var delegate
    @StateObject private var model = ReviewModel.shared
    var body: some Scene {
        WindowGroup("LaTeXレビュー — デザイン検証") {
            ReviewRootView(model: model)
                #if REDESIGN
                .frame(minWidth: 960, minHeight: 640)
                #else
                .frame(minWidth: 1040, minHeight: 700)
                #endif
                .task { await DesignPreviewRunner.run(model) }
        }
        .defaultSize(width: 1280, height: 800)
        #if REDESIGN
        .windowToolbarStyle(.unifiedCompact)
        #endif
    }
}

@MainActor
private enum DesignPreviewRunner {
    static var running = false
    static var capturedFrames: [String: String] = [:]
    static var checks: [String: Bool] = [:]
    static let windowObserver = DesignWindowObserver()
    static let buildID = "9D055838-BF68-41F0-9684-E59A4137B3B9"

    static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw ReviewFailure(message: message) }
    }

    static func settle(_ window: NSWindow) async throws {
        for _ in 0..<8 {
            window.contentView?.layoutSubtreeIfNeeded()
            window.contentView?.displayIfNeeded()
            try await Task.sleep(nanoseconds: 80_000_000)
        }
    }

    static func descendant<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let match = view as? T { return match }
        for child in view.subviews {
            if let match = descendant(type, in: child) { return match }
        }
        return nil
    }

    static func capture(_ window: NSWindow, _ name: String, in output: URL) async throws {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await settle(window)
        guard let screen = window.screen ?? NSScreen.main else { throw ReviewFailure(message: "No screen available") }
        let fitsScreen = screen.visibleFrame.contains(window.frame)
        print("Capturing window \(window.windowNumber), frame \(NSStringFromRect(window.frame)), visible \(window.isVisible), onScreen \(window.occlusionState.contains(.visible)), screen \(NSStringFromRect(screen.visibleFrame))")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", String(window.windowNumber), output.appendingPathComponent(name).path]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.standardError
        try task.run(); task.waitUntilExit()
        try require(task.terminationStatus == 0, "Screen capture failed: " + name)
        try require(fitsScreen, "Capture window must fit screen: \(name); actual \(NSStringFromRect(window.frame)); visible \(NSStringFromRect(screen.visibleFrame))")
        capturedFrames[name] = NSStringFromRect(window.frame)
    }

    static func populate(_ model: ReviewModel, pdf: URL, project: String) throws {
        guard let document = PDFDocument(url: pdf) else { throw ReviewFailure(message: "Cannot load PDF fixture") }
        try require(document.pageCount == 30, "Expected existing 30-page research PDF")
        let comments = [
            ReviewComment(id: "7705D1E7-8907-4111-B0F0-17264E2B752A", text: "冒頭で、この資料が扱う課題と想定読者を簡潔に説明してください。専門用語は初出で補足をお願いします。",
                          anchor: ReviewAnchor(kind: "text", page: 1, quote: "逆問題と計測・画像再構成の技術概観", buildId: buildID),
                          source: SourceCandidate(file: "main.tex", line: 42, excerpt: "", confidence: "high", method: "quote"), status: "open"),
            ReviewComment(id: "DAB09B97-BE3E-4082-8224-CB57665EB8FB", text: "正則化パラメータの役割が伝わるように、図のキャプションをもう少し具体的にしてください。",
                          anchor: ReviewAnchor(kind: "region", page: 8, buildId: buildID),
                          source: SourceCandidate(file: "sections/p08.tex", line: 18, excerpt: "", confidence: "high", method: "synctex"), status: "open", hasImage: true),
            ReviewComment(id: "73054BB7-D29D-43F0-AF25-BB9B18D42B42", text: "評価指標の説明に、実験条件と比較対象を追記してください。",
                          anchor: ReviewAnchor(kind: "text", page: 12, quote: "定量評価と再現性", buildId: buildID),
                          source: SourceCandidate(file: "sections/p12.tex", line: 31, excerpt: "", confidence: "high", method: "quote"), status: "review",
                          result: "実験条件と比較対象を追記しました。PDFで内容をご確認ください。"),
            ReviewComment(id: "A3E65DF3-21E7-428C-BC2B-D2A539C0B43A", text: "文献の参照形式を統一してください。",
                          anchor: ReviewAnchor(kind: "document", buildId: buildID), source: nil, status: "resolved")
        ]
        model.state = ReviewState(project: ReviewProject(root: project, mainFile: "main.tex", engine: "tectonic", pdfUrl: "/api/pdf", pdfBuildId: buildID, pdfStale: false, files: ["main.tex", "references.tex"]),
                                  comments: comments, job: nil,
                                  environment: ReviewEnvironment(demoRoot: project, codex: true, tectonic: true, latexmk: false, availableEngines: ["auto", "tectonic"]))
        model.pdfDocument = document
        model.busy = false
        model.statusMessage = "PDFで対象を選んでコメントできます"
        model.selectedCommentIDs = [comments[0].id]
    }

    static func run(_ model: ReviewModel) async {
        guard !running else { return }
        running = true
        do {
            let env = ProcessInfo.processInfo.environment
            guard let destination = env["DESIGN_CAPTURE_OUTPUT"], let pdfPath = env["DESIGN_CAPTURE_PDF"], let project = env["DESIGN_CAPTURE_PROJECT"],
                  env["LATEX_REVIEW_SUPPORT_DIR"] != nil else { throw ReviewFailure(message: "Isolated visual fixture environment is required") }
            let output = URL(fileURLWithPath: destination, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            NSApp.appearance = NSAppearance(named: .aqua)
            try populate(model, pdf: URL(fileURLWithPath: pdfPath), project: project)
            try await Task.sleep(nanoseconds: 400_000_000)
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }), let visible = NSScreen.main?.visibleFrame else { throw ReviewFailure(message: "SwiftUI main window unavailable") }
            for notification in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
                NotificationCenter.default.addObserver(windowObserver, selector: #selector(DesignWindowObserver.windowChanged(_:)), name: notification, object: window)
            }
            window.setFrame(NSRect(x: visible.midX - 640, y: visible.midY - 400, width: 1280, height: 800), display: true)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            try await settle(window)
            if let pdfView = descendant(PDFView.self, in: window.contentView) { window.makeFirstResponder(pdfView) }
            try await capture(window, "01-review-light.png", in: output)
            guard let originalPDFView = descendant(PDFView.self, in: window.contentView) else { throw ReviewFailure(message: "Production PDFView unavailable") }

            model.draftAnchor = ReviewAnchor(kind: "text", page: 1, quote: "逆問題と計測・画像再構成の技術概観", buildId: buildID)
            model.draftText = "読者が全体像をつかめるよう、導入部分を3つの要点にまとめてください。"
            model.draftSource = SourceCandidate(file: "main.tex", line: 42, excerpt: "", confidence: "high", method: "quote")
            try await settle(window)
            try await capture(window, "02-draft-light.png", in: output)
            #if REDESIGN
            let originalDraft = model.draftText
            let originalAnchor = model.draftAnchor
            let originalScale = originalPDFView.scaleFactor
            let originallyAutoScaled = originalPDFView.autoScales
            let originalPage = originalPDFView.currentPage
            guard let draftTestPage = originalPDFView.document?.page(at: 11) else { throw ReviewFailure(message: "Fixture page 12 unavailable") }
            originalPDFView.autoScales = false
            originalPDFView.scaleFactor = 0.85
            originalPDFView.go(to: draftTestPage)
            try await settle(window)
            model.showingCommentInspector = false
            try await settle(window)
            model.showingCommentInspector = true
            try await settle(window)
            try require(model.draftText == originalDraft && model.draftAnchor == originalAnchor, "Inspector toggle lost draft")
            try require(descendant(PDFView.self, in: window.contentView) === originalPDFView, "Inspector toggle recreated PDFView")
            try require(originalPDFView.currentPage === draftTestPage, "Inspector toggle lost PDF page")
            try require(abs(originalPDFView.scaleFactor - 0.85) < 0.001, "Inspector toggle lost manual PDF zoom")
            checks["draftSurvivesInspectorToggle"] = true
            checks["pdfIdentitySurvivesInspectorToggle"] = true
            checks["pageAndManualZoomSurviveInspectorToggle"] = true
            originalPDFView.scaleFactor = originalScale
            originalPDFView.autoScales = originallyAutoScaled
            if let originalPage { originalPDFView.go(to: originalPage) }
            try await settle(window)
            #endif

            model.closeDraft()
            NSApp.appearance = NSAppearance(named: .darkAqua)
            try await settle(window)
            try await capture(window, "03-review-dark.png", in: output)

            NSApp.appearance = NSAppearance(named: .aqua)
            model.gitState = ProjectGitStatus(available: true, initialized: true, blockedReason: nil, branch: "review/introduction", head: String(repeating: "a", count: 40),
                detached: false, clean: false, indexDirty: false, conflicts: false, snapshot: "fixture",
                author: .init(name: "Review Author", email: "review@example.test"),
                changes: [.init(path: "main.tex", code: " M", staged: false, selectable: true), .init(path: "sections/p08.tex", code: " M", staged: false, selectable: true), .init(path: "images/comparison.png", code: "??", staged: false, selectable: true)],
                branches: ["main", "review/introduction"],
                history: [.init(id: String(repeating: "a", count: 40), shortId: "a11d05e", message: "導入と比較図を改善", author: "Review Author", date: "2026-12-13T09:00:00+09:00"), .init(id: String(repeating: "b", count: 40), shortId: "b39f284", message: "初稿を保存", author: "Review Author", date: "2026-12-12T18:00:00+09:00")])
            model.selectedGitPaths = ["main.tex", "sections/p08.tex"]
            model.gitCommitMessage = "導入の説明と図のキャプションを改善"
            model.showingGit = true
            try await settle(window)
            try await capture(window, "04-git-light.png", in: output)
            model.showingGit = false
            try await settle(window)
            var screenshots = ["01-review-light.png", "02-draft-light.png", "03-review-dark.png", "04-git-light.png"]
            #if REDESIGN
            model.showingPageNavigator = true
            try await settle(window)
            try require(descendant(PDFView.self, in: window.contentView) === originalPDFView, "Navigator toggle recreated PDFView")
            checks["pdfIdentitySurvivesNavigatorToggle"] = true
            try await capture(window, "05-page-navigator.png", in: output)
            model.showingPageNavigator = false
            model.showingCommentInspector = false
            try await settle(window)
            try await capture(window, "06-reading.png", in: output)
            model.showingCommentInspector = true
            window.setFrame(NSRect(x: visible.midX - 480, y: visible.midY - 350, width: 960, height: 700), display: true)
            try await settle(window)
            try await capture(window, "07-compact.png", in: output)
            model.gitState?.author.name = ""
            model.gitState?.author.email = ""
            model.showingGit = true
            try await settle(window)
            try await capture(window, "08-git-author.png", in: output)
            model.showingGit = false
            try await settle(window)
            screenshots += ["05-page-navigator.png", "06-reading.png", "07-compact.png", "08-git-author.png"]
            window.setFrame(NSRect(x: visible.midX - 640, y: visible.midY - 400, width: 1280, height: 800), display: true)
            try await settle(window)
            guard let searchField = descendant(NSSearchField.self, in: window.contentView) else { throw ReviewFailure(message: "Production comment search unavailable") }
            searchField.stringValue = "正則化"
            searchField.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: searchField))
            try await settle(window)
            try await capture(window, "09-comment-search.png", in: output)
            searchField.stringValue = ""
            searchField.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: searchField))
            model.showingPageNavigator = true
            try await settle(window)
            guard let page12 = originalPDFView.document?.page(at: 11) else { throw ReviewFailure(message: "Fixture page 12 unavailable") }
            originalPDFView.go(to: page12)
            try await settle(window)
            try require(originalPDFView.currentPage === page12, "Native PDF navigation did not reach page 12")
            checks["nativePDFNavigationToPage12"] = true
            try await capture(window, "10-page-navigation.png", in: output)
            screenshots += ["09-comment-search.png", "10-page-navigation.png"]
            #endif
            let report: [String: Any] = ["status": "passed", "pdfPages": 30, "fixtureOnly": true, "backendInvocations": 0, "codexInvocations": 0,
                                         "windowFrame": NSStringFromRect(window.frame), "screenVisibleFrame": NSStringFromRect(visible),
                                         "captureFrames": capturedFrames,
                                         "checks": checks,
                                         "screenshots": screenshots]
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("capture-report.json"))
            DiagnosticsStore.shared.markCleanExit()
            print("DesignPreview captured \(screenshots.count) production-view states; no backend or Codex calls")
            Darwin.exit(0)
        } catch {
            DiagnosticsStore.shared.markCleanExit()
            FileHandle.standardError.write(Data("DesignPreview failed: \(error.localizedDescription)\n".utf8))
            Darwin.exit(1)
        }
    }
}
