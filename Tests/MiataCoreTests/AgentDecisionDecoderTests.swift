import XCTest
@testable import MiataCore
final class AgentDecisionDecoderTests:XCTestCase {
    func reply(_ content:Any,finish:String="stop") throws -> Data {
        try JSONSerialization.data(withJSONObject:["choices":[["message":["content":content],"finish_reason":finish]]])
    }
    func testFencedObjectArguments() throws {
        let content="```json\n"+#"{"kind":"tool","message":"Hash","tool":"mmcp_sha256","arguments":{"text":"MIATA_NATIVE_V2"}}"#+"\n```"
        let d=try AgentDecisionDecoder.decode(reply(content),review:false,allowedTools:["mmcp_sha256"])
        XCTAssertEqual(d.kind,"tool")
        XCTAssertEqual(d.arguments,#"{"text":"MIATA_NATIVE_V2"}"#)
    }
    func testThinkingAndTextParts() throws {
        let d=try AgentDecisionDecoder.decode(reply([["type":"text","text":"<think>private reasoning</think>"],["type":"text","text":#"{"kind":"accept","message":"Evidence matches"}"#]]),review:true,allowedTools:[])
        XCTAssertEqual(d.kind,"accept")
        XCTAssertEqual(d.message,"Evidence matches")
    }
    func testStrictToolAndReviewSafety() throws {
        let unauthorized = try reply(#"{"kind":"tool","tool":"arbitrary","arguments":{}}"#)
        XCTAssertThrowsError(try AgentDecisionDecoder.decode(unauthorized,review:false,allowedTools:[])) {
            XCTAssertEqual(AgentStepFailure.safeCode($0),"tool-not-approved")
        }
        XCTAssertThrowsError(try AgentDecisionDecoder.decode(unauthorized,review:true,allowedTools:["arbitrary"])) {
            XCTAssertEqual(AgentStepFailure.safeCode($0),"invalid-decision-kind")
        }
        XCTAssertThrowsError(try AgentDecisionDecoder.decode(reply(#"{"kind":"complete","message":"done"} {"kind":"complete","message":"again"}"#),review:false,allowedTools:[]))
    }
    func testMissingAndTruncatedResponses() throws {
        XCTAssertThrowsError(try AgentDecisionDecoder.decode(reply(NSNull()),review:false,allowedTools:[])) {
            XCTAssertEqual(AgentStepFailure.safeCode($0),"model-content-missing")
        }
        XCTAssertThrowsError(try AgentDecisionDecoder.decode(reply(#"{"kind":"complete","message":"done"}"#,finish:"length"),review:false,allowedTools:[])) {
            XCTAssertEqual(AgentStepFailure.safeCode($0),"model-output-truncated")
        }
    }
    func testOldStringArgumentsAndMissingToolMessage() throws {
        let d=try AgentDecisionDecoder.decode(reply(#"{"kind":"tool","tool":"safe","arguments":"{}"}"#),review:false,allowedTools:["safe"])
        XCTAssertEqual(d.arguments,"{}")
        XCTAssertEqual(d.message,"Call approved tool")
    }
}
