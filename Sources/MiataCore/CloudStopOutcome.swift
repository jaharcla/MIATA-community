import Foundation

struct CloudStopOutcome {
    let request:String
    let observation:String
    let observedAt:Date?

    static func inspect(node:String,name:String,repository:String,job:NodeJob?,snapshot:NodeSnapshot)->Self {
        var request="Not submitted"
        if let job {
            request="Worker: "+job.state
            if job.state=="succeeded" {
                let receipt: [String:String]? = job.output.flatMap {
                    guard $0.utf8.count<=8192 else {return nil}
                    return try? JSONDecoder().decode([String:String].self,from:Data($0.utf8))
                }
                if receipt?["state"]=="stop_requested",receipt?["name"]==name,receipt?["repository"]==repository {
                    request="Stop request accepted"
                } else {request="Stop request outcome unverified"}
            } else if ["failed","cancelled","degraded"].contains(job.state) {
                request="Stop request outcome unverified ("+job.state+")"
            }
        }
        guard let finished=job?.finishedAt,
              let inventory=snapshot.jobs.values.filter({
                $0.node==node && $0.operation=="cloud.github.inventory" && $0.createdAt>=finished && $0.state=="succeeded"
              }).max(by:{$0.createdAt<$1.createdAt}),
              let observed=CodespaceInventory.parse(inventory.output),
              let space=observed.spaces.first(where:{$0.name==name && $0.repository==repository}),
              let state=space.state else {
            return Self(request:request,observation:"No newer matching inventory observation",observedAt:nil)
        }
        let label=state.lowercased()=="shutdown" ? "Shutdown observed" : "Reported state: "+state
        return Self(request:request,observation:label,observedAt:inventory.createdAt)
    }
}
