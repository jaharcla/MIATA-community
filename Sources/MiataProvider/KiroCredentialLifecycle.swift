import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct KiroCredential: Codable, Equatable {
    public enum Method: String, Codable {
        case awsOIDC, social, imported, externalIdP
    }
    public var method: Method
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var region: String?
    public var clientID: String?
    public var clientSecret: String?
    public var profileARN: String?
    public var tokenEndpoint: String?
    public var scopes: [String]?

    public init(method: Method, accessToken: String, refreshToken: String, expiresAt: Date,
                region: String? = nil, clientID: String? = nil, clientSecret: String? = nil,
                profileARN: String? = nil, tokenEndpoint: String? = nil, scopes: [String]? = nil) {
        self.method = method
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.region = region
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.profileARN = profileARN
        self.tokenEndpoint = tokenEndpoint
        self.scopes = scopes
    }
}

extension KiroCredential {
    // Shared public provider resource identifiers from OmniRoute's kiroFixedProfile.ts.
    // Use only for the exact supported login type; never substitute for enterprise accounts.
    public static func importProfile(stored: String?, authMethod: String, loginProvider: String?) -> String? {
        if let stored, !stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return stored }
        if authMethod == "builder-id" { return "arn:aws:codewhisperer:us-east-1:638616132270:profile/AAAACCCCXXXX" }
        if authMethod == "imported", let provider = loginProvider?.lowercased(),
           ["github", "google"].contains(provider) { return "arn:aws:codewhisperer:us-east-1:699475941385:profile/EHGA3GRVQMUK" }
        return nil
    }

    public static func runtimeRegion(profileARN: String?) -> String {
        let parts = (profileARN ?? "").split(separator: ":")
        guard parts.count > 3, ["us-east-1", "eu-central-1"].contains(String(parts[3])) else { return "us-east-1" }
        return String(parts[3])
    }
}

public enum KiroCredentialError: Error, Equatable {
    case invalidConfiguration
    case invalidResponse
    case reauthenticationRequired
    case upstream(Int)
}

private final class KiroNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public actor KiroCredentialLifecycle {
    public typealias Transport = (URLRequest) async throws -> (Data, URLResponse)
    public typealias Persist = (KiroCredential) async throws -> Void
    private var credential: KiroCredential
    private var pending: Task<KiroCredential, Error>?
    private var needsPersistence = false
    private let transport: Transport
    private let persist: Persist

    public init(credential: KiroCredential, persist: @escaping Persist, transport: Transport? = nil) {
        self.credential = credential
        self.persist = persist
        if let transport { self.transport = transport }
        else {
            let session = ProviderHTTPTransport.account
            self.transport = { try await session.data(for: $0) }
        }
    }

    public func current(now: Date = Date(), leeway: TimeInterval = 60) async throws -> KiroCredential {
        if let pending { return try await pending.value }
        if needsPersistence {
            let saved = credential
            let task = Task<KiroCredential, Error> {
                try await self.persist(saved)
                self.needsPersistence = false
                return saved
            }
            pending = task
            defer { pending = nil }
            return try await task.value
        }
        if !credential.accessToken.isEmpty && credential.expiresAt.timeIntervalSince(now) > max(0, leeway) {
            return credential
        }
        let request = try Self.refreshRequest(for: credential)
        let old = credential
        let transport = self.transport
        let task = Task<KiroCredential, Error> {
            let (data, response) = try await transport(request)
            guard let http = response as? HTTPURLResponse else { throw KiroCredentialError.invalidResponse }
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            guard (200..<300).contains(http.statusCode) else {
                let code = (object["error"] as? String ?? object["__type"] as? String ?? "")
                    .components(separatedBy: "#").last ?? ""
                if ["invalid_grant", "invalid_client", "InvalidGrantException", "ExpiredTokenException"].contains(code) {
                    throw KiroCredentialError.reauthenticationRequired
                }
                throw KiroCredentialError.upstream(http.statusCode)
            }
            let token = object["accessToken"] as? String ?? object["access_token"] as? String
            let ttl = (object["expiresIn"] as? NSNumber ?? object["expires_in"] as? NSNumber)?.doubleValue
            guard let token, !token.isEmpty, let ttl, ttl.isFinite, ttl > 0 else {
                throw KiroCredentialError.invalidResponse
            }
            var updated = old
            updated.accessToken = token
            let refresh = object["refreshToken"] as? String ?? object["refresh_token"] as? String
            if let refresh, !refresh.isEmpty { updated.refreshToken = refresh }
            if let profile = object["profileArn"] as? String ?? object["profile_arn"] as? String,
               !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                updated.profileARN = profile
            }
            updated.expiresAt = Date().addingTimeInterval(ttl)
            self.credential = updated
            self.needsPersistence = true
            try await self.persist(updated)
            self.needsPersistence = false
            return updated
        }
        pending = task
        do {
            let updated = try await task.value
            credential = updated
            pending = nil
            return updated
        } catch {
            pending = nil
            throw error
        }
    }

    public static func refreshRequest(for c: KiroCredential) throws -> URLRequest {
        guard !c.refreshToken.isEmpty else { throw KiroCredentialError.invalidConfiguration }
        var url: URL
        var body: [String: String]
        var form = false
        switch c.method {
        case .awsOIDC:
            let region = c.region ?? "us-east-1"
            guard region.range(of: "^[a-z]{2}-[a-z]+-[0-9]{1,2}$", options: .regularExpression) != nil,
                  let id = c.clientID, !id.isEmpty, let secret = c.clientSecret, !secret.isEmpty,
                  let endpoint = URL(string: "https://oidc.\(region).amazonaws.com/token") else {
                throw KiroCredentialError.invalidConfiguration
            }
            url = endpoint
            body = ["clientId": id, "clientSecret": secret, "refreshToken": c.refreshToken, "grantType": "refresh_token"]
        case .social, .imported:
            url = URL(string: "https://prod.us-east-1.auth.desktop.kiro.dev/refreshToken")!
            body = ["refreshToken": c.refreshToken]
        case .externalIdP:
            guard let raw = c.tokenEndpoint, let endpoint = URL(string: raw),
                  endpoint.scheme?.lowercased() == "https", endpoint.user == nil, endpoint.password == nil,
                  endpoint.port == nil || endpoint.port == 443, endpoint.query == nil, endpoint.fragment == nil,
                  let host = endpoint.host?.lowercased(), allowedHost(host),
                  let id = c.clientID, !id.isEmpty, let scopes = c.scopes, !scopes.isEmpty else {
                throw KiroCredentialError.invalidConfiguration
            }
            url = endpoint
            body = ["grant_type": "refresh_token", "client_id": id, "refresh_token": c.refreshToken,
                    "scope": scopes.joined(separator: " ")]
            form = true
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if form {
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
            request.httpBody = Data(body.sorted { $0.key < $1.key }.map {
                "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
            }.joined(separator: "&").utf8)
        } else {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    private static func allowedHost(_ host: String) -> Bool {
        let exact = ["login.microsoftonline.com", "login.microsoftonline.us", "login.partner.microsoftonline.cn",
                     "login.microsoft.com", "login.windows.net", "sts.windows.net",
                     "accounts.google.com", "oauth2.googleapis.com"]
        let suffix = [".okta.com", ".oktapreview.com", ".okta-emea.com", ".auth0.com", ".onelogin.com",
                      ".pingidentity.com", ".pingone.com", ".amazoncognito.com"]
        return exact.contains(host) || suffix.contains { host.hasSuffix($0) }
    }
}
