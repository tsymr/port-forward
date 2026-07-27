import Foundation
import XCTest
@testable import PortForward

final class RuntimeTests: XCTestCase {
    func testRuntimeStartsStopsAndReportsStates() async throws {
        let root = shortTemporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try makePaths(root: root)
        let credentials = MemoryCredentialStore()
        let runner = FakeProcessRunner()
        let runtime = TunnelRuntimeManager(
            paths: paths,
            credentials: credentials,
            logStore: TunnelLogStore(paths: paths),
            processRunner: runner,
            networkStatus: FixedNetworkStatus(),
            askPassExecutableURL: URL(fileURLWithPath: "/usr/bin/true"),
            reconnectPolicy: ReconnectPolicy(delays: [0]),
            timing: fastTiming
        )
        let tunnel = TunnelConfiguration(sshHost: "example.com", sshUser: "user")
        let runningEvent = Task {
            for await event in runtime.events where event.id == tunnel.id {
                if case .running = event.state {
                    return event.state
                }
            }
            return TunnelRuntimeState.failed(message: "事件流结束")
        }

        await runtime.start(tunnel)
        let state = await runningEvent.value
        XCTAssertTrue(state.isRunning)
        XCTAssertEqual(runner.launchCount, 1)

        let stoppedEvent = Task {
            for await event in runtime.events where event.id == tunnel.id {
                if case .stopped = event.state {
                    return true
                }
            }
            return false
        }
        await runtime.stop(id: tunnel.id)
        let didStop = await stoppedEvent.value
        XCTAssertTrue(didStop)
        XCTAssertEqual(runner.lastProcess?.terminateCallCount, 0)
        XCTAssertEqual(runner.lastProcess?.forceTerminateCallCount, 0)
    }

