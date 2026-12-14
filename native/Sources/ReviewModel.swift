import AppKit
import Combine
import Foundation
import PDFKit
import UniformTypeIdentifiers

// Correlates a user operation across HTTP requests without recording its input.
enum ReviewDiagnosticContext {
    @TaskLocal static var actionID: String?
}

struct ReviewRect: Codable, Hashable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

struct ReviewAnchor: Codable, Hashable {
    var kind: String
    var page: Int? = nil
    var rects: [ReviewRect] = []
    var quote: String = ""
    var before: String? = nil
    var after: String? = nil
    var buildId: String? = nil
    var pageWidth: Double? = nil
    var pageHeight: Double? = nil
    var rotation: Int? = nil
}

struct SourceCandidate: Codable {
    var file: String
    var line: Int
    var excerpt: String
    var confidence: String
    var method: String
}

struct ReviewComment: Codable, Identifiable {
    var id: String
    var text: String
    var anchor: ReviewAnchor
    var source: SourceCandidate?
    var status: String
    var result: String?
    var createdAt: String?
    var stale: Bool?
    var hasImage: Bool?
    var canRevise: Bool? = nil
    var reviseBlockedReason: String? = nil
}

struct ReviewProject: Codable {
    var root: String
    var mainFile: String
    var engine: String
    var pdfUrl: String?
    var pdfBuildId: String?
    var pdfStale: Bool
    var files: [String]
    var textEditReady: Bool? = nil
    var textEditRevision: String? = nil
    var pdfReviewReady: Bool? = nil
}

struct ReviewJob: Codable {
    var id: String
    var type: String
    var status: String
    var phase: String
    var log: [String]
    var summary: String?
    var error: String?
}

struct ReviewEnvironment: Codable {
    var demoRoot: String
    var codex: Bool
    var tectonic: Bool
    var latexmk: Bool
    var availableEngines: [String]?
}

struct ReviewState: Codable {
    var project: ReviewProject?
    var comments: [ReviewComment]
    var job: ReviewJob?
    var environment: ReviewEnvironment
    var textEditUndo: TextEditUndo? = nil
    var textEditPending: [TextEditPending]? = nil
}

struct TextEditPending: Codable, Identifiable {
    var id: String
    var file: String
    var line: Int
    var original: String
    var replacement: String
    var anchor: ReviewAnchor
}

struct TextEditUndo: Codable, Equatable {
    var id: String
    var file: String
}

struct TextEditPreparation: Decodable {
    var supported: Bool
    var id: String?
    var file: String?
    var line: Int?
    var original: String?
    var reason: String?
}

private struct TextEditContext {
    let root: String
    let mainFile: String
    let engine: String
    let buildID: String?
    let revision: String?
    let anchor: ReviewAnchor

    func matches(_ project: ReviewProject?) -> Bool {
        project?.root == root && project?.mainFile == mainFile && project?.engine == engine
            && project?.pdfBuildId == buildID && project?.textEditRevision == revision && project?.textEditReady == true
    }
}

// A source preview belongs to one draft and one source revision, even when the
// displayed PDF remains unchanged during several direct text saves.
struct DraftSourceRequestContext {
    let generation: UUID
    let connection: UUID
    let root: String
    let mainFile: String
    let engine: String
    let buildID: String?
    let revision: String?
    let reviewReady: Bool
    let anchor: ReviewAnchor
}

struct ProjectExportFile: Decodable, Identifiable {
    var path: String
    var size: Int64
    var kind: String
    var selected: Bool
    var required: Bool
    var id: String { path }
}

struct ProjectExportPreview: Decodable {
    struct PDF: Decodable {
        var name: String
        var size: Int64
    }
    var id: String
    var projectName: String
    var mainFile: String
    var engine: String
    var buildId: String
    var suggestedFilename: String
    var files: [ProjectExportFile]
    var totalBytes: Int64
    var pdf: PDF
    var warnings: [String]
}

struct ReviewFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class BackendController {
    private(set) var process: Process?
    private var readyContinuation: CheckedContinuation<URL, Error>?
    private var outputBuffer = Data()
    private var diagnostic = ""
    private var outputPipe: Pipe?
    private var errorPipe: Pipe?
    private var stopping = false
    private var launchID = UUID()
    private var startupTimer: Task<Void, Never>?
    private let startupTimeout: TimeInterval
    private let resourcesOverride: URL?
    private let environmentOverride: [String: String]?
    var onUnexpectedExit: ((String) -> Void)?

    init(startupTimeout: TimeInterval = 120, resourcesURL: URL? = nil, environment: [String: String]? = nil) {
        self.startupTimeout = startupTimeout
        resourcesOverride = resourcesURL
        environmentOverride = environment
    }

    func start() async throws -> URL {
        guard process?.isRunning != true, readyContinuation == nil else {
            throw ReviewFailure(message: "文書処理サービスは起動中です。")
        }
        startupTimer?.cancel(); startupTimer = nil
        let generation = UUID(); launchID = generation
        stopping = false; outputBuffer.removeAll(); diagnostic = ""
        guard let resources = resourcesOverride ?? Bundle.main.resourceURL else {
            throw ReviewFailure(message: "アプリ内の実行ファイルが見つかりません。アプリを再ビルドしてください。")
        }
        let fileManager = FileManager.default
        var environment = environmentOverride ?? ProcessInfo.processInfo.environment
        let supportDirectory = Bundle.main.object(forInfoDictionaryKey: "LaTeXReviewSupportDirectory") as? String ?? "LaTeX Review"
        let support = environment["LATEX_REVIEW_SUPPORT_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(supportDirectory, isDirectory: true)
        try fileManager.createDirectory(at: support, withIntermediateDirectories: true)
        let node = resources.appendingPathComponent("runtime/node")
        let launcher = resources.appendingPathComponent("backend/native-launcher.mjs")
        guard fileManager.isExecutableFile(atPath: node.path), fileManager.fileExists(atPath: launcher.path) else {
            throw ReviewFailure(message: "アプリ内の実行ファイルが不足しています。ビルドした.app全体を移動してください。")
        }
        let home = fileManager.homeDirectoryForCurrentUser.path
        let bundledRuntime = home + "/.cache/codex-runtimes/codex-primary-runtime/dependencies"
        let paths = [resources.appendingPathComponent("runtime").path,
                     "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS",
                     bundledRuntime + "/bin/override", bundledRuntime + "/bin/fallback", bundledRuntime + "/node/bin",
                     "/Library/TeX/texbin", "/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin",
                     environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]
        environment["PATH"] = paths.joined(separator: ":")
        environment["LATEX_REVIEW_DIAGNOSTICS_DIR"] = DiagnosticsStore.shared.sessionDirectory.path
        environment["LATEX_REVIEW_SESSION_ID"] = DiagnosticsStore.shared.sessionID
        let task = Process()
        task.executableURL = node
        task.arguments = [launcher.path, "--support-dir", support.path, "--demo-root", resources.appendingPathComponent("backend/examples/demo").path,
                          "--parent-pid", String(ProcessInfo.processInfo.processIdentifier)]
        task.currentDirectoryURL = support
        task.environment = environment
        let output = Pipe(), errors = Pipe()
        outputPipe = output; errorPipe = errors
        task.standardOutput = output; task.standardError = errors
        task.standardInput = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if !data.isEmpty { Task { @MainActor in
                guard let self, self.launchID == generation else { return }
                self.consume(data)
            } }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if !data.isEmpty { Task { @MainActor in
                guard let self, self.launchID == generation else { return }
                self.diagnostic = String((self.diagnostic + String(decoding: data, as: UTF8.self)).suffix(4000))
            } }
        }
        task.terminationHandler = { [weak self] process in Task { @MainActor in
            guard let self, self.launchID == generation else { return }
            var fields: [String: Any] = ["pid": Int(process.processIdentifier), "exit_code": Int(process.terminationStatus), "expected": self.stopping]
            if process.terminationReason == .uncaughtSignal { fields["signal"] = Int(process.terminationStatus) }
            DiagnosticsStore.shared.record("backend.exited", fields: fields)
            self.startupTimer?.cancel(); self.startupTimer = nil
            let message = self.diagnostic.isEmpty ? "文書処理サービスが停止しました。「再接続」で開き直せます。" : "文書処理サービスを起動できませんでした。\n" + self.diagnostic
            if let continuation = self.readyContinuation { self.readyContinuation = nil; continuation.resume(throwing: ReviewFailure(message: message)) }
            else if !self.stopping { self.onUnexpectedExit?(message) }
        } }
        process = task
        return try await withCheckedThrowingContinuation { continuation in
            readyContinuation = continuation
            do {
                DiagnosticsStore.shared.record("backend.started")
                try task.run()
            }
            catch {
                DiagnosticsStore.shared.record("backend.start_failed", fields: ["reason": "launch"])
                readyContinuation = nil
                output.fileHandleForReading.readabilityHandler = nil
                errors.fileHandleForReading.readabilityHandler = nil
                continuation.resume(throwing: error); return
            }
            startupTimer = Task { @MainActor [weak self] in
                guard let timeout = self?.startupTimeout else { return }
                do { try await Task.sleep(nanoseconds: UInt64(max(0.01, timeout) * 1_000_000_000)) }
                catch { return }
                guard let self, self.launchID == generation, let pending = self.readyContinuation else { return }
                DiagnosticsStore.shared.record("backend.start_failed", fields: ["reason": "timeout"])
                self.readyContinuation = nil
                await self.stop()
                pending.resume(throwing: ReviewFailure(message: "文書処理サービスの起動が時間内に完了しませんでした。macOSのフォルダへのアクセス確認が表示されている場合は対応し、「再接続」を押してください。\n" + self.diagnostic))
            }
        }
    }

