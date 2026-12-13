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
}

struct ReviewProject: Codable {
    var root: String
    var mainFile: String
    var engine: String
    var pdfUrl: String?
    var pdfBuildId: String?
    var pdfStale: Bool
    var files: [String]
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
    @Published var editingCommentID: String?
    @Published var reanchoringComment: ReviewComment?
    @Published var statusMessage = "文書処理サービスを起動しています…"
    @Published var errorMessage: String?
    @Published var busy = false
    @Published var showingPageNavigator = false
    @Published var showingCommentInspector = true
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
            else if state?.project != nil, state?.project?.pdfUrl == nil { _ = try await transact("/api/build") }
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
        let next: ReviewState = try await request(endpoint, method: method, body: body)
        await apply(next)
        return next
    }

    func refresh() async throws {
        guard !polling else { return }
        polling = true; defer { polling = false }
        let next: ReviewState = try await request("/api/state")
        await apply(next)
    }

    private func apply(_ next: ReviewState) async {
        let changedProject = state?.project?.root != next.project?.root
        let finishedJob = state?.job?.status == "running" && next.job?.status != "running"
        state = next
        compiler = next.project?.engine ?? "auto"
        busy = requestInFlight || next.job?.status == "running"
        let eligible = Set(next.comments.filter { !["resolved", "running"].contains($0.status) && !isStale($0) }.map(\.id))
        selectedCommentIDs.formIntersection(eligible)
        if changedProject {
            closeDraft(); selectedCommentIDs.removeAll()
            closeProjectExport()
            resetGit()
        }
        if let job = next.job { statusMessage = job.phase }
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
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.title = "LaTeX原稿を開く"; panel.message = "メインの.texファイル、または原稿フォルダを選んでください。"
        panel.prompt = "原稿を開く"; panel.canChooseDirectories = true; panel.canChooseFiles = true; panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "tex") ?? .plainText]
        if let root = state?.project?.root { panel.directoryURL = URL(fileURLWithPath: root) }
        panel.begin { [weak self] response in if response == .OK, let url = panel.url { Task { @MainActor in self?.openProjectURL(url) } } }
    }

    func openProjectURL(_ url: URL) {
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
            if opened.project?.pdfUrl == nil || opened.project?.pdfStale == true { _ = try await self.transact("/api/build") }
        }
    }

    func openDemo() { if let path = state?.environment.demoRoot { openProjectURL(URL(fileURLWithPath: path, isDirectory: true)) } }
    func build() { run(operation: "build.start") { _ = try await self.transact("/api/build") } }
    func changeCompiler(_ engine: String) {
        guard let project = state?.project else { return }
        run(operation: "project.configure") { _ = try await self.transact("/api/project", body: ["root": project.root, "mainFile": project.mainFile, "engine": engine]) }
    }
    func revise() {
        let ids = Array(selectedCommentIDs)
        guard !ids.isEmpty else { return }
        run(operation: "codex.revise") { _ = try await self.transact("/api/revise", body: ["commentIds": ids]) }
    }
    func cancelJob() { run(operation: "job.cancel", allowBusy: true) { _ = try await self.transact("/api/jobs/cancel") } }

    var gitBranchBlockedReason: String? {
        if draftAnchor != nil || reanchoringComment != nil || !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "入力中のコメントを保存するか閉じてから、ブランチを作成・切り替えてください。"
        }
        if gitState?.conflicts == true { return "競合が残っています。原稿の競合を解決してから操作してください。" }
        if gitState?.clean == false { return "変更をコミットしてから、ブランチを作成・切り替えてください。" }
        return nil
    }

    func openGitPanel() {
        guard state?.project != nil, !showingSource, !showingProjectExport, !showingGit else { return }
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
        guard !busy, !gitWorking, !gitLoading, let root = state?.project?.root, root == gitProjectRoot else {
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
        guard !busy, state?.project != nil, !showingProjectExport, !showingSource, !showingGit else { return }
        Task { @MainActor in
            do { try await prepareProjectExport() }
            catch { errorMessage = error.localizedDescription }
        }
    }

    // Kept separate from the save panel so native integration tests can exercise
    // exactly the same build/preview/export path without automating a file chooser.
    func prepareProjectExport() async throws {
        guard !busy, !showingExportSavePanel, !showingSource, !showingGit, let opened = state?.project else {
            throw ReviewFailure(message: "現在の処理が完了してから、原稿一式を書き出してください。")
        }
        requestInFlight = true; busy = true
        defer { requestInFlight = false; busy = state?.job?.status == "running" }
        projectExportError = nil
        let current: ReviewState = try await request("/api/state")
        await apply(current)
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
        comment.anchor.kind != "document" && (comment.stale == true || state?.project?.pdfStale == true || comment.anchor.buildId != state?.project?.pdfBuildId)
    }

    func documentComment() { beginDraft(anchor: ReviewAnchor(kind: "document", buildId: state?.project?.pdfBuildId)) }

    func beginDraft(anchor: ReviewAnchor, imageData: String? = nil) {
        guard !busy, state?.project != nil else { return }
        showingCommentInspector = true
        recordAction(anchor.kind == "document" ? "comment.document" : "comment.add")
        if anchor.kind != "document", state?.project?.pdfStale == true { errorMessage = "先にPDFを更新してから対象を選んでください。"; return }
        if draftAnchor != nil, !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, reanchoringComment == nil {
            statusMessage = "入力中のコメントを保存するか閉じてから、次の箇所を選んでください。"; return
        }
        if let existing = reanchoringComment { editingCommentID = existing.id; draftText = existing.text }
        else { editingCommentID = nil; draftText = "" }
        reanchoringComment = nil
        draftAnchor = anchor; draftImageData = imageData; draftSource = nil; draftChangedAnchor = true
        let generation = UUID(); draftGeneration = generation
        Task { @MainActor in
            do {
                let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(anchor))
                let source: SourceCandidate = try await request("/api/anchor", method: "POST", body: ["anchor": object])
                if draftGeneration == generation,
                   anchor.kind == "document" || (state?.project?.pdfBuildId == anchor.buildId && state?.project?.pdfStale == false) {
                    draftSource = source
                }
            } catch { if draftGeneration == generation { statusMessage = "原稿の候補を特定できません。章名や対象を指示に添えてください。" } }
        }
    }

    func edit(_ comment: ReviewComment) {
        guard !busy else { return }
        showingCommentInspector = true
        recordAction("comment.edit")
        closeDraft(); draftAnchor = comment.anchor; draftText = comment.text; editingCommentID = comment.id; draftSource = comment.source; draftChangedAnchor = false
    }
    func reanchor(_ comment: ReviewComment) {
        guard !busy else { return }
        showingCommentInspector = true
        recordAction("comment.reanchor")
        closeDraft(); reanchoringComment = comment; statusMessage = "最新のPDFで、このコメントの対象を選び直してください。"
    }
    func closeDraft() {
        draftGeneration = UUID(); draftAnchor = nil; draftText = ""; draftImageData = nil; draftSource = nil; editingCommentID = nil; reanchoringComment = nil; draftChangedAnchor = false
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
    func showSource(_ comment: ReviewComment) { if let source = comment.source { showSource(file: source.file, line: source.line) } }
    func showSource(_ source: SourceCandidate) { showSource(file: source.file, line: source.line) }
    func showSource(file: String, line: Int = 1) {
        struct SourceResponse: Decodable { var file: String; var content: String }
        Task { @MainActor in
            do {
                let encoded = file.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? file
                let response: SourceResponse = try await request("/api/source?file=\(encoded)")
                sourceTitle = "\(response.file):\(line)"; sourceText = response.content; showingSource = true
            } catch { errorMessage = error.localizedDescription }
        }
    }
}
