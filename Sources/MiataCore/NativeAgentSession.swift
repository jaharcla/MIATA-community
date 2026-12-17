import Foundation

struct NativeAgentEnrollment:Codable {
    let name:String
    let repository:String
    let token:String
    static let runtimeRepository=ProcessInfo.processInfo.environment["MIATA_RUNTIME_REPOSITORY"] ?? "your-org/miata-cloud-runtime"
    func matches(name:String,repository:String)->Bool {
        self.repository==repository && (self.name==name ||
            (self.name=="*" && repository==Self.runtimeRepository && NativeCodespaces.validName(name)))
    }
}
struct NativeAgentSession:Codable,Equatable {
    let leaseID:String
    let goal:String
    var route:String?=nil
    var workerID:String?
    var phase:String="waiting-worker"
    var heartbeat:Date?
    var waitingWorkerPoll:Date?
    var waitingWorkerID:String?
    var events:Int=0
    var exitCode:Int?
    var inferenceKey:String?
    var requests:Int=0
    var nativeRunID:UUID?=nil
    var executorProtocol:Int?=nil
    var terminal:Bool {["succeeded","failed","interrupted"].contains(phase)}
    static func validGoal(_ goal:String)->Bool {
        !goal.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && goal.utf8.count<=2048
    }
    // Authenticated poll is evidence of connectivity, not authority to execute.
    mutating func observeWaitingPoll(worker:String,now:Date=Date())->Bool {
        guard UUID(uuidString:worker) != nil,phase=="waiting-worker",workerID==nil else {return false}
        waitingWorkerPoll=now
        waitingWorkerID=worker
        return true
    }
    mutating func claimExecutor(worker:String,now:Date=Date())->Bool {
        guard UUID(uuidString:worker) != nil,phase=="waiting-worker",workerID==nil else {return false}
        workerID=worker;phase="running";heartbeat=now;executorProtocol=1
        inferenceKey=nil
        return true
    }
    mutating func claim(worker:String,now:Date=Date())->Bool {
        guard UUID(uuidString:worker) != nil,phase=="waiting-worker",workerID==nil else {return false}
        workerID=worker;phase="claimed";heartbeat=now
        inferenceKey=UUID().uuidString+UUID().uuidString
        return true
    }
    mutating func report(worker:String,phase next:String,events count:Int,exit:Int?,now:Date=Date())->Bool {
        guard workerID==worker,!terminal,count>=events,count<=100000 else {return false}
        guard ["claimed","installing","running"].contains(phase) else {return false}
        switch next {
        case "installing": guard phase=="claimed" || phase=="installing" else {return false}
        case "running": guard phase=="claimed" || phase=="installing" || phase=="running" else {return false}
        case "succeeded": guard phase=="running",exit==0 else {return false}
        case "failed","interrupted": guard let exit,exit != 0,(-255...255).contains(exit) else {return false}
        default:return false
        }
        phase=next;events=count;heartbeat=now;exitCode=exit
        if terminal {inferenceKey=nil}
        return true
    }
    func presentation(now:Date=Date())->[String:Any] {
        let stale=heartbeat.map{now.timeIntervalSince($0)>45} ?? false
        let visiblePhase:String
        if phase=="waiting-worker",let waitingWorkerPoll {
            visiblePhase=now.timeIntervalSince(waitingWorkerPoll)>45 ? "worker-unreachable":"worker-connected-waiting"
        } else {visiblePhase=(!terminal && stale) ? "worker-unreachable":phase}
        var output:[String:Any]=["phase":visiblePhase,"events":events,"requests":requests]
        if let waitingWorkerPoll {output["waitingWorkerPoll"]=waitingWorkerPoll.timeIntervalSince1970}
        if let heartbeat {output["heartbeat"]=heartbeat.timeIntervalSince1970}
        if let nativeRunID {output["nativeRunID"]=nativeRunID.uuidString}
        if let executorProtocol {output["executorProtocol"]=executorProtocol}
        if let exitCode {output["exitCode"]=exitCode}
        return output
    }
    static func equalSecret(_ a:String,_ b:String)->Bool {
        let x=Array(a.utf8),y=Array(b.utf8)
        guard x.count==y.count,x.count<=128 else {return false}
        return zip(x,y).reduce(UInt8(0)){$0 | ($1.0 ^ $1.1)}==0
    }
}
