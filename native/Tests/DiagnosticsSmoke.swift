import AppKit
import Foundation
import PDFKit
import SwiftUI

// Exercises the actual bundled backend and a copy of the 30-page image fixture.
// No Codex request or original user document is used.
@MainActor
@main
struct DiagnosticsSmoke {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw ReviewFailure(message: message) }
    }

    static func wait(_ label: String, seconds: Double = 120, until predicate: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw ReviewFailure(message: "Timeout: " + label)
    }

    static func exercise() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let outputPath = env["LATEX_REVIEW_TEST_OUTPUT"], let projectPath = env["LATEX_REVIEW_TEST_PROJECT"],
              env["LATEX_REVIEW_SUPPORT_DIR"] != nil else { throw ReviewFailure(message: "Isolated test paths required") }
        let output = URL(fileURLWithPath: outputPath, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let model = ReviewModel.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "診断機能テスト"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ReviewRootView(model: model))
        window.makeKeyAndOrderFront(nil)
        await model.start()
        try require(model.state != nil && model.baseURL != nil, "Backend must start")
        try await wait("initial sample build") { !model.busy && model.state?.job?.status != "running" }
        _ = try await model.transact("/api/project", body: ["root": projectPath, "engine": "tectonic"])
        _ = try await model.transact("/api/build")
        try await wait("30-page build") { model.state?.job?.status != "running" && model.pdfDocument != nil }
        try require(model.state?.job?.status == "completed", model.state?.job?.error ?? "Build failed")
        try require(model.pdfDocument?.pageCount == 30, "Expected 30 pages")
        model.documentComment()
        model.draftText = "PRIVATE_COMMENT_CANARY_9FD3425 — must never reach diagnostic ZIP"
        model.saveComment()
        try await wait("comment saved", seconds: 20) { model.state?.comments.count == 1 && !model.busy }
        let firstBuild = model.state?.project?.pdfBuildId
        model.build()
        try await wait("PDF replacement") { model.state?.project?.pdfBuildId != firstBuild && model.state?.job?.status == "completed" && !model.busy }
        // Stop only this fixture's backend, triggering the recovery UI.
        guard let process = model.backend.process else { throw ReviewFailure(message: "No backend process") }
        process.terminate()
        try await wait("backend unexpected exit", seconds: 15) { model.backendRecoveryNeeded }
        DiagnosticsWindow.show()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let preview = try await Task.detached { try DiagnosticsStore.shared.buildPreview() }.value
        try require(preview.text.contains("pdf.loaded"), "PDF events must be included")
        try require(preview.text.contains("backend.exited"), "Backend exit must be included")
        try require(preview.text.contains("job.completed"), "Backend job events must be included")
        try require(!preview.text.contains("PRIVATE_COMMENT_CANARY"), "Comment text leaked")
        try require(!preview.text.contains(projectPath), "Absolute project path leaked")
        try require(!preview.text.contains("/Users/"), "Local username/path leaked")
        let archive = output.appendingPathComponent("diagnostics-smoke.zip")
        try await Task.detached { try DiagnosticsStore.shared.export(preview, to: archive) }.value
        try require(FileManager.default.fileExists(atPath: archive.path), "ZIP not saved")
        if let diagnosticsWindow = NSApp.windows.first(where: { $0.identifier?.rawValue == "diagnostics.window" }) {
            diagnosticsWindow.makeKeyAndOrderFront(nil)
            diagnosticsWindow.contentView?.layoutSubtreeIfNeeded()
            diagnosticsWindow.contentView?.displayIfNeeded()
            if let screen = diagnosticsWindow.screen ?? NSScreen.main {
                try require(screen.visibleFrame.contains(diagnosticsWindow.frame), "Diagnostic window must fit visible screen even with long logs")
            }
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l", String(diagnosticsWindow.windowNumber), output.appendingPathComponent("diagnostics-window.png").path]
            try capture.run(); capture.waitUntilExit()
            try require(capture.terminationStatus == 0, "Could not capture diagnostic UI")
        } else { throw ReviewFailure(message: "Diagnostics window missing") }
        await model.stop()
        DiagnosticsStore.shared.markCleanExit()
        let result: [String: Any] = ["status": "passed", "pages": 30, "backendUnavailableExport": true,
                                     "privacyCanaryExcluded": true, "codexInvocations": 0,
                                     "files": preview.fileNames, "zip": archive.lastPathComponent]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("report.json"))
        window.orderOut(nil)
        print("DiagnosticsSmoke passed: 30 pages, PDF replacement, backend exit, ZIP and privacy checks")
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            do { try await exercise(); Darwin.exit(0) }
            catch {
                await ReviewModel.shared.stop()
                DiagnosticsStore.shared.markCleanExit()
                FileHandle.standardError.write(Data("DiagnosticsSmoke failed: \(error.localizedDescription)\n".utf8))
                Darwin.exit(1)
            }
        }
        app.run()
    }
}
