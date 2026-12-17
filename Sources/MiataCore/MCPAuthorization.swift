import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct MCPAuthorizationAttempt: Sendable {
    public let authorizationURL: URL
    public let callbackScheme: String
    let resource: String
    let issuer: String
    let tokenEndpoint: String
    let clientID: String
    let redirect: String
    let state: String
    let verifier: String
}

enum MCPAuthorization {
    static let redirect = "personal.codex.moonprobe:/oauth/callback"
    static func secureURL(_ value: String) throws -> URL {
        guard let url = URL(string: value), url.scheme == "https",
              let host = url.host?.lowercased(), MCPRemoteHostPolicy.accepts(host), host.contains("."),
              host.contains(where: { $0.isLetter }), !host.hasSuffix(".local"),
              !host.hasSuffix(".localhost"), url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { throw DirectMCP.Failure.invalidResponse }
        return url
    }
    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        a.scheme == b.scheme && a.host?.lowercased() == b.host?.lowercased() && (a.port ?? 443) == (b.port ?? 443)
    }
    static func metadataURL(_ base: URL, kind: String) throws -> URL {
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        let path = c.percentEncodedPath == "/" ? "" : c.percentEncodedPath
        c.percentEncodedPath = "/.well-known/" + kind + path
        guard let url = c.url else { throw DirectMCP.Failure.invalidResponse }
        return url
    }
    static func random() -> String {
        var rng = SystemRandomNumberGenerator()
        return base64url(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) }))
    }
    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func json(_ url: URL, body: Data? = nil, type: String = "application/json") async throws -> [String:Any] {
        let session = URLSession(configuration: .ephemeral, delegate: MCPOAuthNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        if let body {
            request.httpMethod = "POST"
            request.setValue(type, forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count <= 65536, let obj = try JSONSerialization.jsonObject(with: data) as? [String:Any] else {
            throw DirectMCP.Failure.authenticationRequired
        }
        return obj
    }
    static func googleColabAttempt(clientID: String) throws -> MCPAuthorizationAttempt {
        let suffix = ".apps.googleusercontent.com"
        let id = String(clientID.dropLast(suffix.count))
        guard clientID.hasSuffix(suffix), !id.isEmpty,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
            throw DirectMCP.Failure.authenticationRequired
        }
        let scheme = "com.googleusercontent.apps." + id
        let redirect = scheme + ":/oauthredirect"
        let state = random(), verifier = random()
        let challenge = base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        var url = URLComponents(string:"https://accounts.google.com/o/oauth2/v2/auth")!
        url.queryItems = [
            .init(name:"response_type",value:"code"), .init(name:"client_id",value:clientID),
            .init(name:"redirect_uri",value:redirect),
            .init(name:"scope",value:"https://www.googleapis.com/auth/colaboratory"),
            .init(name:"state",value:state), .init(name:"code_challenge",value:challenge),
            .init(name:"code_challenge_method",value:"S256"), .init(name:"access_type",value:"offline"),
            .init(name:"prompt",value:"consent")]
        guard let authorizationURL = url.url else { throw DirectMCP.Failure.invalidResponse }
        return .init(authorizationURL:authorizationURL,callbackScheme:scheme,
            resource:MCPOAuthCredential.colabResource,issuer:MCPOAuthCredential.googleIssuer,
            tokenEndpoint:MCPOAuthCredential.googleToken,clientID:clientID,
            redirect:redirect,state:state,verifier:verifier)
    }

    static func begin(resource: String, clientID: String?, scopes: [String]) async throws -> MCPAuthorizationAttempt {
        if resource == MCPOAuthCredential.colabResource {
            guard let clientID else { throw DirectMCP.Failure.authenticationRequired }
            return try googleColabAttempt(clientID:clientID)
        }
        let resourceURL = try secureURL(resource)
        let protected = try await json(metadataURL(resourceURL, kind: "oauth-protected-resource"))
        guard protected["resource"] as? String == resource,
              let issuers = protected["authorization_servers"] as? [String], let issuer = issuers.first else {
            throw DirectMCP.Failure.authenticationRequired
        }
        let issuerURL = try secureURL(issuer)
        let metadata = try await json(metadataURL(issuerURL, kind: "oauth-authorization-server"))
        guard metadata["issuer"] as? String == issuer,
              (metadata["code_challenge_methods_supported"] as? [String] ?? []).contains("S256"),
              let auth = metadata["authorization_endpoint"] as? String,
              let token = metadata["token_endpoint"] as? String else { throw DirectMCP.Failure.authenticationRequired }
        let authURL = try secureURL(auth), tokenURL = try secureURL(token)
        guard sameOrigin(issuerURL, authURL), sameOrigin(issuerURL, tokenURL),
              scopes.allSatisfy({ !$0.isEmpty && !$0.contains(where: { $0.isWhitespace }) }) else {
            throw DirectMCP.Failure.invalidResponse
        }
        let id: String
        if let clientID, !clientID.isEmpty {
            id = clientID
        } else {
            guard let registration = metadata["registration_endpoint"] as? String else {
                throw DirectMCP.Failure.authenticationRequired
            }
            let registrationURL = try secureURL(registration)
            guard sameOrigin(issuerURL, registrationURL) else { throw DirectMCP.Failure.invalidResponse }
            let body = try JSONSerialization.data(withJSONObject: ["client_name": "MIATA",
                "redirect_uris": [redirect], "grant_types": ["authorization_code", "refresh_token"],
                "response_types": ["code"], "token_endpoint_auth_method": "none"])
            let response = try await json(registrationURL, body: body)
            guard let registered = response["client_id"] as? String, !registered.isEmpty,
                  response["client_secret"] == nil else { throw DirectMCP.Failure.authenticationRequired }
            id = registered
        }
        let state = random(), verifier = random()
        let challenge = base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        var url = URLComponents(url: authURL, resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: id), URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "resource", value: resource), URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge), URLQueryItem(name: "code_challenge_method", value: "S256")]
        if !scopes.isEmpty { url.queryItems?.append(URLQueryItem(name: "scope", value: scopes.joined(separator: " "))) }
        guard let authorizationURL = url.url else { throw DirectMCP.Failure.invalidResponse }
        return .init(authorizationURL: authorizationURL, callbackScheme: "personal.codex.moonprobe",
                     resource: resource, issuer: issuer, tokenEndpoint: token, clientID: id,
                     redirect: redirect, state: state, verifier: verifier)
    }
    static func finish(_ attempt: MCPAuthorizationAttempt, callback: URL) async throws -> MCPOAuthCredential {
        let base = URLComponents(url: callback, resolvingAgainstBaseURL: false)
        let values = Dictionary(grouping: base?.queryItems ?? [], by: \.name)
        guard var clean = base else { throw DirectMCP.Failure.invalidResponse }
        clean.query = nil
        guard clean.url?.absoluteString == attempt.redirect, clean.fragment == nil,
              values["state"]?.count == 1, values["state"]?.first?.value == attempt.state,
              values["code"]?.count == 1, let code = values["code"]?.first?.value, !code.isEmpty,
              values["error"] == nil, let endpoint = URL(string: attempt.tokenEndpoint) else {
            throw DirectMCP.Failure.authenticationRequired
        }
        if let iss = values["iss"], (iss.count != 1 || iss.first?.value != attempt.issuer) {
            throw DirectMCP.Failure.authenticationRequired
        }
        var fields = [("grant_type","authorization_code"), ("code",code),
            ("client_id",attempt.clientID), ("redirect_uri",attempt.redirect),
            ("code_verifier",attempt.verifier)]
        if attempt.resource != MCPOAuthCredential.colabResource { fields.append(("resource",attempt.resource)) }
        let body = MCPOAuthCredential.form(fields)
        let response = try await json(endpoint, body: body, type: "application/x-www-form-urlencoded")
        guard let access = response["access_token"] as? String, let type = response["token_type"] as? String,
              type.lowercased() == "bearer", let seconds = response["expires_in"] as? Double,
              seconds > 0, seconds <= 31_536_000 else { throw DirectMCP.Failure.authenticationRequired }
        let credential = MCPOAuthCredential(accessToken: access, refreshToken: response["refresh_token"] as? String ?? "",
            clientID: attempt.clientID, issuer: attempt.issuer, tokenEndpoint: attempt.tokenEndpoint,
            resource: attempt.resource, expiresAt: Date().addingTimeInterval(seconds))
        guard credential.valid(for: attempt.resource),
              attempt.resource != MCPOAuthCredential.colabResource || !credential.refreshToken.isEmpty else { throw DirectMCP.Failure.invalidResponse }
        return credential
    }
}
