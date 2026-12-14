import AppKit
import CoreText
import Foundation
import PDFKit

@MainActor
private final class GestureTraceWindow: NSWindow {
    var trace: ((NSEvent, String) -> Void)?
    override func sendEvent(_ event: NSEvent) {
        trace?(event, "before")
        super.sendEvent(event)
        trace?(event, "after")
    }
}

/// Exercises PDFKit's real text-selection handlers through the application's
/// event queue. No currentSelection assignment, direct capture call, backend,
/// Accessibility API, CGEvent/HID injection or other application's window.
@MainActor
private final class TextGestureHarness {
    let window: GestureTraceWindow
    let container = PDFReviewContainer(frame: NSRect(x: 0, y: 0, width: 920, height: 720))
    let navigation = PDFReviewNavigation()
    let document: PDFDocument
    var coordinator: PDFReviewView.Coordinator!
    var anchors: [ReviewAnchor] = []
    var images: [String?] = []
    var pendingMarks: [PDFPendingEditMark] = []
    var errors: [String] = []
    var events: [[String: Any]] = []
    var dispatchEvents: [[String: Any]] = []
    var records: [[String: Any]] = []
    var monitor: Any?
    var eventBase = 1000

    init() throws {
        document = try Self.fixture()
        window = GestureTraceWindow(contentRect: NSRect(x: 80, y: 120, width: 920, height: 720),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "PDFKit text gesture regression — isolated fixture"
        window.isReleasedWhenClosed = false
        window.contentView = container
        let pdf = container.pdfView
        pdf.displayMode = .singlePageContinuous
        pdf.displayBox = .mediaBox
        pdf.displaysPageBreaks = true
        pdf.autoScales = false
        pdf.document = document
        coordinator = PDFReviewView.Coordinator(parent: parent(enabled: true))
        coordinator.install(container)
        window.trace = { [weak self] event, stage in
            guard let self, [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type), event.eventNumber >= self.eventBase else { return }
            let point = self.container.convert(event.locationInWindow, from: nil)
            self.dispatchEvents.append(["type": event.type.rawValue, "number": event.eventNumber, "stage": stage,
                "active": NSApp.isActive, "key": self.window.isKeyWindow,
                "hit": self.container.hitTest(point).map { String(describing: type(of: $0)) } ?? "nil",
                "responder": self.window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil",
                "selection": self.container.pdfView.currentSelection?.string ?? ""])
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            if let self, event.window === self.window, event.eventNumber >= self.eventBase {
                self.events.append(["type": event.type.rawValue, "number": event.eventNumber,
                                    "timestamp": event.timestamp])
            }
            return event
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func parent(enabled: Bool, mode: PDFReviewSelectionMode = .text) -> PDFReviewView {
        PDFReviewView(document: document, comments: [], pendingEdits: pendingMarks, buildID: "isolated-fixture", selectionMode: mode,
                      interactionsEnabled: enabled, navigation: navigation,
                      onSelection: { [weak self] anchor, image in self?.anchors.append(anchor); self?.images.append(image) },
                      onError: { [weak self] error in self?.errors.append(error) })
    }

    static func fixture() throws -> PDFDocument {
        let data = NSMutableData()
        var bounds = CGRect(x: 0, y: 0, width: 600, height: 650)
        guard let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else {
            throw ReviewFailure(message: "Cannot create gesture PDF")
        }
        context.beginPDFPage(nil)
        let lines = ["Prefix. Selected editable prose. Suffix.",
                     "Before repeated phrase. First context.",
                     "Other repeated phrase. Second context.",
                     "Wrapped prose starts here and continues",
                     "across this next line with an ending.",
                     "前の文章。修正する日本語の文章です。後の文章。"]
        for (index, text) in lines.enumerated() {
            context.textPosition = CGPoint(x: 50, y: 570 - index * 42)
            let string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 18)])
            CTLineDraw(CTLineCreateWithAttributedString(string), context)
        }
        context.endPDFPage(); context.closePDF()
        guard let result = PDFDocument(data: data as Data) else { throw ReviewFailure(message: "Cannot read fixture") }
        return result
    }

