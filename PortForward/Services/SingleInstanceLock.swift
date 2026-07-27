import Darwin
import Foundation

final class SingleInstanceLock {
    private var descriptor: Int32

    init(lockFileURL: URL) throws {
        descriptor = open(lockFileURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw SingleInstanceError.cannotCreate(code: errno)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            descriptor = -1
            if code == EWOULDBLOCK {
                throw SingleInstanceError.alreadyRunning
            }
            throw SingleInstanceError.cannotLock(code: code)
        }
    }

    deinit {
        guard descriptor >= 0 else { return }
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

enum SingleInstanceError: LocalizedError {
    case alreadyRunning
    case cannotCreate(code: Int32)
    case cannotLock(code: Int32)

    var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            "Port Forward 已有一个实例正在运行"
        case .cannotCreate(let code):
            "无法创建单实例锁：\(String(cString: strerror(code)))"
        case .cannotLock(let code):
            "无法获取单实例锁：\(String(cString: strerror(code)))"
        }
    }
}
