import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import _CryptoExtras
import FlyingFox
import FlyingSocks
@testable import MiataCore

final class CodexOAuthTests: XCTestCase {
    func testDynamicRegistrationBuildsDocumentedLoopbackAuthorizationRequest() throws {
        let attempt = try CodexOAuthAuthorizationAttempt.create(hostID: "urn:uuid:host", callbackPort: 1455)
        let components = try XCTUnwrap(URLComponents(url: attempt.authorizationURL, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: try XCTUnwrap(components.queryItems).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["client_id"], "dynamic_agent_client")
        XCTAssertEqual(query["agent_name_hint"], "Miata")
        XCTAssertEqual(query["ext_agent_host_id"], "urn:uuid:host")
        XCTAssertEqual(query["response_type"], "code")
        XCTAssertEqual(query["redirect_uri"], "http://127.0.0.1:1455/auth/callback")
        XCTAssertEqual(query["resource"], "https://api.openai.com/v1")
        XCTAssertEqual(query["scope"], "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct")
        XCTAssertEqual(query["code_challenge_method"], "S256")
        XCTAssertEqual(query["code_challenge"], Data(SHA256.hash(data: Data(attempt.codeVerifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: ""))
        XCTAssertEqual(attempt.state.utf8.count, 43)
        XCTAssertEqual(attempt.nonce.utf8.count, 43)
    }

    func testCallbackRequiresExactLoopbackPathStateAndIssuedClientID() throws {
        let attempt = try CodexOAuthAuthorizationAttempt.create(hostID: "urn:uuid:host", callbackPort: 1455)
        let accepted = try XCTUnwrap(URL(string: "\(attempt.redirectURI.absoluteString)?code=one&state=\(attempt.state)&client_id=oaiapp_issued"))
        XCTAssertEqual(try attempt.validateCallback(accepted), .init(code: "one", clientID: "oaiapp_issued", scopes: []))
        let extensionCallback = try XCTUnwrap(URL(string: accepted.absoluteString + "&unexpected=value&iss=https://auth.openai.com"))
        XCTAssertEqual(try attempt.validateCallback(extensionCallback), .init(code: "one", clientID: "oaiapp_issued", scopes: []))
        for value in [
            "http://127.0.0.1:1455/callback?code=one&state=\(attempt.state)&client_id=oaiapp_issued",
            "http://localhost:1455/auth/callback?code=one&state=\(attempt.state)&client_id=oaiapp_issued",
            "http://127.0.0.1:1455/auth/callback?code=one&state=wrong&client_id=oaiapp_issued",
            "http://127.0.0.1:1455/auth/callback?code=one&state=\(attempt.state)&client_id=oaiapp_issued&state=\(attempt.state)",
            "http://127.0.0.1:1455/auth/callback?error=access_denied&state=\(attempt.state)",
            "http://127.0.0.1:1455/auth/callback?error=server_error&state=\(attempt.state)",
            "http://127.0.0.1:1455/auth/callback?code=one&state=\(attempt.state)&client_id=oaiapp_issued&iss=https://evil.example",
            "http://127.0.0.1:1455/auth/callback?code=one&state=\(attempt.state)&client_id=dynamic_agent_client"
        ] {
            let callback = try XCTUnwrap(URL(string: value))
            XCTAssertThrowsError(try attempt.validateCallback(callback))
        }
    }

    func testIPv4LoopbackCallbackReachesListenerAndValidatesAuthorizationResponse() async throws {
        let server = HTTPServer(address: try sockaddr_in.inet(ip4: "127.0.0.1", port: 0), logger: .disabled)
        await server.appendRoute("GET /auth/callback") { request in
            guard request.remoteAddress.map({ if case .ip4("127.0.0.1", port: _) = $0 { return true }; return false }) == true else {
                return HTTPResponse(statusCode: .forbidden)
            }
            return HTTPResponse(statusCode: .ok, body: Data(request.target.query().utf8))
        }
        let task = Task { try await server.run() }
        defer { task.cancel() }
        try await server.waitUntilListening()
        guard case let .ip4("127.0.0.1", port)? = await server.listeningAddress, port != 0 else {
            XCTFail("Expected an IPv4 loopback listener on an allocated port")
            return
        }
        let attempt = try CodexOAuthAuthorizationAttempt.create(hostID: "urn:uuid:host", callbackPort: port)
        var client = HTTPClient()
        let response = try await client.sendHTTPRequest(
            HTTPRequest(method: "GET", version: .http11, path: "/auth/callback", query: [
                .init(name: "code", value: "fixture-code"),
                .init(name: "state", value: attempt.state),
                .init(name: "client_id", value: "oaiapp_fixture")
            ], headers: [:], body: Data()),
            to: try sockaddr_in.inet(ip4: "127.0.0.1", port: port)
        )
        XCTAssertEqual(response.statusCode, .ok)
        let query = String(decoding: try await response.bodyData, as: UTF8.self)
        let callback = try XCTUnwrap(URL(string: "\(attempt.redirectURI.absoluteString)?\(query)"))
        XCTAssertEqual(try attempt.validateCallback(callback), .init(code: "fixture-code", clientID: "oaiapp_fixture", scopes: []))
        await server.stop()
    }

    func testReturningAuthorizationUsesIssuedClientIDAndAllowsCallbackWithoutClientID() throws {
        let attempt = try CodexOAuthAuthorizationAttempt.create(hostID: "urn:uuid:host", callbackPort: 1455,
                                                                clientID: "oaiapp_saved", idTokenHint: "hint-token",
                                                                loginHint: "user@example.com")
        let query = Dictionary(uniqueKeysWithValues: try XCTUnwrap(URLComponents(url: attempt.authorizationURL, resolvingAgainstBaseURL: false)?.queryItems).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["client_id"], "oaiapp_saved")
        XCTAssertNil(query["agent_name_hint"])
        XCTAssertEqual(query["id_token_hint"], "hint-token")
        XCTAssertEqual(query["login_hint"], "user@example.com")
        let callback = try XCTUnwrap(URL(string: "\(attempt.redirectURI.absoluteString)?code=one&state=\(attempt.state)&scope=openid%20offline_access%20chatgpt.tokens.use.direct"))
        XCTAssertEqual(try attempt.validateCallback(callback), .init(code: "one", clientID: "oaiapp_saved", scopes: ["openid", "offline_access", "chatgpt.tokens.use.direct"]))
    }

    func testCallbackRejectsMismatchedReturningClientID() throws {
        let attempt = try CodexOAuthAuthorizationAttempt.create(hostID: "urn:uuid:host", callbackPort: 1455, clientID: "oaiapp_saved")
        let callback = try XCTUnwrap(URL(string: "\(attempt.redirectURI.absoluteString)?code=one&state=\(attempt.state)&client_id=oaiapp_other"))
        XCTAssertThrowsError(try attempt.validateCallback(callback))
    }

    func testRefreshRejectsDifferentClientAndMissingPriorIdentity() {
        let prior = CodexOAuthTokens(accessToken: "access", refreshToken: "refresh", idToken: "id", accountID: "subject", email: nil, expiresAt: Date(timeIntervalSince1970: 100), clientID: "oaiapp_saved", scopes: ["chatgpt.tokens.use.direct", "resource.invoke"])
        XCTAssertThrowsError(try CodexOAuthLogin.refresh(data: Data(), clientID: "oaiapp_other", prior: prior, jwksData: Data())) { error in
            XCTAssertEqual(error as? CodexOAuthLogin.LoginError, .invalidResponse(.tokenValidation))
        }
        let noIdentity = CodexOAuthTokens(accessToken: "access", refreshToken: "refresh", idToken: nil, accountID: nil, email: nil, expiresAt: Date(), clientID: "oaiapp_saved", scopes: [])
        XCTAssertThrowsError(try CodexOAuthLogin.refresh(data: Data(), clientID: "oaiapp_saved", prior: noIdentity, jwksData: Data()))
    }

    func testTokenAndRefreshRequestsUseIssuedClientAndExactLoopbackResource() throws {
        let attempt = try CodexOAuthAuthorizationAttempt.create(hostID: "urn:uuid:host", callbackPort: 1455)
        let tokenRequest = CodexOAuthLogin.tokenRequest(code: "auth-code", clientID: "oaiapp_issued", codeVerifier: attempt.codeVerifier, redirectURI: attempt.redirectURI)
        XCTAssertEqual(tokenRequest.url?.absoluteString, "https://auth.openai.com/api/accounts/oauth/token")
        XCTAssertEqual(tokenRequest.httpMethod, "POST")
        XCTAssertEqual(tokenRequest.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        let form = try XCTUnwrap(String(data: XCTUnwrap(tokenRequest.httpBody), encoding: .utf8))
        XCTAssertTrue(form.contains("grant_type=authorization_code"))
        XCTAssertTrue(form.contains("client_id=oaiapp_issued"))
        XCTAssertTrue(form.contains("resource=https://api.openai.com/v1"))
        XCTAssertTrue(form.contains("redirect_uri=http://127.0.0.1:1455/auth/callback"))
        let refresh = CodexOAuthLogin.refreshRequest(clientID: "oaiapp_issued", refreshToken: "rotating-refresh")
        let refreshForm = try XCTUnwrap(String(data: XCTUnwrap(refresh.httpBody), encoding: .utf8))
        XCTAssertTrue(refreshForm.contains("grant_type=refresh_token"))
        XCTAssertTrue(refreshForm.contains("refresh_token=rotating-refresh"))
        XCTAssertFalse(refreshForm.contains("scope="))
        XCTAssertTrue(form.contains("code_verifier="))
        XCTAssertFalse(form.contains("client_secret"))
    }

    func testRefreshCodexVerifiesJWKSRotatesTokensAndPersistsOnlyValidatedResponse() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let key = try _RSA.Signing.PrivateKey(keySize: .bits2048)
        let primitives = try key.publicKey.getKeyPrimitives()
        let jwks = try JSONSerialization.data(withJSONObject: ["keys": [[
            "kid": "fixture-key", "kty": "RSA", "alg": "RS256",
            "n": Self.base64URL(primitives.modulus), "e": Self.base64URL(primitives.publicExponent)
        ]]])
        let refreshedIDToken = try Self.makeIDToken(key: key, clientID: "oaiapp_saved", subject: "subject", now: now)
        let response = try JSONSerialization.data(withJSONObject: [
            "access_token": "new-access", "refresh_token": "new-refresh", "id_token": refreshedIDToken,
            "token_type": "Bearer", "expires_in": 3600,
            "scope": "openid chatgpt.tokens.use.direct resource.invoke"
        ])
        CodexOAuthTestURLProtocol.handler = { request in
            if request.url?.path == "/.well-known/jwks.json" { return (200, jwks) }
            XCTAssertEqual(request.url?.host, "auth.openai.com")
            XCTAssertEqual(request.httpMethod, "POST")
            let form = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            XCTAssertTrue(form.contains("grant_type=refresh_token"))
            XCTAssertTrue(form.contains("client_id=oaiapp_saved"))
            XCTAssertTrue(form.contains("refresh_token=old-refresh"))
            return (200, response)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CodexOAuthTestURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let prior = CodexOAuthTokens(accessToken: "old-access", refreshToken: "old-refresh", idToken: "old-id",
                                     accountID: "subject", email: nil, expiresAt: now.addingTimeInterval(-10),
                                     clientID: "oaiapp_saved", scopes: ["openid", "chatgpt.tokens.use.direct", "resource.invoke"])
        var persisted: CodexOAuthTokens?
        let refreshed = try await MiataServer.refreshCodex(prior, session: session, now: now) { persisted = $0 }
        XCTAssertEqual(refreshed.accessToken, "new-access")
        XCTAssertEqual(refreshed.refreshToken, "new-refresh")
        XCTAssertEqual(refreshed.accountID, "subject")
        XCTAssertEqual(refreshed.expiresAt, now.addingTimeInterval(3600))
        XCTAssertEqual(persisted, refreshed)
    }

    func testRefreshCodexRejectsInvalidJWKSAndDoesNotPersist() async throws {
        CodexOAuthTestURLProtocol.handler = { request in
            (request.url?.path == "/.well-known/jwks.json" ? 200 : 503, Data("{}".utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CodexOAuthTestURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let prior = CodexOAuthTokens(accessToken: "old-access", refreshToken: "old-refresh", idToken: "old-id",
                                     accountID: "subject", email: nil, expiresAt: Date(timeIntervalSince1970: 0),
                                     clientID: "oaiapp_saved", scopes: ["chatgpt.tokens.use.direct", "resource.invoke"])
        var persistenceCount = 0
        do {
            _ = try await MiataServer.refreshCodex(prior, session: session) { _ in persistenceCount += 1 }
            XCTFail("Expected rejected refresh response")
        } catch {
            XCTAssertEqual(persistenceCount, 0)
        }
    }

    func testTokenResponseRejectsMissingGrantedScopesWithoutPersisting() {
        let payload = Data(#"{"access_token":"access","refresh_token":"refresh","id_token":"a.b.c","token_type":"Bearer","expires_in":3600,"scope":"email chatgpt.tokens.use.direct resource.invoke"}"#.utf8)
        XCTAssertThrowsError(try CodexOAuthLogin.tokens(from: payload, clientID: "oaiapp_synthetic", nonce: "nonce", jwksData: Data("{}".utf8))) { error in
            XCTAssertEqual(error as? CodexOAuthLogin.LoginError, .invalidResponse(.tokenValidation))
        }
    }

    func testIDTokenValidationRejectsMalformedInputWithoutLeakingDetails() {
        XCTAssertThrowsError(try CodexOAuthLogin.validateIDToken("not-a-jwt", clientID: "oaiapp_issued", nonce: "nonce", jwksData: Data("{}".utf8))) { error in
            XCTAssertEqual(error as? CodexOAuthLogin.LoginError, .invalidResponse(.tokenValidation))
        }
        XCTAssertThrowsError(try CodexOAuthLogin.validateIDToken("a.b.c", clientID: "dynamic_agent_client", nonce: "nonce", jwksData: Data("{}".utf8))) { error in
            XCTAssertEqual(error as? CodexOAuthLogin.LoginError, .invalidResponse(.tokenValidation))
        }
    }

    func testUnsupportedAuthenticationFailureHasSafeStableDescription() {
        let error = CodexOAuthLogin.LoginError.unsupportedAuthentication
        XCTAssertEqual(error.safeDescription, "unsupportedAuthentication: Sign in with ChatGPT public-client registration and Universal Link callback are not configured")
        XCTAssertFalse(error.safeDescription.contains("client_id"))
    }

    func testLoginFailuresExposeStageAndStatusButNotResponseData() {
        let errors: [(CodexOAuthLogin.LoginError, String)] = [
            (.invalidResponse(.requestCode), "requestCode: invalid response"),
            (.rejected(stage: .pollAuthorization, status: 429), "pollAuthorization: rejected (HTTP 429)"),
            (.network(stage: .tokenExchange), "tokenExchange: network failure"),
            (.invalidState, "callbackValidation: authorization state did not match; start again"),
            (.keychainWrite, "keychainWrite: credential storage failed"),
            (.serverInstall, "serverInstall: Codex provider setup failed"),
            (.serverReload, "serverReload: Codex provider reload failed")
        ]
        for (error, description) in errors {
            XCTAssertEqual(error.safeDescription, description)
            XCTAssertFalse(error.safeDescription.contains("Bearer "))
            XCTAssertFalse(error.safeDescription.contains("synthetic"))
            XCTAssertFalse(error.safeDescription.contains("device_code"))
        }
    }

    func testAuthorizationDenialAndPolicyRestrictionAreDistinct() {
        XCTAssertEqual(CodexOAuthLogin.LoginError.authorizationDenied.safeDescription,
                       "pollAuthorization: authorization denied")
        XCTAssertEqual(CodexOAuthLogin.LoginError.deviceLoginDisabled.safeDescription,
                       "requestCode: device sign-in is disabled for this account or workspace")
    }

    private static func makeIDToken(key: _RSA.Signing.PrivateKey, clientID: String, subject: String, now: Date) throws -> String {
        let header = try JSONSerialization.data(withJSONObject: ["alg": "RS256", "kid": "fixture-key"])
        let payload = try JSONSerialization.data(withJSONObject: [
            "iss": "https://auth.openai.com", "aud": clientID, "sub": subject,
            "iat": now.timeIntervalSince1970, "exp": now.addingTimeInterval(3600).timeIntervalSince1970
        ])
        let signingInput = "\(base64URL(header)).\(base64URL(payload))"
        let signature = try key.signature(for: Data(signingInput.utf8), padding: .insecurePKCS1v1_5)
        return "\(signingInput).\(base64URL(signature.rawRepresentation))"
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    func testExpiredAuthorizationRequiresFreshAttempt() {
        XCTAssertEqual(CodexOAuthLogin.LoginError.timedOut.safeDescription,
                       "pollAuthorization: authorization timed out; start again")
        XCTAssertEqual(CodexOAuthLogin.LoginError.rejected(stage: .tokenExchange, status: 400).safeDescription,
                       "tokenExchange: rejected (HTTP 400)")
    }
}

private final class CodexOAuthTestURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.badServerResponse) }
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
