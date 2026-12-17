import Foundation
import XCTest
@testable import MiataProvider
@testable import MiataCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class ProviderRoutingTests: XCTestCase {
    func testMCPServerMappingsRejectUnsafeNamesAndTargets() async throws {
        let server = MiataServer()
        do {
            try await server.configureMCPBridge(baseURL: "https://bridge.example.test", bearerToken: "token",
                                                servers: ["../local": "filesystem"])
            XCTFail("Expected unsafe MCP mapping to be rejected")
        } catch ProviderError.invalidConfiguration {
        }
        do {
            try await server.configureMCPBridge(baseURL: "https://bridge.example.test", bearerToken: "token",
                                                servers: ["filesystem": "command;rm"])
            XCTFail("Expected unsafe MCP target to be rejected")
        } catch ProviderError.invalidConfiguration {
        }
    }

    func testMultipleProvidersRejectUnsafeProviderIds() async throws {
        let definition = try ProviderDefinition(id: "../provider", name: "Provider",
                                                baseURL: XCTUnwrap(URL(string: "https://provider.example.test")),
                                                credential: "secret", models: [ProviderModel(id: "model")])
        do {
            try await MiataServer().configureProviders([definition])
            XCTFail("Expected unsafe provider id to be rejected")
        } catch ProviderError.invalidConfiguration {
        }
    }

    func testCatalogueListsNamespacedModelsAndCombos() throws {
        let provider = try definition(id: "openai", url: "https://api.example.test", models: [ProviderModel(id: "gpt", name: "GPT")])
        let combo = try ModelCombo(id: "best", name: "Best", primary: "openai/gpt")
        let data = try ProviderCatalogue(providers: [provider], combos: [combo]).openAIResponse()
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let models = try XCTUnwrap(response["data"] as? [[String: Any]])
        XCTAssertEqual(models.compactMap { $0["id"] as? String }, ["openai/gpt", "combo/best"])
    }

    func testComboFallsBackAndUsesProviderAuthentication() async throws {
        var requests = 0
        let session = makeSession { request in
            requests += 1
            if requests == 1 { return (503, Data("down".utf8)) }
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "credential")
            let payload = try XCTUnwrap(request.httpBody).jsonObject() as? [String: Any]
            XCTAssertEqual(payload?["model"] as? String, "model")
            return (200, Data(#"{"ok":true}"#.utf8))
        }
        let first = try definition(id: "first", url: "https://one.example.test", models: [ProviderModel(id: "model")])
        let second = try definition(id: "second", url: "https://two.example.test", authentication: .apiKey(header: "x-api-key"), models: [ProviderModel(id: "model", name: "Second Model")])
        let combo = try ModelCombo(id: "resilient", name: "Resilient", primary: "first/model", fallbacks: ["second/model"], includedQuotaFallbacks: ["second/model"])
        let router = try ProviderRouter(definitions: [first, second], combos: [combo], session: session)

        let result = try await router.chatCompletions(Data(#"{"model":"combo/resilient","messages":[]}"#.utf8))
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(String(decoding: result, as: UTF8.self), #"{"ok":true}"#)
    }

    func testCooldownSkipsOnlyExplicitlyPermittedRoutes() async throws {
        var requests = [String]()
        let session = makeSession { request in
            let host = request.url?.host ?? ""
            requests.append(host)
            return host == "one.example.test" ? (429,Data("limit".utf8)) : (200,Data("{}".utf8))
        }
        let first = try definition(id:"first",url:"https://one.example.test",models:[ProviderModel(id:"model")])
        let second = try definition(id:"second",url:"https://two.example.test",models:[ProviderModel(id:"model")])
        let combo = try ModelCombo(id:"cool",name:"Cool",primary:"first/model",fallbacks:["second/model"],includedQuotaFallbacks:["second/model"])
        let router = try ProviderRouter(definitions:[first,second],combos:[combo],session:session)
        let body = Data(#"{"model":"combo/cool","messages":[]}"#.utf8)
        _ = try await router.chatCompletions(body)
        _ = try await router.chatCompletions(body)
        XCTAssertEqual(requests,["one.example.test","two.example.test","two.example.test"])
        do {
            _ = try await router.chatCompletions(Data(#"{"model":"first/model","messages":[]}"#.utf8))
            XCTFail("Cooling route was not blocked")
        } catch let e as ProviderCoolingDown { XCTAssertGreaterThan(e.retryAfter,0) }
        XCTAssertEqual(requests.count,3)
    }

    func testPersistableComboAndFallbackPolicy() throws {
        let combo = try ModelCombo(id: "fixture", name: "Fixture", primary: "first/model", fallbacks: ["second/model"])
        let roundTrip = try JSONDecoder().decode(ModelCombo.self, from: JSONEncoder().encode(combo))
        XCTAssertEqual(roundTrip, combo)
        XCTAssertTrue(ProviderRouter.mayFallback(ProviderError.upstream(status: 429, body: "fixture")))
        XCTAssertTrue(ProviderRouter.mayFallback(ProviderError.upstream(status: 503, body: "fixture")))
        XCTAssertFalse(ProviderRouter.mayFallback(ProviderError.upstream(status: 400, body: "fixture")))
        XCTAssertFalse(ProviderRouter.mayFallback(URLError(.timedOut)))
        XCTAssertFalse(ProviderRouter.mayFallback(CancellationError()))
    }

    func testConfigurationRejectsUnknownComboModel() throws {
        let provider = try definition(id: "known", url: "https://api.example.test", models: [ProviderModel(id: "model")])
        let combo = try ModelCombo(id: "bad", name: "Bad", primary: "missing/model")
        XCTAssertThrowsError(try ProviderCatalogue(providers: [provider], combos: [combo]))
    }

    func testMCPHTTPClientListsAndCallsToolsWithBearerAuthentication() async throws {
        var methods: [String] = []
        let session = makeSession { request in
            XCTAssertEqual(request.url?.absoluteString, "https://bridge.example.test/mcp")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer bridge-token")
            let payload = try XCTUnwrap(request.httpBody).jsonObject() as? [String: Any]
            let method = try XCTUnwrap(payload?["method"] as? String)
            methods.append(method)
            XCTAssertEqual(payload?["jsonrpc"] as? String, "2.0")
            let params = try XCTUnwrap(payload?["params"] as? [String: Any])
            XCTAssertEqual(params["server"] as? String, "files")
            if method == "tools/call" {
                XCTAssertEqual(params["name"] as? String, "read_file")
                XCTAssertEqual(params["arguments"] as? [String: String], ["path": "notes.txt"])
            }
            return (200, try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": try XCTUnwrap(payload?["id"]),
                "result": method == "tools/list" ? ["tools": [["name": "read_file"]]] : ["content": [["text": "contents"]]]
            ]))
        }
        let client = MCPHTTPClient(endpoint: try XCTUnwrap(URL(string: "https://bridge.example.test/mcp")), bearerToken: "bridge-token", session: session)

        let listed = try await client.listTools(server: "files")
        let called = try await client.callTool(server: "files", name: "read_file", arguments: ["path": "notes.txt"])

        XCTAssertEqual(methods, ["tools/list", "tools/call"])
        XCTAssertEqual((listed["tools"] as? [[String: String]])?.first?["name"], "read_file")
        XCTAssertEqual((called["content"] as? [[String: String]])?.first?["text"], "contents")
    }

    func testMCPHTTPClientRejectsMismatchedResponseID() async throws {
        let session = makeSession { _ in
            (200, Data(#"{"jsonrpc":"2.0","id":"wrong","result":{}}"#.utf8))
        }
        let client = MCPHTTPClient(endpoint: try XCTUnwrap(URL(string: "https://bridge.example.test/mcp")), session: session)

        do {
            _ = try await client.listTools(server: "files")
            XCTFail("Expected mismatched JSON-RPC response to be rejected")
        } catch MCPHTTPClient.ClientError.invalidResponse {
        }
    }

    func testKiroProviderFormatsSystemReminderAndDecodesEventStream() async throws {
        let session = makeSession { request in
            XCTAssertEqual(request.url?.absoluteString, "https://codewhisperer.us-east-1.amazonaws.com/generateAssistantResponse")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-kiro-token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.amazon.eventstream")
            let payload = try XCTUnwrap(request.httpBody).jsonObject() as? [String: Any]
            let state = try XCTUnwrap(payload?["conversationState"] as? [String: Any])
            let current = try XCTUnwrap(state["currentMessage"] as? [String: Any])
            let input = try XCTUnwrap(current["userInputMessage"] as? [String: Any])
            XCTAssertEqual(input["content"] as? String, "<system-reminder>\nFollow policy\n\nBe concise\n</system-reminder>\n\nHello")
            XCTAssertEqual(input["modelId"] as? String, "claude-sonnet")
            return (200, try self.eventStreamFrame(["assistantResponseEvent": ["content": "Hi"]]))
        }
        let provider = try KiroProvider(accessToken: "fixture-kiro-token", session: session)
        let body = Data(#"{"model":"claude-sonnet","messages":[{"role":"system","content":"Follow policy"},{"role":"developer","content":"Be concise"},{"role":"user","content":"Hello"}]}"#.utf8)

        let response = try await provider.chatCompletions(body)
        let json = try XCTUnwrap(response.jsonObject() as? [String: Any])
        let choices = try XCTUnwrap(json["choices"] as? [[String: Any]])
        let message = try XCTUnwrap(choices.first?["message"] as? [String: Any])
        XCTAssertEqual(message["content"] as? String, "Hi")
    }

    func testKiroProviderTranslatesToolCallsAndToolResults() async throws {
        let session = makeSession { request in
            let payload = try XCTUnwrap(request.httpBody).jsonObject() as? [String: Any]
            let state = try XCTUnwrap(payload?["conversationState"] as? [String: Any])
            let history = try XCTUnwrap(state["history"] as? [[String: Any]])
            let assistant = try XCTUnwrap(history[0]["assistantResponseMessage"] as? [String: Any])
            let toolUses = try XCTUnwrap(assistant["toolUses"] as? [[String: Any]])
            XCTAssertEqual(toolUses.first? ["toolUseId"] as? String, "call-1")
            XCTAssertEqual(toolUses.first? ["name"] as? String, "lookup")
            XCTAssertEqual(toolUses.first? ["input"] as? [String: Int], ["id": 7])
            XCTAssertEqual(history.count,1)
            let currentTurn = try XCTUnwrap(state["currentMessage"] as? [String:Any])
            let resultTurn = try XCTUnwrap(currentTurn["userInputMessage"] as? [String:Any])
            let context = try XCTUnwrap(resultTurn["userInputMessageContext"] as? [String: Any])
            let results = try XCTUnwrap(context["toolResults"] as? [[String: Any]])
            XCTAssertEqual(results.first?["toolUseId"] as? String, "call-1")
            XCTAssertEqual((results.first?["content"] as? [[String: String]])?.first?["text"], "found")
            let current = try XCTUnwrap(state["currentMessage"] as? [String: Any])
            XCTAssertEqual((current["userInputMessage"] as? [String: Any])?["content"] as? String, "Summarize")
            return (200, try self.eventStreamFrame(["assistantResponseEvent": ["content": "Done"]]))
        }
        let provider = try KiroProvider(accessToken: "fixture-kiro-token", session: session)
        let body = Data(#"{"model":"claude-sonnet","messages":[{"role":"assistant","content":null,"tool_calls":[{"id":"call-1","type":"function","function":{"name":"lookup","arguments":"{\"id\":7}"}}]},{"role":"tool","tool_call_id":"call-1","content":"found"},{"role":"user","content":"Summarize"}]}"#.utf8)

        let response = try await provider.chatCompletions(body)
        let json = try XCTUnwrap(response.jsonObject() as? [String: Any])
        let choices = try XCTUnwrap(json["choices"] as? [[String: Any]])
        let message = try XCTUnwrap(choices.first?["message"] as? [String: Any])
        XCTAssertEqual(message["content"] as? String, "Done")
    }

    func testKiroProviderRejectsInvalidToolArguments() async throws {
        let provider = try KiroProvider(accessToken: "fixture-kiro-token", session: makeSession { _ in
            XCTFail("Invalid tool arguments must not be sent upstream")
            return (200, Data())
        })
        let body = Data(#"{"model":"claude-sonnet","messages":[{"role":"assistant","tool_calls":[{"id":"call-1","type":"function","function":{"name":"lookup","arguments":"not json"}}]}]}"#.utf8)
        do {
            _ = try await provider.chatCompletions(body)
            XCTFail("Expected invalid tool arguments to be rejected")
        } catch ProviderError.invalidConfiguration {
        }
    }

    func testKiroProviderRejectsTruncatedEventStream() async throws {
        let provider = try KiroProvider(accessToken: "fixture-kiro-token", session: makeSession { _ in (200, Data([0, 0, 0, 20])) })
        do {
            _ = try await provider.chatCompletions(Data(#"{"model":"claude-sonnet","messages":[]}"#.utf8))
            XCTFail("Expected truncated event stream to be rejected")
        } catch ProviderError.invalidResponse {
        }
    }

    func testCodexAccountModelCatalogueUsesVisibleSlugs() throws {
        let data = Data(#"{"models":[{"slug":"gpt-test-luna","display_name":"Test Luna","visibility":"list"},{"slug":"hidden","visibility":"hide"},{"slug":"gpt-test-luna","visibility":"list"}]}"#.utf8)
        XCTAssertEqual(try CodexResponsesProvider.parseAccountModels(data).map(\.id), ["gpt-test-luna"])
        XCTAssertThrowsError(try CodexResponsesProvider.parseAccountModels(Data(#"{"models":[]}"#.utf8)))
    }

    func testCodexResponsesTranslatesChatToolsAndCompletion() async throws {
        let session = makeSession { request in
            XCTAssertEqual(request.url?.absoluteString, CodexResponsesProvider.endpoint.absoluteString)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-oauth-token")
            XCTAssertNil(request.value(forHTTPHeaderField: "originator"))
            let payload = try XCTUnwrap(request.httpBody).jsonObject() as? [String: Any]
            XCTAssertEqual(payload?["model"] as? String, "gpt-5.5")
            XCTAssertEqual(payload?["store"] as? Bool, false)
            XCTAssertEqual(payload?["stream"] as? Bool, true)
            XCTAssertNil(payload?["temperature"])
            XCTAssertNil(payload?["previous_response_id"])
            XCTAssertEqual(payload?["instructions"] as? String, "System instructions")
            let input = try XCTUnwrap(payload?["input"] as? [[String: Any]])
            XCTAssertEqual(input.last?["type"] as? String, "function_call_output")
            XCTAssertEqual(input.last?["call_id"] as? String, "call-1")
            let event = try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": ["id": "resp-1", "model": "gpt-5.5", "output": [["type": "function_call", "call_id": "call-2", "name": "run", "arguments": "{\"x\":1}"]]]])
            return (200, Data(("data: " + String(decoding: event, as: UTF8.self) + "\n\n").utf8))
        }
        let provider = try CodexResponsesProvider(accessToken: "fixture-oauth-token", accountID: "fixture-account", session: session)
        let body = Data(#"{"model":"gpt-5.5","messages":[{"role":"system","content":"System instructions"},{"role":"user","content":"run"},{"role":"assistant","tool_calls":[{"id":"call-1","type":"function","function":{"name":"run","arguments":"{}"}}]},{"role":"tool","tool_call_id":"call-1","content":"done"}],"tools":[{"type":"function","function":{"name":"run","parameters":{"type":"object"}}}]}"#.utf8)
        let response = try await provider.chatCompletions(body)
        let json = try XCTUnwrap(response.jsonObject() as? [String: Any])
        let choices = try XCTUnwrap(json["choices"] as? [[String: Any]])
        let message = try XCTUnwrap(choices.first?["message"] as? [String: Any])
        XCTAssertEqual((message["tool_calls"] as? [[String: Any]])?.first?["id"] as? String, "call-2")
    }

    func testCodexPlanRequestRejectsUnsupportedContinuationAndFields() async throws {
        let session = makeSession { _ in XCTFail("Unsupported requests must not reach upstream"); return (200, Data()) }
        let provider = try CodexResponsesProvider(accessToken: "fixture-oauth-token", session: session)
        for body in [
            #"{"model":"gpt-5.5","messages":[],"previous_response_id":"resp-1"}"#,
            #"{"model":"gpt-5.5","messages":[],"temperature":0.5}"#,
            #"{"model":"gpt-5.5","messages":[],"store":true}"#
        ] {
            do {
                _ = try await provider.chatCompletions(Data(body.utf8))
                XCTFail("Expected unsupported request to be rejected")
            } catch ProviderError.invalidConfiguration {
            }
        }
    }

    func testCodexCompletionRejectsFailedStream() async throws {
        let failed = try JSONSerialization.data(withJSONObject: ["type": "response.failed"])
        let session = makeSession { _ in (200, Data(("data: " + String(decoding: failed, as: UTF8.self) + "\\n\\n").utf8)) }
        let provider = try CodexResponsesProvider(accessToken: "fixture-oauth-token", session: session)
        do {
            _ = try await provider.chatCompletions(Data(#"{"model":"gpt-5.5","messages":[]}"#.utf8))
            XCTFail("Expected failed inference to be rejected")
        } catch ProviderError.invalidResponse {
        }
    }

    func testCodexStreamingParsesCRLFAndFinalUnterminatedEvent() async throws {
        let completed = try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": ["id": "resp-crlf", "model": "gpt-5.5", "output": [["type": "message", "content": [["type": "output_text", "text": "done"]]]]]])
        let sse = "event: response.completed\r\ndata: " + String(decoding: completed, as: UTF8.self)
        let session = makeSession { _ in (200, Data(sse.utf8)) }
        let provider = try CodexResponsesProvider(accessToken: "fixture-oauth-token", session: session)
        let response = try await provider.chatCompletions(Data(#"{"model":"gpt-5.5","messages":[]}"#.utf8))
        let json = try XCTUnwrap(response.jsonObject() as? [String: Any])
        let choices = try XCTUnwrap(json["choices"] as? [[String: Any]])
        let message = try XCTUnwrap(choices.first?["message"] as? [String: Any])
        XCTAssertEqual(message["content"] as? String, "done")
    }

    func testCodexStreamingPreservesIndexesForParallelToolCalls() async throws {
        let events = [
            ["type": "response.output_item.added", "output_index": 3, "item": ["type": "function_call", "call_id": "call-a", "name": "first"]],
            ["type": "response.output_item.added", "output_index": 7, "item": ["type": "function_call", "call_id": "call-b", "name": "second"]],
            ["type": "response.function_call_arguments.delta", "output_index": 7, "delta": "{}"],
            ["type": "response.completed"]
        ]
        let sse = try events.map { event in
            "data: " + String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self) + "\n\n"
        }.joined()
        let session = makeSession { _ in (200, Data(sse.utf8)) }
        let provider = try CodexResponsesProvider(accessToken: "fixture-oauth-token", session: session)
        let stream = try await provider.streamChatCompletions(Data(#"{"model":"gpt-5.5","messages":[]}"#.utf8))
        var chunks: [[String: Any]] = []
        for try await data in stream {
            chunks.append(try XCTUnwrap(data.jsonObject() as? [String: Any]))
        }
        let deltas = chunks.compactMap { ($0["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any] }
        let addedCalls = deltas.compactMap { ($0["tool_calls"] as? [[String: Any]])?.first }
        XCTAssertEqual(addedCalls.compactMap { $0["index"] as? Int }, [0, 1, 1])
        XCTAssertEqual(addedCalls.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }, ["first", "second"])
        XCTAssertEqual((chunks.last?["choices"] as? [[String: Any]])?.first?["finish_reason"] as? String, "tool_calls")
    }

    func testImportedAPIKeyAccountsRouteIndependently() async throws {
        let config = Data(#"{"provider":{"first":{"options":{"baseURL":"https://first.example.test/v1"},"models":{"model":{}}},"second":{"options":{"baseURL":"https://second.example.test/v1"},"models":{"model":{}}}}}"#.utf8)
        let auth = Data(#"{"first":{"type":"api","key":"first-key"},"second":{"type":"api","key":"second-key"}}"#.utf8)
        let imported = try OpenCodeConfigurationImport.providerAccounts(from: config, auth: auth)
        var headers: [String] = []
        let session = makeSession { request in
            headers.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
            XCTAssertTrue(request.url?.path.hasSuffix("/v1/chat/completions") == true)
            return (200, Data(#"{"ok":true}"#.utf8))
        }
        let router = try ProviderRouter(definitions: imported.providers, session: session)

        _ = try await router.chatCompletions(Data(#"{"model":"first/model","messages":[]}"#.utf8))
        _ = try await router.chatCompletions(Data(#"{"model":"second/model","messages":[]}"#.utf8))
        XCTAssertEqual(headers, ["Bearer first-key", "Bearer second-key"])
    }

    func testCodexSSEFramingAddsExactlyOneDoneEvent() async throws {
        let source = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(Data(#"{"choices":[]}"#.utf8))
            continuation.finish()
        }
        var received = Data()
        for try await event in ProviderRouter.frameCodexSSE(source) { received.append(event) }
        XCTAssertEqual(String(decoding: received, as: UTF8.self), "data: {\"choices\":[]}\n\ndata: [DONE]\n\n")
    }

    func testStreamingComboFallsBackBeforeBodyAndPreservesSSE() async throws {
        var requests = 0
        let sse = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"run\"}}]}}]}\n\ndata: [DONE]\n\n"
        let session = makeSession { request in
            requests += 1
            if requests == 1 { return (503, Data("unavailable".utf8)) }
            let payload = try XCTUnwrap(request.httpBody).jsonObject() as? [String: Any]
            XCTAssertEqual(payload?["model"] as? String, "model")
            return (200, Data(sse.utf8))
        }
        let first = try definition(id: "first", url: "https://one.example.test", models: [ProviderModel(id: "model")])
        let second = try definition(id: "second", url: "https://two.example.test", models: [ProviderModel(id: "model")])
        let combo = try ModelCombo(id: "resilient", name: "Resilient", primary: "first/model", fallbacks: ["second/model"], includedQuotaFallbacks: ["second/model"])
        let router = try ProviderRouter(definitions: [first, second], combos: [combo], session: session)

        let stream = try await router.streamChatCompletions(Data(#"{"model":"combo/resilient","tools":[]}"#.utf8))
        var received = Data()
        for try await chunk in stream { received.append(chunk) }
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(received, Data(sse.utf8))
    }

    func testStreamingDoesNotFallbackAfterSuccessfulResponseBegins() async throws {
        var requests = 0
        let session = makeSession { _ in
            requests += 1
            return (200, Data("data: partial\n".utf8))
        }
        let first = try definition(id: "first", url: "https://one.example.test", models: [ProviderModel(id: "model")])
        let second = try definition(id: "second", url: "https://two.example.test", models: [ProviderModel(id: "model")])
        let combo = try ModelCombo(id: "resilient", name: "Resilient", primary: "first/model", fallbacks: ["second/model"], includedQuotaFallbacks: ["second/model"])
        let router = try ProviderRouter(definitions: [first, second], combos: [combo], session: session)

        let stream = try await router.streamChatCompletions(Data(#"{"model":"combo/resilient"}"#.utf8))
        var received = Data()
        for try await chunk in stream { received.append(chunk) }
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(String(decoding: received, as: UTF8.self), "data: partial\n")
    }

    func testUnclassifiedFallbackIsNeverSelected() async throws {
        var requests = 0
        let session = makeSession { _ in
            requests += 1
            return (503, Data("unavailable".utf8))
        }
        let first = try definition(id:"first", url:"https://one.example.test", models:[ProviderModel(id:"model")])
        let second = try definition(id:"second", url:"https://two.example.test", models:[ProviderModel(id:"model")])
        let combo = try ModelCombo(id:"legacy",name:"Legacy",primary:"first/model",fallbacks:["second/model"])
        let router = try ProviderRouter(definitions:[first,second],combos:[combo],session:session)
        do {
            _ = try await router.chatCompletions(Data(#"{"model":"combo/legacy","messages":[]}"#.utf8))
            XCTFail("Unavailable primary unexpectedly succeeded")
        } catch {}
        XCTAssertEqual(requests,1)
        XCTAssertEqual(combo.permittedCandidates,["first/model"])
    }

    private func eventStreamFrame(_ event: [String: Any]) throws -> Data {
        let payload = try JSONSerialization.data(withJSONObject: event)
        let length = 16 + payload.count
        var frame = Data()
        for shift in stride(from: 24, through: 0, by: -8) {
            frame.append(UInt8((length >> shift) & 0xff))
        }
        frame.append(contentsOf: [0, 0, 0, 0])
        func word(_ v: UInt32) -> [UInt8] {
            [UInt8((v >> 24) & 255), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)]
        }
        frame.append(contentsOf: word(KiroFrameDecoder.crc32(frame)))
        frame.append(payload)
        frame.append(contentsOf: word(KiroFrameDecoder.crc32(frame)))
        return frame
    }

    private func definition(id: String, url: String, authentication: ProviderAuthentication = .bearer, models: [ProviderModel]) throws -> ProviderDefinition {
        try ProviderDefinition(id: id, name: id, baseURL: XCTUnwrap(URL(string: url)), credential: "credential", authentication: authentication, models: models)
    }

    private func makeSession(handler: @escaping (URLRequest) throws -> (Int, Data)) -> URLSession {
        StubRoutingURLProtocol.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubRoutingURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private final class StubRoutingURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.badServerResponse) }
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private extension Data {
    func jsonObject() throws -> Any { try JSONSerialization.jsonObject(with: self) }

}
