import Foundation

/// Stable client-facing metadata, never raw upstream bodies.
public struct UpstreamFailure {
    public let status: Int
    public let phrase: String
    public let type: String
    public let code: String
    public let mayFallback: Bool

    public static func classify(_ error: Error) -> Self {
        if error is ProviderCoolingDown { return make(429,"provider_cooling_down",false) }
        if error is CancellationError { return make(499,"request_cancelled",false) }
        if let e = error as? ProviderError {
            switch e {
            case .invalidConfiguration: return make(400,"invalid_request",false)
            case .invalidResponse: return make(502,"invalid_upstream_response",false)
            case .upstream(let status,let body):
                let code = body.contains("context_length_exceeded") ? "context_length_exceeded" : nil
                return upstream(status,code)
            }
        }
        if let e = error as? CopilotError {
            switch e {
            case .authenticationRequired: return upstream(401)
            case .invalidConfiguration,.unsupportedModel,.autoRequired: return make(400,"unsupported_request",false)
            case .invalidResponse: return make(502,"invalid_upstream_response",false)
            case .upstream(let status),.stage(_,let status): return upstream(status)
            case .rejected(let code): return make(400,code == "context_length_exceeded" ? code : "upstream_rejected",false)
            case .entitlementUnverified,.overageNotDisabled,.quotaUnavailable:
                return make(403,"quota_or_entitlement_unverified",false)
            }
        }
        if let e = error as? KiroCredentialError {
            switch e {
            case .reauthenticationRequired: return upstream(401)
            case .upstream(let status): return upstream(status)
            case .invalidConfiguration,.invalidResponse: return make(502,"credential_error",false)
            }
        }
        if let e = error as? URLError {
            if e.code == .cancelled { return make(499,"request_cancelled",false) }
            if e.code == .timedOut { return make(504,"upstream_timeout",false) }
        }
        return make(502,"upstream_error",false)
    }

    private static func upstream(_ status:Int,_ code:String? = nil) -> Self {
        let allowed = [400,401,402,403,404,408,409,413,422,429,500,502,503,504]
        let mapped = allowed.contains(status) ? status : 502
        return make(mapped,code ?? (mapped == 429 ? "rate_limit_exceeded" : "upstream_http_error"),
                    [401,403,429,502,503,504].contains(status))
    }

    private static func make(_ status:Int,_ code:String,_ fallback:Bool) -> Self {
        let phrases = [400:"Bad Request",401:"Unauthorized",402:"Payment Required",403:"Forbidden",
            404:"Not Found",408:"Request Timeout",409:"Conflict",413:"Payload Too Large",422:"Unprocessable Entity",
            429:"Too Many Requests",499:"Client Closed Request",500:"Internal Server Error",
            502:"Bad Gateway",503:"Service Unavailable",504:"Gateway Timeout"]
        let type: String
        switch status {
        case 401: type = "authentication_error"
        case 429: type = "rate_limit_error"
        case 400,403,404,409,413,422: type = "invalid_request_error"
        default: type = "server_error"
        }
        return Self(status:status,phrase:phrases[status] ?? "Bad Gateway",type:type,code:code,mayFallback:fallback)
    }
}
