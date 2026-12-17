import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MiataProvider

final class KiroCredentialLifecycleTests: XCTestCase {
    private func credential(_ method: KiroCredential.Method) -> KiroCredential {
        KiroCredential(method: method, accessToken: "old", refreshToken: "refresh",
                       expiresAt: .distantPast, region: "us-east-1", clientID: "client",
                       clientSecret: "secret", profileARN: "profile")
    }

    func testAWSAndImportedRoutesDiffer() throws {
        let aws = try KiroCredentialLifecycle.refreshRequest(for: credential(.awsOIDC))
        XCTAssertEqual(aws.url?.host, "oidc.us-east-1.amazonaws.com")
        let object = try JSONSerialization.jsonObject(with: XCTUnwrap(aws.httpBody)) as? [String: String]
        XCTAssertEqual(object?["grantType"], "refresh_token")
        let imported = try KiroCredentialLifecycle.refreshRequest(for: credential(.imported))
        XCTAssertEqual(imported.url?.host, "prod.us-east-1.auth.desktop.kiro.dev")
        let social = try JSONSerialization.jsonObject(with: XCTUnwrap(imported.httpBody)) as? [String: String]
        XCTAssertEqual(social, ["refreshToken": "refresh"])
    }

    func testRejectsUntrustedEndpointsAndRegions() throws {
        var c = credential(.externalIdP)
        c.scopes = ["offline_access"]
        c.tokenEndpoint = "https://login.microsoftonline.com.attacker.example/token"
        XCTAssertThrowsError(try KiroCredentialLifecycle.refreshRequest(for: c))
        c.tokenEndpoint = "http://login.microsoftonline.com/token"
        XCTAssertThrowsError(try KiroCredentialLifecycle.refreshRequest(for: c))
        c.tokenEndpoint = "https://login.microsoftonline.com/tenant/token"
        let request = try KiroCredentialLifecycle.refreshRequest(for: c)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains("grant_type=refresh_token"))
        XCTAssertFalse(body.contains("secret"))
        c = credential(.awsOIDC)
        c.region = "us-east-1.attacker.example"
        XCTAssertThrowsError(try KiroCredentialLifecycle.refreshRequest(for: c))
    }

    func testRefreshPersistsRotation() async throws {
        let store = KiroTestStore()
        let lifecycle = KiroCredentialLifecycle(credential: credential(.social), persist: { await store.save($0) }, transport: { request in
            let response = HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"accessToken":"new","refreshToken":"rotated","expiresIn":3600}"#.utf8), response)
        })
        let updated = try await lifecycle.current()
        let saved = await store.value
        XCTAssertEqual(updated.refreshToken, "rotated")
        XCTAssertEqual(saved, updated)
        let cached = try await lifecycle.current()
        XCTAssertEqual(cached, updated)
    }

    func testRotatedTokenSurvivesPersistenceFailure() async throws {
        let store = FlakyRefreshStore()
        let lifecycle = KiroCredentialLifecycle(credential: credential(.social), persist: { try await store.saveWithFailure($0) }, transport: { request in
            await store.recordRefresh()
            let response = HTTPURLResponse(url:try XCTUnwrap(request.url),statusCode:200,httpVersion:nil,headerFields:nil)!
            return (Data(#"{"accessToken":"new","refreshToken":"rotated","expiresIn":3600}"#.utf8),response)
        })
        do { _ = try await lifecycle.current(); XCTFail("Expected first write to fail") }
        catch {}
        let updated = try await lifecycle.current()
        XCTAssertEqual(updated.refreshToken,"rotated")
        let refreshes = await store.refreshes
        let saved = await store.value
        XCTAssertEqual(refreshes,1)
        XCTAssertEqual(saved,updated)
    }

    func testInvalidGrantDoesNotPersist() async throws {
        let store = KiroTestStore()
        let lifecycle = KiroCredentialLifecycle(credential: credential(.awsOIDC), persist: { await store.save($0) }, transport: { request in
            let response = HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 400, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"__type":"InvalidGrantException"}"#.utf8), response)
        })
        do {
            _ = try await lifecycle.current()
            XCTFail("Expected reauthentication")
        } catch {
            XCTAssertEqual(error as? KiroCredentialError, .reauthenticationRequired)
        }
        let saved = await store.value
        XCTAssertNil(saved)
    }
}

private actor KiroTestStore {
    var value: KiroCredential?
    func save(_ credential: KiroCredential) { value = credential }
}


private actor FlakyRefreshStore {
    var refreshes = 0
    var attempts = 0
    var value: KiroCredential?
    func recordRefresh() { refreshes += 1 }
    func saveWithFailure(_ c: KiroCredential) throws {
        attempts += 1
        if attempts == 1 { throw CocoaError(.fileWriteNoPermission) }
        value = c
    }
}
