import AppKit
import CoreText
import Foundation
import ObjectiveC
import PDFKit

/// Uses a real window, the production overlay, and PDFKit's own NSScrollView.
/// Wheel events are delivered to the hit-tested responder. This checks native
/// responder handlers and actual clip bounds, not OS HID event injection.
@MainActor
private final class PDFScrollingHarness {
    let window: NSWindow
    let container = PDFReviewContainer(frame: NSRect(x: 0, y: 0, width: 620, height: 550))
    let draft = NSTextView(frame: NSRect(x: 640, y: 20, width: 220, height: 500))
    var scroll: NSScrollView!
    var received: [NSEvent] = []
    var regions = 0
    var records: [[String: Any]] = []
    var checkDetails: [String: Any] = [:]
    private var restoreProbe: (() -> Void)?

    init() throws {
        window = NSWindow(contentRect: NSRect(x: 100, y: 120, width: 880, height: 550),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "PDF scrolling regression"
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 880, height: 550))
        root.addSubview(container)
        root.addSubview(draft)
        window.contentView = root
        draft.string = "コメントの下書き。スクロール中も入力先を保持します。"
        draft.isEditable = true
        container.regionOverlay.pdfView = container.pdfView
        container.regionOverlay.onRegion = { [weak self] _, _ in self?.regions += 1 }
        configurePDF(try Self.document())
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    static func document() throws -> PDFDocument {
        let data = NSMutableData()
        var bounds = CGRect(x: 0, y: 0, width: 600, height: 900)
        guard let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else {
            throw ReviewFailure(message: "Cannot create PDF fixture")
        }
        for page in 1...8 {
            context.beginPDFPage(nil)
            for line in 0..<24 {
                context.textPosition = CGPoint(x: 60, y: 820 - line * 30)
                let text = NSAttributedString(string: "ページ \(page) — 本文の範囲選択とスクロール \(line)",
                                              attributes: [.font: NSFont.systemFont(ofSize: 15)])
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        guard let result = PDFDocument(data: data as Data) else { throw ReviewFailure(message: "Cannot read PDF fixture") }
        return result
    }

    private func descendants<T: NSView>(_ type: T.Type, _ root: NSView) -> [T] {
        ((root as? T).map { [$0] } ?? []) + root.subviews.flatMap { descendants(type, $0) }
    }

    private func configurePDF(_ document: PDFDocument) {
        let view = container.pdfView
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displayBox = .mediaBox
        view.displaysPageBreaks = true
        view.pageBreakMargins = NSEdgeInsets(top: 18, left: 24, bottom: 18, right: 24)
        view.autoScales = false
        view.document = document
        view.scaleFactor = 1.6
    }

    func settle() async {
        for _ in 0..<4 {
            window.contentView?.layoutSubtreeIfNeeded()
            window.contentView?.displayIfNeeded()
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    func prepare() async throws {
        await settle()
        guard let actual = descendants(NSScrollView.self, container.pdfView).first(where: { $0.documentView != nil }) else {
            throw ReviewFailure(message: "PDFKit internal NSScrollView is missing")
        }
        scroll = actual
        scroll.scrollerStyle = .legacy
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = false
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        scroll.tile()
        await settle()
        try require(scroll.documentView!.bounds.height > scroll.contentView.bounds.height * 3,
                    "Fixture must scroll vertically")
        try require(scroll.documentView!.bounds.width > scroll.contentView.bounds.width + 100,
                    "Fixture must scroll horizontally")
        installProbe()
    }

    // Observe the event arriving at the real scroll view while preserving its
    // implementation. The temporary replacement is restored before shutdown.
    private func installProbe() {
        let selector = #selector(NSResponder.scrollWheel(with:))
        let cls: AnyClass = type(of: scroll!)
        let method = class_getInstanceMethod(cls, selector)!
        let original = method_getImplementation(method)
        typealias WheelIMP = @convention(c) (AnyObject, Selector, NSEvent) -> Void
        let call = unsafeBitCast(original, to: WheelIMP.self)
        let block: @convention(block) (NSScrollView, NSEvent) -> Void = { [weak self] receiver, event in
            if let self, receiver === self.scroll { self.received.append(event) }
            call(receiver, selector, event)
        }
        let replacement = imp_implementationWithBlock(block)
        let encoding = method_getTypeEncoding(method)
        if !class_addMethod(cls, selector, replacement, encoding) {
            class_replaceMethod(cls, selector, replacement, encoding)
        }
        restoreProbe = {
            class_replaceMethod(cls, selector, original, encoding)
            imp_removeBlock(replacement)
        }
    }

    func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw ReviewFailure(message: message) }
    }

    func check(_ name: String, _ body: () async throws -> [String: Any]) async {
        checkDetails = [:]
        do {
            var record = try await body()
            record["name"] = name
            record["passed"] = true
            records.append(record)
        } catch {
            var record = checkDetails
            record.merge(["name": name, "passed": false, "error": error.localizedDescription]) { _, new in new }
            records.append(record)
        }
    }

    func reset(enabled: Bool = true, scale: CGFloat = 1.6) async {
        container.regionOverlay.cancelDrag()
        container.regionOverlay.isEnabled = enabled
        container.pdfView.autoScales = false
        container.pdfView.scaleFactor = scale
        await settle()
        let bounds = scroll.documentView!.bounds
        let clip = scroll.contentView.bounds
        scroll.contentView.scroll(to: NSPoint(x: max(0, bounds.width - clip.width) * 0.35,
                                              y: max(0, bounds.height - clip.height) * 0.3))
        scroll.reflectScrolledClipView(scroll.contentView)
        await settle()
        received.removeAll()
    }

    func hit(at point: NSPoint) -> NSView? {
        guard let root = window.contentView else { return nil }
        let location = root.superview?.convert(point, from: nil) ?? point
        return root.hitTest(location)
    }

    func contentPoint() -> NSPoint {
        scroll.contentView.convert(NSPoint(x: scroll.contentView.bounds.midX, y: scroll.contentView.bounds.midY), to: nil)
    }

    func wheel(point: NSPoint, x: Int32 = 0, y: Int32 = -4, precise: Bool = false,
               phase: Int64 = 0, momentum: Int64 = 0) throws -> NSEvent {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line,
                               wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0) else {
            throw ReviewFailure(message: "Cannot create scroll event")
        }
        let screenPoint = window.convertPoint(toScreen: point)
        cg.location = CGPoint(x: screenPoint.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - screenPoint.y)
        // CGEvent's synthetic scroll initializer defaults to timestamp zero.
        // Use positive, monotonic native event time so the generated gesture
        // contains valid ordered timestamps.
        cg.timestamp = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        guard let event = NSEvent(cgEvent: cg) else { throw ReviewFailure(message: "Cannot bridge scroll event") }
        return event
    }

    func dispatch(_ event: NSEvent, point: NSPoint) throws {
        guard let target = hit(at: point) else { throw ReviewFailure(message: "No wheel responder at test point") }
        target.scrollWheel(with: event)
    }

    func position() -> [Double] { [Double(scroll.contentView.bounds.minX), Double(scroll.contentView.bounds.minY)] }

    func moved(from before: [Double], axis: Int) -> Bool { abs(position()[axis] - before[axis]) > 1 }

    func mouse(_ type: NSEvent.EventType, point: NSPoint) throws -> NSEvent {
        guard let result = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 1, clickCount: 1,
                                             pressure: type == .leftMouseUp ? 0 : 1) else {
            throw ReviewFailure(message: "Cannot create drag event")
        }
        return result
    }

