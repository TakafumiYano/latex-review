import AppKit
import Combine
import CoreText
import Foundation
import PDFKit

// Compiled with ReviewModel.swift and PDFReviewView.swift. -D BASELINE runs only
// the stale-selection reproduction, so it can also run against the old source.
@MainActor
private final class SelectionHarness {
    let navigation = PDFReviewNavigation()
    let container = PDFReviewContainer(frame: NSRect(x: 0, y: 0, width: 600, height: 800))
    var coordinator: PDFReviewView.Coordinator!
    var anchors: [ReviewAnchor] = []
    var images: [String?] = []
    var errors: [String] = []

    init(document: PDFDocument, build: String = "test-build") {
        container.pdfView.document = document
        coordinator = PDFReviewView.Coordinator(parent: view(document: document, build: build))
        coordinator.install(container)
    }

    func view(document: PDFDocument, build: String, mode: PDFReviewSelectionMode = .text, enabled: Bool = true) -> PDFReviewView {
        PDFReviewView(document: document, comments: [], buildID: build, selectionMode: mode,
                      interactionsEnabled: enabled, navigation: navigation,
                      onSelection: { [weak self] anchor, image in
                          self?.anchors.append(anchor); self?.images.append(image)
                      }, onError: { [weak self] message in self?.errors.append(message) })
    }

    func replace(document: PDFDocument, build: String) {
        #if BASELINE
        coordinator.parent = view(document: document, build: build)
        #else
        coordinator.updateParent(view(document: document, build: build))
        #endif
        container.pdfView.document = document
    }

    func setMode(_ mode: PDFReviewSelectionMode, enabled: Bool = true) {
        #if BASELINE
        coordinator.parent = view(document: container.pdfView.document!, build: coordinator.parent.buildID!, mode: mode, enabled: enabled)
        #else
        coordinator.updateParent(view(document: container.pdfView.document!, build: coordinator.parent.buildID!, mode: mode, enabled: enabled))
        #endif
    }

    func stop() { coordinator.tearDown() }
}

