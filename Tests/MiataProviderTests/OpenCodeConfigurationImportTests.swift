import Foundation
import XCTest
@testable import MiataProvider

final class OpenCodeConfigurationImportTests: XCTestCase {
    func testImportsOnlyBaseURLAndModelChoices() throws {
        let data = Data(#"{"provider":{"omniroute":{"options":{"baseURL":"http://localhost:20128/v1","apiKey":"do-not-import"},"models":{"auto/best-coding":{"name":"Auto Best Coding"},"auto/best-fast":{}}}}}"#.utf8)

        let metadata = try OpenCodeConfigurationImport.providerMetadata(from: data, providerID: "omniroute")

        XCTAssertEqual(metadata.baseURL?.absoluteString, "http://localhost:20128/v1")
        XCTAssertEqual(metadata.models, [
            ImportedProviderModel(id: "auto/best-coding", name: "Auto Best Coding"),
            ImportedProviderModel(id: "auto/best-fast", name: "auto/best-fast")
        ])
    }

    func testMissingProviderIsRejected() {
        XCTAssertThrowsError(try OpenCodeConfigurationImport.providerMetadata(
            from: Data(#"{"provider":{}}"#.utf8),
            providerID: "missing"
        ))
    }

    func testImportsMultipleAPIKeyAccountsAndReportsOAuthAsUnsupported() throws {
        let configuration = Data(#"{"provider":{"omniroute":{"name":"OmniRoute","options":{"baseURL":"http://localhost:20128/v1"},"models":{"auto/best":{"name":"Best"}}},"openai":{"options":{"baseURL":"https://api.openai.com/v1"},"models":{"gpt-4o":{}}}}}"#.utf8)
        let auth = Data(#"{"omniroute":{"type":"api","key":"gateway-key"},"openai":{"type":"api","key":"openai-key"},"anthropic":{"type":"oauth","access":"short-lived","refresh":"refresh-token"}}"#.utf8)

        let imported = try OpenCodeConfigurationImport.providerAccounts(from: configuration, auth: auth)

        XCTAssertEqual(imported.providers.map(\.id), ["omniroute", "openai"])
        XCTAssertEqual(imported.providers.map(\.credential), ["gateway-key", "openai-key"])
        XCTAssertEqual(imported.providers[0].models, [ProviderModel(id: "auto/best", name: "Best")])
        XCTAssertEqual(imported.unsupportedOAuthProviders, ["anthropic"])
    }

    func testDoesNotImportUnrecognizedOrOAuthCredentialsAsAPIKeys() throws {
        let configuration = Data(#"{"provider":{"oauth-provider":{"options":{"baseURL":"https://example.test/v1"},"models":{"model":{}}}}}"#.utf8)
        let auth = Data(#"{"oauth-provider":{"type":"oauth","access":"token","refresh":"refresh"}}"#.utf8)

        let imported = try OpenCodeConfigurationImport.providerAccounts(from: configuration, auth: auth)

        XCTAssertTrue(imported.providers.isEmpty)
        XCTAssertEqual(imported.unsupportedOAuthProviders, ["oauth-provider"])
    }
}