    func testBootstrapAdoptsExistingControlSocket() async throws {
        let root = shortTemporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try makePaths(root: root)
        let runner = FakeProcessRunner()
        runner.adoptedPID = 4_321
        let runtime = TunnelRuntimeManager(
            paths: paths,
            credentials: MemoryCredentialStore(),
            logStore: TunnelLogStore(paths: paths),
            processRunner: runner,
            networkStatus: FixedNetworkStatus(),
            askPassExecutableURL: URL(fileURLWithPath: "/usr/bin/true"),
            timing: fastTiming
        )
        let tunnel = TunnelConfiguration(sshHost: "example.com", sshUser: "user")
        let orphanSocket = paths.runtimeDirectory.appendingPathComponent(
            "ctl-\(UUID().uuidString.lowercased()).sock"
        )
        FileManager.default.createFile(
            atPath: paths.controlSocketURL(for: tunnel.id).path,
            contents: Data()
        )
        FileManager.default.createFile(atPath: orphanSocket.path, contents: Data())

        let eventTask = Task {
            for await event in runtime.events where event.id == tunnel.id {
                if case .running(let pid, _) = event.state {
                    return pid
                }
            }
            return nil
        }
        await runtime.bootstrap(with: [tunnel])
        let adoptedPID = await eventTask.value
        XCTAssertEqual(adoptedPID, 4_321)
        XCTAssertEqual(runner.launchCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanSocket.path))
    }

    func testBootstrapAcceptsSuccessfulControlCheckWithoutPID() async throws {
        let root = shortTemporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try makePaths(root: root)
        let runner = FakeProcessRunner()
        runner.checkOutputIncludesPID = false
        let runtime = makeRuntime(paths: paths, runner: runner)
        let tunnel = TunnelConfiguration(sshHost: "example.com", sshUser: "user")
        XCTAssertTrue(
            FileManager.default.createFile(
                atPath: paths.controlSocketURL(for: tunnel.id).path,
                contents: Data()
            )
        )

        await runtime.bootstrap(with: [tunnel])

        let state = await runtime.state(for: tunnel.id)
        guard case .running(let pid, _) = state else {
            return XCTFail("控制检查成功时应接管隧道")
        }
        XCTAssertNil(pid)
        XCTAssertEqual(runner.launchCount, 0)
    }

    func testBootstrapAutomaticallyStartsEnabledTunnel() async throws {
        let root = shortTemporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try makePaths(root: root)
        let runner = FakeProcessRunner()
        let runtime = makeRuntime(paths: paths, runner: runner)
        let tunnel = TunnelConfiguration(
            sshHost: "example.com",
            sshUser: "user",
            autoStart: true
        )

        await runtime.bootstrap(with: [tunnel])

        let state = await waitForState(runtime, id: tunnel.id) { $0.isRunning }
        XCTAssertNotNil(state)
        XCTAssertEqual(runner.launchCount, 1)
    }

    func testThreeFastFailuresPauseReconnect() async throws {
        let root = shortTemporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try makePaths(root: root)
        let runner = FakeProcessRunner()
        runner.launchBehavior = .immediateFailure(status: 255)
        let runtime = makeRuntime(
            paths: paths,
            runner: runner,
            reconnectPolicy: ReconnectPolicy(delays: [0.01])
        )
        let tunnel = TunnelConfiguration(sshHost: "example.com", sshUser: "user")

        await runtime.start(tunnel)

        let state = await waitForState(runtime, id: tunnel.id, timeout: 1) {
            if case .reconnectPaused = $0 { return true }
            return false
        }
        guard case .reconnectPaused(let message)? = state else {
            return XCTFail("应在三次快速失败后暂停重连")
        }
        XCTAssertTrue(message.contains("3 次"))
        XCTAssertEqual(runner.launchCount, 3)
    }

    func testManualStopCancelsPendingReconnect() async throws {
        let root = shortTemporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try makePaths(root: root)
        let runner = FakeProcessRunner()
        runner.launchBehavior = .immediateFailure(status: 255)
        let runtime = makeRuntime(
            paths: paths,
            runner: runner,
            reconnectPolicy: ReconnectPolicy(delays: [0.2])
        )
        let tunnel = TunnelConfiguration(sshHost: "example.com", sshUser: "user")

        await runtime.start(tunnel)
        let waitingState = await waitForState(runtime, id: tunnel.id) {
            if case .waitingToReconnect = $0 { return true }
            return false
        }
        XCTAssertNotNil(waitingState)
        await runtime.stop(id: tunnel.id)
        try? await Task.sleep(for: .seconds(0.25))

        XCTAssertEqual(runner.launchCount, 1)
        let finalState = await runtime.state(for: tunnel.id)
        XCTAssertEqual(finalState, .stopped)
    }

    func testReconnectDelayPausesWhileNetworkIsOffline() async throws {
        let root = shortTemporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try makePaths(root: root)
        let runner = FakeProcessRunner()
        runner.launchBehavior = .immediateFailure(status: 255)
        let network = MutableNetworkStatus(isAvailable: false)
        let runtime = makeRuntime(
            paths: paths,
            runner: runner,
            networkStatus: network,
            reconnectPolicy: ReconnectPolicy(delays: [0.05])
        )
        let tunnel = TunnelConfiguration(sshHost: "example.com", sshUser: "user")

        await runtime.start(tunnel)
        try? await Task.sleep(for: .seconds(0.12))
        XCTAssertEqual(runner.launchCount, 1)

        network.setAvailable(true)
        let didReconnect = await waitForLaunchCount(runner, minimum: 2, timeout: 0.5)
        XCTAssertTrue(didReconnect)
        await runtime.stop(id: tunnel.id)
    }

    func testStopFallsBackToTerminateAndForceTerminate() async throws {
        let root = shortTemporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try makePaths(root: root)
        let runner = FakeProcessRunner()
        runner.exitBehavior = .ignored
        runner.terminateCompletes = false
        let runtime = makeRuntime(paths: paths, runner: runner)
        let tunnel = TunnelConfiguration(sshHost: "example.com", sshUser: "user")

        await runtime.start(tunnel)
        let runningState = await waitForState(runtime, id: tunnel.id) { $0.isRunning }
        XCTAssertNotNil(runningState)
        await runtime.stop(id: tunnel.id)

        XCTAssertEqual(runner.lastProcess?.terminateCallCount, 1)
        XCTAssertEqual(runner.lastProcess?.forceTerminateCallCount, 1)
        let finalState = await runtime.state(for: tunnel.id)
        XCTAssertEqual(finalState, .stopped)
    }

    func testPasswordNeverAppearsInArgumentsEnvironmentOrLog() async throws {
        let root = shortTemporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try makePaths(root: root)
        let credentials = MemoryCredentialStore()
        let runner = FakeProcessRunner()
        let runtime = makeRuntime(
            paths: paths,
            runner: runner,
            credentials: credentials
        )
        let tunnel = TunnelConfiguration(
            sshHost: "example.com",
            sshUser: "user",
            authentication: .password
        )
        let secret = "runtime-secret-value"
        try credentials.save(password: secret, for: tunnel.id)

        await runtime.start(tunnel)
        let runningState = await waitForState(runtime, id: tunnel.id) { $0.isRunning }
        XCTAssertNotNil(runningState)

        let arguments = runner.lastArguments.joined(separator: "\n")
        let environment = runner.lastEnvironment
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "\n")
        let log = try String(contentsOf: paths.logURL(for: tunnel.id), encoding: .utf8)
        XCTAssertFalse(arguments.contains(secret))
        XCTAssertFalse(environment.contains(secret))
        XCTAssertFalse(log.contains(secret))

        try await runtime.clearLog(id: tunnel.id)
        XCTAssertEqual(runner.lastProcess?.clearLogCallCount, 1)
        await runtime.stop(id: tunnel.id)
    }

    func testAskPassSocketIsRemovedWhenProcessLaunchThrows() async throws {
        let root = shortTemporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try makePaths(root: root)
        let credentials = MemoryCredentialStore()
        let runner = FakeProcessRunner()
        runner.launchBehavior = .throwing
        let runtime = makeRuntime(
            paths: paths,
            runner: runner,
            credentials: credentials
        )
        let tunnel = TunnelConfiguration(
            sshHost: "example.com",
            sshUser: "user",
            authentication: .password
        )
        try credentials.save(password: "secret", for: tunnel.id)

        await runtime.start(tunnel)

        let state = await runtime.state(for: tunnel.id)
        guard case .failed = state else {
            return XCTFail("进程启动异常应进入失败状态")
        }
        let runtimeFiles = try FileManager.default.contentsOfDirectory(
            atPath: paths.runtimeDirectory.path
        )
        XCTAssertFalse(runtimeFiles.contains { $0.hasPrefix("ask-") })
    }

    private func makePaths(root: URL) throws -> RuntimePaths {
        let logs = root.appendingPathComponent("Logs", isDirectory: true)
        let runtime = root.appendingPathComponent("Runtime", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        return RuntimePaths(
            applicationSupportDirectory: root,
            configurationFile: root.appendingPathComponent("tunnels.json"),
            logsDirectory: logs,
            runtimeDirectory: runtime
        )
    }

    private var fastTiming: TunnelRuntimeTiming {
        TunnelRuntimeTiming(
            readinessTimeout: 0.2,
            stopGracePeriod: 0.02,
            terminationGracePeriod: 0.02,
            pollInterval: 0.005,
            networkPollInterval: 0.005
        )
    }

    private var shortTemporaryDirectory: URL {
        URL(fileURLWithPath: "/tmp", isDirectory: true)
    }

    private func makeRuntime(
        paths: RuntimePaths,
        runner: FakeProcessRunner,
        credentials: MemoryCredentialStore = MemoryCredentialStore(),
        networkStatus: any NetworkStatusProviding = FixedNetworkStatus(),
        reconnectPolicy: ReconnectPolicy = ReconnectPolicy(delays: [0])
    ) -> TunnelRuntimeManager {
        TunnelRuntimeManager(
            paths: paths,
            credentials: credentials,
            logStore: TunnelLogStore(paths: paths),
            processRunner: runner,
            networkStatus: networkStatus,
            askPassExecutableURL: URL(fileURLWithPath: "/usr/bin/true"),
            reconnectPolicy: reconnectPolicy,
            timing: fastTiming
        )
    }

    private func waitForState(
        _ runtime: TunnelRuntimeManager,
        id: UUID,
        timeout: TimeInterval = 0.5,
        predicate: (TunnelRuntimeState) -> Bool
    ) async -> TunnelRuntimeState? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let state = await runtime.state(for: id)
            if predicate(state) {
                return state
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    private func waitForLaunchCount(
        _ runner: FakeProcessRunner,
        minimum: Int,
        timeout: TimeInterval
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if runner.launchCount >= minimum {
                return true
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }
}

final class MemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var passwords: [UUID: String] = [:]

    func password(for id: UUID) throws -> String? {
        lock.withLock { passwords[id] }
    }

    func save(password: String, for id: UUID) throws {
        lock.withLock { passwords[id] = password }
    }

    func deletePassword(for id: UUID) throws {
        _ = lock.withLock { passwords.removeValue(forKey: id) }
    }
}

struct FixedNetworkStatus: NetworkStatusProviding {
    var isNetworkAvailable = true
}

final class MutableNetworkStatus: NetworkStatusProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var available: Bool

    init(isAvailable: Bool) {
        available = isAvailable
    }

    var isNetworkAvailable: Bool {
        lock.withLock { available }
    }

    func setAvailable(_ value: Bool) {
        lock.withLock { available = value }
    }
}

