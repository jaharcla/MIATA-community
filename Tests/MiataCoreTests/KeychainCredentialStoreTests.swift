import XCTest
@testable import MiataCore

final class KeychainCredentialStoreTests: XCTestCase {
    func testAtomicWriteFailureRestoresExistingValuesAndRemovesNewValues() {
        var values = ["provider:apiKey": "old"]
        var writes = 0

        XCTAssertThrowsError(try KeychainCredentialStore.applyAtomically([
            ("apiKey", "new", "provider"),
            ("baseURL", "https://example.test", "provider")
        ], read: { key, scope in values["\(scope):\(key)"] }, write: { value, key, scope in
            writes += 1
            if writes == 2 { throw TestFailure.injected }
            values["\(scope):\(key)"] = value
        }, delete: { key, scope in
            values.removeValue(forKey: "\(scope):\(key)")
        }))

        XCTAssertEqual(values, ["provider:apiKey": "old"])
    }

    func testAtomicWriteFailureRestoresAbsentAndPreexistingValues() {
        var values = ["provider:apiKey": "old"]
        var writes = 0

        XCTAssertThrowsError(try KeychainCredentialStore.applyAtomically([
            ("apiKey", "new", "provider"),
            ("baseURL", "https://example.test", "provider")
        ], read: { key, scope in values["\(scope):\(key)"] }, write: { value, key, scope in
            writes += 1
            if writes == 2 { throw TestFailure.injected }
            values["\(scope):\(key)"] = value
        }, delete: { key, scope in
            values.removeValue(forKey: "\(scope):\(key)")
        }))

        XCTAssertNil(values["provider:baseURL"])
        XCTAssertEqual(values["provider:apiKey"], "old")
    }

    private enum TestFailure: Error { case injected }
}
