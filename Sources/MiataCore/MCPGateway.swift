import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

struct GatewayServer: Codable, Equatable {
    var name: String
    var endpoint: String
    var authentication: String
    var enabled: Bool
    var quarantined: Bool
    var allowedTools: [String]
    var transport: String? = nil

    var valid: Bool {
        guard !name.isEmpty, name.utf8.count <= 100,
              name.allSatisfy({ $0.isLetter || $0.isNumber || "-_./".contains($0) }),
              let url = URL(string: endpoint), url.scheme == "https",
              let host = url.host?.lowercased(), MCPRemoteHostPolicy.accepts(host), host.contains("."), !host.hasPrefix("."),
              host != "localhost", !host.hasSuffix(".localhost"), !host.hasSuffix(".local"),
              host.contains(where: { $0.isLetter }), !host.contains(":"),
              url.user == nil, url.password == nil, url.fragment == nil, url.query == nil,
              ["optional", "bearer", "oauth"].contains(authentication),
              transport.map({ ["streamable-http", "sse"].contains($0) }) ?? true,
              allowedTools.count <= 500 else { return false }
        return !quarantined || !enabled
    }

    var direct: DirectMCP.Entry { .init(name: name, endpoint: endpoint, authentication: authentication) }
    var callable: Bool { enabled && !quarantined }
}

enum MCPGateway {
    static func defaults() -> [GatewayServer] {
        DirectMCP.entries.map {
            GatewayServer(name: $0.name, endpoint: $0.endpoint, authentication: $0.authentication,
                          enabled: true, quarantined: false,
                          allowedTools: $0.name == "context7" ? ["resolve-library-id", "query-docs"] :
                              $0.name == "hf-mcp-server" ? ["hf_whoami", "hub_repo_details"] : [])
        }
    }

    static func toolName(server: String, tool: String) -> String {
        let bytes = Data((server + "\0" + tool).utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return "remote_" + String(digest.prefix(48))
    }

    static func execute(server: GatewayServer, method: String, params: [String: Any], bearer: String?) async throws -> [String: Any] {
        if server.transport == "sse" {
            guard let endpoint = URL(string: server.endpoint),
                  server.authentication == "optional" || !(bearer?.isEmpty ?? true) else {
                throw DirectMCP.Failure.authenticationRequired
            }
            return try await LegacyMCPTransport.execute(endpoint: endpoint, method: method, params: params, bearer: bearer)
        }
        return try await DirectMCP.execute(server: server.name, method: method, params: params,
                                         bearer: bearer, entryOverride: server.direct)
    }

    static func pages(server: GatewayServer, bearer: String?) async throws -> [[String: Any]] {
        var cursor: String?
        var seen = Set<String>()
        var tools = [[String: Any]]()
        for _ in 0..<100 {
            var params = [String: Any]()
            if let cursor { params["cursor"] = cursor }
            let page = try await execute(server: server, method: "tools/list", params: params, bearer: bearer)
            guard let items = page["tools"] as? [[String: Any]], tools.count + items.count <= 5000 else {
                throw DirectMCP.Failure.invalidResponse
            }
            tools.append(contentsOf: items)
            guard let next = page["nextCursor"] as? String, !next.isEmpty else { return tools }
            guard seen.insert(next).inserted else { throw DirectMCP.Failure.invalidResponse }
            cursor = next
        }
        throw DirectMCP.Failure.invalidResponse
    }

    static func namespaced(server: String, tools: [[String: Any]]) -> [String: (String, [String: Any])] {
        var result = [String: (String, [String: Any])]()
        for tool in tools {
            guard let original = tool["name"] as? String, !original.isEmpty,
                  tool["inputSchema"] is [String: Any] else { continue }
            let name = toolName(server: server, tool: original)
            var descriptor = tool
            descriptor["name"] = name
            descriptor["description"] = "[\(server)/\(original)] " + (tool["description"] as? String ?? "")
            result[name] = (original, descriptor)
        }
        return result
    }
}
