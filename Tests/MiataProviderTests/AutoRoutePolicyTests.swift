import XCTest
import Foundation
@testable import MiataProvider

final class AutoRoutePolicyTests:XCTestCase {
    func testTaskRankingAndMediaExclusion() {
        let routes:[String:AutoRoutePolicy.Kind]=["kiro/glm-5":.kiro,"copilot/auto":.copilot]
        XCTAssertEqual(AutoRoutePolicy.rank(routes,payload:["messages":[["role":"user","content":"hello"]]]),["copilot/auto","kiro/glm-5"])
        XCTAssertEqual(AutoRoutePolicy.rank(routes,payload:["tools":[["type":"function"]]]),["kiro/glm-5","copilot/auto"])
        XCTAssertEqual(AutoRoutePolicy.rank(routes,payload:["messages":[["role":"user","content":[["type":"image_url"]]]],"tools":[["type":"function"]]]),["copilot/auto"])
    }
    func testOnlyPreflightErrorsCanSkipWithoutUpstreamStatus() {
        XCTAssertTrue(AutoRoutePolicy.preflightRejected(CopilotError.quotaUnavailable))
        XCTAssertTrue(AutoRoutePolicy.preflightRejected(CopilotError.overageNotDisabled))
        XCTAssertFalse(AutoRoutePolicy.preflightRejected(CopilotError.invalidResponse))
        XCTAssertFalse(AutoRoutePolicy.preflightRejected(URLError(.timedOut)))
    }
    func testGenericKeyNotAutomaticallyEligible() throws {
        let definition=try ProviderDefinition(id:"generic",name:"Generic",baseURL:URL(string:"https://example.test/v1")!,credential:"fixture",models:[ProviderModel(id:"auto")])
        let router=try ProviderRouter(definitions:[definition])
        XCTAssertTrue(router.automaticRoutes.isEmpty)
        XCTAssertFalse(router.modelIDs.contains(ProviderRouter.automaticModel))
    }
}
