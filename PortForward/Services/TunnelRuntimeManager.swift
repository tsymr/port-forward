import Darwin
import Foundation

struct TunnelRuntimeEvent: Sendable {
    let id: UUID
    let state: TunnelRuntimeState
}

struct TunnelRuntimeTiming: Sendable {
    static let production = TunnelRuntimeTiming(
        readinessTimeout: 15,
        stopGracePeriod: 5,
        terminationGracePeriod: 1,
        pollInterval: 0.1,
        networkPollInterval: 0.5
    )

    let readinessTimeout: TimeInterval
    let stopGracePeriod: TimeInterval
    let terminationGracePeriod: TimeInterval
    let pollInterval: TimeInterval
    let networkPollInterval: TimeInterval
}

actor TunnelRuntimeManager {
    nonisolated let events: AsyncStream<TunnelRuntimeEvent>

    private let eventContinuation: AsyncStream<TunnelRuntimeEvent>.Continuation
    private let paths: RuntimePaths
    private let credentials: any CredentialStore
    private let logStore: TunnelLogStore
    private let commandBuilder: SSHCommandBuilder
    private let processRunner: any SSHProcessRunning
    private let networkStatus: any NetworkStatusProviding
    private let askPassExecutableURL: URL
    private let reconnectPolicy: ReconnectPolicy
    private let timing: TunnelRuntimeTiming

    private var configurations: [UUID: TunnelConfiguration] = [:]
    private var states: [UUID: TunnelRuntimeState] = [:]
    private var sessions: [UUID: Session] = [:]
    private var desiredRunning: Set<UUID> = []
    private var reconnectTasks: [UUID: Task<Void, Never>] = [:]
    private var reconnectAttempts: [UUID: Int] = [:]
    private var fastFailures: [UUID: [Date]] = [:]

    init(
        paths: RuntimePaths,
        credentials: any CredentialStore,
        logStore: TunnelLogStore,
        commandBuilder: SSHCommandBuilder = SSHCommandBuilder(),
        processRunner: any SSHProcessRunning = SystemSSHProcessRunner(),
        networkStatus: any NetworkStatusProviding = NetworkStatusMonitor(),
        askPassExecutableURL: URL,
        reconnectPolicy: ReconnectPolicy = .standard,
        timing: TunnelRuntimeTiming = .production
    ) {
        let stream = AsyncStream.makeStream(of: TunnelRuntimeEvent.self)
        self.events = stream.stream
        self.eventContinuation = stream.continuation
        self.paths = paths
        self.credentials = credentials
        self.logStore = logStore
        self.commandBuilder = commandBuilder
        self.processRunner = processRunner
        self.networkStatus = networkStatus
        self.askPassExecutableURL = askPassExecutableURL
        self.reconnectPolicy = reconnectPolicy
        self.timing = timing
    }

    func bootstrap(with tunnels: [TunnelConfiguration]) async {
        replaceConfigurations(tunnels)
        removeUnreferencedControlSockets(validIDs: Set(tunnels.map(\.id)))

        for tunnel in tunnels {
            let controlSocket = paths.controlSocketURL(for: tunnel.id)
            if let status = await controlStatus(for: tunnel, controlSocketURL: controlSocket) {
                desiredRunning.insert(tunnel.id)
                emit(
                    .running(pid: status.pid, startedAt: Date()),
                    for: tunnel.id
                )
            } else {
                removeStaleSocket(at: controlSocket)
                emit(.stopped, for: tunnel.id)
            }
        }

        for tunnel in tunnels where tunnel.autoStart && states[tunnel.id]?.isRunning != true {
            await start(tunnel, manual: false)
        }
    }

    func replaceConfigurations(_ tunnels: [TunnelConfiguration]) {
        configurations = Dictionary(uniqueKeysWithValues: tunnels.map { ($0.id, $0) })
        let validIDs = Set(configurations.keys)
        for id in states.keys where !validIDs.contains(id) {
            states.removeValue(forKey: id)
            desiredRunning.remove(id)
            reconnectTasks.removeValue(forKey: id)?.cancel()
        }
    }

    func state(for id: UUID) -> TunnelRuntimeState {
        states[id] ?? .stopped
    }

    func start(_ tunnel: TunnelConfiguration, manual: Bool = true) async {
        configurations[tunnel.id] = tunnel
        if manual {
            fastFailures[tunnel.id] = []
            reconnectAttempts[tunnel.id] = 0
        }
        desiredRunning.insert(tunnel.id)
        reconnectTasks.removeValue(forKey: tunnel.id)?.cancel()
        await launch(tunnel, isReconnect: !manual)
    }

    func stop(id: UUID) async {
        desiredRunning.remove(id)
        reconnectTasks.removeValue(forKey: id)?.cancel()
        reconnectAttempts[id] = 0
        fastFailures[id] = []

        guard let configuration = configurations[id] else {
            emit(.stopped, for: id)
            return
        }

        emit(.stopping, for: id)
        let session = sessions.removeValue(forKey: id)
        session?.broker?.stop()
        let controlSocket = paths.controlSocketURL(for: id)

        _ = try? await processRunner.run(
            executableURL: commandBuilder.sshExecutableURL,
            arguments: commandBuilder.controlArguments(
                .exit,
                for: configuration,
                controlSocketURL: controlSocket
            ),
            timeout: 3
        )

        if let process = session?.process {
            let deadline = Date().addingTimeInterval(timing.stopGracePeriod)
            while process.isRunning && Date() < deadline {
                await sleepForPollingInterval()
            }
            if process.isRunning {
                process.terminate()
                let terminationDeadline = Date().addingTimeInterval(timing.terminationGracePeriod)
                while process.isRunning && Date() < terminationDeadline {
                    await sleepForPollingInterval()
                }
                if process.isRunning {
                    process.forceTerminate()
                }
            }
        }

        if session == nil {
            let deadline = Date().addingTimeInterval(timing.stopGracePeriod)
            while Date() < deadline,
                  await controlStatus(for: configuration, controlSocketURL: controlSocket) != nil
            {
                await sleepForPollingInterval()
            }
            if await controlStatus(for: configuration, controlSocketURL: controlSocket) != nil {
                let message = "SSH 控制连接未在 5 秒内退出"
                try? await logStore.append(
                    "==== \(message) \(timestamp()) ====\n",
                    for: id
                )
                emit(.failed(message: message), for: id)
                return
            }
        }

        removeStaleSocket(at: controlSocket)
        try? await logStore.append(
            "==== 已停止 \(timestamp()) ====\n",
            for: id
        )
        emit(.stopped, for: id)
    }

    func stopAll() async {
        for id in configurations.keys {
            if states[id]?.isActive == true || states[id]?.isRunning == true {
                await stop(id: id)
            }
        }
    }

    func refresh(with tunnels: [TunnelConfiguration]) async {
        replaceConfigurations(tunnels)
        for tunnel in tunnels {
            guard states[tunnel.id]?.isRunning == true else { continue }
            let controlSocket = paths.controlSocketURL(for: tunnel.id)
            if await controlStatus(for: tunnel, controlSocketURL: controlSocket) == nil {
                let session = sessions.removeValue(forKey: tunnel.id)
                session?.broker?.stop()
                removeStaleSocket(at: controlSocket)
                await handleUnexpectedExit(
                    tunnel: tunnel,
                    runtime: session.map { Date().timeIntervalSince($0.startedAt) } ?? 0,
                    message: "SSH 控制连接已断开"
                )
            }
        }
    }

    func clearLog(id: UUID) async throws {
        if let process = sessions[id]?.process, process.isRunning {
            try process.clearLog()
            await logStore.deleteRotatedBackup(id: id)
        } else {
            try await logStore.clear(id: id)
        }
    }

    private func launch(_ tunnel: TunnelConfiguration, isReconnect: Bool) async {
        switch states[tunnel.id] {
        case .starting?, .running?, .stopping?:
            return
        default:
            break
        }

        let generation = UUID()
        let controlSocket = paths.controlSocketURL(for: tunnel.id)
        if let status = await controlStatus(for: tunnel, controlSocketURL: controlSocket) {
            emit(.running(pid: status.pid, startedAt: Date()), for: tunnel.id)
            return
        }
        removeStaleSocket(at: controlSocket)
        emit(.starting, for: tunnel.id)

        var pendingBroker: AskPassBroker?
        do {
            let arguments = try commandBuilder.startArguments(
                for: tunnel,
                controlSocketURL: controlSocket
            )
            let environmentAndBroker = try makeAskPassEnvironment(for: tunnel)
            pendingBroker = environmentAndBroker?.broker
            let header = """

            ==== 启动 \(timestamp()) \(tunnel.displayName) ====
            \(tunnel.mode.title)：\(tunnel.forwardingSummary)

            """
            let logURL = try await logStore.prepareForLaunch(id: tunnel.id, header: header)

            let process = try processRunner.launch(
                executableURL: commandBuilder.sshExecutableURL,
                arguments: arguments,
                environmentOverrides: environmentAndBroker?.variables ?? [:],
                logURL: logURL
            ) { [weak self] result in
                Task {
                    await self?.processTerminated(
                        id: tunnel.id,
                        generation: generation,
                        result: result
                    )
                }
            }
            let session = Session(
                generation: generation,
                configuration: tunnel,
                process: process,
                broker: environmentAndBroker?.broker,
                startedAt: Date()
            )
            sessions[tunnel.id] = session
            pendingBroker = nil

            let ready = await waitUntilReady(
                tunnel: tunnel,
                controlSocketURL: controlSocket,
                generation: generation
            )
            guard sessions[tunnel.id]?.generation == generation else {
                return
            }
            if ready {
                sessions[tunnel.id]?.broker?.stop()
                sessions[tunnel.id]?.broker = nil
                emit(
                    .running(pid: process.processIdentifier, startedAt: session.startedAt),
                    for: tunnel.id
                )
            } else {
                sessions.removeValue(forKey: tunnel.id)?.broker?.stop()
                process.terminate()
                try? await Task.sleep(for: .seconds(1))
                if process.isRunning {
                    process.forceTerminate()
                }
                removeStaleSocket(at: controlSocket)
                await handleUnexpectedExit(
                    tunnel: tunnel,
                    runtime: Date().timeIntervalSince(session.startedAt),
                    message: "SSH 未在 15 秒内完成端口转发"
                )
            }
        } catch {
            pendingBroker?.stop()
            await handleLaunchFailure(
                tunnel: tunnel,
                message: error.localizedDescription,
                isReconnect: isReconnect
            )
        }
    }

    private func waitUntilReady(
        tunnel: TunnelConfiguration,
        controlSocketURL: URL,
        generation: UUID
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timing.readinessTimeout)
        while Date() < deadline {
            guard sessions[tunnel.id]?.generation == generation,
                  sessions[tunnel.id]?.process.isRunning == true
            else {
                return false
            }
            if await controlStatus(for: tunnel, controlSocketURL: controlSocketURL) != nil {
                return true
            }
            await sleepForPollingInterval()
        }
        return false
    }

    private func processTerminated(
        id: UUID,
        generation: UUID,
        result: ProcessExecutionResult
    ) async {
        guard let session = sessions[id], session.generation == generation else {
            return
        }
        sessions.removeValue(forKey: id)
        session.broker?.stop()
        removeStaleSocket(at: paths.controlSocketURL(for: id))
        let message = "ssh 退出，状态码 \(result.terminationStatus)"
        try? await logStore.append(
            "==== \(message) \(timestamp()) ====\n",
            for: id
        )

        guard desiredRunning.contains(id) else {
            emit(.stopped, for: id)
            return
        }
        await handleUnexpectedExit(
            tunnel: session.configuration,
            runtime: Date().timeIntervalSince(session.startedAt),
            message: message
        )
    }

    private func handleLaunchFailure(
        tunnel: TunnelConfiguration,
        message: String,
        isReconnect: Bool
    ) async {
        try? await logStore.append(
            "==== 启动失败：\(message) \(timestamp()) ====\n",
            for: tunnel.id
        )
        guard desiredRunning.contains(tunnel.id),
              tunnel.autoReconnect,
              isReconnect
        else {
            desiredRunning.remove(tunnel.id)
            emit(.failed(message: message), for: tunnel.id)
            return
        }
        await scheduleReconnect(for: tunnel, runtime: 0, message: message)
    }

    private func handleUnexpectedExit(
        tunnel: TunnelConfiguration,
        runtime: TimeInterval,
        message: String
    ) async {
        guard desiredRunning.contains(tunnel.id), tunnel.autoReconnect else {
            desiredRunning.remove(tunnel.id)
            emit(.failed(message: message), for: tunnel.id)
            return
        }
        await scheduleReconnect(for: tunnel, runtime: runtime, message: message)
    }

    private func scheduleReconnect(
        for tunnel: TunnelConfiguration,
        runtime: TimeInterval,
        message: String
    ) async {
        let now = Date()
        if runtime >= 60 {
            reconnectAttempts[tunnel.id] = 0
            fastFailures[tunnel.id] = []
        } else {
            var failures = fastFailures[tunnel.id, default: []]
                .filter { now.timeIntervalSince($0) <= 60 }
            failures.append(now)
            fastFailures[tunnel.id] = failures
            if failures.count >= 3 {
                desiredRunning.remove(tunnel.id)
                reconnectTasks.removeValue(forKey: tunnel.id)?.cancel()
                emit(.reconnectPaused(message: "\(message)；60 秒内连续失败 3 次"), for: tunnel.id)
                return
            }
        }

        let attempt = reconnectAttempts[tunnel.id, default: 0] + 1
        reconnectAttempts[tunnel.id] = attempt
        let delay = reconnectPolicy.delay(forAttempt: attempt)
        let nextAttempt = now.addingTimeInterval(delay)
        emit(
            .waitingToReconnect(
                attempt: attempt,
                nextAttempt: nextAttempt,
                message: networkStatus.isNetworkAvailable ? message : "等待网络恢复"
            ),
            for: tunnel.id
        )

        reconnectTasks.removeValue(forKey: tunnel.id)?.cancel()
        reconnectTasks[tunnel.id] = Task { [weak self] in
            guard let self else { return }
            let completed = await self.waitForReconnectDelay(
                id: tunnel.id,
                attempt: attempt,
                delay: delay,
                message: message
            )
            guard completed else { return }
            await self.performReconnect(id: tunnel.id)
        }
    }

    private func waitForReconnectDelay(
        id: UUID,
        attempt: Int,
        delay: TimeInterval,
        message: String
    ) async -> Bool {
        var remaining = delay
        var wasOnline = networkStatus.isNetworkAvailable

        while remaining > 0 {
            guard !Task.isCancelled, desiredRunning.contains(id) else {
                return false
            }

            let isOnline = networkStatus.isNetworkAvailable
            if isOnline != wasOnline {
                emit(
                    .waitingToReconnect(
                        attempt: attempt,
                        nextAttempt: Date().addingTimeInterval(remaining),
                        message: isOnline ? message : "等待网络恢复"
                    ),
                    for: id
                )
                wasOnline = isOnline
            }

            let interval = min(timing.networkPollInterval, remaining)
            try? await Task.sleep(for: .seconds(interval))
            guard !Task.isCancelled else { return false }
            if isOnline && networkStatus.isNetworkAvailable {
                remaining -= interval
            }
        }
        return !Task.isCancelled && desiredRunning.contains(id)
    }

    private func performReconnect(id: UUID) async {
        reconnectTasks.removeValue(forKey: id)
        guard desiredRunning.contains(id), let tunnel = configurations[id] else {
            return
        }
        await launch(tunnel, isReconnect: true)
    }

    private func makeAskPassEnvironment(for tunnel: TunnelConfiguration) throws -> AskPassEnvironment? {
        guard tunnel.authentication == .password else {
            return nil
        }
        guard let password = try credentials.password(for: tunnel.id), !password.isEmpty else {
            throw TunnelRuntimeError.missingPassword
        }
        guard FileManager.default.isExecutableFile(atPath: askPassExecutableURL.path) else {
            throw TunnelRuntimeError.askPassHelperMissing(askPassExecutableURL.path)
        }
        let broker = AskPassBroker(socketURL: paths.askPassSocketURL(), password: password)
        return try broker.start(askPassExecutableURL: askPassExecutableURL)
    }

    private func controlStatus(
        for tunnel: TunnelConfiguration,
        controlSocketURL: URL
    ) async -> ControlStatus? {
        guard FileManager.default.fileExists(atPath: controlSocketURL.path),
              let arguments = try? commandBuilder.controlArguments(
                  .check,
                  for: tunnel,
                  controlSocketURL: controlSocketURL
              ),
              let result = try? await processRunner.run(
                  executableURL: commandBuilder.sshExecutableURL,
                  arguments: arguments,
                  timeout: 3
              ),
              result.succeeded
        else {
            return nil
        }
        return ControlStatus(pid: parsePID(from: result.output))
    }

    private func parsePID(from output: String) -> Int32? {
        guard let range = output.range(of: #"pid=\d+"#, options: .regularExpression) else {
            return nil
        }
        return Int32(output[range].dropFirst(4))
    }

    private func emit(_ state: TunnelRuntimeState, for id: UUID) {
        states[id] = state
        eventContinuation.yield(TunnelRuntimeEvent(id: id, state: state))
    }

    private func removeStaleSocket(at url: URL) {
        unlink(url.path)
    }

    private func removeUnreferencedControlSockets(validIDs: Set<UUID>) {
        let validPaths = Set(
            validIDs.map { paths.controlSocketURL(for: $0).standardizedFileURL.path }
        )
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: paths.runtimeDirectory,
            includingPropertiesForKeys: nil
        ) else {
            return
        }
        for url in contents
        where url.lastPathComponent.hasPrefix("ctl-")
            && url.pathExtension == "sock"
            && !validPaths.contains(url.standardizedFileURL.path)
        {
            removeStaleSocket(at: url)
        }
    }

    private func sleepForPollingInterval() async {
        try? await Task.sleep(for: .seconds(timing.pollInterval))
    }

    private func timestamp() -> String {
        Date.now.formatted(
            .dateTime
                .year().month().day()
                .hour().minute().second()
                .locale(Locale(identifier: "zh_CN"))
        )
    }
}

private struct ControlStatus {
    let pid: Int32?
}

private struct Session {
    let generation: UUID
    let configuration: TunnelConfiguration
    let process: any ManagedSSHProcess
    var broker: AskPassBroker?
    let startedAt: Date
}

enum TunnelRuntimeError: LocalizedError {
    case missingPassword
    case askPassHelperMissing(String)

    var errorDescription: String? {
        switch self {
        case .missingPassword:
            "缺少密码，请编辑规则并保存密码"
        case .askPassHelperMissing(let path):
            "找不到 AskPass 辅助程序：\(path)"
        }
    }
}
