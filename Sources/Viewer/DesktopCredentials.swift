import Foundation
import LocalAuthentication
import Security

struct DesktopEndpoint: Equatable, Sendable {
    let host: String
    let port: UInt16

    init(host: String, port: UInt16) {
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "[]."))).lowercased()
        self.port = port
    }

    var keychainAccount: String { "\(port)/\(host)" }
}

actor DesktopCredentials {
    static let shared = DesktopCredentials()
    private let service = "local.remotewindow.viewer.desktop"

    private struct StoredLogin: Codable {
        let username: String?
        let password: String
    }

    func read(for endpoint: DesktopEndpoint, allowInteraction: Bool = true) throws -> DesktopLogin? {
        var query = match(endpoint)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        if !allowInteraction {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        var value: CFTypeRef?
        let result = SecItemCopyMatching(query as CFDictionary, &value)
        if result == errSecItemNotFound || (!allowInteraction && result == errSecInteractionNotAllowed) { return nil }
        try check(result)
        guard let data = value as? Data else { throw RemoteError(localized("钥匙串返回了无效的登录资料。")) }
        let stored = try JSONDecoder().decode(StoredLogin.self, from: data)
        return DesktopLogin(password: stored.password, username: stored.username)
    }

    func save(_ login: DesktopLogin, for endpoint: DesktopEndpoint) throws {
        guard login.remember && !login.password.isEmpty else { return }
        try login.validate()
        let stored = StoredLogin(username: login.username, password: login.password)
        let data = try JSONEncoder().encode(stored)
        let query = match(endpoint)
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
    }

    func forget(_ endpoint: DesktopEndpoint) throws {
        let result = SecItemDelete(match(endpoint) as CFDictionary)
        if result != errSecItemNotFound { try check(result) }
    }

    private func match(_ endpoint: DesktopEndpoint) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: endpoint.keychainAccount
        ]
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            let message = SecCopyErrorMessageString(status, nil) as String? ?? localized("错误 %1$@", String(describing: status))
            throw RemoteError(message)
        }
    }
}
