import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// In-process Streamable HTTP MCP client; no Windows service or subprocess.
public enum DirectMCP {
    public struct Entry: Sendable {
        public let name: String
        public let endpoint: String
        public let authentication: String
    }
    public static let entries: [Entry] = [
        .init(name: "github", endpoint: "https://api.githubcopilot.com/mcp/", authentication: "bearer"),
        .init(name: "context7", endpoint: "https://mcp.context7.com/mcp", authentication: "optional"),
        .init(name: "hf-mcp-server", endpoint: "https://huggingface.co/mcp", authentication: "optional"),
        .init(name: "penpot", endpoint: "https://design.penpot.app/mcp/stream", authentication: "optional"),
        .init(name: "exa", endpoint: "https://mcp.exa.ai/mcp", authentication: "optional"),
        .init(name: "treg", endpoint: "https://treg.to/mcp/", authentication: "bearer"),
        .init(name: "com.figma.mcp/mcp", endpoint: "https://mcp.figma.com/mcp", authentication: "oauth"),
        .init(name: "google-maps", endpoint: "https://mapstools.googleapis.com/mcp", authentication: "bearer"),
        .init(name: "uwaterloo-gitlab", endpoint: "https://git.uwaterloo.ca/api/v4/mcp", authentication: "oauth"),
        .init(name: "colab", endpoint: "https://colaboratory.googleapis.com/mcp", authentication: "bearer"),
        .init(name: "kaggle", endpoint: "https://www.kaggle.com/mcp", authentication: "oauth")
    ]
    public enum Failure: Error { case unknownServer, authenticationRequired, invalidResponse, rejected(Int), rpc(Int), unsupportedVersion }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    static func decode(_ data: Data, contentType: String, id: String) throws -> [String: Any] {
        guard data.count <= 4_194_304 else { throw Failure.invalidResponse }
        var candidates: [Data] = [data]
        if contentType.lowercased().contains("text/event-stream") {
            let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            candidates = text.components(separatedBy: "\n\n").compactMap { event in
                let lines = event.components(separatedBy: "\n").filter { $0.hasPrefix("data:") }
                return lines.isEmpty ? nil : Data(lines.map { String($0.dropFirst(5)).trimmingCharacters(in: .whitespaces) }.joined(separator: "\n").utf8)
            }
        }
        for item in candidates {
            guard let object = try? JSONSerialization.jsonObject(with: item) as? [String: Any], object["jsonrpc"] as? String == "2.0", object["id"] as? String == id else { continue }
            if let error = object["error"] as? [String: Any] { throw Failure.rpc(error["code"] as? Int ?? -32603) }
            if let result = object["result"] as? [String: Any] { return result }
        }
        throw Failure.invalidResponse
    }
    struct ProtocolSession: Sendable {
        let id: String?
        let version: String
        let generation = UUID()
    }

    // No credential strings are used as cache keys. Rotation and endpoint edits isolate sessions.
    static func poolKey(entry: Entry, bearer: String?) -> String {
        let digest = SHA256.hash(data:Data((bearer ?? "").utf8)).map { String(format:"%02x",$0) }.joined()
        return [entry.name,entry.endpoint,entry.authentication,digest].joined(separator:"\n")
    }

    actor SessionPool {
        private struct Cached {
            let value: ProtocolSession
            let expiry: Date
        }
        private var cached: [String:Cached] = [:]
        private var initializing: [String:Task<ProtocolSession,Error>] = [:]
        private let capacity: Int
        private let ttl: TimeInterval
        init(capacity: Int = 32, ttl: TimeInterval = 300) {
            self.capacity = max(1,capacity)
            self.ttl = max(1,ttl)
        }

        func acquire(_ key: String, initialize: @escaping @Sendable () async throws -> ProtocolSession) async throws -> ProtocolSession {
            if let cached = cached[key], cached.expiry > Date() { return cached.value }
            if let pending = initializing[key] { return try await pending.value }
            guard initializing.count < capacity else { throw Failure.rejected(503) }
            cached = cached.filter { $0.value.expiry > Date() }
            let task = Task {
                defer { self.initializing[key] = nil }
                let value = try await initialize()
                if self.cached.count >= self.capacity, let oldest = self.cached.min(by:{ $0.value.expiry < $1.value.expiry })?.key {
                    self.cached.removeValue(forKey:oldest)
                }
                self.cached[key] = Cached(value:value,expiry:Date().addingTimeInterval(self.ttl))
                return value
            }
            initializing[key] = task
            return try await task.value
        }

        func invalidate(_ key: String, generation: UUID) {
            if cached[key]?.value.generation == generation { cached.removeValue(forKey:key) }
        }
    }

