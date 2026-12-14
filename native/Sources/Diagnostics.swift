import Foundation
import CoreFoundation
import Darwin
import MachO

struct DiagnosticsFile {
    let name: String
    let data: Data
}

/// The preview is a frozen, already-sanitized snapshot. Export never reads live
/// logs again, so the user gets exactly the files they reviewed.
struct DiagnosticsPreview {
    let id: UUID
    let summary: String
    let files: [DiagnosticsFile]
    let sessionIDs: [String]
    var fileNames: [String] { files.map(\.name) }
    var suggestedFilename: String { "LaTeX-Review-Diagnostics-\(id.uuidString.prefix(8)).zip" }
    var text: String {
        files.map { "===== \($0.name) =====\n\(String(data: $0.data, encoding: .utf8) ?? "")" }.joined(separator: "\n\n")
    }
}

struct DiagnosticsFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct DiagnosticsIdentity {
    var bundleID: String
    var version: String
    var build: String
    var binaryUUID: String?
    var architecture: String
    var sourceCommit: String?
    var sourceDirty: Bool?
    var sourceSHA256: String?
    var archiveID: String? = nil

    static var current: DiagnosticsIdentity {
        let bundle = Bundle.main
        let info = bundle.url(forResource: "build-info", withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let runtimeUUID = executableUUID()
        let metadataMatches = runtimeUUID?.lowercased() == (info["binary_uuid"] as? String)?.lowercased()
        return DiagnosticsIdentity(bundleID: bundle.bundleIdentifier ?? "local.latexreview.development",
                                   version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
                                   build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0",
                                   binaryUUID: runtimeUUID,
                                   architecture: architecture, sourceCommit: metadataMatches ? info["source_commit"] as? String : nil,
                                   sourceDirty: metadataMatches ? info["source_dirty"] as? Bool : nil,
                                   sourceSHA256: metadataMatches ? info["source_sha256"] as? String : nil,
                                   archiveID: metadataMatches ? info["archive_id"] as? String : nil)
    }

    private static func executableUUID() -> String? {
        guard let header = _dyld_get_image_header(0), header.pointee.magic == MH_MAGIC_64 else { return nil }
        let raw = UnsafeRawPointer(header)
        let count = Int(header.pointee.ncmds), size = Int(header.pointee.sizeofcmds)
        guard count < 4096, size < 16 * 1024 * 1024 else { return nil }
        var offset = MemoryLayout<mach_header_64>.size
        let end = offset + size
        for _ in 0..<count {
            guard offset + MemoryLayout<load_command>.size <= end else { return nil }
            let command = raw.advanced(by: offset).load(as: load_command.self)
            guard command.cmdsize >= MemoryLayout<load_command>.size, offset + Int(command.cmdsize) <= end else { return nil }
            if command.cmd == LC_UUID, command.cmdsize >= MemoryLayout<uuid_command>.size {
                return UUID(uuid: raw.advanced(by: offset).load(as: uuid_command.self).uuid).uuidString
            }
            offset += Int(command.cmdsize)
        }
        return nil
    }
}

/// Local-only diagnostics. No signal handler, network client, document access,
/// raw exception text, stderr, HTTP body, or user-supplied strings are logged.
final class DiagnosticsStore: @unchecked Sendable {
    static let shared = DiagnosticsStore()
    let sessionID: String
    let sessionDirectory: URL
    private(set) var previousSessionNotice: String?
    private let rootDirectory: URL
    private let crashDirectory: URL
    private let identity: DiagnosticsIdentity
    private let pid: Int32
    private let startedAt: Date
    private let clock: () -> Date
    private let processIsAlive: (Int32) -> Bool
    private let queue = DispatchQueue(label: "local.latexreview.diagnostics", qos: .utility)
    private let uptime = ProcessInfo.processInfo.systemUptime
    private var sequence = 0
    private var storageAvailable = false
    private var lastPrune = Date.distantPast
    private let fileLimit: Int
    private let totalLimit: Int
    private let retention: TimeInterval