    private func consume(_ data: Data) {
        outputBuffer.append(data)
        while let newline = outputBuffer.firstIndex(of: 10) {
            let line = outputBuffer.prefix(upTo: newline)
            outputBuffer.removeSubrange(...newline)
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  json["type"] as? String == "ready", let port = json["port"] as? Int,
                  port > 0, port < 65536, let url = URL(string: "http://127.0.0.1:\(port)"),
                  let continuation = readyContinuation else { continue }
            readyContinuation = nil
            startupTimer?.cancel(); startupTimer = nil
            DiagnosticsStore.shared.record("backend.ready", fields: ["pid": Int(process?.processIdentifier ?? 0)])
            continuation.resume(returning: url)
        }
    }

    func stop() async {
        stopping = true
        launchID = UUID()
        startupTimer?.cancel(); startupTimer = nil
        if let pending = readyContinuation { readyContinuation = nil; pending.resume(throwing: CancellationError()) }
        let task = process
        if let task, task.isRunning {
            task.terminate()
            for _ in 0..<100 {
                if !task.isRunning { break }
                // Cleanup must finish even when the startup timer was cancelled.
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { continuation.resume() }
                }
            }
            if task.isRunning { Darwin.kill(task.processIdentifier, SIGKILL) }
            DiagnosticsStore.shared.record("backend.exited", fields: ["pid": Int(task.processIdentifier), "expected": true])
        }
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        errorPipe?.fileHandleForReading.readabilityHandler = nil
        outputPipe = nil; errorPipe = nil
    }
}

@MainActor
final class ReviewModel: ObservableObject {
    static let shared = ReviewModel()
    @Published var state: ReviewState?
    @Published var pdfDocument: PDFDocument?
    @Published var selectedCommentIDs: Set<String> = []
    @Published var draftText = ""
    @Published var draftAnchor: ReviewAnchor?
    @Published var draftImageData: String?
    @Published var draftSource: SourceCandidate?
    @Published private(set) var draftSourceDeferred = false
    @Published var editingCommentID: String?
    @Published var reanchoringComment: ReviewComment?
    @Published var statusMessage = "文書処理サービスを起動しています…"
    @Published var errorMessage: String?
    @Published var busy = false
    @Published var showingPageNavigator = false
    @Published var showingCommentInspector = true
    @Published private(set) var selectionMode: PDFReviewSelectionMode = .region {
        didSet { if oldValue != selectionMode { pdfSelectionGeneration = UUID() } }
    }
    @Published var showingSource = false
    @Published var sourceText = ""
    @Published var sourceTitle = ""
    @Published var compiler = "auto"
    @Published var projectExport: ProjectExportPreview?
    @Published var selectedExportFiles: Set<String> = []
    @Published var showingProjectExport = false
    @Published var projectExportError: String?
    @Published var showingExportSavePanel = false
    @Published var lastExportedURL: URL?
    @Published var showingGit = false
    @Published var gitState: ProjectGitStatus?
    @Published var gitError: String?
    @Published var gitLoading = false
    @Published var gitWorking = false
    @Published var gitDiffLoading = false
    @Published var gitDiff: ProjectGitDiff?
    @Published var gitDiffTitle = ""
    @Published var selectedGitPaths: Set<String> = []
    @Published var gitCommitMessage = ""
    @Published var gitAuthorName = ""
    @Published var gitAuthorEmail = ""
    @Published var gitBranchName = ""
    @Published var showingTextEdit = false
    @Published var textEditPreparation: TextEditPreparation?
    @Published var textEditReplacement = ""
    @Published var textEditError: String?
    @Published private(set) var textEditLoading = false
    @Published private(set) var textEditSaving = false
    @Published var textEditDiscardConfirmation = false
    @Published private(set) var reviewingCommentID: String?
    @Published private(set) var commentReviewIDs: [String] = []
    @Published private(set) var commentReviewSaving = false
    @Published private(set) var commentReviewError: String?
    @Published private(set) var backendRecoveryNeeded = false
    @Published private(set) var startingBackend = false
    private(set) var baseURL: URL?
    let backend = BackendController()
    private var pollTask: Task<Void, Never>?
    private var starting = false
    private var started = false
    private var polling = false
    private var requestInFlight = false
    private var loadedPDFKey = ""
    private var requestedPDFKey = ""
    private var draftChangedAnchor = false
    private var draftGeneration = UUID()
    private var pendingOpenURL: URL?
    private var exportProjectRoot: String?
    private var connectionID = UUID()
    private var restartingBackend = false
    private var gitProjectRoot: String?
    private var gitRefreshID = UUID()
    private var gitRefreshTask: Task<Void, Error>?
    private var gitRefreshRoot: String?
    private var gitDiffID = UUID()
    private var textEditContext: TextEditContext?
    private var textEditGeneration = UUID()
    private var textEditStateRevision = UUID()
    private var textEditTask: Task<Void, Never>?
    private var pdfSelectionGeneration = UUID()
    private var commentReviewContext: CommentReviewContext?
    private var commentReviewConnection: UUID?
    private var commentReviewGeneration = UUID()
    private var commentReviewStateRevision = UUID()

