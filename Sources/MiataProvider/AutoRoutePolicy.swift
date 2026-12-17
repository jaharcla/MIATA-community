import Foundation

/// Automatic routing never admits a generic API-key provider based on its name.
/// Native account adapters must be explicitly eligible; Kiro also requires a live cost check.
enum AutoRoutePolicy {
    enum Kind {case copilot,kiro}
    static func rank(_ candidates:[String:Kind],payload:[String:Any],preference:Kind?=nil)->[String] {
        let toolUse=(payload["tools"] as? [Any])?.isEmpty==false
        let messages=payload["messages"] as? [[String:Any]] ?? []
        let hasToolHistory=messages.contains {$0["role"] as? String=="tool"}
        let hasMedia=messages.contains { message in
            (message["content"] as? [[String:Any]])?.contains {
                let type=$0["type"] as? String ?? ""
                return type != "text" && type != "input_text"
            } ?? false
        }
        // Kiro text/tool wire is preferred for agentic coding. Media remains on Copilot.
        let preferKiro=(toolUse || hasToolHistory) && !hasMedia
        return candidates.filter{!hasMedia || $0.value == .copilot}.sorted { a,b in
            let first=hasMedia ? Kind.copilot : (preference ?? (preferKiro ? Kind.kiro:Kind.copilot))
            if a.value != b.value {return a.value==first}
            return a.key<b.key
        }.map(\.key)
    }
    static func preflightRejected(_ error:Error)->Bool {
        guard let error=error as? CopilotError else {return false}
        switch error {
        case .entitlementUnverified,.overageNotDisabled,.quotaUnavailable,.authenticationRequired,.autoRequired:
            return true
        default:return false
        }
    }
}
