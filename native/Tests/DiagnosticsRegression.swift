import Foundation

@main
struct DiagnosticsRegression {
    static let fm = FileManager.default
    static let instant = Date(timeIntervalSince1970: 1_797_000_000)
    static let identity = DiagnosticsIdentity(bundleID: "local.latexreview.desktop.git-preview", version: "0.3.2", build: "6",
        binaryUUID: "11111111-2222-3333-4444-555555555555", architecture: "arm64", sourceCommit: String(repeating: "a", count: 40),
        sourceDirty: false, sourceSHA256: String(repeating: "b", count: 64), archiveID: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
    static let secret = "PRIVATE_CANARY_COMMENT_TOKEN_USERNAME"

    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw DiagnosticsFailure(message: message) }
    }
    static func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }
    static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
    static func fixtureSession(_ root: URL, age: TimeInterval = 30, pid: Int = 999_991, clean: Bool = false) throws -> (URL, String) {
        let id = UUID().uuidString, directory = root.appendingPathComponent(id)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let metadata: [String: Any] = ["session_id": id, "pid": pid, "started_at": iso(instant.addingTimeInterval(-age)),
            "bundle_id": identity.bundleID, "version": identity.version, "build": identity.build, "binary_uuid": identity.binaryUUID!,
            "architecture": identity.architecture, "source_commit": identity.sourceCommit!, "source_sha256": identity.sourceSHA256!, "archive_id": identity.archiveID!, "secret": secret]
        try json(metadata).write(to: directory.appendingPathComponent("session.json"))
        if clean { try Data("{}".utf8).write(to: directory.appendingPathComponent("clean.json")) }
        return (directory, id)
    }
    static func fixtureCrash(_ directory: URL, name: String, bundle: String? = nil, uuid: String? = nil, pid: Int = 999_991, appleTimestamps: Bool = false) throws {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        func reportTime(_ date: Date) -> String {
            if !appleTimestamps { return iso(date) }
            let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 9 * 3600); formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return formatter.string(from: date) + ".123456 +0900"
        }
        let header: [String: Any] = ["bundleID": bundle ?? identity.bundleID, "timestamp": reportTime(instant.addingTimeInterval(-5)), "slice_uuid": uuid ?? identity.binaryUUID!, "deviceIdentifier": secret]
        let body: [String: Any] = ["pid": pid, "captureTime": reportTime(instant.addingTimeInterval(-5)), "procLaunch": reportTime(instant.addingTimeInterval(-30)),
            "bundleInfo": ["CFBundleIdentifier": bundle ?? identity.bundleID], "procPath": "/Users/\(secret)/LaTeXReview", "faultingThread": 0,
            "exception": ["type": "EXC_BREAKPOINT", "signal": "SIGTRAP", "rawCodes": [1, 2], "message": secret],
            "termination": ["namespace": "SIGNAL", "code": 5, "indicator": secret],
            "threads": [["triggered": true, "name": secret, "queue": secret,
                "frames": [["imageIndex": 0, "imageOffset": 123, "symbol": "PDFReviewView.Coordinator.captureTextSelection(force:)", "symbolLocation": 42],
                           ["imageIndex": 0, "imageOffset": 321, "symbol": "/Users/\(secret)/file.swift"]]]],
            "usedImages": [["name": "LaTeXReview", "path": "/Users/\(secret)/LaTeXReview", "uuid": uuid ?? identity.binaryUUID!, "arch": "arm64", "base": 1000, "size": 5000]],
            "asi": ["secret": secret]]
        var data = try json(header); data.append(10); data.append(try json(body))
        try data.write(to: directory.appendingPathComponent(name))
    }
    static func store(_ root: URL, crashes: URL? = nil, alive: @escaping (Int32) -> Bool = { _ in false }, fileLimit: Int = 512 * 1024, totalLimit: Int = 20 * 1024 * 1024) -> DiagnosticsStore {
        DiagnosticsStore(rootDirectory: root, crashDirectory: crashes ?? root.appendingPathComponent("no-crashes"), identity: identity,
            pid: 999_990, clock: { instant }, processIsAlive: alive, fileLimit: fileLimit, totalLimit: totalLimit)
    }

    static func main() throws {
        let root = fm.temporaryDirectory.appendingPathComponent("latex-diagnostics-regression-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        var passed: [String] = []

        let active = store(root.appendingPathComponent("normal"))
        let actionID = UUID().uuidString
        active.record("ui.action", fields: ["operation": "comment.save", "action_id": actionID, "page": 30, "comment_count": 3, "text": secret, "path": "/Users/\(secret)", "token": secret])
        active.record("request.failed", fields: ["operation": secret, "reason": secret, "http_body": secret])
        active.record(secret, fields: ["reason": "unknown"])
        let native = try String(contentsOf: active.sessionDirectory.appendingPathComponent("native.jsonl"), encoding: .utf8)
        try require(!native.contains(secret) && native.contains(actionID) && native.contains("comment.save"), "Native writer must filter content at record time")
        let attributes = try fm.attributesOfItem(atPath: active.sessionDirectory.appendingPathComponent("native.jsonl").path)
        try require((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "Logs must be owner-readable only")
        passed.append("record-time allowlist and private permissions")

        let backend: [String: Any] = ["schema_version": 1, "time": iso(instant), "elapsed_ms": 20, "seq": 2, "session_id": active.sessionID,
            "process": "backend", "pid": 999_989, "event": "process.exited", "fields": ["operation": "build", "role": "tex", "action_id": actionID, "code": 1, "signal": "SIGTERM", "stderr": secret], "message": secret]
        var backendBytes = try json(backend); backendBytes.append(10); backendBytes.append(Data("{\"broken\": \"\(secret)".utf8))
        try backendBytes.write(to: active.sessionDirectory.appendingPathComponent("backend-999989.jsonl"))
        let unknown = root.appendingPathComponent("private-file.txt")
        try Data(secret.utf8).write(to: unknown)
        try fm.createSymbolicLink(at: active.sessionDirectory.appendingPathComponent("backend-42.jsonl"), withDestinationURL: unknown)
        let preview = try active.buildPreview()
        try require(!preview.text.contains(secret) && preview.text.contains("process.exited") && preview.text.contains("SIGTERM"), "Export must filter backend content and broken tails")
        try require(!preview.fileNames.contains(where: { $0.contains("backend-42") }), "Export must ignore symlinked logs")
        try require(preview.text.contains(identity.archiveID!), "Manifest must retain archive UUID")
        passed.append("export re-sanitization, backend correlation, partial tail, symlink exclusion")

        active.record("ui.action", fields: ["operation": "git.commit"])
        let zip = root.appendingPathComponent("diagnostics.zip")
        try Data("previous output".utf8).write(to: zip)
        try active.export(preview, to: zip)
        let unpacked = root.appendingPathComponent("unpacked")
        let ditto = Process(); ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zip.path, unpacked.path]; try ditto.run(); ditto.waitUntilExit()
        try require(ditto.terminationStatus == 0, "Diagnostics archive must unzip")
        for file in preview.files {
            let exported = try Data(contentsOf: unpacked.appendingPathComponent("Diagnostics").appendingPathComponent(file.name))
            try require(exported == file.data, "Export must match the exact frozen preview bytes")
        }
        passed.append("ZIP roundtrip and immutable preview even after new events; atomic replacement")

        let crashedRoot = root.appendingPathComponent("crashed"), crashFiles = root.appendingPathComponent("reports")
        let (previousDirectory, previousID) = try fixtureSession(crashedRoot)
        try fixtureCrash(crashFiles, name: "LaTeXReview-wrong-variant.ips", bundle: "local.latexreview.desktop")
        try fixtureCrash(crashFiles, name: "LaTeXReview-wrong-uuid.ips", uuid: UUID().uuidString)
        let mismatch = store(crashedRoot, crashes: crashFiles)
        try require(mismatch.previousSessionNotice?.contains("正常終了") == true, "Wrong variant or UUID cannot classify a crash")
        mismatch.markCleanExit()
        try fixtureCrash(crashFiles, name: "LaTeXReview-matching.ips")
        let recovered = store(crashedRoot, crashes: crashFiles)
        try require(recovered.previousSessionNotice?.contains("クラッシュレポート") == true, "Matched bundle/PID/time/UUID should classify a crash")
        let crashPreview = try recovered.buildPreview()
        try require(crashPreview.sessionIDs.contains(previousID), "Crash preview must include prior session")
        try require(!crashPreview.text.contains(secret), "Crash export must exclude names, paths, arbitrary exception strings")
        try require(crashPreview.text.contains("captureTextSelection(force:)") && crashPreview.text.contains("EXC_BREAKPOINT") && crashPreview.text.contains(identity.binaryUUID!), "Useful stack and symbol UUID must remain")
        try recovered.export(crashPreview, to: root.appendingPathComponent("crash.zip"))
        try require(fm.fileExists(atPath: previousDirectory.appendingPathComponent("reviewed.json").path), "Export must mark previously reviewed session")
        passed.append("correct .ips correlation, safe structured stack extraction, reviewed marker")

        let appleRoot = root.appendingPathComponent("apple-times"), appleReports = root.appendingPathComponent("apple-reports")
        _ = try fixtureSession(appleRoot)
        try fixtureCrash(appleReports, name: "LaTeXReview-apple-timestamp.ips", appleTimestamps: true)
        let appleRecovery = store(appleRoot, crashes: appleReports)
        try require(appleRecovery.previousSessionNotice?.contains("クラッシュレポート") == true, "Apple microsecond timestamps with +0900 timezone must match")
        try require((try appleRecovery.buildPreview()).fileNames.contains(where: { $0.hasSuffix("crash-sanitized.ips.json") }), "Apple formatted report must be included")
        passed.append("Apple IPS captureTime/procLaunch with six fractional digits and timezone")

        let liveRoot = root.appendingPathComponent("live")
        _ = try fixtureSession(liveRoot, pid: 123)
        let concurrent = store(liveRoot, alive: { $0 == 123 })
        try require(concurrent.previousSessionNotice == nil && (try concurrent.buildPreview()).sessionIDs.count == 1, "Concurrent live app cannot be treated as crashed")
        let cleanRoot = root.appendingPathComponent("clean")
        _ = try fixtureSession(cleanRoot, clean: true)
        try require(store(cleanRoot).previousSessionNotice == nil, "Clean exit must not show warning")
        passed.append("live-process and normal-exit classification")

        let rotation = store(root.appendingPathComponent("rotation"), fileLimit: 1024)
        for page in 1...400 { rotation.record("pdf.selection", fields: ["kind": "text", "page": page]) }
        let rotatingFiles = try fm.contentsOfDirectory(at: rotation.sessionDirectory, includingPropertiesForKeys: [.fileSizeKey]).filter { $0.pathExtension == "jsonl" }
        try require(rotatingFiles.count == 2, "Native logs must rotate")
        let bytes = try rotatingFiles.reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        try require(bytes <= 2048 && (try rotation.buildPreview()).text.contains("400"), "Rotation must keep size bounded and latest events")
        let retentionRoot = root.appendingPathComponent("retention")
        let (expired, _) = try fixtureSession(retentionRoot, age: 8 * 86400)
        let (oversized, _) = try fixtureSession(retentionRoot, age: 60)
        try Data(repeating: 65, count: 4096).write(to: oversized.appendingPathComponent("native.jsonl"))
        _ = store(retentionRoot, totalLimit: 2048)
        try require(!fm.fileExists(atPath: expired.path) && !fm.fileExists(atPath: oversized.path), "Old and over-budget inactive sessions must be pruned")
        passed.append("rotation and retention/size pruning")

        let restarted = store(root.appendingPathComponent("restarted"), totalLimit: 2048)
        for child in 111...130 {
            try Data(repeating: 65, count: 512).write(to: restarted.sessionDirectory.appendingPathComponent("backend-\(child).jsonl"))
        }
        restarted.record("backend.started", fields: ["pid": 131])
        let afterPrune = try fm.contentsOfDirectory(at: restarted.sessionDirectory, includingPropertiesForKeys: [.fileSizeKey])
        let sessionBytes = try afterPrune.reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        try require(sessionBytes <= 2048, "Repeated backend restarts must not grow the current session beyond its budget")
        passed.append("current-session budget after repeated backend restarts")

        let tailStore = store(root.appendingPathComponent("torn-tail"))
        let tailLog = tailStore.sessionDirectory.appendingPathComponent("native.jsonl")
        try Data("{\"partial\": \"broken".utf8).write(to: tailLog)
        tailStore.record("ui.action", fields: ["operation": "comment.save"])
        try require((try tailStore.buildPreview()).text.contains("comment.save"), "A torn tail must not consume the next complete event")
        try fm.removeItem(at: tailLog)
        try fm.createSymbolicLink(at: tailLog, withDestinationURL: unknown)
        tailStore.record("ui.action", fields: ["operation": "comment.save"])
        try require((try String(contentsOf: unknown, encoding: .utf8)) == secret, "Native append must not follow a symlink")
        do {
            try active.export(preview, to: root.appendingPathComponent("not-a-zip.txt"))
            throw DiagnosticsFailure(message: "Non-ZIP destination was incorrectly accepted")
        } catch let error as DiagnosticsFailure { try require(error.message.contains(".zip"), "Non-ZIP destination should return a recoverable error") }
        passed.append("native torn-tail repair, no-follow append, ZIP destination validation")

        let unavailable = root.appendingPathComponent("unavailable")
        try Data().write(to: unavailable)
        let disabled = store(unavailable)
        disabled.record("ui.action", fields: ["operation": "project.open"]); disabled.markCleanExit()
        do { _ = try disabled.buildPreview(); throw DiagnosticsFailure(message: "Unavailable storage must report a recoverable error") }
        catch let error as DiagnosticsFailure { try require(error.message.contains("保存先"), "Storage failure must be sanitized and recoverable") }
        let brokenLog = store(root.appendingPathComponent("broken-log"))
        try fm.removeItem(at: brokenLog.sessionDirectory.appendingPathComponent("native.jsonl"))
        try fm.createDirectory(at: brokenLog.sessionDirectory.appendingPathComponent("native.jsonl"), withIntermediateDirectories: false)
        brokenLog.record("ui.action", fields: ["operation": "project.open"])
        _ = try brokenLog.buildPreview()
        passed.append("unavailable directory and write failures never crash the editor")

        try require(DiagnosticsIdentity.current.binaryUUID.flatMap(UUID.init(uuidString:)) != nil, "Runtime Mach-O UUID must be available")
        passed.append("runtime executable identity")

        let performance = store(root.appendingPathComponent("performance"))
        for page in 1...5000 { performance.record("pdf.selection", fields: ["kind": "text", "page": page, "action_id": actionID]) }
        let group = DispatchGroup(), started = DispatchSemaphore(value: 0)
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            started.signal()
            _ = try? performance.buildPreview()
            group.leave()
        }
        started.wait()
        Thread.sleep(forTimeInterval: 0.01)
        var worstWrite: TimeInterval = 0
        for _ in 0..<100 {
            let start = ProcessInfo.processInfo.systemUptime
            performance.record("ui.action", fields: ["operation": "comment.save"])
            worstWrite = max(worstWrite, ProcessInfo.processInfo.systemUptime - start)
            Thread.sleep(forTimeInterval: 0.002)
        }
        try require(group.wait(timeout: .now() + 30) == .success, "Background preview must finish")
        try require(worstWrite < 0.3, "Background preview must not hold the writer queue for long reads")
        print(String(format: "Concurrent write maximum: %.1fms", worstWrite * 1000))
        passed.append("5000-event background preview leaves native event writes responsive")
        print("PASS: \(passed.count) diagnostics regression groups")
        for item in passed { print("  \(item)") }
    }
}
