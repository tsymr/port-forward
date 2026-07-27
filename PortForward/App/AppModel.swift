import AppKit
import Foundation
import ServiceManagement

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var tunnels: [TunnelConfiguration] = []
    @Published private(set) var runtimeStates: [UUID: TunnelRuntimeState] = [:]
    @Published var selectedTunnelID: UUID?
    @Published var editorContext: TunnelEditorContext?
    @Published var presentedError: PresentedError?
    @Published private(set) var isLoaded = false
    @Published private(set) var launchAtLoginStatus = SMAppService.mainApp.status

    private let repository: any TunnelRepository
    private let credentials: any CredentialStore
    private let logStore: TunnelLogStore
    private let runtime: TunnelRuntimeManager
    private let paths: RuntimePaths
    private let instanceLock: SingleInstanceLock?
    private let startupError: Error?

    private var eventTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?

    static func production() -> AppModel {
        do {
            let paths = try RuntimePaths.production()
            let lock = try SingleInstanceLock(
                lockFileURL: paths.applicationSupportDirectory.appendingPathComponent(".instance.lock")
            )
            try paths.removeStaleAskPassSockets()
            return make(paths: paths, instanceLock: lock, startupError: nil)
        } catch {
            let fallbackRoot = URL(
                fileURLWithPath: NSTemporaryDirectory(),
                isDirectory: true
            ).appendingPathComponent("PortForward-Fallback", isDirectory: true)
            try? FileManager.default.createDirectory(
                at: fallbackRoot,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let paths = RuntimePaths(
                applicationSupportDirectory: fallbackRoot,
                configurationFile: fallbackRoot.appendingPathComponent("tunnels.json"),
                logsDirectory: fallbackRoot.appendingPathComponent("Logs", isDirectory: true),
                runtimeDirectory: fallbackRoot.appendingPathComponent("Runtime", isDirectory: true)
            )
            try? FileManager.default.createDirectory(
                at: paths.logsDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.createDirectory(
                at: paths.runtimeDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            return make(paths: paths, instanceLock: nil, startupError: error)
        }
    }

    private static func make(
        paths: RuntimePaths,
        instanceLock: SingleInstanceLock?,
        startupError: Error?
    ) -> AppModel {
        let credentialStore = KeychainCredentialStore()
        let logStore = TunnelLogStore(paths: paths)
        let runtime = TunnelRuntimeManager(
            paths: paths,
            credentials: credentialStore,
            logStore: logStore,
            askPassExecutableURL: resolveAskPassExecutable()
        )
        return AppModel(
            repository: JSONTunnelRepository(fileURL: paths.configurationFile),
            credentials: credentialStore,
            logStore: logStore,
            runtime: runtime,
            paths: paths,
            instanceLock: instanceLock,
            startupError: startupError
        )
    }

    init(
        repository: any TunnelRepository,
        credentials: any CredentialStore,
        logStore: TunnelLogStore,
        runtime: TunnelRuntimeManager,
        paths: RuntimePaths,
        instanceLock: SingleInstanceLock? = nil,
        startupError: Error? = nil
    ) {
        self.repository = repository
        self.credentials = credentials
        self.logStore = logStore
        self.runtime = runtime
        self.paths = paths
        self.instanceLock = instanceLock
        self.startupError = startupError
    }

    deinit {
        eventTask?.cancel()
        refreshTask?.cancel()
    }

    var selectedTunnel: TunnelConfiguration? {
        guard let selectedTunnelID else { return nil }
        return tunnels.first { $0.id == selectedTunnelID }
    }

    var runningCount: Int {
        runtimeStates.values.filter(\.isRunning).count
    }

    var hasActiveTunnels: Bool {
        runtimeStates.values.contains { $0.isActive || $0.isRunning }
    }

    var dataDirectoryPath: String {
        paths.applicationSupportDirectory.path
    }

    func load() async {
        guard !isLoaded else { return }
        if let startupError {
            present(startupError)
            isLoaded = true
            return
        }

        eventTask = Task { [weak self] in
            guard let self else { return }
            for await event in runtime.events {
                guard !Task.isCancelled else { return }
                runtimeStates[event.id] = event.state
            }
        }

        do {
            tunnels = try await repository.load()
            normalizeSelection()
            await runtime.bootstrap(with: tunnels)
            beginRuntimeRefresh()
            isLoaded = true
        } catch {
            present(error)
            isLoaded = true
        }
    }

    func state(for id: UUID) -> TunnelRuntimeState {
        runtimeStates[id] ?? .stopped
    }

    func presentNewTunnel() {
        var configuration = TunnelConfiguration()
        configuration.sortOrder = tunnels.count
        editorContext = TunnelEditorContext(configuration: configuration, isNew: true)
    }

    func presentEditTunnel(_ tunnel: TunnelConfiguration) {
        guard state(for: tunnel.id).canEdit else {
            presentMessage("请先停止隧道，再编辑配置")
            return
        }
        editorContext = TunnelEditorContext(configuration: tunnel, isNew: false)
    }

    func saveTunnel(
        _ configuration: TunnelConfiguration,
        password: String?,
        isNew: Bool
    ) async -> Bool {
        do {
            let validated = try configuration.validated()
            try TunnelConflictDetector.validate(validated, among: tunnels)
            if !isNew, !state(for: validated.id).canEdit {
                throw AppModelError.tunnelMustBeStopped
            }

            let previousTunnels = tunnels
            let previousPassword = try credentials.password(for: validated.id)
            try updateCredential(
                for: validated,
                submittedPassword: password,
                isNew: isNew,
                previousPassword: previousPassword
            )

            if let index = tunnels.firstIndex(where: { $0.id == validated.id }) {
                tunnels[index] = validated
            } else {
                var copy = validated
                copy.sortOrder = tunnels.count
                tunnels.append(copy)
            }
            normalizeSortOrder()

            do {
                try await repository.save(tunnels)
                await runtime.replaceConfigurations(tunnels)
                selectedTunnelID = validated.id
                editorContext = nil
                return true
            } catch {
                tunnels = previousTunnels
                try? restoreCredential(previousPassword, for: validated.id)
                throw error
            }
        } catch {
            present(error)
            return false
        }
    }

    func deleteTunnel(_ tunnel: TunnelConfiguration) async {
        guard state(for: tunnel.id).canEdit else {
            presentMessage("请先停止隧道，再删除配置")
            return
        }

        let previousTunnels = tunnels
        do {
            let previousPassword = try credentials.password(for: tunnel.id)
            try credentials.deletePassword(for: tunnel.id)
            tunnels.removeAll { $0.id == tunnel.id }
            normalizeSortOrder()
            do {
                try await repository.save(tunnels)
            } catch {
                tunnels = previousTunnels
                try? restoreCredential(previousPassword, for: tunnel.id)
                throw error
            }
            await logStore.delete(id: tunnel.id)
            try? FileManager.default.removeItem(at: paths.controlSocketURL(for: tunnel.id))
            await runtime.replaceConfigurations(tunnels)
            runtimeStates.removeValue(forKey: tunnel.id)
            normalizeSelection()
        } catch {
            present(error)
        }
    }

    func moveTunnels(from offsets: IndexSet, to destination: Int) async {
        let previous = tunnels
        tunnels.move(fromOffsets: offsets, toOffset: destination)
        normalizeSortOrder()
        do {
            try await repository.save(tunnels)
            await runtime.replaceConfigurations(tunnels)
        } catch {
            tunnels = previous
            present(error)
        }
    }

    func start(_ tunnel: TunnelConfiguration) async {
        do {
            let validated = try tunnel.validated()
            try TunnelConflictDetector.validate(validated, among: tunnels)
            await runtime.start(validated)
        } catch {
            present(error)
        }
    }

    func stop(_ tunnel: TunnelConfiguration) async {
        await runtime.stop(id: tunnel.id)
    }

    func toggle(_ tunnel: TunnelConfiguration) async {
        if state(for: tunnel.id).isActive || state(for: tunnel.id).isRunning {
            await stop(tunnel)
        } else {
            await start(tunnel)
        }
    }

    func startAll() async {
        for tunnel in tunnels where !state(for: tunnel.id).isActive {
            await start(tunnel)
        }
    }

    func stopAll() async {
        await runtime.stopAll()
    }

    func loadLog(for id: UUID) async -> String {
        do {
            return try await logStore.tail(id: id)
        } catch {
            present(error)
            return ""
        }
    }

    func clearLog(for id: UUID) async {
        do {
            try await runtime.clearLog(id: id)
        } catch {
            present(error)
        }
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLoginStatus = SMAppService.mainApp.status
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status == .notRegistered {
                    try SMAppService.mainApp.register()
                }
            } else if SMAppService.mainApp.status != .notRegistered {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLoginStatus()
        } catch {
            refreshLaunchAtLoginStatus()
            present(error)
        }
    }

    func presentMessage(_ message: String) {
        presentedError = PresentedError(message: message)
    }

    private func updateCredential(
        for configuration: TunnelConfiguration,
        submittedPassword: String?,
        isNew: Bool,
        previousPassword: String?
    ) throws {
        switch configuration.authentication {
        case .key:
            try credentials.deletePassword(for: configuration.id)
        case .password:
            let password = submittedPassword ?? ""
            if !password.isEmpty {
                try credentials.save(password: password, for: configuration.id)
            } else if isNew || previousPassword == nil {
                throw AppModelError.passwordRequired
            }
        }
    }

    private func restoreCredential(_ password: String?, for id: UUID) throws {
        if let password {
            try credentials.save(password: password, for: id)
        } else {
            try credentials.deletePassword(for: id)
        }
    }

    private func normalizeSortOrder() {
        for index in tunnels.indices {
            tunnels[index].sortOrder = index
        }
    }

    private func normalizeSelection() {
        if let selectedTunnelID, tunnels.contains(where: { $0.id == selectedTunnelID }) {
            return
        }
        selectedTunnelID = tunnels.first?.id
    }

    private func beginRuntimeRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard let self, !Task.isCancelled else { return }
                await runtime.refresh(with: tunnels)
            }
        }
    }

    private func present(_ error: Error) {
        presentedError = PresentedError(message: error.localizedDescription)
    }

    private static func resolveAskPassExecutable() -> URL {
        let embedded = Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Helpers", isDirectory: true)
            .appendingPathComponent("PortForwardAskPass")
        if FileManager.default.isExecutableFile(atPath: embedded.path) {
            return embedded
        }
        if let executable = Bundle.main.executableURL {
            let sibling = executable
                .deletingLastPathComponent()
                .appendingPathComponent("PortForwardAskPass")
            if FileManager.default.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }
        return embedded
    }
}

struct TunnelEditorContext: Identifiable {
    let id = UUID()
    let configuration: TunnelConfiguration
    let isNew: Bool
}

struct PresentedError: Identifiable {
    let id = UUID()
    let message: String
}

enum AppModelError: LocalizedError {
    case tunnelMustBeStopped
    case passwordRequired

    var errorDescription: String? {
        switch self {
        case .tunnelMustBeStopped:
            "运行中的隧道不能修改"
        case .passwordRequired:
            "密码认证必须填写密码"
        }
    }
}
