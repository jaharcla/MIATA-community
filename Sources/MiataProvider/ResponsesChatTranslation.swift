import Foundation

/// Protocol translation only; authentication and entitlement remain with the adapter.
enum ResponsesChatTranslation {
    static func request(_ chat:[String:Any],model:String,stream:Bool) throws -> [String:Any] {
        guard let messages = chat["messages"] as? [[String:Any]], (chat["n"] as? Int ?? 1) == 1,
              chat["logprobs"] as? Bool != true, chat["top_logprobs"] == nil, chat["logit_bias"] == nil,
              chat["audio"] == nil, chat["modalities"] == nil,
              chat["response_format"] == nil || (chat["response_format"] as? [String:Any])?["type"] as? String == "text"
        else { throw CopilotError.unsupportedModel }
        var input:[[String:Any]] = []
        var outstanding = Set<String>()
        var used = Set<String>()
        for message in messages {
            guard let role = message["role"] as? String else { throw CopilotError.invalidConfiguration }
            if role == "tool" {
                guard let id = message["tool_call_id"] as? String, outstanding.remove(id) != nil,
                      let content = message["content"], !(content is NSNull) else { throw CopilotError.invalidConfiguration }
                let text:String
                if let s = content as? String { text = s }
                else if JSONSerialization.isValidJSONObject(content) {
                    text = String(decoding:try JSONSerialization.data(withJSONObject:content,options:[.sortedKeys]),as:UTF8.self)
                } else { throw CopilotError.invalidConfiguration }
                input.append(["type":"function_call_output","call_id":id,"output":text])
                continue
            }
            guard outstanding.isEmpty, ["user","assistant","system","developer"].contains(role) else { throw CopilotError.invalidConfiguration }
            let calls = message["tool_calls"] as? [[String:Any]] ?? []
            if let content = message["content"], !(content is NSNull) {
                let text:String
                if let s = content as? String { text = s }
                else if let parts = content as? [[String:Any]], parts.allSatisfy({
                    ["text","input_text","output_text"].contains($0["type"] as? String ?? "") && $0["text"] is String
                }) { text = parts.compactMap{$0["text"] as? String}.joined(separator:"\n") }
                else { throw CopilotError.unsupportedModel }
                if !text.isEmpty || calls.isEmpty { input.append(["role":role,"content":text]) }
            } else if calls.isEmpty { throw CopilotError.invalidConfiguration }
            if !calls.isEmpty {
                guard role == "assistant" else { throw CopilotError.invalidConfiguration }
                for call in calls {
                    guard let id = call["id"] as? String, !id.isEmpty, used.insert(id).inserted,
                          let f = call["function"] as? [String:Any], let name = f["name"] as? String, !name.isEmpty,
                          let args = f["arguments"] as? String,
                          (try? JSONSerialization.jsonObject(with:Data(args.utf8))) is [String:Any]
                    else { throw CopilotError.invalidConfiguration }
                    outstanding.insert(id)
                    input.append(["type":"function_call","call_id":id,"name":name,"arguments":args])
                }
            }
        }
        guard outstanding.isEmpty, !input.isEmpty else { throw CopilotError.invalidConfiguration }
        var result:[String:Any] = ["model":model,"input":input,"stream":stream]
        if let max = chat["max_completion_tokens"] ?? chat["max_tokens"] { result["max_output_tokens"] = max }
        if let raw = chat["tools"] {
            guard let tools = raw as? [[String:Any]] else { throw CopilotError.invalidConfiguration }
            var names = Set<String>()
            result["tools"] = try tools.map { tool -> [String:Any] in
                guard tool["type"] as? String == "function", let f = tool["function"] as? [String:Any],
                      let name = f["name"] as? String, !name.isEmpty, names.insert(name).inserted else { throw CopilotError.unsupportedModel }
                var flattened:[String:Any] = ["type":"function","name":name]
                for key in ["description","parameters","strict"] { if let value = f[key] { flattened[key] = value } }
                return flattened
            }
        }
        if let choice = chat["tool_choice"] {
            if let choice = choice as? String, ["auto","none","required"].contains(choice) { result["tool_choice"] = choice }
            else if let object = choice as? [String:Any], object["type"] as? String == "function",
                      let f = object["function"] as? [String:Any], let name = f["name"] as? String {
                result["tool_choice"] = ["type":"function","name":name]
            } else { throw CopilotError.unsupportedModel }
        }
        if let parallel = chat["parallel_tool_calls"] as? Bool { result["parallel_tool_calls"] = parallel }
        return result
    }
}

