import AppKit
import PDFKit
import SwiftUI

enum PDFReviewSelectionMode: String, CaseIterable, Identifiable {
    case text
    case region

    var id: String { rawValue }
    var title: String { self == .text ? "文字を選択" : "範囲を囲む" }
    var symbol: String { self == .text ? "text.cursor" : "rectangle.dashed" }
}

@MainActor
final class PDFReviewNavigation: ObservableObject {
    @Published private(set) var pageNumber = 0
    @Published private(set) var pageCount = 0
    @Published private(set) var scale = 1.0
    @Published private(set) var hasSelection = false
    weak var pdfView: PDFView?
    var captureSelection: (() -> Void)?
    private var refreshScheduled = false

    // PDFKit can notify synchronously while NSViewRepresentable is updating its
    // document or layout. Publish navigation state after that update has ended.
    func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refresh()
        }
    }

    func refresh() {
        guard let view = pdfView else { return }
        let count = view.document?.pageCount ?? 0
        let number = view.currentPage.flatMap { page in
            view.document.flatMap { PDFReviewGeometry.pageIndex(of: page, in: $0).map { $0 + 1 } }
        } ?? 0
        let selection = !(view.currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if pageCount != count { pageCount = count }
        if pageNumber != number { pageNumber = number }
        if abs(scale - view.scaleFactor) > 0.001 { scale = view.scaleFactor }
        if hasSelection != selection { hasSelection = selection }
    }

    func previousPage() { pdfView?.goToPreviousPage(nil); refresh() }
    func nextPage() { pdfView?.goToNextPage(nil); refresh() }
    func zoomIn() { pdfView?.zoomIn(nil); refresh() }
    func zoomOut() { pdfView?.zoomOut(nil); refresh() }
    func fitPage() { pdfView?.autoScales = true; refresh() }
    func commentOnSelection() { captureSelection?() }

    func go(to pageNumber: Int) {
        guard pageNumber > 0, let document = pdfView?.document, pageNumber <= document.pageCount,
              let page = document.page(at: pageNumber - 1) else { return }
        pdfView?.go(to: page)
        refresh()
    }

    func reveal(_ anchor: ReviewAnchor) {
        guard let view = pdfView, let number = anchor.page,
              number > 0, number <= (view.document?.pageCount ?? 0),
              let page = view.document?.page(at: number - 1) else { return }
        if let normalized = anchor.rects.first {
            let rect = PDFReviewGeometry.pageRect(from: normalized, pageBounds: page.bounds(for: .mediaBox))
            view.go(to: rect.insetBy(dx: -14, dy: -25), on: page)
        } else {
            view.go(to: page)
        }
        refresh()
    }
}

enum PDFReviewGeometry {
    // A selection or a queued drag can still refer to the previous PDF after a
    // rebuild. PDFKit returns NSNotFound (Int.max), so adding 1 would trap.
    static func pageIndex(of page: PDFPage, in document: PDFDocument) -> Int? {
        let index = document.index(for: page)
        guard index != NSNotFound, index >= 0, index < document.pageCount else { return nil }
        return index
    }

    static func normalizedRect(_ rect: NSRect, pageBounds: NSRect) -> ReviewRect? {
        let clipped = rect.standardized.intersection(pageBounds)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0,
              pageBounds.width > 0, pageBounds.height > 0 else { return nil }
        return ReviewRect(
            x: Double((clipped.minX - pageBounds.minX) / pageBounds.width),
            y: Double((pageBounds.maxY - clipped.maxY) / pageBounds.height),
            width: Double(clipped.width / pageBounds.width),
            height: Double(clipped.height / pageBounds.height)
        )
    }

    static func pageRect(from rect: ReviewRect, pageBounds: NSRect) -> NSRect {
        NSRect(
            x: pageBounds.minX + CGFloat(rect.x) * pageBounds.width,
            y: pageBounds.maxY - CGFloat(rect.y + rect.height) * pageBounds.height,
            width: CGFloat(rect.width) * pageBounds.width,
            height: CGFloat(rect.height) * pageBounds.height
        )
    }

