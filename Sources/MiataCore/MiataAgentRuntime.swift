import Foundation

/// Durable, bounded native agent scheduler. No external agent process is required.
struct MiataAgentTaskSpec: Codable, Sendable {
    let key: String
    let objective: String
    var after: [String]? = nil
}
struct MiataAgentFact: Codable, Sendable {
    let sequence: Int
    let worker: UUID
    let kind: String
    let value: String
}
struct MiataAgentDecision: Codable, Sendable {
    let kind: String
    let message: String
    var tasks: [String]? = nil
    var tool: String? = nil
    var arguments: String? = nil
    var plan: [MiataAgentTaskSpec]? = nil
    var key: String? = nil
    var program: [AgentProgramInstruction]? = nil
    var graph:[AgentGraphNodeSpec]?=nil
}
struct MiataAgentWorker: Codable, Sendable {
    let id: UUID
    let parent: UUID?
    let objective: String
    var mode = "work"
    var phase = "ready"
    var attempts = 0
    var steps = 0
    var notes: [String] = []
    var result: String? = nil
    var joinedChildren: Int? = nil
    var dependencies: [UUID]? = nil
    var taskKey: String? = nil
    var lastFailure: String? = nil
    var verification: String? = nil
    var verificationAttempts: Int? = nil
    var lastAdvisoryStep:Int? = nil
    var icmStage:String? = nil
    var lastProposalDigest:String? = nil
    var repeatedProposalCount:Int? = nil
    var retrievalEvidenceDigest:String? = nil
    var stagnantRetrievalCount:Int? = nil
}
struct MiataAgentRun: Codable, Sendable {
    let id: UUID
    let prompt: String
    var amendedGoal:String?=nil
    var goalHistory:[AgentGoalArchive]?=nil
    var activeGoal:String {amendedGoal ?? prompt}
    let route: String
    let tools: [String]
    var workers: [MiataAgentWorker]
    var hive: [String: String] = [:]
    var status = "running"
    var calls = 0
    var callBudget:Int? = nil
    var control:AgentExecutionControl? = nil
    var programCalls:Int? = nil
    var archiveBytes:Int? = nil
    var workflowSteps:[String]? = nil
    var revision = 0
    var updatedAt = Date()
    var journal: [MiataAgentFact]? = nil
    var variables: [String:String]? = nil
    var verificationRequired: Bool? = nil
    var evidence: [String:String]? = nil
    var workspace: MiataAgentWorkspaceBinding? = nil
    var icmRequired:Bool? = nil
    var workspaceTests: [String:String]? = nil
    var workspaceDirty: [String:Bool]? = nil
    var workspaceCommits: [String:String]? = nil
    var workspaceIntegrated: [String:[String]]? = nil
}
struct MiataAgentWorkspaceBinding: Codable, Sendable {
    let node: String
    let context: String
}
actor MiataAgentRuntime {
    typealias Decide = @Sendable (MiataAgentRun, MiataAgentWorker) async throws -> MiataAgentDecision
    typealias Call = @Sendable (MiataAgentRun, MiataAgentWorker, String, String) async throws -> String
    enum Failure: Error { case invalid, busy, missing, corrupt, budget, interrupted }
    typealias Verify = @Sendable (MiataAgentRun, MiataAgentWorker) async throws -> MiataAgentDecision
    static let workerLimit = 512
    static let parallelLimit = 8
    static let callLimit = 48
    static var logicalCapacity:Int {
        min(workerLimit,max(64,Int(ProcessInfo.processInfo.physicalMemory/(1024*1024*1024))*64))
    }
    static func executionSlots(_ pressure:InferenceAdmission.Pressure)->Int {
        min(parallelLimit,InferenceAdmission.limit(pressure))
    }
    static let retryLimit = 3
    private let directory: URL
    private var runs: [UUID: MiataAgentRun] = [:]
    private var runStore:AgentRunStore?
    private var active: UUID?
    private var task: Task<Void, Never>?
    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("miata-agent-runs", isDirectory: true)
    }
    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }
    private func store()throws->AgentRunStore {
        if let runStore {return runStore}
        let opened=try AgentRunStore(directory:directory)
        runStore=opened
        return opened
    }
    private func save(_ run: MiataAgentRun,receipt:(UUID,Data)?=nil) throws {
        var r = run
        r.revision += 1
        r.updatedAt=Date()
        let state=AgentSessionState.derive(r);r.control?.sessionState=state
        let data=try JSONEncoder().encode(r)
        guard data.count<=16*1024*1024 else {throw Failure.budget}
        try store().commit(r,expected:run.revision==0 ? nil:run.revision,receipt:receipt)
        // JSON and result files are diagnostic exports, never the transactional authority.
        try? data.write(to:file(r.id),options:.atomic)
        if let receipt {
            let url=resultFile(r.id,receipt.0)
            try? FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
            try? receipt.1.write(to:url,options:.atomic)
        }
        if runs.count >= 32, let oldest = runs.values.filter({ $0.id != active && $0.id != r.id }).min(by:{$0.updatedAt < $1.updatedAt}) { runs.removeValue(forKey:oldest.id) }
        runs[r.id] = r
    }
    func snapshot(_ id: UUID) throws -> MiataAgentRun {
        if let r = runs[id] { return r }
        var r:MiataAgentRun
        if let stored=try store().load(id) {r=stored}
        else {
            guard FileManager.default.fileExists(atPath:file(id).path) else {throw Failure.missing}
            let data=try Data(contentsOf:file(id))
            guard data.count<=16*1024*1024 else {throw Failure.corrupt}
            r=try JSONDecoder().decode(MiataAgentRun.self,from:data)
            guard r.id==id else {throw Failure.corrupt}
            // Legacy snapshots are imported for inspection; ambiguous active state never replays.
            if r.status=="running" || r.status=="interrupted" {
                if r.control==nil {r.control=AgentExecutionControl(now:r.updatedAt)}
                r.control?.blocker="legacy-operation-reconciliation-required"
            }
            try store().commit(r,expected:nil)
        }
        // Never silently replay an interrupted model or tool call.
        if r.status == "running" {
            r.status = "interrupted"
            r.control?.restore()
            if r.control==nil {
                r.control=AgentExecutionControl(now:r.updatedAt)
                if !r.tools.isEmpty {r.control?.blocker="legacy-operation-reconciliation-required"}
            }
            for i in r.workers.indices where r.workers[i].phase == "running" { r.workers[i].phase = r.workers[i].verification == "pending" ? "verify" : "ready" }
            try save(r)
            return runs[id]!
        }
        if r.control?.pending==true || r.control?.unsettled==true {
            r.control?.restore()
            if r.status=="complete" {r.status="blocked"}
            try save(r);return runs[id]!
        }
        runs[id] = r
        return r
    }
    func create(prompt: String, route: String, tools: [String], verify: Bool = false, workspace:MiataAgentWorkspaceBinding? = nil, icmRequired:Bool=false,budget:AgentExecutionBudget?=nil) throws -> MiataAgentRun {
        guard active == nil else { throw Failure.busy }
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, prompt.utf8.count <= 8192,
              !route.isEmpty, tools.count <= 24, Set(tools).count == tools.count,
              tools.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }) else { throw Failure.invalid }
        let id = UUID()
        var root = MiataAgentWorker(id: UUID(), parent: nil, objective: prompt)
        guard !icmRequired || (workspace != nil && tools.contains("workspace_icm")) else {throw Failure.invalid}
        if icmRequired {root.icmStage="initial"}
        var run=MiataAgentRun(id:id,prompt:prompt,route:route,tools:tools,workers:[root],verificationRequired:verify,workspace:workspace,icmRequired:icmRequired)
        if let budget {
            guard budget.valid else {throw Failure.invalid}
            run.control=budget.control()
        } else {run.control=AgentExecutionControl()}
        try save(run)
        active = id
        return runs[id]!
    }
    func launch(_ id: UUID, decide: @escaping Decide, call: @escaping Call, verify: Verify? = nil, advisory:Verify? = nil) throws {
        guard active == id, task == nil else { throw Failure.busy }
        task = Task { await self.drive(id, decide: decide, call: call, verify: verify, advisory:advisory) }
    }
    func resume(_ id: UUID, decide: @escaping Decide, call: @escaping Call, verify: Verify? = nil, advisory:Verify? = nil) throws {
        guard active == nil, task == nil else { throw Failure.busy }
        var r = try snapshot(id)
        guard r.status=="interrupted",let control=r.control,control.quiescent,control.blocker==nil,Date()<control.deadline else {throw Failure.invalid}
        r.status="running"
        r.control?.drainRequested=false
        try save(r);active=id
        try launch(id, decide: decide, call: call, verify: verify, advisory:advisory)
    }
    func reconcileWorkspaceReceipt(_ id:UUID,expectedRevision:Int,operation:UUID,output:String)throws->MiataAgentRun {
        guard active==nil,task==nil else {throw Failure.busy}
        var run=try snapshot(id)
        guard run.revision==expectedRevision,["blocked","interrupted"].contains(run.status),
              let workspace=run.workspace,workspace.node != "native-cloud",var c=run.control,
              let i=c.operations.firstIndex(where:{$0.id==operation && $0.goalRevision==c.goalRevision &&
                  ($0.state == .uncertain || ($0.state == .succeeded && !$0.applied))}),
              let w=run.workers.firstIndex(where:{$0.id==c.operations[i].worker}),c.operations[i].destination==workspace.node,
              output.utf8.count<=1048576,let object=(try? JSONSerialization.jsonObject(with:Data(output.utf8))) as? [String:Any] else {throw Failure.invalid}
        let name=c.operations[i].tool
        let worker=c.operations[i].worker.uuidString
        // Require an action-specific receipt; never infer mutation success from an arbitrary string.
        switch name {
        case "workspace_write","workspace_replace":
            guard object["written"] is String,object["digest"] is String else {throw Failure.invalid}
            var dirty=run.workspaceDirty ?? [:];dirty[worker]=true;run.workspaceDirty=dirty
            run.workspaceTests?.removeValue(forKey:worker);run.workspaceCommits?.removeValue(forKey:worker)
        case "workspace_list","workspace_read","workspace_diff","workspace_search","workspace_icm":
            break
        case "workspace_test":
            // Testing can be safely re-run; this receipt is not publication evidence.
            run.workspaceTests?.removeValue(forKey:worker);run.workspaceCommits?.removeValue(forKey:worker)
        case "workspace_sync":
            guard let commits=object["integrated"] as? [String],commits.allSatisfy({$0.count==40}) else {throw Failure.invalid}
            var integrated=run.workspaceIntegrated ?? [:]
            integrated[worker]=Array(Set((integrated[worker] ?? [])+commits)).sorted();run.workspaceIntegrated=integrated
            var dirty=run.workspaceDirty ?? [:];dirty[worker]=true;run.workspaceDirty=dirty
            run.workspaceTests?.removeValue(forKey:worker);run.workspaceCommits?.removeValue(forKey:worker)
        case "workspace_publish":
            guard let commit=object["commit"] as? String,commit.count==40,let digest=object["digest"] as? String,digest.count==64,
                  run.workspaceTests?[worker]==digest else {throw Failure.invalid}
            var commits=run.workspaceCommits ?? [:];commits[worker]=commit;run.workspaceCommits=commits
        default:throw Failure.invalid
        }
        let previous=c.operations[i].state
        let data=Data(output.utf8)
        let digest=AgentExecutionControl.hash(output)
        if previous == .succeeded {
            guard c.operations[i].resultDigest==digest,try store().receipt(run:id,operation:operation)==data else {throw Failure.corrupt}
        } else {
            guard c.resultBytes+data.count<=128*1024*1024 else {throw Failure.budget}
            c.resultBytes+=data.count
        }
        c.operations[i].state = .succeeded;c.operations[i].resultDigest=digest;c.operations[i].resultBytes=data.count
        c.operations[i].finishedAt=Date();c.operations[i].applied=true;c.operations[i].diagnostic="reconciled-authoritative-node-receipt"
        if c.quiescent,c.blocker=="operation-reconciliation-required" {c.blocker=nil}
        run.control=c
        run.workers[w].verification="rejected";run.workers[w].phase="ready"
        if run.icmRequired==true {run.workers[w].icmStage="implementation"}
        run.evidence?.removeValue(forKey:worker);run.hive.removeValue(forKey:worker)
        note("Recovered confirmed node receipt for "+name+". Revalidate the current workspace before completion.",&run.workers[w])
        try journal("operation_reconciled",operation.uuidString+" "+name,worker:c.operations[i].worker,in:&run)
        if c.quiescent,c.blocker==nil,Date()<c.deadline {run.status="interrupted"}
        try save(run,receipt:previous == .succeeded ? nil:(operation,data))
        return runs[id]!
    }
    func requestDrain(_ id:UUID)throws {
        guard active==id,task != nil,var run=runs[id],run.status=="running",run.control != nil else {throw Failure.invalid}
        run.control?.drainRequested=true
        try save(run)
    }
    func amend(_ id:UUID,expectedRevision:Int,newGoal:String)throws->MiataAgentRun {
        guard active==nil,task==nil else {throw Failure.busy}
        var run=try snapshot(id)
        let goal=newGoal.trimmingCharacters(in:.whitespacesAndNewlines)
        guard run.revision==expectedRevision,run.status=="interrupted",let control=run.control,
              control.quiescent,control.blocker==nil,Date()<control.deadline,
              run.calls<min(run.callBudget ?? Self.callLimit,control.modelLimit),
              !goal.isEmpty,goal.utf8.count<=8192,goal != run.activeGoal,
              (run.goalHistory?.count ?? 0)<8,run.workspace==nil else {throw Failure.invalid}
        var history=run.goalHistory ?? []
        history.append(.init(revision:control.goalRevision,goal:run.activeGoal,retiredAt:Date(),
                             workers:run.workers,variables:run.variables,evidence:run.evidence,hive:run.hive))
        run.goalHistory=history
        run.amendedGoal=goal
        run.control?.goalRevision+=1
        run.control?.drainRequested=false
        let root=MiataAgentWorker(id:UUID(),parent:nil,objective:goal)
        run.workers=[root]
        run.variables=nil;run.hive=[:];run.evidence=nil
        try journal("authorized_goal_amendment","Revision "+String(control.goalRevision+1)+": "+goal,worker:root.id,in:&run)
        try save(run)
        return runs[id]!
    }
    func cancel(_ id: UUID) throws {
        var r = try snapshot(id)
        guard r.status == "running" || r.status == "interrupted" else { throw Failure.invalid }
        r.status = "cancelled"
        try save(r)
        if active == id { task?.cancel() }
    }
    func interruptActive() throws {
        guard let id = active, var r = runs[id], r.status == "running" else { return }
        r.status = "interrupted"
        r.control?.restore()
        for i in r.workers.indices where r.workers[i].phase == "running" { r.workers[i].phase = r.workers[i].verification == "pending" ? "verify" : "ready" }
        try save(r)
        task?.cancel()
    }
    private static func clipped(_ text: String, _ limit: Int = 2048) -> String { String(decoding: text.utf8.prefix(limit), as: UTF8.self) }
    private func note(_ text: String, _ worker: inout MiataAgentWorker) {
        worker.notes.append(Self.clipped(text))
        worker.notes = Array(worker.notes.suffix(8))
    }
    private func journal(_ kind:String,_ value:String,worker:UUID,in run:inout MiataAgentRun) throws {
        var facts=run.journal ?? []
        let sequence=(facts.last?.sequence ?? 0)+1
        let fact=MiataAgentFact(sequence:sequence,worker:worker,kind:kind,value:value)
        let size=try JSONEncoder().encode(fact).count
        guard (run.archiveBytes ?? 0)+size<=128*1024*1024 else {throw AgentStepFailure("context-archive-capacity")}
        try AgentContextArchive(directory:directory).write(fact,run:run.id)
        run.archiveBytes=(run.archiveBytes ?? 0)+size
        var steps=run.workflowSteps ?? []
        if ["tool_intent","program_tool_intent","batch_tool_intent","workspace_published","workspace_integrated","review_accepted"].contains(kind) {
            let name=value.split(separator:" ").first.map(String.init) ?? ""
            // Retain action names only; never copy parameters, prompts, file contents or results into cross-run recipes.
            let label=(kind=="tool_intent" || kind=="program_tool_intent" || kind=="batch_tool_intent") &&
                !name.isEmpty && name.utf8.count<=128 && name.allSatisfy({$0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0))}) ? kind+":"+name : kind
            if steps.count<256 {steps.append(label)}
            run.workflowSteps=steps
        }
        facts.append(.init(sequence:sequence,worker:worker,kind:kind,value:Self.clipped(value,4096)))
        run.journal=Array(facts.suffix(192))
    }
    private func expandBudget(_ run:inout MiataAgentRun) {
        run.callBudget=min(run.control?.modelLimit ?? 3072,max(run.callBudget ?? Self.callLimit,run.workers.count*6))
    }
    func reserveProviderAttempt(_ id:UUID,worker:UUID,goalRevision:Int,route:String,requestBytes:Int)throws {
        guard var run=runs[id],run.status=="running",var control=run.control,control.goalRevision==goalRevision,
              control.blocker==nil,control.drainRequested != true,!control.uncertain,Date()<control.deadline,
              run.workers.contains(where:{$0.id==worker && $0.phase=="running"}),
              !route.isEmpty,route.utf8.count<=256,requestBytes>0,requestBytes<=1024*1024 else {throw Failure.invalid}
        let reservation=requestBytes+4096
        let limit=control.tokenReservationLimit ?? 8_000_000
        var attempts=control.providerAttempts ?? []
        guard attempts.count<(control.providerAttemptLimit ?? control.modelLimit),
              (control.reservedTokenUnits ?? 0)<=limit-reservation else {
            control.blocker="provider-attempt-or-token-reservation-budget-exhausted"
            run.control=control;try save(run);throw Failure.budget
        }
        attempts.append(.init(id:UUID(),worker:worker,route:route,goalRevision:goalRevision,reservation:reservation,at:Date()))
        control.providerAttempts=attempts
        control.reservedTokenUnits=(control.reservedTokenUnits ?? 0)+reservation
        run.control=control;try save(run)
    }
    func recordProviderUsage(_ id:UUID,worker:UUID,goalRevision:Int,data:Data)throws {
        guard var run=runs[id],var c=run.control,c.goalRevision==goalRevision,
              var attempts=c.providerAttempts,
              let i=attempts.lastIndex(where:{$0.worker==worker && $0.goalRevision==goalRevision && $0.reportedTokens==nil}),
              let result=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
              let usage=result["usage"] as? [String:Any],let tokens=usage["total_tokens"] as? Int,
              tokens>=0,tokens<=100_000_000 else {return}
        attempts[i].reportedTokens=tokens
        c.providerAttempts=attempts;c.reportedTokens=(c.reportedTokens ?? 0)+tokens
        if tokens>attempts[i].reservation || (c.reportedTokens ?? 0)>(c.tokenReservationLimit ?? 8_000_000) {
            c.blocker="provider-reported-token-budget-exceeded"
        }
        run.control=c;try save(run)
    }
    private func canDelegate(_ worker:UUID,in run:MiataAgentRun)->Bool {
        var current:UUID?=worker
        var depth=0
        var visited=Set<UUID>()
        while let id=current {
            guard visited.insert(id).inserted,let w=run.workers.first(where:{$0.id==id}) else {return false}
            current=w.parent
            if current != nil {depth+=1}
        }
        return depth<(run.control?.depthLimit ?? 3)
    }
    private func resultFile(_ run:UUID,_ operation:UUID)->URL {
        directory.appendingPathComponent(run.uuidString+".operations",isDirectory:true).appendingPathComponent(operation.uuidString+".result")
    }
    private func dispatch(_ id:UUID,worker:UUID,tool:String,args:String,call:@escaping Call,graph:UUID?=nil,node:String?=nil) async throws->String {
        while true {
            try Task.checkCancellation()
            guard let run=runs[id],run.status=="running",let control=run.control,control.blocker==nil,!control.uncertain,control.drainRequested != true,
                  Date()<control.deadline,control.operations.count<control.toolLimit,
                  control.resultBytes<128*1024*1024 else {throw AgentStepFailure("execution-governor-denied")}
            if control.inFlight<control.concurrencyLimit {break}
            try await Task.sleep(nanoseconds:100_000_000)
        }
        guard var run=runs[id],var control=run.control,let w=run.workers.first(where:{$0.id==worker}),w.phase=="running",
              run.tools.contains(tool) || (run.workspace != nil && ["workspace_publish","workspace_sync"].contains(tool)) else {throw Failure.invalid}
        guard args.utf8.count<=8192,let object=(try? JSONSerialization.jsonObject(with:Data(args.utf8))) as? [String:Any] else {throw Failure.invalid}
        let canonical=String(decoding:try JSONSerialization.data(withJSONObject:object,options:[.sortedKeys]),as:UTF8.self)
        let digest=AgentExecutionControl.hash(canonical)
        let safe=AgentExecutionControl.replaySafe(tool)
        let prior=control.operations.filter{$0.worker==worker && $0.tool==tool && $0.argumentDigest==digest}
        guard prior.filter({$0.state == .failed}).count<3,
              !prior.contains(where:{$0.state == .uncertain || ($0.state == .succeeded && !$0.replaySafe && !$0.applied)}) else {
            throw AgentStepFailure("operation-retry-not-authorized")
        }
        var op=AgentOperation(id:UUID(),worker:worker,tool:tool,argumentDigest:digest,goalRevision:control.goalRevision,
                              destination:tool.hasPrefix("workspace_") ? (run.workspace?.node ?? "unbound"):"miata-gateway",
                              startedAt:Date(),replaySafe:safe)
        if let graph,let node {
            guard safe,var graphs=control.graphs,let g=graphs.firstIndex(where:{$0.id==graph && $0.worker==worker && $0.goalRevision==control.goalRevision}),
                  let n=graphs[g].nodes.firstIndex(where:{$0.spec.id==node && $0.spec.tool==tool && $0.state=="pending" && $0.attempts<3}),
                  Set(graphs[g].nodes[n].spec.after ?? []).isSubset(of:Set(graphs[g].nodes.filter{$0.state=="succeeded"}.map{$0.spec.id})) else {
                throw AgentStepFailure("graph-dispatch-denied")
            }
            graphs[g].nodes[n].state="running"
            graphs[g].nodes[n].attempts+=1
            graphs[g].nodes[n].operation=op.id
            control.graphs=graphs;op.graph=graph;op.graphNode=node
        } else if graph != nil || node != nil {throw Failure.invalid}
        op.fence=control.operations.count+1
        op.expiresAt=min(control.deadline,Date().addingTimeInterval(90))
        control.operations.append(op);run.control=control
        try save(run)
        let result:String
        do {
            result=try await call(run,w,tool,args)
        } catch {
            if var fresh=runs[id],var c=fresh.control,let i=c.operations.firstIndex(where:{$0.id==op.id}) {
                c.operations[i].state=safe ? .failed:.uncertain
                c.operations[i].finishedAt=Date()
                c.operations[i].diagnostic=AgentStepFailure.safeCode(error)
                if !safe {c.blocker="operation-reconciliation-required"}
                if let graph,let node,var graphs=c.graphs,
                   let g=graphs.firstIndex(where:{$0.id==graph}),let n=graphs[g].nodes.firstIndex(where:{$0.spec.id==node && $0.operation==op.id}) {
                    graphs[g].nodes[n].state=graphs[g].nodes[n].attempts<3 ? "pending":"failed"
                    graphs[g].nodes[n].diagnostic=AgentStepFailure.safeCode(error)
                    c.graphs=graphs
                }
                fresh.control=c;try save(fresh)
            }
            throw error
        }
        guard var fresh=runs[id],var c=fresh.control,let i=c.operations.firstIndex(where:{$0.id==op.id}) else {throw Failure.interrupted}
        let data=Data(result.utf8)
        do {
            guard data.count<=1048576,c.resultBytes+data.count<=128*1024*1024 else {throw Failure.budget}
            c.operations[i].state = .succeeded
            c.operations[i].finishedAt=Date()
            c.operations[i].resultDigest=AgentExecutionControl.hash(result)
            c.operations[i].resultBytes=data.count
            c.operations[i].applied=safe
            c.resultBytes+=data.count
            if let graph,let node,var graphs=c.graphs,
               let g=graphs.firstIndex(where:{$0.id==graph}),let n=graphs[g].nodes.firstIndex(where:{$0.spec.id==node && $0.operation==op.id}) {
                do {
                    try AgentContextProgram.set(graphs[g].nodes[n].spec.key,value:result,run:&fresh,worker:worker)
                    graphs[g].nodes[n].state="succeeded";graphs[g].nodes[n].diagnostic=nil
                } catch {
                    graphs[g].nodes[n].state="failed";graphs[g].nodes[n].diagnostic="receipt-saved-context-capacity"
                }
                c.graphs=graphs
            }
            fresh.control=c;try save(fresh,receipt:(op.id,data))
        } catch {
            c.operations[i].state = .uncertain
            c.operations[i].diagnostic="result-persistence-unconfirmed"
            c.blocker="operation-reconciliation-required"
            fresh.control=c
            if (try? save(fresh)) == nil {
                // Stop this execution instance. The last durable intent requires reconciliation.
                task?.cancel()
            }
            throw AgentStepFailure("result-persistence-unconfirmed")
        }
        guard fresh.status=="running",Date()<c.deadline,c.blocker==nil else {throw Failure.interrupted}
        return result
    }
    private func prepareGraph(_ decision:MiataAgentDecision,id:UUID,worker:UUID)throws->UUID {
        guard var run=runs[id],run.status=="running",var c=run.control,c.blocker==nil,c.drainRequested != true,
              Date()<c.deadline,let w=run.workers.first(where:{$0.id==worker && $0.phase=="running"}),
              w.icmStage != "initial",w.icmStage != "final",let specs=decision.graph,let label=decision.key,
              (c.graphs?.count ?? 0)<64,!(c.graphs ?? []).contains(where:{$0.worker==worker && $0.goalRevision==c.goalRevision && !$0.terminal}) else {
            throw AgentStepFailure("graph-admission-denied")
        }
        let graph=try AgentOperationGraph.build(label:label,specs:specs,worker:worker,run:run)
        var graphs=c.graphs ?? [];graphs.append(graph);c.graphs=graphs;run.control=c
        try journal("operation_graph_committed",graph.id.uuidString+" "+label,worker:worker,in:&run)
        try save(run);return graph.id
    }
    private func driveGraph(_ id:UUID,worker:UUID,graph:UUID,call:@escaping Call) async throws {
        while true {
            try Task.checkCancellation()
            guard var run=runs[id],run.status=="running",var c=run.control,c.blocker==nil,c.drainRequested != true,
                  Date()<c.deadline,var graphs=c.graphs,let g=graphs.firstIndex(where:{$0.id==graph && $0.worker==worker && $0.goalRevision==c.goalRevision}) else {
                throw AgentStepFailure("graph-execution-paused")
            }
            graphs[g].resolveBlocked()
            c.graphs=graphs;run.control=c
            try save(run)
            if graphs[g].terminal {
                guard var final=runs[id],let i=final.workers.firstIndex(where:{$0.id==worker}) else {throw Failure.interrupted}
                let passed=graphs[g].passed
                final.workers[i].phase=passed ? "ready":"blocked"
                if !passed {final.workers[i].lastFailure="operation-graph-failed"}
                note("Operation graph "+graphs[g].label+(passed ? " completed":" failed; successful receipts retained"),&final.workers[i])
                try journal(passed ? "operation_graph_completed":"operation_graph_failed",graph.uuidString,worker:worker,in:&final)
                try save(final);return
            }
            let done=Set(graphs[g].nodes.filter{$0.state=="succeeded"}.map{$0.spec.id})
            let ready=Array(graphs[g].nodes.filter{$0.state=="pending" && Set($0.spec.after ?? []).isSubset(of:done)}.prefix(4))
            guard !ready.isEmpty else {throw AgentStepFailure("graph-no-ready-nodes")}
            await withTaskGroup(of:Void.self) {group in
                for node in ready {
                    group.addTask {await self.runGraphNode(id,worker:worker,graph:graph,spec:node.spec,call:call)}
                }
                await group.waitForAll()
            }
        }
    }
    private func runGraphNode(_ id:UUID,worker:UUID,graph:UUID,spec:AgentGraphNodeSpec,call:@escaping Call) async {
        let before=runs[id]?.control?.graphs?.first(where:{$0.id==graph})?.nodes.first(where:{$0.spec.id==spec.id})?.attempts ?? 0
        do {
            guard let r=runs[id],r.status=="running" else {throw Failure.interrupted}
            let args=try spec.source.map{try AgentContextProgram.value($0,run:r,worker:worker)} ?? spec.arguments ?? "{}"
            _=try await dispatch(id,worker:worker,tool:spec.tool,args:args,call:call,graph:graph,node:spec.id)
        } catch {
            guard var r=runs[id],r.status=="running",var c=r.control,c.drainRequested != true,c.blocker==nil,
                  !Task.isCancelled,var graphs=c.graphs,let g=graphs.firstIndex(where:{$0.id==graph}),
                  let n=graphs[g].nodes.firstIndex(where:{$0.spec.id==spec.id && $0.state=="pending"}) else {return}
            // A dispatched failure has already charged an attempt. Pre-dispatch rejection is terminal.
            if graphs[g].nodes[n].attempts==before || ["execution-governor-denied","operation-retry-not-authorized","graph-dispatch-denied"].contains(AgentStepFailure.safeCode(error)) {
                graphs[g].nodes[n].state="failed";graphs[g].nodes[n].diagnostic=AgentStepFailure.safeCode(error)
                c.graphs=graphs;r.control=c
                do {try save(r)} catch {try? interruptActive()}
            }
        }
    }
    private func acknowledgeStep(_ id:UUID,worker:UUID,failed:Bool)throws {
        guard var run=runs[id],var c=run.control else {return}
        if failed || run.status != "running" {c.abandonUnapplied(worker:worker)}
        else {c.acknowledge(worker:worker)}
        run.control=c;try save(run)
    }
    static func retrieve(_ query:String,run:MiataAgentRun,limit:Int=8)->[MiataAgentFact] {
        let words = Set(query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count >= 3 })
        var matches: [(MiataAgentFact,Int)] = []
        for fact in run.journal ?? [] {
            let corpus = (fact.kind+" "+fact.value).lowercased()
            let score = words.filter { corpus.contains($0) }.count
            if score > 0 { matches.append((fact,score)) }
        }
        matches.sort { a,b in
            if a.1 == b.1 { return a.0.sequence > b.0.sequence }
            return a.1 > b.1
        }
        return matches.prefix(max(0,min(limit,12))).map { $0.0 }
    }
    private func spawnPlan(_ specs:[MiataAgentTaskSpec],parent:UUID,in run:inout MiataAgentRun)->Bool {
        guard canDelegate(parent,in:run),!specs.isEmpty, specs.count <= 32, run.workers.count+specs.count <= Self.logicalCapacity else { return false }
        let keys = Set(specs.map(\.key))
        guard keys.count == specs.count,
              specs.allSatisfy({ !$0.key.isEmpty && $0.key.utf8.count <= 40 && $0.key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) } && !$0.objective.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && $0.objective.utf8.count <= 2048 && Set($0.after ?? []).isSubset(of:keys) && !($0.after ?? []).contains($0.key) }),
              Set(specs.map(\.objective)).count == specs.count,
              specs.allSatisfy({ spec in !run.workers.contains { $0.objective == spec.objective } }) else { return false }
        var resolved = Set<String>()
        while resolved.count < specs.count {
            let next = specs.filter { !resolved.contains($0.key) && Set($0.after ?? []).isSubset(of:resolved) }
            guard !next.isEmpty else { return false }
            resolved.formUnion(next.map(\.key))
        }
        let ids = Dictionary(uniqueKeysWithValues:specs.map { ($0.key,UUID()) })
        for spec in specs {
            var w = MiataAgentWorker(id:ids[spec.key]!,parent:parent,objective:spec.objective)
            if run.icmRequired==true {w.icmStage="initial"}
            w.taskKey = spec.key
            w.dependencies = (spec.after ?? []).compactMap { ids[$0] }
            run.workers.append(w)
        }
        expandBudget(&run)
        return true
    }
    private func spawn(_ tasks: [String], parent: UUID, in run: inout MiataAgentRun) -> Bool {
        let clean = tasks.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard canDelegate(parent,in:run),!clean.isEmpty, clean.count <= 32, clean.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 2048 }),
              Set(clean).count == clean.count, clean.allSatisfy({ task in !run.workers.contains(where: { $0.objective == task }) }), run.workers.count + clean.count <= Self.logicalCapacity else { return false }
        run.workers.append(contentsOf: clean.map {
            var child=MiataAgentWorker(id:UUID(),parent:parent,objective:$0)
            if run.icmRequired==true {child.icmStage="initial"}
            return child
        })
        expandBudget(&run)
        return true
    }
    private func apply(_ decision: MiataAgentDecision, to id: UUID, worker: UUID, call: @escaping Call) async throws {
        guard var r = runs[id], r.status == "running", let i = r.workers.firstIndex(where: { $0.id == worker }),
              r.workers[i].phase == "running" else { return }
        guard let control=r.control,control.blocker==nil,!control.uncertain,control.drainRequested != true,Date()<control.deadline else {throw AgentStepFailure("execution-governor-denied")}
        let message = Self.clipped(decision.message)
        if ["progress","tool","swarm","problem","program","remember"].contains(decision.kind) {
            var proposal=decision
            if decision.kind=="tool" {
                proposal=MiataAgentDecision(kind:"tool",message:"",tool:decision.tool,arguments:decision.arguments)
                if let args=decision.arguments,let object=try? JSONSerialization.jsonObject(with:Data(args.utf8)) {
                    proposal.arguments=String(decoding:try JSONSerialization.data(withJSONObject:object,options:[.sortedKeys]),as:UTF8.self)
                }
            }
            let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
            let fingerprint=AgentExecutionControl.hash((r.workers[i].icmStage ?? "")+String(decoding:try encoder.encode(proposal),as:UTF8.self))
            let repeats=r.workers[i].lastProposalDigest==fingerprint ? (r.workers[i].repeatedProposalCount ?? 0)+1:1
            r.workers[i].lastProposalDigest=fingerprint;r.workers[i].repeatedProposalCount=repeats
            if repeats>3 {
                r.workers[i].phase="blocked";r.workers[i].lastFailure="repeated-identical-proposal"
                try journal("circuit_breaker","repeated-identical-proposal",worker:worker,in:&r)
                try save(r);return
            }
        }
        try journal(decision.kind,decision.message,worker:worker,in:&r)
        let architect=r.workers[i].icmStage=="initial" || r.workers[i].icmStage=="final"
        if architect && !["complete","progress","tool","program","remember","recall"].contains(decision.kind) {
            throw AgentStepFailure("icm-architect-action-not-allowed")
        }
        switch decision.kind {
        case "complete":
            if architect {
                try save(r)
                let report=try await call(r,r.workers[i],"workspace_icm","{}")
                guard var fresh=runs[id],fresh.status=="running",
                      let j=fresh.workers.firstIndex(where:{$0.id==worker}),
                      fresh.workers[j].icmStage==r.workers[i].icmStage else {throw Failure.interrupted}
                try journal("icm_architect_check",report,worker:worker,in:&fresh)
                guard let object=try? JSONSerialization.jsonObject(with:Data(report.utf8)) as? [String:Any],
                      object["passed"] as? Bool==true else {
                    note("ICM context walk failed: "+report,&fresh.workers[j])
                    try save(fresh)
                    throw AgentStepFailure("icm-walk-failed")
                }
                let final=fresh.workers[j].icmStage=="final"
                fresh.workers[j].icmStage=final ? "maintained":"implementation"
                fresh.workers[j].phase="ready"
                fresh.workers[j].lastFailure=nil
                fresh.workers[j].attempts=0
                fresh.workers[j].mode="work"
                note(final ? "ICM Architect: final context walk passed; retest any changed revision.":"ICM Architect: initial context walk passed; proceed with implementation.",&fresh.workers[j])
                try journal(final ? "icm_maintained":"icm_initialized",message,worker:worker,in:&fresh)
                try save(fresh)
                return
            }
            guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.invalid }
            r.workers[i].result = message
            if r.icmRequired==true && r.workers[i].icmStage != "maintained" {
                let children=r.workers.filter{$0.parent==worker}
                if children.count>(r.workers[i].joinedChildren ?? 0) {
                    r.workers[i].phase="waiting"
                } else {
                    r.workers[i].icmStage="final"
                    r.workers[i].phase="ready"
                    note("ICM Architect handoff: inspect changes, update only necessary context documents, then validate the context walk.",&r.workers[i])
                    try journal("icm_architect_handoff",message,worker:worker,in:&r)
                }
                try save(r);return
            }
            if r.workspaceDirty?[worker.uuidString] == true && (r.workspaceTests?[worker.uuidString] == nil || r.workspaceCommits?[worker.uuidString] == nil) {
                note("Completion blocked: run workspace_test on the current revision.",&r.workers[i])
                r.workers[i].phase = "ready"
                try save(r);return
            }
            let children = r.workers.filter { $0.parent == worker }.count
            if children > (r.workers[i].joinedChildren ?? 0) {
                note("Candidate result: " + message, &r.workers[i])
                r.workers[i].phase = "waiting"
            } else if r.verificationRequired == true {
                r.workers[i].verification = "pending"; r.workers[i].phase = "verify"
            } else {
                r.hive[worker.uuidString] = message; r.workers[i].phase = "complete"
            }
        case "progress":
            note(message, &r.workers[i]); r.workers[i].phase = "ready"
        case "remember":
            guard let key=decision.key else {throw Failure.invalid}
            try AgentContextProgram.set(key,value:decision.message,run:&r,worker:worker)
            try journal("context_variable",key+": "+decision.message,worker:worker,in:&r)
            r.workers[i].phase="ready"
        case "program":
            guard let instructions=decision.program,!instructions.isEmpty,
                  instructions.count<=AgentContextProgram.instructionLimit else {throw Failure.invalid}
            let source=String(decoding:try JSONEncoder().encode(instructions),as:UTF8.self)
            try journal("program_source",source,worker:worker,in:&r)
            try save(r)
            try await executeProgram(instructions,id:id,worker:worker,call:call)
            return
        case "recall":
            var retrieval=r
            retrieval.journal=(r.journal ?? []).filter{!["recall","progress","failure","circuit_breaker"].contains($0.kind)}
            let found=Self.retrieve(message,run:retrieval)
            let signature=AgentExecutionControl.hash(found.map{$0.kind+":"+$0.value}.sorted().joined(separator:"\n"))
            let count=r.workers[i].retrievalEvidenceDigest==signature ? (r.workers[i].stagnantRetrievalCount ?? 0)+1:1
            r.workers[i].retrievalEvidenceDigest=signature;r.workers[i].stagnantRetrievalCount=count
            if count>3 {
                r.workers[i].phase="blocked";r.workers[i].lastFailure="context-retrieval-stalled"
                try journal("circuit_breaker","context-retrieval-stalled",worker:worker,in:&r)
            } else {
                note("Retrieved journal: "+found.map { "#\($0.sequence) \($0.kind): \($0.value)" }.joined(separator:"\n"),&r.workers[i])
                r.workers[i].phase="ready"
            }
        case "swarm":
            let accepted = decision.plan.map { spawnPlan($0,parent:worker,in:&r) } ?? spawn(decision.tasks ?? [],parent:worker,in:&r)
            guard accepted else { throw Failure.invalid }
            note(message, &r.workers[i]); r.workers[i].phase = "waiting"
        case "problem":
            r.workers[i].mode = "repair"
            r.workers[i].attempts += 1
            if var c=r.control {c.recoveryCount+=1;r.control=c}
            note(message, &r.workers[i])
            if r.workers[i].attempts >= Self.retryLimit { r.workers[i].phase = "blocked" }
            else {
                // The original worker repairs; only explicitly independent tasks continue.
                if let tasks = decision.tasks, !tasks.isEmpty {
                    guard spawn(tasks, parent: worker, in: &r) else { throw Failure.budget }
                }
                r.workers[i].phase = "ready"
            }
        case "tool":
            guard let name = decision.tool, r.tools.contains(name), let args = decision.arguments,
                  args.utf8.count <= 8192, (try? JSONSerialization.jsonObject(with: Data(args.utf8))) is [String:Any] else { throw Failure.invalid }
            if ["workspace_write","workspace_replace"].contains(name) {
                if r.icmRequired==true && r.workers[i].icmStage=="maintained" {r.workers[i].icmStage="implementation"}
                var dirty=r.workspaceDirty ?? [:];dirty[worker.uuidString]=true;r.workspaceDirty=dirty
                r.workspaceTests?.removeValue(forKey:worker.uuidString)
                r.workspaceCommits?.removeValue(forKey:worker.uuidString)
            }
            if name == "workspace_test" {r.workspaceTests?.removeValue(forKey:worker.uuidString)}
            note("Tool requested: " + name, &r.workers[i])
            try journal("tool_intent",name,worker:worker,in:&r)
            try save(r) // Durable intent before any external call.
            do {
                let result = try await call(r, r.workers[i], name, args)
                guard var fresh = runs[id], fresh.status == "running", let j = fresh.workers.firstIndex(where: { $0.id == worker }) else { return }
                if name == "workspace_test",let obj=try? JSONSerialization.jsonObject(with:Data(result.utf8)) as? [String:Any],
                   obj["passed"] as? Bool == true,let digest=obj["digest"] as? String,digest.count == 64,
                   (obj["testCount"] as? Int ?? 0)>0 {
                    if fresh.workspace != nil {
                        let encoded = String(decoding:try JSONSerialization.data(withJSONObject:["digest":digest]),as:UTF8.self)
                        let published = try await call(fresh,fresh.workers[j],"workspace_publish",encoded)
                        guard let publication = try JSONSerialization.jsonObject(with:Data(published.utf8)) as? [String:Any],
                              publication["digest"] as? String == digest,let commit=publication["commit"] as? String,
                              [40,64].contains(commit.count),commit.allSatisfy({"0123456789abcdef".contains($0)}),
                              let latest=runs[id],latest.status == "running" else {throw Failure.invalid}
                        fresh=latest
                        var commits=fresh.workspaceCommits ?? [:];commits[worker.uuidString]=commit;fresh.workspaceCommits=commits
                        try journal("workspace_published",published,worker:worker,in:&fresh)
                    }
                    var tests=fresh.workspaceTests ?? [:];tests[worker.uuidString]=digest;fresh.workspaceTests=tests
                }
                try journal("tool_result",result,worker:worker,in:&fresh)
                note("Tool result (untrusted data): " + result, &fresh.workers[j])
                fresh.workers[j].phase = "ready"; try save(fresh)
            } catch {
                try recover(id, worker: worker, reason: "Tool failed: "+AgentStepFailure.safeCode(error))
            }
            return
        default: throw Failure.invalid
        }
        try save(r)
    }
    private func executeProgram(_ instructions:[AgentProgramInstruction],id:UUID,worker:UUID,call:@escaping Call) async throws {
        var pc=0
        while pc<instructions.count {
            try Task.checkCancellation()
            guard var r=runs[id],r.status=="running",let index=r.workers.firstIndex(where:{$0.id==worker}),
                  r.workers[index].phase=="running" else {throw Failure.interrupted}
            let instruction=instructions[pc]
            func key() throws -> String {
                guard let k=instruction.key else {throw Failure.invalid};return k
            }
            func value(_ source:String?) throws ->String {
                guard let source else {throw Failure.invalid}
                return try AgentContextProgram.value(source,run:r,worker:worker)
            }
            var output=""
            switch instruction.op {
            case "set":
                guard let v=instruction.value else {throw Failure.invalid}
                try AgentContextProgram.set(try key(),value:v,run:&r,worker:worker)
                output="Saved "+(try key())
            case "cas":
                guard let expected=instruction.equals,let v=instruction.value else {throw Failure.invalid}
                let k=try key()
                if try AgentContextProgram.value(k,run:r,worker:worker)==expected {
                    try AgentContextProgram.set(k,value:v,run:&r,worker:worker)
                    output="Updated "+k
                } else {output="Compare-and-set did not match"}
            case "copy":
                let v=try value(instruction.source)
                try AgentContextProgram.set(try key(),value:v,run:&r,worker:worker)
                output="Copied "+(try key())
            case "concat":
                guard let sources=instruction.sources,!sources.isEmpty,sources.count<=16 else {throw Failure.invalid}
                let v=try sources.map{try value($0)}.joined(separator:instruction.value ?? "")
                try AgentContextProgram.set(try key(),value:v,run:&r,worker:worker)
                output="Combined "+(try key())
            case "get":
                let v=try value(instruction.source ?? instruction.key)
                output=try AgentContextProgram.page(v,offset:instruction.offset ?? 0)
            case "list":
                let keys=["ORIGINAL_GOAL","ACTIVE_GOAL","ACTIVE_GOAL_REVISION"]+(r.variables ?? [:]).keys.sorted()
                output=try AgentContextProgram.page(keys.joined(separator:"\n"),offset:instruction.offset ?? 0)
            case "recipes":
                let result=try AgentRecipeStore(directory:directory).find(instruction.value ?? "")
                if let k=instruction.key {try AgentContextProgram.set(k,value:result,run:&r,worker:worker)}
                output=try AgentContextProgram.page(result,offset:instruction.offset ?? 0)
            case "search":
                guard let query=instruction.value else {throw Failure.invalid}
                let result=try AgentContextArchive(directory:directory).search(run:id,query:query,before:instruction.sequence,through:r.journal?.last?.sequence ?? 0)
                if let k=instruction.key {try AgentContextProgram.set(k,value:result,run:&r,worker:worker)}
                output=String(decoding:result.utf8.prefix(1600),as:UTF8.self)
            case "event":
                guard let sequence=instruction.sequence else {throw Failure.invalid}
                let fact:MiataAgentFact
                if let archived=try? AgentContextArchive(directory:directory).read(run:id,sequence:sequence,through:r.journal?.last?.sequence ?? 0) {fact=archived}
                else if let legacy=r.journal?.first(where:{$0.sequence==sequence}) {fact=legacy}
                else {throw AgentStepFailure("context-event-not-found")}
                if let k=instruction.key {try AgentContextProgram.set(k,value:fact.value,run:&r,worker:worker)}
                output=try AgentContextProgram.page(fact.value,offset:instruction.offset ?? 0)
            case "if_equal":
                guard let expected=instruction.equals,let skip=instruction.skip,skip>=0,skip<=instructions.count-pc-1 else {throw Failure.invalid}
                if try value(instruction.source) != expected {pc+=skip}
                output="Condition evaluated"
            case "batch":
                guard let calls=instruction.calls,!calls.isEmpty,calls.count<=32 else {throw AgentStepFailure("invalid-batch")}
                try await executeBatch(calls,id:id,worker:worker,call:call)
                guard let fresh=runs[id],fresh.status=="running" else {throw Failure.interrupted}
                r=fresh;output="Batch finished: "+String(calls.count)+" calls"
            case "tool":
                guard let name=instruction.tool,r.tools.contains(name),
                      !name.hasPrefix("workspace_") || r.workspace != nil,
                      let destination=instruction.key else {throw AgentStepFailure("program-tool-not-approved")}
                let args=try instruction.source.map{try value($0)} ?? instruction.arguments ?? "{}"
                guard args.utf8.count<=8192,(try? JSONSerialization.jsonObject(with:Data(args.utf8))) is [String:Any],
                      (r.programCalls ?? 0)<min(4096,(r.callBudget ?? Self.callLimit)*4) else {throw Failure.budget}
                _=try AgentContextProgram.key(destination,worker:worker,write:true)
                r.programCalls=(r.programCalls ?? 0)+1
                try journal("program_tool_intent",name,worker:worker,in:&r)
                try save(r)
                let result:String
                if name.hasPrefix("workspace_") {
                    guard r.workspace != nil else {throw AgentStepFailure("program-tool-not-approved")}
                    let prior=r.journal?.last?.sequence ?? 0
                    let attempts=r.workers[index].attempts
                    try await apply(.init(kind:"tool",message:"Sequenced workspace tool",tool:name,arguments:args),to:id,worker:worker,call:call)
                    guard var current=runs[id],current.status=="running",
                          let j=current.workers.firstIndex(where:{$0.id==worker}),
                          current.workers[j].phase=="ready",current.workers[j].attempts==attempts,
                          let event=current.journal?.last(where:{$0.sequence>prior && $0.worker==worker && $0.kind=="tool_result"}) else {
                        return
                    }
                    result=try AgentContextArchive(directory:directory).read(run:id,sequence:event.sequence,through:event.sequence).value
                    current.workers[j].phase="running"
                    try save(current)
                    if name=="workspace_test",current.workspaceTests?[worker.uuidString]==nil {
                        throw AgentStepFailure("sequenced-workspace-test-failed")
                    }
                } else {result=try await call(r,r.workers[index],name,args)}
                try Task.checkCancellation()
                guard var fresh=runs[id],fresh.status=="running" else {throw Failure.interrupted}
                try journal("program_tool_result",result,worker:worker,in:&fresh)
                try AgentContextProgram.set(destination,value:result,run:&fresh,worker:worker)
                r=fresh;output="Stored tool result in "+destination
            default:throw AgentStepFailure("unknown-program-operation")
            }
            if ["set","copy","concat","cas","event","search","tool"].contains(instruction.op),let k=instruction.key,
               let v=try? AgentContextProgram.value(k,run:r,worker:worker) {
                try journal("context_variable",k+": "+v,worker:worker,in:&r)
            }
            try journal("program_step",instruction.op+": "+output,worker:worker,in:&r)
            if let i=r.workers.firstIndex(where:{$0.id==worker}) {note(output,&r.workers[i])}
            try save(r)
            pc+=1
        }
        guard var r=runs[id],r.status=="running",let i=r.workers.firstIndex(where:{$0.id==worker}) else {throw Failure.interrupted}
        r.workers[i].phase="ready"
        r.workers[i].lastFailure=nil
        r.workers[i].attempts=0
        r.workers[i].mode="work"
        try journal("program_completed","All program instructions finished",worker:worker,in:&r)
        try save(r)
    }
    private func executeBatch(_ calls:[AgentProgramCall],id:UUID,worker:UUID,call:@escaping Call) async throws {
        guard var run=runs[id],run.status=="running",let w=run.workers.first(where:{$0.id==worker}) else {throw Failure.interrupted}
        let count=calls.count
        guard (run.programCalls ?? 0)+count<=min(4096,(run.callBudget ?? Self.callLimit)*4) else {throw Failure.budget}
        var destinations=Set<String>()
        var prepared:[(String,String,String)]=[]
        for item in calls {
            guard run.tools.contains(item.tool),!item.tool.hasPrefix("workspace_") else {throw AgentStepFailure("batch-tool-not-approved")}
            let key=try AgentContextProgram.key(item.key,worker:worker,write:true)
            guard destinations.insert(key).inserted else {throw AgentStepFailure("batch-duplicate-destination")}
            let args=try item.source.map{try AgentContextProgram.value($0,run:run,worker:worker)} ?? item.arguments ?? "{}"
            guard args.utf8.count<=8192,(try? JSONSerialization.jsonObject(with:Data(args.utf8))) is [String:Any] else {throw AgentStepFailure("invalid-batch-arguments")}
            prepared.append((item.tool,item.key,args))
        }
        var failed=false
        for base in stride(from:0,to:count,by:4) {
            try Task.checkCancellation()
            guard var latest=runs[id],latest.status=="running" else {throw Failure.interrupted}
            let chunk=Array(prepared[base..<min(base+4,count)])
            guard (latest.programCalls ?? 0)+chunk.count<=min(4096,(latest.callBudget ?? Self.callLimit)*4) else {throw Failure.budget}
            latest.programCalls=(latest.programCalls ?? 0)+chunk.count
            for item in chunk {try journal("batch_tool_intent",item.0+" -> "+item.1,worker:worker,in:&latest)}
            try save(latest)
            run=latest
            let snapshot=latest
            let results=await withTaskGroup(of:(Int,String,Bool).self,returning:[(Int,String,Bool)].self) {group in
                for (index,item) in chunk.enumerated() {
                    group.addTask {
                        do {return (index,try await call(snapshot,w,item.0,item.2),true)}
                        catch {return (index,AgentStepFailure.safeCode(error),false)}
                    }
                }
                var out:[(Int,String,Bool)]=[]
                for await result in group {out.append(result)}
                return out.sorted{$0.0<$1.0}
            }
            try Task.checkCancellation()
            guard var fresh=runs[id],fresh.status=="running" else {throw Failure.interrupted}
            for (index,result,ok) in results {
                let item=chunk[index]
                let stored=ok ? result:"ERROR: "+result
                try journal(ok ? "batch_tool_result":"batch_tool_failure",stored,worker:worker,in:&fresh)
                try AgentContextProgram.set(item.1,value:stored,run:&fresh,worker:worker)
                try journal("context_variable",item.1+": "+stored,worker:worker,in:&fresh)
                if !ok {failed=true}
                try save(fresh)
                fresh=runs[id]!
            }
        }
        if failed {throw AgentStepFailure("batch-partial-failure")}
    }
    private func recover(_ id: UUID, worker: UUID, reason: String) throws {
        guard var r = runs[id], r.status == "running", let i = r.workers.firstIndex(where: { $0.id == worker }) else { return }
        r.workers[i].attempts += 1; r.workers[i].mode = "repair"
        if var c=r.control {c.recoveryCount+=1;r.control=c}
        r.workers[i].lastFailure=Self.clipped(reason)
        if r.workers[i].verification == "pending" { r.workers[i].verification = "rejected" }
        try journal("failure",reason,worker:worker,in:&r)
        note(reason, &r.workers[i])
        r.workers[i].phase = r.workers[i].attempts >= Self.retryLimit || r.control?.blocker != nil ? "blocked" : "ready"
        try save(r)
    }
    private func verificationResult(_ id:UUID,worker:UUID,decision:MiataAgentDecision?) throws {
        guard var r = runs[id], r.status == "running",let i = r.workers.firstIndex(where:{$0.id == worker}),r.workers[i].phase == "running" else {return}
        guard let c=r.control,c.blocker==nil,!c.uncertain,Date()<c.deadline else {throw AgentStepFailure("verification-governor-denied")}
        let approved = decision?.kind == "accept" && !(decision?.message.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ?? true)
        let explanation = Self.clipped(decision?.message ?? "Independent reviewer unavailable")
        try journal(approved ? "review_accepted":"review_rejected",explanation,worker:worker,in:&r)
        if approved {
            r.workers[i].verification = "reviewed"
            r.workers[i].phase = "complete"
            r.hive[worker.uuidString] = r.workers[i].result ?? ""
            var evidence = r.evidence ?? [:]; evidence[worker.uuidString] = explanation; r.evidence = evidence
        } else {
            let attempts = (r.workers[i].verificationAttempts ?? 0)+1
            r.workers[i].verificationAttempts = attempts
            if var c=r.control {c.recoveryCount+=1;r.control=c}
            r.workers[i].verification = "rejected"
            r.workers[i].mode = "repair"
            note("Independent review: "+explanation,&r.workers[i])
            r.workers[i].phase = attempts >= Self.retryLimit ? "blocked":"ready"
        }
        try save(r)
    }
    private func syncWorkspace(_ id:UUID,worker:UUID,call:@escaping Call) async throws -> MiataAgentRun? {
        guard var run=runs[id],run.status == "running",run.workspace != nil,
              let i=run.workers.firstIndex(where:{$0.id==worker}) else {return runs[id]}
        let w=run.workers[i]
        let completed=run.workers.filter { item in
            item.phase=="complete" && ((w.dependencies ?? []).contains(item.id) || item.parent==worker)
        }
        let deps=completed.compactMap { item -> [String:String]? in
            guard let commit=run.workspaceCommits?[item.id.uuidString] else {return nil}
            return ["worker":item.id.uuidString,"commit":commit]
        }.filter { !(run.workspaceIntegrated?[worker.uuidString] ?? []).contains($0["commit"]!) }
        if deps.isEmpty {return run}
        if run.workspaceDirty?[worker.uuidString]==true && run.workspaceTests?[worker.uuidString]==nil {
            note("Test and publish your local edits before integrating completed dependency worktrees.",&run.workers[i])
            if run.workers[i].verification=="pending" {run.workers[i].verification="rejected"}
            try save(run);return runs[id]
        }
        let encoded=String(decoding:try JSONSerialization.data(withJSONObject:["dependencies":deps]),as:UTF8.self)
        let output=try await call(run,w,"workspace_sync",encoded)
        guard let obj=try JSONSerialization.jsonObject(with:Data(output.utf8)) as? [String:Any],
              let integrated=obj["integrated"] as? [String],Set(integrated)==Set(deps.compactMap{$0["commit"]}),
              var fresh=runs[id],fresh.status=="running" else {throw Failure.invalid}
        var history=fresh.workspaceIntegrated ?? [:]
        history[worker.uuidString]=Array(Set((history[worker.uuidString] ?? [])+integrated)).sorted()
        fresh.workspaceIntegrated=history
        var dirty=fresh.workspaceDirty ?? [:];dirty[worker.uuidString]=true;fresh.workspaceDirty=dirty
        fresh.workspaceTests?.removeValue(forKey:worker.uuidString)
        fresh.workspaceCommits?.removeValue(forKey:worker.uuidString)
        fresh.workers[i].verification="rejected"
        if fresh.icmRequired==true && fresh.workers[i].icmStage=="maintained" {fresh.workers[i].icmStage="implementation"}
        note("Integrated reviewed dependencies. Test the combined revision before completion.",&fresh.workers[i])
        try journal("workspace_integrated",output,worker:worker,in:&fresh)
        try save(fresh)
        return runs[id]
    }
    private func step(_ id:UUID,context:MiataAgentRun,worker:MiataAgentWorker,decide:@escaping Decide,call:@escaping Call,verify:Verify?,advisory:Verify?) async -> UUID {
        let dispatched:Call={ [self] run,w,name,args in
            guard run.id==id,w.id==worker.id else {throw Failure.invalid}
            return try await self.dispatch(id,worker:w.id,tool:name,args:args,call:call)
        }
        do {
            try Task.checkCancellation()
            _=try await syncWorkspace(id,worker:worker.id,call:dispatched)
            try acknowledgeStep(id,worker:worker.id,failed:false)
            let latest=runs[id] ?? context
            guard latest.control?.drainRequested != true else {throw AgentStepFailure("drain-requested")}
            guard latest.control?.blocker==nil,Date()<(latest.control?.deadline ?? .distantPast) else {throw AgentStepFailure("execution-governor-denied")}
            guard latest.status=="running",let current=latest.workers.first(where:{$0.id==worker.id}) else {return worker.id}
            if let graph=latest.control?.graphs?.first(where:{$0.worker==worker.id && $0.goalRevision==latest.control?.goalRevision && !$0.terminal}) {
                try await driveGraph(id,worker:worker.id,graph:graph.id,call:call)
            } else if current.verification == "pending" {
                let judgment:MiataAgentDecision?
                do {judgment=try await verify?(latest,current)}
                catch {throw AgentStepFailure("review-"+AgentStepFailure.safeCode(error))}
                try Task.checkCancellation()
                try verificationResult(id,worker:worker.id,decision:judgment)
            } else if let advisory,current.steps>=4,
                      (current.steps>=8 || current.mode=="repair"),
                      current.steps-(current.lastAdvisoryStep ?? 0)>=8 {
                let feedback=try? await advisory(latest,current)
                try Task.checkCancellation()
                guard var r=runs[id],r.status=="running",let i=r.workers.firstIndex(where:{$0.id==worker.id}) else {return worker.id}
                r.workers[i].lastAdvisoryStep=current.steps
                if let feedback {
                    let guidance=Self.clipped(feedback.message)
                    try journal("speculative_review",guidance,worker:worker.id,in:&r)
                    note("Independent advisory: "+guidance,&r.workers[i])
                } else {try journal("speculative_review_unavailable","No verified advice returned",worker:worker.id,in:&r)}
                r.workers[i].phase="ready"
                try save(r)
            } else {
                let decision = try await decide(latest,current)
                try Task.checkCancellation()
                if decision.kind=="graph" {
                    let graph=try prepareGraph(decision,id:id,worker:worker.id)
                    try await driveGraph(id,worker:worker.id,graph:graph,call:call)
                } else {try await apply(decision,to:id,worker:worker.id,call:dispatched)}
            }
            let failed=(runs[id]?.workers.first(where:{$0.id==worker.id})?.attempts ?? 0)>current.attempts
            try acknowledgeStep(id,worker:worker.id,failed:failed)
        } catch {
            try? acknowledgeStep(id,worker:worker.id,failed:true)
            if !Task.isCancelled {
                if var draining=runs[id],draining.control?.drainRequested==true,let i=draining.workers.firstIndex(where:{$0.id==worker.id}) {
                    draining.workers[i].phase=draining.workers[i].verification=="pending" ? "verify":"ready"
                    try? save(draining)
                    return worker.id
                }
                do { try recover(id,worker:worker.id,reason:"Step failed: "+AgentStepFailure.safeCode(error)) }
                catch { try? interruptActive() }
            }
        }
        return worker.id
    }
    private func drive(_ id: UUID, decide: @escaping Decide, call: @escaping Call, verify:Verify?,advisory:Verify?) async {
        defer { if active == id { active = nil; task = nil } }
        await withTaskGroup(of:UUID.self) { group in
            var inflight = Set<UUID>()
            do {
                while !Task.isCancelled,var r = runs[id],r.status == "running" {
                    for i in r.workers.indices where r.workers[i].phase == "waiting" {
                        let children = r.workers.filter { $0.parent == r.workers[i].id }
                        if children.allSatisfy({ ["complete","blocked"].contains($0.phase) }) {
                            if children.contains(where:{$0.phase == "blocked"}) {r.workers[i].phase = "blocked"}
                            else {r.workers[i].joinedChildren = children.count; note("Child results available; synthesize.",&r.workers[i]);r.workers[i].phase = "ready"}
                        }
                    }
                    for i in r.workers.indices where r.workers[i].phase == "ready" {
                        let prerequisites = r.workers[i].dependencies ?? []
                        if r.workers.contains(where:{prerequisites.contains($0.id) && $0.phase == "blocked"}) {
                            note("A required dependency failed.",&r.workers[i]);r.workers[i].phase = "blocked"
                        }
                    }
                    let control=r.control
                    if control?.drainRequested==true && inflight.isEmpty {
                        r.status="interrupted"
                        r.control?.restore()
                        for i in r.workers.indices where r.workers[i].phase=="running" {
                            r.workers[i].phase=r.workers[i].verification=="pending" ? "verify":"ready"
                        }
                        try save(r);return
                    }
                    let stopped=control?.drainRequested==true || control==nil || control?.blocker != nil || control?.uncertain==true ||
                        (control?.recoveryCount ?? 128)>=128 || Date()>=(control?.deadline ?? .distantPast)
                    if stopped && inflight.isEmpty {
                        r.status="blocked"
                        if r.control?.blocker==nil {
                            let reason=(control?.recoveryCount ?? 0)>=128 ? "global-recovery-budget-exhausted":"execution-deadline-or-control-unavailable"
                            r.control?.blocker=reason
                        }
                        try save(r);return
                    }
                    let remaining=min(r.callBudget ?? Self.callLimit,control?.modelLimit ?? 0)-r.calls
                    let slots=stopped ? 0:max(0,min(Self.executionSlots(InferenceAdmission.systemPressure())-inflight.count,remaining))
                    let selected = Array(r.workers.indices.filter { i in
                        let w = r.workers[i]
                        return ["ready","verify"].contains(w.phase) && !inflight.contains(w.id) &&
                            (w.dependencies ?? []).allSatisfy { dep in r.workers.contains { $0.id == dep && $0.phase == "complete" } }
                    }.prefix(slots))
                    for i in selected {
                        r.workers[i].phase = "running";r.workers[i].steps += 1;r.calls += 1
                    }
                    if !selected.isEmpty {
                        try save(r)
                        let context = runs[id]!
                        for i in selected {
                            let w = context.workers[i];inflight.insert(w.id)
                            group.addTask { await self.step(id,context:context,worker:w,decide:decide,call:call,verify:verify,advisory:advisory) }
                        }
                    } else if inflight.isEmpty {
                        for _ in 0..<r.workers.count {
                            for i in r.workers.indices where ["waiting","ready"].contains(r.workers[i].phase) {
                                let w = r.workers[i]
                                if r.workers.contains(where:{ $0.phase == "blocked" && ($0.parent == w.id || (w.dependencies ?? []).contains($0.id)) }) { r.workers[i].phase = "blocked" }
                            }
                        }
                        r.status = r.workers.allSatisfy{$0.phase == "complete"} && r.control?.quiescent==true && r.control?.blocker==nil ? "complete":"blocked"
                        if r.status=="blocked",r.control?.blocker==nil {
                            let reason=r.control?.quiescent==false ? "operation-reconciliation-required":"required-work-or-model-budget-unresolved"
                            r.control?.blocker=reason
                        }
                        try save(r)
                        if r.status=="complete" {
                            try? AgentRecipeStore(directory:directory).record(r,steps:r.workflowSteps ?? [])
                        }
                        return
                    } else {
                        try save(r)
                    }
                    if let done = await group.next() {inflight.remove(done)}
                }
            } catch {try? interruptActive()}
            group.cancelAll()
        }
    }
}
