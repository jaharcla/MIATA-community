import Foundation
import MiataProvider

/// Anthropic Messages subset, translated to the existing authorized Chat Completions router.
/// No provider credentials, model selection or billing rules are changed here.
enum MessagesTranslation {
    static func invalid(_ message:String) -> ProviderError { .invalidConfiguration(message) }

    static func request(_ body:Data) throws -> Data {
        guard let obj = try JSONSerialization.jsonObject(with:body) as? [String:Any],
              let model = obj["model"] as? String, !model.isEmpty,
              let max = obj["max_tokens"] as? Int, max > 0,
              let messages = obj["messages"] as? [[String:Any]], !messages.isEmpty,
              obj["thinking"] == nil, obj["mcp_servers"] == nil, obj["container"] == nil else {
            throw invalid("Unsupported or invalid Messages request")
        }
        var chat:[[String:Any]] = []
        if let system = obj["system"] {
            let text = try textContent(system)
            if !text.isEmpty { chat.append(["role":"system","content":text]) }
        }
        var outstanding = Set<String>()
        var used = Set<String>()
        for message in messages {
            guard let role = message["role"] as? String, ["user","assistant"].contains(role),
                  let content = message["content"] else { throw invalid("Invalid message role or content") }
            let parts:[[String:Any]]
            if let text = content as? String { parts = [["type":"text","text":text]] }
            else if let blocks = content as? [[String:Any]] { parts = blocks }
            else { throw invalid("Unsupported message content") }
            var text:[String] = []
            var calls:[[String:Any]] = []
            for part in parts {
                switch part["type"] as? String {
                case "text":
                    guard let value = part["text"] as? String else { throw invalid("Invalid text block") }
                    text.append(value)
                case "tool_use":
                    guard role == "assistant", outstanding.isEmpty || !calls.isEmpty,
                          let id = part["id"] as? String, !id.isEmpty, used.insert(id).inserted,
                          let name = part["name"] as? String, !name.isEmpty,
                          let args = part["input"] as? [String:Any] else { throw invalid("Invalid tool_use") }
                    let json = String(decoding:try JSONSerialization.data(withJSONObject:args,options:[.sortedKeys]),as:UTF8.self)
                    outstanding.insert(id)
                    calls.append(["id":id,"type":"function","function":["name":name,"arguments":json]])
                case "tool_result":
                    guard role == "user", text.isEmpty, let id = part["tool_use_id"] as? String,
                          outstanding.remove(id) != nil else { throw invalid("Unpaired or misplaced tool_result") }
                    let result = try textContent(part["content"] ?? "")
                    chat.append(["role":"tool","tool_call_id":id,"content":part["is_error"] as? Bool == true ? "[tool_error: true]\n"+result : result])
                default: throw invalid("Unsupported Messages content block")
                }
            }
            if role == "user" {
                guard outstanding.isEmpty else { throw invalid("Missing tool results") }
                if !text.isEmpty { chat.append(["role":"user","content":text.joined(separator:"\n")]) }
            } else {
                guard !text.isEmpty || !calls.isEmpty else { throw invalid("Empty assistant message") }
                guard outstanding.count == calls.count else { throw invalid("Missing tool results") }
                var row:[String:Any] = ["role":"assistant","content":text.isEmpty ? NSNull() : text.joined(separator:"\n") as Any]
                if !calls.isEmpty { row["tool_calls"] = calls }
                chat.append(row)
            }
        }
        guard outstanding.isEmpty,!chat.isEmpty else { throw invalid("Incomplete tool exchange") }
        var request:[String:Any] = ["model":model,"messages":chat,"max_tokens":max,"stream":obj["stream"] as? Bool ?? false]
        for (source,target) in [("temperature","temperature"),("top_p","top_p"),("stop_sequences","stop")] {
            if let value = obj[source] { request[target] = value }
        }
        if let raw = obj["tools"] {
            guard let tools = raw as? [[String:Any]] else { throw invalid("Invalid tools") }
            var names = Set<String>()
            request["tools"] = try tools.map { tool -> [String:Any] in
                guard tool["type"] == nil || tool["type"] as? String == "custom",
                      let name = tool["name"] as? String,!name.isEmpty,names.insert(name).inserted,
                      let schema = tool["input_schema"] as? [String:Any] else { throw invalid("Unsupported tool definition") }
                return ["type":"function","function":["name":name,"description":tool["description"] as? String ?? "","parameters":schema]]
            }
        }
        if let choice = obj["tool_choice"] as? [String:Any] {
            switch choice["type"] as? String {
            case "auto": request["tool_choice"] = "auto"
            case "any": request["tool_choice"] = "required"
            case "none": request["tool_choice"] = "none"
            case "tool":
                guard let name = choice["name"] as? String else { throw invalid("Missing tool choice name") }
                request["tool_choice"] = ["type":"function","function":["name":name]]
            default: throw invalid("Unsupported tool choice")
            }
            if choice["disable_parallel_tool_use"] as? Bool == true { request["parallel_tool_calls"] = false }
        }
        return try JSONSerialization.data(withJSONObject:request)
    }

