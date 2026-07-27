import Darwin
import Foundation

struct RuntimePaths: Sendable {
    let applicationSupportDirectory: URL
    let configurationFile: URL
    let logsDirectory: URL
    let runtimeDirectory: URL

    static func production(fileManager: FileManager = .default) throws -> RuntimePaths {
        let supportRoot = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let applicationSupport = supportRoot.appendingPathComponent("PortForward", isDirectory: true)
        let logs = applicationSupport.appendingPathComponent("Logs", isDirectory: true)

        // OpenSSH 的 Unix Socket 路径长度有限，运行目录故意放在短路径下。
        let runtime = URL(
            fileURLWithPath: "/tmp",
            isDirectory: true
        ).appendingPathComponent("pf-\(getuid())", isDirectory: true)

        for directory in [applicationSupport, logs, runtime] {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }

        return RuntimePaths(
            applicationSupportDirectory: applicationSupport,
            configurationFile: applicationSupport.appendingPathComponent("tunnels.json"),
            logsDirectory: logs,
            runtimeDirectory: runtime
        )
    }

    func logURL(for id: UUID) -> URL {
        logsDirectory.appendingPathComponent("tunnel-\(id.uuidString.lowercased()).log")
    }

    func rotatedLogURL(for id: UUID) -> URL {
        logsDirectory.appendingPathComponent("tunnel-\(id.uuidString.lowercased()).log.1")
    }

    func controlSocketURL(for id: UUID) -> URL {
        runtimeDirectory.appendingPathComponent("ctl-\(id.uuidString.lowercased()).sock")
    }

    func askPassSocketURL() -> URL {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        return runtimeDirectory.appendingPathComponent("ask-\(token).sock")
    }

    func removeStaleAskPassSockets(fileManager: FileManager = .default) throws {
        let contents = try fileManager.contentsOfDirectory(
            at: runtimeDirectory,
            includingPropertiesForKeys: nil
        )
        for url in contents
        where url.lastPathComponent.hasPrefix("ask-")
            && url.pathExtension == "sock"
        {
            try? fileManager.removeItem(at: url)
        }
    }
}
