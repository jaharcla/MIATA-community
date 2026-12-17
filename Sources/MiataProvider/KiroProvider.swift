import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct KiroProvider {
    private let accessToken: String
    private let profileARN: String?
    private let region: String
    private let externalIdP: Bool
    private let session: URLSession

    public init(accessToken: String, profileARN: String? = nil, region: String = "us-east-1", externalIdP: Bool = false, session: URLSession = ProviderHTTPTransport.inference) throws {
        guard !accessToken.isEmpty, Self.validRegion(region) else {
            throw ProviderError.invalidConfiguration("Kiro access token and valid AWS region are required")
        }
        self.accessToken = accessToken
        self.profileARN = profileARN
        self.region = region
        self.externalIdP = externalIdP
        self.session = session
    }

    private func makeRequest(_ requestBody: Data) throws -> URLRequest {
        let payload = try makePayload(requestBody)
        let host = region == "us-east-1" ? "codewhisperer.us-east-1.amazonaws.com" : "q.\(region).amazonaws.com"
        let url = URL(string: "https://\(host)/generateAssistantResponse")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        if externalIdP { request.setValue("EXTERNAL_IDP", forHTTPHeaderField: "TokenType") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/vnd.amazon.eventstream", forHTTPHeaderField: "Accept")
        request.setValue("AmazonCodeWhispererStreamingService.GenerateAssistantResponse", forHTTPHeaderField: "X-Amz-Target")
        request.setValue("KiroIDE-1.4.178", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return request
    }

    public func streamChatCompletions(_ requestBody: Data) throws -> AsyncThrowingStream<Data, Error> {
        let model = (try JSONSerialization.jsonObject(with: requestBody) as? [String: Any])?["model"] as? String ?? "kiro"
        return KiroStreamingRequest(session: session, request: try makeRequest(requestBody), model: model).start()
    }

    public func chatCompletions(_ requestBody: Data) async throws -> Data {
        let (data, response) = try await session.data(for: makeRequest(requestBody))
        guard let response = response as? HTTPURLResponse else { throw ProviderError.invalidResponse }
        guard (200..<300).contains(response.statusCode) else {
            throw ProviderError.upstream(status: response.statusCode, body: "kiro:" + (Self.safeRejectionCategory(String(decoding: data.prefix(2048), as: UTF8.self)) ?? "unclassified"))
        }
        return try decodeEventStream(data, model: (try JSONSerialization.jsonObject(with: requestBody) as? [String: Any])?["model"] as? String ?? "kiro")
    }

    func makePayload(_ body: Data) throws -> [String: Any] {
        guard let chat = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let model = chat["model"] as? String, let messages = chat["messages"] as? [[String: Any]] else {
            throw ProviderError.invalidConfiguration("Kiro requires a model and messages")
        }
        var content = ""
        var systemContent: [String] = []
        var history: [[String: Any]] = []
        var pendingToolResults: [[String: Any]] = []
        var hasUserTurn = false
        for message in messages {
            let role = message["role"] as? String ?? "user"
            if Self.hasMedia(message["content"]) {
                throw ProviderError.invalidConfiguration("Kiro media translation is not implemented for this route")
            }
            let text = Self.messageText(message["content"])
            switch role {
            case "system", "developer":
                if !text.isEmpty { systemContent.append(text) }
            case "user":
                // Consecutive user messages, including a tool-result batch, form one user turn.
                content = [content,text].filter{!$0.isEmpty}.joined(separator:"\n\n")
                hasUserTurn = true
            case "assistant":
                if hasUserTurn || !pendingToolResults.isEmpty {
                    var prior: [String: Any] = ["content": content.isEmpty && pendingToolResults.isEmpty ? "(empty)" : content, "modelId": model, "origin": "AI_EDITOR"]
                    if !pendingToolResults.isEmpty { prior["userInputMessageContext"] = ["toolResults": pendingToolResults] }
                    history.append(["userInputMessage": prior])
                    content = ""
                    pendingToolResults = []
                    hasUserTurn = false
                }
                // The upstream assistant message requires content even for tool-only turns.
                var assistant: [String: Any] = ["content": text.isEmpty ? "(empty)" : text]
                if let calls = message["tool_calls"] as? [[String: Any]], !calls.isEmpty {
                    assistant["toolUses"] = try calls.map { call -> [String: Any] in
                        guard let function = call["function"] as? [String: Any],
                              let name = function["name"] as? String, !name.isEmpty else {
                            throw ProviderError.invalidConfiguration("Kiro tool call is invalid")
                        }
                        let arguments = function["arguments"] as? String ?? "{}"
                        guard let input = arguments.data(using: .utf8).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) else {
                            throw ProviderError.invalidConfiguration("Kiro tool arguments must be valid JSON")
                        }
                        return ["toolUseId": call["id"] as? String ?? UUID().uuidString, "name": name, "input": input]
                    }
                }
                if var prior = history.last?["assistantResponseMessage"] as? [String:Any] {
                    let priorText = prior["content"] as? String ?? ""
                    let combined = [priorText,text].filter{!$0.isEmpty && $0 != "(empty)"}.joined(separator:"\n\n")
                    prior["content"] = combined.isEmpty ? "(empty)" : combined
                    let uses = (prior["toolUses"] as? [[String:Any]] ?? []) + (assistant["toolUses"] as? [[String:Any]] ?? [])
                    let ids = uses.compactMap{$0["toolUseId"] as? String}
                    guard Set(ids).count == uses.count else { throw ProviderError.invalidConfiguration("Duplicate Kiro tool call ID") }
                    if !uses.isEmpty { prior["toolUses"] = uses }
                    history[history.count-1] = ["assistantResponseMessage":prior]
                } else {
                    let uses = assistant["toolUses"] as? [[String:Any]] ?? []
                    guard Set(uses.compactMap{$0["toolUseId"] as? String}).count == uses.count else {
                        throw ProviderError.invalidConfiguration("Duplicate Kiro tool call ID")
                    }
                    history.append(["assistantResponseMessage":assistant])
                }
            case "tool":
                guard let toolUseId = message["tool_call_id"] as? String, !toolUseId.isEmpty else {
                    throw ProviderError.invalidConfiguration("Kiro tool result requires a tool call id")
                }
                // SDKs may return arrays or structured JSON, not only strings.
                let toolText = text.isEmpty ? "(empty tool result)" : text
                let failed = message["is_error"] as? Bool == true || toolText.contains("[tool_error: true]")
                let preceding = history.last?["assistantResponseMessage"] as? [String:Any]
                let uses = preceding?["toolUses"] as? [[String:Any]] ?? []
                if uses.contains(where:{$0["toolUseId"] as? String == toolUseId}) &&
                    !pendingToolResults.contains(where:{$0["toolUseId"] as? String == toolUseId}) {
                    pendingToolResults.append(["toolUseId":toolUseId,"status":failed ? "error" : "success","content":[["text":toolText]]])
                } else {
                    // Compacted or duplicated tool history: preserve text without inventing an upstream tool pairing.
                    content = [content,"[Unpaired tool result: "+toolUseId+"; status: "+(failed ? "error" : "success")+"]\n"+toolText].filter{!$0.isEmpty}.joined(separator:"\n\n")
                    hasUserTurn = true
                }
            default:
                throw ProviderError.invalidConfiguration("Kiro message role is unsupported")
            }
        }
        if content.isEmpty { content = pendingToolResults.isEmpty ? "(empty)" : "Continue using the tool results." }
        if !systemContent.isEmpty { content = "<system-reminder>\n\(systemContent.joined(separator: "\n\n"))\n</system-reminder>\n\n\(content)" }
        var userInput: [String: Any] = ["content": content, "modelId": model, "origin": "AI_EDITOR"]
        var context: [String: Any] = [:]
        if !pendingToolResults.isEmpty { context["toolResults"] = pendingToolResults }
        if let tools = chat["tools"] as? [[String: Any]], !tools.isEmpty {
            let specs = try tools.map { tool -> [String: Any] in
                guard let f = tool["function"] as? [String: Any], let name = f["name"] as? String, !name.isEmpty else {
                    throw ProviderError.invalidConfiguration("Invalid Kiro tool schema")
                }
                let description = (f["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard description.utf8.count <= 10000 else {
                    throw ProviderError.invalidConfiguration("Kiro tool description exceeds 10000 bytes")
                }
                return ["toolSpecification": ["name": name, "description": description.isEmpty ? "Tool: \(name)" : description,
                        "inputSchema": ["json": f["parameters"] ?? ["type": "object", "properties": [:]]]]]
            }
            context["tools"] = specs
        }
        if !context.isEmpty { userInput["userInputMessageContext"] = context }
        let conversationState: [String: Any] = ["chatTriggerType": "MANUAL", "conversationId": UUID().uuidString,
            "currentMessage": ["userInputMessage": userInput], "history": history]
        var payload: [String: Any] = ["conversationState": conversationState]
        if let profileARN { payload["profileArn"] = profileARN }
        payload["inferenceConfig"] = ["maxTokens": chat["max_tokens"] ?? chat["max_completion_tokens"] ?? 32000]
        return payload
    }

    private static func hasMedia(_ value:Any?) -> Bool {
        if let parts = value as? [[String:Any]] {
            return parts.contains { ["image","image_url","input_image","audio","input_audio","file","input_file","video"].contains($0["type"] as? String ?? "") }
        }
        return false
    }

    private static func messageText(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        if let text = value as? String { return text }
        if let parts = value as? [[String:Any]] {
            // Preserve structured results rather than silently losing their contents.
            if parts.allSatisfy({ ($0["type"] as? String == "text" || $0["type"] as? String == "output_text") && $0["text"] is String }) {
                return parts.compactMap { $0["text"] as? String }.joined(separator:"\n")
            }
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject:value,options:[.sortedKeys]) {
            return String(decoding:data,as:UTF8.self)
        }
        return ""
    }

    private func decodeEventStream(_ data: Data, model: String) throws -> Data {
        var decoder = KiroFrameDecoder()
        var accumulated = KiroResponseAccumulator()
        for (type, object) in try decoder.append(data) {
            _ = try accumulated.consume(type:type,object:object)
        }
        guard decoder.complete, accumulated.hasOutput else { throw ProviderError.invalidResponse }
        let text = accumulated.text
        let tools = try accumulated.completedTools()
        var message: [String: Any] = ["role":"assistant","content":text.isEmpty ? NSNull() : text as Any]
        if !tools.isEmpty { message["tool_calls"] = tools }
        return try JSONSerialization.data(withJSONObject: ["id": "chatcmpl-\(UUID().uuidString)", "object": "chat.completion",
            "created": Int(Date().timeIntervalSince1970), "model": model,
            "choices": [["index": 0, "message": message, "finish_reason": tools.isEmpty ? "stop" : "tool_calls"]]])
    }

    public static func safeRejectionCategory(_ body: String) -> String? {
        let text = body.lowercased()
        if text.contains("profilearn") || text.contains("profile arn") { return "profile_required_or_invalid" }
        if text.contains("invalid model") || text.contains("model not supported") { return "model_unavailable" }
        if text.contains("improperly formed") || text.contains("request_body_invalid") || text.contains("malformed") { return "invalid_request_shape" }
        return nil
    }

    private static func validRegion(_ value: String) -> Bool {
        value.range(of: "^[a-z]{2}-[a-z]+-[0-9]{1,2}$", options: .regularExpression) != nil
    }
}
