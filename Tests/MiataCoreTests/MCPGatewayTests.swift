import XCTest
@testable import MiataCore

final class MCPGatewayTests: XCTestCase {
    func testNamespacesAreStableAndSeparateServers() {
        let a = MCPGateway.toolName(server: "a", tool: "read")
        XCTAssertEqual(a, MCPGateway.toolName(server: "a", tool: "read"))
        XCTAssertNotEqual(a, MCPGateway.toolName(server: "b", tool: "read"))
        XCTAssertLessThanOrEqual(a.count, 64)
    }

    func testConfigurationRejectsUnsafeOrQuarantinedServers() {
        var server = GatewayServer(name: "example", endpoint: "https://example.com/mcp",
                                   authentication: "bearer", enabled: true, quarantined: false, allowedTools: ["read"])
        XCTAssertTrue(server.valid)
        server.quarantined = true
        XCTAssertFalse(server.valid)
        server.enabled = false
        XCTAssertTrue(server.valid)
        server.endpoint = "http://example.com/mcp"
        XCTAssertFalse(server.valid)
        server.endpoint = "https://user:pass@example.com/mcp"
        XCTAssertFalse(server.valid)
    }

    func testDescriptorsRequireSchemasAndPreserveOriginalNames() {
        let mapped = MCPGateway.namespaced(server: "example", tools: [
            ["name": "read", "inputSchema": ["type": "object"]],
            ["name": "invalid"]
        ])
        let key = MCPGateway.toolName(server: "example", tool: "read")
        XCTAssertEqual(mapped.count, 1)
        XCTAssertEqual(mapped[key]?.0, "read")
        XCTAssertEqual(mapped[key]?.1["name"] as? String, key)
    }
    func testOAuthCredentialBindingAndEncoding() throws {
        var credential = MCPOAuthCredential(accessToken: "access", refreshToken: "refresh", clientID: "client",
            issuer: "https://auth.example.com", tokenEndpoint: "https://auth.example.com/token",
            resource: "https://example.com/mcp", expiresAt: Date())
        XCTAssertTrue(credential.valid(for: "https://example.com/mcp"))
        XCTAssertFalse(credential.valid(for: "https://other.example/mcp"))
        credential.tokenEndpoint = "https://evil.example/token"
        XCTAssertFalse(credential.valid(for: credential.resource))
        XCTAssertEqual(String(decoding: MCPOAuthCredential.form([("a", "x +&")]), as: UTF8.self), "a=x%20%2B%26")
    }

    func testTransportMustBeExplicitAndSupported() {
        var server = GatewayServer(name: "example", endpoint: "https://example.com/sse",
                                   authentication: "optional", enabled: true, quarantined: false, allowedTools: [])
        server.transport = "sse"
        XCTAssertTrue(server.valid)
        server.transport = "unknown"
        XCTAssertFalse(server.valid)
    }
    func testPublicHostLexicalPolicyRejectsNumericAliases() throws {
        for host in ["127.0.0.1","0x7f.0.0.1","0x7f.0x0.0x0.0x1","2130706433","localhost","foo.local","foo.localhost","foo.internal","foo.home.arpa","[::1]","a..example.com"] {
            XCTAssertFalse(MCPRemoteHostPolicy.accepts(host),host)
            XCTAssertThrowsError(try MCPAuthorization.secureURL("https://"+host+"/mcp"))
        }
        XCTAssertTrue(MCPRemoteHostPolicy.accepts("api.example.com"))
        XCTAssertTrue(MCPRemoteHostPolicy.accepts("mcp.example-cloud.net"))
    }

    func testOAuthMetadataAndCallbackValidation() async throws {
        let url = try MCPAuthorization.secureURL("https://example.com/mcp")
        XCTAssertEqual(try MCPAuthorization.metadataURL(url, kind: "oauth-protected-resource").absoluteString,
                       "https://example.com/.well-known/oauth-protected-resource/mcp")
        XCTAssertThrowsError(try MCPAuthorization.secureURL("http://example.com/mcp"))
        let attempt = MCPAuthorizationAttempt(authorizationURL:url, callbackScheme:"personal.codex.moonprobe",
            resource:url.absoluteString, issuer:"https://auth.example.com", tokenEndpoint:"https://auth.example.com/token",
            clientID:"client", redirect:MCPAuthorization.redirect, state:"expected", verifier:"verifier")
        do {
            _ = try await MCPAuthorization.finish(attempt, callback: URL(string: MCPAuthorization.redirect + "?state=wrong&code=x")!)
            XCTFail("Invalid state accepted")
        } catch {}
    }
}
