import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct GitHubRepoMMCP: MMCPModule {
    static let tool: [String: Any] = ["name": "mmcp_github_repo", "description": "Read public GitHub repository metadata directly from the official GitHub API on MIATA. No laptop process or credentials required.", "inputSchema": ["type": "object", "properties": ["owner": ["type": "string"], "repo": ["type": "string"]], "required": ["owner", "repo"], "additionalProperties": false], "annotations": ["readOnlyHint": true, "destructiveHint": false, "openWorldHint": true]]
    static func endpoint(_ args: [String: Any]) throws -> URL {
        guard args.count == 2, let owner = args["owner"] as? String, let repo = args["repo"] as? String,
              owner.range(of: "^[A-Za-z0-9][A-Za-z0-9-]{0,38}$", options: .regularExpression) != nil,
              repo.range(of: "^[A-Za-z0-9_.-]{1,100}$", options: .regularExpression) != nil,
              repo != ".", repo != ".." else { throw MMCPError.invalidArguments }
        return URL(string: "https://api.github.com/repos")!.appendingPathComponent(owner).appendingPathComponent(repo)
    }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    static func summarize(_ data: Data) throws -> Data {
        guard data.count <= 1_048_576, let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any], let fullName = obj["full_name"] as? String, obj["private"] as? Bool == false else { throw MMCPError.invalidArguments }
        var result: [String: Any] = ["full_name": fullName]
        for key in ["description", "html_url", "language", "stargazers_count", "forks_count", "open_issues_count", "default_branch", "updated_at", "archived"] {
            if let value = obj[key] { result[key] = value }
        }
        return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    }
    static func call(_ arguments: [String: Any]) async throws -> Data {
        var request = URLRequest(url: try endpoint(arguments)); request.timeoutInterval = 12
        request.setValue("MIATA-native-mMCP/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw MMCPError.invalidArguments }
        if http.statusCode != 200 { return try JSONSerialization.data(withJSONObject: ["status": http.statusCode, "error": "GitHub repository unavailable or rate limited"]) }
        return try summarize(data)
    }
}