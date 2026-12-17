import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct MCPHTTPClient {
    public enum ClientError: Error {
        case invalidResponse
        case remote(code: Int, message: String)
    }

    private let endpoint: URL
    private let bearerToken: String?
    private let session: URLSession

    public init(endpoint: URL, bearerToken: String? = nil, session: URLSession = .shared) {
        self.endpoint = endpoint
        self.bearerToken = bearerToken
        self.session = session
    }

    public func request(method: String, params: [String: Any]) async throws -> [String: Any] {
        let id = UUID().uuidString
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let bearerToken {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        ])

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["jsonrpc"] as? String == "2.0",
              object["id"] as? String == id else {
            throw ClientError.invalidResponse
        }
        if let error = object["error"] as? [String: Any],
           let code = error["code"] as? Int,
           let message = error["message"] as? String {
            throw ClientError.remote(code: code, message: message)
        }
        guard let result = object["result"] as? [String: Any] else {
            throw ClientError.invalidResponse
        }
        return result
    }

    public func listTools(server: String) async throws -> [String: Any] {
        try await request(method: "tools/list", params: ["server": server])
    }

    public func callTool(server: String, name: String, arguments: [String: Any]) async throws -> [String: Any] {
        try await request(method: "tools/call", params: [
            "server": server,
            "name": name,
            "arguments": arguments
        ])
    }
}
