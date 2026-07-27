import Foundation

enum SSHControlOperation: String, Sendable {
    case check
    case exit
}

struct SSHCommandBuilder: Sendable {
    let sshExecutableURL: URL

    init(sshExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh")) {
        self.sshExecutableURL = sshExecutableURL
    }

    func startArguments(
        for configuration: TunnelConfiguration,
        controlSocketURL: URL
    ) throws -> [String] {
        let configuration = try configuration.validated()
        var arguments = [
            "-N",
            "-T",
            "-M",
            "-S", controlSocketURL.path,
            "-o", "ControlMaster=yes",
            "-o", "ControlPersist=no",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3",
            "-o", "StrictHostKeyChecking=accept-new"
        ]

        switch configuration.authentication {
        case .key:
            arguments += ["-o", "BatchMode=yes"]
            if let identityFile = configuration.identityFile {
                let expanded = NSString(string: identityFile).expandingTildeInPath
                guard FileManager.default.isReadableFile(atPath: expanded) else {
                    throw TunnelValidationError.identityFileUnavailable(expanded)
                }
                arguments += ["-i", expanded]
            }
        case .password:
            arguments += [
                "-o", "BatchMode=no",
                "-o", "PreferredAuthentications=keyboard-interactive,password",
                "-o", "PubkeyAuthentication=no",
                "-o", "NumberOfPasswordPrompts=1"
            ]
        }

        if let sshPort = configuration.sshPort {
            arguments += ["-p", String(sshPort)]
        }

        let flag = configuration.mode == .local ? "-L" : "-R"
        arguments += [flag, forwardingSpecification(for: configuration)]
        arguments.append(destination(for: configuration))
        return arguments
    }

    func controlArguments(
        _ operation: SSHControlOperation,
        for configuration: TunnelConfiguration,
        controlSocketURL: URL
    ) throws -> [String] {
        let configuration = try configuration.validated()
        var arguments = [
            "-S", controlSocketURL.path,
            "-O", operation.rawValue,
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=2"
        ]
        if let sshPort = configuration.sshPort {
            arguments += ["-p", String(sshPort)]
        }
        arguments.append(destination(for: configuration))
        return arguments
    }

    func forwardingSpecification(for configuration: TunnelConfiguration) -> String {
        let listenAddress = formatAddress(configuration.effectiveListenAddress)
        let targetHost = formatAddress(configuration.targetHost)
        let target = "\(targetHost):\(configuration.targetPort)"

        if listenAddress.isEmpty {
            return "\(configuration.listenPort):\(target)"
        }
        return "\(listenAddress):\(configuration.listenPort):\(target)"
    }

    private func destination(for configuration: TunnelConfiguration) -> String {
        "\(configuration.sshUser)@\(unbracketedAddress(configuration.sshHost))"
    }

    private func formatAddress(_ rawValue: String) -> String {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.contains(":"), !(value.hasPrefix("[") && value.hasSuffix("]")) else {
            return value
        }
        return "[\(value)]"
    }

    private func unbracketedAddress(_ rawValue: String) -> String {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("["), value.hasSuffix("]") else {
            return value
        }
        return String(value.dropFirst().dropLast())
    }
}
