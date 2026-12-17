import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Discovery metadata is untrusted. No package code, hooks or scripts run on discovery.
public enum ExtensionCatalog {
    public enum Failure: Error { case invalid, unavailable, unsupported, ambiguous, alreadyInstalled }
    public struct Item: Codable, Sendable, Identifiable, Equatable {
        public let id: String
        public let name: String
        public let kind: String
        public let source: String
        public let description: String
        public let version: String?
        public let endpoint: String?
        public let transport: String?
        public let auth: String?
        public let url: String?
    }
    public struct SearchResult: Codable, Sendable {
        public let items: [Item]
        public let unavailable: [String]
    }
    public struct Skill: Codable, Sendable, Equatable, Identifiable {
        public let id: String
        public let revision: String
        public let origin: String
        public let files: [String:String]
        public var digest: String {
            let data = (try? JSONEncoder.sorted.encode(files)) ?? Data()
            return SHA256.hash(data: data).map { String(format:"%02x",$0) }.joined()
        }
        public var valid: Bool {
            ExtensionCatalog.safeIdentifier(id) && revision.count == 40 &&
            revision.allSatisfy { $0.isHexDigit } &&
            files.count <= 64 && files["SKILL.md"]?.isEmpty == false &&
            files.keys.allSatisfy(ExtensionCatalog.safePath) &&
            files.values.reduce(0, { $0 + $1.utf8.count }) <= 512_000
        }
    }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 25
        c.httpShouldSetCookies = false
        return URLSession(configuration:c,delegate:NoRedirect(),delegateQueue:nil)
    }()
    static func safeIdentifier(_ value:String) -> Bool {
        value.utf8.count <= 200 && safePath(value) &&
        value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,47,95].contains($0) }
    }
    static func safePath(_ value:String) -> Bool {
        !value.isEmpty && value.utf8.count <= 240 && !value.contains("\\") &&
        value.split(separator:"/",omittingEmptySubsequences:false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." } &&
        !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
    private static func fetch(_ url:URL, max:Int = 4_000_000) async throws -> Data {
        guard url.scheme == "https", ["registry.modelcontextprotocol.io","skills.sh","api.github.com","raw.githubusercontent.com"].contains(url.host ?? "") else { throw Failure.invalid }
        var req = URLRequest(url:url)
        req.setValue("MIATA-ExtensionCatalog/1.0",forHTTPHeaderField:"User-Agent")
        let (data,response) = try await session.data(for:req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, data.count <= max else { throw Failure.unavailable }
        return data
    }
    private static func searchURL(_ base:String,_ query:[URLQueryItem]) throws -> URL {
        guard var c = URLComponents(string:base) else { throw Failure.invalid }
        c.queryItems = query
        guard let url = c.url else { throw Failure.invalid }
        return url
    }
    static func parseRegistry(_ data:Data) throws -> [Item] {
        guard let root = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let records = root["servers"] as? [[String:Any]] else { throw Failure.invalid }
        return records.prefix(40).compactMap { record in
            guard let server = record["server"] as? [String:Any], let name = server["name"] as? String, safeIdentifier(name) else { return nil }
            let official = (record["_meta"] as? [String:Any])?["io.modelcontextprotocol.registry/official"] as? [String:Any]
            if let status = official?["status"] as? String, status != "active" { return nil }
            let remotes = server["remotes"] as? [[String:Any]] ?? []
            let remote = remotes.first { r in
                guard let type = r["type"] as? String, ["streamable-http","sse"].contains(type),
                      let endpoint = r["url"] as? String, !endpoint.contains("{"),
                      (r["headers"] as? [[String:Any]] ?? []).allSatisfy({ ($0["name"] as? String)?.lowercased() == "authorization" }) else { return false }
                return GatewayServer(name:name,endpoint:endpoint,authentication:"optional",enabled:false,quarantined:true,allowedTools:[],transport:type).valid
            }
            let repo = (server["repository"] as? [String:Any])?["url"] as? String
            return Item(id:"mcp:"+name,name:name,kind:"MCP",source:"Official MCP Registry",description:server["description"] as? String ?? "",version:server["version"] as? String,endpoint:remote?["url"] as? String,transport:remote?["type"] as? String,auth:(remote?["headers"] as? [[String:Any]] ?? []).isEmpty ? "optional" : "bearer",url:repo)
        }
    }
    static func parseSkills(_ data:Data) throws -> [Item] {
        guard let root = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let records = (root["skills"] ?? root["data"]) as? [[String:Any]] else { throw Failure.invalid }
        return records.prefix(40).compactMap { r in
            guard let id = r["id"] as? String, safeIdentifier(id), let name = r["name"] as? String else { return nil }
            return Item(id:"skill:"+id,name:name,kind:"Skill",source:"Skills.sh",description:r["source"] as? String ?? "",version:nil,endpoint:nil,transport:nil,auth:nil,url:"https://skills.sh/"+id)
        }
    }
    public static func search(_ query:String) async -> SearchResult {
        let q = String(query.trimmingCharacters(in:.whitespacesAndNewlines).prefix(120))
        guard q.count >= 2 else { return SearchResult(items:[],unavailable:[]) }
        async let mcp: [Item]? = try? parseRegistry(await fetch(searchURL("https://registry.modelcontextprotocol.io/v0.1/servers",[.init(name:"search",value:q),.init(name:"version",value:"latest"),.init(name:"limit",value:"30")])))
        async let skills: [Item]? = try? parseSkills(await fetch(searchURL("https://skills.sh/api/search",[.init(name:"q",value:q),.init(name:"limit",value:"30")])))
        let (m,s) = await (mcp,skills)
        var errors:[String] = []
        if m == nil { errors.append("MCP Registry") }
        if s == nil { errors.append("Skills.sh") }
        return SearchResult(items:(m ?? [])+(s ?? []),unavailable:errors)
    }
    /// Resolve a GitHub skill to an immutable commit, not a mutable branch.
    public static func fetchSkill(_ item:Item) async throws -> Skill {
        guard item.kind == "Skill",item.id.hasPrefix("skill:") else { throw Failure.invalid }
        let id = String(item.id.dropFirst(6))
        let p = id.split(separator:"/").map(String.init)
        guard safeIdentifier(id),p.count == 3 else { throw Failure.unsupported }
        let repo = p[0]+"/"+p[1], slug = p[2]
        let base = "https://api.github.com/repos/"+repo
        guard let metadataURL = URL(string:base),
              let meta = try JSONSerialization.jsonObject(with:await fetch(metadataURL)) as? [String:Any],
              let branch = meta["default_branch"] as? String,
              let branchPath = branch.addingPercentEncoding(withAllowedCharacters:.urlPathAllowed),
              let commitURL = URL(string:base+"/commits/"+branchPath),
              let commit = try JSONSerialization.jsonObject(with:await fetch(commitURL)) as? [String:Any],
              let revision = commit["sha"] as? String, revision.count == 40,revision.allSatisfy({$0.isHexDigit}),
              let treeURL = URL(string:base+"/git/trees/"+revision+"?recursive=1"),
              let tree = try JSONSerialization.jsonObject(with:await fetch(treeURL)) as? [String:Any],
              tree["truncated"] as? Bool == false, let entries = tree["tree"] as? [[String:Any]] else { throw Failure.unavailable }
        let paths = entries.compactMap { e -> String? in
            guard e["type"] as? String == "blob", e["mode"] as? String == "100644" || e["mode"] as? String == "100755", let path = e["path"] as? String,safePath(path) else { return nil }
            return path
        }
        let candidates = paths.filter { $0 == slug+"/SKILL.md" || $0.hasSuffix("/"+slug+"/SKILL.md") || ($0 == "SKILL.md" && slug == p[1]) }
        guard candidates.count == 1,let entry = candidates.first else { throw Failure.ambiguous }
        let prefix = String(entry.dropLast("SKILL.md".count))
        let files = paths.filter { $0.hasPrefix(prefix) && ["md","txt","json","yaml","yml","toml","py","js","ts","sh","swift"].contains(($0 as NSString).pathExtension.lowercased()) }
        guard files.count <= 64 else { throw Failure.unsupported }
        var contents:[String:String] = [:],total=0
        for path in files.sorted() {
            guard let escaped=path.addingPercentEncoding(withAllowedCharacters:.urlPathAllowed),let url=URL(string:"https://raw.githubusercontent.com/"+repo+"/"+revision+"/"+escaped) else { throw Failure.invalid }
            let data=try await fetch(url,max:128_000)
            total += data.count
            guard total <= 512_000,let value=String(data:data,encoding:.utf8) else { throw Failure.unsupported }
            contents[String(path.dropFirst(prefix.count))]=value
        }
        let skill = Skill(id:id,revision:revision,origin:"https://github.com/"+repo,files:contents)
        guard skill.valid else { throw Failure.invalid }
        return skill
    }
    public static let directories:[(String,String)] = [
        ("Glama MCP directory","https://glama.ai/mcp"),
        ("Composio toolkits","https://composio.dev/toolkits"),
        ("Claude plugin catalogue","https://github.com/anthropics/claude-plugins-official"),
        ("Agent Plugins specification","https://agent-plugins.org/"),
        ("Codex plugins","https://github.com/openai/plugins")
    ]
}
private extension JSONEncoder {
    static var sorted:JSONEncoder { let e=JSONEncoder();e.outputFormatting=[.sortedKeys];return e }
}
