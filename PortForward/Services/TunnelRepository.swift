import Darwin
import Foundation

protocol TunnelRepository: Sendable {
    func load() async throws -> [TunnelConfiguration]
    func save(_ tunnels: [TunnelConfiguration]) async throws
}

actor JSONTunnelRepository: TunnelRepository {
    static let currentSchemaVersion = 1

    private let fileURL: URL
    private let fileManager: FileManager

    init(fileURL: URL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
    }

    func load() throws -> [TunnelConfiguration] {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return []
        }

        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let envelope = try decoder.decode(RepositoryEnvelope.self, from: data)
        guard envelope.schemaVersion == Self.currentSchemaVersion else {
            throw TunnelRepositoryError.unsupportedSchema(envelope.schemaVersion)
        }
        return envelope.tunnels.sorted(by: Self.sortTunnels)
    }

    func save(_ tunnels: [TunnelConfiguration]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        let normalized = tunnels
            .sorted(by: Self.sortTunnels)
            .enumerated()
            .map { index, tunnel in
                var copy = tunnel
                copy.sortOrder = index
                return copy
            }
        let envelope = RepositoryEnvelope(
            schemaVersion: Self.currentSchemaVersion,
            tunnels: normalized
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(envelope)
        try secureAtomicWrite(data, to: fileURL)
    }

    private func secureAtomicWrite(_ data: Data, to destination: URL) throws {
        let temporary = destination
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw TunnelRepositoryError.posix(operation: "创建临时配置文件", code: errno)
        }

        var shouldRemoveTemporary = true
        defer {
            close(descriptor)
            if shouldRemoveTemporary {
                unlink(temporary.path)
            }
        }

        try data.withUnsafeBytes { rawBuffer in
            guard var pointer = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            while remaining > 0 {
                let written = Darwin.write(descriptor, pointer, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw TunnelRepositoryError.posix(operation: "写入配置", code: errno)
                }
                remaining -= written
                pointer = pointer.advanced(by: written)
            }
        }

        guard fsync(descriptor) == 0 else {
            throw TunnelRepositoryError.posix(operation: "同步配置", code: errno)
        }
        guard rename(temporary.path, destination.path) == 0 else {
            throw TunnelRepositoryError.posix(operation: "替换配置", code: errno)
        }
        shouldRemoveTemporary = false
    }

    private static func sortTunnels(_ lhs: TunnelConfiguration, _ rhs: TunnelConfiguration) -> Bool {
        if lhs.sortOrder != rhs.sortOrder {
            return lhs.sortOrder < rhs.sortOrder
        }
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt < rhs.createdAt
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}

private struct RepositoryEnvelope: Codable {
    let schemaVersion: Int
    let tunnels: [TunnelConfiguration]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case tunnels
    }
}

enum TunnelRepositoryError: LocalizedError, Equatable {
    case unsupportedSchema(Int)
    case posix(operation: String, code: Int32)

    var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let version):
            "配置文件版本 \(version) 暂不受支持"
        case .posix(let operation, let code):
            "\(operation)失败：\(String(cString: strerror(code)))"
        }
    }
}
