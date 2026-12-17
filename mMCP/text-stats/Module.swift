import Foundation

struct TextStatsMMCP: MMCPModule {
    static let tool: [String: Any] = ["name": "mmcp_text_stats", "description": "Count characters, words and UTF-8 bytes of supplied text entirely on device.", "inputSchema": ["type": "object", "properties": ["text": ["type": "string"]], "required": ["text"], "additionalProperties": false], "annotations": ["readOnlyHint": true, "destructiveHint": false, "openWorldHint": false]]
    static func call(_ arguments: [String: Any]) async throws -> Data {
        guard arguments.count == 1, let text = arguments["text"] as? String, text.utf8.count <= 65536 else { throw MMCPError.invalidArguments }
        return try JSONSerialization.data(withJSONObject: ["characters": text.count, "words": text.split(whereSeparator: { $0.isWhitespace }).count, "utf8Bytes": text.utf8.count])
    }
}