import Foundation
import FlyingFox

/// In-process tool host. No shell, spawned process, or external MCP bridge is required.
public enum NativeMCP {
    static let tools: [[String: Any]] = [
        ["name": "miata_status", "description": "Report the native MIATA MCP runtime status.", "inputSchema": ["type": "object", "properties": [:] as [String: Any], "additionalProperties": false]],
        ["name": "miata_memory_search", "description": "Search on-device agent memory by text or tag.", "inputSchema": ["type": "object", "properties": ["query": ["type": "string"]], "required": ["query"], "additionalProperties": false]],
        ["name": "miata_memory_write", "description": "Save an explicitly supplied note to on-device agent memory.", "inputSchema": ["type": "object", "properties": ["content": ["type": "string"], "tags": ["type": "array", "items": ["type": "string"]]], "required": ["content"], "additionalProperties": false]]
    ]
    static func handle(id: Any, method: String, params: [String: Any], memory: MemoryStore) async throws -> HTTPResponse {
        func response(_ result: [String: Any]) throws -> HTTPResponse {
            try json(["jsonrpc": "2.0", "id": id, "result": result])
        }
        func failure(_ code: Int, _ message: String) throws -> HTTPResponse {
            try json(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
        }
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? "2025-03-26"
            let version = ["2025-03-26", "2025-06-18", "2025-11-25"].contains(requested) ? requested : "2025-11-25"
            return try response(["protocolVersion": version, "capabilities": ["tools": ["listChanged": false]], "serverInfo": ["name": "miata-native", "version": "1.0"]])
        case "ping": return try response([:])
        case "tools/list": return try response(["tools": tools + GeneratedMMCP.modules.keys.sorted().compactMap { GeneratedMMCP.modules[$0]?.tool }])
        case "tools/call":
            let args = params["arguments"] as? [String: Any] ?? [:]
            let name = params["name"] as? String ?? ""
            let data: Data
            do {
                switch name {
                case "miata_status":
                    data = try JSONSerialization.data(withJSONObject: ["runtime": "native-swift", "externalBridgeRequired": false, "status": "ok"])
                case "miata_memory_search":
                    guard let q = args["query"] as? String, !q.isEmpty, q.utf8.count <= 1024 else { return try failure(-32602, "Expected nonempty query") }
                    let records = try await memory.read().filter { $0.content.localizedCaseInsensitiveContains(q) || $0.tags.contains { $0.localizedCaseInsensitiveContains(q) } }
                    data = try JSONEncoder().encode(Array(records.suffix(20)))
                case "miata_memory_write":
                    guard let content = args["content"] as? String, let tags = (args["tags"] ?? [String]()) as? [String] else { return try failure(-32602, "Expected content and optional tags") }
                    data = try JSONEncoder().encode(try await memory.write(content, tags: tags))
                default:
                    guard let module = GeneratedMMCP.modules[name] else { return try failure(-32602, "Unknown native tool") }
                    data = try await module.call(args)
                }
            } catch {
                return try response(["isError": true, "content": [["type": "text", "text": "Native tool failed validation or storage"]]])
            }
            return try response(["isError": false, "content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]]])
        default: return try failure(-32601, "Method not found")
        }
    }
    private static func json(_ payload: [String: Any]) throws -> HTTPResponse {
        HTTPResponse(statusCode: .ok, headers: [.contentType: "application/json"], body: try JSONSerialization.data(withJSONObject: payload))
    }
}