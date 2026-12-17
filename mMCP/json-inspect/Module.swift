import Foundation

struct JSONInspectMMCP: MMCPModule {
    static let tool: [String: Any] = ["name": "mmcp_json_inspect", "description": "Validate and summarize JSON locally on the phone; returns root type, root keys or array length, node count and depth.", "inputSchema": ["type": "object", "properties": ["json": ["type": "string"]], "required": ["json"], "additionalProperties": false], "annotations": ["readOnlyHint": true, "destructiveHint": false, "openWorldHint": false]]
    static func call(_ arguments: [String: Any]) async throws -> Data {
        guard arguments.count == 1, let raw = arguments["json"] as? String, raw.utf8.count <= 65536 else { throw MMCPError.invalidArguments }
        guard let root = try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed]) else { return try JSONSerialization.data(withJSONObject: ["valid": false]) }
        var stack: [(Any,Int)] = [(root,1)], count = 0, depth = 0
        while let (item, level) = stack.popLast() {
            count += 1; depth = max(depth,level)
            if let obj = item as? [String: Any] { stack.append(contentsOf: obj.values.map { ($0,level+1) }) }
            else if let arr = item as? [Any] { stack.append(contentsOf: arr.map { ($0,level+1) }) }
        }
        var result: [String: Any] = ["valid": true, "nodes": count, "depth": depth]
        if let obj = root as? [String: Any] { result["root"] = "object"; result["keys"] = Array(obj.keys.sorted().prefix(100)) }
        else if let arr = root as? [Any] { result["root"] = "array"; result["length"] = arr.count }
        else { result["root"] = "scalar" }
        return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    }
}