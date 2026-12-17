import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MiataProvider
import _CryptoExtras

public struct CodexOAuthTokens: Equatable, Sendable {
    public let accessToken: String
    public let refreshToken: String
    public let idToken: String?
    public let accountID: String?
    public let email: String?
    public let expiresAt: Date
    public let clientID: String
    public let scopes: Set<String>
    public let tokenType: String
    public let earliestRefreshAt: Date?

    public init(accessToken: String, refreshToken: String, idToken: String?, accountID: String?, email: String?, expiresAt: Date, clientID: String = "", scopes: Set<String> = [], tokenType: String = "Bearer", earliestRefreshAt: Date? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.idToken = idToken
        self.accountID = accountID
        self.email = email
        self.expiresAt = expiresAt
        self.clientID = clientID
        self.scopes = scopes
        self.tokenType = tokenType
        self.earliestRefreshAt = earliestRefreshAt
    }
}

public struct CodexOAuthAuthorizationAttempt {
    public struct Callback: Equatable {
        public let code: String
        public let clientID: String
        public let scopes: Set<String>
    }

    public let authorizationURL: URL
    public let redirectURI: URL
    public let state: String
    public let nonce: String
    public let codeVerifier: String
    public let clientID: String?

    public static func create(hostID: String, callbackPort: UInt16, agentName: String = "Miata", clientID: String? = nil, idTokenHint: String? = nil, loginHint: String? = nil) throws -> Self {
        guard !hostID.isEmpty, !agentName.isEmpty, callbackPort != 0,
              clientID.map({ !$0.isEmpty && $0 != "dynamic_agent_client" }) ?? true,
              idTokenHint.map({ !$0.isEmpty }) ?? true,
              loginHint.map({ !$0.isEmpty }) ?? true else {
            throw ProviderError.invalidConfiguration("A stable host ID and callback port are required")
        }
        func randomValue() -> String {
            var generator = SystemRandomNumberGenerator()
            return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let state = randomValue()
        let nonce = randomValue()
        let verifier = randomValue()
        let digest = SHA256.hash(data: Data(verifier.utf8))
        let challenge = Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var redirect = URLComponents()
        redirect.scheme = "http"
        redirect.host = "127.0.0.1"
        redirect.port = Int(callbackPort)
        redirect.path = "/auth/callback"
        guard let redirectURI = redirect.url else { throw ProviderError.invalidConfiguration("Invalid loopback callback") }
        var authorize = URLComponents(string: "https://auth.openai.com/api/accounts/authorize")!
        let isRegistration = clientID == nil
        var queryItems = [
            URLQueryItem(name: "client_id", value: clientID ?? "dynamic_agent_client"),
            URLQueryItem(name: "ext_agent_host_id", value: hostID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI.absoluteString),
            URLQueryItem(name: "scope", value: "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"),
            URLQueryItem(name: "resource", value: "https://api.openai.com/v1"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "nonce", value: nonce),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: challenge)
        ]
        if isRegistration { queryItems.append(URLQueryItem(name: "agent_name_hint", value: agentName)) }
        if let idTokenHint { queryItems.append(URLQueryItem(name: "id_token_hint", value: idTokenHint)) }
        if let loginHint { queryItems.append(URLQueryItem(name: "login_hint", value: loginHint)) }
        authorize.queryItems = queryItems
        guard let authorizationURL = authorize.url else { throw ProviderError.invalidConfiguration("Invalid authorization URL") }
        return Self(authorizationURL: authorizationURL, redirectURI: redirectURI, state: state, nonce: nonce, codeVerifier: verifier, clientID: clientID)
    }

