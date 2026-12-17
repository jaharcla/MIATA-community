import Foundation
import XCTest
@testable import MiataCore

final class ColabOAuthTests: XCTestCase {
    private func credential(endpoint: String = MCPOAuthCredential.googleToken, resource: String = MCPOAuthCredential.colabResource) -> MCPOAuthCredential {
        .init(accessToken:"test-access",refreshToken:"test-refresh",clientID:"test.apps.googleusercontent.com",
              issuer:MCPOAuthCredential.googleIssuer,tokenEndpoint:endpoint,resource:resource,expiresAt:.distantPast)
    }
    func testGoogleRefreshUsesCorrectEndpointAndParameters() throws {
        let grant = credential()
        XCTAssertTrue(grant.valid(for:MCPOAuthCredential.colabResource))
        let fields = Dictionary(uniqueKeysWithValues:grant.refreshFields)
        XCTAssertEqual(fields["grant_type"],"refresh_token")
        XCTAssertEqual(fields["refresh_token"],"test-refresh")
        XCTAssertNil(fields["resource"])
        XCTAssertNil(fields["client_secret"])
        XCTAssertFalse(credential(endpoint:"https://evil.example/token").valid(for:MCPOAuthCredential.colabResource))
        XCTAssertFalse(credential(resource:"https://other.example/mcp").valid(for:"https://other.example/mcp"))
    }
    func testOfflinePKCEFlow() throws {
        let attempt = try MCPAuthorization.googleColabAttempt(clientID:"123-test.apps.googleusercontent.com")
        let fields = Dictionary(uniqueKeysWithValues:URLComponents(url:attempt.authorizationURL,resolvingAgainstBaseURL:false)!.queryItems!.map { ($0.name,$0.value ?? "") })
        XCTAssertEqual(fields["access_type"],"offline")
        XCTAssertEqual(fields["prompt"],"consent")
        XCTAssertEqual(fields["scope"],"https://www.googleapis.com/auth/colaboratory")
        XCTAssertEqual(fields["code_challenge_method"],"S256")
        XCTAssertEqual(fields["redirect_uri"],"com.googleusercontent.apps.123-test:/oauthredirect")
        XCTAssertNil(fields["resource"])
        XCTAssertThrowsError(try MCPAuthorization.googleColabAttempt(clientID:"unregistered"))
    }
    func testCredentialRoundTripAndLegacyCompatibility() throws {
        var grant = credential()
        grant.clientSecret = "test-secret"
        let restored = try JSONDecoder().decode(MCPOAuthCredential.self,from:JSONEncoder().encode(grant))
        XCTAssertEqual(restored.refreshToken,"test-refresh")
        XCTAssertEqual(Dictionary(uniqueKeysWithValues:restored.refreshFields)["client_secret"],"test-secret")
        let old = try JSONEncoder().encode(credential())
        XCTAssertNil(try JSONDecoder().decode(MCPOAuthCredential.self,from:old).clientSecret)
    }
}
