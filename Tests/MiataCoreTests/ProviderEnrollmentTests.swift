import XCTest
@testable import MiataCore

final class ProviderEnrollmentTests: XCTestCase {
    private func envelope() -> [String:Any] {
        ["version":1, "wrappedKey":Data(repeating: 1, count: 256).base64EncodedString(),
         "nonce":Data(repeating: 2, count: 12).base64EncodedString(),
         "ciphertext":Data([3]).base64EncodedString(), "tag":Data(repeating: 4, count: 16).base64EncodedString()]
    }

    func testEnvelopeValidation() throws {
        let valid = envelope()
        let result = try ProviderEnrollment.decodeEnvelope(JSONSerialization.data(withJSONObject: valid))
        XCTAssertEqual(result.wrapped.count, 256)
        XCTAssertEqual(result.nonce.count, 12)
        XCTAssertEqual(result.tag.count, 16)
        for (key, value) in [("version", 2 as Any), ("nonce", "AAAA" as Any),
                             ("tag", "!!!!" as Any), ("wrappedKey", "" as Any),
                             ("ciphertext", "" as Any), ("extra", "x" as Any)] {
            var invalid = valid
            invalid[key] = value
            XCTAssertThrowsError(try ProviderEnrollment.decodeEnvelope(JSONSerialization.data(withJSONObject: invalid)))
        }
        XCTAssertThrowsError(try ProviderEnrollment.decodeEnvelope(Data(repeating: 0, count: 1_400_001)))
    }

    func testNoncanonicalBase64Rejected() throws {
        var value = envelope()
        value["ciphertext"] = "Aw"
        XCTAssertThrowsError(try ProviderEnrollment.decodeEnvelope(JSONSerialization.data(withJSONObject: value)))
    }

    #if !canImport(Security)
    func testKeyCreationUnavailableWithoutSecurity() throws {
        let enrollment = ProviderEnrollment(store: KeychainCredentialStore(service: "test"))
        XCTAssertThrowsError(try enrollment.createPublicKey()) {
            XCTAssertEqual($0 as? ProviderEnrollment.Failure, .unavailable)
        }
    }
    #endif
}

