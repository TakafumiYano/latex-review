import AppKit
import CryptoKit
import Foundation
import PDFKit
import SwiftUI

struct LongReviewManifest: Decodable {
    struct Region: Decodable {
        let page: Int
        let rect: [Double]
        let sourceFile: String
        let initialCaption: String
        let instruction: String
        let expectedCaption: String
    }
    struct Text: Decodable {
        let page: Int
        let quote: String
        let replacement: String
        let sourceFile: String
    }
    let expectedPages: Int
    let navigationPages: [Int]
    let region: Region
    let text: Text
}

@MainActor
final class LongDocumentSmokeRunner {
    private let model = ReviewModel.shared
    private let window: NSWindow
    private let output: URL
    private let project: URL
    private let manifest: LongReviewManifest
    private var report: [String: Any] = [:]
    private var timings: [String: Double] = [:]

    init() throws {
        let env = ProcessInfo.processInfo.environment
        func required(_ name: String) throws -> String {
            guard let value = env[name], !value.isEmpty else { throw ReviewFailure(message: "\(name)が必要です。") }
            return value
        }
        let support = URL(fileURLWithPath: try required("LATEX_REVIEW_SUPPORT_DIR"), isDirectory: true).standardizedFileURL
        output = URL(fileURLWithPath: try required("LATEX_REVIEW_TEST_OUTPUT"), isDirectory: true).standardizedFileURL
        project = URL(fileURLWithPath: try required("LATEX_REVIEW_LONG_PROJECT"), isDirectory: true).resolvingSymlinksInPath()
        manifest = try JSONDecoder().decode(LongReviewManifest.self, from: Data(contentsOf: URL(fileURLWithPath: try required("LATEX_REVIEW_LONG_MANIFEST"))))
        let normal = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LaTeX Review", isDirectory: true).standardizedFileURL
        guard support != normal, !FileManager.default.fileExists(atPath: support.appendingPathComponent("Demo").path) else {
            throw ReviewFailure(message: "通常のユーザーデータと異なる、未使用のSUPPORT_DIRを指定してください。")
        }
        let expectedPageCount = manifest.expectedPages
        guard expectedPageCount > 0, manifest.region.rect.count == 4,
              manifest.region.rect.allSatisfy(\.isFinite), manifest.region.rect[2] > 8, manifest.region.rect[3] > 8,
              ([manifest.text.page, manifest.region.page] + manifest.navigationPages).allSatisfy({ 1...expectedPageCount ~= $0 }),
              manifest.text.sourceFile != manifest.region.sourceFile else { throw ReviewFailure(message: "長文テストmanifestが不正です。") }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1320, height: 800), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "画像を含む長文LaTeX — ネイティブ検証"
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: ReviewRootView(model: model))
        hosting.frame = NSRect(x: 0, y: 0, width: 1320, height: 800)
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting
        window.setContentSize(NSSize(width: 1320, height: 800))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        report = ["status": "running", "startedAt": ISO8601DateFormatter().string(from: Date()), "project": project.path,
                  "supportDirectory": support.path, "expectedPages": manifest.expectedPages,
                  "timingScope": "Single local run, observed wall-clock seconds with one-second polling; not a controlled benchmark."]
        fitWindowToScreen()
    }

    private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws { if !condition() { throw ReviewFailure(message: message) } }
    private func compact(_ text: String) -> String { text.components(separatedBy: .whitespacesAndNewlines).joined() }
    private func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private func descendants<T: NSView>(_ type: T.Type, in root: NSView?) -> [T] {
        guard let root else { return [] }
        return ((root as? T).map { [$0] } ?? []) + root.subviews.flatMap { descendants(type, in: $0) }
    }
    private func pdfView() throws -> PDFView {
        guard let view = descendants(PDFView.self, in: window.contentView).first(where: { $0.document === model.pdfDocument }) else { throw ReviewFailure(message: "表示中のPDFKitビューがありません。") }
        return view
    }
    private func rectValues(_ rect: NSRect) -> [Double] { [Double(rect.minX), Double(rect.minY), Double(rect.width), Double(rect.height)] }
    private func pointValues(_ point: NSPoint) -> [Double] { [Double(point.x), Double(point.y)] }
    private func fitWindowToScreen() {
        guard let screen = window.screen ?? NSScreen.main else { return }
        let available = screen.visibleFrame.insetBy(dx: 24, dy: 24)
        var frame = window.frame
        frame.size.width = min(frame.width, available.width)
        frame.size.height = min(frame.height, available.height)
        frame.origin = NSPoint(x: available.midX - frame.width / 2, y: available.midY - frame.height / 2)
        window.setFrame(frame, display: true)
    }
    private func windowGeometry() -> [String: Any] {
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        return ["windowFrame": rectValues(window.frame), "contentBounds": rectValues(window.contentView?.bounds ?? .zero),
                "screenVisibleFrame": rectValues(visible), "windowFitsScreen": visible.contains(window.frame),
                "applicationActive": NSApp.isActive, "keyWindow": window.isKeyWindow]
    }
    private func settleLayout(_ label: String) async throws {
        window.contentView?.layoutSubtreeIfNeeded()
        if let screen = window.screen ?? NSScreen.main, !screen.visibleFrame.contains(window.frame) { fitWindowToScreen() }
        var previous = ""
        var stable = 0
        for _ in 0..<30 {
            window.contentView?.layoutSubtreeIfNeeded()
            window.contentView?.displayIfNeeded()
            let views = descendants(PDFView.self, in: window.contentView)
            let clips = descendants(NSClipView.self, in: window.contentView)
            let signature = ([NSStringFromRect(window.frame), NSStringFromRect(window.contentView?.bounds ?? .zero)] +
                             views.flatMap { [NSStringFromRect($0.frame), NSStringFromRect($0.bounds), String(Double($0.scaleFactor))] } +
                             clips.map { NSStringFromRect($0.bounds) }).joined(separator: "|")
            stable = signature == previous ? stable + 1 : 0
            previous = signature
            if stable >= 3 {
                var geometry = windowGeometry()
                geometry["stage"] = label
                var snapshots = report["layoutChecks"] as? [[String: Any]] ?? []
                snapshots.append(geometry); report["layoutChecks"] = snapshots
                return
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        throw ReviewFailure(message: "\(label)で画面レイアウトが安定しませんでした。")
    }
    private func waitUntil(_ label: String, timeout: TimeInterval = 150, checkErrors: Bool = true, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return }
            if checkErrors, let error = model.errorMessage { throw ReviewFailure(message: "\(label): \(error)") }
            if checkErrors, model.state?.job?.status == "failed" { throw ReviewFailure(message: "\(label): \(model.state?.job?.error ?? "処理失敗")") }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw ReviewFailure(message: "\(label)が\(Int(timeout))秒以内に完了しませんでした。")
    }
    private func files(withExtension extensionName: String) throws -> [String: Data] {
        var result: [String: Data] = [:]
        guard let enumerator = FileManager.default.enumerator(at: project, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]) else { throw ReviewFailure(message: "プロジェクトのファイルを読み取れません。") }
        for case let file as URL in enumerator {
            let properties = try file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
            if properties.isDirectory == true && [".latex-review", ".git", "node_modules"].contains(file.lastPathComponent) { enumerator.skipDescendants(); continue }
            if properties.isSymbolicLink == true { enumerator.skipDescendants(); continue }
            if properties.isRegularFile == true && file.pathExtension.lowercased() == extensionName {
                let relative = String(file.path.dropFirst(project.path.count + 1))
                result[relative] = try Data(contentsOf: file)
            }
        }
        return result
    }
    private func screenshot(_ name: String) throws {
        window.makeKeyAndOrderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.displayIfNeeded()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), output.appendingPathComponent(name).path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        try require(process.terminationStatus == 0 && FileManager.default.fileExists(atPath: output.appendingPathComponent(name).path), "画面のスクリーンショットに失敗しました。")
        report["lastScreenshot"] = name
        report["screenshotMethod"] = "screencapture window ID, without window shadow"
        var captures = report["screenshotGeometry"] as? [String: [String: Any]] ?? [:]
        captures[name] = windowGeometry(); report["screenshotGeometry"] = captures
    }
    private func event(_ type: NSEvent.EventType, point: NSPoint, number: Int) throws -> NSEvent {
        guard let result = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: number, clickCount: 1,
                                             pressure: type == .leftMouseUp ? 0 : 1) else { throw ReviewFailure(message: "マウスイベントを生成できません。") }
        return result
    }
    private func navigate(_ pageNumber: Int, capture: Bool) async throws -> [String: Any] {
        let view = try pdfView()
        guard let document = view.document, let page = document.page(at: pageNumber - 1) else { throw ReviewFailure(message: "移動先のページがありません。") }
        let began = Date()
        view.go(to: page)
        try await waitUntil("\(pageNumber)ページへの移動", timeout: 20) { view.currentPage.map { document.index(for: $0) + 1 } == pageNumber }
        try await settleLayout("navigation to page \(pageNumber)")
        let text = page.string ?? ""
        try require(!compact(text).isEmpty, "\(pageNumber)ページから本文を取得できません。")
        let filename = String(format: "page-%02d.png", pageNumber)
        if capture { try screenshot(filename) }
        return ["requestedPage": pageNumber, "displayedPage": view.currentPage.map { document.index(for: $0) + 1 } ?? 0,
                "textCharacters": text.count, "textPreview": String(text.prefix(160)), "observedSeconds": Date().timeIntervalSince(began),
                "screenshot": capture ? filename : ""]
    }
    private func selectText(_ quote: String, pageNumber: Int, reportKey: String) async throws {
        let view = try pdfView()
        guard let document = view.document, let page = document.page(at: pageNumber - 1) else { throw ReviewFailure(message: "\(pageNumber)ページがありません。") }
        var selection = document.findString(quote, withOptions: []).first(where: { $0.pages.contains(where: { $0 === page }) })
        var searchMethod = "PDFDocument.findString exact"
        if selection == nil, let pageText = page.string {
            // PDFKit inserts layout whitespace at line breaks. NSRegularExpression
            // returns UTF-16 ranges, matching PDFPage.selection(for:) indexing.
            let pattern = quote.filter { !$0.isWhitespace }.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s*")
            if !pattern.isEmpty {
                let expression = try NSRegularExpression(pattern: pattern)
                let matches = expression.matches(in: pageText, range: NSRange(location: 0, length: (pageText as NSString).length))
                try require(matches.count <= 1, "\(pageNumber)ページで対象文が一意ではありません。")
                if let match = matches.first {
                    selection = page.selection(for: match.range)
                    searchMethod = "PDFPage.selection UTF-16 range from whitespace-tolerant exact text"
                }
            }
        }
        guard let selection else { throw ReviewFailure(message: "\(pageNumber)ページの対象文をPDFKitで選択できません。") }
        // PDFKit locates the prose, but the user-facing interaction is the same
        // rectangular drag used for figures. Do not invoke text-selection mode.
        let rect = selection.bounds(for: page).insetBy(dx: -1, dy: -1).intersection(page.bounds(for: .mediaBox))
        try await selectRegion(pageNumber: pageNumber, rect: rect, reportKey: reportKey)
        var details = report[reportKey] as? [String: Any] ?? [:]
        details["searchMethod"] = searchMethod
        details["kind"] = model.draftAnchor?.kind ?? ""
        details["quote"] = model.draftAnchor?.quote ?? ""
        report[reportKey] = details
        try require(model.draftAnchor?.kind == "region" && model.draftImageData?.hasPrefix("data:image/png;base64,") == true,
                    "本文の範囲選択に領域とPNGがありません。")
        try require(model.draftAnchor?.page == pageNumber && compact(model.draftAnchor?.quote ?? "").contains(compact(quote)), "本文の選択ページまたは引用が違います。")
    }
    private func selectRegion() async throws {
        let values = manifest.region.rect
        try await selectRegion(pageNumber: manifest.region.page,
                               rect: NSRect(x: values[0], y: values[1], width: values[2], height: values[3]),
                               reportKey: "regionSelection")
    }
    private func selectRegion(pageNumber: Int, rect: NSRect, reportKey: String) async throws {
        // Keep the comment identity and instruction when retrying a reanchor.
        let reanchoring = model.reanchoringComment
        func resetDraft() {
            if let reanchoring { model.reanchor(reanchoring) }
            else { model.closeDraft() }
        }
        resetDraft()
        try await settleLayout("before region selection")
        let view = try pdfView()
        guard let document = view.document, let page = document.page(at: pageNumber - 1),
              let overlay = descendants(PDFRegionOverlay.self, in: window.contentView).first else { throw ReviewFailure(message: "範囲選択ビューがありません。") }
        try await waitUntil("範囲選択の有効化", timeout: 10) { overlay.isEnabled }
        try require(page.bounds(for: .mediaBox).contains(rect), "選択範囲が指定ページからはみ出しています。")
        // PDFKit may align the requested rect to the viewport edge with a fractional
        // point of overshoot. Scroll a padded rect so both drag endpoints stay inside.
        let scrollRect = rect.insetBy(dx: -10, dy: -12).intersection(page.bounds(for: .mediaBox))
        view.go(to: scrollRect, on: page)
        try await settleLayout("region scrolled into view")
        if !view.visibleRect.insetBy(dx: 4, dy: 4).contains(view.convert(rect, from: page)) {
            // The test drag must start and end in the visible PDF viewport. Fit the
            // target using PDFKit zoom before calculating AppKit event positions.
            view.autoScales = false
            view.scaleFactor = min(view.scaleFactor, view.bounds.width * 0.85 / scrollRect.width, view.bounds.height * 0.75 / scrollRect.height)
            view.go(to: scrollRect, on: page)
            try await settleLayout("region target fitted to viewport")
        }
        func points() -> (start: NSPoint, end: NSPoint) {
            let displayed = view.convert(rect, from: page)
            return (view.convert(NSPoint(x: displayed.minX, y: displayed.maxY), to: nil),
                    view.convert(NSPoint(x: displayed.maxX, y: displayed.minY), to: nil))
        }
        func routing() -> [String: Any] {
            let locations = points()
            // NSView.hitTest expects coordinates in the receiver's *superview*.
            // NSHostingView is flipped, so converting into contentView itself
            // first inverts Y and tests a different location in the window.
            let start = window.contentView?.superview?.convert(locations.start, from: nil) ?? locations.start
            let hit = window.contentView?.hitTest(start)
            let legacyStart = window.contentView?.convert(locations.start, from: nil) ?? locations.start
            let legacyHit = window.contentView?.hitTest(legacyStart)
            let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
            return ["overlayEnabled": overlay.isEnabled, "startInWindow": pointValues(locations.start), "endInWindow": pointValues(locations.end),
                    "targetRectInPDFView": rectValues(view.convert(rect, from: page)), "pdfBounds": rectValues(view.bounds),
                    "targetFullyVisible": view.visibleRect.insetBy(dx: 4, dy: 4).contains(view.convert(rect, from: page)),
                    "startOnScreen": screen.contains(window.convertPoint(toScreen: locations.start)),
                    "endOnScreen": screen.contains(window.convertPoint(toScreen: locations.end)),
                    "hitView": hit.map { String(describing: type(of: $0)) } ?? "nil", "hitIsRegionOverlay": hit === overlay,
                    "contentViewFlipped": window.contentView?.isFlipped == true,
                    "hitTestPointInSuperview": pointValues(start), "legacyHitTestPointInContentView": pointValues(legacyStart),
                    "legacyHitView": legacyHit.map { String(describing: type(of: $0)) } ?? "nil", "legacyHitIsRegionOverlay": legacyHit === overlay,
                    "window": windowGeometry()]
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await settleLayout("before region native drag")
        var attempts: [[String: Any]] = []
        var nativePath: String?
        for attempt in 0..<2 {
            if attempt > 0 {
                resetDraft()
                try await settleLayout("before region native drag retry")
                view.go(to: scrollRect, on: page)
                try await settleLayout("region retry scrolled into view")
            }
            var details = routing()
            details["dispatch"] = attempt == 0 ? "NSApplication.postEvent" : "NSApplication.sendEvent"
            let locations = points()
            if overlay.isEnabled, details["hitIsRegionOverlay"] as? Bool == true,
               details["targetFullyVisible"] as? Bool == true,
               details["startOnScreen"] as? Bool == true, details["endOnScreen"] as? Bool == true {
                let events: [(NSEvent.EventType, NSPoint)] = [(.leftMouseDown, locations.start), (.leftMouseDragged, locations.end), (.leftMouseUp, locations.end)]
                for (offset, entry) in events.enumerated() {
                    let mouseEvent = try event(entry.0, point: entry.1, number: 10 + attempt * 10 + offset)
                    if attempt == 0 { NSApp.postEvent(mouseEvent, atStart: false) }
                    else { NSApp.sendEvent(mouseEvent) }
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
                for _ in 0..<10 { if model.draftAnchor?.kind == "region" { break }; try await Task.sleep(nanoseconds: 200_000_000) }
            }
            let created = model.draftAnchor?.kind == "region" && model.draftImageData != nil
            details["createdRegionDraft"] = created
            attempts.append(details)
            if created { nativePath = attempt == 0 ? "always-on region overlay + posted native down/drag/up" : "always-on region overlay + NSApplication.sendEvent down/drag/up"; break }
        }
        report[reportKey.replacingOccurrences(of: "Selection", with: "GestureAttempts")] = attempts
        if model.draftAnchor?.kind == "region", model.draftImageData != nil {
            report[reportKey] = ["nativeGestureVerified": true, "path": nativePath ?? "native AppKit event dispatch"]
        } else {
            resetDraft()
            try await settleLayout("before direct region handler fallback")
            let locations = points()
            overlay.mouseDown(with: try event(.leftMouseDown, point: locations.start, number: 30))
            overlay.mouseDragged(with: try event(.leftMouseDragged, point: locations.end, number: 31))
            overlay.mouseUp(with: try event(.leftMouseUp, point: locations.end, number: 32))
            if model.draftAnchor?.kind == "region", model.draftImageData != nil {
                report[reportKey] = ["nativeGestureVerified": false, "path": "production PDFRegionOverlay mouse handlers called directly"]
            } else {
                let bounds = page.bounds(for: .mediaBox)
                guard let normalized = PDFReviewGeometry.normalizedRect(rect, pageBounds: bounds), let image = PDFReviewGeometry.pngDataURL(page: page, rect: rect) else { throw ReviewFailure(message: "領域画像を生成できません。") }
                model.beginDraft(anchor: ReviewAnchor(kind: "region", page: pageNumber, rects: [normalized],
                                                     quote: String((page.selection(for: rect)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(20_000)), buildId: model.state?.project?.pdfBuildId,
                                                     pageWidth: Double(bounds.width), pageHeight: Double(bounds.height), rotation: page.rotation), imageData: image)
                report[reportKey] = ["nativeGestureVerified": false, "path": "PDFReviewGeometry + model.beginDraft fallback"]
            }
        }
        try await waitUntil("画像コメント対象の作成", timeout: 20) { model.draftAnchor?.kind == "region" && model.draftImageData != nil }
        try require(model.draftAnchor?.page == pageNumber, "画像コメントのページが違います。")
        guard let normalized = model.draftAnchor?.rects.first, let imageURL = model.draftImageData,
              let png = Data(base64Encoded: String(imageURL.dropFirst("data:image/png;base64,".count))) else { throw ReviewFailure(message: "領域コメントのPNGを取得できません。") }
        let restored = PDFReviewGeometry.pageRect(from: normalized, pageBounds: page.bounds(for: .mediaBox))
        let error = max(abs(restored.minX - rect.minX), abs(restored.minY - rect.minY), abs(restored.width - rect.width), abs(restored.height - rect.height))
        try require(error < 2, "画像コメントの座標がずれています。")
        try require(NSBitmapImageRep(data: png) != nil, "選択範囲のPNGが不正です。")
        let pngName = reportKey == "regionSelection" ? "selected-region.png" : "selected-\(reportKey).png"
        try png.write(to: output.appendingPathComponent(pngName))
        var details = report[reportKey] as? [String: Any] ?? [:]
        details["coordinateErrorPoints"] = Double(error)
        details["pngBytes"] = png.count
        details["png"] = pngName
        report[reportKey] = details
        if reportKey == "regionSelection" {
            report["regionCoordinateErrorPoints"] = Double(error)
            report["regionPNGBytes"] = png.count
        }
    }
    private func saveComment(_ instruction: String) async throws -> ReviewComment {
        let previous = Set(model.state?.comments.map(\.id) ?? [])
        model.draftText = instruction
        model.saveComment()
        try await waitUntil("コメント保存", timeout: 30) { model.state?.comments.contains(where: { !previous.contains($0.id) && $0.text == instruction }) == true && !model.busy }
        try await settleLayout("comment saved and draft closed")
        guard let comment = model.state?.comments.first(where: { !previous.contains($0.id) && $0.text == instruction }) else { throw ReviewFailure(message: "保存したコメントがありません。") }
        return comment
    }
    private func inspectNavigation() async throws {
        var checks: [[String: Any]] = []
        for number in manifest.navigationPages { checks.append(try await navigate(number, capture: true)) }
        report["navigation"] = checks
        let view = try pdfView()
        let before = view.scaleFactor
        if view.canZoomIn {
            view.zoomIn(nil); try await Task.sleep(nanoseconds: 1_000_000_000)
            try require(view.scaleFactor > before, "PDFの拡大が反映されません。")
            report["zoom"] = ["status": "passed", "before": Double(before), "after": Double(view.scaleFactor)]
            view.autoScales = true
        } else { report["zoom"] = ["status": "skipped: already at maximum scale"] }
        guard let document = view.document else { return }
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            for annotation in page.annotations {
                if let destination = annotation.destination ?? (annotation.action as? PDFActionGoTo)?.destination, let target = destination.page {
                    let targetNumber = document.index(for: target) + 1
                    view.go(to: destination)
                    try await waitUntil("内部リンク先への移動", timeout: 20) { view.currentPage.map { document.index(for: $0) + 1 } == targetNumber }
                    report["internalLink"] = ["status": "passed", "sourcePage": index + 1, "targetPage": targetNumber,
                                              "path": "PDFKit go(to:) using embedded link destination; mouse click not simulated"]
                    return
                }
            }
        }
        report["internalLink"] = ["status": "not present in PDF"]
    }

    private func exercise() async throws {
        try await settleLayout("initial window")
        let originalTex = try files(withExtension: "tex")
        let originalPNGs = try files(withExtension: "png")
        guard let textData = originalTex[manifest.text.sourceFile], let regionData = originalTex[manifest.region.sourceFile],
              let textSource = String(data: textData, encoding: .utf8), let regionSource = String(data: regionData, encoding: .utf8) else { throw ReviewFailure(message: "指定された2つの原稿ファイルを読み取れません。") }
        try require(textSource.components(separatedBy: manifest.text.quote).count == 2, "本文の修正対象がsource内で一意ではありません。")
        try require(regionSource.components(separatedBy: manifest.region.initialCaption).count == 2, "図のキャプションがsource内で一意ではありません。")
        try require(!originalPNGs.isEmpty, "プロジェクトにPNG画像がありません。")
        report["originalPNGCount"] = originalPNGs.count
        report["originalPNGSHA256"] = originalPNGs.mapValues(digest)
        await model.start()
        try await waitUntil("初期化") { model.state != nil && !model.busy }
        let opening = Date()
        _ = try await model.transact("/api/project", body: ["root": project.path])
        timings["projectOpenSeconds"] = Date().timeIntervalSince(opening)
        let priorPDF = model.pdfDocument
        let compileStart = Date()
        model.build()
        try await waitUntil("長文のコンパイル") { model.state?.job?.type == "build" && model.state?.job?.status == "completed" }
        timings["compileCompletionObservedSeconds"] = Date().timeIntervalSince(compileStart)
        try await waitUntil("長文PDFの表示") { model.pdfDocument != nil && model.pdfDocument !== priorPDF && !model.busy }
        timings["compileAndPDFReadySeconds"] = Date().timeIntervalSince(compileStart)
        guard let document = model.pdfDocument else { throw ReviewFailure(message: "PDFがありません。") }
        try require(document.pageCount == manifest.expectedPages, "PDFのページ数がmanifestと一致しません。")
        report["initialPages"] = document.pageCount
        report["initialBuildId"] = model.state?.project?.pdfBuildId ?? ""
        try await waitUntil("PDFKitビュー", timeout: 20) { descendants(PDFView.self, in: window.contentView).contains(where: { $0.document === document }) }
        report["pageTextCharacterCounts"] = (0..<document.pageCount).map { document.page(at: $0)?.string?.count ?? 0 }
        try await inspectNavigation()
        try await selectText(manifest.text.quote, pageNumber: manifest.text.page, reportKey: "textSelection")
        let textInstruction = "\(manifest.text.page)ページの本文「\(manifest.text.quote)」を「\(manifest.text.replacement)」へ正確に置き換えてください。対象原稿は\(manifest.text.sourceFile)です。この一文以外の本文と図表は変更しないでください。"
        let textComment = try await saveComment(textInstruction)
        try require(textComment.anchor.kind == "region" && textComment.hasImage == true, "本文コメントに領域とPNGが保存されていません。")
        try require(textComment.source?.file == manifest.text.sourceFile, "本文コメントが異なる原稿に対応しています。")
        report["textComment"] = ["id": textComment.id, "page": textComment.anchor.page ?? 0, "source": textComment.source?.file ?? "", "method": textComment.source?.method ?? ""]
        try await selectRegion()
        let regionComment = try await saveComment(manifest.region.instruction)
        try require(regionComment.hasImage == true, "画像コメントにPNGが保存されていません。")
        report["regionComment"] = ["id": regionComment.id, "page": regionComment.anchor.page ?? 0, "hasImage": regionComment.hasImage == true,
                                    "source": regionComment.source?.file ?? "", "confidence": regionComment.source?.confidence ?? "", "method": regionComment.source?.method ?? "",
                                    "sourceMatchesExpected": regionComment.source?.file == manifest.region.sourceFile]
        try await Task.sleep(nanoseconds: 1_000_000_000)
        try screenshot("two-comments-before.png")
        try require(model.state?.environment.codex == true, "Codex CLIがありません。")
        let initialBuild = model.state?.project?.pdfBuildId
        let revisionStart = Date()
        model.selectedCommentIDs = [textComment.id, regionComment.id]
        model.revise()
        report["codexInvocationCount"] = 1
        try await waitUntil("2件同時のCodex修正とコンパイル") { model.state?.job?.type == "revise" && model.state?.job?.status == "completed" && model.state?.project?.pdfBuildId != initialBuild }
        timings["reviseAndCompileCompletionObservedSeconds"] = Date().timeIntervalSince(revisionStart)
        try await waitUntil("2箇所の修正後PDF表示") {
            model.pdfDocument !== document && compact(model.pdfDocument?.page(at: manifest.text.page - 1)?.string ?? "").contains(compact(manifest.text.replacement)) &&
            compact(model.pdfDocument?.page(at: manifest.region.page - 1)?.string ?? "").contains(compact(manifest.region.expectedCaption)) && !model.busy
        }
        timings["reviseCompileAndPDFReadySeconds"] = Date().timeIntervalSince(revisionStart)
        try require(model.pdfDocument?.pageCount == manifest.expectedPages, "修正後にPDFのページ数が変わりました。")
        let finalTex = try files(withExtension: "tex")
        try require(Set(finalTex.keys) == Set(originalTex.keys), "原稿ファイルの構成が変更されました。")
        for (file, original) in originalTex {
            if file == manifest.text.sourceFile {
                let expected = textSource.replacingOccurrences(of: manifest.text.quote, with: manifest.text.replacement)
                try require(finalTex[file] == Data(expected.utf8), "本文対象以外も変更されています: \(file)")
            } else if file == manifest.region.sourceFile {
                let expected = regionSource.replacingOccurrences(of: manifest.region.initialCaption, with: manifest.region.expectedCaption)
                try require(finalTex[file] == Data(expected.utf8), "指定したキャプション以外も変更されています: \(file)")
            } else { try require(finalTex[file] == original, "対象外の原稿が変更されました: \(file)") }
        }
        let finalPNGs = try files(withExtension: "png")
        try require(finalPNGs == originalPNGs, "プロジェクトのPNG画像が追加・削除・変更されました。")
        report["allPNGBytesUnchanged"] = true
        report["updatedPNGSHA256"] = finalPNGs.mapValues(digest)
        report["onlyTwoSpecifiedReplacements"] = true
        report["updatedPages"] = model.pdfDocument?.pageCount ?? 0
        report["textUpdatedInPDFKit"] = true
        report["captionUpdatedInPDFKit"] = true
        guard let oldText = model.state?.comments.first(where: { $0.id == textComment.id }),
              let oldRegion = model.state?.comments.first(where: { $0.id == regionComment.id }) else { throw ReviewFailure(message: "修正後のコメントがありません。") }
        try require(oldText.status == "review" && oldRegion.status == "review", "2件のコメントが確認待ちになっていません。")
        try require(model.isStale(oldText) && model.isStale(oldRegion), "更新前のPDF位置が古い位置として扱われていません。")
        report["bothOldAnchorsStale"] = true
        model.reanchor(oldText)
        try await selectText(manifest.text.replacement, pageNumber: manifest.text.page, reportKey: "reanchorSelection")
        try require(model.editingCommentID == oldText.id && model.draftText == oldText.text, "位置の選び直しでコメントIDまたは指示が変わりました。")
        model.saveComment()
        try await waitUntil("新しい本文位置への再対応", timeout: 30) {
            model.state?.comments.contains(where: { $0.id == textComment.id && $0.anchor.buildId == model.state?.project?.pdfBuildId && !model.isStale($0) }) == true && !model.busy
        }
        let reanchored = model.state?.comments.first(where: { $0.id == textComment.id })
        try require(reanchored?.id == oldText.id && reanchored?.text == oldText.text && reanchored?.anchor.kind == "region" && reanchored?.hasImage == true, "位置の選び直し後のコメント内容・領域PNGが保持されていません。")
        try require(reanchored?.source?.file == manifest.text.sourceFile, "選び直したコメントの原稿対応が違います。")
        report["textCommentReanchored"] = true
        report["reanchorTriggeredCodex"] = false
        _ = try await navigate(manifest.region.page, capture: false)
        try screenshot("long-review-updated-page24.png")
        report["updatedBuildId"] = model.state?.project?.pdfBuildId ?? ""
    }

    private func exerciseGestureOnly() async throws {
        report["scope"] = "Gesture dispatch only: opens existing PDF; no build, comment save, or Codex invocation."
        report["codexInvocationCount"] = 0
        let originalTex = try files(withExtension: "tex")
        let originalPNGs = try files(withExtension: "png")
        let commentsURL = project.appendingPathComponent(".latex-review/comments.json")
        let originalComments = try? Data(contentsOf: commentsURL)
        try await settleLayout("gesture-only initial window")
        await model.start()
        try await waitUntil("初期化") { model.state != nil && !model.busy }
        _ = try await model.transact("/api/project", body: ["root": project.path])
        try await waitUntil("既存PDFの表示") { model.pdfDocument != nil && !model.busy }
        guard let document = model.pdfDocument else { throw ReviewFailure(message: "既存のPDFがありません。") }
        try require(document.pageCount == manifest.expectedPages, "既存PDFのページ数が一致しません。")
        try await waitUntil("PDFKitビュー", timeout: 20) { descendants(PDFView.self, in: window.contentView).contains(where: { $0.document === document }) }
        report["initialPages"] = document.pageCount
        report["initialBuildId"] = model.state?.project?.pdfBuildId ?? ""
        let pageText = compact(document.page(at: manifest.text.page - 1)?.string ?? "")
        let quote = pageText.contains(compact(manifest.text.quote)) ? manifest.text.quote : manifest.text.replacement
        try await selectText(quote, pageNumber: manifest.text.page, reportKey: "textSelection")
        try screenshot("text-region-native-gesture.png")
        // A legacy text anchor must migrate to the unified region interaction
        // without changing its identity or instruction. This draft is not saved.
        let oldText = ReviewComment(id: "gesture-legacy-text", text: "この本文の説明を確認してください。",
                                    anchor: ReviewAnchor(kind: "text", page: manifest.text.page, quote: quote, buildId: "previous-build"),
                                    source: nil, status: "review", result: nil, createdAt: nil, stale: true, hasImage: false)
        model.reanchor(oldText)
        try await selectText(quote, pageNumber: manifest.text.page, reportKey: "reanchorSelection")
        try require(model.editingCommentID == oldText.id && model.draftText == oldText.text,
                    "旧コメントの位置選び直しでIDまたは指示が変わりました。")
        report["legacyTextReanchorPreservesIDAndInstruction"] = true
        try await selectRegion()
        try await settleLayout("gesture-only region draft displayed")
        try screenshot("region-native-gesture.png")
        let finalTex = try files(withExtension: "tex")
        let finalPNGs = try files(withExtension: "png")
        try require(finalTex == originalTex, "ジェスチャー検証中に原稿が変更されました。")
        try require(finalPNGs == originalPNGs, "ジェスチャー検証中にPNGが変更されました。")
        try require((try? Data(contentsOf: commentsURL)) == originalComments, "ジェスチャー検証中に保存済みコメントが変更されました。")
        report["allSourceBytesUnchanged"] = true
        report["allPNGBytesUnchanged"] = true
        report["savedCommentsBytesUnchanged"] = true
        report["originalPNGCount"] = originalPNGs.count
        report["commentsSaved"] = 0
        report["buildsInvoked"] = 0
        for key in ["textSelection", "reanchorSelection", "regionSelection"] {
            let selectionReport = report[key] as? [String: Any]
            try require(selectionReport?["nativeGestureVerified"] as? Bool == true,
                        "ネイティブイベント経路では\(key)の範囲を選択できませんでした。")
        }
        model.closeDraft()
    }

    func run() async {
        var passed = false
        do {
            if ProcessInfo.processInfo.environment["LATEX_REVIEW_GESTURE_ONLY"] == "1" { try await exerciseGestureOnly() }
            else { try await exercise() }
            passed = true
        }
        catch { report["error"] = error.localizedDescription; try? screenshot("long-review-failure.png") }
        let pid = model.backend.process?.processIdentifier
        await model.stop()
        do {
            try await waitUntil("バックエンド終了", timeout: 10, checkErrors: false) { model.backend.process?.isRunning != true }
            if let pid { try require(Darwin.kill(pid, 0) != 0 && errno == ESRCH, "バックエンドが終了していません。") }
            report["backendStopped"] = true
        } catch { passed = false; report["backendStopped"] = false; report["shutdownError"] = error.localizedDescription }
        report["status"] = passed ? "passed" : "failed"
        report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
        report["observedWallTimeSeconds"] = timings
        let reportURL = output.appendingPathComponent("long-document-report.json")
        do { try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: reportURL) }
        catch { passed = false; FileHandle.standardError.write(Data("長文テストのレポート保存に失敗しました。\n".utf8)) }
        if let data = try? JSONSerialization.data(withJSONObject: ["status": passed ? "passed" : "failed", "report": reportURL.path], options: [.sortedKeys]) {
            FileHandle.standardOutput.write(data); FileHandle.standardOutput.write(Data([10]))
        }
        window.orderOut(nil)
        Darwin.exit(passed ? 0 : 1)
    }
}

@main
struct LongDocumentSmoke {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        do { let runner = try LongDocumentSmokeRunner(); Task { @MainActor in await runner.run() }; app.run() }
        catch { FileHandle.standardError.write(Data("長文テストを開始できません: \(error.localizedDescription)\n".utf8)); Darwin.exit(1) }
    }
}