@MainActor
@main
struct PDFSelectionRegression {
    static func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw ReviewFailure(message: message) }
    }

    static func document(repeated: Bool = false) throws -> PDFDocument {
        let data = NSMutableData()
        var bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
        guard let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else {
            throw ReviewFailure(message: "Cannot create the in-memory PDF fixture")
        }
        for number in 1...2 {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 40, y: 700)
            let content = repeated ? "最初の観測。次の観測。最後です。" : "前文です。対象の日本語テキスト。後文です。 Page \(number)"
            let line = NSAttributedString(string: content,
                                          attributes: [.font: NSFont.systemFont(ofSize: 16)])
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
            // A figure with no text exercises region comments independently
            // of PDFKit's selectable text layer.
            context.setFillColor(CGColor(gray: 0.25, alpha: 1))
            context.fill(CGRect(x: 40, y: 80, width: 100, height: 60))
            context.endPDFPage()
        }
        context.closePDF()
        guard let document = PDFDocument(data: data as Data) else {
            throw ReviewFailure(message: "Cannot open the in-memory PDF fixture")
        }
        return document
    }

    static func selection(in document: PDFDocument, page: Int = 0) throws -> PDFSelection {
        guard let selection = document.findString("対象の日本語テキスト。", withOptions: [])
            .first(where: { $0.pages.first === document.page(at: page) }) else {
            throw ReviewFailure(message: "The Japanese text fixture is not selectable")
        }
        return selection
    }

    static func drainMainQueue() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    static func run() throws -> [String] {
        let oldDocument = try document(), newDocument = try document()
        let oldSelection = try selection(in: oldDocument)
        let oldPage = oldSelection.pages[0]
        try require(newDocument.index(for: oldPage) == NSNotFound, "Fixture must have a foreign PDF page")
        let harness = SelectionHarness(document: newDocument)
        defer { harness.stop() }
        harness.container.pdfView.currentSelection = oldSelection
        try require(harness.container.pdfView.currentSelection?.pages.first === oldPage,
                    "PDFKit must retain the old selection in the replacement document")
        FileHandle.standardOutput.write(Data("Capturing a foreign selection (PDFKit index = NSNotFound)\n".utf8))
        harness.coordinator.captureTextSelection(force: true)
        try require(harness.anchors.isEmpty, "A foreign selection must not create a comment")
        var passed = ["stale text selection after PDF replacement is ignored without a trap"]

        #if !BASELINE
        try require(PDFReviewGeometry.pageIndex(of: oldPage, in: newDocument) == nil,
                    "Foreign pages must not become one-based page numbers")
        harness.container.pdfView.currentSelection = try selection(in: newDocument)
        harness.coordinator.captureTextSelection(force: true)
        try require(harness.anchors.count == 1, "A valid Japanese text selection must create one comment")
        let anchor = harness.anchors[0]
        try require(anchor.page == 1 && anchor.quote == "対象の日本語テキスト。" && !anchor.rects.isEmpty,
                    "The valid selection must preserve page, Japanese text and highlight rectangles")
        try require(anchor.before?.contains("前文です。") == true && anchor.after?.contains("後文です。") == true,
                    "Japanese context must remain intact")
        harness.coordinator.captureTextSelection(force: false)
        try require(harness.anchors.count == 1, "An unchanged automatic selection must not create duplicate comments")
        passed.append("Japanese text, context, highlight geometry and duplicate suppression")

        let repeated = try document(repeated: true)
        let occurrences = repeated.findString("観測", withOptions: []).filter { $0.pages.first === repeated.page(at: 0) }
        try require(occurrences.count == 2, "Repeated-word fixture must contain two occurrences per page")
        let repeatedHarness = SelectionHarness(document: repeated)
        defer { repeatedHarness.stop() }
        repeatedHarness.container.pdfView.currentSelection = occurrences[1]
        repeatedHarness.coordinator.captureTextSelection(force: true)
        try require(repeatedHarness.anchors.first?.before?.hasSuffix("最初の観測。次の") == true &&
                    repeatedHarness.anchors.first?.after?.hasPrefix("。最後です。") == true,
                    "Repeated words must carry the selected occurrence's context, not the first match")
        passed.append("repeated text retains exact PDFKit selection context")

        let crossPage = try selection(in: newDocument)
        crossPage.add(try selection(in: newDocument, page: 1))
        try require(crossPage.pages.count == 2, "Fixture must cross pages")
        harness.container.pdfView.currentSelection = crossPage
        harness.coordinator.captureTextSelection(force: true)
        try require(harness.anchors.count == 1 && harness.errors.count == 1,
                    "A multi-page selection must return an explanatory error without a comment")
        passed.append("multi-page text selection is rejected safely")

        let currentPage = newDocument.page(at: 0)!
        let crop = try selection(in: newDocument).bounds(for: currentPage).insetBy(dx: -3, dy: -3)
        harness.setMode(.region)
        harness.coordinator.captureRegion(page: oldPage, rect: crop)
        try require(harness.anchors.count == 1, "An old-page region must not create a comment")
        harness.coordinator.captureRegion(page: currentPage, rect: crop)
        try require(harness.anchors.count == 2 && harness.anchors[1].page == 1 && harness.anchors[1].kind == "region",
                    "A current-page region must create the correct anchor")
        try require(harness.anchors[1].quote.contains("対象の日本語テキスト。"),
                    "A region around Japanese prose must retain its text for source lookup")
        try require(harness.images[1]?.hasPrefix("data:image/png;base64,") == true,
                    "A current-page region must retain its PNG preview")
        passed.append("stale regions are ignored; Japanese prose regions retain quote and PNG preview")

        let visualHarness = SelectionHarness(document: newDocument)
        defer { visualHarness.stop() }
        visualHarness.setMode(.region)
        for (index, rect) in [NSRect(x: 40, y: 80, width: 100, height: 60),
                              NSRect(x: 400, y: 80, width: 100, height: 60)].enumerated() {
            visualHarness.coordinator.captureRegion(page: currentPage, rect: rect)
            try require(visualHarness.anchors.count == index + 1 && visualHarness.errors.isEmpty,
                        "A figure-only or blank region must still create a comment")
            try require(visualHarness.anchors[index].kind == "region" && visualHarness.anchors[index].quote.isEmpty,
                        "A region with no text must preserve an empty quote")
            let prefix = "data:image/png;base64,"
            guard let image = visualHarness.images[index], image.hasPrefix(prefix),
                  let data = Data(base64Encoded: String(image.dropFirst(prefix.count))),
                  let bitmap = NSBitmapImageRep(data: data) else {
                throw ReviewFailure(message: "A figure-only or blank region must retain a decodable PNG")
            }
            try require(bitmap.pixelsWide > 1 && bitmap.pixelsHigh > 1,
                        "A region without text must retain a nonempty visual crop")
        }
        passed.append("figure-only and blank regions retain empty quotes and valid PNG previews")

        // The delayed mouse-up capture must not reinterpret a new selection as
        // belonging to the document/build that received the original event.
        harness.setMode(.text)
        harness.container.pdfView.currentSelection = try selection(in: newDocument)
        harness.coordinator.scheduleTextSelection()
        let thirdDocument = try document()
        harness.replace(document: thirdDocument, build: "replacement")
        harness.container.pdfView.currentSelection = try selection(in: thirdDocument)
        drainMainQueue()
        try require(harness.anchors.count == 2, "Queued events from a replaced PDF must be discarded")
        harness.coordinator.scheduleTextSelection()
        drainMainQueue()
        try require(harness.anchors.count == 3 && harness.anchors[2].buildId == "replacement",
                    "A new mouse-up event must capture the replacement PDF normally")
        harness.coordinator.scheduleTextSelection()
        harness.coordinator.updateParent(harness.view(document: thirdDocument, build: "changed-build"))
        drainMainQueue()
        try require(harness.anchors.count == 3, "Queued events from an old build must be discarded")
        passed.append("queued selection events respect document and build identity")

        let modes = SelectionHarness(document: newDocument)
        defer { modes.stop() }
        modes.container.pdfView.currentSelection = try selection(in: newDocument)
        modes.coordinator.scheduleTextSelection()
        modes.setMode(.region)
        try require(modes.container.pdfView.currentSelection == nil && modes.container.regionOverlay.isEnabled,
                    "Comment mode must clear text selection and enable the region tool")
        modes.setMode(.text)
        modes.container.pdfView.currentSelection = try selection(in: newDocument)
        drainMainQueue()
        try require(modes.anchors.isEmpty, "An old mouse-up must not survive a text-region-text round trip")
        modes.coordinator.scheduleTextSelection()
        drainMainQueue()
        try require(modes.anchors.count == 1 && modes.anchors[0].kind == "text" && modes.images[0] == nil,
                    "A fresh text selection must emit a text anchor without a region image")
        passed.append("mode changes clear selection and invalidate queued mouse-up callbacks")

        modes.coordinator.scheduleTextSelection()
        modes.setMode(.text, enabled: false)
        modes.setMode(.text, enabled: true)
        modes.container.pdfView.currentSelection = try selection(in: newDocument)
        drainMainQueue()
        try require(modes.anchors.count == 1, "A disabled-period callback must not open a new editor")
        modes.coordinator.scheduleTextSelection()
        drainMainQueue()
        try require(modes.anchors.count == 2, "The same text must be selectable again after closing an editor")
        passed.append("editor close and disabled periods reset duplicate suppression safely")

        modes.coordinator.captureRegion(page: currentPage, rect: crop)
        try require(modes.anchors.count == 2, "Text mode must never emit a region comment")
        modes.setMode(.region)
        modes.container.pdfView.currentSelection = try selection(in: newDocument)
        modes.coordinator.captureTextSelection(force: true)
        modes.coordinator.scheduleTextSelection()
        drainMainQueue()
        try require(modes.anchors.count == 2, "Comment mode must never emit a text edit")
        modes.coordinator.captureRegion(page: currentPage, rect: crop)
        try require(modes.anchors.count == 3 && modes.anchors[2].kind == "region" && modes.images[2] != nil,
                    "Comment mode must emit the region and its image")
        passed.append("each mode accepts only its own selection kind")

        modes.setMode(.text)
        modes.container.pdfView.currentSelection = try selection(in: newDocument)
        modes.navigation.refresh()
        try require(modes.navigation.hasSelection, "Selected text must enable the explicit edit action")
        modes.navigation.editSelectedText()
        try require(modes.anchors.count == 4 && modes.anchors[3].kind == "text",
                    "The edit button must capture a native selection without relying on mouse-up monitoring")
        passed.append("explicit edit action supports native or keyboard text selections")

        let markedDocument = try document()
        let marked = SelectionHarness(document: markedDocument)
        defer { marked.stop() }
        let markedPage = markedDocument.page(at: 0)!
        let originalPageText = markedPage.string
        var markedView = marked.view(document: markedDocument, build: "test-build")
        markedView.pendingEdits = [PDFPendingEditMark(id: "saved", anchor: anchor, replacement: "保存した新しい文章")]
        marked.coordinator.updateParent(markedView)
        marked.coordinator.updateAnnotations()
        try require(markedPage.annotations.count == anchor.rects.count && !markedPage.annotations.isEmpty,
                    "Pending source edits must mark their original PDF range")
        try require(markedPage.annotations.allSatisfy { !$0.shouldPrint && $0.contents?.contains("保存した新しい文章") == true },
                    "Pending marks must describe the saved replacement and must not print")
        try require(markedPage.string == originalPageText, "Pending marks must preserve selectable PDF text")
        markedView.pendingEdits[0].replacement = "さらに修正した文章"
        marked.coordinator.updateParent(markedView)
        marked.coordinator.updateAnnotations()
        try require(markedPage.annotations.allSatisfy { $0.contents?.contains("さらに修正した文章") == true },
                    "Re-editing must update the pending mark without duplicate annotations")
        passed.append("pending source edits display nonprinting marks without changing PDF text")
        markedView.pendingEdits[0].anchor.buildId = "previous-build"
        marked.coordinator.updateParent(markedView)
        marked.coordinator.updateAnnotations()
        try require(markedPage.annotations.isEmpty, "Pending marks with obsolete coordinates must be hidden")
        markedView.pendingEdits[0].anchor.buildId = "test-build"
        marked.coordinator.updateParent(markedView)
        marked.coordinator.updateAnnotations()
        markedView.pendingEdits = []
        marked.coordinator.updateParent(markedView)
        marked.coordinator.updateAnnotations()
        try require(markedPage.annotations.isEmpty, "Clearing pending edits after a build must remove all marks")
        passed.append("obsolete pending coordinates are hidden and completed edits remove marks")

        let navigation = PDFReviewNavigation()
        let standaloneView = PDFView()
        standaloneView.document = thirdDocument
        navigation.pdfView = standaloneView
        var publishedCount = 0
        let observation = navigation.$pageCount.dropFirst().sink { _ in publishedCount += 1 }
        navigation.scheduleRefresh()
        navigation.scheduleRefresh()
        try require(navigation.pageCount == 0 && publishedCount == 0,
                    "Navigation must not publish synchronously during an NSView update")
        drainMainQueue()
        try require(navigation.pageCount == 2 && publishedCount == 1,
                    "Queued PDF notifications must coalesce and refresh navigation")
        for invalid in [Int.min, -1, 0, 3, Int.max] {
            navigation.go(to: invalid)
            navigation.reveal(ReviewAnchor(kind: "text", page: invalid))
        }
        standaloneView.document = PDFDocument()
        navigation.refresh()
        navigation.go(to: 1)
        try require(navigation.pageNumber == 0 && navigation.pageCount == 0, "Empty documents must be safe to navigate")
        withExtendedLifetime(observation) {}
        passed.append("navigation publication is deferred and coalesced; invalid and empty pages are safe")

        // Exercise PDFKit document replacement repeatedly, retaining the previous
        // selection exactly as in the crash without touching any user document.
        for generation in 0..<50 {
            let previous = harness.container.pdfView.document!
            let previousSelection = try selection(in: previous)
            let replacement = try document()
            harness.replace(document: replacement, build: "stress-\(generation)")
            harness.container.pdfView.currentSelection = previousSelection
            harness.coordinator.captureTextSelection(force: true)
            harness.coordinator.captureRegion(page: previous.page(at: 0)!, rect: crop)
        }
        try require(harness.anchors.count == 3, "Repeated stale selections must never produce comments")
        passed.append("50 repeated document replacements with stale text and region selections")
        #endif
        return passed
    }

    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        do {
            let passed = try run()
            let report: [String: Any] = ["status": "passed", "checks": passed, "checkCount": passed.count]
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            if let path = ProcessInfo.processInfo.environment["LATEX_REVIEW_TEST_REPORT"] {
                try data.write(to: URL(fileURLWithPath: path))
            }
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("PDF selection regression failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
