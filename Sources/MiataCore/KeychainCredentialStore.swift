import Foundation
#if canImport(Security)
import Security
#endif

public struct KeychainCredentialStore {
    public enum StoreError: Error, Equatable {
        case keychainStatus(Int32)
        case securityUnavailable
        case randomGenerationFailed(Int32)
    }

    private let service: String

    public init(service: String) {
        self.service = service
    }

    public func set(_ credential: String, for key: String, scope: String) throws {
        #if canImport(Security)
        var query = baseQuery(for: key, scope: scope)
        query[kSecValueData as String] = Data(credential.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecDuplicateItem else {
            guard status == errSecSuccess else { throw StoreError.keychainStatus(Int32(status)) }
            return
        }

        let updateQuery = baseQuery(for: key, scope: scope)
        let updateStatus = SecItemUpdate(updateQuery as CFDictionary,
                                         [kSecValueData as String: Data(credential.utf8)] as CFDictionary)
        guard updateStatus == errSecSuccess else {
            throw StoreError.keychainStatus(Int32(updateStatus))
        }
        #else
        throw StoreError.securityUnavailable
        #endif
    }

    public func credential(for key: String, scope: String) throws -> String? {
        #if canImport(Security)
        var query = baseQuery(for: key, scope: scope)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw StoreError.keychainStatus(Int32(status)) }
        guard let data = result as? Data, let credential = String(data: data, encoding: .utf8) else {
            throw StoreError.keychainStatus(Int32(errSecDecode))
        }
        return credential
        #else
        throw StoreError.securityUnavailable
        #endif
    }

    public func deleteCredential(for key: String, scope: String) throws {
        #if canImport(Security)
        let status = SecItemDelete(baseQuery(for: key, scope: scope) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw StoreError.keychainStatus(Int32(status))
        }
        #else
        throw StoreError.securityUnavailable
        #endif
    }

    public func setAtomically(_ values: [(key: String, value: String?, scope: String)]) throws {
        try Self.applyAtomically(values, read: { try credential(for: $0, scope: $1) }, write: { try set($0, for: $1, scope: $2) }, delete: { try deleteCredential(for: $0, scope: $1) })
    }

    static func applyAtomically(
        _ values: [(key: String, value: String?, scope: String)],
        read: (String, String) throws -> String?,
        write: (String, String, String) throws -> Void,
        delete: (String, String) throws -> Void
    ) throws {
        let previous = try values.map { item -> (key: String, value: String?, scope: String) in
            (item.key, try read(item.key, item.scope), item.scope)
        }
        do {
            for item in values {
                if let value = item.value { try write(value, item.key, item.scope) }
                else { try delete(item.key, item.scope) }
            }
        } catch {
            for item in previous {
                if let value = item.value { try? write(value, item.key, item.scope) }
                else { try? delete(item.key, item.scope) }
            }
            throw error
        }
    }

    public func setCodexOAuthState(accessToken: String, refreshToken: String, idToken: String?, accountID: String?, email: String?, expiresAt: Date, clientID: String? = nil, scopes: Set<String> = [], tokenType: String = "Bearer", earliestRefreshAt: Date? = nil) throws {
        guard !accessToken.isEmpty, !refreshToken.isEmpty else { throw StoreError.securityUnavailable }
        guard let clientID, !clientID.isEmpty, clientID != "dynamic_agent_client",
              scopes.contains("chatgpt.tokens.use.direct"), scopes.contains("resource.invoke"),
              tokenType.caseInsensitiveCompare("Bearer") == .orderedSame else { throw StoreError.securityUnavailable }
        guard idToken?.isEmpty == false, accountID?.isEmpty == false,
              expiresAt.timeIntervalSince1970.isFinite,
              earliestRefreshAt?.timeIntervalSince1970.isFinite ?? true else { throw StoreError.securityUnavailable }
        let values: [(key: String, value: String?, scope: String)] = [
            ("accessToken", accessToken, "codexOAuth"),
            ("refreshToken", refreshToken, "codexOAuth"),
            ("idToken", idToken, "codexOAuth"),
            ("accountID", accountID, "codexOAuth"),
            ("email", email, "codexOAuth"),
            ("expiresAt", String(expiresAt.timeIntervalSince1970), "codexOAuth"),
            ("clientID", clientID, "codexOAuth"),
            ("scopes", scopes.isEmpty ? nil : scopes.sorted().joined(separator: " "), "codexOAuth"),
            ("tokenType", tokenType, "codexOAuth"),
            ("earliestRefreshAt", earliestRefreshAt.map { String($0.timeIntervalSince1970) }, "codexOAuth")
        ]
        try setAtomically(values)
    }

