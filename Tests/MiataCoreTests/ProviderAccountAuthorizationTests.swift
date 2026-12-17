import Foundation
import XCTest
@testable import MiataCore

final class ProviderAccountAuthorizationTests: XCTestCase {
    func testApprovedHosts() {
        XCTAssertNotNil(AccountAuthorization.allowedURL("https://view.awsapps.com/start",aws:true))
        XCTAssertNil(AccountAuthorization.allowedURL("https://awsapps.com.evil.example/start",aws:true))
        XCTAssertNil(AccountAuthorization.allowedURL("https://github.com@evil.example/login",aws:false))
        XCTAssertNotNil(AccountAuthorization.allowedURL("https://github.com/login/device",aws:false))
    }
    func testChallengeIntervalsAndValidation() throws {
        let c = try AccountAuthorization.challenge(["user_code":"ABCD","device_code":"fixture","verification_uri":"https://github.com/login/device","expires_in":600,"interval":1],client:"fixture",secret:nil)
        XCTAssertEqual(c.interval,5)
        XCTAssertEqual(c.code,"ABCD")
        XCTAssertThrowsError(try AccountAuthorization.challenge(["user_code":"ABCD","device_code":"fixture","verification_uri":"https://evil.example","expires_in":600],client:"fixture",secret:nil))
    }
}
