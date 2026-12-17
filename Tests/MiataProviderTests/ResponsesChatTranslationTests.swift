import Foundation
import XCTest
@testable import MiataProvider

final class ResponsesChatTranslationTests: XCTestCase {
    func testToolHistoryAndDefinitions() throws {
        let body = Data(#"{"messages":[{"role":"user","content":"read"},{"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"read","arguments":"{}"}}]},{"role":"tool","tool_call_id":"c1","content":"result"}],"tools":[{"type":"function","function":{"name":"read","description":"Read","parameters":{"type":"object"}}}],"tool_choice":{"type":"function","function":{"name":"read"}},"max_tokens":128,"parallel_tool_calls":false}"#.utf8)
        let chat = try XCTUnwrap(JSONSerialization.jsonObject(with:body) as? [String:Any])
        let translated = try ResponsesChatTranslation.request(chat,model:"fixture",stream:true)
        let input = try XCTUnwrap(translated["input"] as? [[String:Any]])
        XCTAssertEqual(input.count,3)
        XCTAssertEqual(input[1]["type"] as? String,"function_call")
        XCTAssertEqual(input[1]["call_id"] as? String,"c1")
        XCTAssertEqual(input[2]["type"] as? String,"function_call_output")
        XCTAssertEqual(input[2]["output"] as? String,"result")
        XCTAssertEqual((translated["tools"] as? [[String:Any]])?.first?["name"] as? String,"read")
        XCTAssertEqual((translated["tool_choice"] as? [String:Any])?["name"] as? String,"read")
        XCTAssertEqual(translated["max_output_tokens"] as? Int,128)
        XCTAssertEqual(translated["parallel_tool_calls"] as? Bool,false)
        XCTAssertEqual(translated["stream"] as? Bool,true)
    }

    func testOrphanToolResultAndMediaRejected() throws {
        for body in [
            #"{"messages":[{"role":"tool","tool_call_id":"unknown","content":"result"}]}"#,
            #"{"messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"fixture"}}]}]}"#,
            #"{"messages":[{"role":"assistant","tool_calls":[{"id":"c","function":{"name":"read","arguments":"{}"}}]}]}"#
        ] {
            let chat = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(body.utf8)) as? [String:Any])
            XCTAssertThrowsError(try ResponsesChatTranslation.request(chat,model:"fixture",stream:true))
        }
    }

    func testToolOnlyCompletionAndUsage() throws {
        let body = Data(#"{"status":"completed","output":[{"type":"function_call","call_id":"c1","name":"read","arguments":"{}"}],"usage":{"input_tokens":12,"output_tokens":3}}"#.utf8)
        let translated = try JSONSerialization.jsonObject(with:ResponsesChatTranslation.completion(body)) as? [String:Any]
        let choice = try XCTUnwrap((translated?["choices"] as? [[String:Any]])?.first)
        XCTAssertEqual(choice["finish_reason"] as? String,"tool_calls")
        let message = try XCTUnwrap(choice["message"] as? [String:Any])
        XCTAssertTrue(message["content"] is NSNull)
        XCTAssertEqual((message["tool_calls"] as? [[String:Any]])?.first?["id"] as? String,"c1")
        XCTAssertEqual((translated?["usage"] as? [String:Int])?["total_tokens"],15)
    }

    func testFragmentedSSEWithParallelTools() async throws {
        let lines = [
            #"data: {"type":"response.output_text.delta","delta":"Reading "}"#,
            #"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Reading files"}]},{"type":"function_call","call_id":"c1","name":"read","arguments":"{}"},{"type":"function_call","call_id":"c2","name":"list","arguments":"{}"}],"usage":{"input_tokens":5,"output_tokens":7}}}"#
        ]
        let wire = Data(lines.joined(separator:"\r\n\r\n").appending("\r\n\r\n").utf8)
        let source = AsyncThrowingStream<Data,Error> { c in
            c.yield(Data(wire.prefix(17)))
            c.yield(Data(wire.dropFirst(17).prefix(43)))
            c.yield(Data(wire.dropFirst(60)))
            c.finish()
        }
        var text = ""
        var ids:[String] = []
        var finish:String?
        var total:Int?
        var done = false
        for try await chunk in ResponsesChatTranslation.stream(source,model:"fixture") {
            if chunk == Data("data: [DONE]\n\n".utf8) { done = true; continue }
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(chunk.dropFirst(6))) as? [String:Any])
            let choice = try XCTUnwrap((obj["choices"] as? [[String:Any]])?.first)
            let delta = try XCTUnwrap(choice["delta"] as? [String:Any])
            text += delta["content"] as? String ?? ""
            ids += (delta["tool_calls"] as? [[String:Any]] ?? []).compactMap{$0["id"] as? String}
            if let value = choice["finish_reason"] as? String { finish = value }
            if let usage = obj["usage"] as? [String:Int] { total = usage["total_tokens"] }
        }
        XCTAssertEqual(text,"Reading files")
        XCTAssertEqual(ids,["c1","c2"])
        XCTAssertEqual(finish,"tool_calls")
        XCTAssertEqual(total,12)
        XCTAssertTrue(done)
    }

    func testPrematureEOFIsNotSuccess() async throws {
        let source = AsyncThrowingStream<Data,Error> { c in
            c.yield(Data("data: [DONE]\n\n".utf8))
            c.finish()
        }
        do {
            for try await _ in ResponsesChatTranslation.stream(source,model:"fixture") {}
            XCTFail("Missing completion appeared successful")
        } catch CopilotError.invalidResponse {}
    }
}
