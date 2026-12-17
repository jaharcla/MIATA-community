import XCTest
@testable import MiataCore

final class MCPToolSearchTests: XCTestCase {
    func testRankingAndLimits() {
        let docs:[[String:Any]] = [
            ["name":"remote_a","description":"github search repositories by language"],
            ["name":"remote_b","description":"github list pull requests"],
            ["name":"remote_c","description":"calculate weather"]
        ]
        XCTAssertEqual(MCPToolSearch.rank(query:"github repositories",tools:docs,limit:1).first?["name"] as? String,"remote_a")
        XCTAssertEqual(MCPToolSearch.rank(query:"weather",tools:docs).first?["name"] as? String,"remote_c")
        XCTAssertTrue(MCPToolSearch.rank(query:"nothing-matching",tools:docs).isEmpty)
        XCTAssertTrue(MCPToolSearch.rank(query:"   ",tools:docs).isEmpty)
    }
}