    static func pngDataURL(page: PDFPage, rect: NSRect) -> String? {
        let pageBounds = page.bounds(for: .mediaBox)
        let crop = rect.standardized.intersection(pageBounds)
        guard !crop.isNull, crop.width > 1, crop.height > 1, let reference = page.pageRef else { return nil }
        let scale = min(2.5, 2400 / max(crop.width, crop.height))
        let width = max(1, Int(ceil(crop.width * scale)))
        let height = max(1, Int(ceil(crop.height * scale)))
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -crop.minX, y: -crop.minY)
        // Draw the original page content, excluding temporary review annotations.
        context.drawPDFPage(reference)
        guard let image = context.makeImage(),
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64," + data.base64EncodedString()
    }
}

@MainActor
struct PDFReviewView: NSViewRepresentable {
    let document: PDFDocument?
    let comments: [ReviewComment]
    let buildID: String?
    let selectionMode: PDFReviewSelectionMode
    let interactionsEnabled: Bool
    let navigation: PDFReviewNavigation
    let onSelection: (ReviewAnchor, String?) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> PDFReviewContainer {
        let container = PDFReviewContainer(frame: .zero)
        container.pdfView.autoScales = true
        container.pdfView.displayMode = .singlePageContinuous
        container.pdfView.displayDirection = .vertical
        container.pdfView.displayBox = .mediaBox
        container.pdfView.displaysPageBreaks = true
        container.pdfView.pageBreakMargins = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        container.pdfView.backgroundColor = .windowBackgroundColor
        container.pdfView.minScaleFactor = 0.2
        container.pdfView.maxScaleFactor = 5
        container.pdfView.document = document
        context.coordinator.install(container)
        return container
    }

    func updateNSView(_ container: PDFReviewContainer, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        container.regionOverlay.isEnabled = selectionMode == .region && interactionsEnabled
        container.regionOverlay.needsDisplay = true
        if container.pdfView.document !== document {
            let fields: [String: Any] = ["build_id": buildID ?? "", "result": "started"]
            DiagnosticsStore.shared.record("pdf.replaced", fields: fields)
            let page = container.pdfView.currentPage.flatMap { current in
                container.pdfView.document.flatMap { PDFReviewGeometry.pageIndex(of: current, in: $0) }
            }
            container.regionOverlay.cancelDrag()
            container.pdfView.clearSelection()
            coordinator.removeAnnotations()
            container.pdfView.document = document
            container.pdfView.autoScales = true
            if let page, let document, document.pageCount > 0,
               let target = document.page(at: min(page, document.pageCount - 1)) {
                container.pdfView.go(to: target)
            }
            coordinator.annotationSignature = ""
            coordinator.lastSelectionSignature = ""
            DiagnosticsStore.shared.record("pdf.replaced", fields: ["build_id": buildID ?? "", "result": "completed"])
        }
        coordinator.updateAnnotations()
        navigation.scheduleRefresh()
    }

