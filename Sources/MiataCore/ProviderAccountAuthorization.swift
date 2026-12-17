import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MiataProvider

public struct RecoveryAccount: Identifiable {
    public let id: String
    public let name: String
    public let host: String
    public let kind: String
}
public enum RecoveryError: Error {
    case rejected, pending, slowDown, expired, invalid, unverified
    public var message: String {
        switch self {
        case .pending: return "Complete browser approval, then check again."
        case .slowDown: return "Wait before checking again."
        case .expired: return "Authorization expired. Start again."
        case .unverified: return "Credential not verified. Existing account preserved."
        default: return "Authorization failed. Existing account preserved."
        }
    }
}
private final class RecoveryNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
public struct RecoveryChallenge {
    public let url: URL
    public let code: String
    public let expires: Date
    public let interval: TimeInterval
    fileprivate let device: String
    fileprivate let client: String
    fileprivate let secret: String?
}
public enum AccountAuthorization {
    static let aws = "https://oidc.us-east-1.amazonaws.com"
    static func post(_ endpoint: String, _ body: [String:Any]) async throws -> [String:Any] {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        let session = URLSession(configuration:config, delegate:RecoveryNoRedirect(), delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url:URL(string:endpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject:body)
        let (data,response) = try await session.data(for:request)
        guard let http = response as? HTTPURLResponse, let obj = try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw RecoveryError.invalid }
        switch obj["error"] as? String ?? "" {
        case "authorization_pending": throw RecoveryError.pending
        case "slow_down": throw RecoveryError.slowDown
        case "expired_token", "expired_device_code": throw RecoveryError.expired
        case "": guard (200..<300).contains(http.statusCode) else { throw RecoveryError.rejected }
        default: throw RecoveryError.rejected
        }
        return obj
    }
    static func allowedURL(_ raw: String, aws: Bool) -> URL? {
        guard let u = URL(string:raw), u.scheme == "https", u.user == nil, u.password == nil, u.port == nil || u.port == 443, let h = u.host?.lowercased() else { return nil }
        return (aws ? (h.hasSuffix(".awsapps.com") || h.hasSuffix(".amazonaws.com") || h.hasSuffix(".aws.amazon.com")) : h == "github.com") ? u : nil
    }
    static func challenge(_ o: [String:Any], client: String, secret: String?) throws -> RecoveryChallenge {
        guard let raw = o["verificationUriComplete"] as? String ?? o["verificationUri"] as? String ?? o["verification_uri"] as? String,
              let url = allowedURL(raw,aws:secret != nil),
              let code = o["userCode"] as? String ?? o["user_code"] as? String,
              let device = o["deviceCode"] as? String ?? o["device_code"] as? String,
              let ttl = (o["expiresIn"] as? NSNumber ?? o["expires_in"] as? NSNumber)?.doubleValue, ttl > 0, ttl <= 3600 else { throw RecoveryError.invalid }
        let interval = (o["interval"] as? NSNumber)?.doubleValue ?? 5
        guard interval.isFinite, interval > 0 else { throw RecoveryError.invalid }
        return RecoveryChallenge(url:url,code:code,expires:Date().addingTimeInterval(ttl),interval:max(5,interval),device:device,client:client,secret:secret)
    }
    public static func beginKiro() async throws -> RecoveryChallenge {
        let o = try await post(aws+"/client/register",["clientName":"MIATA","clientType":"public","scopes":["codewhisperer:conversations","codewhisperer:completions"],"grantTypes":["urn:ietf:params:oauth:grant-type:device_code","refresh_token"]])
        guard let id = o["clientId"] as? String, let secret = o["clientSecret"] as? String else { throw RecoveryError.invalid }
        let d = try await post(aws+"/device_authorization",["clientId":id,"clientSecret":secret,"startUrl":"https://view.awsapps.com/start"])
        return try challenge(d,client:id,secret:secret)
    }
    public static func beginGitHub(client: String) async throws -> RecoveryChallenge {
        guard !client.isEmpty, client.count <= 200 else { throw RecoveryError.invalid }
        let o = try await post("https://github.com/login/device/code",["client_id":client])
        return try challenge(o,client:client,secret:nil)
    }
    public static func finishKiro(_ c: RecoveryChallenge) async throws -> KiroCredential {
        guard Date() < c.expires, let secret = c.secret else { throw RecoveryError.expired }
        let o = try await post(aws+"/token",["clientId":c.client,"clientSecret":secret,"deviceCode":c.device,"grantType":"urn:ietf:params:oauth:grant-type:device_code"])
        guard let access = o["accessToken"] as? String, !access.isEmpty, let refresh = o["refreshToken"] as? String, !refresh.isEmpty, let ttl = (o["expiresIn"] as? NSNumber)?.doubleValue, ttl.isFinite, ttl > 0 else { throw RecoveryError.invalid }
        return KiroCredential(method:.awsOIDC,accessToken:access,refreshToken:refresh,expiresAt:Date().addingTimeInterval(ttl),region:"us-east-1",clientID:c.client,clientSecret:secret,profileARN:KiroCredential.importProfile(stored:o["profileArn"] as? String,authMethod:"builder-id",loginProvider:nil))
    }
    public static func finishGitHub(_ c: RecoveryChallenge) async throws -> String {
        guard Date() < c.expires, c.secret == nil else { throw RecoveryError.expired }
        let o = try await post("https://github.com/login/oauth/access_token",["client_id":c.client,"device_code":c.device,"grant_type":"urn:ietf:params:oauth:grant-type:device_code"])
        guard let token = o["access_token"] as? String, !token.isEmpty else { throw RecoveryError.invalid }
        return token
    }
}