    private static let pool = SessionPool()
    private static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration:configuration,delegate:NoRedirect(),delegateQueue:nil)
    }()

    private static func post(endpoint: URL, bearer: String?, session: URLSession, protocolSession: ProtocolSession?,
                             method: String, params: [String:Any], notification: Bool = false) async throws -> ([String:Any],String?) {
        let id = UUID().uuidString
        var rpc: [String:Any] = ["jsonrpc":"2.0","method":method,"params":params]
        if !notification { rpc["id"] = id }
        var request = URLRequest(url:endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        request.setValue("application/json, text/event-stream",forHTTPHeaderField:"Accept")
        if let protocolSession {
            request.setValue(protocolSession.version,forHTTPHeaderField:"MCP-Protocol-Version")
            if let id = protocolSession.id { request.setValue(id,forHTTPHeaderField:"Mcp-Session-Id") }
        }
        if let bearer, !bearer.isEmpty { request.setValue("Bearer "+bearer,forHTTPHeaderField:"Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject:rpc)
        let (data,raw) = try await session.data(for:request)
        guard let response = raw as? HTTPURLResponse else { throw Failure.invalidResponse }
        guard (200..<300).contains(response.statusCode) else { throw Failure.rejected(response.statusCode) }
        guard data.count <= 4_194_304 else { throw Failure.invalidResponse }
        let newID = response.value(forHTTPHeaderField:"Mcp-Session-Id")
        if let newID {
            guard !newID.isEmpty, newID.utf8.count <= 1024, newID.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.invalidResponse }
            if let current = protocolSession?.id, newID != current { throw Failure.invalidResponse }
        }
        return (notification ? [:] : try decode(data,contentType:response.value(forHTTPHeaderField:"Content-Type") ?? "",id:id),newID)
    }

    private static func initialize(endpoint:URL,bearer:String?,session:URLSession) async throws -> ProtocolSession {
        let (result,id) = try await post(endpoint:endpoint,bearer:bearer,session:session,protocolSession:nil,
            method:"initialize",params:["protocolVersion":"2025-03-26","capabilities":[:] as [String:Any],"clientInfo":["name":"miata-native","version":"1.0"]])
        guard let version = result["protocolVersion"] as? String, ["2025-03-26","2025-06-18","2025-11-25"].contains(version) else { throw Failure.unsupportedVersion }
        let initial = ProtocolSession(id:id,version:version)
        let (_,notificationID) = try await post(endpoint:endpoint,bearer:bearer,session:session,protocolSession:initial,
            method:"notifications/initialized",params:[:],notification:true)
        return ProtocolSession(id:notificationID ?? id,version:version)
    }

    public static func execute(server: String, method: String, params: [String: Any], bearer: String? = nil, session suppliedSession: URLSession? = nil, entryOverride: Entry? = nil) async throws -> [String: Any] {
        let selectedPool = suppliedSession == nil ? pool : SessionPool()
        return try await executePooled(server:server,method:method,params:params,bearer:bearer,
            session:suppliedSession ?? sharedSession,entryOverride:entryOverride,pool:selectedPool)
    }

    static func executePooled(server:String,method:String,params:[String:Any],bearer:String?,session:URLSession,
                              entryOverride:Entry?,pool:SessionPool) async throws -> [String:Any] {
        guard let entry = entryOverride ?? entries.first(where:{$0.name == server}), entry.name == server,
              let endpoint = URL(string:entry.endpoint), endpoint.scheme == "https",
              endpoint.user == nil, endpoint.password == nil else { throw Failure.unknownServer }
        guard ["tools/list","tools/call"].contains(method) else { throw Failure.invalidResponse }
        if entry.authentication != "optional" && (bearer?.isEmpty ?? true) { throw Failure.authenticationRequired }
        let key = poolKey(entry:entry,bearer:bearer)
        func acquire() async throws -> ProtocolSession {
            try await pool.acquire(key) { try await initialize(endpoint:endpoint,bearer:bearer,session:session) }
        }
        let lease = try await acquire()
        try Task.checkCancellation()
        do {
            return try await post(endpoint:endpoint,bearer:bearer,session:session,protocolSession:lease,method:method,params:params).0
        } catch Failure.rejected(let status) where status == 404 && lease.id != nil {
            await pool.invalidate(key,generation:lease.generation)
            // A discovery request can safely be retried once. Never replay a tool invocation.
            guard method == "tools/list" else { throw Failure.rejected(status) }
            let refreshed = try await acquire()
            try Task.checkCancellation()
            return try await post(endpoint:endpoint,bearer:bearer,session:session,protocolSession:refreshed,method:method,params:params).0
        }
    }
    static var tools: [[String: Any]] {
        let server: [String: Any] = ["type": "string"]
        return [
            ["name":"miata_retrieve_tools","description":"Search discovered, approved remote tools by name and description. Returns matching schemas; never executes a tool.","inputSchema":["type":"object","properties":["query":["type":"string"],"limit":["type":"integer","minimum":1,"maximum":20]],"required":["query"]]],
            ["name":"miata_remote_refresh", "description":"Discover all pages and publish permitted namespaced tools for one configured server.", "inputSchema":["type":"object", "properties":["server":server], "required":["server"]]],
            ["name":"miata_remote_servers", "description":"List configured direct on-device remote MCP endpoints and authentication requirements. Not a connectivity test.", "inputSchema":["type":"object", "properties": [:] as [String: Any]]],
            ["name":"miata_remote_tools", "description":"Discover tools directly from a remote MCP server using MIATA itself.", "inputSchema":["type":"object", "properties":["server":server, "cursor":["type":"string"]], "required":["server"]]],
            ["name":"miata_remote_call", "description":"Call a user-authorized remote MCP tool directly from MIATA. Discover its schema first.", "inputSchema":["type":"object", "properties":["server":server,"name":["type":"string"],"arguments":["type":"object"]], "required":["server","name","arguments"]]]
        ]
    }
}
