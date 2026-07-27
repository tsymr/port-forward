import XCTest
@testable import PortForward

final class CoreTests: XCTestCase {
    func testLocalForwardArguments() throws {
        let configuration = TunnelConfiguration(
            name: "开发服务",
            mode: .local,
            sshHost: "example.com",
            sshPort: 2222,
            sshUser: "developer",
            listenAddress: "127.0.0.1",
            listenPort: 8080,
            targetHost: "127.0.0.1",
            targetPort: 80
        )

        let arguments = try SSHCommandBuilder().startArguments(
            for: configuration,
            controlSocketURL: URL(fileURLWithPath: "/tmp/port-forward-test.sock")
        )

        XCTAssertTrue(arguments.contains("-L"))
        XCTAssertTrue(arguments.contains("127.0.0.1:8080:127.0.0.1:80"))
        XCTAssertTrue(arguments.contains("2222"))
        XCTAssertEqual(arguments.last, "developer@example.com")
    }

    func testRemoteForwardWithIPv6Target() throws {
        let configuration = TunnelConfiguration(
            mode: .remote,
            sshHost: "2001:db8::10",
            sshUser: "root",
            listenAddress: "",
            listenPort: 9_222,
            targetHost: "::1",
            targetPort: 9_222
        )
        let arguments = try SSHCommandBuilder().startArguments(
            for: configuration,
            controlSocketURL: URL(fileURLWithPath: "/tmp/port-forward-test.sock")
        )

        XCTAssertTrue(arguments.contains("-R"))
        XCTAssertTrue(arguments.contains("9222:[::1]:9222"))
        XCTAssertEqual(arguments.last, "root@2001:db8::10")
        XCTAssertFalse(arguments.contains("-p"))
    }

    func testIdentityFileAndFixedSSHOptions() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let identityURL = directory.appendingPathComponent("id_ed25519")
        XCTAssertTrue(FileManager.default.createFile(atPath: identityURL.path, contents: Data()))
        let configuration = TunnelConfiguration(
            sshHost: "ssh-alias",
            sshUser: "developer",
            identityFile: identityURL.path
        )

        let arguments = try SSHCommandBuilder().startArguments(
            for: configuration,
            controlSocketURL: directory.appendingPathComponent("control.sock")
        )

        XCTAssertEqual(Array(arguments.prefix(3)), ["-N", "-T", "-M"])
        XCTAssertTrue(arguments.contains("BatchMode=yes"))
        XCTAssertEqual(value(after: "-i", in: arguments), identityURL.path)
        XCTAssertTrue(arguments.contains("ExitOnForwardFailure=yes"))
        XCTAssertTrue(arguments.contains("ConnectTimeout=10"))
        XCTAssertTrue(arguments.contains("ServerAliveInterval=30"))
        XCTAssertTrue(arguments.contains("ServerAliveCountMax=3"))
        XCTAssertTrue(arguments.contains("StrictHostKeyChecking=accept-new"))
    }

    func testUnsafeSSHHostIsRejected() {
        let configuration = TunnelConfiguration(
            sshHost: "-oProxyCommand=bad",
            sshUser: "user"
        )
        XCTAssertThrowsError(try configuration.validated())
    }

    func testUnsafeUserAndForwardingFieldsAreRejected() {
        let unsafeUser = TunnelConfiguration(
            sshHost: "example.com",
            sshUser: "user name"
        )
        XCTAssertThrowsError(try unsafeUser.validated())

        let unsafeTarget = TunnelConfiguration(
            sshHost: "example.com",
            sshUser: "user",
            targetHost: "internal\n-oProxyCommand=bad"
        )
        XCTAssertThrowsError(try unsafeTarget.validated())
    }

    func testPortRangeIsValidated() {
        let configuration = TunnelConfiguration(
            sshHost: "example.com",
            sshUser: "user",
            listenPort: 0
        )
        XCTAssertThrowsError(try configuration.validated()) { error in
            XCTAssertEqual(
                error as? TunnelValidationError,
                .invalidPort(field: "监听端口", value: 0)
            )
        }
    }

    func testLocalWildcardListenerConflictsWithSpecificAddress() throws {
        let existing = TunnelConfiguration(
            name: "现有规则",
            sshHost: "one.example.com",
            sshUser: "user",
            listenAddress: "0.0.0.0",
            listenPort: 8080
        )
        let candidate = TunnelConfiguration(
            sshHost: "two.example.com",
            sshUser: "user",
            listenAddress: "127.0.0.1",
            listenPort: 8080
        )

        XCTAssertThrowsError(try TunnelConflictDetector.validate(candidate, among: [existing]))
    }

    func testRemoteListenersOnlyConflictOnSameSSHServer() throws {
        let existing = TunnelConfiguration(
            name: "远程规则",
            mode: .remote,
            sshHost: "one.example.com",
            sshPort: 22,
            sshUser: "user",
            listenAddress: "",
            listenPort: 9_000
        )
        let differentServer = TunnelConfiguration(
            mode: .remote,
            sshHost: "two.example.com",
            sshPort: 22,
            sshUser: "user",
            listenAddress: "",
            listenPort: 9_000
        )
        let sameServer = TunnelConfiguration(
            mode: .remote,
            sshHost: "ONE.EXAMPLE.COM",
            sshPort: 22,
            sshUser: "other",
            listenAddress: "0.0.0.0",
            listenPort: 9_000
        )

        XCTAssertNoThrow(
            try TunnelConflictDetector.validate(differentServer, among: [existing])
        )
        XCTAssertThrowsError(
            try TunnelConflictDetector.validate(sameServer, among: [existing])
        )
    }

    func testReconnectDelayCapsAtSixtySeconds() {
        let policy = ReconnectPolicy.standard
        XCTAssertEqual(policy.delay(forAttempt: 1), 2)
        XCTAssertEqual(policy.delay(forAttempt: 3), 15)
        XCTAssertEqual(policy.delay(forAttempt: 99), 60)
    }

    private func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag),
              arguments.indices.contains(index + 1)
        else {
            return nil
        }
        return arguments[index + 1]
    }
}
