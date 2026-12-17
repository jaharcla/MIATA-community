import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Long-lived, stateless HTTP pools. Authorization is supplied by each individual
/// request; ambient cookies, credential storage and redirects are not permitted.
public enum ProviderHTTPTransport {
    public static let inference = make(connections:4,requestTimeout:60,resourceTimeout:180)
    public static let account = make(connections:2,requestTimeout:30,resourceTimeout:60)
    public static let diagnostics = make(connections:2,requestTimeout:30,resourceTimeout:90)

    public static func configuration(connections:Int,requestTimeout:TimeInterval,resourceTimeout:TimeInterval) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = connections
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        return config
    }

    private static func make(connections:Int,requestTimeout:TimeInterval,resourceTimeout:TimeInterval) -> URLSession {
        URLSession(configuration:configuration(connections:connections,requestTimeout:requestTimeout,resourceTimeout:resourceTimeout),
                   delegate:NoRedirect(),delegateQueue:nil)
    }

    private final class NoRedirect:NSObject,URLSessionTaskDelegate,@unchecked Sendable {
        func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
                        newRequest request:URLRequest,completionHandler:@escaping (URLRequest?)->Void) {
            completionHandler(nil)
        }
    }
}
