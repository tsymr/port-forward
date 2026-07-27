import Foundation

enum ForwardMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case local
    case remote

    var id: Self { self }

    var title: String {
        switch self {
        case .local: "本地转发"
        case .remote: "远程转发"
        }
    }
}

enum AuthenticationMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    case key
    case password

    var id: Self { self }

    var title: String {
        switch self {
        case .key: "密钥 / SSH Agent"
        case .password: "密码"
        }
    }
}

struct TunnelConfiguration: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var mode: ForwardMode
    var sshHost: String
    var sshPort: Int?
    var sshUser: String
    var listenAddress: String
    var listenPort: Int
    var targetHost: String
    var targetPort: Int
    var authentication: AuthenticationMethod
    var identityFile: String?
    var autoStart: Bool
    var autoReconnect: Bool
    var sortOrder: Int
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String = "",
        mode: ForwardMode = .local,
        sshHost: String = "",
        sshPort: Int? = nil,
        sshUser: String = NSUserName(),
        listenAddress: String = "127.0.0.1",
        listenPort: Int = 8080,
        targetHost: String = "127.0.0.1",
        targetPort: Int = 8080,
        authentication: AuthenticationMethod = .key,
        identityFile: String? = nil,
        autoStart: Bool = false,
        autoReconnect: Bool = true,
        sortOrder: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.mode = mode
        self.sshHost = sshHost
        self.sshPort = sshPort
        self.sshUser = sshUser
        self.listenAddress = listenAddress
        self.listenPort = listenPort
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.authentication = authentication
        self.identityFile = identityFile
        self.autoStart = autoStart
        self.autoReconnect = autoReconnect
        self.sortOrder = sortOrder
        self.createdAt = createdAt
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "\(sshUser)@\(sshHost)" : trimmed
    }

    var effectiveListenAddress: String {
        let trimmed = listenAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if mode == .local && trimmed.isEmpty {
            return "127.0.0.1"
        }
        return trimmed
    }

    var forwardingSummary: String {
        switch mode {
        case .local:
            return "\(effectiveListenAddress):\(listenPort) → \(targetHost):\(targetPort)"
        case .remote:
            let remoteListen = effectiveListenAddress.isEmpty
                ? "\(listenPort)"
                : "\(effectiveListenAddress):\(listenPort)"
            return "\(sshHost):\(remoteListen) → \(targetHost):\(targetPort)"
        }
    }

    func validated() throws -> TunnelConfiguration {
        var copy = self
        copy.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.sshHost = sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.sshUser = sshUser.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.listenAddress = effectiveListenAddress
        copy.targetHost = targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.identityFile = identityFile?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty

        try Self.validateToken(copy.sshHost, field: "SSH 主机")
        try Self.validateToken(copy.sshUser, field: "SSH 用户")
        try Self.validateAddress(copy.listenAddress, field: "监听地址", allowEmpty: mode == .remote)
        try Self.validateAddress(copy.targetHost, field: "目标主机", allowEmpty: false)

        if let sshPort = copy.sshPort {
            try Self.validatePort(sshPort, field: "SSH 端口")
        }
        try Self.validatePort(copy.listenPort, field: "监听端口")
        try Self.validatePort(copy.targetPort, field: "目标端口")
        return copy
    }

    private static func validatePort(_ port: Int, field: String) throws {
        guard (1...65_535).contains(port) else {
            throw TunnelValidationError.invalidPort(field: field, value: port)
        }
    }

    private static func validateToken(_ value: String, field: String) throws {
        guard !value.isEmpty else {
            throw TunnelValidationError.missingField(field)
        }
        guard !value.hasPrefix("-"),
              !value.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0)
                      || CharacterSet.controlCharacters.contains($0)
              })
        else {
            throw TunnelValidationError.invalidField(field)
        }
    }

    private static func validateAddress(_ value: String, field: String, allowEmpty: Bool) throws {
        if value.isEmpty {
            if allowEmpty { return }
            throw TunnelValidationError.missingField(field)
        }
        guard !value.hasPrefix("-"),
              !value.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0)
                      || CharacterSet.controlCharacters.contains($0)
              })
        else {
            throw TunnelValidationError.invalidField(field)
        }
    }
}

