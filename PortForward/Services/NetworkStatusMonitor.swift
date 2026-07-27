import Foundation
import Network

protocol NetworkStatusProviding: Sendable {
    var isNetworkAvailable: Bool { get }
}

final class NetworkStatusMonitor: NetworkStatusProviding, @unchecked Sendable {
    private let monitor: NWPathMonitor
    private let queue = DispatchQueue(label: "com.ts.port-forward.network")
    private let lock = NSLock()
    private var available = true

    init() {
        monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.lock.withLock {
                self?.available = path.status == .satisfied
            }
        }
        monitor.start(queue: queue)
    }

    var isNetworkAvailable: Bool {
        lock.withLock { available }
    }

    deinit {
        monitor.cancel()
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