    public func validateCallback(_ url: URL) throws -> Callback {
        guard let actual = URLComponents(url: url, resolvingAgainstBaseURL: false),
              actual.scheme == redirectURI.scheme, actual.host == redirectURI.host,
              actual.port == redirectURI.port, actual.path == redirectURI.path,
              actual.user == nil, actual.password == nil, actual.fragment == nil,
              let items = actual.queryItems else { throw CodexOAuthLogin.LoginError.invalidState }
        let values = Dictionary(grouping: items, by: \.name)
        // OAuth clients ignore unrecognized response parameters; validate all security-critical fields.
        if let issuer = values["iss"] {
            guard issuer.count == 1, issuer.first?.value == "https://auth.openai.com" else {
                throw CodexOAuthLogin.LoginError.invalidState
            }
        }
        guard values["state"]?.count == 1,
              let returnedState = values["state"]?.first?.value, returnedState == state,
              (values["error"]?.count ?? 0) <= 1 else {
            throw CodexOAuthLogin.LoginError.invalidState
        }
        if values["error"]?.first?.value != nil {
            guard values["error"]?.first?.value == "access_denied",
                  values["code"] == nil, values["client_id"] == nil else {
                throw CodexOAuthLogin.LoginError.invalidResponse(.callbackValidation)
            }
            throw CodexOAuthLogin.LoginError.authorizationDenied
        }
        guard let code = values["code"]?.first?.value, !code.isEmpty,
              values["code"]?.count == 1, values["client_id"]?.count ?? 0 <= 1,
              (values["scope"]?.count ?? 0) <= 1 else {
            throw CodexOAuthLogin.LoginError.invalidResponse(.callbackValidation)
        }
        let returnedClientID = values["client_id"]?.first?.value
        if let clientID, let returnedClientID, clientID != returnedClientID {
            throw CodexOAuthLogin.LoginError.invalidResponse(.callbackValidation)
        }
        let clientID = returnedClientID ?? clientID
        guard let clientID, !clientID.isEmpty, clientID != "dynamic_agent_client" else {
            throw CodexOAuthLogin.LoginError.invalidResponse(.callbackValidation)
        }
        let scopes = Set((values["scope"]?.first?.value ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
        return Callback(code: code, clientID: clientID, scopes: scopes)
    }

}

public struct CodexOAuthLogin {
    public enum LoginStage: String, Equatable {
        case requestCode
        case pollAuthorization
        case callbackValidation
        case tokenExchange
        case tokenValidation
    }

    public enum LoginError: Error, Equatable {
        case invalidResponse(LoginStage)
        case invalidTokenField(String)
        case rejected(stage: LoginStage, status: Int)
        case network(stage: LoginStage)
        case authorizationDenied
        case deviceLoginDisabled
        case timedOut
        case cancelled
        case unsupportedAuthentication
        case invalidState
        case keychainWrite
        case serverInstall
        case serverReload

        public var safeDescription: String {
            switch self {
            case .invalidTokenField(let field): "tokenExchange: invalid or missing \(field)"
            case .invalidResponse(let stage): "\(stage.rawValue): invalid response"
            case .rejected(let stage, let status): status == 401 || status == 403
                ? "\(stage.rawValue): authorization denied (HTTP \(status))"
                : "\(stage.rawValue): rejected (HTTP \(status))"
            case .network(let stage): "\(stage.rawValue): network failure"
            case .authorizationDenied: "pollAuthorization: authorization denied"
            case .deviceLoginDisabled: "requestCode: device sign-in is disabled for this account or workspace"
            case .timedOut: "pollAuthorization: authorization timed out; start again"
            case .cancelled: "Sign-in cancelled"
            case .unsupportedAuthentication: "unsupportedAuthentication: Sign in with ChatGPT public-client registration and Universal Link callback are not configured"
            case .invalidState: "callbackValidation: authorization state did not match; start again"
            case .keychainWrite: "keychainWrite: credential storage failed"
            case .serverInstall: "serverInstall: Codex provider setup failed"
            case .serverReload: "serverReload: Codex provider reload failed"
            }
        }
    }

    public struct TokenResponse: Decodable {
        public let access_token: String
        public let refresh_token: String
        public let id_token: String
        public let token_type: String
        public let expires_in: TimeInterval
        public let scope: String
        public let earliest_refresh_at: TimeInterval?

        private enum CodingKeys: String, CodingKey {
            case access_token, refresh_token, id_token, token_type, expires_in, scope, earliest_refresh_at
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            access_token = try c.decode(String.self, forKey: .access_token)
            refresh_token = try c.decode(String.self, forKey: .refresh_token)
            id_token = try c.decode(String.self, forKey: .id_token)
            token_type = try c.decode(String.self, forKey: .token_type)
            expires_in = try c.decode(TimeInterval.self, forKey: .expires_in)
            scope = try c.decode(String.self, forKey: .scope)
            if !c.contains(.earliest_refresh_at) {
                earliest_refresh_at = nil
            } else if try c.decodeNil(forKey: .earliest_refresh_at) {
                earliest_refresh_at = nil
            } else if let value = try? c.decode(TimeInterval.self, forKey: .earliest_refresh_at) {
                earliest_refresh_at = value
            } else {
                let value = try c.decode(String.self, forKey: .earliest_refresh_at)
                let parser = ISO8601DateFormatter()
                parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let fractional = parser.date(from: value)
                parser.formatOptions = [.withInternetDateTime]
                guard let date = fractional ?? parser.date(from: value) else {
                    throw DecodingError.dataCorruptedError(forKey: .earliest_refresh_at, in: c, debugDescription: "Invalid refresh timestamp")
                }
                earliest_refresh_at = date.timeIntervalSince1970
            }
        }
    }

    public static func tokens(from data: Data, clientID: String, nonce: String?, jwksData: Data, expectedSubject: String? = nil, now: Date = Date()) throws -> CodexOAuthTokens {
        let response: TokenResponse
        do {
            response = try JSONDecoder().decode(TokenResponse.self, from: data)
        } catch let error as DecodingError {
            let key: String?
            switch error {
            case .keyNotFound(let k, _): key = k.stringValue
            case .typeMismatch(_, let c), .valueNotFound(_, let c), .dataCorrupted(let c): key = c.codingPath.last?.stringValue
            @unknown default: key = nil
            }
            let allowed = ["access_token", "refresh_token", "id_token", "token_type", "expires_in", "scope", "earliest_refresh_at"]
            throw LoginError.invalidTokenField(key.flatMap { allowed.contains($0) ? $0 : nil } ?? "JSON schema")
        } catch {
            throw LoginError.invalidTokenField("JSON schema")
        }
        guard !clientID.isEmpty, clientID != "dynamic_agent_client", nonce.map({ !$0.isEmpty }) ?? true else { throw LoginError.invalidResponse(.tokenExchange) }
        guard !response.access_token.isEmpty else { throw LoginError.invalidTokenField("access_token") }
        guard !response.refresh_token.isEmpty else { throw LoginError.invalidTokenField("refresh_token") }
        guard response.token_type.caseInsensitiveCompare("Bearer") == .orderedSame else { throw LoginError.invalidTokenField("token_type") }
        guard response.expires_in > 0, response.expires_in.isFinite else { throw LoginError.invalidTokenField("expires_in") }
        guard response.earliest_refresh_at.map({ $0.isFinite && $0 > 0 }) ?? true else { throw LoginError.invalidTokenField("earliest_refresh_at") }
        let identity: (subject: String, email: String?)
        do {
            identity = try validateIDToken(response.id_token, clientID: clientID, nonce: nonce, jwksData: jwksData, now: now)
        } catch {
            throw LoginError.invalidResponse(.tokenValidation)
        }
        let scopes = Set(response.scope.split(whereSeparator: \.isWhitespace).map(String.init))
        guard (expectedSubject == nil || expectedSubject == identity.subject),
              scopes.contains("openid"), scopes.contains("chatgpt.tokens.use.direct"), scopes.contains("resource.invoke") else {
            throw LoginError.invalidResponse(.tokenValidation)
        }
        return CodexOAuthTokens(accessToken: response.access_token, refreshToken: response.refresh_token,
                                idToken: response.id_token, accountID: identity.subject, email: identity.email,
                                expiresAt: now.addingTimeInterval(response.expires_in), clientID: clientID,
                                scopes: scopes, tokenType: response.token_type,
                                earliestRefreshAt: response.earliest_refresh_at.map { Date(timeIntervalSince1970: $0) })
    }

    public static func persist(_ tokens: CodexOAuthTokens, to store: KeychainCredentialStore) throws {
        guard tokens.idToken?.isEmpty == false, let accountID = tokens.accountID, !accountID.isEmpty,
              !tokens.clientID.isEmpty, tokens.clientID != "dynamic_agent_client",
              tokens.scopes.contains("chatgpt.tokens.use.direct"), tokens.scopes.contains("resource.invoke"),
              tokens.tokenType.caseInsensitiveCompare("Bearer") == .orderedSame else {
            throw LoginError.invalidResponse(.tokenValidation)
        }
        try store.replaceCodexOAuthState(with: tokens)
    }

    public static func tokenRequest(code: String, clientID: String, codeVerifier: String, redirectURI: URL) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://auth.openai.com/api/accounts/oauth/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        var fields = URLComponents()
        fields.queryItems = [
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "code_verifier", value: codeVerifier),
            URLQueryItem(name: "redirect_uri", value: redirectURI.absoluteString),
            URLQueryItem(name: "resource", value: "https://api.openai.com/v1")
        ]
        request.httpBody = fields.percentEncodedQuery?.data(using: .utf8)
        return request
    }