    func start() async {
        guard !starting, !started else { return }
        starting = true; startingBackend = true; busy = true
        backendRecoveryNeeded = false
        connectionID = UUID()
        statusMessage = "文書処理サービスを起動しています…"
        defer { starting = false; startingBackend = false; busy = requestInFlight || state?.job?.status == "running" }
        backend.onUnexpectedExit = { [weak self] message in
            guard let self else { return }
            self.connectionID = UUID(); self.baseURL = nil; self.started = false
            self.pollTask?.cancel(); self.pollTask = nil
            self.errorMessage = message; self.statusMessage = "文書処理サービスとの接続が切れました"
            self.backendRecoveryNeeded = true; self.busy = false
        }
        do {
            baseURL = try await backend.start(); started = true
            try await refresh()
            pollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    guard !Task.isCancelled, let self else { break }
                    try? await self.refresh()
                }
            }
            if let pending = pendingOpenURL { pendingOpenURL = nil; openProjectURL(pending) }
            else if state?.project != nil, state?.project?.pdfUrl == nil, pendingTextEdits.isEmpty { _ = try await transact("/api/build") }
        } catch is CancellationError {
            started = false; baseURL = nil
        } catch {
            await backend.stop()
            started = false; baseURL = nil
            errorMessage = error.localizedDescription; statusMessage = "文書処理サービスに接続できませんでした"
            backendRecoveryNeeded = true
        }
    }

    func stop() async {
        connectionID = UUID(); baseURL = nil; started = false
        pollTask?.cancel(); pollTask = nil
        requestedPDFKey = ""
        await backend.stop()
    }

    func restartBackend() {
        guard !showingTextEdit else { textEditError = "文章の修正画面を閉じてから、再接続してください。"; return }
        guard backendRecoveryNeeded, !starting, !restartingBackend else { return }
        recordAction("backend.reconnect")
        restartingBackend = true; startingBackend = true; busy = true
        Task { @MainActor in
            defer { restartingBackend = false }
            await stop()
            requestInFlight = false; polling = false
            errorMessage = nil
            await start()
        }
    }

    func request<T: Decodable>(_ endpoint: String, method: String = "GET", body: [String: Any]? = nil) async throws -> T {
        let operation = diagnosticOperation(endpoint, method: method)
        let actionID = ReviewDiagnosticContext.actionID ?? UUID().uuidString
        var fields: [String: Any] = ["action_id": actionID]
        if let operation { fields["operation"] = operation }
        let began = ProcessInfo.processInfo.systemUptime
        if operation != nil { DiagnosticsStore.shared.record("request.started", fields: fields) }
        do {
            guard let baseURL, let url = URL(string: endpoint, relativeTo: baseURL) else { throw ReviewFailure(message: "文書処理サービスの起動を待ってください。") }
            let connection = connectionID
            var request = URLRequest(url: url)
            request.httpMethod = method; request.timeoutInterval = 30
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(actionID, forHTTPHeaderField: "X-LaTeX-Review-Action-ID")
            if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
            let (data, response) = try await URLSession.shared.data(for: request)
            guard connectionID == connection else { throw CancellationError() }
            guard let response = response as? HTTPURLResponse else { throw ReviewFailure(message: "応答を読み取れませんでした。") }
            fields["status_code"] = response.statusCode
            if let requestID = response.value(forHTTPHeaderField: "X-LaTeX-Review-Request-ID") { fields["request_id"] = requestID }
            if !(200..<300).contains(response.statusCode) {
                let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
                throw ReviewFailure(message: detail ?? "操作に失敗しました（\(response.statusCode)）。")
            }
            let decoded = try JSONDecoder().decode(T.self, from: data)
            fields["duration_ms"] = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
            if operation != nil { DiagnosticsStore.shared.record("request.completed", fields: fields) }
            return decoded
        } catch {
            fields["duration_ms"] = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
            fields["reason"] = error is DecodingError ? "decode" : (fields["status_code"] == nil ? "network" : "http")
            if operation != nil { DiagnosticsStore.shared.record("request.failed", fields: fields) }
            throw error
        }
    }

    // Never include endpoint query strings, comment IDs, paths or request bodies.
    private func diagnosticOperation(_ endpoint: String, method: String) -> String? {
        let route = String(endpoint.prefix { $0 != "?" })
        let routes = ["/api/project": "project.open", "/api/build": "build.start", "/api/revise": "codex.revise",
                      "/api/jobs/cancel": "job.cancel", "/api/anchor": "comment.select", "/api/source": "source.open",
                      "/api/git": "git.status", "/api/git/diff": "git.diff", "/api/git/init": "git.init",
                      "/api/git/commit": "git.commit", "/api/git/branch": "git.branch_create", "/api/git/switch": "git.branch_switch",
                      "/api/text-edits/prepare": "text_edit.prepare", "/api/text-edits/apply": "text_edit.apply", "/api/text-edits/undo": "text_edit.undo",
                      "/api/export/prepare": "export.preview", "/api/export": "export.create"]
        if route == "/api/comments" || route.hasPrefix("/api/comments/") { return method == "DELETE" ? "comment.delete" : "comment.save" }
        return routes[route]
    }

    private func recordAction(_ operation: String) {
        var fields: [String: Any] = ["operation": operation, "busy": busy, "comment_count": state?.comments.count ?? 0]
        if let id = ReviewDiagnosticContext.actionID { fields["action_id"] = id }
        if state?.job?.status == "running", let id = state?.job?.id { fields["job_id"] = id }
        if let id = state?.project?.pdfBuildId { fields["build_id"] = id }
        DiagnosticsStore.shared.record("ui.action", fields: fields)
    }

    @discardableResult
    func transact(_ endpoint: String, body: [String: Any] = [:], method: String = "POST") async throws -> ReviewState {
        guard !showingTextEdit, !textEditSaving else {
            throw ReviewFailure(message: "文章の修正を保存するか、修正画面を閉じてから操作してください。")
        }
        if endpoint == "/api/revise", isReviewingComment {
            throw ReviewFailure(message: "コメントの確認を閉じてから、Codexへ依頼してください。")
        }
        if endpoint == "/api/revise", hasCommentDraft {
            throw ReviewFailure(message: "入力中のコメントを保存するか閉じてから、Codexへ依頼してください。")
        }
        if !pendingTextEdits.isEmpty, ["/api/export/prepare", "/api/export", "/api/git/branch", "/api/git/switch"].contains(endpoint) {
            throw ReviewFailure(message: "PDF未反映の文章があります。PDFを更新してから操作してください。")
        }
        let next: ReviewState = try await request(endpoint, method: method, body: body)
        await apply(next)
        return next
    }

    func refresh() async throws {
        guard !polling, !textEditSaving, !commentReviewSaving else { return }
        polling = true; defer { polling = false }
        let revision = textEditStateRevision
        let reviewRevision = commentReviewStateRevision
        let next: ReviewState = try await request("/api/state")
        guard revision == textEditStateRevision, reviewRevision == commentReviewStateRevision else { return }
        await apply(next)
    }

    private func apply(_ next: ReviewState) async {
        let changedProject = state?.project?.root != next.project?.root || state?.project?.mainFile != next.project?.mainFile
        let changedSource = changedProject || state?.project?.engine != next.project?.engine
            || state?.project?.pdfBuildId != next.project?.pdfBuildId
            || state?.project?.textEditRevision != next.project?.textEditRevision
        let finishedJob = state?.job?.status == "running" && next.job?.status != "running"
        state = next
        reconcileCommentReview()
        if changedSource || !canReviewPDF || !pendingTextEdits.isEmpty {
            draftSource = nil
            draftSourceDeferred = draftAnchor.map { sourceMappingIsDeferred(for: $0) } ?? false
        }
        if showingTextEdit, !textEditSaving, let context = textEditContext, !context.matches(next.project) {
            textEditGeneration = UUID()
            textEditLoading = false
            textEditError = "原稿またはPDFが変更されました。入力内容を確認して画面を閉じ、最新のPDFで文章を選び直してください。"
        }
        compiler = next.project?.engine ?? "auto"
        busy = requestInFlight || next.job?.status == "running"
        reconcileSelectedComments()
        if changedProject {
            selectionMode = .region
            clearDraft(); selectedCommentIDs.removeAll()
            closeProjectExport()
            resetGit()
        }
        if next.job?.status == "running" { statusMessage = next.job?.phase ?? "処理中…" }
        else if !pendingTextEdits.isEmpty {
            statusMessage = pendingTextEditsAreHistorical
                ? "原稿が変更されています。以前の修正記録を保持しています"
                : "原稿を保存しました。PDFは未更新です"
        }
        else if let job = next.job { statusMessage = job.phase }
        else { statusMessage = next.project == nil ? "原稿を開いてください" : "PDFで対象を選んでコメントできます" }
        await loadPDFIfNeeded()
        if finishedJob, showingGit, !gitWorking {
            performGitAction { try await self.refreshGit() }
        }
    }

    func loadPDFIfNeeded() async {
        guard let project = state?.project, let route = project.pdfUrl, let baseURL,
              let url = URL(string: route, relativeTo: baseURL) else {
            pdfDocument = nil; loadedPDFKey = ""; requestedPDFKey = ""; return
        }
        let key = project.root + "|" + (project.pdfBuildId ?? route)
        let connection = connectionID
        guard key != loadedPDFKey, key != requestedPDFKey else { return }
        requestedPDFKey = key
        var diagnosticFields: [String: Any] = ["action_id": ReviewDiagnosticContext.actionID ?? UUID().uuidString]
        if let id = project.pdfBuildId { diagnosticFields["build_id"] = id }
        if let id = state?.job?.id { diagnosticFields["job_id"] = id }
        DiagnosticsStore.shared.record("pdf.load_started", fields: diagnosticFields)
        do {
            var pdfRequest = URLRequest(url: url)
            pdfRequest.setValue(diagnosticFields["action_id"] as? String, forHTTPHeaderField: "X-LaTeX-Review-Action-ID")
            let (data, response) = try await URLSession.shared.data(for: pdfRequest)
            guard (response as? HTTPURLResponse)?.statusCode == 200, let document = PDFDocument(data: data) else {
                throw ReviewFailure(message: "PDFを読み込めませんでした。PDFを再生成してください。")
            }
            guard connectionID == connection, requestedPDFKey == key, state?.project?.root == project.root, state?.project?.pdfBuildId == project.pdfBuildId else {
                diagnosticFields["reason"] = "stale_document"
                DiagnosticsStore.shared.record("pdf.load_failed", fields: diagnosticFields)
                return
            }
            pdfDocument = document; loadedPDFKey = key
            diagnosticFields["page_count"] = document.pageCount
            DiagnosticsStore.shared.record("pdf.loaded", fields: diagnosticFields)
        } catch {
            diagnosticFields["reason"] = "pdf_invalid"
            DiagnosticsStore.shared.record("pdf.load_failed", fields: diagnosticFields)
            if connectionID == connection, requestedPDFKey == key { errorMessage = error.localizedDescription }
        }
        if requestedPDFKey == key { requestedPDFKey = "" }
    }

    private func run(operation: String, allowBusy: Bool = false, _ action: @escaping () async throws -> Void) {
        guard !showingTextEdit, !textEditSaving else {
            textEditError = "文章の修正を保存するか、修正画面を閉じてから操作してください。"; return
        }
        guard !busy || allowBusy else { return }
        requestInFlight = true; busy = true
        Task { @MainActor in
            defer { requestInFlight = false; busy = state?.job?.status == "running" }
            await ReviewDiagnosticContext.$actionID.withValue(UUID().uuidString) {
                recordAction(operation)
                do { try await action() } catch { errorMessage = error.localizedDescription }
            }
        }
    }

    func openProjectPanel() {
        guard !busy, !showingTextEdit else { return }
        let panel = NSOpenPanel()
        panel.title = "LaTeX原稿を開く"; panel.message = "メインの.texファイル、または原稿フォルダを選んでください。"
        panel.prompt = "原稿を開く"; panel.canChooseDirectories = true; panel.canChooseFiles = true; panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "tex") ?? .plainText]
        if let root = state?.project?.root { panel.directoryURL = URL(fileURLWithPath: root) }
        panel.begin { [weak self] response in if response == .OK, let url = panel.url { Task { @MainActor in self?.openProjectURL(url) } } }
    }

    func openProjectURL(_ url: URL) {
        guard !showingTextEdit, !textEditSaving else {
            textEditError = "別の原稿を開く前に、文章の修正を保存するか修正画面を閉じてください。"; return
        }
        if !started { pendingOpenURL = url; return }
        guard !busy else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { errorMessage = "原稿が見つかりません。"; return }
        if !isDirectory.boolValue && url.pathExtension.lowercased() != "tex" { errorMessage = ".texファイルまたは原稿フォルダを選んでください。"; return }
        let root = isDirectory.boolValue ? url : url.deletingLastPathComponent()
        var body: [String: Any] = ["root": root.path]
        if !isDirectory.boolValue { body["mainFile"] = url.lastPathComponent }
        run(operation: "project.open") {
            let opened = try await self.transact("/api/project", body: body)
            if (opened.project?.pdfUrl == nil || opened.project?.pdfStale == true), (opened.textEditPending ?? []).isEmpty {
                _ = try await self.transact("/api/build")
            }
        }
    }

    func openDemo() { if let path = state?.environment.demoRoot { openProjectURL(URL(fileURLWithPath: path, isDirectory: true)) } }
    func build() { run(operation: "build.start") { _ = try await self.transact("/api/build") } }
    func changeCompiler(_ engine: String) {
        guard let project = state?.project else { return }
        run(operation: "project.configure") { _ = try await self.transact("/api/project", body: ["root": project.root, "mainFile": project.mainFile, "engine": engine]) }
    }
    func revise() {
        guard canDispatchComments else { return }
        let ids = Array(selectedDispatchCommentIDs)
        run(operation: "codex.revise") { _ = try await self.transact("/api/revise", body: ["commentIds": ids]) }
    }
    func cancelJob() { run(operation: "job.cancel", allowBusy: true) { _ = try await self.transact("/api/jobs/cancel") } }

    var gitBranchBlockedReason: String? {
        if showingTextEdit || textEditLoading || textEditSaving {
            return "文章の修正を保存するか、修正画面を閉じてからブランチを操作してください。"
        }
        if !pendingTextEdits.isEmpty { return "PDF未反映の文章があります。PDFを更新してからブランチを操作してください。" }
        if draftAnchor != nil || reanchoringComment != nil || !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "入力中のコメントを保存するか閉じてから、ブランチを作成・切り替えてください。"
        }
        if gitState?.conflicts == true { return "競合が残っています。原稿の競合を解決してから操作してください。" }
        if gitState?.clean == false { return "変更をコミットしてから、ブランチを作成・切り替えてください。" }
        return nil
    }

    func openGitPanel() {
        guard state?.project != nil, !showingTextEdit, !showingSource, !showingProjectExport, !showingGit else { return }
        recordAction("git.open")
        showingGit = true
        gitError = nil
        performGitAction { try await self.refreshGit() }
    }

    func closeGitPanel() {
        guard !gitWorking else { return }
        showingGit = false
    }

    func clearGitDiff() {
        gitDiffID = UUID(); gitDiff = nil; gitDiffTitle = ""; gitDiffLoading = false
    }

    private func resetGit() {
        showingGit = false
        gitRefreshTask?.cancel(); gitRefreshTask = nil; gitRefreshRoot = nil
        gitRefreshID = UUID(); gitDiffID = UUID()
        gitProjectRoot = nil; gitState = nil
        gitError = nil; gitLoading = false; gitDiffLoading = false
        gitDiff = nil; gitDiffTitle = ""
        selectedGitPaths = []; gitCommitMessage = ""
        gitAuthorName = ""; gitAuthorEmail = ""; gitBranchName = ""
    }

    // Git is refreshed on demand rather than spawning a Git process during
    // every PDF/comment poll. The root and generation checks reject responses
    // belonging to a project which has since been closed.
    func refreshGit() async throws {
        guard let root = state?.project?.root else { throw ReviewFailure(message: "先に原稿を開いてください。") }
        if let pending = gitRefreshTask, gitRefreshRoot == root {
            try await pending.value
            return
        }
        let generation = UUID(); gitRefreshID = generation
        gitLoading = true; gitRefreshRoot = root
        let pending = Task { @MainActor in try await self.fetchGitStatus(root: root, generation: generation) }
        gitRefreshTask = pending
        try await pending.value
    }

    private func fetchGitStatus(root: String, generation: UUID) async throws {
        defer {
            if gitRefreshID == generation {
                gitLoading = false; gitRefreshTask = nil; gitRefreshRoot = nil
            }
        }
        let next: ProjectGitStatus = try await request("/api/git")
        guard gitRefreshID == generation, state?.project?.root == root else { throw CancellationError() }
        let firstLoad = gitProjectRoot != root || gitState == nil
        let previousSnapshot = gitState?.snapshot
        gitState = next; gitProjectRoot = root
        let selectable = Set(next.changes.filter(\.selectable).map(\.path))
        selectedGitPaths.formIntersection(selectable)
        if firstLoad {
            gitAuthorName = next.author.name; gitAuthorEmail = next.author.email
        }
        if previousSnapshot != nil && previousSnapshot != next.snapshot {
            gitDiffID = UUID(); gitDiff = nil; gitDiffTitle = ""; gitDiffLoading = false
        }
    }

    func loadGitDiff(path: String? = nil, commit: String? = nil) async throws {
        guard let root = state?.project?.root, root == gitProjectRoot else { throw ReviewFailure(message: "Gitの状態を更新してください。") }
        let queryCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let query = path.map { "path=" + ($0.addingPercentEncoding(withAllowedCharacters: queryCharacters) ?? "") }
            ?? commit.map { "commit=" + ($0.addingPercentEncoding(withAllowedCharacters: queryCharacters) ?? "") }
        let endpoint = "/api/git/diff" + (query.map { "?" + $0 } ?? "")
        let generation = UUID(); gitDiffID = generation
        gitDiffLoading = true; gitDiff = nil
        gitDiffTitle = path ?? commit.map { "コミット " + String($0.prefix(8)) } ?? "変更内容"
        defer { if gitDiffID == generation { gitDiffLoading = false } }
        let difference: ProjectGitDiff = try await request(endpoint)
        guard gitDiffID == generation, state?.project?.root == root else { throw CancellationError() }
        gitDiff = difference
    }

    func initializeGit(name: String, email: String) async throws {
        try await mutateGit("/api/git/init", body: ["name": name, "email": email])
        if let author = gitState?.author { gitAuthorName = author.name; gitAuthorEmail = author.email }
    }

    func commitGit(message: String, paths: Set<String>) async throws {
        guard let snapshot = gitState?.snapshot else { throw ReviewFailure(message: "Gitの状態を更新してください。") }
        try await mutateGit("/api/git/commit", body: ["message": message, "paths": paths.sorted(), "snapshot": snapshot])
        gitCommitMessage = ""; selectedGitPaths = []
    }

    func createGitBranch(name: String, from commit: String? = nil) async throws {
        if let reason = gitBranchBlockedReason { throw ReviewFailure(message: reason) }
        guard let snapshot = gitState?.snapshot else { throw ReviewFailure(message: "Gitの状態を更新してください。") }
        var body: [String: Any] = ["name": name, "snapshot": snapshot]
        if let commit { body["from"] = commit }
        try await mutateGit("/api/git/branch", body: body)
        gitBranchName = ""
    }

    func switchGitBranch(to branch: String) async throws {
        if let reason = gitBranchBlockedReason { throw ReviewFailure(message: reason) }
        guard let snapshot = gitState?.snapshot else { throw ReviewFailure(message: "Gitの状態を更新してください。") }
        try await mutateGit("/api/git/switch", body: ["branch": branch, "snapshot": snapshot])
    }

    private func mutateGit(_ endpoint: String, body: [String: Any]) async throws {
        guard !busy, !showingTextEdit, !gitWorking, !gitLoading, let root = state?.project?.root, root == gitProjectRoot else {
            throw ReviewFailure(message: "現在の処理が完了し、Gitの状態を更新してから操作してください。")
        }
        requestInFlight = true; gitWorking = true; busy = true; gitError = nil
        gitRefreshID = UUID(); gitDiffID = UUID()
        gitDiff = nil; gitDiffTitle = ""; gitDiffLoading = false
        defer { requestInFlight = false; gitWorking = false; busy = state?.job?.status == "running" }
        do {
            let next: ReviewState = try await request(endpoint, method: "POST", body: body)
            guard state?.project?.root == root, next.project?.root == root else { throw CancellationError() }
            await apply(next)
            try await refreshGit()
        } catch {
            if state?.project?.root == root { try? await refreshGit() }
            throw error
        }
    }

    func performGitAction(_ action: @escaping @MainActor () async throws -> Void) {
        gitError = nil
        let root = state?.project?.root
        Task { @MainActor in
            do { try await action() }
            catch is CancellationError { }
            catch { if state?.project?.root == root { gitError = error.localizedDescription } }
        }
    }

    func openProjectExport() {
        guard !busy, !showingTextEdit, state?.project != nil, !showingProjectExport, !showingSource, !showingGit else { return }
        Task { @MainActor in
            do { try await prepareProjectExport() }
            catch { errorMessage = error.localizedDescription }
        }
    }

    // Kept separate from the save panel so native integration tests can exercise
    // exactly the same build/preview/export path without automating a file chooser.
    func prepareProjectExport() async throws {
        guard pendingTextEdits.isEmpty else {
            throw ReviewFailure(message: "PDF未反映の文章があります。PDFを更新してから原稿一式を書き出してください。")
        }
        guard !busy, !showingTextEdit, !showingExportSavePanel, !showingSource, !showingGit, let opened = state?.project else {
            throw ReviewFailure(message: "現在の処理が完了してから、原稿一式を書き出してください。")
        }
        requestInFlight = true; busy = true
        defer { requestInFlight = false; busy = state?.job?.status == "running" }
        projectExportError = nil
        let current: ReviewState = try await request("/api/state")
        await apply(current)
        guard pendingTextEdits.isEmpty else {
            throw ReviewFailure(message: "PDF未反映の文章があります。PDFを更新してから原稿一式を書き出してください。")
        }
        guard current.project?.root == opened.root, current.project?.mainFile == opened.mainFile else {
            throw ReviewFailure(message: "開いている原稿が変わりました。もう一度書き出してください。")
        }
        if current.project?.pdfUrl == nil || current.project?.pdfStale == true {
            statusMessage = "書き出し用のPDFを更新しています…"
            let started = try await transact("/api/build")
            guard let jobID = started.job?.id else { throw ReviewFailure(message: "PDFの生成を開始できませんでした。") }
            let deadline = Date().addingTimeInterval(330)
            while true {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 350_000_000)
                let next: ReviewState = try await request("/api/state")
                await apply(next)
                guard next.project?.root == opened.root, next.project?.mainFile == opened.mainFile,
                      next.job?.id == jobID else {
                    throw ReviewFailure(message: "開いている原稿が変わりました。もう一度書き出してください。")
                }
                if next.job?.status != "running" {
                    guard next.job?.status == "completed", next.project?.pdfUrl != nil,
                          next.project?.pdfStale == false else {
                        throw ReviewFailure(message: next.job?.error ?? "PDFを更新できませんでした。原稿を確認してから書き出してください。")
                    }
                    break
                }
                guard Date() < deadline else { throw ReviewFailure(message: "PDFの更新に時間がかかっています。処理の完了後にもう一度書き出してください。") }
            }
        } else if current.job?.status == "running" {
            throw ReviewFailure(message: "現在の処理が完了してから、原稿一式を書き出してください。")
        }
        statusMessage = "共有するファイルを確認しています…"
        let preview: ProjectExportPreview = try await request("/api/export/prepare", method: "POST", body: [:])
        guard state?.project?.root == opened.root, state?.project?.mainFile == preview.mainFile,
              state?.project?.pdfBuildId == preview.buildId else {
            throw ReviewFailure(message: "原稿またはPDFが変わりました。もう一度書き出してください。")
        }
        exportProjectRoot = opened.root
        projectExport = preview
        selectedExportFiles = Set(preview.files.filter { $0.selected || $0.required }.map(\.path))
        showingProjectExport = true
        statusMessage = "ZIPに含めるファイルを確認してください"
    }

    func closeProjectExport() {
        showingProjectExport = false
        projectExport = nil
        selectedExportFiles = []
        projectExportError = nil
        exportProjectRoot = nil
    }

    func saveProjectExportPanel() {
        guard !busy, !showingExportSavePanel, let preview = projectExport else { return }
        let previewID = preview.id
        let panel = NSSavePanel()
        panel.title = "原稿一式をZIPに書き出す"
        panel.prompt = "書き出す"
        panel.message = "PDF・選択した原稿・組版手順をまとめて保存します。"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = preview.suggestedFilename
        panel.directoryURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        showingExportSavePanel = true
        panel.begin { [weak self] response in
            Task { @MainActor in
                guard let self else { return }
                self.showingExportSavePanel = false
                guard response == .OK, let url = panel.url else { return }
                guard self.projectExport?.id == previewID else {
                    self.errorMessage = "開いている原稿が変わりました。もう一度書き出してください。"
                    return
                }
                do { try await self.saveProjectExport(to: url) }
                catch {
                    if self.showingProjectExport { self.projectExportError = error.localizedDescription }
                    else { self.errorMessage = error.localizedDescription }
                }
            }
        }
    }

    func saveProjectExport(to destination: URL) async throws {
        guard !busy, let preview = projectExport, let root = exportProjectRoot,
              state?.project?.root == root, state?.project?.mainFile == preview.mainFile,
              state?.project?.pdfBuildId == preview.buildId, state?.project?.pdfStale == false else {
            throw ReviewFailure(message: "原稿またはPDFが変わりました。一度閉じて、もう一度書き出してください。")
        }
        guard destination.isFileURL, destination.pathExtension.lowercased() == "zip" else {
            throw ReviewFailure(message: "保存先は.zipファイルを指定してください。")
        }
        let chosen = selectedExportFiles
        guard preview.files.filter({ $0.required }).allSatisfy({ chosen.contains($0.path) }),
              chosen.isSubset(of: Set(preview.files.map(\.path))) else {
            throw ReviewFailure(message: "メイン原稿を含む、一覧内のファイルを選択してください。")
        }
        guard let baseURL, let url = URL(string: "/api/export", relativeTo: baseURL) else {
            throw ReviewFailure(message: "文書処理サービスへ接続できません。")
        }
        requestInFlight = true; busy = true; projectExportError = nil
        defer { requestInFlight = false; busy = state?.job?.status == "running" }
        statusMessage = "原稿一式をZIPにまとめています…"
        let actionID = UUID().uuidString
        var exported = false
        DiagnosticsStore.shared.record("request.started", fields: ["operation": "export.create", "action_id": actionID])
        defer { DiagnosticsStore.shared.record(exported ? "request.completed" : "request.failed", fields: ["operation": "export.create", "action_id": actionID]) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"; request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(actionID, forHTTPHeaderField: "X-LaTeX-Review-Action-ID")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["id": preview.id, "files": chosen.sorted()])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw ReviewFailure(message: "書き出し結果を読み取れませんでした。") }
        guard (200..<300).contains(response.statusCode) else {
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw ReviewFailure(message: detail ?? "ZIPの作成に失敗しました（\(response.statusCode)）。")
        }
        guard response.mimeType == "application/zip", data.count >= 4,
              data.prefix(4) == Data([0x50, 0x4b, 0x03, 0x04]) else {
            throw ReviewFailure(message: "ZIP形式の書き出し結果を受信できませんでした。")
        }
        try Task.checkCancellation()
        try data.write(to: destination, options: .atomic)
        exported = true
        lastExportedURL = destination
        closeProjectExport()
        statusMessage = "原稿一式を書き出しました：\(destination.lastPathComponent)"
    }

    func isStale(_ comment: ReviewComment) -> Bool {
        comment.anchor.kind != "document" && (comment.stale == true || !canReviewPDF || comment.anchor.buildId != state?.project?.pdfBuildId)
    }

    // Stale geometry prevents locating an annotation, but the server can still
    // revise from its saved quote/image. Older backends keep their prior rules.
    func canReviseComment(_ comment: ReviewComment) -> Bool {
        !["resolved", "running"].contains(comment.status) && (comment.canRevise ?? !isStale(comment))
    }

    var selectedDispatchCommentIDs: Set<String> {
        Set((state?.comments ?? []).filter { selectedCommentIDs.contains($0.id) && canReviseComment($0) }.map(\.id))
    }

    var canDispatchComments: Bool {
        !busy && state?.job?.status != "running" && !showingTextEdit && !textEditSaving
            && !showingSource && !showingGit && !showingProjectExport && !hasCommentDraft && !isReviewingComment
            && !selectedDispatchCommentIDs.isEmpty
    }

    func reconcileSelectedComments() {
        selectedCommentIDs.formIntersection(Set((state?.comments ?? []).filter { canReviseComment($0) }.map(\.id)))
    }

    var isReviewingComment: Bool { reviewingCommentID != nil }

    var reviewedComment: ReviewComment? {
        guard let id = reviewingCommentID else { return nil }
        return state?.comments.first { $0.id == id }
    }

    var reviewCount: Int { commentReviewIDs.count }
    var pendingReviewCount: Int { state?.comments.filter { $0.status == "review" }.count ?? 0 }
    var reviewPositionText: String {
        guard let id = reviewingCommentID, let index = commentReviewIDs.firstIndex(of: id) else { return "" }
        return "\(index + 1) / \(reviewCount)"
    }

    var canOpenCommentReview: Bool {
        state?.project != nil && !busy && state?.job?.status != "running" && !commentReviewSaving
            && !hasCommentDraft && !showingTextEdit && !textEditLoading && !textEditSaving
            && !showingSource && !showingGit && !showingProjectExport
    }

    var canMoveReviewPrevious: Bool {
        canOpenCommentReview && reviewingCommentID != commentReviewIDs.first && reviewedComment != nil
    }

    var canMoveReviewNext: Bool {
        canOpenCommentReview && reviewingCommentID != commentReviewIDs.last && reviewedComment != nil
    }

    var canConfirmReviewedComment: Bool {
        canOpenCommentReview && reviewedComment?.status == "review"
            && commentReviewContext?.matches(state?.project) == true && commentReviewConnection == connectionID
    }

    func startCommentReview(_ comment: ReviewComment) {
        guard canOpenCommentReview, state?.comments.contains(where: { $0.id == comment.id }) == true else { return }
        startCommentReview(ids: state?.comments.map(\.id) ?? [], selected: comment.id)
    }

    func startPendingReview() {
        guard canOpenCommentReview else { return }
        let ids = state?.comments.filter { $0.status == "review" }.map(\.id) ?? []
        guard let first = ids.first else { return }
        startCommentReview(ids: ids, selected: first)
    }

    private func startCommentReview(ids: [String], selected: String) {
        commentReviewGeneration = UUID()
        commentReviewContext = CommentReviewContext(state?.project)
        commentReviewConnection = connectionID
        commentReviewIDs = ids
        reviewingCommentID = selected
        commentReviewError = nil
        showingCommentInspector = true
        pdfSelectionGeneration = UUID()
    }

    func moveCommentReview(_ delta: Int) {
        guard (delta == -1 && canMoveReviewPrevious) || (delta == 1 && canMoveReviewNext),
              let id = reviewingCommentID, let index = commentReviewIDs.firstIndex(of: id) else { return }
        reviewingCommentID = commentReviewIDs[index + delta]
        commentReviewError = nil
    }

    func closeCommentReview() {
        guard !commentReviewSaving else { return }
        resetCommentReview()
    }

    private func resetCommentReview() {
        commentReviewGeneration = UUID()
        reviewingCommentID = nil; commentReviewIDs = []
        commentReviewContext = nil; commentReviewConnection = nil; commentReviewError = nil
    }

    // Polling may update results or remove comments; the original order remains
    // stable and newly arriving comments do not silently join an active queue.
    func reconcileCommentReview() {
        guard let id = reviewingCommentID else { return }
        guard commentReviewContext?.matches(state?.project) == true, commentReviewConnection == connectionID else {
            resetCommentReview(); return
        }
        let previousIndex = commentReviewIDs.firstIndex(of: id) ?? 0
        let currentIDs = Set(state?.comments.map(\.id) ?? [])
        let remaining = commentReviewIDs.filter { currentIDs.contains($0) }
        guard !remaining.isEmpty else { resetCommentReview(); return }
        if remaining != commentReviewIDs { commentReviewIDs = remaining }
        if !remaining.contains(id) {
            reviewingCommentID = remaining[min(previousIndex, remaining.count - 1)]
            commentReviewError = nil
        }
    }

    func confirmCommentReview() {
        Task { @MainActor in
            do { try await confirmReviewedAndAdvance() }
            catch { /* The async method retains the queue and reports its own failure. */ }
        }
    }

    func confirmReviewedAndAdvance() async throws {
        guard canConfirmReviewedComment, let id = reviewingCommentID, let context = commentReviewContext else {
            throw ReviewFailure(message: "Codexの修正結果が確認待ちのコメントだけを確認済みにできます。")
        }
        let generation = commentReviewGeneration, connection = connectionID
        commentReviewSaving = true; commentReviewError = nil; requestInFlight = true; busy = true
        commentReviewStateRevision = UUID()
        defer {
            commentReviewStateRevision = UUID()
            commentReviewSaving = false; requestInFlight = false; busy = state?.job?.status == "running"
        }
        do {
            recordAction("comment.resolve")
            let next: ReviewState = try await request("/api/comments/\(id)", method: "PATCH", body: ["status": "resolved"])
            guard generation == commentReviewGeneration, connection == connectionID, reviewingCommentID == id,
                  context.matches(state?.project) else { throw CancellationError() }
            guard context.matches(next.project) else { resetCommentReview(); throw CancellationError() }
            guard next.comments.contains(where: { $0.id == id && $0.status == "resolved" }) else {
                throw ReviewFailure(message: "確認済みへの変更を確認できませんでした。もう一度お試しください。")
            }
            await apply(next)
            guard generation == commentReviewGeneration, connection == connectionID else { throw CancellationError() }
            advanceConfirmedComment(id)
        } catch {
            if generation == commentReviewGeneration { commentReviewError = error.localizedDescription }
            throw error
        }
    }

    func advanceConfirmedComment(_ id: String) {
        guard reviewingCommentID == id, reviewedComment?.status == "resolved",
              commentReviewContext?.matches(state?.project) == true,
              let index = commentReviewIDs.firstIndex(of: id) else { return }
        let orderedIDs = Array(commentReviewIDs.dropFirst(index + 1)) + Array(commentReviewIDs.prefix(index))
        let pendingIDs = Set(state?.comments.filter { $0.status == "review" }.map(\.id) ?? [])
        if let next = orderedIDs.first(where: { pendingIDs.contains($0) }) {
            reviewingCommentID = next
            commentReviewError = nil
        } else {
            resetCommentReview()
            statusMessage = "この一覧の確認が完了しました"
        }
    }

    var canReviewPDF: Bool {
        guard let project = state?.project else { return false }
        return project.pdfReviewReady ?? !project.pdfStale
    }

    var canSelectPDFRegion: Bool {
        selectionMode == .region && currentPDFIsLoaded && canReviewPDF
            && !busy && state?.job?.status != "running" && !showingTextEdit && !textEditSaving
            && !showingSource && !showingGit && !showingProjectExport && !isReviewingComment
    }

    func sourceMappingIsDeferred(for anchor: ReviewAnchor) -> Bool {
        canReviewPDF && !pendingTextEdits.isEmpty && anchor.buildId == state?.project?.pdfBuildId
    }

    var draftSourceNotice: String? {
        guard let anchor = draftAnchor,
              draftSourceDeferred || sourceMappingIsDeferred(for: anchor) else { return nil }
        return sourceMappingNotice(for: anchor)
    }

    func sourceMappingNotice(for anchor: ReviewAnchor) -> String {
        anchor.kind == "document"
            ? "文書全体へのコメントとして保存します。Codexは保存済みの最新原稿を修正します。"
            : "コメントと引用・範囲画像を保存します。PDFの更新や位置の選び直しをせずに、Codexへ依頼できます。"
    }

    func sourceForComment(_ comment: ReviewComment) -> SourceCandidate? {
        guard canReviewPDF, pendingTextEdits.isEmpty, !isStale(comment) else { return nil }
        return comment.source
    }

    var hasCommentDraft: Bool {
        draftAnchor != nil || !draftText.isEmpty || editingCommentID != nil || reanchoringComment != nil
    }

    var textEditingNeedsPDFUpdate: Bool {
        state?.project != nil && state?.project?.textEditReady != true
    }

    var pendingTextEdits: [TextEditPending] { state?.textEditPending ?? [] }

    var pendingTextEditsAreHistorical: Bool {
        !pendingTextEdits.isEmpty && state?.project?.textEditReady != true
    }

    var currentPDFIsLoaded: Bool {
        guard let project = state?.project, let route = project.pdfUrl, pdfDocument != nil else { return false }
        return loadedPDFKey == project.root + "|" + (project.pdfBuildId ?? route)
    }

    var canSelectPDFText: Bool {
        currentPDFIsLoaded && canPrepareTextEdit
    }

    var canPrepareTextEdit: Bool {
        selectionMode == .text && state?.project?.textEditReady == true
            && !busy && state?.job?.status != "running" && !showingTextEdit && !textEditSaving
            && !showingSource && !showingGit && !showingProjectExport && !hasCommentDraft && !isReviewingComment
    }

    func selectPDFMode(_ mode: PDFReviewSelectionMode) {
        guard !busy, !showingTextEdit, !textEditSaving, !isReviewingComment, !showingSource, !showingGit, !showingProjectExport,
              state?.project != nil else { return }
        if mode == .text, hasCommentDraft {
            errorMessage = "入力中のコメントを保存するか、コメントの入力を閉じてから「文章を修正」に切り替えてください。"
            return
        }
        selectionMode = mode
        if mode == .text, textEditingNeedsPDFUpdate {
            statusMessage = "文章を修正するには「PDFを更新」を押してください"
        } else {
            statusMessage = mode == .text ? "修正する文章をドラッグして文字選択してください"
                : canReviewPDF ? "文章や図表を囲んでコメントできます" : "コメントするには「PDFを更新」を押してください"
        }
    }

    func handlePDFSelection(anchor: ReviewAnchor, imageData: String? = nil) {
        guard currentPDFIsLoaded, !busy, !showingTextEdit, !textEditSaving, !isReviewingComment,
              anchor.buildId == state?.project?.pdfBuildId else { return }
        switch selectionMode {
        case .region:
            guard canSelectPDFRegion, anchor.kind == "region" else { return }
            beginDraft(anchor: anchor, imageData: imageData)
        case .text:
            guard canSelectPDFText, anchor.kind == "text" else { return }
            openTextEdit(anchor: anchor)
        }
    }

    func documentComment() {
        guard !busy, !showingTextEdit, !textEditSaving, !isReviewingComment else { return }
        selectionMode = .region
        beginDraft(anchor: ReviewAnchor(kind: "document", buildId: state?.project?.pdfBuildId))
    }

    func beginDraft(anchor: ReviewAnchor, imageData: String? = nil) {
        guard !busy, !showingTextEdit, !textEditSaving, !isReviewingComment, !showingSource, !showingGit, !showingProjectExport,
              selectionMode == .region, state?.project != nil else { return }
        showingCommentInspector = true
        recordAction(anchor.kind == "document" ? "comment.document" : "comment.add")
        if anchor.kind != "document", !canReviewPDF || anchor.buildId != state?.project?.pdfBuildId {
            errorMessage = "先にPDFを更新してから対象を選んでください。"; return
        }
        if draftAnchor != nil, (!draftText.isEmpty || editingCommentID != nil), reanchoringComment == nil {
            statusMessage = "入力中のコメントを保存するか閉じてから、次の箇所を選んでください。"; return
        }
        if let existing = reanchoringComment { editingCommentID = existing.id; draftText = existing.text }
        else { editingCommentID = nil; draftText = "" }
        reanchoringComment = nil
        draftAnchor = anchor; draftImageData = imageData; draftSource = nil; draftChangedAnchor = true
        draftSourceDeferred = sourceMappingIsDeferred(for: anchor)
        draftGeneration = UUID()
        guard let context = draftSourceRequestContext() else { return }
        Task { @MainActor in
            do {
                let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(anchor))
                let source: SourceCandidate? = try await request("/api/anchor", method: "POST", body: ["anchor": object])
                receiveDraftSource(source, context: context)
            } catch {
                if acceptsDraftSourceResponse(context) {
                    statusMessage = sourceMappingIsDeferred(for: anchor)
                        ? "コメントは表示中のPDFに保存できます。原稿との対応付けはPDF更新後に行います。"
                        : "原稿の候補を特定できません。章名や対象を指示に添えてください。"
                }
            }
        }
    }

    func draftSourceRequestContext() -> DraftSourceRequestContext? {
        guard let project = state?.project, let anchor = draftAnchor else { return nil }
        return DraftSourceRequestContext(generation: draftGeneration, connection: connectionID,
            root: project.root, mainFile: project.mainFile, engine: project.engine,
            buildID: project.pdfBuildId, revision: project.textEditRevision, reviewReady: canReviewPDF, anchor: anchor)
    }

    func acceptsDraftSourceResponse(_ context: DraftSourceRequestContext) -> Bool {
        guard draftGeneration == context.generation, connectionID == context.connection,
              draftAnchor == context.anchor, let project = state?.project,
              project.root == context.root, project.mainFile == context.mainFile, project.engine == context.engine,
              project.pdfBuildId == context.buildID, project.textEditRevision == context.revision,
              canReviewPDF == context.reviewReady else { return false }
        return context.anchor.kind == "document" || (canReviewPDF && context.anchor.buildId == project.pdfBuildId)
    }

    @discardableResult
    func receiveDraftSource(_ source: SourceCandidate?, context: DraftSourceRequestContext) -> Bool {
        guard acceptsDraftSourceResponse(context) else { return false }
        draftSourceDeferred = source == nil || sourceMappingIsDeferred(for: context.anchor)
        draftSource = draftSourceDeferred ? nil : source
        return true
    }

    func edit(_ comment: ReviewComment) {
        guard !busy, !showingTextEdit, !isReviewingComment else { return }
        selectionMode = .region
        showingCommentInspector = true
        recordAction("comment.edit")
        closeDraft(); draftAnchor = comment.anchor; draftText = comment.text; editingCommentID = comment.id
        draftSource = sourceForComment(comment); draftSourceDeferred = sourceMappingIsDeferred(for: comment.anchor); draftChangedAnchor = false
    }
    func reanchor(_ comment: ReviewComment) {
        guard !busy, !showingTextEdit, !isReviewingComment else { return }
        selectionMode = .region
        showingCommentInspector = true
        recordAction("comment.reanchor")
        closeDraft(); reanchoringComment = comment; statusMessage = "最新のPDFで、このコメントの対象を選び直してください。"
    }
    func closeDraft() {
        guard !showingTextEdit else { return }
        clearDraft()
    }
    private func clearDraft() {
        draftGeneration = UUID(); draftAnchor = nil; draftText = ""; draftImageData = nil; draftSource = nil; draftSourceDeferred = false; editingCommentID = nil; reanchoringComment = nil; draftChangedAnchor = false
    }

    var textEditSelectedText: String { textEditContext?.anchor.quote ?? "" }

    var hasUnsavedTextEdit: Bool {
        guard let original = textEditPreparation?.original else { return false }
        return textEditReplacement != original
    }

    var canApplyTextEdit: Bool {
        showingTextEdit && !textEditLoading && !textEditSaving && !busy
            && textEditPreparation?.supported == true && textEditPreparation?.id != nil
            && textEditContext?.matches(state?.project) == true
            && !textEditReplacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && hasUnsavedTextEdit
    }

    var canUndoTextEdit: Bool {
        state?.textEditUndo != nil && !busy && !showingTextEdit && !textEditSaving
            && !showingSource && !showingGit && !showingProjectExport && !isReviewingComment
            && draftText.isEmpty && editingCommentID == nil && reanchoringComment == nil
    }

    private func openTextEdit(anchor: ReviewAnchor) {
        guard canPrepareTextEdit else { return }
        let generation = pdfSelectionGeneration
        textEditTask = Task { @MainActor in
            guard generation == pdfSelectionGeneration, canSelectPDFText else { return }
            do { try await prepareTextEdit(anchor: anchor) }
            catch { /* The async method only reports errors for its own generation. */ }
        }
    }

    var canReeditPendingText: Bool {
        currentPDFIsLoaded && state?.project?.textEditReady == true && !busy && !showingTextEdit && !textEditSaving
            && !showingSource && !showingGit && !showingProjectExport && !hasCommentDraft && !isReviewingComment
    }

    func reeditPendingText(_ pending: TextEditPending) {
        guard canReeditPendingText, pendingTextEdits.contains(where: { $0.id == pending.id }) else {
            errorMessage = hasCommentDraft ? "入力中のコメントを保存するか閉じてから、文章を再編集してください。" : "原稿の状態が変わりました。PDFを更新してから文章を選び直してください。"
            return
        }
        selectionMode = .text
        let generation = pdfSelectionGeneration
        textEditTask = Task { @MainActor in
            guard generation == pdfSelectionGeneration, canReeditPendingText else { return }
            do { try await preparePendingTextEdit(id: pending.id) }
            catch { /* Preparation reports errors without losing the input. */ }
        }
    }

    func prepareTextEdit(anchor: ReviewAnchor) async throws {
        try await prepareTextEdit(anchor: anchor, pendingID: nil)
    }

    func preparePendingTextEdit(id: String) async throws {
        guard let pending = pendingTextEdits.first(where: { $0.id == id }) else {
            throw ReviewFailure(message: "保存した修正の状態が変わりました。一覧を確認して選び直してください。")
        }
        try await prepareTextEdit(anchor: pending.anchor, pendingID: id)
    }

    private func prepareTextEdit(anchor: ReviewAnchor, pendingID: String?) async throws {
        guard canPrepareTextEdit, let project = state?.project,
              pendingID != nil || (anchor.kind == "text" && anchor.buildId == project.pdfBuildId && !anchor.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) else {
            throw ReviewFailure(message: "「文章を修正」に切り替え、最新のPDFで修正する文章を文字選択してください。入力中のコメントは先に保存するか閉じてください。")
        }
        let context = TextEditContext(root: project.root, mainFile: project.mainFile, engine: project.engine,
                                      buildID: project.pdfBuildId, revision: project.textEditRevision, anchor: anchor)
        let generation = UUID(); textEditGeneration = generation; textEditContext = context
        showingTextEdit = true; textEditLoading = true; textEditPreparation = nil; textEditReplacement = ""
        textEditError = nil; textEditDiscardConfirmation = false
        // Preparing is read-only. Keep the request local to this sheet so closing
        // it can invalidate a slow response without locking the whole document.
        defer { if textEditGeneration == generation { textEditLoading = false } }
        do {
            let body: [String: Any]
            if let pendingID { body = ["pendingId": pendingID] }
            else { body = ["anchor": try JSONSerialization.jsonObject(with: JSONEncoder().encode(anchor))] }
            let prepared: TextEditPreparation = try await request("/api/text-edits/prepare", method: "POST", body: body)
            guard showingTextEdit, textEditGeneration == generation, context.matches(state?.project),
                  selectionMode == .text, !hasCommentDraft else { throw CancellationError() }
            textEditPreparation = prepared
            if prepared.supported {
                guard prepared.id != nil, let original = prepared.original else {
                    throw ReviewFailure(message: "編集対象を読み取れませんでした。画面を閉じて文章を選び直してください。")
                }
                textEditReplacement = original
            }
        } catch {
            if showingTextEdit, textEditGeneration == generation { textEditError = error.localizedDescription }
            throw error
        }
    }

    func saveTextEdit() {
        guard canApplyTextEdit else { return }
        textEditTask = Task { @MainActor in
            do { try await applyTextEdit() }
            catch { /* The async method retains the input and reports the error. */ }
        }
    }

    func applyTextEdit() async throws {
        guard canApplyTextEdit, let context = textEditContext, let id = textEditPreparation?.id else {
            throw ReviewFailure(message: "変更後の文章を入力してください。原稿やPDFが変わった場合は、対象を選び直してください。")
        }
        let generation = textEditGeneration
        let replacement = textEditReplacement
        textEditSaving = true; requestInFlight = true; busy = true; textEditError = nil
        textEditStateRevision = UUID()
        defer {
            textEditSaving = false; requestInFlight = false; busy = state?.job?.status == "running"
        }
        do {
            let next: ReviewState = try await request("/api/text-edits/apply", method: "POST", body: ["id": id, "replacement": replacement])
            guard showingTextEdit, textEditGeneration == generation, context.matches(state?.project),
                  next.project?.root == context.root, next.project?.mainFile == context.mainFile,
                  next.project?.engine == context.engine else { throw CancellationError() }
            await apply(next)
            resetTextEdit()
            if !pendingTextEdits.isEmpty { showingCommentInspector = true }
        } catch {
            if showingTextEdit, textEditGeneration == generation {
                textEditError = error.localizedDescription
            }
            throw error
        }
    }

    func restoreTextEdit() {
        guard canUndoTextEdit else { return }
        Task { @MainActor in
            do { try await undoTextEdit() }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func undoTextEdit() async throws {
        guard canUndoTextEdit, let undo = state?.textEditUndo, let project = state?.project else {
            throw ReviewFailure(message: "文章を元に戻す前に、処理の完了を待ち、入力中のコメントを保存してください。")
        }
        textEditSaving = true; requestInFlight = true; busy = true
        textEditStateRevision = UUID()
        defer { textEditSaving = false; requestInFlight = false; busy = state?.job?.status == "running" }
        let next: ReviewState = try await request("/api/text-edits/undo", method: "POST", body: ["id": undo.id])
        guard state?.project?.root == project.root, state?.project?.mainFile == project.mainFile,
              state?.project?.engine == project.engine, state?.project?.textEditRevision == project.textEditRevision,
              state?.textEditUndo?.id == undo.id,
              next.project?.root == project.root, next.project?.mainFile == project.mainFile else { throw CancellationError() }
        await apply(next)
    }

    func requestCloseTextEdit() {
        guard !textEditSaving else { return }
        if hasUnsavedTextEdit { textEditDiscardConfirmation = true }
        else { resetTextEdit() }
    }

    func preventTerminationForTextEdit() -> Bool {
        if textEditSaving {
            if showingTextEdit { textEditError = "原稿を保存しています。完了してから終了してください。" }
            else { errorMessage = "原稿を保存しています。完了してから終了してください。" }
            return true
        }
        guard showingTextEdit, hasUnsavedTextEdit else { return false }
        textEditDiscardConfirmation = true
        textEditError = "未保存の文章があります。保存するか、変更を破棄してから終了してください。"
        return true
    }

    func discardTextEdit() {
        guard !textEditSaving else { return }
        resetTextEdit()
    }

    private func resetTextEdit() {
        textEditGeneration = UUID(); textEditTask?.cancel(); textEditTask = nil
        showingTextEdit = false; textEditLoading = false; textEditPreparation = nil
        textEditReplacement = ""; textEditError = nil; textEditDiscardConfirmation = false; textEditContext = nil
    }
    func saveComment() {
        guard let anchor = draftAnchor, !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        var body: [String: Any] = ["text": draftText]
        if editingCommentID == nil || draftChangedAnchor {
            guard let object = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(anchor)) else { return }
            body["anchor"] = object
            if let image = draftImageData { body["imageData"] = image }
        }
        let editID = editingCommentID, previous = Set(state?.comments.map(\.id) ?? [])
        run(operation: "comment.save") {
            let next = try await self.transact(editID.map { "/api/comments/\($0)" } ?? "/api/comments", body: body, method: editID == nil ? "POST" : "PATCH")
            if let added = next.comments.first(where: { editID == $0.id || !previous.contains($0.id) }) { self.selectedCommentIDs.insert(added.id) }
            self.closeDraft()
        }
    }
    func resolve(_ comment: ReviewComment) { run(operation: "comment.resolve") { _ = try await self.transact("/api/comments/\(comment.id)", body: ["status": "resolved"], method: "PATCH") } }
    func reopen(_ comment: ReviewComment) { run(operation: "comment.edit") { _ = try await self.transact("/api/comments/\(comment.id)", body: ["status": "open"], method: "PATCH") } }
    func delete(_ comment: ReviewComment) { run(operation: "comment.delete") { _ = try await self.transact("/api/comments/\(comment.id)", method: "DELETE") } }
    func dismissError() { errorMessage = nil }
    func showSource(_ comment: ReviewComment) { if let source = sourceForComment(comment) { showSource(file: source.file, line: source.line) } }
    func showSource(_ source: SourceCandidate) { showSource(file: source.file, line: source.line) }
    func showSource(file: String, line: Int = 1) {
        guard !showingTextEdit else { return }
        struct SourceResponse: Decodable { var file: String; var content: String }
        let root = state?.project?.root
        Task { @MainActor in
            do {
                let encoded = file.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? file
                let response: SourceResponse = try await request("/api/source?file=\(encoded)")
                guard !showingTextEdit, state?.project?.root == root else { return }
                sourceTitle = "\(response.file):\(line)"; sourceText = response.content; showingSource = true
            } catch { errorMessage = error.localizedDescription }
        }
    }
}