    func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw ReviewFailure(message: message) }
    }

    func settle() async {
        for _ in 0..<4 {
            window.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    // Run this headful harness separately from other window-driving tests.
    // Receiving a synthetic event in a local monitor alone does not prove that
    // AppKit dispatched it to an active, key PDFKit window.
    func awaitActiveWindow() async -> Bool {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if NSApp.isActive && window.isKeyWindow && window.isVisible && window.occlusionState.contains(.visible) { return true }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return false
    }

    func exercise(name: String, startText: String, endText: String? = nil, occurrence: Int = 0,
                  scale: CGFloat, reverse: Bool = false) async {
        var record: [String: Any] = ["name": name, "scale": scale, "reverse": reverse]
        do {
            coordinator.updateParent(parent(enabled: false))
            coordinator.updateParent(parent(enabled: true))
            anchors.removeAll(); images.removeAll(); errors.removeAll(); events.removeAll(); dispatchEvents.removeAll(); eventBase += 100
            let pdf = container.pdfView
            pdf.scaleFactor = scale
            guard let page = document.page(at: 0), let pageText = page.string else {
                throw ReviewFailure(message: "Fixture text is missing")
            }
            let ns = pageText as NSString
            var range = ns.range(of: startText)
            for _ in 0..<occurrence {
                let start = NSMaxRange(range)
                range = ns.range(of: startText, range: NSRange(location: start, length: ns.length - start))
            }
            try require(range.location != NSNotFound, "Fixture start text is missing")
            if let endText {
                let end = ns.range(of: endText, range: NSRange(location: range.location, length: ns.length - range.location))
                try require(end.location != NSNotFound, "Fixture end text is missing")
                range.length = NSMaxRange(end) - range.location
            }
            // PDFPage.characterBounds indices omit synthetic line separators on
            // this PDFKit build. Derive glyph bounds with the same UTF-16 range
            // API that refers to page.string; never install it as currentSelection.
            guard let firstGlyph = page.selection(for: NSRange(location: range.location, length: 1)),
                  let lastGlyph = page.selection(for: NSRange(location: NSMaxRange(range) - 1, length: 1)) else {
                throw ReviewFailure(message: "Cannot locate fixture glyphs")
            }
            let first = firstGlyph.bounds(for: page)
            let last = lastGlyph.bounds(for: page)
            let target = first.union(last).insetBy(dx: -20, dy: -20)
            pdf.go(to: target, on: page)
            await settle()
            let activeWindowReady = await awaitActiveWindow()
            record["activeWindowReady"] = activeWindowReady
            try require(activeWindowReady, "Test environment is not ready: fixture window is not active, key and visible")
            pdf.clearSelection()
            window.makeFirstResponder(pdf)
            let firstPoint = NSPoint(x: first.minX + first.width * 0.15, y: first.midY)
            let lastPoint = NSPoint(x: last.maxX - last.width * 0.15, y: last.midY)
            let start = pdf.convert(pdf.convert(reverse ? lastPoint : firstPoint, from: page), to: nil)
            let end = pdf.convert(pdf.convert(reverse ? firstPoint : lastPoint, from: page), to: nil)
            try require(container.bounds.contains(container.convert(start, from: nil)) && container.bounds.contains(container.convert(end, from: nil)), "Gesture endpoints must be inside the fixture")
            record["expected"] = ns.substring(with: range)
            record["endpointGlyphs"] = [firstGlyph.string ?? "", lastGlyph.string ?? ""]
            record["range"] = [range.location, range.length]
            record["start"] = [start.x, start.y]; record["end"] = [end.x, end.y]
            record["selectionBefore"] = pdf.currentSelection?.string ?? ""
            record["windowState"] = ["active": NSApp.isActive, "key": window.isKeyWindow, "main": window.isMainWindow,
                "visible": window.isVisible, "occluded": !window.occlusionState.contains(.visible), "regionEnabled": container.regionOverlay.isEnabled]
            try require(pdf.currentSelection == nil, "Gesture must begin without a programmatic selection")
            let stamp = ProcessInfo.processInfo.systemUptime
            var points: [(NSEvent.EventType, NSPoint)] = [(.leftMouseDown, start)]
            for step in 1...5 {
                let t = CGFloat(step) / 5
                points.append((.leftMouseDragged, NSPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)))
            }
            points.append((.leftMouseUp, end))
            // Queue the complete gesture before yielding: PDFKit may enter a
            // synchronous tracking loop during mouseDown and consume later events.
            for (index, entry) in points.enumerated() {
                guard let event = NSEvent.mouseEvent(with: entry.0, location: entry.1, modifierFlags: [],
                    timestamp: stamp + Double(index) * 0.015, windowNumber: window.windowNumber, context: nil,
                    eventNumber: eventBase + index, clickCount: 1, pressure: entry.0 == .leftMouseUp ? 0 : 1) else {
                    throw ReviewFailure(message: "Cannot create fixture event")
                }
                NSApp.postEvent(event, atStart: false)
            }
            let deadline = Date().addingTimeInterval(3)
            while anchors.isEmpty && Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
            await settle()
            record["monitorEvents"] = events
            record["dispatchEvents"] = dispatchEvents
            record["pdfSelection"] = pdf.currentSelection?.string ?? ""
            record["callbackCount"] = anchors.count; record["errors"] = errors
            record["callbackQuote"] = anchors.first?.quote ?? ""
            let compact: (String) -> String = { $0.filter { !$0.isWhitespace } }
            try require(events.contains { $0["type"] as? UInt == NSEvent.EventType.leftMouseDown.rawValue }, "Local monitor did not observe mouseDown")
            try require(events.contains { $0["type"] as? UInt == NSEvent.EventType.leftMouseUp.rawValue }, "Local monitor did not observe mouseUp")
            try require(anchors.count == 1, "Production onSelection must fire exactly once from the queued drag")
            try require(compact(anchors[0].quote) == compact(ns.substring(with: range)), "PDFKit drag selected different text")
            try require(anchors[0].kind == "text" && anchors[0].page == 1 && !anchors[0].rects.isEmpty, "Callback must preserve text/page/geometry")
            if occurrence > 0 { try require(anchors[0].before?.hasSuffix("Other ") == true, "Repeated selection must retain the second occurrence context") }
            record["passed"] = true
        } catch {
            record["passed"] = false; record["error"] = error.localizedDescription
            record["monitorEvents"] = events; record["callbackCount"] = anchors.count
            record["dispatchEvents"] = dispatchEvents
            record["pdfSelection"] = container.pdfView.currentSelection?.string ?? ""
        }
        records.append(record)
    }

    func exerciseRegion(reverse: Bool) async {
        var record: [String: Any] = ["name": reverse ? "reverse region drag after text edit" : "region drag over pending source mark"]
        do {
            let quote = "修正する日本語の文章です。"
            guard let selection = document.findString(quote, withOptions: []).first,
                  let page = selection.pages.first else { throw ReviewFailure(message: "Region fixture is missing") }
            let rect = selection.bounds(for: page).insetBy(dx: -4, dy: -4)
            guard let normalized = PDFReviewGeometry.normalizedRect(rect, pageBounds: page.bounds(for: .mediaBox)) else {
                throw ReviewFailure(message: "Region geometry is invalid")
            }
            pendingMarks = [PDFPendingEditMark(id: "pending", anchor: ReviewAnchor(kind: "text", page: 1, rects: [normalized], quote: quote, buildId: "isolated-fixture"), replacement: "保存済みの新しい文章")]
            coordinator.updateParent(parent(enabled: true, mode: .region))
            coordinator.updateAnnotations()
            anchors.removeAll(); images.removeAll(); errors.removeAll(); events.removeAll(); dispatchEvents.removeAll(); eventBase += 100
            let pdf = container.pdfView
            pdf.go(to: rect.insetBy(dx: -15, dy: -15), on: page)
            await settle()
            let ready = await awaitActiveWindow()
            try require(ready, "Test environment is not ready for a region gesture")
            try require(container.regionOverlay.isEnabled && pdf.currentSelection == nil,
                        "Region mode must enable its overlay and clear the previous text selection")
            let first = NSPoint(x: reverse ? rect.maxX : rect.minX, y: reverse ? rect.maxY : rect.minY)
            let last = NSPoint(x: reverse ? rect.minX : rect.maxX, y: reverse ? rect.minY : rect.maxY)
            let start = pdf.convert(pdf.convert(first, from: page), to: nil)
            let end = pdf.convert(pdf.convert(last, from: page), to: nil)
            try require(container.hitTest(container.convert(start, from: nil)) === container.regionOverlay,
                        "A pending mark must not intercept region gestures")
            let stamp = ProcessInfo.processInfo.systemUptime
            for (index, entry) in [(NSEvent.EventType.leftMouseDown, start), (.leftMouseDragged, end), (.leftMouseUp, end)].enumerated() {
                guard let event = NSEvent.mouseEvent(with: entry.0, location: entry.1, modifierFlags: [], timestamp: stamp + Double(index) * 0.02,
                    windowNumber: window.windowNumber, context: nil, eventNumber: eventBase + index, clickCount: 1, pressure: entry.0 == .leftMouseUp ? 0 : 1) else {
                    throw ReviewFailure(message: "Cannot create region gesture")
                }
                NSApp.postEvent(event, atStart: false)
            }
            let deadline = Date().addingTimeInterval(3)
            while anchors.isEmpty && Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
            await settle()
            try require(anchors.count == 1 && anchors.first?.kind == "region" && anchors.first?.page == 1,
                        "Switching from text to region must produce exactly one region anchor")
            try require(anchors[0].quote.filter { !$0.isWhitespace }.contains(quote), "Region must retain the original PDF quote")
            try require(images.first.flatMap { $0 }?.hasPrefix("data:image/png;base64,") == true,
                        "Region must capture its PDF image while source edits are pending")
            try require(errors.isEmpty, "Mixed gestures must not report errors")
            record["passed"] = true
        } catch { record["passed"] = false; record["error"] = error.localizedDescription }
        record["callbackCount"] = anchors.count; record["dispatchEvents"] = dispatchEvents
        records.append(record)
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        coordinator.tearDown(); window.orderOut(nil)
    }
}

