import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MiataProvider

private final class CopilotMock: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

final class CopilotProviderTests: XCTestCase {
    private func provider() throws -> CopilotProvider {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CopilotMock.self]
        return try CopilotProvider(githubToken: "test-github", machineID: "test-machine", session: URLSession(configuration: config))
    }
    override func tearDown() {
        CopilotMock.handler = nil
        super.tearDown()
    }
    func testAutoExchangeAndChat() async throws {
        var paths: [String] = []
        CopilotMock.handler = { request in
            let path = request.url!.path
            paths.append(path)
            if path == "/copilot_internal/user" {
                return (200,Data(#"{"access_type_sku":"free_educational_quota","additional_usage_allowed":false,"limited_user_quotas":{"chat":20}}"#.utf8))
            }
            if path == "/copilot_internal/v2/token" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "token test-github")
                return (200, Data("{\"token\":\"copilot\",\"expires_at\":9999999999}".utf8))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer copilot")
            if path == "/auto" {
                return (200, Data(#"{"selected_model":{"id":"gpt-4.1","capabilities":{"supports":{"vision":true}}},"session_token":"session","expires_at":9999999999}"#.utf8))
            }
            XCTAssertEqual(path, "/chat/completions")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Copilot-Session-Token"), "session")
            return (200, Data(#"{"ok":true}"#.utf8))
        }
        let provider = try provider()
        let body = Data(#"{"model":"auto","messages":[{"role":"user","content":"Hello"}]}"#.utf8)
        _ = try await provider.chatCompletions(body, sessionKey: "one")
        _ = try await provider.chatCompletions(body, sessionKey: "one")
        XCTAssertEqual(paths, ["/copilot_internal/user", "/copilot_internal/v2/token", "/auto", "/chat/completions", "/copilot_internal/user", "/chat/completions"])
    }
    func testStudentQuotaAndOverageChecks() throws {
        let a = try CopilotProvider.parseEntitlement(Data(#"{"plan":"free","sku":"free_educational_quota","additional_usage_allowed":false,"limited_user_quotas":{"chat":5}}"#.utf8))
        XCTAssertEqual(a.plan,"student")
        XCTAssertTrue(a.overagesDisabled)
        XCTAssertEqual(a.quota,"available")
        let b = try CopilotProvider.parseEntitlement(Data(#"{"plan":"student","quota_snapshots":{"chat":{"entitlement":50}}}"#.utf8))
        XCTAssertFalse(b.overagesDisabled)
        XCTAssertEqual(b.quota,"unknown")
    }
    func testSnapshotOverageEvidenceAndConflicts() throws {
        let a = try CopilotProvider.parseEntitlement(Data(#"{"plan":"student","quota_snapshots":{"chat":{"remaining":20,"overage_permitted":false}}}"#.utf8))
        XCTAssertTrue(a.overagesDisabled)
        XCTAssertEqual(a.quota,"available")
        let b = try CopilotProvider.parseEntitlement(Data(#"{"plan":"student","additional_usage_allowed":false,"quota_snapshots":{"chat":{"remaining":20,"overage_permitted":true}}}"#.utf8))
        XCTAssertFalse(b.overagesDisabled)
        let c = try CopilotProvider.parseEntitlement(Data(#"{"plan":"student","quota_snapshots":{"chat":{"remaining":20,"overage_permitted":false},"premium_interactions":{"remaining":5}}}"#.utf8))
        XCTAssertFalse(c.overagesDisabled)
        let d = try CopilotProvider.parseEntitlement(Data(#"{"plan":"student","quota_snapshots":{"chat":{"remaining":0,"overage_permitted":false}}}"#.utf8))
        XCTAssertTrue(d.overagesDisabled)
        XCTAssertEqual(d.quota,"exhausted_or_mixed")
    }
    func testCreditBalanceIgnoresUnlimitedChatPlaceholder() throws {
        let a = try CopilotProvider.parseEntitlement(Data(#"{"plan":"student","quota_snapshots":{"chat":{"remaining":0,"unlimited":true,"overage_permitted":false},"premium_interactions":{"quota_remaining":0.5,"remaining":0,"percent_remaining":0.05,"overage_permitted":false}}}"#.utf8))
        XCTAssertTrue(a.overagesDisabled)
        XCTAssertEqual(a.quota,"available")
        let b = try CopilotProvider.parseEntitlement(Data(#"{"plan":"student","quota_snapshots":{"chat":{"remaining":500,"overage_permitted":false},"premium_interactions":{"quota_remaining":0,"overage_permitted":false}}}"#.utf8))
        XCTAssertEqual(b.quota,"exhausted_or_mixed")
        let c = try CopilotProvider.parseEntitlement(Data(#"{"plan":"student","quota_snapshots":{"chat":{"remaining":0,"unlimited":true,"overage_permitted":false},"premium_interactions":{"entitlement":500,"overage_permitted":false}}}"#.utf8))
        XCTAssertEqual(c.quota,"unknown")
    }
    func testAutoUsesDeclaredResponsesEndpoint() async throws {
        CopilotMock.handler = { request in
            switch request.url!.path {
            case "/copilot_internal/user":
                return (200,Data(#"{"plan":"student","additional_usage_allowed":false,"limited_user_quotas":{"chat":20}}"#.utf8))
            case "/copilot_internal/v2/token":
                return (200,Data(#"{"token":"copilot","expires_at":9999999999}"#.utf8))
            case "/auto":
                return (200,Data(#"{"selected_model":{"id":"test-responses","supported_endpoints":["/responses"]},"session_token":"session","expires_at":9999999999}"#.utf8))
            case "/responses":
                let body = try JSONSerialization.jsonObject(with:request.httpBody!) as! [String:Any]
                XCTAssertEqual(body["max_output_tokens"] as? Int,128)
                XCTAssertEqual(body["model"] as? String,"test-responses")
                XCTAssertNil(body["messages"])
                XCTAssertEqual(request.value(forHTTPHeaderField:"Copilot-Session-Token"),"session")
                return (200,Data(#"{"status":"completed","model":"test-responses","output":[{"type":"message","content":[{"type":"output_text","text":"COPILOT_OK"}]}]}"#.utf8))
            default:
                XCTFail("Unexpected endpoint")
                return (400,Data())
            }
        }
        let p = try provider()
        let result = try await p.chatCompletions(Data(#"{"model":"auto","messages":[{"role":"user","content":"Hello"}],"max_tokens":128}"#.utf8))
        let obj = try JSONSerialization.jsonObject(with:result) as! [String:Any]
        let choices = obj["choices"] as! [[String:Any]]
        XCTAssertEqual((choices[0]["message"] as? [String:Any])?["content"] as? String,"COPILOT_OK")
    }
    func testResponsesAutoStreamingToolRoundTrip() async throws {
        var inference = 0
        var entitlements = 0
        CopilotMock.handler = { request in
            switch request.url!.path {
            case "/copilot_internal/user":
                entitlements += 1
                return (200,Data(#"{"plan":"student","additional_usage_allowed":false,"limited_user_quotas":{"chat":20}}"#.utf8))
            case "/copilot_internal/v2/token":
                return (200,Data(#"{"token":"copilot","expires_at":9999999999}"#.utf8))
            case "/auto":
                return (200,Data(#"{"selected_model":{"id":"test-responses","supported_endpoints":["/responses"]},"session_token":"session","expires_at":9999999999}"#.utf8))
            case "/responses":
                inference += 1
                let body = try XCTUnwrap(try JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? [String:Any])
                XCTAssertEqual(body["stream"] as? Bool,true)
                XCTAssertEqual(request.value(forHTTPHeaderField:"Copilot-Session-Token"),"session")
                if inference == 1 {
                    XCTAssertEqual((body["tools"] as? [[String:Any]])?.first?["name"] as? String,"read")
                    let event = #"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","call_id":"c1","name":"read","arguments":"{}"}]}}"#
                    return (200,Data((event+"\n\n").utf8))
                }
                let input = try XCTUnwrap(body["input"] as? [[String:Any]])
                XCTAssertEqual(input.last?["type"] as? String,"function_call_output")
                XCTAssertEqual(input.last?["call_id"] as? String,"c1")
                XCTAssertEqual(input.last?["output"] as? String,"42")
                let event = #"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"42 verified"}]}]}}"#
                return (200,Data((event+"\n\n").utf8))
            default: XCTFail("Unexpected path"); return (400,Data())
            }
        }
        let p = try provider()
        let first = try await p.streamChatCompletions(Data(#"{"model":"auto","messages":[{"role":"user","content":"read"}],"tools":[{"type":"function","function":{"name":"read","parameters":{"type":"object"}}}]}"#.utf8),sessionKey:"fixture")
        var text = Data()
        for try await part in first { text.append(part) }
        XCTAssertTrue(String(decoding:text,as:UTF8.self).contains("tool_calls"))
        XCTAssertTrue(String(decoding:text,as:UTF8.self).contains("c1"))
        let next = try await p.streamChatCompletions(Data(#"{"model":"auto","messages":[{"role":"user","content":"read"},{"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"read","arguments":"{}"}}]},{"role":"tool","tool_call_id":"c1","content":"42"}]}"#.utf8),sessionKey:"fixture")
        var result = Data()
        for try await part in next { result.append(part) }
        XCTAssertTrue(String(decoding:result,as:UTF8.self).contains("42 verified"))
        XCTAssertEqual(inference,2)
        XCTAssertEqual(entitlements,2)
    }

    func testResponsesStreamingStillRejectsPaidOverage() async throws {
        var paths:[String] = []
        CopilotMock.handler = { request in
            paths.append(request.url!.path)
            return (200,Data(#"{"plan":"student","additional_usage_allowed":true,"limited_user_quotas":{"chat":20}}"#.utf8))
        }
        do {
            _ = try await provider().streamChatCompletions(Data(#"{"model":"auto","messages":[{"role":"user","content":"read"}]}"#.utf8))
            XCTFail("Overage check bypassed")
        } catch { XCTAssertEqual(error as? CopilotError,.overageNotDisabled) }
        XCTAssertEqual(paths,["/copilot_internal/user"])
    }

    func testAuthenticationFailure() async throws {
        CopilotMock.handler = { _ in (401, Data()) }
        do {
            _ = try await provider().copilotToken()
            XCTFail("Expected authentication error")
        } catch { XCTAssertEqual(error as? CopilotError, .authenticationRequired) }
    }
    func testStream() async throws {
        CopilotMock.handler = { request in
            if request.url?.path == "/copilot_internal/user" {
                return (200,Data(#"{"plan":"pro","additional_usage_allowed":false,"quota_snapshots":{"chat":{"remaining":20}}}"#.utf8))
            }
            if request.url?.host == "api.github.com" {
                return (200, Data(#"{"token":"copilot","expires_at":9999999999}"#.utf8))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
            return (200, Data("data: [DONE]\n\n".utf8))
        }
        let stream = try await provider().streamChatCompletions(Data(#"{"model":"gpt-4.1","messages":[]}"#.utf8))
        var data = Data()
        for try await chunk in stream { data.append(chunk) }
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "data: [DONE]\n\n")
    }
}

