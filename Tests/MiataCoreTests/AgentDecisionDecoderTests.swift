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
    func testProgramNormalizesSingleInstructionAndResultKey() throws {
        let data=try reply(#"{"kind":"program","message":"Read","program":{"op":" TOOL ","tool":"workspace_read","arguments":{"path":"source.mjs"}}}"#)
        let decision=try AgentDecisionDecoder.decode(data,review:false,allowedTools:["workspace_read"])
        XCTAssertEqual(decision.program?.first?.op,"tool")
        XCTAssertEqual(decision.program?.first?.key,"results/step-1")
        XCTAssertThrowsError(try AgentDecisionDecoder.decode(data,review:false,allowedTools:[]))
    }
    func testMalformedProgramCannotPassDecoder() throws {
        let data=try reply(#"{"kind":"program","message":"Unknown","program":[{"op":"tool","tool":"workspace_read","arguments":{}},{"op":"shell"}]}"#)
        XCTAssertThrowsError(try AgentDecisionDecoder.decode(data,review:false,allowedTools:["workspace_read"]))
    }

    func testTopLevelBatchAndOrderedBatches() throws {
        let allowed=["mmcp_sha256","mmcp_text_stats"]
        let d=try AgentDecisionDecoder.decode(reply(#"{"kind":"batch","message":"Read both","calls":[{"tool":"mmcp_sha256","arguments":{"text":"example"}},{"tool":"mmcp_text_stats","arguments":{"text":"example"}}]}"#),review:false,allowedTools:allowed)
        XCTAssertEqual(d.kind,"program")
        XCTAssertEqual(d.program?.first?.op,"batch")
        XCTAssertEqual(d.program?.first?.calls?.count,2)
        XCTAssertEqual(d.program?.first?.calls?.first?.key,"results/step-1-call-1")
        let sequence=try AgentDecisionDecoder.decode(reply(#"{"kind":"program","message":"Ordered","program":[{"op":"batch","calls":[{"tool":"mmcp_sha256","key":"hash","arguments":{"text":"a"}}]},{"op":"batch","calls":[{"tool":"mmcp_text_stats","key":"stats","arguments":{"text":"b"}}]}]}"#),review:false,allowedTools:allowed)
        XCTAssertEqual(sequence.program?.map{$0.op},["batch","batch"])
    }
    func testBatchDeniesUnsafeEmptyAndReview() throws {
        for content in [
            #"{"kind":"batch","message":"Empty","calls":[]}"#,
            #"{"kind":"batch","message":"Unsafe","calls":[{"tool":"remote_mutation","arguments":{}}]}"#,
            #"{"kind":"program","message":"Unsafe","program":[{"op":"batch","calls":[{"tool":"remote_mutation","arguments":{}}]}]}"#,
            #"{"kind":"program","message":"Missing","program":[{"op":"batch"}]}"#
        ] {
            XCTAssertThrowsError(try AgentDecisionDecoder.decode(reply(content),review:false,allowedTools:["remote_mutation"]))
        }
        XCTAssertThrowsError(try AgentDecisionDecoder.decode(reply(#"{"kind":"batch","message":"No","calls":[{"tool":"mmcp_sha256","arguments":{}}]}"#),review:true,allowedTools:["mmcp_sha256"]))
    }
    func testWorkspaceBatchAllowsReadsButRejectsEdits() throws {
        let d=try AgentDecisionDecoder.decode(reply(#"{"kind":"batch","message":"Read","calls":[{"tool":"workspace_read","arguments":{"path":"AGENTS.md"}},{"tool":"workspace_list","arguments":{}}]}"#),review:false,allowedTools:["workspace_read","workspace_list"])
        XCTAssertEqual(d.program?.first?.calls?.count,2)
        XCTAssertThrowsError(try AgentDecisionDecoder.decode(reply(#"{"kind":"batch","message":"Edit","calls":[{"tool":"workspace_write","arguments":{"path":"source.mjs","text":"bad"}}]}"#),review:false,allowedTools:["workspace_write"]))
    }
    func testUnifiedCallBatchesOnlyKnownReads() throws {
        let good=try reply(#"{"kind":"batch","message":"Read","calls":[{"tool":"agent_mcp_call","arguments":{"server":"colab","tool":"list_runtimes","arguments":{}}},{"tool":"agent_mcp_call","arguments":{"server":"kaggle","tool":"get_dataset_info","arguments":{"request":{"ownerSlug":"owner","datasetSlug":"data"}}}}]}"#)
        let decision=try AgentDecisionDecoder.decode(good,review:false,allowedTools:["agent_mcp_call"])
        XCTAssertEqual(decision.program?.first?.calls?.count,2)
        let bad=try reply(#"{"kind":"batch","message":"Run","calls":[{"tool":"agent_mcp_call","arguments":{"server":"colab","tool":"execute_code","arguments":{}}}]}"#)
        XCTAssertThrowsError(try AgentDecisionDecoder.decode(bad,review:false,allowedTools:["agent_mcp_call"]))
        let substituted=try reply(#"{"kind":"batch","message":"Read","calls":[{"tool":"agent_mcp_call","source":"unknown_args","arguments":{"server":"colab","tool":"list_runtimes","arguments":{}}}]}"#)
        XCTAssertThrowsError(try AgentDecisionDecoder.decode(substituted,review:false,allowedTools:["agent_mcp_call"]))
    }
}