    func dragPoints() throws -> (NSPoint, NSPoint) {
        let view = container.pdfView
        let visible = view.convert(scroll.contentView.visibleRect, from: scroll.contentView)
        for page in view.visiblePages {
            let rect = view.convert(page.bounds(for: .mediaBox), from: page).intersection(visible).insetBy(dx: 20, dy: 20)
            if rect.width > 90, rect.height > 90 {
                return (view.convert(NSPoint(x: rect.minX + 10, y: rect.minY + 10), to: nil),
                        view.convert(NSPoint(x: rect.minX + 75, y: rect.minY + 65), to: nil))
            }
        }
        throw ReviewFailure(message: "No visible page area for drag")
    }

    func beginDrag(_ points: (NSPoint, NSPoint)) throws {
        container.regionOverlay.mouseDown(with: try mouse(.leftMouseDown, point: points.0))
        container.regionOverlay.mouseDragged(with: try mouse(.leftMouseDragged, point: points.1))
    }

    func endDrag(_ points: (NSPoint, NSPoint)) throws {
        container.regionOverlay.mouseUp(with: try mouse(.leftMouseUp, point: points.1))
    }

    func exercise() async {
        for enabled in [false, true] {
            for axis in 0...1 {
                await check("\(enabled ? "region-on" : "region-off") line wheel \(axis == 0 ? "horizontal" : "vertical")") {
                    await self.reset(enabled: enabled)
                    let point = self.contentPoint(), before = self.position()
                    let event = try self.wheel(point: point, x: axis == 0 ? -5 : 0, y: axis == 1 ? -5 : 0)
                    try self.dispatch(event, point: point)
                    await self.settle()
                    let after = self.position()
                    try self.require(self.moved(from: before, axis: axis), "PDF clip bounds did not move: \(before) -> \(after)")
                    try self.require(self.received.contains(where: { $0 === event }), "Original line event did not reach PDFKit scroll view")
                    return ["before": before, "after": after, "hitView": String(describing: type(of: self.hit(at: point)!))]
                }
            }
        }

        for enabled in [false, true] {
          for axis in 0...1 {
            await check("\(enabled ? "region-on" : "region-off") precise \(axis == 0 ? "horizontal" : "vertical") gesture and momentum") {
                // Synthetic phase events do not pass through WindowServer's
                // gesture lifecycle. A fresh PDFKit scroll view gives each
                // native/overlay comparison the same uncontaminated state.
                let fixture = try PDFScrollingHarness()
                defer { fixture.stop() }
                try await fixture.prepare()
                await fixture.reset(enabled: enabled)
                let point = fixture.contentPoint(), before = fixture.position()
                let phases: [(Int64, Int64, Int32)] = [(1, 0, -20), (2, 0, -70), (4, 0, 0), (0, 1, -40), (0, 2, -30), (0, 3, 0)]
                var events: [NSEvent] = []
                var steps: [[String: Any]] = []
                for (phase, momentum, delta) in phases {
                    let event = try fixture.wheel(point: point, x: axis == 0 ? delta : 0, y: axis == 1 ? delta : 0,
                                              precise: true, phase: phase, momentum: momentum)
                    try fixture.require(event.timestamp > 0 && (events.last.map { event.timestamp > $0.timestamp } ?? true),
                                     "Synthetic wheel timestamps must be positive and strictly increasing")
                    events.append(event)
                    let stepBefore = fixture.position()
                    try fixture.dispatch(event, point: point)
                    await fixture.settle()
                    steps.append(["before": stepBefore, "after": fixture.position(), "phase": event.phase.rawValue,
                                  "momentumPhase": event.momentumPhase.rawValue, "deltaX": event.scrollingDeltaX,
                                  "deltaY": event.scrollingDeltaY, "eventWindowNumber": event.windowNumber,
                                  "timestamp": event.timestamp,
                                  "reachedScrollView": fixture.received.contains(where: { $0 === event })])
                }
                self.checkDetails = ["before": before, "after": fixture.position(), "steps": steps,
                                     "usesPredominantAxisScrolling": fixture.scroll.usesPredominantAxisScrolling]
                try fixture.require(fixture.moved(from: before, axis: axis), "Precise scroll did not change PDF position")
                try fixture.require(events.allSatisfy { original in fixture.received.filter { $0 === original }.count == 1 },
                                 "Precise events were dropped, reconstructed, or delivered more than once")
                try fixture.require(events.allSatisfy(\.hasPreciseScrollingDeltas) && events.contains(where: { !$0.phase.isEmpty }) &&
                                 events.contains(where: { !$0.momentumPhase.isEmpty }), "Precise/phase/momentum fixture is invalid")
                return ["before": before, "after": fixture.position(), "steps": steps, "originalEventIdentityPreserved": true, "isolatedScrollView": true,
                        "phases": events.map { $0.phase.rawValue }, "momentumPhases": events.map { $0.momentumPhase.rawValue }]
            }
          }
        }

        for axis in 0...1 {
            let axisName = axis == 0 ? "horizontal" : "vertical"
            await check("precise \(axisName) trajectory matches fresh native control") {
                let names = ["region-off", "region-on"].map { "\($0) precise \(axisName) gesture and momentum" }
                let controls = names.compactMap { name in self.records.first(where: { $0["name"] as? String == name }) }
                try self.require(controls.count == 2 && controls.allSatisfy { $0["passed"] as? Bool == true },
                                 "Both fresh native and overlay controls must pass before comparison")
                let native = controls[0]["steps"] as? [[String: Any]] ?? []
                let overlay = controls[1]["steps"] as? [[String: Any]] ?? []
                try self.require(native.count == 6 && overlay.count == 6, "Missing gesture steps")
                var maximumDifference = 0.0
                for (left, right) in zip(native, overlay) {
                    guard let lb = left["before"] as? [Double], let la = left["after"] as? [Double],
                          let rb = right["before"] as? [Double], let ra = right["after"] as? [Double] else {
                        throw ReviewFailure(message: "Missing measured clip positions")
                    }
                    maximumDifference = max(maximumDifference, abs((la[axis] - lb[axis]) - (ra[axis] - rb[axis])))
                }
                try self.require(maximumDifference < 0.01, "Overlay changes native gesture movement")
                return ["maximumPhaseMovementDifference": maximumDifference,
                        "scope": "Synthetic phase events compared with a fresh native control; not physical momentum tracking."]
            }
        }

        await check("margin wheel scrolls PDF") {
            await self.reset(scale: 0.7)
            let clip = self.scroll.contentView
            let point = clip.convert(NSPoint(x: clip.bounds.minX + 5, y: clip.bounds.midY), to: nil)
            let pdfPoint = self.container.pdfView.convert(point, from: nil)
            try self.require(self.container.pdfView.page(for: pdfPoint, nearest: false) == nil, "Margin fixture unexpectedly intersects a page")
            let before = self.position()
            try self.dispatch(self.wheel(point: point), point: point)
            await self.settle()
            try self.require(self.moved(from: before, axis: 1), "Margin wheel did not scroll PDF")
            return ["before": before, "after": self.position()]
        }

        for vertical in [true, false] {
            await check("\(vertical ? "vertical" : "horizontal") scrollbar hit test and wheel") {
                await self.reset()
                guard let scroller = vertical ? self.scroll.verticalScroller : self.scroll.horizontalScroller else {
                    throw ReviewFailure(message: "Missing scroller")
                }
                let point = scroller.convert(NSPoint(x: scroller.bounds.midX, y: scroller.bounds.midY), to: nil)
                let target = self.hit(at: point)
                try self.require(target === scroller || target?.isDescendant(of: scroller) == true,
                                 "Region overlay steals scrollbar clicks: \(String(describing: target))")
                let before = self.position()
                try self.dispatch(self.wheel(point: point, x: vertical ? 0 : -4, y: vertical ? -4 : 0), point: point)
                await self.settle()
                try self.require(self.moved(from: before, axis: vertical ? 1 : 0), "Wheel over scrollbar did not scroll PDF")
                return ["hitView": String(describing: type(of: target!)), "before": before, "after": self.position()]
            }
        }

        await check("legacy vertical scrollbar knob drag through NSWindow") {
            await self.reset()
            guard let scroller = self.scroll.verticalScroller else { throw ReviewFailure(message: "Missing scroller") }
            let knob = scroller.rect(for: .knob)
            try self.require(knob.width > 0 && knob.height > 0, "Missing legacy knob")
            let start = scroller.convert(NSPoint(x: knob.midX, y: knob.midY), to: nil)
            let end = NSPoint(x: start.x, y: start.y + 70)
            let target = self.hit(at: start)
            try self.require(target === scroller || target?.isDescendant(of: scroller) == true,
                             "Region overlay intercepts the scrollbar knob")
            let before = self.position()
            // NSScroller tracks synchronously inside mouseDown. Queue its drag
            // and release first, then let NSWindow route the initial press.
            NSApp.postEvent(try self.mouse(.leftMouseDragged, point: end), atStart: false)
            NSApp.postEvent(try self.mouse(.leftMouseUp, point: end), atStart: false)
            self.window.sendEvent(try self.mouse(.leftMouseDown, point: start))
            await self.settle()
            try self.require(self.moved(from: before, axis: 1), "Scrollbar knob drag did not change PDF position")
            return ["before": before, "after": self.position(), "dispatch": "NSWindow mouseDown and queued AppKit drag/up"]
        }

        for vertical in [true, false] {
            await check("visible overlay-style \(vertical ? "vertical" : "horizontal") scroller remains hittable") {
                await self.reset()
                self.scroll.scrollerStyle = .overlay
                self.scroll.tile()
                self.scroll.flashScrollers()
                await self.settle()
                defer { self.scroll.scrollerStyle = .legacy; self.scroll.tile() }
                guard let scroller = vertical ? self.scroll.verticalScroller : self.scroll.horizontalScroller else {
                    throw ReviewFailure(message: "Missing overlay-style scroller")
                }
                try self.require(!scroller.isHidden && scroller.bounds.width > 0 && scroller.bounds.height > 0,
                                 "Overlay-style scroller is not visible")
                let knob = scroller.rect(for: .knob)
                let point = scroller.convert(NSPoint(x: knob.midX, y: knob.midY), to: nil)
                let target = self.hit(at: point)
                try self.require(target === scroller || target?.isDescendant(of: scroller) == true,
                                 "Region overlay intercepts a visible overlay-style scroller")
                return ["hitView": String(describing: type(of: target!)), "scrollerStyle": "overlay"]
            }
        }

        await check("scroll preserves comment text focus") {
            await self.reset()
            self.window.makeFirstResponder(self.draft)
            try self.require(self.window.firstResponder === self.draft, "Draft did not obtain focus")
            let point = self.contentPoint(), before = self.position()
            try self.dispatch(self.wheel(point: point), point: point)
            await self.settle()
            try self.require(self.moved(from: before, axis: 1), "Focused draft prevents PDF scroll")
            try self.require(self.window.firstResponder === self.draft, "Scrolling stole draft text focus")
            return ["focusPreserved": true, "before": before, "after": self.position()]
        }

        await check("scroll cancels active selection; following drag works") {
            await self.reset()
            let count = self.regions, points = try self.dragPoints()
            try self.beginDrag(points)
            let before = self.position(), point = self.contentPoint()
            try self.dispatch(self.wheel(point: point), point: point)
            await self.settle()
            try self.endDrag(points)
            try self.require(self.regions == count, "Scrolling completed an obsolete region selection")
            try self.require(self.moved(from: before, axis: 1), "Active drag prevented scroll")
            let fresh = try self.dragPoints()
            try self.beginDrag(fresh); try self.endDrag(fresh)
            try self.require(self.regions == count + 1, "New region drag failed after scroll cancellation")
            return ["cancelledSelectionCount": 0, "followingSelectionCount": 1]
        }

        await check("document replacement rejects old drag and keeps scrolling") {
            await self.reset()
            let count = self.regions, points = try self.dragPoints()
            try self.beginDrag(points)
            self.configurePDF(try Self.document())
            await self.settle()
            try self.endDrag(points)
            try self.require(self.regions == count, "Old document drag created a selection")
            await self.reset()
            let before = self.position(), point = self.contentPoint()
            try self.dispatch(self.wheel(point: point), point: point)
            await self.settle()
            try self.require(self.moved(from: before, axis: 1), "Replacement PDF does not scroll")
            let fresh = try self.dragPoints()
            try self.beginDrag(fresh); try self.endDrag(fresh)
            try self.require(self.regions == count + 1, "Replacement PDF cannot create a region selection")
            return ["before": before, "after": self.position(), "oldDragIgnored": true, "newDragWorks": true]
        }
    }

    func stop() {
        restoreProbe?()
        restoreProbe = nil
        window.orderOut(nil)
    }
}

@main
struct PDFScrollingRegression {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.regular)
        Task { @MainActor in
            var report: [String: Any] = ["scope": "Real NSWindow + PDFKit + NSScrollView; hit-tested native wheel handlers, not HID injection. Synthetic phase events compare fresh native controls; not physical momentum tracking.",
                                       "backendInvocations": 0, "codexInvocations": 0]
            var passed = false
            do {
                let harness = try PDFScrollingHarness()
                defer { harness.stop() }
                try await harness.prepare()
                await harness.exercise()
                report["checks"] = harness.records
                report["checkCount"] = harness.records.count
                passed = harness.records.allSatisfy { $0["passed"] as? Bool == true }
                report["passedCount"] = harness.records.filter { $0["passed"] as? Bool == true }.count
            } catch { report["error"] = error.localizedDescription }
            report["status"] = passed ? "passed" : "failed"
            if let path = ProcessInfo.processInfo.environment["LATEX_REVIEW_TEST_REPORT"],
               let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
                FileHandle.standardOutput.write(data + Data("\n".utf8))
            }
            Darwin.exit(passed ? 0 : 1)
        }
        NSApp.run()
    }
}
