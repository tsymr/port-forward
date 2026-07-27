import Darwin
import Foundation
import XCTest
@testable import PortForward

final class RepositoryTests: XCTestCase {
    func testRoundTripPreservesOrderAndUsesPrivatePermissions() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("tunnels.json")
        let repository = JSONTunnelRepository(fileURL: fileURL)
        let first = TunnelConfiguration(
            id: UUID(),
            name: "第二",
            sshHost: "two.example.com",
            sshUser: "user",
            sortOrder: 1
        )
        let second = TunnelConfiguration(
            id: UUID(),
            name: "第一",
            sshHost: "one.example.com",
            sshUser: "user",
            sortOrder: 0
        )

        try await repository.save([first, second])
        let loaded = try await repository.load()
        XCTAssertEqual(loaded.map(\.id), [second.id, first.id])

        var info = stat()
        XCTAssertEqual(stat(fileURL.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IRWXG, 0)
        XCTAssertEqual(info.st_mode & S_IRWXO, 0)
        XCTAssertEqual(info.st_mode & S_IRWXU, S_IRUSR | S_IWUSR)

        var directoryInfo = stat()
        XCTAssertEqual(stat(directory.path, &directoryInfo), 0)
        XCTAssertEqual(directoryInfo.st_mode & S_IRWXG, 0)
        XCTAssertEqual(directoryInfo.st_mode & S_IRWXO, 0)
        XCTAssertEqual(directoryInfo.st_mode & S_IRWXU, S_IRWXU)

        try await repository.save([first])
        let replaced = try await repository.load()
        XCTAssertEqual(replaced.map(\.id), [first.id])
        let temporaryFiles = try FileManager.default.contentsOfDirectory(
            atPath: directory.path
        ).filter { $0.hasSuffix(".tmp") }
        XCTAssertTrue(temporaryFiles.isEmpty)
    }

    func testUnknownSchemaIsRejected() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("tunnels.json")
        try Data(#"{"schema_version":99,"tunnels":[]}"#.utf8).write(to: fileURL)
        let repository = JSONTunnelRepository(fileURL: fileURL)

        do {
            _ = try await repository.load()
            XCTFail("应拒绝未知 schema")
        } catch {
            XCTAssertEqual(error as? TunnelRepositoryError, .unsupportedSchema(99))
        }
    }

    func testLogClearRemovesContentsAndRotatedBackup() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = try makePaths(root: directory)
        let store = TunnelLogStore(paths: paths)
        let id = UUID()

        _ = try await store.prepareForLaunch(id: id, header: "before\n")
        XCTAssertTrue(
            FileManager.default.createFile(
                atPath: paths.rotatedLogURL(for: id).path,
                contents: Data("backup".utf8)
            )
        )
        try await store.clear(id: id)

        let clearedLog = try await store.tail(id: id)
        XCTAssertEqual(clearedLog, "")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: paths.rotatedLogURL(for: id).path)
        )
        var info = stat()
        XCTAssertEqual(stat(paths.logURL(for: id).path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IRWXU, S_IRUSR | S_IWUSR)
        XCTAssertEqual(info.st_mode & (S_IRWXG | S_IRWXO), 0)
    }

    func testLogRotatesAtFiveMiBAndKeepsOneBackup() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = try makePaths(root: directory)
        let store = TunnelLogStore(paths: paths)
        let id = UUID()
        let original = Data(repeating: 0x61, count: TunnelLogStore.maximumLogSize)
        try original.write(to: paths.logURL(for: id))

        _ = try await store.prepareForLaunch(id: id, header: "new log\n")

        let backupSize = try FileManager.default.attributesOfItem(
            atPath: paths.rotatedLogURL(for: id).path
        )[.size] as? NSNumber
        XCTAssertEqual(backupSize?.intValue, TunnelLogStore.maximumLogSize)
        let currentLog = try await store.tail(id: id)
        XCTAssertEqual(currentLog, "new log\n")
    }

    func testStaleAskPassCleanupKeepsControlSockets() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = try makePaths(root: directory)
        let askPass = paths.runtimeDirectory.appendingPathComponent("ask-stale.sock")
        let control = paths.runtimeDirectory.appendingPathComponent("ctl-valid.sock")
        XCTAssertTrue(FileManager.default.createFile(atPath: askPass.path, contents: Data()))
        XCTAssertTrue(FileManager.default.createFile(atPath: control.path, contents: Data()))

        try paths.removeStaleAskPassSockets()

        XCTAssertFalse(FileManager.default.fileExists(atPath: askPass.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: control.path))
    }

    func testSingleInstanceLockRejectsSecondOwner() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockURL = directory.appendingPathComponent("instance.lock")
        let first = try SingleInstanceLock(lockFileURL: lockURL)

        try withExtendedLifetime(first) {
            XCTAssertThrowsError(try SingleInstanceLock(lockFileURL: lockURL)) { error in
                guard case SingleInstanceError.alreadyRunning = error else {
                    return XCTFail("第二个持有者应收到 alreadyRunning")
                }
            }
        }
    }

    @MainActor
    func testPasswordStaysOutOfJSONAndMockKeychainLifecycle() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = try makePaths(root: directory)
        let repository = JSONTunnelRepository(fileURL: paths.configurationFile)
        let credentials = MemoryCredentialStore()
        let logStore = TunnelLogStore(paths: paths)
        let runtime = TunnelRuntimeManager(
            paths: paths,
            credentials: credentials,
            logStore: logStore,
            processRunner: FakeProcessRunner(),
            networkStatus: FixedNetworkStatus(),
            askPassExecutableURL: URL(fileURLWithPath: "/usr/bin/true"),
            reconnectPolicy: ReconnectPolicy(delays: [0])
        )
        let model = AppModel(
            repository: repository,
            credentials: credentials,
            logStore: logStore,
            runtime: runtime,
            paths: paths
        )
        let tunnel = TunnelConfiguration(
            sshHost: "example.com",
            sshUser: "user",
            authentication: .password
        )
        let secret = "never-write-this-password"

        let didCreate = await model.saveTunnel(tunnel, password: secret, isNew: true)
        XCTAssertTrue(didCreate)
        XCTAssertEqual(try credentials.password(for: tunnel.id), secret)
        let persisted = try String(contentsOf: paths.configurationFile, encoding: .utf8)
        XCTAssertFalse(persisted.contains(secret))

        var edited = tunnel
        edited.name = "更新后"
        let didUpdate = await model.saveTunnel(edited, password: nil, isNew: false)
        XCTAssertTrue(didUpdate)
        XCTAssertEqual(try credentials.password(for: tunnel.id), secret)

        await model.deleteTunnel(edited)
        XCTAssertNil(try credentials.password(for: tunnel.id))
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
}
