import Darwin
import Foundation
import PortForwardShared
import XCTest
@testable import PortForward

final class AskPassTests: XCTestCase {
    func testCorrectTokenReceivesPasswordWithoutEnvironmentLeak() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let socketURL = root.appendingPathComponent("ask.sock")
        let secret = "a-very-private-password"
        let broker = AskPassBroker(socketURL: socketURL, password: secret)
        let environment = try broker.start(
            askPassExecutableURL: URL(fileURLWithPath: "/usr/bin/true")
        )
        defer { broker.stop() }

        XCTAssertFalse(environment.variables.values.contains(secret))
        let descriptor = try AskPassWire.connect(to: socketURL.path)
        defer { AskPassWire.closeSocket(descriptor) }
        let token = try XCTUnwrap(environment.variables["PORT_FORWARD_ASKPASS_TOKEN"])
        try AskPassWire.sendFrame(Data(token.utf8), to: descriptor)
        let received = try AskPassWire.receiveFrame(from: descriptor)
        XCTAssertEqual(String(decoding: received, as: UTF8.self), secret)
    }

    func testWrongTokenIsRejected() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let socketURL = root.appendingPathComponent("ask.sock")
        let broker = AskPassBroker(socketURL: socketURL, password: "secret")
        _ = try broker.start(askPassExecutableURL: URL(fileURLWithPath: "/usr/bin/true"))
        defer { broker.stop() }

        let descriptor = try AskPassWire.connect(to: socketURL.path)
        defer { AskPassWire.closeSocket(descriptor) }
        try AskPassWire.sendFrame(Data("wrong-token".utf8), to: descriptor)
        XCTAssertThrowsError(try AskPassWire.receiveFrame(from: descriptor))
    }

    func testThreeAuthenticationPromptsThenBrokerCleansUp() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let socketURL = root.appendingPathComponent("ask.sock")
        let secret = "multi-prompt-secret"
        let broker = AskPassBroker(socketURL: socketURL, password: secret)
        let environment = try broker.start(
            askPassExecutableURL: URL(fileURLWithPath: "/usr/bin/true")
        )
        defer { broker.stop() }

        for _ in 0..<3 {
            XCTAssertEqual(
                try requestPassword(socketURL: socketURL, environment: environment),
                secret
            )
        }

        let deadline = Date().addingTimeInterval(0.5)
        while FileManager.default.fileExists(atPath: socketURL.path), Date() < deadline {
            usleep(5_000)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path))
        XCTAssertThrowsError(try AskPassWire.connect(to: socketURL.path, timeout: 0.05))
    }

    func testReceiveTimesOutWhenServerDoesNotRespond() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let socketURL = root.appendingPathComponent("silent.sock")
        let server = try AskPassWire.makeServer(at: socketURL.path)
        defer { AskPassWire.closeSocket(server) }
        let accepted = expectation(description: "服务器已接受连接")

        DispatchQueue.global().async {
            guard let client = try? AskPassWire.acceptClient(from: server) else {
                return
            }
            accepted.fulfill()
            usleep(150_000)
            AskPassWire.closeSocket(client)
        }

        let client = try AskPassWire.connect(to: socketURL.path, timeout: 0.03)
        defer { AskPassWire.closeSocket(client) }
        wait(for: [accepted], timeout: 1)
        XCTAssertThrowsError(try AskPassWire.receiveFrame(from: client))
    }

    func testStopClosesAnActiveClientAndRemovesSocket() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let socketURL = root.appendingPathComponent("ask.sock")
        let broker = AskPassBroker(socketURL: socketURL, password: "secret")
        _ = try broker.start(askPassExecutableURL: URL(fileURLWithPath: "/usr/bin/true"))
        let client = try AskPassWire.connect(to: socketURL.path, timeout: 0.1)
        defer { AskPassWire.closeSocket(client) }

        usleep(10_000)
        broker.stop()

        XCTAssertThrowsError(try AskPassWire.receiveFrame(from: client))
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path))
    }

    private func requestPassword(
        socketURL: URL,
        environment: AskPassEnvironment
    ) throws -> String {
        let descriptor = try AskPassWire.connect(to: socketURL.path)
        defer { AskPassWire.closeSocket(descriptor) }
        let token = try XCTUnwrap(
            environment.variables["PORT_FORWARD_ASKPASS_TOKEN"]
        )
        try AskPassWire.sendFrame(Data(token.utf8), to: descriptor)
        let received = try AskPassWire.receiveFrame(from: descriptor)
        return String(decoding: received, as: UTF8.self)
    }
}
