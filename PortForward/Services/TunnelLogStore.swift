import Foundation

actor TunnelLogStore {
    static let maximumLogSize = 5 * 1024 * 1024
    static let defaultTailSize = 128 * 1024

    private let paths: RuntimePaths
    private let fileManager: FileManager

    init(paths: RuntimePaths, fileManager: FileManager = .default) {
        self.paths = paths
        self.fileManager = fileManager
    }

    func prepareForLaunch(id: UUID, header: String) throws -> URL {
        let logURL = paths.logURL(for: id)
        let rotatedURL = paths.rotatedLogURL(for: id)
        if let attributes = try? fileManager.attributesOfItem(atPath: logURL.path),
           let size = attributes[.size] as? NSNumber,
           size.intValue >= Self.maximumLogSize
        {
            try? fileManager.removeItem(at: rotatedURL)
            try fileManager.moveItem(at: logURL, to: rotatedURL)
        }

        if !fileManager.fileExists(atPath: logURL.path) {
            guard fileManager.createFile(
                atPath: logURL.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw TunnelLogError.cannotCreate(logURL.path)
            }
        }
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logURL.path)
        try append(header, to: logURL)
        return logURL
    }

    func append(_ text: String, for id: UUID) throws {
        let logURL = paths.logURL(for: id)
        if !fileManager.fileExists(atPath: logURL.path) {
            _ = try prepareForLaunch(id: id, header: "")
        }
        try append(text, to: logURL)
    }

    func tail(id: UUID, maximumBytes: Int = defaultTailSize) throws -> String {
        let logURL = paths.logURL(for: id)
        guard fileManager.fileExists(atPath: logURL.path) else {
            return ""
        }
        let handle = try FileHandle(forReadingFrom: logURL)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let offset = size > UInt64(maximumBytes) ? size - UInt64(maximumBytes) : 0
        try handle.seek(toOffset: offset)
        let data = try handle.readToEnd() ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    func clear(id: UUID) throws {
        let logURL = paths.logURL(for: id)
        if fileManager.fileExists(atPath: logURL.path) {
            // 原地截断以保留 ssh 进程已经打开的文件描述符。
            let handle = try FileHandle(forWritingTo: logURL)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 0)
        } else {
            guard fileManager.createFile(
                atPath: logURL.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw TunnelLogError.cannotCreate(logURL.path)
            }
        }
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logURL.path)
        try? fileManager.removeItem(at: paths.rotatedLogURL(for: id))
    }

    func delete(id: UUID) {
        try? fileManager.removeItem(at: paths.logURL(for: id))
        try? fileManager.removeItem(at: paths.rotatedLogURL(for: id))
    }

    func deleteRotatedBackup(id: UUID) {
        try? fileManager.removeItem(at: paths.rotatedLogURL(for: id))
    }

    private func append(_ text: String, to url: URL) throws {
        guard !text.isEmpty else { return }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }
}

enum TunnelLogError: LocalizedError {
    case cannotCreate(String)

    var errorDescription: String? {
        switch self {
        case .cannotCreate(let path):
            "无法创建日志文件：\(path)"
        }
    }
}
