import Foundation
import LocalAuthentication
import Security

struct DesktopEndpoint: Equatable, Sendable {
    let host: String
    let port: UInt16
    private let rawHost: String

    init(host: String, port: UInt16) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        rawHost = trimmed
        self.host = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        self.port = port
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.host == rhs.host && lhs.port == rhs.port
    }

    var keychainAccount: String { "\(port)/\(host)" }

    var legacyKeychainAccounts: [String] {
        var candidates: [String] = []
        func append(_ candidateHost: String) {
            let account = "\(port)/\(candidateHost)"
            if account != keychainAccount && !candidates.contains(account) {
                candidates.append(account)
            }
        }
        append(rawHost)
        if host.contains(":") {
            append("[\(host)]")
        } else {
            append("\(host).")
        }
        return candidates
    }
}

actor DesktopCredentials {
    static let shared = DesktopCredentials()
    private let service = "local.remotewindow.viewer.desktop"

    private struct StoredLogin: Codable {
        let username: String?
        let password: String
    }

    func read(for endpoint: DesktopEndpoint, allowInteraction: Bool = true) throws -> DesktopLogin? {
        for account in [endpoint.keychainAccount] + endpoint.legacyKeychainAccounts {
            var query = match(account: account)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            if !allowInteraction {
                let context = LAContext()
                context.interactionNotAllowed = true
                query[kSecUseAuthenticationContext as String] = context
            }
            var value: CFTypeRef?
            let result = SecItemCopyMatching(query as CFDictionary, &value)
            if result == errSecItemNotFound { continue }
            if !allowInteraction && result == errSecInteractionNotAllowed { return nil }
            try check(result)
            guard let data = value as? Data else { throw RemoteError(localized("钥匙串返回了无效的登录资料。")) }
            let stored = try JSONDecoder().decode(StoredLogin.self, from: data)
            return DesktopLogin(password: stored.password, username: stored.username)
        }
        return nil
    }

    func save(_ login: DesktopLogin, for endpoint: DesktopEndpoint) throws {
        guard login.remember && !login.password.isEmpty else { return }
        try login.validate()
        let stored = StoredLogin(username: login.username, password: login.password)
        let data = try JSONEncoder().encode(stored)
        let query = match(account: endpoint.keychainAccount)
        let attributes = [kSecValueData as String: data]
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = localized("Remote Window · %1$@:%2$@", String(describing: endpoint.host), String(describing: endpoint.port))
        let added = SecItemAdd(item as CFDictionary, nil)
        if added == errSecDuplicateItem {
            try check(SecItemUpdate(query as CFDictionary, attributes as CFDictionary))
        } else {
            try check(added)
        }
        for account in endpoint.legacyKeychainAccounts {
            _ = SecItemDelete(match(account: account) as CFDictionary)
        }
    }

    func forget(_ endpoint: DesktopEndpoint) throws {
        for account in [endpoint.keychainAccount] + endpoint.legacyKeychainAccounts {
            let result = SecItemDelete(match(account: account) as CFDictionary)
            if result != errSecItemNotFound { try check(result) }
        }
    }

    private func match(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            let message = SecCopyErrorMessageString(status, nil) as String? ?? localized("错误 %1$@", String(describing: status))
            throw RemoteError(message)
        }
    }
}
