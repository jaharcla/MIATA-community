import XCTest
@testable import MiataCore

final class AgentProductIdentityTests: XCTestCase {
    func testControllerIdentityDefinesBothProductsAndSeparatesPermissions() {
        let text=AgentProductIdentity.instruction
        XCTAssertTrue(text.contains("native Swift iOS AI infrastructure and agent harness"))
        XCTAssertTrue(text.contains("HOTWIRE is the companion"))
        XCTAssertTrue(text.contains("Do not use web search to define your own identity"))
        XCTAssertTrue(text.contains("jaharcla/StudyAI"))
        XCTAssertTrue(text.contains("never permission to mutate"))
        XCTAssertTrue(text.contains("Reviewers must reject wrong-product substitutions"))
    }
}