    private static func textContent(_ value:Any) throws -> String {
        if let text = value as? String { return text }
        guard let parts = value as? [[String:Any]], parts.allSatisfy({$0["type"] as? String == "text" && $0["text"] is String}) else {
            throw invalid("Only text content is supported")
        }
        return parts.compactMap{$0["text"] as? String}.joined(separator:"\n")
    }
}

extension MessagesTranslation {
    static func stopReason(_ reason:String) throws -> String {
        switch reason {
        case "stop": return "end_turn"
        case "tool_calls": return "tool_use"
        case "length": return "max_tokens"
        default: throw ProviderError.invalidResponse
        }
    }

    static func usage(_ object:[String:Any]) -> [String:Int] {
        let raw = object["usage"] as? [String:Any] ?? [:]
        var result:[String:Int] = [:]
        for (key,target) in [("prompt_tokens","input_tokens"),("completion_tokens","output_tokens")] {
            if let count = raw[key] as? Int, count >= 0 { result[target] = count }
        }
        return result
    }

    static func completion(_ data:Data,model:String) throws -> Data {
        guard let obj = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let choices = obj["choices"] as? [[String:Any]], choices.count == 1,
              let choice = choices.first, let message = choice["message"] as? [String:Any],
              let reason = choice["finish_reason"] as? String else { throw ProviderError.invalidResponse }
        var content:[[String:Any]] = []
        if let text = message["content"] as? String,!text.isEmpty { content.append(["type":"text","text":text]) }
        if let calls = message["tool_calls"] as? [[String:Any]] {
            var ids = Set<String>()
            for call in calls {
                guard let id = call["id"] as? String,!id.isEmpty,ids.insert(id).inserted,
                      let function = call["function"] as? [String:Any],let name = function["name"] as? String,!name.isEmpty,
                      let args = function["arguments"] as? String,
                      let input = try JSONSerialization.jsonObject(with:Data(args.utf8)) as? [String:Any] else {
                    throw ProviderError.invalidResponse
                }
                content.append(["type":"tool_use","id":id,"name":name,"input":input])
            }
        }
        guard !content.isEmpty, reason != "tool_calls" || content.contains(where:{$0["type"] as? String == "tool_use"}) else {
            throw ProviderError.invalidResponse
        }
        let result:[String:Any] = ["id":obj["id"] ?? "msg_"+UUID().uuidString,"type":"message","role":"assistant",
            "model":model,"content":content,"stop_reason":try stopReason(reason),"stop_sequence":NSNull(),"usage":usage(obj)]
        return try JSONSerialization.data(withJSONObject:result)
    }

    struct SSEDecoder {
        var pending = Data()
        var fields:[Data] = []
        var fieldBytes = 0
        mutating func append(_ chunk:Data) throws -> [Data] {
            guard chunk.count <= BoundedProviderStream.maxChunkBytes-pending.count else { throw ProviderError.invalidResponse }
            pending.append(chunk)
            var events:[Data] = []
            while let index = pending.firstIndex(of:10) {
                var line = Data(pending[..<index])
                pending.removeSubrange(...index)
                if line.last == 13 { line.removeLast() }
                if line.isEmpty {
                    if !fields.isEmpty {
                        var bytes = Data()
                        for (i,field) in fields.enumerated() { if i > 0 { bytes.append(10) }; bytes.append(field) }
                        events.append(bytes); fields.removeAll(); fieldBytes = 0
                    }
                } else if line.starts(with:Data("data:".utf8)) {
                    var field = Data(line.dropFirst(5))
                    if field.first == 32 { field.removeFirst() }
                    guard fields.count < 8192, field.count+1 <= BoundedProviderStream.maxChunkBytes-fieldBytes else { throw ProviderError.invalidResponse }
                    fields.append(field); fieldBytes += field.count+1
                }
            }
            return events
        }
    }

    struct ToolBuffer {
        var id = ""
        var name = ""
        var args = ""
        var bytes = 0
        mutating func add(_ value:[String:Any]) throws {
            if let fragment = value["id"] as? String {
                if id.isEmpty { id = fragment }
                else if id != fragment { throw ProviderError.invalidResponse }
            }
            let function = value["function"] as? [String:Any] ?? [:]
            if let name = function["name"] as? String { self.name += name }
            if let args = function["arguments"] as? String {
                guard args.utf8.count <= 2*1024*1024-bytes else { throw ProviderError.invalidResponse }
                bytes += args.utf8.count; self.args += args
            }
            guard id.utf8.count <= 1024,name.utf8.count <= 1024 else { throw ProviderError.invalidResponse }
        }
    }
}

