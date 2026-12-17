import Foundation

struct NativePoolProvision:Codable,Equatable {
    let id:String
    let goal:String
    var route:String?=nil
    let minutes:Int
    let createdAt:Date
    let expiresAt:Date
    var workMinutes:Int?=nil
    var executorProtocol:Int?=nil
    var displayName:String {(executorProtocol==2 ? "miata-v3-":(executorProtocol==1 ? "miata-v2-":"miata-"))+id}
    static func make(id:String,goal:String,minutes:Int,now:Date=Date(),workMinutes:Int?=nil)throws->Self {
        guard UUID(uuidString:id) != nil,NativeAgentSession.validGoal(goal),(1...30).contains(minutes),workMinutes.map({(1...minutes).contains($0)}) ?? true else {throw NativeCodespaces.Failure.invalidResponse}
        return .init(id:id,goal:goal,minutes:minutes,createdAt:now,expiresAt:now.addingTimeInterval(Double(minutes*60)),workMinutes:workMinutes)
    }
    func matching(_ inventory:NativeCodespaceInventory)throws->NativeCodespace? {
        let matches=inventory.spaces.filter {$0.repository==NativeAgentEnrollment.runtimeRepository && $0.displayName==displayName}
        guard matches.count<=1 else {throw NativeCodespaces.Failure.invalidResponse}
        return matches.first
    }
    func lease(_ space:NativeCodespace)throws->NativeCodespaceLease {
        guard space.repository==NativeAgentEnrollment.runtimeRepository,space.displayName==displayName else {throw NativeCodespaces.Failure.invalidResponse}
        var value=try NativeCodespaceLease.make(id:id,name:space.name,repository:space.repository,minutes:minutes,now:createdAt,workMinutes:workMinutes)
        value.startAccepted=true
        try value.observe(space)
        if space.state=="Shutdown" && Date()<expiresAt {value.state="starting"}
        return value
    }
}
