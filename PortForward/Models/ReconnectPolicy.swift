import Foundation

struct ReconnectPolicy: Sendable {
    static let standard = ReconnectPolicy(delays: [2, 5, 15, 30, 60])

    let delays: [TimeInterval]

    init(delays: [TimeInterval]) {
        self.delays = delays.isEmpty ? [60] : delays
    }

    func delay(forAttempt attempt: Int) -> TimeInterval {
        delays[min(max(attempt - 1, 0), delays.count - 1)]
    }
}