@main
struct PDFTextGestureRegression {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.regular)
        Task { @MainActor in
            var report: [String: Any] = ["scope": "Isolated NSWindow + real PDFKit text selection via NSApp.postEvent down/drag/up and production Coordinator. No setCurrentSelection, direct capture fallback, OS/HID injection, backend, Codex, or user files."]
            var success = false
            do {
                let harness = try TextGestureHarness()
                defer { harness.stop() }
                await harness.settle()
                await harness.exercise(name: "horizontal text drag", startText: "Selected editable prose", scale: 1)
                await harness.exercise(name: "reverse text drag at 150 percent", startText: "Selected editable prose", scale: 1.5, reverse: true)
                await harness.exercise(name: "selection across a line break", startText: "Wrapped prose", endText: "next line", scale: 0.85)
                await harness.exercise(name: "second identical phrase context", startText: "repeated phrase", occurrence: 1, scale: 1)
                await harness.exercise(name: "Japanese prose", startText: "修正する日本語の文章です。", scale: 1)
                await harness.exerciseRegion(reverse: false)
                await harness.exercise(name: "text drag over a pending mark after region mode", startText: "修正する日本語の文章です。", scale: 1)
                await harness.exerciseRegion(reverse: true)
                await harness.exercise(name: "text drag after repeated region and text switching", startText: "Selected editable prose", scale: 1.5, reverse: true)
                report["checks"] = harness.records
                report["passedCount"] = harness.records.filter { $0["passed"] as? Bool == true }.count
                report["checkCount"] = harness.records.count
                success = harness.records.allSatisfy { $0["passed"] as? Bool == true }
            } catch { report["error"] = error.localizedDescription }
            report["status"] = success ? "passed" : "failed"
            if let output = ProcessInfo.processInfo.environment["LATEX_REVIEW_TEST_REPORT"],
               let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: output))
                FileHandle.standardOutput.write(data + Data("\n".utf8))
            }
            DiagnosticsStore.shared.markCleanExit()
            Darwin.exit(success ? 0 : 1)
        }
        NSApp.run()
    }
}
