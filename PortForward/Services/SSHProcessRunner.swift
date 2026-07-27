@preconcurrency import Foundation
import Darwin

struct ProcessExecutionResult: Sendable, Equatable {
    let terminationStatus: Int32
    let output: String
    let timedOut: Bool

    var succeeded: Bool {
        terminationStatus == 0 && !timedOut
    }
}

protocol ManagedSSHProcess: AnyObject, Sendable {
    var processIdentifier: Int32 { get }
    var isRunning: Bool { get }
    func terminate()
    func forceTerminate()
    func clearLog() throws
}

protocol SSHProcessRunning: Sendable {
    func launch(
        executableURL: URL,
        arguments: [String],
        environmentOverrides: [String: String],
        logURL: URL,
        terminationHandler: @escaping @Sendable (ProcessExecutionResult) -> Void
    ) throws -> any ManagedSSHProcess

    func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessExecutionResult
}

final class SystemSSHProcessRunner: SSHProcessRunning, @unchecked Sendable {
    func launch(
        executableURL: URL,
        arguments: [String],
        environmentOverrides: [String: String],
        logURL: URL,
        terminationHandler: @escaping @Sendable (ProcessExecutionResult) -> Void
    ) throws -> any ManagedSSHProcess {
        let logHandle = try FileHandle(forWritingTo: logURL)
        try logHandle.seekToEnd()

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environmentOverrides) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = logHandle
        process.standardError = logHandle
        let managedProcess = SystemManagedSSHProcess(
            process: process,
            logHandle: logHandle
        )
        process.terminationHandler = { [weak managedProcess] process in
            managedProcess?.closeLog()
            terminationHandler(
                ProcessExecutionResult(
                    terminationStatus: process.terminationStatus,
                    output: "",
                    timedOut: false
                )
            )
        }

        do {
            try process.run()
        } catch {
            managedProcess.closeLog()
            throw error
        }

        // 仅在确认创建独立进程组后才向组发送信号，避免误伤无关进程。
        managedProcess.setUsesDedicatedProcessGroup(
            setpgid(process.processIdentifier, process.processIdentifier) == 0
        )
        return managedProcess
    }

    func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessExecutionResult {
        try await Task.detached(priority: .utility) {
            try Self.runSynchronously(
                executableURL: executableURL,
                arguments: arguments,
                timeout: timeout
            )
        }.value
    }

    private static func runSynchronously(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) throws -> ProcessExecutionResult {
        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        try process.run()

        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false
        while process.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if process.isRunning {
            timedOut = true
            process.terminate()
            let graceDeadline = Date().addingTimeInterval(1)
            while process.isRunning && Date() < graceDeadline {
                usleep(20_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        let output = outputPipe.fileHandleForReading.readDataToEndOfFile()
            + errorPipe.fileHandleForReading.readDataToEndOfFile()
        return ProcessExecutionResult(
            terminationStatus: process.terminationStatus,
            output: String(decoding: output, as: UTF8.self),
            timedOut: timedOut
        )
    }
}

private final class SystemManagedSSHProcess: ManagedSSHProcess, @unchecked Sendable {
    private let process: Process
    private let lock = NSLock()
    private var logHandle: FileHandle?
    private var usesDedicatedProcessGroup = false

    init(process: Process, logHandle: FileHandle) {
        self.process = process
        self.logHandle = logHandle
    }

    var processIdentifier: Int32 {
        process.processIdentifier
    }

    var isRunning: Bool {
        process.isRunning
    }

    func terminate() {
        guard process.isRunning else { return }
        let useProcessGroup = lock.withLock { usesDedicatedProcessGroup }
        if !useProcessGroup || kill(-process.processIdentifier, SIGTERM) != 0 {
            process.terminate()
        }
    }

    func forceTerminate() {
        guard process.isRunning else { return }
        let useProcessGroup = lock.withLock { usesDedicatedProcessGroup }
        if !useProcessGroup || kill(-process.processIdentifier, SIGKILL) != 0 {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    func setUsesDedicatedProcessGroup(_ value: Bool) {
        lock.withLock {
            usesDedicatedProcessGroup = value
        }
    }

    func clearLog() throws {
        try lock.withLock {
            guard let logHandle else { return }
            let descriptor = logHandle.fileDescriptor
            guard ftruncate(descriptor, 0) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard lseek(descriptor, 0, SEEK_SET) >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    func closeLog() {
        lock.withLock {
            try? logHandle?.close()
            logHandle = nil
        }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