enum FakeLaunchBehavior {
    case ready
    case immediateFailure(status: Int32)
    case throwing
}

enum FakeExitBehavior {
    case graceful
    case ignored
    case failure
}

enum FakeRunnerError: Error {
    case launchFailed
}

final class FakeManagedProcess: ManagedSSHProcess, @unchecked Sendable {
    let processIdentifier: Int32
    private let lock = NSLock()
    private var running = true
    private var terminateCalls = 0
    private var forceTerminateCalls = 0
    private var clearLogCalls = 0
    private let socketURL: URL
    private let terminateCompletes: Bool
    private let terminationHandler: @Sendable (ProcessExecutionResult) -> Void

    init(
        processIdentifier: Int32,
        socketURL: URL,
        terminateCompletes: Bool,
        terminationHandler: @escaping @Sendable (ProcessExecutionResult) -> Void
    ) {
        self.processIdentifier = processIdentifier
        self.socketURL = socketURL
        self.terminateCompletes = terminateCompletes
        self.terminationHandler = terminationHandler
    }

    var isRunning: Bool {
        lock.withLock { running }
    }

    var terminateCallCount: Int {
        lock.withLock { terminateCalls }
    }

    var forceTerminateCallCount: Int {
        lock.withLock { forceTerminateCalls }
    }

