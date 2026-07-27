import Darwin
import Foundation
import PortForwardShared

private enum AskPassHelper {
    static func run() -> Int32 {
        let environment = ProcessInfo.processInfo.environment
        guard let socketPath = environment["PORT_FORWARD_ASKPASS_SOCKET"],
              let token = environment["PORT_FORWARD_ASKPASS_TOKEN"]
        else {
            return 2
        }

        do {
            let descriptor = try AskPassWire.connect(to: socketPath)
            defer { AskPassWire.closeSocket(descriptor) }
            try AskPassWire.sendFrame(Data(token.utf8), to: descriptor)
            let passwordData = try AskPassWire.receiveFrame(from: descriptor)
            guard let password = String(data: passwordData, encoding: .utf8) else {
                return 3
            }
            FileHandle.standardOutput.write(Data((password + "\n").utf8))
            return 0
        } catch {
            return 4
        }
    }
}

exit(AskPassHelper.run())
