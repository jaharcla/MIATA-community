import Foundation

/// Stable, credential-free error codes. Never persist raw provider replies.
/// Only trusted local pre-dispatch checks may emit this type. Never decode from model or node output.
struct AgentPreflightRejection:Error,Sendable {
    let code:String
    init(_ code:String) {self.code=code}
}
struct AgentStepFailure: Error, Sendable {
    let code: String
    init(_ code: String) { self.code=code }
    static func safeCode(_ error: Error) -> String {
        if let e=error as? Self {return e.code}
        if let e=error as? AgentPreflightRejection {return e.code}
        if let e=error as? MiataAgentRuntime.Failure {
            switch e {
            case .invalid:return "invalid-agent-action"
            case .busy:return "agent-capacity-unavailable"
            case .missing:return "checkpoint-missing"
            case .corrupt:return "checkpoint-corrupt"
            case .budget:return "agent-budget-exhausted"
            case .interrupted:return "agent-interrupted"
            }
        }
        if error is CancellationError {return "cancelled"}
        if error is DecodingError {return "invalid-decision-schema"}
        return "execution-failed"
    }
}

enum AgentDecisionDecoder {
    private static let workerKinds:Set<String>=["complete","progress","swarm","problem","tool","remember","recall","program","graph","switch_workspace"]
    static func decode(_ data:Data,review:Bool,allowedTools:[String]) throws -> MiataAgentDecision {
        guard data.count<=1048576,
              let envelope=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
              let choice=(envelope["choices"] as? [[String:Any]])?.first,
              let message=choice["message"] as? [String:Any] else {throw AgentStepFailure("invalid-model-envelope")}
        if choice["finish_reason"] as? String == "length" {throw AgentStepFailure("model-output-truncated")}
        let content:String
        if let text=message["content"] as? String {content=text}
        else if let parts=message["content"] as? [[String:Any]] {
            content=parts.filter{($0["type"] as? String)=="text"}.compactMap{$0["text"] as? String}.joined(separator:"\n")
        } else {throw AgentStepFailure("model-content-missing")}
        var text=content.trimmingCharacters(in:.whitespacesAndNewlines)
        // Some reasoning models prepend a single explicit thinking block.
        if text.hasPrefix("<think>"),let end=text.range(of:"</think>") {
            text=String(text[end.upperBound...]).trimmingCharacters(in:.whitespacesAndNewlines)
        }
        if text.hasPrefix("```") {
            let lines=text.components(separatedBy:.newlines)
            guard lines.count>=3,["```","```json"].contains(lines[0].trimmingCharacters(in:.whitespaces).lowercased()),
                  lines.last?.trimmingCharacters(in:.whitespaces)=="```" else {throw AgentStepFailure("invalid-decision-fence")}
            text=lines.dropFirst().dropLast().joined(separator:"\n")
        }
        guard !text.isEmpty else {throw AgentStepFailure("model-content-empty")}
        guard text.utf8.count<=32768,
              var object=(try? JSONSerialization.jsonObject(with:Data(text.utf8))) as? [String:Any],
              let rawKind=object["kind"] as? String else {throw AgentStepFailure("invalid-decision-json")}
        var kind=rawKind.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        if kind=="batch" && !review {
            guard let calls=object["calls"] as? [[String:Any]], !calls.isEmpty, calls.count<=32,
                  object["program"]==nil, object["instructions"]==nil else {throw AgentStepFailure("invalid-batch")}
            object["program"]=[["op":"batch","calls":calls]]
            kind="program"
        }
        guard (review ? Set(["accept","reject"]):workerKinds).contains(kind) else {throw AgentStepFailure("invalid-decision-kind")}
        object["kind"]=kind
        if kind=="tool" {
            guard let name=object["tool"] as? String,allowedTools.contains(name) else {throw AgentStepFailure("tool-not-approved")}
            if let args=object["arguments"] as? [String:Any] {
                object["arguments"]=String(decoding:try JSONSerialization.data(withJSONObject:args,options:[.sortedKeys]),as:UTF8.self)
            }
            guard let args=object["arguments"] as? String,args.utf8.count<=8192,
                  (try? JSONSerialization.jsonObject(with:Data(args.utf8))) is [String:Any] else {throw AgentStepFailure("invalid-tool-arguments")}
            if object["message"]==nil || object["message"] is NSNull {object["message"]="Call approved tool"}
        }
        if kind=="graph" {
            guard var nodes=object["graph"] as? [[String:Any]],!nodes.isEmpty,nodes.count<=64 else {throw AgentStepFailure("invalid-operation-graph")}
            for i in nodes.indices {
                if let args=nodes[i]["arguments"] as? [String:Any] {
                    nodes[i]["arguments"]=String(decoding:try JSONSerialization.data(withJSONObject:args,options:[.sortedKeys]),as:UTF8.self)
                }
            }
            object["graph"]=nodes
        }
        if kind=="program" {
            var raw:Any?=object["program"] ?? object["instructions"]
            if let string=raw as? String,string.utf8.count<=32768 {raw=try? JSONSerialization.jsonObject(with:Data(string.utf8))}
            if let wrapper=raw as? [String:Any] {raw=wrapper["instructions"] ?? wrapper["steps"] ?? (wrapper["op"] is String ? [wrapper]:nil)}
            guard var instructions=raw as? [[String:Any]],!instructions.isEmpty,
                  instructions.count<=AgentContextProgram.instructionLimit else {throw AgentStepFailure("invalid-program")}
            for i in instructions.indices {
                if let op=instructions[i]["op"] as? String {instructions[i]["op"]=op.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()}
                guard let op=instructions[i]["op"] as? String,
                      ["set","cas","get","copy","concat","list","recipes","search","event","if_equal","tool","batch"].contains(op) else {throw AgentStepFailure("invalid-program-operation")}
                if op=="tool" {
                    guard let name=instructions[i]["tool"] as? String,allowedTools.contains(name) else {throw AgentStepFailure("program-tool-not-approved")}
                    if instructions[i]["key"]==nil {instructions[i]["key"]="results/step-"+String(i+1)}
                }
                if let args=instructions[i]["arguments"] as? [String:Any] {
                    instructions[i]["arguments"]=String(decoding:try JSONSerialization.data(withJSONObject:args,options:[.sortedKeys]),as:UTF8.self)
                }
                if op=="batch" {
                    guard var calls=instructions[i]["calls"] as? [[String:Any]], !calls.isEmpty, calls.count<=32 else {throw AgentStepFailure("invalid-batch")}
                    for j in calls.indices {
                        let staticArgs=(calls[j]["arguments"] as? [String:Any]) ?? ((calls[j]["arguments"] as? String).flatMap{(try? JSONSerialization.jsonObject(with:Data($0.utf8))) as? [String:Any]})
                        guard let name=calls[j]["tool"] as? String,allowedTools.contains(name),
                              AgentExecutionControl.batchSafe(name,arguments:staticArgs),
                              name != "agent_mcp_call" || calls[j]["source"]==nil else {throw AgentStepFailure("batch-tool-not-approved")}
                        if calls[j]["key"]==nil {calls[j]["key"]="results/step-"+String(i+1)+"-call-"+String(j+1)}
                        if let args=calls[j]["arguments"] as? [String:Any] {
                            calls[j]["arguments"]=String(decoding:try JSONSerialization.data(withJSONObject:args,options:[.sortedKeys]),as:UTF8.self)
                        }
                    }
                    instructions[i]["calls"]=calls
                } else if instructions[i]["calls"] != nil {
                    throw AgentStepFailure("invalid-batch")
                }
            }
            object["program"]=instructions
        }
        guard let explanation=object["message"] as? String,!explanation.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
            throw AgentStepFailure("decision-message-missing")
        }
        do {return try JSONDecoder().decode(MiataAgentDecision.self,from:JSONSerialization.data(withJSONObject:object))}
        catch {throw AgentStepFailure("invalid-decision-schema")}
    }
}
