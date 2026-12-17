import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

struct SHA256MMCP: MMCPModule {
    static let tool: [String: Any] = ["name": "mmcp_sha256", "description": "Compute SHA-256 of supplied UTF-8 text locally on MIATA for content integrity checks.", "inputSchema": ["type": "object", "properties": ["text": ["type": "string"]], "required": ["text"], "additionalProperties": false], "annotations": ["readOnlyHint": true, "destructiveHint": false, "openWorldHint": false]]
    static func call(_ arguments: [String: Any]) async throws -> Data {
        guard arguments.count == 1, let raw = arguments["text"] as? String, raw.utf8.count <= 65536 else { throw MMCPError.invalidArguments }
        let digest = SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
        return try JSONSerialization.data(withJSONObject: ["sha256": digest, "utf8Bytes": raw.utf8.count])
    }
}