    public static func validateIDToken(_ token: String, clientID: String, nonce: String?, jwksData: Data, now: Date = Date()) throws -> (subject: String, email: String?) {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard !clientID.isEmpty, clientID != "dynamic_agent_client", nonce.map({ !$0.isEmpty }) ?? true,
              parts.count == 3,
              let headerData = decodeBase64URL(String(parts[0])),
              let payloadData = decodeBase64URL(String(parts[1])),
              let signatureData = decodeBase64URL(String(parts[2])),
              let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              header["alg"] as? String == "RS256",
              let keyID = header["kid"] as? String,
              let keysObject = try? JSONSerialization.jsonObject(with: jwksData) as? [String: Any],
              let keys = keysObject["keys"] as? [[String: Any]],
              let key = keys.first(where: { $0["kid"] as? String == keyID && $0["kty"] as? String == "RSA" && ($0["alg"] as? String == nil || $0["alg"] as? String == "RS256") }),
              let modulus = (key["n"] as? String).flatMap(decodeBase64URL),
              let exponent = (key["e"] as? String).flatMap(decodeBase64URL),
              let issuer = payload["iss"] as? String, issuer == "https://auth.openai.com",
              ((payload["aud"] as? String) == clientID || (payload["aud"] as? [String])?.contains(clientID) == true),
               ((payload["aud"] as? [String])?.count ?? 1) <= 1 || (payload["azp"] as? String) == clientID,
               payload["azp"] as? String == nil || (payload["azp"] as? String) == clientID,
              let subject = payload["sub"] as? String, !subject.isEmpty,
               (nonce == nil || payload["nonce"] as? String == nonce),
              let expiry = payload["exp"] as? TimeInterval, expiry.isFinite, expiry > now.timeIntervalSince1970,
               (payload["iat"] as? TimeInterval).map({ $0.isFinite && $0 <= now.timeIntervalSince1970 }) ?? true,
               (payload["nbf"] as? TimeInterval).map({ $0.isFinite && $0 <= now.timeIntervalSince1970 }) ?? true,
               (payload["iat"] as? TimeInterval).map({ $0 >= now.timeIntervalSince1970 - 86_400 }) ?? true,
              let rsaKey = try? _RSA.Signing.PublicKey(n: modulus, e: exponent),
              signatureData.count >= 256,
              let signature = Optional(_RSA.Signing.RSASignature(rawRepresentation: signatureData)),
              rsaKey.isValidSignature(signature, for: Data("\(parts[0]).\(parts[1])".utf8), padding: .insecurePKCS1v1_5) else {
            throw CodexOAuthLogin.LoginError.invalidResponse(.tokenValidation)
        }
        return (subject, payload["email"] as? String)
    }