extension ResponsesChatTranslation {
    struct Output {
        let text:String
        let calls:[[String:Any]]
        let usage:[String:Int]?
    }

    static func output(_ response:[String:Any]) throws -> Output {
        guard response["status"] as? String == "completed",
              let items = response["output"] as? [[String:Any]] else { throw CopilotError.invalidResponse }
        var text = ""
        var calls:[[String:Any]] = []
        var ids = Set<String>()
        for item in items {
            switch item["type"] as? String {
            case "message":
                guard let content = item["content"] as? [[String:Any]] else { throw CopilotError.invalidResponse }
                for part in content {
                    if part["type"] as? String == "output_text", let value = part["text"] as? String { text += value }
                    else if part["type"] as? String == "refusal", let value = part["refusal"] as? String { text += value }
                    else { throw CopilotError.invalidResponse }
                }
            case "function_call":
                guard let id = item["call_id"] as? String, !id.isEmpty, ids.insert(id).inserted,
                      let name = item["name"] as? String, !name.isEmpty, let args = item["arguments"] as? String,
                      (try? JSONSerialization.jsonObject(with:Data(args.utf8))) is [String:Any]
                else { throw CopilotError.invalidResponse }
                calls.append(["id":id,"type":"function","function":["name":name,"arguments":args]])
            case "reasoning": continue
            default: throw CopilotError.invalidResponse
            }
        }
        guard !text.isEmpty || !calls.isEmpty else { throw CopilotError.invalidResponse }
        var usage:[String:Int]?
        if let raw = response["usage"] as? [String:Any], let a = raw["input_tokens"] as? Int,
           let b = raw["output_tokens"] as? Int, a >= 0, b >= 0, a <= Int.max-b {
            usage = ["prompt_tokens":a,"completion_tokens":b,"total_tokens":a+b]
        }
        return Output(text:text,calls:calls,usage:usage)
    }

    static func completion(_ data:Data) throws -> Data {
        guard let response = try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw CopilotError.invalidResponse }
        let result = try output(response)
        var message:[String:Any] = ["role":"assistant","content":result.text.isEmpty ? NSNull() : result.text as Any]
        if !result.calls.isEmpty { message["tool_calls"] = result.calls }
        var translated:[String:Any] = ["id":response["id"] ?? UUID().uuidString,"object":"chat.completion",
            "created":response["created_at"] ?? Int(Date().timeIntervalSince1970),"model":response["model"] ?? "auto",
            "choices":[["index":0,"message":message,"finish_reason":result.calls.isEmpty ? "stop" : "tool_calls"]]]
        if let usage = result.usage { translated["usage"] = usage }
        return try JSONSerialization.data(withJSONObject:translated)
    }

    /// Incremental SSE parsing with explicit limits on retained event bytes.
    struct SSEDecoder {
        private var pending = Data()
        private var fields:[Data] = []
        private var fieldBytes = 0
        mutating func append(_ chunk:Data) throws -> [[String:Any]] {
            guard chunk.count <= BoundedProviderStream.maxChunkBytes-pending.count else { throw BoundedProviderStream.Failure.oversizedChunk }
            pending.append(chunk)
            var events:[[String:Any]] = []
            while let index = pending.firstIndex(of:10) {
                var line = Data(pending[..<index])
                pending.removeSubrange(...index)
                if line.last == 13 { line.removeLast() }
                if line.isEmpty {
                    if !fields.isEmpty {
                        var data = Data()
                        for (i,field) in fields.enumerated() { if i > 0 { data.append(10) }; data.append(field) }
                        fields.removeAll(); fieldBytes = 0
                        if data != Data("[DONE]".utf8) {
                            guard let object = try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw CopilotError.invalidResponse }
                            events.append(object)
                        }
                    }
                } else if line.starts(with:Data("data:".utf8)) {
                    var field = Data(line.dropFirst(5))
                    if field.first == 32 { field.removeFirst() }
                    guard fields.count < 8192, field.count+1 <= BoundedProviderStream.maxChunkBytes-fieldBytes else { throw BoundedProviderStream.Failure.oversizedChunk }
                    fields.append(field); fieldBytes += field.count+1
                }
            }
            return events
        }
    }
}