enum TunnelValidationError: LocalizedError, Equatable {
    case missingField(String)
    case invalidField(String)
    case invalidPort(field: String, value: Int)
    case conflictingTunnel(String)
    case identityFileUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .missingField(let field):
            "\(field)不能为空"
        case .invalidField(let field):
            "\(field)包含不允许的字符"
        case .invalidPort(let field, let value):
            "\(field)必须在 1...65535 之间，当前值为 \(value)"
        case .conflictingTunnel(let name):
            "监听端口与「\(name)」冲突"
        case .identityFileUnavailable(let path):
            "私钥文件不存在或不可读：\(path)"
        }
    }
}

enum TunnelConflictDetector {
    static func validate(_ candidate: TunnelConfiguration, among tunnels: [TunnelConfiguration]) throws {
        for existing in tunnels where existing.id != candidate.id {
            guard existing.mode == candidate.mode,
                  existing.listenPort == candidate.listenPort
            else {
                continue
            }

            switch candidate.mode {
            case .local:
                if addressesOverlap(existing.effectiveListenAddress, candidate.effectiveListenAddress) {
                    throw TunnelValidationError.conflictingTunnel(existing.displayName)
                }
            case .remote:
                guard existing.sshHost.caseInsensitiveCompare(candidate.sshHost) == .orderedSame,
                      existing.sshPort == candidate.sshPort
                else {
                    continue
                }
                if addressesOverlap(existing.effectiveListenAddress, candidate.effectiveListenAddress) {
                    throw TunnelValidationError.conflictingTunnel(existing.displayName)
                }
            }
        }
    }

    private static func addressesOverlap(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.lowercased()
        let right = rhs.lowercased()
        let wildcards: Set<String> = ["", "*", "0.0.0.0", "::", "[::]"]
        return left == right || wildcards.contains(left) || wildcards.contains(right)
    }
}

enum TunnelRuntimeState: Equatable, Sendable {
    case stopped
    case starting
    case running(pid: Int32?, startedAt: Date)
    case stopping
    case waitingToReconnect(attempt: Int, nextAttempt: Date, message: String)
    case reconnectPaused(message: String)
    case failed(message: String)

    var isActive: Bool {
        switch self {
        case .starting, .running, .stopping, .waitingToReconnect:
            true
        case .stopped, .reconnectPaused, .failed:
            false
        }
    }

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var canEdit: Bool {
        switch self {
        case .stopped, .reconnectPaused, .failed:
            true
        case .starting, .running, .stopping, .waitingToReconnect:
            false
        }
    }

    var title: String {
        switch self {
        case .stopped: "已停止"
        case .starting: "启动中"
        case .running: "运行中"
        case .stopping: "停止中"
        case .waitingToReconnect: "等待重连"
        case .reconnectPaused: "重连已暂停"
        case .failed: "启动失败"
        }
    }

    var detailMessage: String? {
        switch self {
        case .running(let pid, let startedAt):
            let started = startedAt.formatted(
                .dateTime.hour().minute().second().locale(Locale(identifier: "zh_CN"))
            )
            if let pid {
                return "PID \(pid) · \(started) 启动"
            }
            return "\(started) 启动"
        case .waitingToReconnect(let attempt, let nextAttempt, let message):
            if message == "等待网络恢复" {
                return "\(message) · 第 \(attempt) 次"
            }
            let next = nextAttempt.formatted(
                .dateTime.hour().minute().second().locale(Locale(identifier: "zh_CN"))
            )
            return "\(message) · 第 \(attempt) 次 · \(next) 重试"
        case .reconnectPaused(let message),
             .failed(let message):
            return message
        default:
            return nil
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
