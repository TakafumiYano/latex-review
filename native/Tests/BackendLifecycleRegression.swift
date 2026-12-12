import AppKit
import Foundation

/// Real child-process regressions for the startup controller. The fixture is an
/// isolated Node launcher; it never opens user documents or starts Codex.
@MainActor
private final class LauncherFixture {
    let root: URL
    let resources: URL
    let config: URL
    let started: URL
    var environment: [String: String]

    init() throws {
        let manager = FileManager.default
        root = manager.temporaryDirectory.appendingPathComponent("latex-backend-lifecycle-" + UUID().uuidString, isDirectory: true)
        resources = root.appendingPathComponent("Resources", isDirectory: true)
        config = root.appendingPathComponent("config.json")
        started = root.appendingPathComponent("started.json")
        let runtime = resources.appendingPathComponent("runtime", isDirectory: true)
        let backend = resources.appendingPathComponent("backend", isDirectory: true)
        try manager.createDirectory(at: runtime, withIntermediateDirectories: true)
        try manager.createDirectory(at: backend, withIntermediateDirectories: true)
        let executable = ProcessInfo.processInfo.environment["LATEX_REVIEW_TEST_NODE"]
            ?? manager.homeDirectoryForCurrentUser.appendingPathComponent(".cache/codex-runtimes/codex-primary-runtime/dependencies/node/bin/node").path
        guard manager.isExecutableFile(atPath: executable) else { throw ReviewFailure(message: "テスト用Nodeが見つかりません。") }
        try manager.createSymbolicLink(atPath: runtime.appendingPathComponent("node").path, withDestinationPath: executable)
        let script = #"""
        import fs from 'node:fs';
        const config = JSON.parse(fs.readFileSync(process.env.LIFECYCLE_CONFIG, 'utf8'));
        fs.writeFileSync(process.env.LIFECYCLE_STARTED, JSON.stringify({pid:process.pid, at:Date.now()}));
        if (config.partial) process.stdout.write(config.partial);
        if (config.diagnostic) process.stderr.write(config.diagnostic);
        const keepAlive = setInterval(() => {}, 1000);
        process.on('SIGTERM', () => { clearInterval(keepAlive); process.exit(0); });
        if (config.exitBeforeReadyMs !== undefined) setTimeout(() => process.exit(13), config.exitBeforeReadyMs);
        setTimeout(() => {
          process.stdout.write(JSON.stringify({type:'ready',port:config.port || 42421,pid:process.pid}) + '\n');
          if (config.exitAfterReadyMs !== undefined) setTimeout(() => process.exit(14), config.exitAfterReadyMs);
        }, config.readyDelayMs || 0);
        """#
        try script.write(to: backend.appendingPathComponent("native-launcher.mjs"), atomically: true, encoding: .utf8)
        environment = ProcessInfo.processInfo.environment
        environment["LATEX_REVIEW_SUPPORT_DIR"] = root.appendingPathComponent("Support", isDirectory: true).path
        environment["LIFECYCLE_CONFIG"] = config.path
        environment["LIFECYCLE_STARTED"] = started.path
    }

    func configure(_ object: [String: Any]) throws {
        try? FileManager.default.removeItem(at: started)
        try JSONSerialization.data(withJSONObject: object).write(to: config, options: .atomic)
    }

    func controller(timeout: TimeInterval? = nil) -> BackendController {
        if let timeout { return BackendController(startupTimeout: timeout, resourcesURL: resources, environment: environment) }
        return BackendController(resourcesURL: resources, environment: environment)
    }

    func dispose(_ controller: BackendController) async throws {
        let pid = controller.process?.processIdentifier
        await controller.stop()
        if let pid, pid > 0 {
            try await waitUntil("fixture child termination", timeout: 3) {
                Darwin.kill(pid, 0) != 0 && errno == ESRCH
            }
        }
        try FileManager.default.removeItem(at: root)
    }
}

@MainActor
private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw ReviewFailure(message: message) }
}

@MainActor
private func waitUntil(_ label: String, timeout: TimeInterval = 3, _ predicate: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if predicate() { return }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw ReviewFailure(message: "Timed out: " + label)
}

@MainActor
private func permissionDelay() async throws -> [String: Any] {
    let fixture = try LauncherFixture(), controller = fixture.controller()
    do {
        try fixture.configure(["readyDelayMs": 22_000])
        let beginning = Date()
        let url = try await controller.start()
        let elapsed = Date().timeIntervalSince(beginning)
        try require(url.port == 42421 && elapsed >= 21.5, "The delayed ready event did not complete after the former 20-second limit")
        try require(controller.process?.isRunning == true, "The permission-waiting process was killed")
        try await fixture.dispose(controller)
        return ["delayedReadySeconds": elapsed, "oldTwentySecondLimitExceeded": true, "childStopped": true]
    } catch { try? await fixture.dispose(controller); throw error }
}

@MainActor
private func timeoutAndRetry() async throws -> [String: Any] {
    let fixture = try LauncherFixture(), controller = fixture.controller(timeout: 0.3)
    do {
        try fixture.configure(["readyDelayMs": 5000])
        var rejected = false
        do { _ = try await controller.start() }
        catch { rejected = error.localizedDescription.contains("再接続") }
        try require(rejected, "Startup timeout did not return a recoverable error")
        try require(controller.process?.isRunning != true, "Timed-out process is still running")
        try fixture.configure(["readyDelayMs": 10, "port": 42422])
        let url = try await controller.start()
        try require(url.port == 42422 && controller.process?.isRunning == true, "The same controller could not start after timeout")
        try await fixture.dispose(controller)
        return ["timeoutReported": true, "timedOutChildStopped": true, "sameControllerRetried": true]
    } catch { try? await fixture.dispose(controller); throw error }
}

@MainActor
private func stopPendingAndResetBuffers() async throws -> [String: Any] {
    let fixture = try LauncherFixture(), controller = fixture.controller(timeout: 2)
    var unexpected = [String]()
    controller.onUnexpectedExit = { unexpected.append($0) }
    do {
        try fixture.configure(["readyDelayMs": 5000, "partial": "{\"type\":", "diagnostic": "OLD_LAUNCH_DIAGNOSTIC"])
        let pending = Task { @MainActor in try await controller.start() }
        try await waitUntil("initial partial output") { FileManager.default.fileExists(atPath: fixture.started.path) }
        try await Task.sleep(nanoseconds: 80_000_000)
        await controller.stop()
        var cancelled = false
        do { _ = try await pending.value }
        catch is CancellationError { cancelled = true }
        try require(cancelled, "Stopping while waiting did not finish the pending continuation with cancellation")
        try fixture.configure(["readyDelayMs": 10, "port": 42423, "exitAfterReadyMs": 60])
        let url = try await controller.start()
        try require(url.port == 42423, "A partial line from the previous launch corrupted the new ready event")
        try await waitUntil("unexpected exit after retry") { unexpected.count == 1 }
        try require(!unexpected[0].contains("OLD_LAUNCH_DIAGNOSTIC"), "Diagnostics from the previous process survived the restart")
        try await fixture.dispose(controller)
        return ["pendingStartCancelled": true, "partialOutputReset": true, "diagnosticsReset": true, "newLaunchExitObserved": true]
    } catch { try? await fixture.dispose(controller); throw error }
}

@MainActor
private func obsoleteDeadline() async throws -> [String: Any] {
    let fixture = try LauncherFixture(), controller = fixture.controller(timeout: 1)
    do {
        try fixture.configure(["readyDelayMs": 0])
        let firstStart = Date()
        _ = try await controller.start()
        try await Task.sleep(nanoseconds: 350_000_000)
        await controller.stop()
        try fixture.configure(["readyDelayMs": 800, "port": 42424])
        let secondStart = Date()
        let url = try await controller.start()
        let sinceFirst = Date().timeIntervalSince(firstStart)
        let sinceSecond = Date().timeIntervalSince(secondStart)
        try require(sinceFirst > 1 && sinceSecond < 1, "Fixture did not cross the obsolete deadline before the active deadline")
        try require(url.port == 42424 && controller.process?.isRunning == true, "An obsolete timer interrupted the next launch")
        try await fixture.dispose(controller)
        return ["secondsSinceFirstLaunch": sinceFirst, "secondLaunchSeconds": sinceSecond, "obsoleteTimerIgnored": true]
    } catch { try? await fixture.dispose(controller); throw error }
}

@MainActor
private func unexpectedExitOnce() async throws -> [String: Any] {
    let fixture = try LauncherFixture(), controller = fixture.controller(timeout: 2)
    var messages = [String]()
    controller.onUnexpectedExit = { messages.append($0) }
    do {
        try fixture.configure(["readyDelayMs": 0, "exitAfterReadyMs": 60])
        _ = try await controller.start()
        try await waitUntil("unexpected exit callback") { messages.count == 1 }
        await controller.stop()
        try await Task.sleep(nanoseconds: 120_000_000)
        try require(messages.count == 1, "Unexpected exit callback was delivered more than once")
        try require(messages[0].contains("再接続"), "Exit error did not explain recovery")
        try await fixture.dispose(controller)
        return ["callbackCount": messages.count, "intentionalStopDidNotNotify": true]
    } catch { try? await fixture.dispose(controller); throw error }
}

@MainActor
private func runCase(_ name: String, _ test: () async throws -> [String: Any]) async -> [String: Any] {
    let start = Date()
    do {
        var result = try await test()
        result["name"] = name; result["status"] = "passed"
        result["seconds"] = Date().timeIntervalSince(start)
        return result
    } catch {
        return ["name": name, "status": "failed", "error": error.localizedDescription,
                "seconds": Date().timeIntervalSince(start)]
    }
}

@main
struct BackendLifecycleRegression {
    @MainActor static func main() async {
        let started = Date()
        let longCase = Task { @MainActor in await runCase("permission wait longer than 20 seconds", permissionDelay) }
        var cases = [[String: Any]]()
        cases.append(await runCase("timeout then retry", timeoutAndRetry))
        cases.append(await runCase("stop while pending and reset previous output", stopPendingAndResetBuffers))
        cases.append(await runCase("obsolete deadline cannot affect next launch", obsoleteDeadline))
        cases.append(await runCase("unexpected exit notification once", unexpectedExitOnce))
        cases.append(await longCase.value)
        let passed = cases.allSatisfy { $0["status"] as? String == "passed" }
        let report: [String: Any] = ["status": passed ? "passed" : "failed", "cases": cases,
                                    "caseCount": cases.count, "seconds": Date().timeIntervalSince(started),
                                    "userDocumentsOpened": false, "codexInvocations": 0]
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LATEX_REVIEW_LIFECYCLE_OUTPUT"]
                         ?? "test-output/crash-fix/backend-lifecycle.json")
        do {
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: output)
            FileHandle.standardOutput.write(data); FileHandle.standardOutput.write(Data([10]))
        } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
        exit(passed ? 0 : 1)
    }
}
