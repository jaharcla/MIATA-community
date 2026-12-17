import Foundation
import XCTest
@testable import MiataCore

final class ApplicationInferenceTokensTests: XCTestCase {
    func testDistinctTokensAndPersistenceWithoutRawBearer() throws {
        var registry = ApplicationInferenceTokens()
        let a = try registry.issue(application: "InfiniteBoard", lifetime: 60)
        let b = try registry.issue(application: "StudyAI", lifetime: 60)
        XCTAssertNotEqual(a.token, b.token)
        XCTAssertEqual(registry.authenticate(a.token)?.application, "InfiniteBoard")
        XCTAssertEqual(registry.authenticate(b.token)?.id, b.id)
        let data = try JSONEncoder().encode(registry)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(a.token))
        let loaded = try JSONDecoder().decode(ApplicationInferenceTokens.self, from: data)
        XCTAssertEqual(loaded.authenticate(a.token)?.id, a.id)
        XCTAssertNil(loaded.authenticate("wrong"))
    }

    func testExpiryRevocationAndValidation() throws {
        let now = Date(timeIntervalSince1970: 1000)
        var registry = ApplicationInferenceTokens()
        let a = try registry.issue(application: "app", lifetime: 30, now: now)
        let b = try registry.issue(application: "app", lifetime: 60, now: now)
        XCTAssertNotNil(registry.authenticate(a.token, now: now))
        XCTAssertNil(registry.authenticate(a.token, now: now.addingTimeInterval(30)))
        try registry.revoke(id: b.id)
        XCTAssertNil(registry.authenticate(b.token, now: now))
        XCTAssertThrowsError(try registry.revoke(id: b.id))
        XCTAssertThrowsError(try registry.issue(application: "", lifetime: 1))
        XCTAssertThrowsError(try registry.issue(application: "app", lifetime: .infinity))
        XCTAssertThrowsError(try registry.issue(application: "app", lifetime: 0))
    }
}