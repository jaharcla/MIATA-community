import XCTest
import MiataProvider
@testable import MiataCore

final class ProviderMigrationAdaptersTests: XCTestCase {
    func testKiroBuilderIdentityAndInvalidRefresh() throws {
        let connection: [String: Any] = ["accessToken":"access", "refreshToken":"refresh", "expiresAt":"2026-12-16T12:30:00.000Z"]
        let metadata: [String: Any] = ["authMethod":"builder-id", "clientId":"client", "clientSecret":"secret", "region":"us-east-1"]
        let account = try XCTUnwrap(ProviderTransferImport.kiroCredential(connection: connection, metadata: metadata))
        XCTAssertEqual(account.method, .awsOIDC)
        XCTAssertEqual(try KiroCredentialLifecycle.refreshRequest(for: account).url?.host, "oidc.us-east-1.amazonaws.com")
        XCTAssertNil(ProviderTransferImport.kiroCredential(connection: connection, metadata: ["authMethod":"unknown"]))
    }

    func testKiroProfileUsesExactLoginMethod() throws {
        let connection: [String:Any] = ["accessToken":"access", "refreshToken":"refresh", "expiresAt":"2026-12-16T12:30:00.000Z"]
        var metadata: [String:Any] = ["authMethod":"builder-id", "clientId":"client", "clientSecret":"secret", "region":"us-east-1"]
        let builder = try XCTUnwrap(ProviderTransferImport.kiroCredential(connection: connection, metadata: metadata))
        XCTAssertEqual(builder.profileARN, KiroCredential.importProfile(stored:nil, authMethod:"builder-id", loginProvider:nil))
        XCTAssertNotNil(builder.profileARN)
        metadata["authMethod"] = "idc"
        XCTAssertNil(try XCTUnwrap(ProviderTransferImport.kiroCredential(connection:connection, metadata:metadata)).profileARN)
        XCTAssertEqual(KiroCredential.importProfile(stored:"account-profile", authMethod:"builder-id", loginProvider:nil), "account-profile")
        XCTAssertNotNil(KiroCredential.importProfile(stored:nil, authMethod:"imported", loginProvider:"github"))
        XCTAssertNil(KiroCredential.importProfile(stored:nil, authMethod:"imported", loginProvider:nil))
        XCTAssertNil(KiroCredential.importProfile(stored:nil, authMethod:"external_idp", loginProvider:nil))
    }

    func testOpenCodeWireRestrictionsAndEndpoints() throws {
        XCTAssertTrue(ProviderTransferImport.openCodeChatModel("big-pickle", provider:"opencode-zen"))
        XCTAssertFalse(ProviderTransferImport.openCodeChatModel("gpt-5.6-luna", provider:"opencode-zen"))
        XCTAssertTrue(ProviderTransferImport.openCodeChatModel("glm-5.2", provider:"opencode-go"))
        let base = try XCTUnwrap(URL(string:"https://opencode.ai/zen/go/v1"))
        XCTAssertEqual(ProviderTransferImport.catalogueURL(provider:"opencode-go", baseURL:base)?.absoluteString,
                       "https://opencode.ai/zen/v1/models")
        XCTAssertTrue(ProviderTransferImport.zeroOpenCodePrice(["cost":["text":["input":["price":0],"output":["price":0]]]]))
        XCTAssertFalse(ProviderTransferImport.zeroOpenCodePrice(["cost":["text":["input":["price":0],"output":["price":1]]]]))
        XCTAssertFalse(ProviderTransferImport.zeroOpenCodePrice([:]))
        XCTAssertNil(ProviderTransferImport.catalogueURL(provider:"opencode-go", baseURL:URL(string:"https://example.com")!))
    }
}
