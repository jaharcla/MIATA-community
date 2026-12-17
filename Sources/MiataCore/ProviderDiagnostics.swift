import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MiataProvider

private final class ProbeNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum ProviderDiagnostics {
    static let hosts: [String:String] = [
        "api.kilo.ai":"Kilo", "openrouter.ai":"OpenRouter", "integrate.api.nvidia.com":"NVIDIA",
        "api.cloudflare.com":"Cloudflare", "ai-gateway.vercel.sh":"Vercel",
        "generativelanguage.googleapis.com":"Gemini", "api.anyapi.ai":"AnyAPI",
        "api.freemodel.dev":"FreeModel", "api.freeaiapikey.com":"FreeAI",
        "api.cohere.com":"Cohere", "opencode.ai":"OpenCode Zen"
    ]

    static func endpoint(_ base: URL) -> URL? {
        guard base.scheme == "https", let host = base.host, hosts[host] != nil,
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil else { return nil }
        if host == "api.cloudflare.com" {
            let parts = base.pathComponents
            guard parts.count == 7, parts[1] == "client", parts[2] == "v4", parts[3] == "accounts",
                  parts[5] == "ai", parts[6] == "v1" else { return nil }
            var url = URLComponents(url:base.deletingLastPathComponent().appendingPathComponent("models").appendingPathComponent("search"),
                                    resolvingAgainstBaseURL:false)
            url?.queryItems = [URLQueryItem(name:"task",value:"Text Generation"),URLQueryItem(name:"format",value:"openrouter"),
                               URLQueryItem(name:"per_page",value:"100")]
            return url?.url
        }
        if base.pathComponents.last == "v1" || (host == "api.kilo.ai" && base.path == "/api/gateway") ||
            (host == "generativelanguage.googleapis.com" && base.path == "/v1beta/openai") {
            return base.appendingPathComponent("models")
        }
        return base.appendingPathComponent("v1").appendingPathComponent("models")
    }

    static func probe(_ provider: ProviderDefinition) async -> [String:Any] {
        guard let url = endpoint(provider.baseURL), let host = url.host, let name = hosts[host] else {
            return ["provider":"unreviewed","status":"skipped"]
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 15
        config.httpCookieStorage = nil
        let delegate = ProbeNoRedirect()
        let session = URLSession(configuration:config,delegate:delegate,delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        func status(credential: String?) async -> Int {
            var request = URLRequest(url:url)
            request.httpMethod = "GET"
            request.setValue("application/json",forHTTPHeaderField:"Accept")
            if let credential {
                request.setValue(provider.authentication.value(for:credential),forHTTPHeaderField:provider.authentication.header)
            }
            guard let (_,response) = try? await session.data(for:request),
                  let http = response as? HTTPURLResponse else { return 0 }
            return http.statusCode
        }
        let publicStatus = await status(credential:nil)
        let credentialStatus = await status(credential:provider.credential)
        let invalidStatus = (200..<300).contains(credentialStatus) && ![401,403].contains(publicStatus)
            ? await status(credential:"miata-invalid-credential-control") : 0
        let result = (200..<300).contains(credentialStatus)
            ? (([401,403].contains(publicStatus) || [401,403].contains(invalidStatus)) ? "authenticated" : "catalogue_accessible_auth_unproven")
            : (credentialStatus == 0 ? "network_error" : "http_error")
        return ["provider":name,"status":result,"publicStatus":publicStatus,
                "credentialStatus":credentialStatus,"invalidControlStatus":invalidStatus]
    }
}
