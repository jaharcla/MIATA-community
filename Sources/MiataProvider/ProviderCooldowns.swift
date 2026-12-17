import Foundation

/// In-memory, per-route cooldowns. Only explicit rate limits and repeated service failures
/// trip this circuit; client errors, cancellation and ambiguous transport failures do not.
actor ProviderCooldowns {
    private struct Entry {
        var failures: Int
        var until: Date?
        var lastFailure: Date
        var generation: UUID
    }
    private var entries: [String:Entry] = [:]
    struct Permit: Sendable {
        let generation: UUID?
    }
    enum Admission {
        case allowed(Permit)
        case blocked(Int)
    }

    func admit(_ route:String, now:Date = Date()) -> Admission {
        guard let entry = entries[route] else { return .allowed(Permit(generation:nil)) }
        if let until = entry.until, until > now {
            return .blocked(max(1,Int(ceil(until.timeIntervalSince(now)))))
        }
        return .allowed(Permit(generation:entry.generation))
    }

    func succeeded(_ route:String, permit:Permit) {
        // An older concurrent request cannot clear a newer rate limit.
        if entries[route]?.generation == permit.generation { entries.removeValue(forKey:route) }
    }

    func failed(_ route:String,error:Error,now:Date = Date()) {
        guard !Task.isCancelled else { return }
        let status: Int
        if case .upstream(let code,_) = error as? ProviderError { status = code }
        else if let copilot = error as? CopilotError {
            switch copilot {
            case .upstream(let code),.stage(_,let code): status = code
            default: return
            }
        } else { return }
        guard [429,502,503,504].contains(status) else { return }
        entries = entries.filter { now.timeIntervalSince($0.value.lastFailure) < 300 }
        let previous = entries[route]
        let failures = min(6,(previous?.failures ?? 0)+1)
        let delay: TimeInterval = status == 429 ? 30 : (failures >= 2 ? min(60,Double(failures)*5) : 0)
        let until = delay > 0 ? now.addingTimeInterval(delay) : nil
        let latest = [previous?.until,until].compactMap{$0}.max()
        entries[route] = Entry(failures:failures,until:latest,lastFailure:now,generation:UUID())
    }
}

public struct ProviderCoolingDown: Error {
    public let retryAfter: Int
    public init(retryAfter:Int) { self.retryAfter = max(1,retryAfter) }
}
