import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct MCPOAuthCredential: Codable, Sendable {
    var accessToken: String
    var refreshToken: String
    var clientID: String
    var issuer: String
    var tokenEndpoint: String
    var resource: String
    var expiresAt: Date
    var clientSecret: String? = nil
    static let colabResource = "https://colaboratory.googleapis.com/mcp"
    static let googleIssuer = "https://accounts.google.com"
    static let googleToken = "https://oauth2.googleapis.com/token"
    var isGoogleColab: Bool {
        resource == Self.colabResource && issuer == Self.googleIssuer && tokenEndpoint == Self.googleToken
    }
    var refreshFields: [(String,String)] {
        var fields = [("grant_type","refresh_token"),("refresh_token",refreshToken),("client_id",clientID)]
        if isGoogleColab {
            if let clientSecret, !clientSecret.isEmpty { fields.append(("client_secret",clientSecret)) }
        } else { fields.append(("resource",resource)) }
        return fields
    }

    func valid(for endpoint: String) -> Bool {
        func secure(_ value: String) -> URL? {
            guard let url = URL(string: value), url.scheme == "https",
                  let host = url.host?.lowercased(), MCPRemoteHostPolicy.accepts(host), host.contains("."),
                  host.contains(where: { $0.isLetter }), !host.hasSuffix(".local"),
                  !host.hasSuffix(".localhost"), url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil else { return nil }
            return url
        }
        guard resource == endpoint, secure(resource) != nil,
              let issuerURL = secure(issuer), let tokenURL = secure(tokenEndpoint),
              (isGoogleColab || (issuerURL.host?.lowercased() == tokenURL.host?.lowercased()
                  && (issuerURL.port ?? 443) == (tokenURL.port ?? 443))),
              (clientSecret == nil || isGoogleColab),
              !clientID.isEmpty, !accessToken.isEmpty,
              [clientID, accessToken, refreshToken, clientSecret ?? ""].allSatisfy({
                  $0.utf8.count <= 8192 && !$0.contains(where: { $0.isWhitespace })
              }) else { return false }
        return true
    }

    static func form(_ values: [(String,String)]) -> Data {
        func encode(_ value: String) -> String {
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
            return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        }
        return Data(values.map { encode($0.0) + "=" + encode($0.1) }.joined(separator: "&").utf8)
    }

    func refresh() async throws -> Self {
        guard valid(for: resource), !refreshToken.isEmpty, let url = URL(string: tokenEndpoint) else {
            throw DirectMCP.Failure.authenticationRequired
        }
        let session = URLSession(configuration: .ephemeral, delegate: MCPOAuthNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.form(refreshFields)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count <= 65536, let obj = try JSONSerialization.jsonObject(with: data) as? [String:Any],
              let access = obj["access_token"] as? String,
              let type = obj["token_type"] as? String, type.lowercased() == "bearer",
              let seconds = obj["expires_in"] as? Double, seconds > 0, seconds <= 31_536_000 else {
            throw DirectMCP.Failure.authenticationRequired
        }
        var result = self
        result.accessToken = access
        result.refreshToken = obj["refresh_token"] as? String ?? refreshToken
        result.expiresAt = Date().addingTimeInterval(seconds)
        guard result.valid(for: resource) else { throw DirectMCP.Failure.authenticationRequired }
        return result
    }
}

final class MCPOAuthNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
