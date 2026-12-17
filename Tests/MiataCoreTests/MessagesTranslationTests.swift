import Foundation
import XCTest
@testable import MiataCore

final class MessagesTranslationTests: XCTestCase {
    func testSystemToolsAndResults() throws {
        let data = Data(#"{"model":"combo/test","max_tokens":128,"system":[{"type":"text","text":"system"}],"messages":[{"role":"user","content":"read"},{"role":"assistant","content":[{"type":"tool_use","id":"call1","name":"read","input":{"path":"fixture"}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"call1","content":"42"},{"type":"text","text":"summarize"}]}],"tools":[{"name":"read","input_schema":{"type":"object"}}],"tool_choice":{"type":"auto","disable_parallel_tool_use":true}}"#.utf8)
        let out = try XCTUnwrap(JSONSerialization.jsonObject(with:MessagesTranslation.request(data)) as? [String:Any])
        let messages = try XCTUnwrap(out["messages"] as? [[String:Any]])
        XCTAssertEqual(messages.compactMap{$0["role"] as? String},["system","user","assistant","tool","user"])
        XCTAssertEqual(messages[3]["tool_call_id"] as? String,"call1")
        XCTAssertEqual(messages[3]["content"] as? String,"42")
        XCTAssertEqual(out["model"] as? String,"combo/test")
        XCTAssertEqual(out["max_tokens"] as? Int,128)
        XCTAssertEqual(out["parallel_tool_calls"] as? Bool,false)
        XCTAssertEqual(out["tool_choice"] as? String,"auto")
    }
    func testUnsupportedAndUnpairedContentRejected() throws {
        for request in [
            #"{"model":"test","max_tokens":5,"messages":[{"role":"user","content":[{"type":"image","source":{}}]}]}"#,
            #"{"model":"test","max_tokens":5,"messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"unknown","content":"x"}]}]}"#,
            #"{"model":"test","max_tokens":5,"thinking":{"type":"enabled"},"messages":[{"role":"user","content":"x"}]}"#
        ] { XCTAssertThrowsError(try MessagesTranslation.request(Data(request.utf8))) }
    }
    func testNonstreamingToolCompletion() throws {
        let data = Data(#"{"id":"fixture","choices":[{"message":{"role":"assistant","content":null,"tool_calls":[{"id":"c1","function":{"name":"read","arguments":"{\"path\":\"file\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":5,"completion_tokens":3}}"#.utf8)
        let out = try XCTUnwrap(JSONSerialization.jsonObject(with:MessagesTranslation.completion(data,model:"test")) as? [String:Any])
        let tool = try XCTUnwrap((out["content"] as? [[String:Any]])?.first)
        XCTAssertEqual(tool["type"] as? String,"tool_use")
        XCTAssertEqual(tool["id"] as? String,"c1")
        XCTAssertEqual((tool["input"] as? [String:String])?["path"],"file")
        XCTAssertEqual(out["stop_reason"] as? String,"tool_use")
        XCTAssertEqual((out["usage"] as? [String:Int])?["input_tokens"],5)
    }
    func testFragmentedStreamAndToolArguments() async throws {
        let lines = [
            #"data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Reading"},"finish_reason":null}]}"#,
            #"data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"read","arguments":"{\"path\":"}}]},"finish_reason":null}]}"#,
            #"data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"file\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":5,"completion_tokens":3}}"#,
            "data: [DONE]"
        ]
        let wire = Data((lines.joined(separator:"\r\n\r\n")+"\r\n\r\n").utf8)
        let source = AsyncThrowingStream<Data,Error> { c in
            c.yield(Data(wire.prefix(25)))
            c.yield(Data(wire.dropFirst(25).prefix(71)))
            c.yield(Data(wire.dropFirst(96)))
            c.finish()
        }
        var events:[[String:Any]] = []
        for try await data in MessagesTranslation.stream(source,model:"test") {
            let lines = String(decoding:data,as:UTF8.self).split(separator:"\n")
            let payload = try XCTUnwrap(lines.first(where:{$0.hasPrefix("data: ")}))
            events.append(try XCTUnwrap(JSONSerialization.jsonObject(with:Data(payload.dropFirst(6).utf8)) as? [String:Any]))
        }
        XCTAssertEqual(events.first?["type"] as? String,"message_start")
        XCTAssertEqual(events.last?["type"] as? String,"message_stop")
        let partial = events.compactMap{($0["delta"] as? [String:Any])?["partial_json"] as? String}.joined()
        XCTAssertEqual(try JSONSerialization.jsonObject(with:Data(partial.utf8)) as? [String:String],["path":"file"])
        let finish = try XCTUnwrap(events.first(where:{$0["type"] as? String == "message_delta"}))
        XCTAssertEqual((finish["delta"] as? [String:Any])?["stop_reason"] as? String,"tool_use")
        XCTAssertEqual((finish["usage"] as? [String:Int])?["output_tokens"],3)
    }
    func testTruncationFailsWithoutToolExecutionSignal() async throws {
        let source = AsyncThrowingStream<Data,Error> { c in
            c.yield(Data((#"data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"read","arguments":"{"}}]},"finish_reason":null}]}"#+"\n\n").utf8))
            c.finish()
        }
        var received = 0
        do {
            for try await _ in MessagesTranslation.stream(source,model:"test") { received += 1 }
            XCTFail("Truncation accepted")
        } catch {}
        XCTAssertEqual(received,0)
    }
}
