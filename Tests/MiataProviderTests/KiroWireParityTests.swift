import Foundation
import XCTest
@testable import MiataProvider

final class KiroWireParityTests: XCTestCase {
    func testToolWrapperAndOrderedHistory() throws {
        let provider = try KiroProvider(accessToken: "fixture")
        let body = Data(#"{"model":"claude-sonnet-4.5","messages":[{"role":"user","content":"Look up"},{"role":"assistant","tool_calls":[{"id":"a","function":{"name":"lookup","arguments":"{}"}}]},{"role":"tool","tool_call_id":"a","content":"found"}],"tools":[{"type":"function","function":{"name":"lookup","parameters":{"type":"object"}}}]}"#.utf8)
        let payload = try provider.makePayload(body)
        let state = try XCTUnwrap(payload["conversationState"] as? [String:Any])
        let history = try XCTUnwrap(state["history"] as? [[String:Any]])
        XCTAssertEqual(history.count, 2)
        XCTAssertNotNil(history[0]["userInputMessage"])
        XCTAssertNotNil(history[1]["assistantResponseMessage"])
        let current = try XCTUnwrap(state["currentMessage"] as? [String:Any])
        let user = try XCTUnwrap(current["userInputMessage"] as? [String:Any])
        let context = try XCTUnwrap(user["userInputMessageContext"] as? [String:Any])
        let tools = try XCTUnwrap(context["tools"] as? [[String:Any]])
        XCTAssertEqual((tools.first?["toolSpecification"] as? [String:Any])?["name"] as? String, "lookup")
        XCTAssertEqual((context["toolResults"] as? [[String:Any]])?.first?["toolUseId"] as? String, "a")
    }
    func testStructuredToolResultAndToolOnlyAssistant() throws {
        let provider = try KiroProvider(accessToken:"fixture")
        let body = Data(#"{"model":"glm-5","messages":[{"role":"user","content":"Read file"},{"role":"assistant","content":null,"tool_calls":[{"id":"call-1","function":{"name":"read","arguments":"{}"}}]},{"role":"tool","tool_call_id":"call-1","content":[{"type":"text","text":"19\n23"}]}]}"#.utf8)
        let state = try XCTUnwrap(try provider.makePayload(body)["conversationState"] as? [String:Any])
        let history = try XCTUnwrap(state["history"] as? [[String:Any]])
        let assistant = try XCTUnwrap(history.last?["assistantResponseMessage"] as? [String:Any])
        XCTAssertEqual(assistant["content"] as? String,"(empty)")
        let current = try XCTUnwrap(state["currentMessage"] as? [String:Any])
        let user = try XCTUnwrap(current["userInputMessage"] as? [String:Any])
        XCTAssertFalse((user["content"] as? String ?? "").isEmpty)
        let ctx = try XCTUnwrap(user["userInputMessageContext"] as? [String:Any])
        let results = try XCTUnwrap(ctx["toolResults"] as? [[String:Any]])
        XCTAssertEqual((results.first?["content"] as? [[String:String]])?.first?["text"],"19\n23")
    }

    func testCompactedAndConsecutiveTurnsNormalize() throws {
        let provider = try KiroProvider(accessToken:"fixture")
        let body = Data(#"{"model":"glm-5","messages":[{"role":"user","content":"first"},{"role":"user","content":"second"},{"role":"assistant","content":"part one"},{"role":"assistant","content":"part two","tool_calls":[{"id":"valid","function":{"name":"read","arguments":"{}"}}]},{"role":"tool","tool_call_id":"valid","content":"found"},{"role":"tool","tool_call_id":"missing","content":"old result"},{"role":"user","content":"finish"}]}"#.utf8)
        let state = try XCTUnwrap(try provider.makePayload(body)["conversationState"] as? [String:Any])
        let history = try XCTUnwrap(state["history"] as? [[String:Any]])
        XCTAssertEqual(history.count,2)
        XCTAssertEqual((history[0]["userInputMessage"] as? [String:Any])?["content"] as? String,"first\n\nsecond")
        XCTAssertEqual((history[1]["assistantResponseMessage"] as? [String:Any])?["content"] as? String,"part one\n\npart two")
        let current = try XCTUnwrap((state["currentMessage"] as? [String:Any])?["userInputMessage"] as? [String:Any])
        XCTAssertTrue((current["content"] as? String ?? "").contains("old result"))
        XCTAssertTrue((current["content"] as? String ?? "").contains("finish"))
        let context = try XCTUnwrap(current["userInputMessageContext"] as? [String:Any])
        let results = try XCTUnwrap(context["toolResults"] as? [[String:Any]])
        XCTAssertEqual(results.count,1)
        XCTAssertEqual(results[0]["toolUseId"] as? String,"valid")
    }
    func testUnsupportedMediaAndOversizeToolAreRejected() throws {
        let provider = try KiroProvider(accessToken:"fixture")
        let media = Data(#"{"model":"glm-5","messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"data:image/png;base64,fixture"}}]}]}"#.utf8)
        XCTAssertThrowsError(try provider.makePayload(media))
        let body:[String:Any] = ["model":"glm-5","messages":[["role":"user","content":"test"]],"tools":[["function":["name":"read","description":String(repeating:"x",count:10001)]]]]
        XCTAssertThrowsError(try provider.makePayload(JSONSerialization.data(withJSONObject:body)))
    }

    func testSafeErrorCategory() {
        XCTAssertEqual(KiroProvider.safeRejectionCategory("profileArn is required"), "profile_required_or_invalid")
        XCTAssertEqual(KiroProvider.safeRejectionCategory("Invalid model"), "model_unavailable")
        XCTAssertNil(KiroProvider.safeRejectionCategory("arbitrary sensitive data"))
    }
}
