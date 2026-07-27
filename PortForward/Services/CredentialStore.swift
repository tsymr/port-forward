import Foundation
import Security

protocol CredentialStore: Sendable {
    func password(for id: UUID) throws -> String?
    func save(password: String, for id: UUID) throws
    func deletePassword(for id: UUID) throws
}

final class KeychainCredentialStore: CredentialStore, @unchecked Sendable {
    private let service: String

    init(service: String = "com.ts.port-forward.tunnel-password") {
        self.service = service
    }

    func password(for id: UUID) throws -> String? {
        var query = baseQuery(for: id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = item as? Data else {
            throw KeychainError.status(status)
        }
        guard let password = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidEncoding
        }
        return password
    }

    func save(password: String, for id: UUID) throws {
        guard !password.isEmpty else {
            try deletePassword(for: id)
            return
        }
        guard password.rangeOfCharacter(from: .newlines) == nil,
              !password.contains("\0")
        else {
            throw KeychainError.unsupportedPassword
        }

        let data = Data(password.utf8)
        let query = baseQuery(for: id)
        let update = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw KeychainError.status(updateStatus)
        }

        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.status(addStatus)
        }
    }

    func deletePassword(for id: UUID) throws {
        let status = SecItemDelete(baseQuery(for: id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.status(status)
        }
    }

    private func baseQuery(for id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString.lowercased()
        ]
    }
}

enum KeychainError: LocalizedError, Equatable {
    case status(OSStatus)
    case invalidEncoding
    case unsupportedPassword

    var errorDescription: String? {
        switch self {
        case .status(let status):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "未知错误"
            return "Keychain 操作失败：\(message)"
        case .invalidEncoding:
            return "Keychain 中的密码不是有效的 UTF-8 文本"
        case .unsupportedPassword:
            return "密码不能包含换行符或空字符"
        }
    }
}
