import XCTest
@testable import MiataProvider

final class CopilotPortedRulesTests: XCTestCase {
    func testEducationalSKUPrecedence() {
        XCTAssertEqual(CopilotPortedRules.plan(["access_type_sku":"free_educational_quota"]), "student")
        XCTAssertEqual(CopilotPortedRules.plan(["copilot_plan":"free","access_type_sku":"free_educational_quota"]), "student")
        XCTAssertEqual(CopilotPortedRules.plan(["sku":"free_student"]), "student")
    }
    func testOtherPlans() {
        XCTAssertEqual(CopilotPortedRules.plan(["plan":"pro+"]), "pro_plus")
        XCTAssertEqual(CopilotPortedRules.plan(["sku":"free"]), "free")
        XCTAssertEqual(CopilotPortedRules.plan(["sku":"enterprise"]), "enterprise")
        XCTAssertEqual(CopilotPortedRules.plan([:]), "unknown")
        XCTAssertTrue(CopilotPortedRules.requiresAuto("student"))
        XCTAssertFalse(CopilotPortedRules.requiresAuto("pro"))
    }
}
