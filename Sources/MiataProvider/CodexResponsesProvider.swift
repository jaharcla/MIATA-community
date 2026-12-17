import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct CodexResponsesProvider {
    public static let endpoint = URL(string: "https://api.openai.com/v1/responses")!
    private let accessToken: String
    private let session: URLSession

    public init(accessToken: String, accountID: String? = nil, session: URLSession = ProviderHTTPTransport.inference) throws {
        guard !accessToken.isEmpty else { throw ProviderError.invalidConfiguration("Codex access token is required") }
        self.accessToken = accessToken
        self.session = session
    }

    public static let catalogueEndpoint = URL(string: "https://api.openai.com/v1/models")!

    public func accountModels() async throws -> [ProviderModel] {
        var request = URLRequest(url: Self.catalogueEndpoint)
        request.timeoutInterval = 8
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, raw) = try await session.data(for: request)
        guard let response = raw as? HTTPURLResponse else { throw ProviderError.invalidResponse }
        guard response.statusCode == 200 else { throw ProviderError.upstream(status: response.statusCode, body: "") }
        return try Self.parseAccountModels(data)
    }

    static func parseAccountModels(_ data: Data) throws -> [ProviderModel] {
        guard data.count <= 4_194_304, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["models"] as? [[String: Any]] else { throw ProviderError.invalidResponse }
        var seen = Set<String>()
        let models = rows.prefix(512).compactMap { row -> ProviderModel? in
            guard row["visibility"] as? String == "list", let slug = row["slug"] as? String,
                  slug.range(of: "^[A-Za-z0-9_.-]{1,128}$", options: .regularExpression) != nil,
                  seen.insert(slug).inserted else { return nil }
            return ProviderModel(id: slug, name: row["display_name"] as? String)
        }
        guard !models.isEmpty else { throw ProviderError.invalidResponse }
        return models
    }

    public func responses(_ body: Data) async throws -> AsyncThrowingStream<[String: Any], Error> {
        guard var payload = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let model = payload["model"] as? String, !model.isEmpty,
              payload["previous_response_id"] == nil, payload["store"] as? Bool != true else {
            throw ProviderError.invalidConfiguration("Unsupported Responses request")
        }
        payload["stream"] = true
        payload["store"] = false
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return try await ResponsesStreamingRequest(session: session, request: request).start()
    }

    public func chatCompletions(_ requestBody: Data) async throws -> Data {
        let (data, response) = try await session.data(for: makeRequest(requestBody))
        guard let response = response as? HTTPURLResponse else { throw ProviderError.invalidResponse }
        guard (200..<300).contains(response.statusCode) else {
            throw ProviderError.upstream(status: response.statusCode, body: String(decoding: data, as: UTF8.self))
        }
        let events = parseEvents(String(decoding: data, as: UTF8.self))
        guard !events.contains(where: { ["response.failed", "response.incomplete", "error"].contains($0["type"] as? String ?? "") }),
              let completed = events.last(where: { ($0["type"] as? String) == "response.completed" }),
              let result = completed["response"] as? [String: Any] else { throw ProviderError.invalidResponse }
        return try makeChatResponse(result)
    }

    public func streamChatCompletions(_ requestBody: Data) async throws -> AsyncThrowingStream<Data, Error> {
        let streamRequest = try makeRequest(requestBody)
        let streaming = ResponsesStreamingRequest(session: session, request: streamRequest)
        let events = try await streaming.start()
        return AsyncThrowingStream(bufferingPolicy:.bufferingOldest(BoundedProviderStream.capacity)) { continuation in
            let task = Task {
                let id = "chatcmpl-\(UUID().uuidString)"
                let created = Int(Date().timeIntervalSince1970)
                var toolIndexes: [Int: Int] = [:]
                var nextToolIndex = 0
                var hasToolCalls = false
                do {
                    for try await event in events {
                        guard let type = event["type"] as? String else { continue }
                        if type == "response.output_text.delta", let delta = event["delta"] as? String {
                            let chunk = ["id": id, "object": "chat.completion.chunk", "created": created,
                                         "choices": [["index": 0, "delta": ["content": delta], "finish_reason": NSNull()]]] as [String: Any]
                            try BoundedProviderStream.yield(try JSONSerialization.data(withJSONObject:chunk),to:continuation)
                        }
                        if type == "response.output_item.added", let item = event["item"] as? [String: Any], item["type"] as? String == "function_call" {
                            let outputIndex = event["output_index"] as? Int ?? nextToolIndex
                            let toolIndex = nextToolIndex
                            nextToolIndex += 1
                            toolIndexes[outputIndex] = toolIndex
                            hasToolCalls = true
                            let tool: [String: Any] = ["index": toolIndex,
                                                       "id": item["call_id"] as? String ?? "",
                                                       "type": "function",
                                                       "function": ["name": item["name"] as? String ?? "", "arguments": ""]]
                            let chunk = ["id": id, "object": "chat.completion.chunk", "created": created,
                                         "choices": [["index": 0, "delta": ["tool_calls": [tool]], "finish_reason": NSNull()]]] as [String: Any]
                            try BoundedProviderStream.yield(try JSONSerialization.data(withJSONObject:chunk),to:continuation)
                        }
                        if type == "response.function_call_arguments.delta", let delta = event["delta"] as? String {
                            let outputIndex = event["output_index"] as? Int ?? 0
                            guard let toolIndex = toolIndexes[outputIndex] else { continue }
                            let chunk = ["id": id, "object": "chat.completion.chunk", "created": created,
                                         "choices": [["index": 0, "delta": ["tool_calls": [["index": toolIndex, "function": ["arguments": delta]]]], "finish_reason": NSNull()]]] as [String: Any]
                            try BoundedProviderStream.yield(try JSONSerialization.data(withJSONObject:chunk),to:continuation)
                        }
                        if type == "response.completed" {
                            let chunk = ["id": id, "object": "chat.completion.chunk", "created": created,
                                         "choices": [["index": 0, "delta": [:], "finish_reason": hasToolCalls ? "tool_calls" : "stop"]]] as [String: Any]
                            try BoundedProviderStream.yield(try JSONSerialization.data(withJSONObject:chunk),to:continuation)
                            continuation.finish()
                            return
                        }
                        if type == "response.failed" || type == "response.incomplete" || type == "error" { throw ProviderError.invalidResponse }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func makeRequest(_ body: Data) throws -> URLRequest {
        guard let chat = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let model = chat["model"] as? String, !model.isEmpty else {
            throw ProviderError.invalidConfiguration("Chat request must contain a model")
        }
        guard chat["previous_response_id"] == nil else { throw ProviderError.invalidConfiguration("Responses API does not support previous_response_id for ChatGPT plan usage") }
        let unsupported = ["background", "conversation", "max_output_tokens", "max_tool_calls", "metadata", "moderation", "multi_agent", "prompt", "prompt_cache_retention", "safety_identifier", "temperature", "top_logprobs", "top_p", "truncation", "user", "store"]
        guard unsupported.allSatisfy({ chat[$0] == nil }) else { throw ProviderError.invalidConfiguration("Request contains a field unsupported by ChatGPT plan usage") }
        var input: [[String: Any]] = []
        var instructions = ""
        for message in chat["messages"] as? [[String: Any]] ?? [] {
            let role = message["role"] as? String ?? "user"
            if role == "developer" || role == "system" {
                if let text = message["content"] as? String { instructions += (instructions.isEmpty ? "" : "\n\n") + text }
                else { throw ProviderError.invalidConfiguration("System and developer content must be text") }
            } else if role == "tool" {
                input.append(["type": "function_call_output", "call_id": message["tool_call_id"] as? String ?? "", "output": message["content"] as? String ?? ""])
            } else if role == "assistant", let calls = message["tool_calls"] as? [[String: Any]] {
                for call in calls {
                    let function = call["function"] as? [String: Any] ?? [:]
                    input.append(["type": "function_call", "call_id": call["id"] as? String ?? UUID().uuidString,
                                  "name": function["name"] as? String ?? "", "arguments": function["arguments"] as? String ?? "{}"])
                }
                if let text = message["content"] as? String, !text.isEmpty { input.append(["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]) }
            } else if let text = message["content"] as? String {
                input.append(["type": "message", "role": role, "content": [["type": "input_text", "text": text]]])
            } else {
                throw ProviderError.invalidConfiguration("Message content format is unsupported")
            }
        }
        var payload: [String: Any] = ["model": model, "input": input, "instructions": instructions, "stream": true, "store": false]
        if let tools = chat["tools"] as? [[String: Any]] {
            let functions = tools.compactMap { tool -> [String: Any]? in
                guard let function = tool["function"] as? [String: Any], let name = function["name"] as? String else { return nil }
                return ["type": "function", "name": name, "description": function["description"] as? String ?? "",
                        "parameters": function["parameters"] ?? ["type": "object", "properties": [:]]]
            }
            guard functions.count == tools.count else { throw ProviderError.invalidConfiguration("Only function tools are supported") }
            payload["tools"] = functions
        }
        if let choice = chat["tool_choice"] as? String { payload["tool_choice"] = choice }
        else if let choice = chat["tool_choice"] as? [String: Any],
                choice["type"] as? String == "function",
                let function = choice["function"] as? [String: Any], let name = function["name"] as? String {
            payload["tool_choice"] = ["type": "function", "name": name]
        }
        if let effort = chat["reasoning_effort"] as? String { payload["reasoning"] = ["effort": effort] }
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return request
    }

    private func makeChatResponse(_ response: [String: Any]) throws -> Data {
        var content = ""
        var calls: [[String: Any]] = []
        for item in response["output"] as? [[String: Any]] ?? [] {
            if item["type"] as? String == "message" {
                for part in item["content"] as? [[String: Any]] ?? [] where part["type"] as? String == "output_text" { content += part["text"] as? String ?? "" }
            } else if item["type"] as? String == "function_call" {
                calls.append(["id": item["call_id"] as? String ?? UUID().uuidString, "type": "function",
                              "function": ["name": item["name"] as? String ?? "", "arguments": item["arguments"] as? String ?? "{}"]])
            }
        }
        var message: [String: Any] = ["role": "assistant", "content": content.isEmpty ? NSNull() : content as Any]
        if !calls.isEmpty { message["tool_calls"] = calls }
        return try JSONSerialization.data(withJSONObject: ["id": response["id"] ?? UUID().uuidString, "object": "chat.completion",
            "created": Int(Date().timeIntervalSince1970), "model": response["model"] ?? "codex",
            "choices": [["index": 0, "message": message, "finish_reason": calls.isEmpty ? "stop" : "tool_calls"]]])
    }

    private func parseEvents(_ text: String) -> [[String: Any]] {
        text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n").compactMap { block in
            guard let line = block.split(whereSeparator: { $0.isNewline }).first(where: { $0.hasPrefix("data:") }) else { return nil }
            let value = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if value == "[DONE]" { return ["type": "done"] }
            return (try? JSONSerialization.jsonObject(with: Data(value.utf8))) as? [String: Any]
        }
    }
}

private final class ResponsesStreamingRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let configuration: URLSessionConfiguration
    private let request: URLRequest
    private var initial: CheckedContinuation<AsyncThrowingStream<[String: Any], Error>, Error>?
    private var continuation: AsyncThrowingStream<[String: Any], Error>.Continuation?
    private var buffer = Data()
    private var status = 0
    private var failure = Data()
    private var task: URLSessionDataTask?
    private var session: URLSession?

    init(session: URLSession, request: URLRequest) { configuration = session.configuration; self.request = request }

    func start() async throws -> AsyncThrowingStream<[String: Any], Error> {
        try await withCheckedThrowingContinuation { initial in
            self.initial = initial
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            self.session = session
            task = session.dataTask(with: request)
            task?.resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse else { initial?.resume(throwing: ProviderError.invalidResponse); initial = nil; completionHandler(.cancel); return }
        status = response.statusCode
        guard (200..<300).contains(status) else { completionHandler(.allow); return }
        let stream = AsyncThrowingStream<[String: Any], Error>(bufferingPolicy:.bufferingOldest(BoundedProviderStream.capacity)) {
            continuation = $0
            $0.onTermination = { [weak dataTask] _ in dataTask?.cancel() }
        }
        initial?.resume(returning: stream)
        initial = nil
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard (200..<300).contains(status) else { failure.append(data.prefix(max(0,8192-failure.count))); return }
        guard data.count <= BoundedProviderStream.maxChunkBytes - buffer.count else {
            continuation?.finish(throwing:BoundedProviderStream.Failure.oversizedChunk)
            dataTask.cancel()
            return
        }
        buffer.append(data)
        while true {
            let lf = buffer.range(of: Data([10, 10]))
            let crlf = buffer.range(of: Data([13, 10, 13, 10]))
            guard let range = [lf, crlf].compactMap({ $0 }).min(by: { $0.lowerBound < $1.lowerBound }) else { break }
            let block = Data(buffer[..<range.lowerBound])
            buffer.removeSubrange(..<range.upperBound)
            do { try emitEvents(in:block) }
            catch { continuation?.finish(throwing:error); dataTask.cancel(); return }
        }
    }

    private func emitEvents(in block: Data) throws {
        for line in String(decoding: block, as: UTF8.self).split(separator: "\n") where line.hasPrefix("data:") {
            let value = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if let event = try? JSONSerialization.jsonObject(with:Data(value.utf8)) as? [String:Any], let continuation {
                try BoundedProviderStream.yield(event,to:continuation)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { initial?.resume(throwing: error); continuation?.finish(throwing: error) }
        else if initial != nil { initial?.resume(throwing: ProviderError.upstream(status: status, body: String(decoding: failure, as: UTF8.self))) }
        else {
            do {
                if !buffer.isEmpty { try emitEvents(in:buffer); buffer.removeAll() }
                continuation?.finish()
            } catch { continuation?.finish(throwing:error) }
        }
        initial = nil
        session.finishTasksAndInvalidate()
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest,completionHandler:@escaping (URLRequest?)->Void) {
        completionHandler(nil)
    }

}
