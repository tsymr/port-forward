import Darwin
import Foundation

public enum AskPassWire {
    public static let maximumFrameSize = 64 * 1024

    public static func makeServer(at path: String) throws -> Int32 {
        guard path.utf8CString.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw AskPassWireError.pathTooLong
        }

        unlink(path)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw AskPassWireError.posix(operation: "创建 Socket", code: errno)
        }

        do {
            var noSignal: Int32 = 1
            _ = setsockopt(
                descriptor,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSignal,
                socklen_t(MemoryLayout<Int32>.size)
            )
            try withSocketAddress(path: path) { address, length in
                guard Darwin.bind(descriptor, address, length) == 0 else {
                    throw AskPassWireError.posix(operation: "绑定 Socket", code: errno)
                }
            }
            guard chmod(path, S_IRUSR | S_IWUSR) == 0 else {
                throw AskPassWireError.posix(operation: "设置 Socket 权限", code: errno)
            }
            guard listen(descriptor, 4) == 0 else {
                throw AskPassWireError.posix(operation: "监听 Socket", code: errno)
            }
            return descriptor
        } catch {
            close(descriptor)
            unlink(path)
            throw error
        }
    }

    public static func acceptClient(from serverDescriptor: Int32) throws -> Int32 {
        while true {
            let descriptor = Darwin.accept(serverDescriptor, nil, nil)
            if descriptor >= 0 {
                configureTimeouts(for: descriptor)
                return descriptor
            }
            if errno == EINTR { continue }
            throw AskPassWireError.posix(operation: "接受 Socket 连接", code: errno)
        }
    }

    public static func connect(
        to path: String,
        timeout: TimeInterval = 10
    ) throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw AskPassWireError.posix(operation: "创建客户端 Socket", code: errno)
        }

        do {
            configureTimeouts(for: descriptor, timeout: timeout)
            try withSocketAddress(path: path) { address, length in
                guard Darwin.connect(descriptor, address, length) == 0 else {
                    throw AskPassWireError.posix(operation: "连接 AskPass 服务", code: errno)
                }
            }
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    public static func sendFrame(_ data: Data, to descriptor: Int32) throws {
        guard data.count <= maximumFrameSize else {
            throw AskPassWireError.frameTooLarge
        }
        var length = UInt32(data.count).bigEndian
        try withUnsafeBytes(of: &length) { buffer in
            try writeAll(buffer, to: descriptor)
        }
        try data.withUnsafeBytes { buffer in
            try writeAll(buffer, to: descriptor)
        }
    }

    public static func receiveFrame(from descriptor: Int32) throws -> Data {
        var length = UInt32(0)
        try withUnsafeMutableBytes(of: &length) { buffer in
            try readAll(buffer, from: descriptor)
        }
        let count = Int(UInt32(bigEndian: length))
        guard count <= maximumFrameSize else {
            throw AskPassWireError.frameTooLarge
        }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            try readAll(buffer, from: descriptor)
        }
        return data
    }

    public static func closeSocket(_ descriptor: Int32) {
        guard descriptor >= 0 else { return }
        _ = shutdown(descriptor, SHUT_RDWR)
        close(descriptor)
    }

    private static func configureTimeouts(
        for descriptor: Int32,
        timeout: TimeInterval = 10
    ) {
        let interval = max(0.001, timeout)
        let wholeSeconds = floor(interval)
        var timeoutValue = timeval(
            tv_sec: Int(wholeSeconds),
            tv_usec: Int32((interval - wholeSeconds) * 1_000_000)
        )
        _ = setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &timeoutValue,
            socklen_t(MemoryLayout<timeval>.size)
        )
        _ = setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_SNDTIMEO,
            &timeoutValue,
            socklen_t(MemoryLayout<timeval>.size)
        )
        var noSignal: Int32 = 1
        _ = setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSignal,
            socklen_t(MemoryLayout<Int32>.size)
        )
    }

    private static func withSocketAddress<T>(
        path: String,
        body: (UnsafePointer<sockaddr>, socklen_t) throws -> T
    ) throws -> T {
        let bytes = path.utf8CString
        guard bytes.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw AskPassWireError.pathTooLong
        }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let length = MemoryLayout<sa_family_t>.size + bytes.count
        address.sun_len = UInt8(length)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            destination.initializeMemory(as: UInt8.self, repeating: 0)
            bytes.withUnsafeBytes { source in
                destination.copyBytes(from: source)
            }
        }

        return try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                try body(socketAddress, socklen_t(length))
            }
        }
    }

    private static func writeAll(_ buffer: UnsafeRawBufferPointer, to descriptor: Int32) throws {
        guard var pointer = buffer.baseAddress else { return }
        var remaining = buffer.count
        while remaining > 0 {
            let written = Darwin.write(descriptor, pointer, remaining)
            if written < 0 {
                if errno == EINTR { continue }
                throw AskPassWireError.posix(operation: "发送 AskPass 数据", code: errno)
            }
            guard written > 0 else {
                throw AskPassWireError.closed
            }
            remaining -= written
            pointer = pointer.advanced(by: written)
        }
    }

    private static func readAll(_ buffer: UnsafeMutableRawBufferPointer, from descriptor: Int32) throws {
        guard var pointer = buffer.baseAddress else { return }
        var remaining = buffer.count
        while remaining > 0 {
            let count = Darwin.read(descriptor, pointer, remaining)
            if count < 0 {
                if errno == EINTR { continue }
                throw AskPassWireError.posix(operation: "读取 AskPass 数据", code: errno)
            }
            guard count > 0 else {
                throw AskPassWireError.closed
            }
            remaining -= count
            pointer = pointer.advanced(by: count)
        }
    }
}

public enum AskPassWireError: LocalizedError, Equatable {
    case pathTooLong
    case frameTooLarge
    case closed
    case invalidText
    case posix(operation: String, code: Int32)

    public var errorDescription: String? {
        switch self {
        case .pathTooLong:
            "AskPass Socket 路径过长"
        case .frameTooLarge:
            "AskPass 数据超过限制"
        case .closed:
            "AskPass 连接已关闭"
        case .invalidText:
            "AskPass 数据不是有效文本"
        case .posix(let operation, let code):
            "\(operation)失败：\(String(cString: strerror(code)))"
        }
    }
}