    public func codexOAuthValue(for key: String) throws -> String? {
        try credential(for: key, scope: "codexOAuth")
    }

    public func replaceCodexOAuthState(with tokens: CodexOAuthTokens) throws {
        guard !tokens.accessToken.isEmpty, !tokens.refreshToken.isEmpty, !tokens.clientID.isEmpty,
              tokens.clientID != "dynamic_agent_client", tokens.scopes.contains("chatgpt.tokens.use.direct"),
              tokens.scopes.contains("resource.invoke") else { throw StoreError.securityUnavailable }
        try setCodexOAuthState(accessToken: tokens.accessToken, refreshToken: tokens.refreshToken,
                               idToken: tokens.idToken, accountID: tokens.accountID, email: tokens.email,
                               expiresAt: tokens.expiresAt, clientID: tokens.clientID, scopes: tokens.scopes,
                               tokenType: tokens.tokenType, earliestRefreshAt: tokens.earliestRefreshAt)
    }

    public func codexOAuthTokens() throws -> CodexOAuthTokens? {
        guard let accessToken = try codexOAuthValue(for: "accessToken"),
              let refreshToken = try codexOAuthValue(for: "refreshToken"),
              let clientID = try codexOAuthValue(for: "clientID"),
              let expires = try codexOAuthValue(for: "expiresAt").flatMap(Double.init),
              Date(timeIntervalSince1970: expires).timeIntervalSince1970.isFinite else { return nil }
        let scopes = Set((try codexOAuthValue(for: "scopes") ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
        return CodexOAuthTokens(accessToken: accessToken, refreshToken: refreshToken,
                                idToken: try codexOAuthValue(for: "idToken"),
                                accountID: try codexOAuthValue(for: "accountID"),
                                email: try codexOAuthValue(for: "email"),
                                expiresAt: Date(timeIntervalSince1970: expires), clientID: clientID,
                                scopes: scopes, tokenType: try codexOAuthValue(for: "tokenType") ?? "Bearer",
                                earliestRefreshAt: try codexOAuthValue(for: "earliestRefreshAt").flatMap(Double.init).map(Date.init(timeIntervalSince1970:)))
    }

    public func credentialOrCreateToken(for key: String, scope: String) throws -> String {
        if let credential = try credential(for: key, scope: scope) {
            return credential
        }

        #if canImport(Security)
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
        }
        guard status == errSecSuccess else { throw StoreError.randomGenerationFailed(Int32(status)) }

        let token = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var query = baseQuery(for: key, scope: scope)
        query[kSecValueData as String] = Data(token.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let insertStatus = SecItemAdd(query as CFDictionary, nil)
        if insertStatus == errSecSuccess { return token }
        if insertStatus == errSecDuplicateItem {
            guard let existing = try credential(for: key, scope: scope) else { throw StoreError.keychainStatus(Int32(errSecItemNotFound)) }
            return existing
        }
        throw StoreError.keychainStatus(Int32(insertStatus))
        #else
        throw StoreError.securityUnavailable
        #endif
    }

    #if canImport(Security)
    private func baseQuery(for key: String, scope: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "\(scope.utf8.count):\(scope)\(key)"
        ]
    }
    #endif
}