extension ResponsesChatTranslation {
    /// Text streams immediately; validated full tool calls are emitted only on completion.
    static func stream(_ source:AsyncThrowingStream<Data,Error>,model:String) -> AsyncThrowingStream<Data,Error> {
        AsyncThrowingStream(bufferingPolicy:.bufferingOldest(BoundedProviderStream.capacity)) { continuation in
            let task = Task {
                var parser = SSEDecoder()
                var id = "chatcmpl-"+UUID().uuidString
                let created = Int(Date().timeIntervalSince1970)
                var sentText = ""
                var textBytes = 0
                var roleSent = false
                func emit(_ delta:[String:Any],finish:String? = nil,usage:[String:Int]? = nil) throws {
                    var object:[String:Any] = ["id":id,"object":"chat.completion.chunk","created":created,"model":model,
                        "choices":[["index":0,"delta":delta,"finish_reason":finish as Any? ?? NSNull()]]]
                    if let usage { object["usage"] = usage }
                    let bytes = try JSONSerialization.data(withJSONObject:object)
                    try BoundedProviderStream.yield(Data("data: ".utf8)+bytes+Data("\n\n".utf8),to:continuation)
                }
                do {
                    for try await bytes in source {
                        try Task.checkCancellation()
                        for event in try parser.append(bytes) {
                            let type = event["type"] as? String ?? ""
                            if ["response.failed","response.incomplete","error"].contains(type) { throw CopilotError.invalidResponse }
                            if type == "response.created", !roleSent, let response = event["response"] as? [String:Any],
                               let upstreamID = response["id"] as? String { id = upstreamID }
                            if ["response.output_text.delta","response.refusal.delta"].contains(type), let delta = event["delta"] as? String {
                                guard delta.utf8.count <= 8*1024*1024-textBytes else { throw BoundedProviderStream.Failure.oversizedChunk }
                                if !roleSent { try emit(["role":"assistant"]); roleSent = true }
                                textBytes += delta.utf8.count
                                sentText += delta
                                try emit(["content":delta])
                            }
                            if type == "response.completed" {
                                guard let response = event["response"] as? [String:Any] else { throw CopilotError.invalidResponse }
                                let result = try output(response)
                                if !roleSent { try emit(["role":"assistant"]); roleSent = true }
                                // Compare UTF-8, not grapheme counts: a fragment can split a grapheme.
                                let full = Data(result.text.utf8), prefix = Data(sentText.utf8)
                                guard full.starts(with:prefix) else { throw CopilotError.invalidResponse }
                                let remaining = String(decoding:full.dropFirst(prefix.count),as:UTF8.self)
                                if !remaining.isEmpty { try emit(["content":remaining]) }
                                for (index,call) in result.calls.enumerated() {
                                    var indexed = call
                                    indexed["index"] = index
                                    try emit(["tool_calls":[indexed]])
                                }
                                try emit([:],finish:result.calls.isEmpty ? "stop" : "tool_calls",usage:result.usage)
                                try BoundedProviderStream.yield(Data("data: [DONE]\n\n".utf8),to:continuation)
                                continuation.finish()
                                return
                            }
                        }
                    }
                    throw CopilotError.invalidResponse
                } catch { continuation.finish(throwing:error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