    init(rootDirectory: URL? = nil, crashDirectory: URL? = nil,
         identity: DiagnosticsIdentity = .current, pid: Int32 = ProcessInfo.processInfo.processIdentifier,
         clock: @escaping () -> Date = Date.init,
         processIsAlive: @escaping (Int32) -> Bool = { Darwin.kill($0, 0) == 0 || errno == EPERM },
         fileLimit: Int = 512 * 1024, totalLimit: Int = 20 * 1024 * 1024,
         retention: TimeInterval = 7 * 24 * 3600) {
        self.identity = identity; self.pid = pid; self.clock = clock; self.processIsAlive = processIsAlive
        self.fileLimit = max(1024, fileLimit); self.totalLimit = max(2048, totalLimit); self.retention = retention
        let support = Bundle.main.object(forInfoDictionaryKey: "LaTeXReviewSupportDirectory") as? String ?? "LaTeX Review"
        let override = ProcessInfo.processInfo.environment["LATEX_REVIEW_SUPPORT_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("Diagnostics", isDirectory: true) }
        self.rootDirectory = rootDirectory ?? override ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(support)/Diagnostics", isDirectory: true)
        self.crashDirectory = crashDirectory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        sessionID = UUID().uuidString
        sessionDirectory = self.rootDirectory.appendingPathComponent(sessionID, isDirectory: true)
        startedAt = clock()
        do {
            try Self.privateDirectory(self.rootDirectory)
            try Self.privateDirectory(sessionDirectory)
            try Self.writeJSON(metadata(), to: sessionDirectory.appendingPathComponent("session.json"))
            storageAvailable = true
            prune()
            if let previous = pendingSessions().first {
                previousSessionNotice = matchingCrash(for: previous) == nil
                    ? "前回の正常終了を確認できませんでした。診断情報を確認して書き出せます。"
                    : "前回のクラッシュレポートが見つかりました。操作履歴と一緒に書き出せます。"
            }
            append("session.started", fields: [:])
        } catch {
            // A full disk or unavailable support directory must not crash or
            // prevent the editor from opening a document.
            storageAvailable = false
        }
    }

    func record(_ event: String, fields: [String: Any] = [:]) {
        queue.sync { append(event, fields: fields) }
    }

    func markCleanExit() {
        queue.sync {
            append("session.ended", fields: ["result": "completed"])
            guard storageAvailable else { return }
            try? Self.writeJSON(["time": Self.timestamp(clock())], to: sessionDirectory.appendingPathComponent("clean.json"))
        }
    }

    func buildPreview() throws -> DiagnosticsPreview {
            // Flush in-flight native writes, then release the queue. Reading
            // reports must never hold up the next UI event's short append.
            guard queue.sync(execute: { storageAvailable }) else { throw DiagnosticsFailure(message: "診断情報の保存先を利用できません。空き容量とアクセス権を確認してください。") }
            let previous = pendingSessions().first
            let sessions = (previous.map { [$0] } ?? []) + [Session(directory: sessionDirectory, metadata: metadata())]
            var files: [DiagnosticsFile] = []
            var manifestSessions: [[String: Any]] = []
            var timeline: [(String, String)] = []
            var matchedCrashCount = 0
            var remainingLogBytes = 4 * 1024 * 1024
            var omittedFiles = 0
            for session in sessions {
                let shortID = String(session.id.prefix(8))
                var entry = safeSession(session.metadata)
                entry["termination"] = session.id == sessionID ? "running" : "unconfirmed"
                if session.id != sessionID, let crash = matchingCrash(for: session) {
                    entry["termination"] = "crash_report_found"
                    files.append(DiagnosticsFile(name: "\(shortID)/crash-sanitized.ips.json", data: try Self.json(crash)))
                    matchedCrashCount += 1
                }
                let urls = (try? FileManager.default.contentsOfDirectory(at: session.directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])) ?? []
                let sorted = urls.sorted {
                    let firstNative = $0.lastPathComponent.hasPrefix("native"), secondNative = $1.lastPathComponent.hasPrefix("native")
                    if firstNative != secondNative { return firstNative }
                    return ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                        > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                }
                for url in sorted {
                    let name = url.lastPathComponent
                    guard name == "native.jsonl" || name == "native.previous.jsonl" || Self.matches(name, "^backend-[0-9]+(?:\\.1)?\\.jsonl$") else { continue }
                    guard files.count < 32, Self.regularFile(url, maximum: min(remainingLogBytes, 2 * 1024 * 1024)) else { omittedFiles += 1; continue }
                    guard let data = try? Data(contentsOf: url), data.count <= remainingLogBytes,
                          let text = String(data: data, encoding: .utf8) else { continue }
                    remainingLogBytes -= data.count
                    var safeLines = Data()
                    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                        guard line.utf8.count < 16 * 1024, let raw = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                              let safe = Self.safeEvent(raw, expectedSession: session.id), let encoded = try? Self.json(safe, pretty: false) else { continue }
                        safeLines.append(encoded); safeLines.append(10)
                        let time = safe["time"] as? String ?? ""
                        let event = safe["event"] as? String ?? ""
                        let process = safe["process"] as? String ?? ""
                        let fields = safe["fields"] as? [String: Any] ?? [:]
                        let operation = fields["operation"] as? String ?? ""
                        let action = fields["action_id"] as? String ?? ""
                        timeline.append((time, "\(time) [\(shortID)] \(process): \(event) \(operation) \(action)"))
                    }
                    files.append(DiagnosticsFile(name: "\(shortID)/\(name)", data: safeLines))
                }
                manifestSessions.append(entry)
            }
            let generated = Self.timestamp(clock())
            let manifest: [String: Any] = ["schema_version": 1, "generated_at": generated,
                "collector": "local_allowlist_v1", "sessions": manifestSessions,
                "retention_days": Int(retention / 86400), "storage_limit_bytes": totalLimit,
                "export_log_limit_bytes": 4 * 1024 * 1024, "omitted_files": omittedFiles,
                "os_version": Self.osVersion(), "architecture": identity.architecture,
                "privacy": "No manuscript, PDF, comments, selection text, images, HTTP bodies, credentials, raw stderr or absolute paths."]
            files.insert(DiagnosticsFile(name: "manifest.json", data: try Self.json(manifest)), at: 0)
            let readme = """
            LaTeXレビュー 診断情報
            作成日時: \(generated)
            含まれるセッション: \(sessions.count)、対応するOSクラッシュレポート: \(matchedCrashCount)

            このZIPは確認画面の時点のスナップショットです。外部への自動送信は行いません。
            クラッシュレポートは必要な項目だけを抽出した共有用コピーです。元の .ips は変更していません。
            原稿・PDF・コメント本文・選択文字列・画像・認証情報・パス・生の標準エラーは含めません。
            操作履歴は機能単位の記録です。画面録画や完全な操作再生ではありません。
            未終了セッションは強制終了・電源断の場合もあり、OSレポートがない限りクラッシュ確定ではありません。
            OSレポートの生成遅延や保存失敗で取得できない場合があります。未書き込みの末尾イベントは残らない場合があります。
            ログの不完全な末尾行や未知の項目は除外しました。保持上限を超えた古い操作は含まれません。
            共有ログは最大4MB・最大32ファイルで、最近の記録を優先します。上限または安全確認により除外したファイル: \(omittedFiles)件。

            開発者向け:
            manifest.json の binary_uuid と一致する dSYM、ソースコミットを使ってスタックを解析してください。
            session_id / action_id / request_id / job_id で処理を照合し、最終操作だけで原因と断定しないでください。
            必要な場合は利用者に最小の再現用文書を別途依頼し、修正後に回帰テストを追加してください。

            利用者が追記する内容（任意）:
            期待した動作:
            実際に起きたこと:
            再現手順:

            操作の時系列:
            \(timeline.sorted { $0.0 < $1.0 }.map(\.1).joined(separator: "\n"))
            """
            files.append(DiagnosticsFile(name: "README.txt", data: Data(readme.utf8)))
            let summary = "\(sessions.count)セッション・\(files.count)ファイル。対応するクラッシュレポート: \(matchedCrashCount)件。原稿やコメント本文は含みません。"
            return DiagnosticsPreview(id: UUID(), summary: summary, files: files, sessionIDs: sessions.map(\.id))
    }

