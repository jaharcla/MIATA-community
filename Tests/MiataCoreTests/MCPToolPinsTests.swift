import XCTest
@testable import MiataCore

final class MCPToolPinsTests: XCTestCase {
    private func tool(_ desc:String = "read", type:String = "string") -> [String:Any] {
        ["name":"read","description":desc,"inputSchema":["type":"object","properties":["path":["type":type]]]]
    }
    func testChangedDescriptorQuarantinedUntilExactApproval() throws {
        let initial = MCPToolPins.review(tools:[tool()],allowed:["read"],pins:[:])
        XCTAssertEqual(initial.approved.count,1)
        XCTAssertEqual(initial.pins.count,1)
        let changed = tool("read changed")
        let review = MCPToolPins.review(tools:[changed],allowed:["read"],pins:initial.pins)
        XCTAssertTrue(review.approved.isEmpty)
        XCTAssertEqual(review.pending.count,1)
        XCTAssertEqual(review.pins,initial.pins)
        let hash = try XCTUnwrap(review.pending.first?["fingerprint"] as? String)
        XCTAssertNil(MCPToolPins.approve(name:"read",expected:hash,tools:[tool("different")],allowed:["read"],pins:initial.pins))
        XCTAssertNil(MCPToolPins.approve(name:"read",expected:hash,tools:[changed],allowed:[],pins:initial.pins))
        let approved = try XCTUnwrap(MCPToolPins.approve(name:"read",expected:hash,tools:[changed],allowed:["read"],pins:initial.pins))
        XCTAssertEqual(MCPToolPins.review(tools:[changed],allowed:["read"],pins:approved).approved.count,1)
        XCTAssertTrue(MCPToolPins.review(tools:[tool("read changed",type:"number")],allowed:["read"],pins:approved).approved.isEmpty)
    }
    func testAllowAllPublishesNewValidToolsButQuarantinesChanges() {
        let one=tool()
        var two=tool();two["name"]="second"
        let tools=[one,two]
        let names=MCPToolPins.effectiveNames(tools:tools,explicit:[],allowAll:true)
        XCTAssertEqual(Set(names),Set(["read","second"]))
        let first=MCPToolPins.review(tools:tools,allowed:names,pins:[:])
        XCTAssertEqual(first.approved.count,2)
        XCTAssertTrue(MCPToolPins.effectiveNames(tools:tools,explicit:[],allowAll:false).isEmpty)
        let changed=[tool("changed"),two]
        let result=MCPToolPins.review(tools:changed,allowed:MCPToolPins.effectiveNames(tools:changed,explicit:[],allowAll:true),pins:first.pins)
        XCTAssertEqual(result.approved.count,1)
        XCTAssertEqual(result.pending.count,1)
        XCTAssertTrue(MCPToolPins.effectiveNames(tools:[one,one],explicit:[],allowAll:true).isEmpty)
    }

    func testNewCloudToolNeedsExactNativeApproval() throws {
        let candidate=tool()
        let fingerprint=try XCTUnwrap(MCPToolPins.fingerprint(candidate))
        XCTAssertEqual(MCPToolPins.uniqueDescriptors([candidate]).count,1)
        XCTAssertTrue(MCPToolPins.review(tools:[candidate],allowed:[],pins:[:]).approved.isEmpty)
        XCTAssertTrue(MCPToolPins.initialApproval(name:"read",expected:fingerprint,tools:[candidate]))
        XCTAssertFalse(MCPToolPins.initialApproval(name:"read",expected:fingerprint,tools:[candidate,candidate]))
        XCTAssertFalse(MCPToolPins.initialApproval(name:"read",expected:fingerprint,tools:[tool("changed")]))
        XCTAssertFalse(MCPToolPins.initialApproval(name:"other",expected:fingerprint,tools:[candidate]))
        XCTAssertNil(MCPToolPins.approve(name:"read",expected:fingerprint,tools:[candidate],allowed:[],pins:[:]))
        XCTAssertEqual(MCPToolPins.review(tools:[candidate],allowed:["read"],pins:["read":fingerprint]).approved.count,1)
    }

    func testInvalidDuplicateAndUnapprovedDescriptorsAreNeverPublished() {
        XCTAssertTrue(MCPToolPins.review(tools:[tool(),tool()],allowed:["read"],pins:[:]).approved.isEmpty)
        XCTAssertTrue(MCPToolPins.review(tools:[tool()],allowed:[],pins:[:]).approved.isEmpty)
        XCTAssertNil(MCPToolPins.fingerprint(tool(String(repeating:"a",count:10001))))
        XCTAssertNil(MCPToolPins.fingerprint(tool("bad\u{001B}")))
        XCTAssertEqual(MCPToolPins.fingerprint(tool()),MCPToolPins.fingerprint(tool()))
    }
}
