import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

enum AgentOperationState:String,Codable,Sendable {
    case dispatched,succeeded,failed,uncertain
}
struct AgentOperation:Codable,Sendable,Identifiable {
    let id:UUID
    let worker:UUID
    let tool:String
    let argumentDigest:String
    let goalRevision:Int
    let destination:String
    let startedAt:Date
    let replaySafe:Bool
    var workspaceContext:String?=nil
    var fence:Int?=nil
    var expiresAt:Date?=nil
    var graph:UUID?=nil
    var graphNode:String?=nil
    var state:AgentOperationState = .dispatched
    var finishedAt:Date?
    var resultDigest:String?
    var resultBytes:Int?
    var diagnostic:String?
    var applied=false
}
struct AgentExecutionControl:Codable,Sendable {
    var continuous:Bool?=nil
    var goalRevision=1
    var drainRequested:Bool?=nil
    var sessionState:AgentSessionState?=nil
    let startedAt:Date
    let deadline:Date
    let modelLimit:Int
    let toolLimit:Int
    let concurrencyLimit:Int
    let depthLimit:Int
    var operations:[AgentOperation]=[]
    var graphs:[AgentOperationGraph]?=nil
    var resultBytes=0
    var recoveryCount=0
    var providerAttempts:[AgentProviderAttempt]?=nil
    var reservedTokenUnits:Int?=nil
    var reportedTokens:Int?=nil
    var tokenReservationLimit:Int?=nil
    var providerAttemptLimit:Int?=nil
    var blocker:String?
    init(now:Date=Date(),minutes:Int=120,modelLimit:Int=3072,toolLimit:Int=4096,concurrencyLimit:Int=8,depthLimit:Int=3) {
        startedAt=now;deadline=now.addingTimeInterval(Double(minutes*60))
        self.modelLimit=modelLimit;self.toolLimit=toolLimit;self.concurrencyLimit=concurrencyLimit;self.depthLimit=depthLimit
    }
    var pending:Bool {operations.contains{$0.state == .dispatched}}
    var uncertain:Bool {operations.contains{$0.state == .uncertain}}
    var unsettled:Bool {operations.contains{$0.state == .succeeded && !$0.replaySafe && !$0.applied}}
    var quiescent:Bool {!pending && !uncertain && !unsettled}
    var inFlight:Int {operations.filter{$0.state == .dispatched}.count}
    static func hash(_ text:String)->String {SHA256.hash(data:Data(text.utf8)).map{String(format:"%02x",$0)}.joined()}
    static func workspaceReadOnly(_ name:String)->Bool {
        ["workspace_read","workspace_list","workspace_search","workspace_diff","workspace_icm"].contains(name)
    }
    static func batchSafe(_ name:String,arguments:[String:Any]?=nil)->Bool {
        if name=="agent_mcp_call" {return arguments.map(AgentCapabilityPolicy.knownRead) ?? false}
        return replaySafe(name) || workspaceReadOnly(name)
    }
    static func batchSafe(_ name:String,encodedArguments:String)->Bool {
        let args=(try? JSONSerialization.jsonObject(with:Data(encodedArguments.utf8))) as? [String:Any]
        return batchSafe(name,arguments:args)
    }
    static func replaySafe(_ name:String)->Bool {
        AgentCapabilityPolicy.readOnly.contains(name) || ["mmcp_sha256","mmcp_json_inspect","mmcp_text_stats","agent_skill_list","agent_skill_read","agent_workspace_route_check"].contains(name)
    }
    mutating func restore() {
        for i in operations.indices {
            if operations[i].state == .dispatched {
                operations[i].state = operations[i].replaySafe ? .failed:.uncertain
                operations[i].diagnostic="interrupted-dispatch"
            } else if operations[i].state == .succeeded && !operations[i].replaySafe && !operations[i].applied {
                operations[i].diagnostic="result-known-checkpoint-unconfirmed"
            }
        }
        if var saved=graphs {
            for i in saved.indices {saved[i].restore()}
            graphs=saved
        }
        if !quiescent {blocker="operation-reconciliation-required"}
    }
    mutating func abandonUnapplied(worker:UUID) {
        for i in operations.indices where operations[i].worker==worker && operations[i].state == .succeeded && !operations[i].replaySafe && !operations[i].applied {
            operations[i].diagnostic="result-known-checkpoint-unconfirmed"
            blocker="operation-reconciliation-required"
        }
    }
    mutating func acknowledge(worker:UUID) {
        for i in operations.indices where operations[i].worker==worker && operations[i].state == .succeeded {operations[i].applied=true}
    }
}

enum AgentSessionState:String,Codable,Sendable {
    case ready,reasoning,executing,verifying,recovering,draining,paused,blocked,completed,cancelled
    static func derive(_ run:MiataAgentRun)->Self {
        switch run.status {
        case "complete":return .completed
        case "cancelled":return .cancelled
        case "blocked":return .blocked
        case "interrupted":return .paused
        default:break
        }
        if run.control?.drainRequested==true {return .draining}
        if run.control?.pending==true {return .executing}
        if run.workers.contains(where:{$0.phase=="running" && $0.verification=="pending"}) {return .verifying}
        if run.workers.contains(where:{$0.phase=="running"}) {return .reasoning}
        if run.workers.contains(where:{$0.mode=="repair" && $0.phase=="ready"}) {return .recovering}
        return .ready
    }
    static func allowsStatus(_ prior:String,_ next:String)->Bool {
        if prior==next {return true}
        switch prior {
        case "running":return ["interrupted","blocked","complete","cancelled"].contains(next)
        case "interrupted":return ["running","blocked","cancelled"].contains(next)
        case "complete":return next=="blocked"
        case "blocked":return next=="interrupted"
        default:return false
        }
    }
}
struct AgentGoalArchive:Codable,Sendable {
    let revision:Int
    let goal:String
    let retiredAt:Date
    let workers:[MiataAgentWorker]
    let variables:[String:String]?
    let evidence:[String:String]?
    let hive:[String:String]
}

struct AgentProviderAttempt:Codable,Sendable {
    let id:UUID
    let worker:UUID
    let route:String
    let goalRevision:Int
    let reservation:Int
    let at:Date
    var reportedTokens:Int?
}

struct AgentExecutionBudget:Codable,Sendable {
    var minutes:Int=120
    var modelCalls:Int=3072
    var toolCalls:Int=4096
    var concurrency:Int=8
    var delegationDepth:Int=3
    var providerAttempts:Int=3072
    var tokenReservationUnits:Int=8_000_000
    var valid:Bool {
        (1...120).contains(minutes) && (1...3072).contains(modelCalls) &&
        (1...4096).contains(toolCalls) && (1...8).contains(concurrency) &&
        (0...3).contains(delegationDepth) && (1...3072).contains(providerAttempts) &&
        (8192...8_000_000).contains(tokenReservationUnits)
    }
    func control()->AgentExecutionControl {
        var c=AgentExecutionControl(minutes:minutes,modelLimit:modelCalls,toolLimit:toolCalls,concurrencyLimit:concurrency,depthLimit:delegationDepth)
        c.providerAttemptLimit=providerAttempts;c.tokenReservationLimit=tokenReservationUnits
        return c
    }
}