    func export(_ preview: DiagnosticsPreview, to destination: URL) throws {
        guard destination.isFileURL, destination.pathExtension.lowercased() == "zip", preview.files.count <= 36,
              preview.files.reduce(0, { $0 + $1.data.count }) <= 16 * 1024 * 1024 else {
            throw DiagnosticsFailure(message: "保存先は .zip ファイルを指定してください。診断情報が大きすぎる場合はプレビューを作成し直してください。")
        }
        let fm = FileManager.default
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".latex-diagnostics-\(UUID().uuidString)", isDirectory: true)
        do {
            try Self.privateDirectory(temporary)
            defer { try? fm.removeItem(at: temporary) }
            let contents = temporary.appendingPathComponent("Diagnostics", isDirectory: true)
            try Self.privateDirectory(contents)
            for file in preview.files {
                guard !file.name.hasPrefix("/"), !file.name.split(separator: "/").contains("..") else { throw DiagnosticsFailure(message: "診断ファイル名が不正です。") }
                let target = contents.appendingPathComponent(file.name)
                try Self.privateDirectory(target.deletingLastPathComponent())
                try file.data.write(to: target, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            }
            let zip = temporary.appendingPathComponent("Diagnostics.zip")
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            task.arguments = ["-c", "-k", "--norsrc", "--noextattr", "--noqtn", "--keepParent", contents.path, zip.path]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            try task.run(); task.waitUntilExit()
            guard task.terminationStatus == 0 else { throw DiagnosticsFailure(message: "診断ZIPを作成できませんでした。保存先の空き容量を確認してください。") }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: zip.path)
            guard Darwin.rename(zip.path, destination.path) == 0 else { throw DiagnosticsFailure(message: "診断ZIPを保存できませんでした。保存先のアクセス権を確認してください。") }
            queue.sync {
                for id in preview.sessionIDs where id != sessionID && UUID(uuidString: id) != nil {
                    try? Self.writeJSON(["time": Self.timestamp(clock())], to: rootDirectory.appendingPathComponent(id).appendingPathComponent("reviewed.json"))
                }
                append("diagnostics.exported", fields: ["result": "completed"])
            }
        } catch let error as DiagnosticsFailure { throw error }
        catch { throw DiagnosticsFailure(message: "診断ZIPを保存できませんでした。保存先の空き容量とアクセス権を確認してください。") }
    }

    private func metadata() -> [String: Any] {
        var value: [String: Any] = ["schema_version": 1, "session_id": sessionID, "started_at": Self.timestamp(startedAt),
            "pid": Int(pid), "bundle_id": identity.bundleID, "version": identity.version, "build": identity.build, "architecture": identity.architecture]
        value["binary_uuid"] = identity.binaryUUID
        value["source_commit"] = identity.sourceCommit
        value["source_dirty"] = identity.sourceDirty
        value["source_sha256"] = identity.sourceSHA256
        value["archive_id"] = identity.archiveID
        return value
    }

    private func append(_ event: String, fields: [String: Any]) {
        guard storageAvailable, Self.events.contains(event) else { return }
        sequence += 1
        let raw: [String: Any] = ["schema_version": 1, "time": Self.timestamp(clock()), "elapsed_ms": max(0, Int((ProcessInfo.processInfo.systemUptime - uptime) * 1000)),
            "seq": sequence, "session_id": sessionID, "process": "native", "pid": Int(pid), "event": event, "fields": fields]
        guard let safe = Self.safeEvent(raw, expectedSession: sessionID), var data = try? Self.json(safe, pretty: false) else { return }
        data.append(10)
        guard data.count <= fileLimit else { return }
        let url = sessionDirectory.appendingPathComponent("native.jsonl")
        do {
            var descriptor = Darwin.open(url.path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { return }
            defer { if descriptor >= 0 { Darwin.close(descriptor) } }
            var attributes = stat()
            guard fstat(descriptor, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG, attributes.st_nlink == 1 else { return }
            if Int(attributes.st_size) + data.count + 1 > fileLimit {
                Darwin.close(descriptor); descriptor = -1
                let previous = sessionDirectory.appendingPathComponent("native.previous.jsonl")
                try? FileManager.default.removeItem(at: previous)
                try FileManager.default.moveItem(at: url, to: previous)
                descriptor = Darwin.open(url.path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
                guard descriptor >= 0, fstat(descriptor, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG, attributes.st_nlink == 1 else { return }
            }
            // Separate a partial line left by a killed writer before appending
            // another event, so the next complete record remains recoverable.
            if attributes.st_size > 0 {
                var tail: UInt8 = 0
                guard pread(descriptor, &tail, 1, attributes.st_size - 1) == 1 else { return }
                if tail != 10 { try Self.writeAll(Data([10]), descriptor: descriptor) }
            }
            try Self.writeAll(data, descriptor: descriptor)
            if event == "backend.started" || clock().timeIntervalSince(lastPrune) > 60 { prune() }
        } catch { /* Diagnostics failure must never become an editor failure. */ }
    }

    private struct Session {
        let directory: URL
        let metadata: [String: Any]
        var id: String { metadata["session_id"] as? String ?? "" }
        var started: Date { DiagnosticsStore.date(metadata["started_at"] as? String ?? "") ?? .distantPast }
    }

    private func sessions() -> [Session] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
        return urls.compactMap { url in
            guard UUID(uuidString: url.lastPathComponent) != nil,
                  let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), values.isDirectory == true, values.isSymbolicLink != true,
                  let metadata = Self.readJSON(url.appendingPathComponent("session.json"), maximum: 16 * 1024),
                  metadata["session_id"] as? String == url.lastPathComponent else { return nil }
            return Session(directory: url, metadata: metadata)
        }.sorted { $0.started > $1.started }
    }

    private func pendingSessions() -> [Session] {
        sessions().filter { session in
            guard session.id != sessionID, session.metadata["bundle_id"] as? String == identity.bundleID,
                  let previousPID = session.metadata["pid"] as? Int, previousPID > 1, previousPID <= Int(Int32.max),
                  !processIsAlive(Int32(previousPID)), clock().timeIntervalSince(session.started) < retention else { return false }
            return !FileManager.default.fileExists(atPath: session.directory.appendingPathComponent("clean.json").path)
                && !FileManager.default.fileExists(atPath: session.directory.appendingPathComponent("reviewed.json").path)
        }
    }

    private func prune() {
        lastPrune = clock()
        let all = sessions()
        var total = all.reduce(0) { $0 + Self.directoryBytes($1.directory) }
        for session in all.reversed() {
            if session.id == sessionID { continue }
            if let value = session.metadata["pid"] as? Int, value > 1, value <= Int(Int32.max), processIsAlive(Int32(value)) { continue }
            guard clock().timeIntervalSince(session.started) > retention || total > totalLimit else { continue }
            let size = Self.directoryBytes(session.directory)
            if (try? FileManager.default.removeItem(at: session.directory)) != nil { total -= size }
        }
        // Repeated backend restarts share the live native session. Remove old
        // dead-backend files too; otherwise the current directory could grow
        // forever even though each individual process rotates its own log.
        guard total > totalLimit else { return }
        let candidates = all.flatMap { session -> [URL] in
            (try? FileManager.default.contentsOfDirectory(at: session.directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])) ?? []
        }.filter { url in
            guard Self.matches(url.lastPathComponent, "^backend-[0-9]+(?:\\.1)?\\.jsonl$"),
                  let rawPID = url.lastPathComponent.split(separator: "-").last?.split(separator: ".").first,
                  let value = Int32(rawPID), value > 1, !processIsAlive(value) else { return false }
            return Self.regularFile(url, maximum: Int.max)
        }.sorted {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                < ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        for url in candidates {
            guard total > totalLimit else { break }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if (try? FileManager.default.removeItem(at: url)) != nil { total -= size }
        }
    }

    private func matchingCrash(for session: Session) -> [String: Any]? {
        let urls = (try? FileManager.default.contentsOfDirectory(at: crashDirectory, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])) ?? []
        let candidates = urls.filter { $0.pathExtension == "ips" && $0.lastPathComponent.hasPrefix("LaTeXReview-") }
            .sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }.prefix(100)
        for url in candidates {
            guard Self.regularFile(url, maximum: 10 * 1024 * 1024), let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { continue }
            let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let header = try? JSONSerialization.jsonObject(with: Data(parts[0].utf8)) as? [String: Any],
                  let body = try? JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: Any],
                  (body["pid"] as? Int) == (session.metadata["pid"] as? Int) else { continue }
            let bundle = (body["bundleInfo"] as? [String: Any])?["CFBundleIdentifier"] as? String ?? header["bundleID"] as? String
            guard bundle == session.metadata["bundle_id"] as? String,
                  let captured = Self.date(body["captureTime"] as? String ?? header["timestamp"] as? String ?? ""),
                  captured >= session.started.addingTimeInterval(-1), captured <= startedAt.addingTimeInterval(1) else { continue }
            if let launch = Self.date(body["procLaunch"] as? String ?? ""), abs(launch.timeIntervalSince(session.started)) > 120 { continue }
            if let wanted = session.metadata["binary_uuid"] as? String {
                let images = body["usedImages"] as? [[String: Any]] ?? []
                let found = header["slice_uuid"] as? String ?? images.first(where: { $0["name"] as? String == "LaTeXReview" })?["uuid"] as? String
                guard found?.lowercased() == wanted.lowercased() else { continue }
            }
            return Self.safeCrash(body, header: header)
        }
        return nil
    }

    private func safeSession(_ raw: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in ["session_id", "binary_uuid", "archive_id"] {
            if let value = raw[key] as? String, let uuid = UUID(uuidString: value) { result[key] = uuid.uuidString }
        }
        for key in ["version", "build"] {
            if let value = raw[key] as? String, Self.matches(value, "^[0-9]+(?:\\.[0-9]+){0,4}$") { result[key] = value }
        }
        if let value = raw["bundle_id"] as? String, ["local.latexreview.desktop", "local.latexreview.desktop.git-preview", "local.latexreview.development"].contains(value) { result["bundle_id"] = value }
        if let value = raw["architecture"] as? String, ["arm64", "x86_64"].contains(value) { result["architecture"] = value }
        for (key, pattern) in [("source_commit", "^[a-fA-F0-9]{40,64}$"), ("source_sha256", "^[a-fA-F0-9]{64}$")] {
            if let value = raw[key] as? String, Self.matches(value, pattern) { result[key] = value }
        }
        if let value = raw["source_dirty"] as? Bool { result["source_dirty"] = value }
        if let value = raw["started_at"] as? String, let parsed = Self.date(value) { result["started_at"] = Self.timestamp(parsed) }
        if let value = raw["pid"] as? Int, value > 1, value <= Int(Int32.max) { result["pid"] = value }
        return result
    }

    // Keep this schema compatible with lib/diagnostics.mjs. Both writers and
    // the export boundary use a finite allowlist; caller strings are not trusted.
    private static let events: Set<String> = ["session.started", "session.ended", "backend.started", "backend.ready", "backend.exited", "backend.start_failed", "request.started", "request.completed", "request.failed", "pdf.load_started", "pdf.loaded", "pdf.load_failed", "pdf.replaced", "pdf.selection", "pdf.selection_rejected", "ui.action", "diagnostics.exported", "job.started", "job.completed", "job.failed", "job.cancelled", "process.started", "process.exited", "process.failed", "build.started", "build.completed"]
    private static let operations: Set<String> = ["project.open", "project.demo", "project.configure", "source.open", "source.save", "source.read", "comment.add", "comment.create", "comment.save", "comment.edit", "comment.update", "comment.delete", "comment.resolve", "comment.reanchor", "comment.select", "comment.document", "codex.revise", "build.start", "build", "revise", "job.cancel", "git.open", "git.status", "git.diff", "git.init", "git.commit", "git.branch_create", "git.branch_switch", "git.branch", "git.switch", "export.preview", "export.prepare", "export.create", "guide.open", "diagnostics.open", "diagnostics.export", "backend.reconnect", "pdf.reload", "pdf.select", "pdf.load", "anchor.resolve", "text_edit.prepare", "text_edit.apply", "text_edit.undo"]
    private static let reasons: Set<String> = ["stale_document", "invalid_page", "multiple_pages", "empty_selection", "no_document", "network", "http", "decode", "launch", "timeout", "unexpected_exit", "parent_exit", "unknown", "backend_unavailable", "pdf_invalid", "not_text_mode", "selection_changed", "spawn_error", "exception", "signal", "server_error", "pipe_closed", "normal", "output_limit"]
    private static let signals: Set<String> = ["SIGABRT", "SIGALRM", "SIGBUS", "SIGFPE", "SIGHUP", "SIGILL", "SIGINT", "SIGKILL", "SIGPIPE", "SIGQUIT", "SIGSEGV", "SIGTERM", "SIGTRAP", "SIGUSR1", "SIGUSR2", "SIGXCPU", "SIGXFSZ"]
    private static func safeFields(_ raw: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in ["action_id", "request_id", "job_id", "build_id", "document_generation", "process_id"] {
            if let value = raw[key] as? String, let uuid = UUID(uuidString: value) { result[key] = uuid.uuidString }
        }
        for key in ["pid", "exit_code", "page", "page_count", "comment_count", "status_code", "duration_ms", "status", "code", "child_pid"] {
            if let value = raw[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite, abs(value.doubleValue) <= Double(Int32.max) { result[key] = value.intValue }
        }
        for key in ["timed_out", "expected", "current_document", "busy", "pdf_stale"] {
            if let value = raw[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() { result[key] = value.boolValue }
        }
        let enums: [String: Set<String>] = ["operation": operations, "reason": reasons,
            "kind": ["text", "region", "document"], "result": ["started", "completed", "failed", "cancelled", "rejected", "success", "error", "timeout"],
            "role": ["codex", "tex", "git"], "engine": ["auto", "latexmk", "tectonic"]]
        for (key, allowed) in enums { if let value = raw[key] as? String, allowed.contains(value) { result[key] = value } }
        if let signal = raw["signal"] as? String, signals.contains(signal) { result["signal"] = signal }
        else if let signal = raw["signal"] as? Int, signal >= 0 && signal <= 128 { result["signal"] = signal }
        return result
    }

    private static func safeEvent(_ raw: [String: Any], expectedSession: String) -> [String: Any]? {
        guard let event = raw["event"] as? String, events.contains(event),
              (raw["session_id"] as? String)?.lowercased() == expectedSession.lowercased(),
              let process = raw["process"] as? String, ["native", "backend"].contains(process),
              let time = raw["time"] as? String, let parsed = date(time) else { return nil }
        var result: [String: Any] = ["schema_version": 1, "time": timestamp(parsed), "session_id": expectedSession, "process": process, "event": event,
            "fields": safeFields(raw["fields"] as? [String: Any] ?? [:])]
        for key in ["elapsed_ms", "seq", "pid"] { if let value = raw[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue >= 0 && value.doubleValue <= Double(Int64.max / 2) { result[key] = value.int64Value } }
        return result
    }

    private static func safeCrash(_ raw: [String: Any], header: [String: Any]) -> [String: Any] {
        var result: [String: Any] = ["format": "sanitized_apple_ips_v1", "note": "Selected technical fields only; original report remains on the user's Mac."]
        for key in ["pid", "faultingThread", "uptime"] { if let value = raw[key] as? NSNumber { result[key] = value } }
        for key in ["captureTime", "procLaunch"] { if let value = raw[key] as? String, let parsed = date(value) { result[key] = timestamp(parsed) } }
        let exception = raw["exception"] as? [String: Any] ?? [:]
        var safeException: [String: Any] = [:]
        if let value = exception["signal"] as? String, signals.contains(value) { safeException["signal"] = value }
        if let value = exception["type"] as? String, ["EXC_BAD_ACCESS", "EXC_BAD_INSTRUCTION", "EXC_ARITHMETIC", "EXC_EMULATION", "EXC_SOFTWARE", "EXC_BREAKPOINT", "EXC_SYSCALL", "EXC_MACH_SYSCALL", "EXC_RPC_ALERT", "EXC_CRASH", "EXC_RESOURCE", "EXC_GUARD", "EXC_CORPSE_NOTIFY"].contains(value) { safeException["type"] = value }
        if let codes = exception["rawCodes"] as? [NSNumber] { safeException["rawCodes"] = Array(codes.prefix(8)) }
        result["exception"] = safeException
        let termination = raw["termination"] as? [String: Any] ?? [:]
        var safeTermination: [String: Any] = [:]
        for key in ["code", "flags"] { if let value = termination[key] as? NSNumber { safeTermination[key] = value } }
        if let namespace = termination["namespace"] as? String, ["SIGNAL", "DYLD", "CODESIGNING", "RUNNINGBOARD", "WATCHDOG", "RESOURCE", "LIBSYSTEM", "APPKIT", "ENDPOINTSECURITY"].contains(namespace) { safeTermination["namespace"] = namespace }
        result["termination"] = safeTermination
        let images = raw["usedImages"] as? [[String: Any]] ?? []
        result["usedImages"] = images.prefix(2048).map { image -> [String: Any] in
            var item: [String: Any] = [:]
            for key in ["base", "size"] { if let value = image[key] as? NSNumber { item[key] = value } }
            if let value = image["uuid"] as? String, let uuid = UUID(uuidString: value) { item["uuid"] = uuid.uuidString }
            if let value = image["arch"] as? String, ["arm64", "arm64e", "x86_64", "x86_64h"].contains(value) { item["arch"] = value }
            if let name = image["name"] as? String, ["LaTeXReview", "node", "dyld", "AppKit", "SwiftUI", "PDFKit", "Foundation", "CoreFoundation", "CoreGraphics", "QuartzCore", "libswiftCore.dylib", "libobjc.A.dylib", "libdispatch.dylib", "libsystem_kernel.dylib", "libsystem_pthread.dylib", "libsystem_c.dylib", "libc++abi.dylib"].contains(name) { item["name"] = name }
            return item
        }
        func frames(_ rawFrames: Any?) -> [[String: Any]] {
            (rawFrames as? [[String: Any]] ?? []).prefix(512).map { frame in
                var item: [String: Any] = [:]
                for key in ["imageIndex", "imageOffset", "symbolLocation"] { if let value = frame[key] as? NSNumber { item[key] = value } }
                if let symbol = frame["symbol"] as? String, symbol.utf8.count <= 500,
                   matches(symbol, "^[A-Za-z0-9_$ .,:;~+*<>=!&|^?(){}\\[\\]#-]+$"), !symbol.contains("..") { item["symbol"] = symbol }
                return item
            }
        }
        result["threads"] = (raw["threads"] as? [[String: Any]] ?? []).prefix(256).map { thread -> [String: Any] in
            var item: [String: Any] = ["frames": frames(thread["frames"])]
            if let value = thread["triggered"] as? Bool { item["triggered"] = value }
            return item
        }
        if raw["lastExceptionBacktrace"] != nil { result["lastExceptionBacktrace"] = frames(raw["lastExceptionBacktrace"]) }
        return result
    }

    private static func matches(_ string: String, _ pattern: String) -> Bool {
        string.range(of: pattern, options: .regularExpression) != nil
    }
    private static func writeAll(_ data: Data, descriptor: Int32) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw DiagnosticsFailure(message: "診断情報を保存できません。") }
                offset += written
            }
        }
    }
    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
    private static func date(_ value: String) -> Date? {
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: value) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: value) { return date }
        let apple = DateFormatter(); apple.locale = Locale(identifier: "en_US_POSIX"); apple.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS Z"
        if let date = apple.date(from: value) { return date }
        apple.dateFormat = "yyyy-MM-dd HH:mm:ss Z"; return apple.date(from: value)
    }
    private static func osVersion() -> String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
    }
    private static func privateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw DiagnosticsFailure(message: "診断情報の保存先が不正です。") }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
    private static func json(_ value: Any, pretty: Bool = true) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes])
    }
    private static func writeJSON(_ value: Any, to url: URL) throws {
        try json(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private static func regularFile(_ url: URL, maximum: Int) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true && (values.fileSize ?? Int.max) <= maximum
    }
    private static func readJSON(_ url: URL, maximum: Int) -> [String: Any]? {
        guard regularFile(url, maximum: maximum), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
    private static func directoryBytes(_ url: URL) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])) ?? []
        return files.reduce(0) { count, file in
            guard let value = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]), value.isRegularFile == true, value.isSymbolicLink != true else { return count }
            return count + (value.fileSize ?? 0)
        }
    }
}