    private static func decodeBase64URL(_ value: String) -> Data? {
        var encoded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        return Data(base64Encoded: encoded)
    }

    public static func refresh(data: Data, clientID: String, prior: CodexOAuthTokens, jwksData: Data, now: Date = Date()) throws -> CodexOAuthTokens {
        guard clientID == prior.clientID, let accountID = prior.accountID, !accountID.isEmpty,
              let idToken = prior.idToken, !idToken.isEmpty else { throw LoginError.invalidResponse(.tokenValidation) }
        let tokens = try Self.tokens(from: data, clientID: clientID, nonce: nil, jwksData: jwksData, expectedSubject: accountID, now: now)
        guard prior.scopes.isSubset(of: tokens.scopes),
              tokens.accessToken != prior.accessToken, tokens.refreshToken != prior.refreshToken,
              tokens.idToken != idToken else {
            throw LoginError.invalidResponse(.tokenValidation)
        }
        return tokens
    }

    public static func refreshRequest(clientID: String, refreshToken: String) -> URLRequest {
        precondition(!clientID.isEmpty && clientID != "dynamic_agent_client" && !refreshToken.isEmpty)
        var request = URLRequest(url: URL(string: "https://auth.openai.com/api/accounts/oauth/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        var fields = URLComponents()
        fields.queryItems = [
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "refresh_token", value: refreshToken),
            URLQueryItem(name: "resource", value: "https://api.openai.com/v1")
        ]
        request.httpBody = fields.percentEncodedQuery?.data(using: .utf8)
        return request
    }
}
