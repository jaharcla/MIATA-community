import Foundation

public struct NativeCodespaceLease: Codable, Equatable, Sendable {
    public let id:String
    public let name:String
    public let repository:String
    public let expiresAt:Date
    public var state:String
    public var observedState:String?
    public var observedAt:Date?
    public var stopAttempted:Bool
    public var startAccepted:Bool
    public var lastStopRequestAt:Date? = nil
    public var workMinutes:Int? = nil
    public var executionStartedAt:Date? = nil
    public var executionExpiresAt:Date? = nil
    public var effectiveDeadline:Date {min(expiresAt,executionExpiresAt ?? expiresAt)}
    mutating func beginExecution(now:Date=Date())->Bool {
        guard startAccepted,observedState=="Available",!stopAttempted,!terminal,now<effectiveDeadline else {return false}
        if executionStartedAt==nil {
            executionStartedAt=now
            if let workMinutes {executionExpiresAt=min(expiresAt,now.addingTimeInterval(Double(workMinutes*60)))}
        }
        return now<effectiveDeadline
    }
    public var terminal:Bool {state=="shutdown-observed"}
    public var needsAttention:Bool {state=="start-unconfirmed" || state=="stop-unconfirmed" || state=="observation-unavailable"}
    public static func make(id:String,name:String,repository:String,minutes:Int,now:Date=Date(),workMinutes:Int?=nil)throws->Self {
        guard UUID(uuidString:id) != nil,NativeCodespaces.validName(name),NativeCodespaces.validRepository(repository),
              (1...30).contains(minutes),workMinutes.map({(1...minutes).contains($0)}) ?? true else {throw NativeCodespaces.Failure.invalidResponse}
        return .init(id:id,name:name,repository:repository,expiresAt:now.addingTimeInterval(Double(minutes*60)),
                     state:"start-requested",observedState:nil,observedAt:nil,stopAttempted:false,startAccepted:false,workMinutes:workMinutes)
    }
    mutating func observe(_ space:NativeCodespace,now:Date=Date())throws {
        guard space.name==name,space.repository==repository else {throw NativeCodespaces.Failure.invalidResponse}
        observedState=space.state;observedAt=now
        if space.state=="Shutdown" {state="shutdown-observed"}
        else if stopAttempted {state="stop-requested"}
        else if space.state=="Available" && startAccepted {state="workspace-available"}
        else if startAccepted {state="starting"}
        else {state="start-unconfirmed"}
    }
    // Retry only shutdown of the exact expired lease. Never start a new machine.
    func shouldRetryStop(now:Date=Date())->Bool {
        guard stopAttempted,!terminal,observedState != "Shutdown" else {return false}
        return lastStopRequestAt.map{now.timeIntervalSince($0)>=60} ?? true
    }
    func shouldStop(now:Date=Date())->Bool {
        startAccepted && !terminal && !stopAttempted && now>=effectiveDeadline
    }
}