    static func dismantleNSView(_ container: PDFReviewContainer, coordinator: Coordinator) {
        coordinator.tearDown()
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: PDFReviewView
        weak var container: PDFReviewContainer?
        var eventMonitor: Any?
        var annotationSignature = ""
        var annotations: [(PDFPage, PDFAnnotation)] = []
        var lastSelectionSignature = ""

        init(parent: PDFReviewView) { self.parent = parent }

        func install(_ container: PDFReviewContainer) {
            self.container = container
            parent.navigation.pdfView = container.pdfView
            parent.navigation.captureSelection = { [weak self] in self?.captureTextSelection(force: true) }
            container.regionOverlay.pdfView = container.pdfView
            container.regionOverlay.onRegion = { [weak self] page, rect in self?.captureRegion(page: page, rect: rect) }
            NotificationCenter.default.addObserver(self, selector: #selector(pdfChanged), name: .PDFViewPageChanged, object: container.pdfView)
            NotificationCenter.default.addObserver(self, selector: #selector(pdfChanged), name: .PDFViewScaleChanged, object: container.pdfView)
            NotificationCenter.default.addObserver(self, selector: #selector(selectionChanged), name: .PDFViewSelectionChanged, object: container.pdfView)
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
                guard let self, let view = self.container?.pdfView,
                      self.parent.selectionMode == .text, self.parent.interactionsEnabled,
                      event.window === view.window,
                      view.bounds.contains(view.convert(event.locationInWindow, from: nil)) else { return event }
                // PDFKit's document subview owns text gestures. Read its completed selection
                // on the next run-loop turn rather than intercepting its mouse handling.
                self.scheduleTextSelection()
                return event
            }
            parent.navigation.scheduleRefresh()
        }

        @objc private func pdfChanged(_ notification: Notification) { parent.navigation.scheduleRefresh() }
        @objc private func selectionChanged(_ notification: Notification) { parent.navigation.scheduleRefresh() }

        func scheduleTextSelection() {
            guard let document = container?.pdfView.document else { return }
            let buildID = parent.buildID
            DispatchQueue.main.async { [weak self, weak document] in
                guard let self, let document,
                      self.container?.pdfView.document === document,
                      self.parent.document === document,
                      self.parent.buildID == buildID else {
                    DiagnosticsStore.shared.record("pdf.selection_rejected", fields: ["build_id": buildID ?? "", "reason": "stale_document"])
                    return
                }
                self.captureTextSelection(force: false)
            }
        }

        func tearDown() {
            NotificationCenter.default.removeObserver(self)
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
            eventMonitor = nil
            parent.navigation.captureSelection = nil
            parent.navigation.pdfView = nil
            removeAnnotations()
        }

        func captureTextSelection(force: Bool) {
            let actionID = UUID().uuidString
            var finished = false
            defer {
                if !finished { DiagnosticsStore.shared.record("pdf.selection_rejected", fields: ["action_id": actionID, "reason": "empty_selection"]) }
            }
            DiagnosticsStore.shared.record("pdf.selection", fields: ["action_id": actionID, "kind": "text", "result": "started", "build_id": parent.buildID ?? ""])
            guard parent.interactionsEnabled,
                  let view = container?.pdfView, let document = view.document,
                  parent.document === document,
                  let selection = view.currentSelection,
                  let quote = selection.string?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty else { return }
            guard selection.pages.count == 1, let page = selection.pages.first else {
                finished = true
                DiagnosticsStore.shared.record("pdf.selection_rejected", fields: ["action_id": actionID, "reason": "multiple_pages"])
                parent.onError("ページをまたぐ場合は、ページごとにコメントを付けてください。")
                return
            }
            guard let index = PDFReviewGeometry.pageIndex(of: page, in: document) else {
                finished = true
                DiagnosticsStore.shared.record("pdf.selection_rejected", fields: ["action_id": actionID, "reason": "invalid_page"])
                return
            }
            let bounds = page.bounds(for: .mediaBox)
            var rects = selection.selectionsByLine().compactMap { PDFReviewGeometry.normalizedRect($0.bounds(for: page), pageBounds: bounds) }
            if rects.isEmpty, let rect = PDFReviewGeometry.normalizedRect(selection.bounds(for: page), pageBounds: bounds) { rects = [rect] }
            guard !rects.isEmpty else { return }
            let number = index + 1
            let signature = "\(parent.buildID ?? "")|\(number)|\(quote)|\(rects)"
            if !force && signature == lastSelectionSignature {
                finished = true
                DiagnosticsStore.shared.record("pdf.selection", fields: ["action_id": actionID, "kind": "text", "result": "completed", "page": number, "build_id": parent.buildID ?? ""])
                return
            }
            lastSelectionSignature = signature
            var anchor = ReviewAnchor(kind: "text", page: number, rects: rects, quote: quote, buildId: parent.buildID,
                                      pageWidth: bounds.width, pageHeight: bounds.height, rotation: page.rotation)
            if let fullText = page.string, let range = fullText.range(of: quote) {
                anchor.before = String(fullText[..<range.lowerBound].suffix(100))
                anchor.after = String(fullText[range.upperBound...].prefix(100))
            }
            ReviewDiagnosticContext.$actionID.withValue(actionID) { parent.onSelection(anchor, nil) }
            finished = true
            DiagnosticsStore.shared.record("pdf.selection", fields: ["action_id": actionID, "kind": "text", "result": "completed", "page": number, "build_id": parent.buildID ?? ""])
        }

        func captureRegion(page: PDFPage, rect: NSRect) {
            let actionID = UUID().uuidString
            DiagnosticsStore.shared.record("pdf.selection", fields: ["action_id": actionID, "kind": "region", "result": "started", "build_id": parent.buildID ?? ""])
            guard parent.interactionsEnabled, let document = container?.pdfView.document,
                  parent.document === document,
                  let index = PDFReviewGeometry.pageIndex(of: page, in: document),
                  let normalized = PDFReviewGeometry.normalizedRect(rect, pageBounds: page.bounds(for: .mediaBox)) else {
                DiagnosticsStore.shared.record("pdf.selection_rejected", fields: ["action_id": actionID, "reason": "invalid_page"])
                return
            }
            let bounds = page.bounds(for: .mediaBox)
            let clippedRect = rect.standardized.intersection(bounds)
            // A single region tool covers both prose and figures. Keep any
            // extractable text for source lookup, alongside the visual crop.
            let quote = String((page.selection(for: clippedRect)?.string ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).prefix(20_000))
            let anchor = ReviewAnchor(kind: "region", page: index + 1,
                                      rects: [normalized], quote: quote, buildId: parent.buildID,
                                      pageWidth: bounds.width, pageHeight: bounds.height, rotation: page.rotation)
            guard let image = PDFReviewGeometry.pngDataURL(page: page, rect: rect) else {
                DiagnosticsStore.shared.record("pdf.selection_rejected", fields: ["action_id": actionID, "reason": "unknown"])
                parent.onError("選択した範囲の画像を作成できませんでした。範囲を選び直してください。")
                return
            }
            ReviewDiagnosticContext.$actionID.withValue(actionID) { parent.onSelection(anchor, image) }
            DiagnosticsStore.shared.record("pdf.selection", fields: ["action_id": actionID, "kind": "region", "result": "completed", "page": index + 1, "build_id": parent.buildID ?? ""])
        }

        func removeAnnotations() {
            for (page, annotation) in annotations { page.removeAnnotation(annotation) }
            annotations.removeAll()
        }

        func updateAnnotations() {
            let eligible = parent.comments.filter { comment in
                comment.status != "resolved" && comment.anchor.kind != "document" &&
                comment.stale != true && comment.anchor.buildId == parent.buildID
            }
            let signature = (parent.buildID ?? "") + eligible.map { "\($0.id)|\($0.status)|\($0.anchor.rects)|\($0.text)" }.joined(separator: "\n")
            guard signature != annotationSignature, let document = container?.pdfView.document else { return }
            annotationSignature = signature
            removeAnnotations()
            for comment in eligible {
                guard let number = comment.anchor.page, number > 0, number <= document.pageCount,
                      let page = document.page(at: number - 1) else { continue }
                for normalized in comment.anchor.rects {
                    let rect = PDFReviewGeometry.pageRect(from: normalized, pageBounds: page.bounds(for: .mediaBox))
                    let annotation = PDFAnnotation(bounds: rect, forType: .square, withProperties: nil)
                    annotation.color = NSColor.systemYellow.withAlphaComponent(0.35)
                    annotation.interiorColor = NSColor.systemYellow.withAlphaComponent(0.13)
                    annotation.contents = comment.text
                    annotation.shouldPrint = false
                    let border = PDFBorder()
                    border.lineWidth = 0.5
                    annotation.border = border
                    page.addAnnotation(annotation)
                    annotations.append((page, annotation))
                }
            }
        }
    }
}

@MainActor
final class PDFReviewContainer: NSView {
    let pdfView = PDFView(frame: .zero)
    let regionOverlay = PDFRegionOverlay(frame: .zero)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        pdfView.translatesAutoresizingMaskIntoConstraints = false
        regionOverlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pdfView)
        addSubview(regionOverlay)
        NSLayoutConstraint.activate([
            pdfView.leadingAnchor.constraint(equalTo: leadingAnchor), pdfView.trailingAnchor.constraint(equalTo: trailingAnchor),
            pdfView.topAnchor.constraint(equalTo: topAnchor), pdfView.bottomAnchor.constraint(equalTo: bottomAnchor),
            regionOverlay.leadingAnchor.constraint(equalTo: leadingAnchor), regionOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            regionOverlay.topAnchor.constraint(equalTo: topAnchor), regionOverlay.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor
final class PDFRegionOverlay: NSView {
    weak var pdfView: PDFView?
    var onRegion: ((PDFPage, NSRect) -> Void)?
    var isEnabled = false {
        didSet {
            if !isEnabled { cancelDrag() }
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        }
    }
    private var startPoint: NSPoint?
    private var startPage: PDFPage?
    private var dragRect: NSRect?

    func cancelDrag() {
        startPoint = nil; startPage = nil; dragRect = nil; needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled, let hit = super.hitTest(point) else { return nil }
        if let pdfView, let pdfSuperview = pdfView.superview {
            // hitTest takes a point in the receiver's superview coordinates.
            // Let PDFKit's scrollbars (including their private subviews) handle
            // their own clicks and drags instead of starting a region selection.
            let pdfPoint = pdfSuperview.convert(point, from: superview)
            var underlying = pdfView.hitTest(pdfPoint)
            while let view = underlying {
                if view is NSScroller { return nil }
                if view === pdfView { break }
                underlying = view.superview
            }
        }
        return hit
    }
    override var acceptsFirstResponder: Bool { isEnabled }

    override func resetCursorRects() {
        guard isEnabled else { return }
        if let clipView = pdfView?.documentView?.enclosingScrollView?.contentView {
            let contentRect = convert(clipView.bounds, from: clipView).intersection(bounds)
            if !contentRect.isEmpty { addCursorRect(contentRect, cursor: .crosshair) }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let pdfView else { return }
        let point = convert(event.locationInWindow, from: nil)
        let pdfPoint = pdfView.convert(point, from: self)
        guard let page = pdfView.page(for: pdfPoint, nearest: false) else { return }
        startPoint = point
        startPage = page
        dragRect = NSRect(origin: point, size: .zero)
        pdfView.clearSelection()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startPoint, let page = startPage, let pdfView,
              let document = pdfView.document,
              PDFReviewGeometry.pageIndex(of: page, in: document) != nil else {
            cancelDrag()
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        let pageInPDFView = pdfView.convert(page.bounds(for: .mediaBox), from: page)
        let pageInOverlay = convert(pageInPDFView, from: pdfView)
        let candidate = NSRect(x: min(startPoint.x, point.x), y: min(startPoint.y, point.y),
                               width: abs(point.x - startPoint.x), height: abs(point.y - startPoint.y))
        dragRect = candidate.intersection(pageInOverlay)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        defer { startPoint = nil; startPage = nil; dragRect = nil; needsDisplay = true }
        guard let rect = dragRect, rect.width >= 8, rect.height >= 8,
              let page = startPage, let pdfView, let document = pdfView.document,
              PDFReviewGeometry.pageIndex(of: page, in: document) != nil else { return }
        let pdfViewRect = pdfView.convert(rect, from: self)
        let pageRect = pdfView.convert(pdfViewRect, to: page)
        onRegion?(page, pageRect)
    }

    override func scrollWheel(with event: NSEvent) {
        // The drag rectangle is in viewport coordinates and becomes stale as
        // soon as the page moves. A later mouseUp must not create that region.
        cancelDrag()
        // PDFView is only the outer container. Its internal NSScrollView owns
        // scrolling. Forward the original event exactly once so precise deltas,
        // horizontal movement, gesture phases and momentum remain intact.
        // Resolve it each time because PDFKit can replace it with the document.
        if let scrollView = pdfView?.documentView?.enclosingScrollView {
            scrollView.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancelDrag() }
        else { super.keyDown(with: event) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let dragRect, !dragRect.isNull else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.15).setFill()
        dragRect.fill()
        NSColor.controlAccentColor.setStroke()
        let outline = NSBezierPath(rect: dragRect)
        outline.lineWidth = 1.5
        outline.setLineDash([5, 3], count: 2, phase: 0)
        outline.stroke()
    }
}
