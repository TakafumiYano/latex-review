import AppKit
import Foundation
import PDFKit

@main
struct BackendReconnectSmoke {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            let model = ReviewModel.shared
            var report: [String: Any] = [:]
            var passed = false
            func require(_ condition: Bool, _ message: String) throws {
                if !condition { throw ReviewFailure(message: message) }
            }
            func wait(_ label: String, _ condition: () -> Bool) async throws {
                let deadline = Date().addingTimeInterval(60)
                while !condition() {
                    if Date() > deadline { throw ReviewFailure(message: label + " timed out") }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            let env = ProcessInfo.processInfo.environment
            let output = URL(fileURLWithPath: env["LATEX_REVIEW_TEST_OUTPUT"] ?? "")
            do {
                guard let support = env["LATEX_REVIEW_SUPPORT_DIR"], !support.isEmpty,
                      !FileManager.default.fileExists(atPath: support), env["LATEX_REVIEW_TEST_OUTPUT"] != nil else {
                    throw ReviewFailure(message: "未使用のテスト用SUPPORT_DIRとTEST_OUTPUTが必要です。")
                }
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                await model.start()
                try await wait("initial build") { model.state?.job?.status == "completed" && !model.busy && model.pdfDocument != nil }
                guard let project = model.state?.project else { throw ReviewFailure(message: "No project") }
                let projectURL = URL(fileURLWithPath: project.root)
                var originals: [String: Data] = [:]
                for file in project.files { originals[file] = try Data(contentsOf: projectURL.appendingPathComponent(file)) }
                let saved = try await model.transact("/api/comments", body: ["text": "再接続後も保持する保存済みコメント", "anchor": ["kind": "document"]])
                let commentIDs = saved.comments.map(\.id)
                let commentsURL = projectURL.appendingPathComponent(".latex-review/comments.json")
                let commentBytes = try Data(contentsOf: commentsURL)
                model.documentComment()
                model.draftText = "再接続後も保持する入力中のコメント"
                try await wait("draft candidate") { model.draftSource != nil }
                let draft = model.draftText, anchor = model.draftAnchor
                let oldPID = model.backend.process!.processIdentifier
                Darwin.kill(oldPID, SIGKILL)
                try await wait("backend failure") { model.backendRecoveryNeeded && model.errorMessage != nil }
                try require(model.pdfDocument != nil, "サービス停止で表示PDFが失われました。")
                model.restartBackend()
                try await wait("backend reconnection") {
                    !model.startingBackend && !model.backendRecoveryNeeded && !model.busy && model.backend.process?.isRunning == true
                }
                try require(model.errorMessage == nil, "再接続後に起動エラーが残っています。")
                try require(model.backend.process?.processIdentifier != oldPID, "サービスが再起動されていません。")
                try require(model.state?.project?.root == project.root && model.state?.project?.pdfBuildId == project.pdfBuildId, "再接続で文書またはPDFが変わりました。")
                try require(model.state?.comments.map(\.id) == commentIDs, "保存済みコメントが失われました。")
                try require(try Data(contentsOf: commentsURL) == commentBytes, "保存済みコメントが変わりました。")
                try require(model.draftText == draft && model.draftAnchor == anchor, "入力中のコメントが失われました。")
                for (file, bytes) in originals {
                    try require(try Data(contentsOf: projectURL.appendingPathComponent(file)) == bytes, "原稿が変わりました。")
                }
                report = ["backendRestarted": true, "sameProjectAndPDF": true, "savedCommentsPreserved": true,
                          "unsavedDraftPreserved": true, "sourceBytesUnchanged": true, "codexInvocations": 0]
                passed = true
            } catch { report["error"] = error.localizedDescription }
            await model.stop()
            report["backendStopped"] = model.backend.process?.isRunning != true
            report["status"] = passed ? "passed" : "failed"
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted,.sortedKeys]) {
                try? data.write(to: output.appendingPathComponent("reconnect-report.json"))
                FileHandle.standardOutput.write(data); FileHandle.standardOutput.write(Data([10]))
            }
            Darwin.exit(passed ? 0 : 1)
        }
        app.run()
    }
}
