import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public final class SecureTunnelClient: @unchecked Sendable {
    public enum TunnelError: Error { case invalidConfiguration, invalidResponse, rejected(Int) }
    private let id: String
    private let key: String
    private let session: URLSession
    private let instanceID = UUID().uuidString
    public init(id: String, key: String, session: URLSession? = nil) throws {
        guard id.range(of: "^tunnel_(?:[a-z0-9]{4}_)?[a-z0-9]{32}$", options: .regularExpression) != nil,
              !key.isEmpty, key.utf8.count <= 4096, !key.contains(where: { $0.isWhitespace }) else { throw TunnelError.invalidConfiguration }
        self.id = id; self.key = key
        self.session = session ?? URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    private func request(_ suffix: String, method: String = "GET", shard: String? = nil, body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/tunnels/\(id)\(suffix)")!)
        request.httpMethod = method; request.timeoutInterval = 30
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("miata-swift", forHTTPHeaderField: "X-Tunnel-Client-Name")
        request.setValue("0.1.0", forHTTPHeaderField: "X-Tunnel-Client-Version")
        request.setValue(instanceID, forHTTPHeaderField: "X-Tunnel-Client-Instance-Id")
        request.setValue(#"{"version":1,"channels":[{"name":"main","proc_affinity":true}]}"#, forHTTPHeaderField: "X-Tunnel-MCP-Server-Info")
        if let shard { request.setValue(shard, forHTTPHeaderField: "X-Tunnel-Shard-Token") }
        if let body { request.httpBody = body; request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return request
    }
    public func verify() async throws {
        let (_, response) = try await session.data(for: request(""))
        guard let http = response as? HTTPURLResponse else { throw TunnelError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw TunnelError.rejected(http.statusCode) }
    }
    static func timeoutSeconds(_ value: Any?) -> TimeInterval? {
        guard let value = value as? String, value.hasSuffix("s"), let seconds = Double(value.dropLast()), seconds.isFinite, seconds >= 0 else { return nil }
        return seconds
    }
    static func responseEnvelope(_ command: [String: Any], rpcResult: [String: Any]?) -> [String: Any]? {
        guard let requestID = command["request_id"] as? String, !requestID.isEmpty,
              let type = command["command_type"] as? String else { return nil }
        let channel = command["channel"] as? String ?? "main"
        guard channel == "main" else { return nil }
        var envelope: [String: Any] = ["request_id": requestID, "channel": channel]
        switch type {
        case "session_termination": envelope["resp_code"] = 204; envelope["resp_type"] = "session_termination_response"
        case "jsonrpc":
            guard let rpc = command["jsonrpc"] as? [String: Any] else { return nil }
            if rpc["id"] == nil { envelope["resp_code"] = 202; envelope["resp_type"] = "notify_ack" }
            else {
                guard let rpcResult else { return nil }
                envelope["resp_code"] = 200; envelope["resp_type"] = "jsonrpc_response"
                envelope["resp_headers"] = ["Content-Type": ["application/json"]]
                envelope["resp_json"] = rpcResult
            }
        default: return nil
        }
        return envelope
    }
    public func run(server: MiataServer, status: @escaping @Sendable (String) async -> Void) async throws {
        try await verify()
        var pollShard: String?
        var delivered: [String: Data] = [:]
        var order: [String] = []
        while !Task.isCancelled {
            do {
                let (data, raw) = try await session.data(for: request("/poll?limit=1&timeout_ms=15000", shard: pollShard))
                let received = Date()
                guard let http = raw as? HTTPURLResponse else { throw TunnelError.invalidResponse }
                if [401, 403, 404].contains(http.statusCode) { throw TunnelError.rejected(http.statusCode) }
                if http.statusCode == 409 { pollShard = nil; await status("Reconnecting"); try await Task.sleep(nanoseconds: 2_000_000_000); continue }
                guard [200, 204].contains(http.statusCode) else { throw TunnelError.invalidResponse }
                if http.statusCode == 204 {
                    pollShard = http.value(forHTTPHeaderField: "X-Tunnel-Shard-Token") ?? pollShard
                    await status("Connected (polling)"); continue
                }
                guard data.count <= 2_097_152, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], let commands = object["commands"] as? [[String: Any]] else { throw TunnelError.invalidResponse }
                pollShard = http.value(forHTTPHeaderField: "X-Tunnel-Shard-Token") ?? pollShard
                await status("Connected (polling)")
                for command in commands {
                    try Task.checkCancellation()
                    guard let requestID = command["request_id"] as? String, let shard = command["shard_token"] as? String, !shard.isEmpty else { continue }
                    let deadline = Self.timeoutSeconds(command["response_timeout"]).map { received.addingTimeInterval($0) }
                    if let deadline, deadline <= Date() { continue }
                    let responseData: Data
                    if let cached = delivered[requestID] { responseData = cached }
                    else {
                        var result: [String: Any]?
                        if command["command_type"] as? String == "jsonrpc", (command["channel"] as? String ?? "main") == "main", let rpc = command["jsonrpc"] as? [String: Any], rpc["id"] != nil {
                            let rpcData = try JSONSerialization.data(withJSONObject: rpc)
                            let answer = try await server.handleNativeTunnelRPC(rpcData)
                            result = try JSONSerialization.jsonObject(with: answer) as? [String: Any]
                        }
                        guard let envelope = Self.responseEnvelope(command, rpcResult: result) else { continue }
                        responseData = try JSONSerialization.data(withJSONObject: envelope)
                        delivered[requestID] = responseData; order.append(requestID)
                        if order.count > 32 { delivered.removeValue(forKey: order.removeFirst()) }
                    }
                    if let deadline, deadline <= Date() { continue }
                    var outbound = request("/response", method: "POST", shard: shard, body: responseData)
                    if let deadline { outbound.timeoutInterval = max(0.1, min(30, deadline.timeIntervalSinceNow)) }
                    let (_, rawPost) = try await session.data(for: outbound)
                    guard let posted = rawPost as? HTTPURLResponse else { throw TunnelError.invalidResponse }
                    if [401, 403].contains(posted.statusCode) { throw TunnelError.rejected(posted.statusCode) }
                    if posted.statusCode == 200 { pollShard = posted.value(forHTTPHeaderField: "X-Tunnel-Shard-Token") ?? pollShard }
                    else if posted.statusCode != 404 { await status("Response rejected (HTTP \(posted.statusCode))") }
                }
            } catch is CancellationError { break }
            catch let TunnelError.rejected(code) { throw TunnelError.rejected(code) }
            catch { if Task.isCancelled { break }; await status("Reconnecting"); try await Task.sleep(nanoseconds: 3_000_000_000) }
        }
    }
}