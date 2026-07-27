import Darwin
import Foundation
import PortForwardShared

struct AskPassEnvironment: Sendable {
    let broker: AskPassBroker
    let variables: [String: String]
}

final class AskPassBroker: @unchecked Sendable {
    private let socketURL: URL
    private let token: String
    private let password: String
    private let lock = NSLock()
    private var serverDescriptor: Int32 = -1
    private var clientDescriptor: Int32 = -1
    private var stopped = false
    private var acceptedRequests = 0

    init(socketURL: URL, password: String) {
        self.socketURL = socketURL
        self.password = password
        self.token = UUID().uuidString + UUID().uuidString
    }

    func start(askPassExecutableURL: URL) throws -> AskPassEnvironment {
        let descriptor = try AskPassWire.makeServer(at: socketURL.path)
        lock.withLock {
            serverDescriptor = descriptor
            clientDescriptor = -1
            stopped = false
            acceptedRequests = 0
        }

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            acceptLoop()
        }

        return AskPassEnvironment(
            broker: self,
            variables: [
                "SSH_ASKPASS": askPassExecutableURL.path,
                "SSH_ASKPASS_REQUIRE": "force",
                "DISPLAY": "PortForward",
                "PORT_FORWARD_ASKPASS_SOCKET": socketURL.path,
                "PORT_FORWARD_ASKPASS_TOKEN": token
            ]
        )
    }

    func stop() {
        let descriptors = lock.withLock { () -> (server: Int32, client: Int32) in
            guard !stopped else { return (-1, -1) }
            stopped = true
            let currentServer = serverDescriptor
            let currentClient = clientDescriptor
            serverDescriptor = -1
            clientDescriptor = -1
            return (currentServer, currentClient)
        }
        AskPassWire.closeSocket(descriptors.server)
        AskPassWire.closeSocket(descriptors.client)
        unlink(socketURL.path)
    }

    private func acceptLoop() {
        while true {
            let descriptor = lock.withLock { stopped ? -1 : serverDescriptor }
            guard descriptor >= 0 else { return }

            do {
                let client = try AskPassWire.acceptClient(from: descriptor)
                let shouldHandle = lock.withLock { () -> Bool in
                    guard !stopped else { return false }
                    clientDescriptor = client
                    return true
                }
                guard shouldHandle else {
                    AskPassWire.closeSocket(client)
                    return
                }
                defer { releaseClient(client) }
                let tokenData = try AskPassWire.receiveFrame(from: client)
                guard let receivedToken = String(data: tokenData, encoding: .utf8),
                      constantTimeEqual(receivedToken, token)
                else {
                    continue
                }
                try AskPassWire.sendFrame(Data(password.utf8), to: client)

                let shouldStop = lock.withLock { () -> Bool in
                    acceptedRequests += 1
                    return acceptedRequests >= 3
                }
                if shouldStop {
                    releaseClient(client)
                    stop()
                    return
                }
            } catch {
                if lock.withLock({ stopped }) {
                    return
                }
            }
        }
    }

    private func releaseClient(_ descriptor: Int32) {
        let shouldClose = lock.withLock { () -> Bool in
            guard clientDescriptor == descriptor else { return false }
            clientDescriptor = -1
            return true
        }
        if shouldClose {
            AskPassWire.closeSocket(descriptor)
        }
    }

    private func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        var difference = UInt8(truncatingIfNeeded: left.count ^ right.count)
        let count = max(left.count, right.count)
        for index in 0..<count {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            difference |= l ^ r
        }
        return difference == 0
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
