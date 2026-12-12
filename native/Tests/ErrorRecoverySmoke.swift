import AppKit
import Foundation
import PDFKit
import SwiftUI

@MainActor
final class ErrorRecoveryRunner {
    static let shared = ErrorRecoveryRunner()
    private let model = ReviewModel.shared
    private var started = false
    private var report: [String: Any] = [:]

    private func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw ReviewFailure(message: message) }
    }

    private func wait(_ label: String, timeout: TimeInterval = 10, _ predicate: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        throw ReviewFailure(message: "Timed out: \(label)")
    }

    private func press(_ label: String, helper: URL) async throws {
        let process = Process()
        process.executableURL = helper
        process.arguments = [String(ProcessInfo.processInfo.processIdentifier), label]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.standardError
        let code: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { process in continuation.resume(returning: process.terminationStatus) }
            do { try process.run() }
            catch { process.terminationHandler = nil; continuation.resume(throwing: error) }
        }
        try require(code == 0, "Accessibility press failed: \(label)")
    }

    private func capture(_ window: NSWindow, to file: URL) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", String(window.windowNumber), file.path]
        try task.run(); task.waitUntilExit()
        try require(task.terminationStatus == 0, "Screenshot failed")
    }

    private func exercise(output: URL, helper: URL, legacy: Bool) async throws {
        try await wait("SwiftUI WindowGroup") { NSApp.windows.contains { $0.isVisible && !($0 is NSPanel) } }
        guard let window = NSApp.windows.first(where: { $0.isVisible && !($0 is NSPanel) }) else {
            throw ReviewFailure(message: "No test window")
        }
        window.setFrameAutosaveName("")
        if let screen = window.screen ?? NSScreen.main {
            let area = screen.visibleFrame.insetBy(dx: 20, dy: 20)
            window.setFrame(NSRect(x: area.minX, y: area.minY, width: min(1240, area.width), height: min(820, area.height)), display: true)
        }
        let originalFrame = window.frame
        model.busy = false
        model.state = nil
        let expectedButton = legacy ? "閉じる" : "review.error.dismiss"

        // The reported crash occurred while dismissing a startup error. Use an
        // actual SwiftUI WindowGroup and native accessibility presses here.
        for iteration in 0..<12 {
            model.errorMessage = "文書処理サービスの起動が時間内に完了しませんでした。\n試行 \(iteration + 1)"
            try await Task.sleep(nanoseconds: 120_000_000)
            if legacy { try await wait("legacy alert") { window.attachedSheet != nil } }
            else { try require(window.attachedSheet == nil, "A modal alert was created") }
            try await press(expectedButton, helper: helper)
            try await wait("startup error dismissal") { model.errorMessage == nil && window.attachedSheet == nil }
        }
        report["startupErrorDismissals"] = 12

        let project = ReviewProject(root: "/isolated/error-recovery", mainFile: "main.tex", engine: "tectonic",
                                    pdfUrl: "/unused", pdfBuildId: "test-build", pdfStale: false, files: ["main.tex"])
        model.state = ReviewState(project: project, comments: [], job: nil,
                                  environment: ReviewEnvironment(demoRoot: "/isolated/demo", codex: false, tectonic: true, latexmk: false, availableEngines: ["auto", "tectonic"]))
        if let file = ProcessInfo.processInfo.environment["LATEX_REVIEW_ERROR_PDF"] {
            model.pdfDocument = PDFDocument(url: URL(fileURLWithPath: file))
            try require(model.pdfDocument != nil, "Fixture PDF cannot be opened")
        }
        let draft = "エラーを閉じても保持する未保存コメントです。"
        model.draftAnchor = ReviewAnchor(kind: "document")
        model.draftText = draft

        let polling = Task { @MainActor in
            var iteration = 0
            while !Task.isCancelled {
                iteration += 1
                model.statusMessage = "文書の状態を確認しています \(iteration)"
                var state = model.state
                state?.job = ReviewJob(id: "layout-poll", type: "build", status: iteration % 4 == 0 ? "failed" : "completed",
                                       phase: "検査", log: ["状態更新 \(iteration)"], summary: nil, error: nil)
                model.state = state
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        defer { polling.cancel() }
        for iteration in 0..<40 {
            model.errorMessage = iteration % 7 == 0
                ? String(repeating: "長いコンパイル診断をスクロールして確認できます。\n", count: 200)
                : "原稿またはPDFが変更されました。共有内容を確認し直してください。\n試行 \(iteration + 1)"
            try await Task.sleep(nanoseconds: 100_000_000)
            if legacy { try await wait("legacy alert") { window.attachedSheet != nil } }
            else {
                try require(window.attachedSheet == nil, "An error blocked the document in an alert")
                try require(abs(window.frame.width - originalFrame.width) < 2 && abs(window.frame.height - originalFrame.height) < 2,
                            "The error grew the document window")
            }
            if iteration == 0 { try capture(window, to: output.appendingPathComponent("error-recovery-panel.png")) }
            try await press(expectedButton, helper: helper)
            try await wait("document error dismissal") { model.errorMessage == nil && window.attachedSheet == nil }
            try require(model.draftText == draft, "The draft was lost")
        }
        polling.cancel()
        model.state?.job = nil
        report["documentErrorDismissalsWithStateUpdates"] = 40
        report["draftPreserved"] = true

        if !legacy {
            for _ in 0..<8 {
                model.projectExport = ProjectExportPreview(id: UUID().uuidString, projectName: "fixture", mainFile: "main.tex", engine: "tectonic", buildId: "test-build", suggestedFilename: "fixture.zip",
                    files: [ProjectExportFile(path: "main.tex", size: 32, kind: "原稿", selected: true, required: true)],
                    totalBytes: 64, pdf: ProjectExportPreview.PDF(name: "main.pdf", size: 32), warnings: [])
                model.selectedExportFiles = ["main.tex"]
                model.showingProjectExport = true
                try await wait("ZIP sheet") { window.attachedSheet != nil }
                let sheet = window.attachedSheet
                model.errorMessage = "文書処理サービスとの接続を確認してください。"
                try await Task.sleep(nanoseconds: 100_000_000)
                try require(window.attachedSheet === sheet && sheet?.attachedSheet == nil, "Error opened another modal sheet")
                try await press("キャンセル", helper: helper)
                try await wait("ZIP sheet closed") { !model.showingProjectExport && window.attachedSheet == nil }
                try require(model.errorMessage != nil, "Closing ZIP discarded the error")
                try await press(expectedButton, helper: helper)
                try await wait("error after ZIP dismissal") { model.errorMessage == nil }
                try require(model.draftText == draft, "Closing ZIP lost the draft")
            }
            report["zipSheetCoexistenceCycles"] = 8
            report["noErrorAlertCreated"] = true
            report["windowFrameUnchanged"] = true
        }
        report["stateUpdates"] = "Synthetic published job/status updates; no backend process or source writes."
        report["nativeAccessibilityPresses"] = true
        try capture(window, to: output.appendingPathComponent("error-recovery-finished.png"))
    }

    func run() async {
        guard !started else { return }
        started = true
        let env = ProcessInfo.processInfo.environment
        guard let outputPath = env["LATEX_REVIEW_TEST_OUTPUT"], let helperPath = env["LATEX_REVIEW_ERROR_HELPER"] else { Darwin.exit(2) }
        let output = URL(fileURLWithPath: outputPath, isDirectory: true), helper = URL(fileURLWithPath: helperPath)
        let legacy = env["LATEX_REVIEW_LEGACY_ALERT"] == "1"
        report = ["status": "running", "legacyAlert": legacy, "startedAt": ISO8601DateFormatter().string(from: Date())]
        var passed = false
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try await exercise(output: output, helper: helper, legacy: legacy)
            passed = true
        } catch { report["error"] = error.localizedDescription }
        report["status"] = passed ? "passed" : "failed"
        report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
        do { try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("error-recovery-report.json")) }
        catch { passed = false }
        print(passed ? "error-recovery: passed" : "error-recovery: failed")
        Darwin.exit(passed ? 0 : 1)
    }
}

@main
struct ErrorRecoverySmoke: App {
    var body: some Scene {
        WindowGroup("エラー表示の回帰検査") {
            ReviewRootView(model: ReviewModel.shared)
                .frame(minWidth: 1040, minHeight: 700)
                .task { NSApp.activate(ignoringOtherApps: true); await ErrorRecoveryRunner.shared.run() }
        }
        .defaultSize(width: 1240, height: 820)
    }
}