    var clearLogCallCount: Int {
        lock.withLock { clearLogCalls }
    }

    func terminate() {
        lock.withLock { terminateCalls += 1 }
        if terminateCompletes {
            complete(status: 15)
        }
    }

    func forceTerminate() {
        lock.withLock { forceTerminateCalls += 1 }
        complete(status: 9)
    }

    func clearLog() throws {
        lock.withLock { clearLogCalls += 1 }
    }

    func complete(status: Int32) {
        let shouldNotify = lock.withLock { () -> Bool in
            guard running else { return false }
            running = false
            return true
        }
        guard shouldNotify else { return }
        try? FileManager.default.removeItem(at: socketURL)
        terminationHandler(
            ProcessExecutionResult(terminationStatus: status, output: "", timedOut: false)
        )
    }
}

final class FakeProcessRunner: SSHProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var launches = 0
    private var processes: [String: FakeManagedProcess] = [:]
    private var capturedArguments: [[String]] = []
    private var capturedEnvironments: [[String: String]] = []

    var adoptedPID: Int32?
    var launchBehavior = FakeLaunchBehavior.ready
    var exitBehavior = FakeExitBehavior.graceful
    var terminateCompletes = true
    var checkOutputIncludesPID = true

    var launchCount: Int {
        lock.withLock { launches }
    }

    var lastProcess: FakeManagedProcess? {
        lock.withLock { processes.values.max { $0.processIdentifier < $1.processIdentifier } }
    }

    var lastArguments: [String] {
        lock.withLock { capturedArguments.last ?? [] }
    }

    var lastEnvironment: [String: String] {
        lock.withLock { capturedEnvironments.last ?? [:] }
    }

    func launch(
        executableURL: URL,
        arguments: [String],
        environmentOverrides: [String: String],
        logURL: URL,
        terminationHandler: @escaping @Sendable (ProcessExecutionResult) -> Void
    ) throws -> any ManagedSSHProcess {
        lock.withLock {
            capturedArguments.append(arguments)
            capturedEnvironments.append(environmentOverrides)
        }
        if case .throwing = launchBehavior {
            throw FakeRunnerError.launchFailed
        }

        let socketURL = URL(fileURLWithPath: argument(after: "-S", in: arguments) ?? "/tmp/missing")
        FileManager.default.createFile(atPath: socketURL.path, contents: Data())
        let pid = lock.withLock { () -> Int32 in
            launches += 1
            return Int32(10_000 + launches)
        }
        let process = FakeManagedProcess(
            processIdentifier: pid,
            socketURL: socketURL,
            terminateCompletes: terminateCompletes,
            terminationHandler: terminationHandler
        )
        record(process: process, socketURL: socketURL, behavior: launchBehavior)
        return process
    }

    func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessExecutionResult {
        if arguments.contains("exit") {
            let socketPath = argument(after: "-S", in: arguments) ?? ""
            let process = lock.withLock { processes[socketPath] }
            switch exitBehavior {
            case .graceful:
                process?.complete(status: 0)
                return ProcessExecutionResult(
                    terminationStatus: 0,
                    output: "Exit request sent.\n",
                    timedOut: false
                )
            case .ignored:
                return ProcessExecutionResult(
                    terminationStatus: 0,
                    output: "Exit request sent.\n",
                    timedOut: false
                )
            case .failure:
                return ProcessExecutionResult(
                    terminationStatus: 255,
                    output: "Control command failed.\n",
                    timedOut: false
                )
            }
        }
        let socketPath = argument(after: "-S", in: arguments) ?? ""
        guard FileManager.default.fileExists(atPath: socketPath) else {
            return ProcessExecutionResult(terminationStatus: 255, output: "No control socket\n", timedOut: false)
        }
        let pid = adoptedPID ?? Int32(10_000 + max(launchCount, 1))
        return ProcessExecutionResult(
            terminationStatus: 0,
            output: checkOutputIncludesPID
                ? "Master running (pid=\(pid))\n"
                : "Master running\n",
            timedOut: false
        )
    }

    private func record(
        process: FakeManagedProcess,
        socketURL: URL,
        behavior: FakeLaunchBehavior
    ) {
        lock.withLock { processes[socketURL.path] = process }
        if case .immediateFailure(let status) = behavior {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.005) {
                process.complete(status: status)
            }
        }
    }

    private func argument(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else {
            return nil
        }
        return arguments[index + 1]
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
