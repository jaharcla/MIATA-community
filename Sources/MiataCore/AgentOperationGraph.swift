import Foundation

struct AgentGraphNodeSpec:Codable,Sendable {
    let id:String
    let tool:String
    let key:String
    var after:[String]?=nil
    var arguments:String?=nil
    var source:String?=nil
}
struct AgentGraphNode:Codable,Sendable {
    let spec:AgentGraphNodeSpec
    var attempts=0
    var state="pending"
    var operation:UUID?
    var diagnostic:String?
}
struct AgentOperationGraph:Codable,Sendable {
    let id:UUID
    let worker:UUID
    let goalRevision:Int
    let label:String
    var nodes:[AgentGraphNode]
    var terminal:Bool {nodes.allSatisfy{["succeeded","failed","blocked"].contains($0.state)}}
    var passed:Bool {nodes.allSatisfy{$0.state=="succeeded"}}
    static func build(label:String,specs:[AgentGraphNodeSpec],worker:UUID,run:MiataAgentRun)throws->Self {
        guard !label.isEmpty,label.utf8.count<=64,!specs.isEmpty,specs.count<=64 else {throw AgentStepFailure("invalid-operation-graph")}
        let ids=Set(specs.map{$0.id})
        guard ids.count==specs.count else {throw AgentStepFailure("graph-duplicate-node")}
        var destinations=Set<String>()
        var resolved:[String:String]=[:]
        for spec in specs {
            guard !spec.id.isEmpty,spec.id.utf8.count<=64,run.tools.contains(spec.tool),
                  AgentExecutionControl.replaySafe(spec.tool),
                  (spec.after ?? []).allSatisfy({ids.contains($0) && $0 != spec.id}),
                  spec.arguments==nil || spec.source==nil else {throw AgentStepFailure("graph-tool-or-dependency-denied")}
            let key=try AgentContextProgram.key(spec.key,worker:worker,write:true)
            guard key.hasPrefix(worker.uuidString+"/"),destinations.insert(key).inserted else {throw AgentStepFailure("graph-duplicate-destination")}
            resolved[key]=spec.id
            if let args=spec.arguments {
                guard args.utf8.count<=8192,(try? JSONSerialization.jsonObject(with:Data(args.utf8))) is [String:Any] else {throw AgentStepFailure("invalid-graph-arguments")}
            }
        }
        var visited=Set<String>()
        while visited.count<specs.count {
            let ready=specs.filter{!visited.contains($0.id) && Set($0.after ?? []).isSubset(of:visited)}
            guard !ready.isEmpty else {throw AgentStepFailure("graph-cycle")}
            visited.formUnion(ready.map{$0.id})
        }
        let byID=Dictionary(uniqueKeysWithValues:specs.map{($0.id,$0)})
        for spec in specs {
            if let source=spec.source {
                let key=try AgentContextProgram.key(source,worker:worker)
                if let producer=resolved[key] {
                    var ancestors=Set<String>(),todo=spec.after ?? []
                    while let next=todo.popLast() {
                        if ancestors.insert(next).inserted {todo += byID[next]?.after ?? []}
                    }
                    guard ancestors.contains(producer) else {throw AgentStepFailure("graph-source-dependency-missing")}
                }
            }
        }
        return .init(id:UUID(),worker:worker,goalRevision:run.control?.goalRevision ?? 1,label:label,nodes:specs.map{.init(spec:$0)})
    }
    mutating func restore() {
        for i in nodes.indices where nodes[i].state=="running" {
            nodes[i].state=nodes[i].attempts>=3 ? "failed":"pending"
            nodes[i].diagnostic="interrupted-graph-node"
        }
    }
    mutating func resolveBlocked() {
        for _ in nodes.indices {
            let failed=Set(nodes.filter{["failed","blocked"].contains($0.state)}.map{$0.spec.id})
            for i in nodes.indices where nodes[i].state=="pending" && !(Set(nodes[i].spec.after ?? []).intersection(failed)).isEmpty {
                nodes[i].state="blocked";nodes[i].diagnostic="dependency-failed"
            }
        }
    }
}