extension MessagesTranslation {
    static func stream(_ source:AsyncThrowingStream<Data,Error>,model:String) -> AsyncThrowingStream<Data,Error> {
        AsyncThrowingStream(bufferingPolicy:.bufferingOldest(BoundedProviderStream.capacity)) { continuation in
            let task = Task {
                var decoder = SSEDecoder()
                var started = false
                var textOpen = false
                var tools:[Int:ToolBuffer] = [:]
                var counts:[String:Int] = [:]
                var finish:String?
                var done = false
                var bufferedBytes = 0
                let id = "msg_"+UUID().uuidString
                func emit(_ kind:String,_ fields:[String:Any] = [:]) throws {
                    var object = fields
                    object["type"] = kind
                    let data = try JSONSerialization.data(withJSONObject:object)
                    try BoundedProviderStream.yield(Data(("event: "+kind+"\ndata: ").utf8)+data+Data("\n\n".utf8),to:continuation)
                }
                func start() throws {
                    if started { return }
                    try emit("message_start",["message":["id":id,"type":"message","role":"assistant","model":model,
                        "content":[],"stop_reason":NSNull(),"stop_sequence":NSNull(),"usage":counts]])
                    started = true
                }
                do {
                    outer: for try await chunk in source {
                        try Task.checkCancellation()
                        for event in try decoder.append(chunk) {
                            if event == Data("[DONE]".utf8) { done = true; break outer }
                            guard let obj = try JSONSerialization.jsonObject(with:event) as? [String:Any],
                                  obj["error"] == nil, let choices = obj["choices"] as? [[String:Any]],
                                  choices.count <= 1 else { throw ProviderError.invalidResponse }
                            counts.merge(usage(obj),uniquingKeysWith:{_,new in new})
                            guard let choice = choices.first else { continue }
                            guard choice["index"] as? Int ?? 0 == 0, let delta = choice["delta"] as? [String:Any] else { throw ProviderError.invalidResponse }
                            if let value = delta["content"] as? String,!value.isEmpty {
                                try start()
                                if !textOpen {
                                    try emit("content_block_start",["index":0,"content_block":["type":"text","text":""]])
                                    textOpen = true
                                }
                                try emit("content_block_delta",["index":0,"delta":["type":"text_delta","text":value]])
                            }
                            for call in delta["tool_calls"] as? [[String:Any]] ?? [] {
                                guard let index = call["index"] as? Int, (0..<128).contains(index) else { throw ProviderError.invalidResponse }
                                let n = (call["function"] as? [String:Any])?["arguments"] as? String ?? ""
                                guard n.utf8.count <= 4*1024*1024-bufferedBytes else { throw ProviderError.invalidResponse }
                                bufferedBytes += n.utf8.count
                                var buffer = tools[index] ?? ToolBuffer()
                                try buffer.add(call)
                                tools[index] = buffer
                            }
                            if let reason = choice["finish_reason"] as? String {
                                guard finish == nil else { throw ProviderError.invalidResponse }
                                finish = try stopReason(reason)
                            }
                        }
                    }
                    guard done,let finish, textOpen || !tools.isEmpty else { throw ProviderError.invalidResponse }
                    guard (finish == "tool_use") == !tools.isEmpty else { throw ProviderError.invalidResponse }
                    var ids = Set<String>()
                    for tool in tools.values {
                        guard !tool.id.isEmpty,ids.insert(tool.id).inserted,!tool.name.isEmpty,
                              (try? JSONSerialization.jsonObject(with:Data(tool.args.utf8))) is [String:Any] else { throw ProviderError.invalidResponse }
                    }
                    try start()
                    if textOpen { try emit("content_block_stop",["index":0]) }
                    for (offset,key) in tools.keys.sorted().enumerated() {
                        let tool = tools[key]!
                        let index = offset+(textOpen ? 1 : 0)
                        try emit("content_block_start",["index":index,"content_block":["type":"tool_use","id":tool.id,"name":tool.name,"input":[:]]])
                        try emit("content_block_delta",["index":index,"delta":["type":"input_json_delta","partial_json":tool.args]])
                        try emit("content_block_stop",["index":index])
                    }
                    try emit("message_delta",["delta":["stop_reason":finish,"stop_sequence":NSNull()],"usage":counts])
                    try emit("message_stop")
                    continuation.finish()
                } catch { continuation.finish(throwing:error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
