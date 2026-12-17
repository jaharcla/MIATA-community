import Foundation

enum AgentProjectMemory {
    static func summary(_ run:MiataAgentRun)->String {
        var lines=["Historical isolated run "+run.id.uuidString]
        for key in (run.workspaceCommits ?? [:]).keys.sorted().prefix(8) {
            if let commit=run.workspaceCommits?[key],let digest=run.workspaceTests?[key] {
                lines.append("Verified commit "+commit+" test digest "+digest)
            }
        }
        // Notes are explicitly placed in this subtree by the agent. They remain
        // historical model-authored data, never verified facts or live instructions.
        for (key,value) in (run.variables ?? [:]).sorted(by:{$0.key<$1.key}).filter({$0.key.hasPrefix("shared/project/"+(run.workspace?.context ?? "unbound")+"/")}).prefix(8) {
            lines.append("Historical note "+key+": "+String(decoding:value.utf8.prefix(400),as:UTF8.self))
        }
        return String(decoding:lines.joined(separator:"\n").utf8.prefix(2500),as:UTF8.self)
    }
}
