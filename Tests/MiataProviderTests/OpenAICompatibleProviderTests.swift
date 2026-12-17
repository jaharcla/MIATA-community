import Foundation
import XCTest
@testable import MiataProvider

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class OpenAICompatibleProviderTests: XCTestCase {
    func testModelsSendsAuthenticatedRequestToModelsEndpoint() async throws {
        let responseBody = Data(#"{"data":[{"id":"test-model"}]}"#.utf8)
        let session = makeSession { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.example.test/root/v1/models")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertNil(request.httpBody)
            return (200, responseBody)
        }
        let provider = try makeProvider(session: session)

        let result = try await provider.models()
        XCTAssertEqual(result, responseBody)
    }

    func testReviewedNonV1CompatibleEndpoints() async throws {
        for base in ["https://generativelanguage.googleapis.com/v1beta/openai", "https://api.kilo.ai/api/gateway"] {
            let session = makeSession { request in
                XCTAssertEqual(request.url?.absoluteString, base + "/models")
                return (200, Data(#"{"data":[]}"#.utf8))
            }
            let configuration = try OpenAIProviderConfiguration(baseURL: XCTUnwrap(URL(string: base)), apiKey: "fixture", model: "fixture")
            _ = try await OpenAICompatibleProvider(configuration: configuration, session: session).models()
        }
    }

    func testBaseURLEndingInV1DoesNotDuplicateVersionPath() async throws {
        let session = makeSession { request in
            XCTAssertEqual(request.url?.path, "/v1/models")
            return (200, Data(#"{"data":[]}"#.utf8))
        }
        let configuration = try OpenAIProviderConfiguration(
            baseURL: XCTUnwrap(URL(string: "https://api.example.test/v1")),
            apiKey: "secret",
            model: "configured-model"
        )

        _ = try await OpenAICompatibleProvider(configuration: configuration, session: session).models()
    }

    func testChatCompletionsUsesConfiguredModelAndPreservesRequestFields() async throws {
        let responseBody = Data(#"{"choices":[{"message":{"content":"hello"}}]}"#.utf8)
        let session = makeSession { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.example.test/root/v1/chat/completions")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let payload = try XCTUnwrap(request.httpBody).jsonObject() as? [String: Any]
            XCTAssertEqual(payload?["model"] as? String, "configured-model")
            XCTAssertEqual(payload?["stream"] as? Bool, true)
            XCTAssertEqual(payload?["temperature"] as? Double, 0.25)
            let messages = try XCTUnwrap(payload?["messages"] as? [[String: String]])
            XCTAssertEqual(messages, [["role": "user", "content": "hello"]])
            return (200, responseBody)
        }
        let provider = try makeProvider(session: session)
        let input = Data(#"{"model":"caller-model","stream":true,"temperature":0.25,"messages":[{"role":"user","content":"hello"}]}"#.utf8)

        let result = try await provider.chatCompletions(input)
        XCTAssertEqual(result, responseBody)
    }

    func testChatCompletionsRejectsNonObjectJSON() async throws {
        let provider = try makeProvider(session: makeSession { _ in
            XCTFail("Invalid input must not send a request")
            return (200, Data())
        })

        do {
            _ = try await provider.chatCompletions(Data("[]".utf8))
            XCTFail("Expected invalid configuration error")
        } catch let error as ProviderError {
            guard case .invalidConfiguration("Chat request must be a JSON object") = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testNonSuccessResponseIncludesStatusAndBody() async throws {
        let session = makeSession { _ in (429, Data("rate limited".utf8)) }
        let provider = try makeProvider(session: session)

        do {
            _ = try await provider.models()
            XCTFail("Expected upstream error")
        } catch let error as ProviderError {
            guard case .upstream(status: 429, body: "rate limited") = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testStreamingPreservesSSEAndToolCallDeltas() async throws {
        let sse = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{}\"}}]}}]}\n\ndata: [DONE]\n\n"
        let session = makeSession { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
            let payload = try XCTUnwrap(request.httpBody).jsonObject() as? [String: Any]
            XCTAssertEqual(payload?["model"] as? String, "configured-model")
            XCTAssertEqual(payload?["stream"] as? Bool, true)
            return (200, Data(sse.utf8))
        }
        let provider = try makeProvider(session: session)
        let stream = try await provider.streamChatCompletions(Data(#"{"model":"caller","tools":[{"type":"function"}]}"#.utf8))
        var received = Data()
        for try await chunk in stream { received.append(chunk) }
        XCTAssertEqual(received, Data(sse.utf8))
    }

    private func makeProvider(session: URLSession) throws -> OpenAICompatibleProvider {
        let configuration = try OpenAIProviderConfiguration(
            baseURL: XCTUnwrap(URL(string: "https://api.example.test/root")),
            apiKey: "secret",
            model: "configured-model"
        )
        return OpenAICompatibleProvider(configuration: configuration, session: session)
    }

    private func makeSession(handler: @escaping (URLRequest) throws -> (Int, Data)) -> URLSession {
        StubURLProtocol.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private final class StubURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.badServerResponse) }
            let (status, data) = try handler(request)
            let response = try XCTUnwrap(HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private extension Data {
    func jsonObject() throws -> Any {
        try JSONSerialization.jsonObject(with: self)
    }
}
