import Foundation

/// A logical workspace route is distinct from the physical execution node.
/// This enrollment maps the existing InfiniteBoard Codespace adapter on MSI.
enum AgentWorkspaceRouting {
    static let enrolledRelays:[MiataAgentWorkspaceBinding]=[
        .init(node:"codespace-infiniteboard-qv445vx5jx9g2xq5",context:"infiniteboard-benchmark",relayNode:"msi-raider",auditNode:"msi-raider")
    ]
    static func candidates(_ snapshot:NodeSnapshot,now:Date=Date())->[MiataAgentWorkspaceBinding] {
        let prefix="agent.miata."
        let contexts=Set(snapshot.nodes.values.flatMap(\.capabilities).filter{$0.hasPrefix(prefix) && !$0.hasSuffix("-audit")}.map{String($0.dropFirst(prefix.count))})
        return contexts.sorted().compactMap { context in
            let nodes=snapshot.nodes.values.filter{$0.capabilities.contains(prefix+context)}.map(\.id)
            guard let selected=NodeScheduler.select(snapshot:snapshot,operation:prefix+context,requirements:.init(eligibleNodes:nodes),now:now) else {return nil}
            if let relay=enrolledRelays.first(where:{$0.context==context && $0.dispatchNode==selected}) {
                guard let audit=relay.auditNode,NodeScheduler.select(snapshot:snapshot,operation:prefix+relay.auditContext,requirements:.init(eligibleNodes:[audit]),now:now)==audit else {return nil}
                return relay
            }
            let auditors=snapshot.nodes.values.filter{$0.id != selected && $0.capabilities.contains(prefix+context+"-audit")}.map(\.id)
            let audit=NodeScheduler.select(snapshot:snapshot,operation:prefix+context+"-audit",requirements:.init(eligibleNodes:auditors),now:now)
            let binding=MiataAgentWorkspaceBinding(node:selected,context:context,auditNode:audit)
            return binding.validRoute && selected != "native-cloud" ? binding:nil
        }
    }
    static func initial(goal:String,candidates:[MiataAgentWorkspaceBinding])->MiataAgentWorkspaceBinding? {
        let words=Set(goal.lowercased().split(whereSeparator:{!$0.isLetter && !$0.isNumber}).map(String.init))
        let matches=candidates.filter{ route in
            let name=route.context.lowercased().split(separator:"-").first.map(String.init) ?? ""
            return name.count>=4 && words.contains(name)
        }
        return matches.count==1 ? matches.first:nil
    }
}
struct AgentWorkspaceArchive:Codable,Sendable,Equatable {
    let binding:MiataAgentWorkspaceBinding
    let operationEnd:Int
    let tests:[String:String]
    let commits:[String:String]
}
