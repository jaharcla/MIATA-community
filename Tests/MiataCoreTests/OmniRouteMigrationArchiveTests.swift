import Crypto
import Foundation
import MiataProvider
import _CryptoExtras
import XCTest
import FlyingFox
import CZlib
@testable import MiataCore

final class OmniRouteMigrationArchiveTests: XCTestCase {
    func testRFC7914ScryptVectors() throws {
        let small = try KDF.Scrypt.deriveKey(from: Data(), salt: Data(), outputByteCount: 64,
                                             rounds: 16, blockSize: 1, parallelism: 1, maxMemory: 1024 * 1024)
        XCTAssertEqual(small.withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined(),
                       "77d6576238657b203b19ca42c18a0497f16b4844e3074ae8dfdffa3fede21442fcd0069ded0948f8326a753a0fc81f17e8d3e0fb2e0d3628cf35e20c38d18906")
    }

    func testArchiveInboxStagesReadableBytesWithExactReceiptAndRejectsReplay() async throws {
        let server = MiataServer(credentialStore: KeychainCredentialStore(service: UUID().uuidString))
        let token = try await server.authorizeArchiveUpload()
        let body = Data(#"{"format":"omniroute-msi-migration","version":1,"alg":"aes-256-gcm","kdf":"scrypt","n":32768,"r":8,"p":1,"compression":"gzip","salt":"AAAAAAAAAAAAAAAAAAAAAA==","iv":"AAAAAAAAAAAAAAAA","tag":"AAAAAAAAAAAAAAAAAAAAAA==","data":"AAAA"}"#.utf8)
        let request = HTTPRequest(method: "POST", version: .http11, path: "/migration/inbox", query: [],
                                  headers: [.authorization: "Bearer \(token)", .contentType: "application/octet-stream",
                                            .contentLength: String(body.count)], body: body)
        let response = try await server.acceptArchiveUpload(request)
        XCTAssertEqual(response.statusCode, HTTPStatusCode.created)
        let pendingReceipt = try await server.pendingArchiveReceipt()
        let pendingURL = await server.pendingArchive()
        let receipt = try XCTUnwrap(pendingReceipt)
        let url = try XCTUnwrap(pendingURL)
        XCTAssertEqual(try Data(contentsOf: url), body)
        XCTAssertEqual(receipt["byteCount"] as? Int, body.count)
        XCTAssertEqual(receipt["sha256"] as? String,
                       SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined().uppercased())
        let replay = try await server.acceptArchiveUpload(request)
        XCTAssertEqual(replay.statusCode, .unauthorized)
        XCTAssertEqual(try Data(contentsOf: url), body)
        await server.discardPendingArchive()
    }

    func testCloudflareAccountCatalogueUsesFixedHostAndRejectsInvalidIdentity() throws {
        let account = String(repeating: "a", count: 32)
        let base = try XCTUnwrap(ProviderTransferImport.cloudflareBaseURL(accountID: account))
        XCTAssertEqual(base.absoluteString, "https://api.cloudflare.com/client/v4/accounts/\(account)/ai/v1")
        let catalogue = try XCTUnwrap(ProviderTransferImport.catalogueURL(provider: "cloudflare-ai", baseURL: base))
        XCTAssertEqual(catalogue.host, "api.cloudflare.com")
        XCTAssertEqual(catalogue.path, "/client/v4/accounts/\(account)/ai/models/search")
        XCTAssertTrue(catalogue.absoluteString.contains("format=openrouter"))
        XCTAssertNil(ProviderTransferImport.cloudflareBaseURL(accountID: "../bad"))
        XCTAssertNil(ProviderTransferImport.catalogueURL(provider: "cloudflare-ai", baseURL: URL(string: "https://evil.example/client/v4/accounts/\(account)/ai/v1")!))
    }

    func testProviderErrorMessagesNeverEchoUpstreamBodies() {
        let syntheticSecret = "fixture-private-credential"
        let response = MiataServer.safeProviderMessage(ProviderError.upstream(status: 429, body: syntheticSecret))
        XCTAssertEqual(response, "Provider returned HTTP 429")
        XCTAssertFalse(response.contains(syntheticSecret))
        XCTAssertFalse(MiataServer.safeProviderMessage(ProviderError.invalidConfiguration(syntheticSecret)).contains(syntheticSecret))
    }

    func testServerStartupFailureDescriptionsAreStageSpecificAndRedacted() {
        XCTAssertEqual(MiataServer.StartupError.failed(.credentials).safeDescription,
                       "serverCredentialReload: server credential reload failed")
        XCTAssertEqual(MiataServer.StartupError.failed(.bind).safeDescription,
                       "serverStart: HTTP listener could not start")
    }

    func testServerStartIsIdempotentAfterSuccessfulStart() async throws {
        let server = MiataServer(credentialStore: KeychainCredentialStore(service: UUID().uuidString))
        #if canImport(Security)
        try await server.start()
        try await server.start()
        await server.stop()
        #else
        do {
            try await server.start()
            XCTFail("Expected credential failure without Keychain")
        } catch let error as MiataServer.StartupError {
            XCTAssertEqual(error, .failed(.credentials))
        }
        #endif
    }

    func testCodexOAuthSyntheticTokensPersistAsDeviceOnlyFields() throws {
        let store = KeychainCredentialStore(service: UUID().uuidString)
        let tokens = CodexOAuthTokens(accessToken: "synthetic-access", refreshToken: "synthetic-refresh",
                                     idToken: "synthetic-id", accountID: "synthetic-account",
                                     email: "fixture@example.test", expiresAt: Date(timeIntervalSince1970: 1234),
                                     clientID: "oaiapp_synthetic", scopes: ["chatgpt.tokens.use.direct", "resource.invoke"])
        XCTAssertEqual(tokens.accessToken, "synthetic-access")
        XCTAssertEqual(tokens.refreshToken, "synthetic-refresh")
        XCTAssertEqual(tokens.accountID, "synthetic-account")
        XCTAssertEqual(tokens.email, "fixture@example.test")
        XCTAssertEqual(tokens.expiresAt.timeIntervalSince1970, 1234)
        #if !canImport(Security)
        XCTAssertThrowsError(try CodexOAuthLogin.persist(tokens, to: store)) {
            XCTAssertEqual($0 as? KeychainCredentialStore.StoreError, .securityUnavailable)
        }
        #endif
    }

    func testExporterNodeWithoutOptionalAPITypeImportsCompatibleAPIKeyAccount() throws {
        let passphrase = "Nested transfer passphrase"
        let salt = Data(repeating: 0x41, count: 16)
        let nonce = try AES.GCM.Nonce(data: Data(repeating: 0x42, count: 12))
        let payload = Data(#"{"providerConnections":[{"sourceId":"acct-2","provider":"openai-compatible-test","authType":"apikey","apiKey":"fixture-key","defaultModel":"model-a"},{"sourceId":"acct-3","provider":"openai-compatible-test","authType":"apikey","apiKey":"another-fixture-key","defaultModel":"model-b"},{"sourceId":"acct-4","provider":"groq","authType":"apikey","apiKey":"synthetic-groq-key","defaultModel":"test-model"}],"providerNodes":[{"sourceId":"openai-compatible-test","type":"openai-compatible","name":"Test","baseUrl":"https://provider.example.test/v1"}]}"#.utf8)
        let key = try ProviderConfigurationImport.deriveMigrationKey(password: passphrase, salt: salt, n: 32768)
        let sealed = try AES.GCM.seal(payload, using: SymmetricKey(data: Data(key)), nonce: nonce,
                                      authenticating: Data("omniroute-provider-transfer:v1".utf8))
        let bundle = try JSONSerialization.data(withJSONObject: [
            "format": "omniroute-provider-transfer", "version": 1,
            "sealed": ["alg": "aes-256-gcm", "kdf": "scrypt", "n": 32768, "r": 8, "p": 1,
                       "salt": salt.base64EncodedString(), "iv": Data(nonce).base64EncodedString(),
                       "tag": sealed.tag.base64EncodedString(), "data": sealed.ciphertext.base64EncodedString()]
        ])

        let result = try ProviderTransferImport.decode(bundle, passphrase: passphrase)
        XCTAssertEqual(result.providers.map(\.id), ["imported-acct-2", "imported-acct-3", "imported-acct-4"])
        XCTAssertEqual(result.providers.last?.baseURL.absoluteString, "https://api.groq.com/openai/v1")
        XCTAssertEqual(result.unsupportedConnectionCount, 0)
        XCTAssertTrue(result.unsupportedReasonCounts.isEmpty)
    }

    func testRealShapeMissingDefaultAndFreeOnlyAreNotSilentlyActivated() throws {
        let passphrase = "Nested transfer passphrase"
        let salt = Data(repeating: 0x31, count: 16)
        let nonce = try AES.GCM.Nonce(data: Data(repeating: 0x32, count: 12))
        let payload = Data(#"{"providerConnections":[{"sourceId":"router","provider":"openai-compatible-chat-fixture","authType":"apikey","apiKey":"fixture","providerSpecificData":{"importFreeModelsOnly":true}},{"sourceId":"gemini","provider":"gemini","authType":"apikey","apiKey":"fixture"},{"sourceId":"disabled","provider":"deepseek-web","authType":"apikey","apiKey":"fixture","providerSpecificData":{"operatorDisabledAt":"2026-12-15"}},{"sourceId":"freeonly","provider":"aion","authType":"apikey","apiKey":"fixture","defaultModel":"ordinary-model","providerSpecificData":{"importFreeModelsOnly":true}},{"sourceId":"unknown","provider":"unknown-provider","authType":"apikey","apiKey":"fixture"}],"providerNodes":[{"sourceId":"openai-compatible-chat-fixture","type":"openai-compatible","name":"OpenRouter","apiType":"chat","baseUrl":"https://openrouter.ai/api/v1"}]}"#.utf8)
        let key = try ProviderConfigurationImport.deriveMigrationKey(password: passphrase, salt: salt, n: 32768)
        let sealed = try AES.GCM.seal(payload, using: SymmetricKey(data: Data(key)), nonce: nonce, authenticating: Data("omniroute-provider-transfer:v1".utf8))
        let bundle = try JSONSerialization.data(withJSONObject: ["format": "omniroute-provider-transfer", "version": 1, "sealed": ["alg": "aes-256-gcm", "kdf": "scrypt", "n": 32768, "r": 8, "p": 1, "salt": salt.base64EncodedString(), "iv": Data(nonce).base64EncodedString(), "tag": sealed.tag.base64EncodedString(), "data": sealed.ciphertext.base64EncodedString()]])
        let result = try ProviderTransferImport.decode(bundle, passphrase: passphrase)
        XCTAssertTrue(result.providers.isEmpty)
        XCTAssertEqual(result.pendingDiscovery.count, 3)
        XCTAssertEqual(result.unsupportedConnectionCount, 5)
        XCTAssertEqual(result.unsupportedReasonCounts[.operatorDisabled], 1)
        XCTAssertEqual(result.unsupportedReasonCounts[.freeModelUnverified], 2)
        XCTAssertEqual(result.pendingDiscovery.first?.providerID, "openrouter")
        XCTAssertEqual(result.pendingDiscovery.first?.sourceProviderID, "openai-compatible-chat-fixture")
        XCTAssertTrue(ProviderTransferImport.isExplicitFreeModel("example/model:free", provider: "openrouter"))
        XCTAssertFalse(ProviderTransferImport.isExplicitFreeModel("example/model:free", provider: "aion"))
        XCTAssertFalse(ProviderTransferImport.isExplicitFreeModel("paid-model", provider: "openrouter"))
    }

    func testIncompleteOAuthAccountsAreRejected() throws {
        let passphrase = "Nested transfer passphrase"
        let salt = Data(repeating: 0x51, count: 16)
        let nonce = try AES.GCM.Nonce(data: Data(repeating: 0x52, count: 12))
        let payload = Data(#"{"providerConnections":[{"sourceId":"codex-account","provider":"codex","authType":"oauth","accessToken":"synthetic-codex-token","defaultModel":"gpt-5.5"},{"sourceId":"kiro-account","provider":"kiro","authType":"oauth","accessToken":"synthetic-kiro-token","defaultModel":"claude-sonnet-4.5"}],"providerNodes":[]}"#.utf8)
        let key = try ProviderConfigurationImport.deriveMigrationKey(password: passphrase, salt: salt, n: 32768)
        let sealed = try AES.GCM.seal(payload, using: SymmetricKey(data: Data(key)), nonce: nonce,
                                      authenticating: Data("omniroute-provider-transfer:v1".utf8))
        let bundle = try JSONSerialization.data(withJSONObject: [
            "format": "omniroute-provider-transfer", "version": 1,
            "sealed": ["alg": "aes-256-gcm", "kdf": "scrypt", "n": 32768, "r": 8, "p": 1,
                       "salt": salt.base64EncodedString(), "iv": Data(nonce).base64EncodedString(),
                       "tag": sealed.tag.base64EncodedString(), "data": sealed.ciphertext.base64EncodedString()]
        ])

        let result = try ProviderTransferImport.decode(bundle, passphrase: passphrase)
        XCTAssertTrue(result.providers.isEmpty)
        XCTAssertEqual(result.unsupportedConnectionCount, 2)
        XCTAssertEqual(result.unsupportedReasonCounts[.unsupportedProviderType], 1)
        XCTAssertEqual(result.unsupportedReasonCounts[.unsupportedAuthentication], 1)
        XCTAssertNil(result.unsupportedReasonCounts[.missingNode])
    }

    func testSyntheticKnownAnswerSelfTest() throws {
        XCTAssertNoThrow(try ProviderConfigurationImport.selfTestMigrationArchive())
    }

    func testOpensExporterCompatibleArchiveAndPreservesOpaqueInnerBundle() throws {
        let passphrase = "NFC passphrase 123"
        let inner = #"{"format":"omniroute-provider-transfer","version":1,"sealed":{"alg":"aes-256-gcm","kdf":"scrypt","n":32768,"r":8,"p":1,"salt":"AAAAAAAAAAAAAAAAAAAAAA==","iv":"AAAAAAAAAAAAAAAA","tag":"AAAAAAAAAAAAAAAAAAAAAA==","data":"AAAA"}}"#
        let payload = """
        {"format":"omniroute-msi-migration","version":1,"exportedAt":"2026-12-15T00:00:00.000Z","providerTransfer":\(inner),"mcpConfigs":[{"client":"cursor","servers":{"local":{"command":"node"}}}]}
        """
        let archive = try makeArchive(payload: payload, passphrase: passphrase, n: 32768)

        let result = try OmniRouteMigrationArchive.decode(archive, passphrase: passphrase)

        XCTAssertEqual(result.exportedAt, "2026-12-15T00:00:00.000Z")
        let parsedTransfer = try JSONSerialization.jsonObject(with: result.providerTransfer) as! [String: Any]
        XCTAssertEqual(parsedTransfer["format"] as? String, "omniroute-provider-transfer")
        XCTAssertNotNil(parsedTransfer["sealed"])
        XCTAssertTrue(String(decoding: result.mcpConfigs, as: UTF8.self).contains("cursor"))
    }

    func testReportsMalformedCompressedPayloadSeparately() throws {
        let archive = try makeArchive(compressedPayload: Data("not gzip".utf8), passphrase: "Synthetic passphrase", n: 16384)
        XCTAssertThrowsError(try OmniRouteMigrationArchive.decode(archive, passphrase: "Synthetic passphrase")) {
            XCTAssertEqual($0 as? ProviderConfigurationImport.MigrationArchiveError, .decompression)
        }
        XCTAssertFalse(String(describing: ProviderConfigurationImport.MigrationArchiveError.decompression).contains("Synthetic"))
    }

    func testReportsArchiveFailureStagesWithoutSensitiveDetails() throws {
        XCTAssertThrowsError(try OmniRouteMigrationArchive.decode(Data("{}".utf8), passphrase: "long enough passphrase")) {
            XCTAssertEqual($0 as? ProviderConfigurationImport.MigrationArchiveError, .envelope)
        }
        let passphrase = "Correct synthetic passphrase"
        let archive = try makeArchive(payload: #"{"format":"omniroute-msi-migration","version":1,"providerTransfer":{},"mcpConfigs":[]}"#,
                                      passphrase: passphrase, n: 16384)
        XCTAssertThrowsError(try OmniRouteMigrationArchive.decode(archive, passphrase: "Wrong synthetic passphrase")) {
            XCTAssertEqual($0 as? ProviderConfigurationImport.MigrationArchiveError, .aesGCM)
        }
    }

    func testAcceptsMinimumKDFAndNFCNormalizesPassphrase() throws {
        let passphrase = "Cafe\u{301} passphrase"
        let normalizedPassphrase = "Café passphrase"
        let payload = #"{"format":"omniroute-msi-migration","version":1,"providerTransfer":{"opaque":true},"mcpConfigs":[]}"#
        let archive = try makeArchive(payload: payload, passphrase: normalizedPassphrase, n: 16384)

        let result = try OmniRouteMigrationArchive.decode(archive, passphrase: passphrase)

        let transfer = try JSONSerialization.jsonObject(with: result.providerTransfer) as? [String: Any]
        XCTAssertEqual(transfer?["opaque"] as? Bool, true)
    }

    func testAcceptsMaximumKDFWorkFactor() throws {
        let passphrase = "NFC passphrase 123"
        let payload = #"{"format":"omniroute-msi-migration","version":1,"providerTransfer":{},"mcpConfigs":[]}"#
        let archive = try makeArchive(payload: payload, passphrase: passphrase, n: 65536)

        XCTAssertNoThrow(try OmniRouteMigrationArchive.decode(archive, passphrase: passphrase))
    }

    func testRejectsBadPassphraseAndOutOfBoundsKDFBeforeDerivation() throws {
        let invalid = Data(#"{"format":"omniroute-msi-migration","version":1,"alg":"aes-256-gcm","kdf":"scrypt","n":131072,"r":8,"p":1,"compression":"gzip","salt":"AAAAAAAAAAAAAAAAAAAAAA==","iv":"AAAAAAAAAAAAAAAA","tag":"AAAAAAAAAAAAAAAAAAAAAA==","data":"AAAA"}"#.utf8)
        XCTAssertThrowsError(try OmniRouteMigrationArchive.decode(invalid, passphrase: "a sufficiently long passphrase"))
        XCTAssertThrowsError(try OmniRouteMigrationArchive.decode(Data("{}".utf8), passphrase: "a sufficiently long passphrase"))
    }

    func testDecryptsNestedProviderTransferAndRejectsWrongPassphrase() throws {
        let passphrase = "Nested transfer passphrase"
        let salt = Data(repeating: 0x31, count: 16)
        let nonce = try AES.GCM.Nonce(data: Data(repeating: 0x32, count: 12))
        let nestedPayload = Data(#"{"providerConnections":[{"sourceId":"acct-1","provider":"openai-compatible-test","authType":"apikey","apiKey":"fixture-key","defaultModel":"model-a","name":"Account"},{"sourceId":"acct-unsupported","provider":"openai-compatible-test","authType":"oauth","apiKey":"","defaultModel":"model-b"}],"providerNodes":[{"sourceId":"openai-compatible-test","type":"openai-compatible","name":"Test","prefix":"test","apiType":"chat","baseUrl":"https://provider.example.test/v1","chatPath":"/chat/completions","modelsPath":"/models","customHeaders":{"Authorization":"Bearer ${apiKey}"}}]}"#.utf8)
        let key = try ProviderConfigurationImport.deriveMigrationKey(password: passphrase, salt: salt, n: 32768)
        let sealed = try AES.GCM.seal(nestedPayload, using: SymmetricKey(data: Data(key)), nonce: nonce,
                                      authenticating: Data("omniroute-provider-transfer:v1".utf8))
        let bundle = try JSONSerialization.data(withJSONObject: [
            "format": "omniroute-provider-transfer", "version": 1,
            "sealed": ["alg": "aes-256-gcm", "kdf": "scrypt", "n": 32768, "r": 8, "p": 1,
                       "salt": salt.base64EncodedString(), "iv": Data(nonce).base64EncodedString(),
                       "tag": sealed.tag.base64EncodedString(), "data": sealed.ciphertext.base64EncodedString()]
        ])

        let result = try ProviderTransferImport.decode(bundle, passphrase: passphrase)
        XCTAssertEqual(result.providers.map(\.id), ["imported-acct-1"])
        XCTAssertEqual(result.providers.first?.credential, "fixture-key")
        XCTAssertEqual(result.providers.first?.models.map(\.id), ["model-a"])
        XCTAssertEqual(result.unsupportedConnectionCount, 1)
        XCTAssertEqual(result.unsupportedReasonCounts[.unsupportedAuthentication], 1)
        let unsupportedPayload = Data(#"{"providerConnections":[{"sourceId":"oauth-only","provider":"openai-compatible-test","authType":"oauth","accessToken":"token","defaultModel":"model-a"}],"providerNodes":[{"sourceId":"openai-compatible-test","type":"openai-compatible","name":"Test","baseUrl":"https://provider.example.test/v1"}]}"#.utf8)
        let unsupportedSealed = try AES.GCM.seal(unsupportedPayload, using: SymmetricKey(data: Data(key)), nonce: nonce,
                                                authenticating: Data("omniroute-provider-transfer:v1".utf8))
        let unsupportedBundle = try JSONSerialization.data(withJSONObject: [
            "format": "omniroute-provider-transfer", "version": 1,
            "sealed": ["alg": "aes-256-gcm", "kdf": "scrypt", "n": 32768, "r": 8, "p": 1,
                       "salt": salt.base64EncodedString(), "iv": Data(nonce).base64EncodedString(),
                       "tag": unsupportedSealed.tag.base64EncodedString(), "data": unsupportedSealed.ciphertext.base64EncodedString()]
        ])
        let unsupportedResult = try ProviderTransferImport.decode(unsupportedBundle, passphrase: passphrase)
        XCTAssertTrue(unsupportedResult.providers.isEmpty)
        XCTAssertEqual(unsupportedResult.unsupportedConnectionCount, 1)
        XCTAssertEqual(unsupportedResult.unsupportedReasonCounts[.unsupportedAuthentication], 1)
        XCTAssertThrowsError(try ProviderTransferImport.decode(bundle, passphrase: "another passphrase"))
    }

    private func gzip(_ data: Data) throws -> Data {
        var stream = z_stream()
        guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw NSError(domain: "gzip", code: 1) }
        defer { deflateEnd(&stream) }
        return try data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)
            var output = Data()
            var status: Int32 = Z_OK
            repeat {
                var chunk = [UInt8](repeating: 0, count: 4096)
                let count = chunk.withUnsafeMutableBufferPointer { buffer -> Int in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)
                    status = deflate(&stream, Z_FINISH)
                    return buffer.count - Int(stream.avail_out)
                }
                guard status == Z_OK || status == Z_STREAM_END else { throw NSError(domain: "gzip", code: 2) }
                output.append(contentsOf: chunk.prefix(count))
            } while status != Z_STREAM_END
            return output
        }
    }

    private func makeArchive(payload: String, passphrase: String, n: Int) throws -> Data {
        try makeArchive(compressedPayload: gzip(Data(payload.utf8)), passphrase: passphrase, n: n)
    }

    private func makeArchive(compressedPayload: Data, passphrase: String, n: Int) throws -> Data {
        let compressed = compressedPayload
        let salt = Data(repeating: 0x61, count: 16)
        let nonce = try AES.GCM.Nonce(data: Data(repeating: 0x62, count: 12))
        let key = try ProviderConfigurationImport.deriveMigrationKey(password: passphrase, salt: salt, n: n)
        let sealed = try AES.GCM.seal(compressed, using: SymmetricKey(data: Data(key)), nonce: nonce,
                                      authenticating: Data("omniroute-msi-migration:v1".utf8))
        return try JSONSerialization.data(withJSONObject: [
            "format": "omniroute-msi-migration", "version": 1, "alg": "aes-256-gcm", "kdf": "scrypt",
            "n": n, "r": 8, "p": 1, "compression": "gzip", "salt": salt.base64EncodedString(),
            "iv": Data(nonce).base64EncodedString(), "tag": sealed.tag.base64EncodedString(),
            "data": sealed.ciphertext.base64EncodedString()
        ])
    }
}
