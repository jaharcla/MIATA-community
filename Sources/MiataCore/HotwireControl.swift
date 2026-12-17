import Foundation
import FlyingSocks
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(UIKit)
import UIKit
#endif

actor HotwireControl {
    enum Failure: Error { case invalid, forbidden, missing, conflict, unavailable }
    struct Plan: Codable, Equatable {
        var id: String
        var goal: String
        var boundaries: [String:String]
        var node: String
        var operation: String
        var expires: Date
        var transfer: [String:String]? = nil
        var policyRevision: Int? = nil
        var cloudStop: [String:String]? = nil
    }
    struct Event: Codable, Equatable {
        var id: String
        var runId: String
        var status: String
        var message: String
    }
    struct Run: Codable, Equatable {
        var id: String
        var plan: Plan
        var key: String
        var status: String
        var approvalExpires: Date
        var events: [Event]
        var lastOutput: String?
        var lastProgress: Int? = nil
        var permissionID: UUID? = nil
        var permissionFingerprint: String? = nil
    }
    struct State: Codable, Equatable {
        var plans: [String:Plan] = [:]
        var runs: [String:Run] = [:]
        var hunterReviews: [String:String]? = nil
        var recipes: [String:Recipe]? = nil
        var automations: [String:Automation]? = nil
        var permissionRules: [String:PermissionRule]? = nil
        var contextPolicies: [String:ContextPolicy]? = nil
    }
    struct ContextPolicy: Codable, Equatable { var policy: String; var revision: Int }
    static let scopes = ["telemetry:read", "mesh:read", "node-paths:read", "models:read",
                         "agents:read", "workspaces:read", "runs:read", "runs:plan",
                         "runs:launch", "runs:cancel", "approvals:read", "approvals:decide",
                         "permissions:read", "permissions:write", "limits:read", "storage:read", "hunter:read", "hunter:review", "recipes:read", "recipes:write", "automations:read", "automations:write", "storage:write", "runs:select-route", "runs:select-policy", "work-files:read", "work-changes:read", "work-changes:write", "work-terminal:read", "context:read", "context:write", "install-review:read", "mcp:read", "mcp:approve-schema", "cloud:stop", "cloud:native-manage", "desktop:read"]
    static let resources = ["telemetry", "mesh", "node-paths", "models", "agents", "workspaces",
                            "runs", "approvals", "permissions", "limits", "storage", "hunter", "recipes", "automations", "work-files", "work-changes", "work-terminal", "context", "install-review"]
    private let file: URL
    private let broker: NodePermissionBroker?
    private var dispatchingIDs: Set<String> = []
    private var state: State
    private var committedState:State
    private let database:HotwireSQLiteStore?
    private var storageHealthy:Bool
    init(file: URL? = nil) {
        let path = file ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("hotwire-control.json")
        self.file = path
        self.broker = try? NodePermissionBroker(file: path.appendingPathExtension("permissions"))
        do {
            let store=try HotwireSQLiteStore(url:HotwireSQLiteStore.url(for:path),legacy:path)
            let loaded=try store.load()
            self.database=store
            self.state=loaded
            self.committedState=loaded
            self.storageHealthy=true
        } catch {
            self.database=nil
            self.state=State()
            self.committedState=State()
            self.storageHealthy=false
        }
    }
    private func requireStorage() throws {
        guard storageHealthy,database != nil else {throw Failure.unavailable}
    }
    private func save() throws {
        do {
            try requireStorage()
            guard let database else {throw Failure.unavailable}
            try database.commit(previous:committedState,next:state)
            committedState=state
        } catch {
            state=committedState
            storageHealthy=false
            throw Failure.unavailable
        }
    }
    func storageStatus()->String {storageHealthy ? "SQLite available" : "Unavailable; control operations paused"}
    /// Expired previews are disposable; plans referenced by runs are retained
    /// for replay, idempotency and audit. Never prune an active approval.
    private func pruneUnusedPlans(now:Date=Date()) {
        let launched=Set(state.runs.values.map{$0.plan.id})
        state.plans=state.plans.filter{ launched.contains($0.key) || $0.value.expires>now }
    }

    private func event(_ run: inout Run, _ status: String, _ message: String) {
        run.status = status
        run.events.append(Event(id: String(run.events.count + 1), runId: run.id, status: status, message: message))
    }
    private func steps(_ plan: Plan) -> [[String:Any]] {
        if let stop=plan.cloudStop {
            return [["id":"action","title":"Stop Codespace","subtitle":"Existing compute only"],
                    ["id":"space","title":stop["name"] ?? "","subtitle":stop["repository"] ?? ""],
                    ["id":"node","title":plan.node,"subtitle":"Execution node"]]
        }
        if let transfer = plan.transfer {
            return [["id":"source","title":transfer["source"] ?? "","subtitle":"Source","status":"selected"],
                    ["id":"destination","title":transfer["destination"] ?? "","subtitle":"Destination","status":"selected"],
                    ["id":"node","title":plan.node,"subtitle":"Execution node","status":"selected"]]
        }
        return [["id": "agent", "title": "OpenCode", "subtitle": plan.operation, "status": "selected"],
         ["id": "node", "title": plan.node, "subtitle": "Execution node", "status": "selected"],
         ["id": "model", "title": "Codex GPT-6 Luna", "subtitle": "MIATA · no fallback", "status": "selected"]]
    }
    func propose(goal: String, boundaries: [String:String], nodes: NodeCoordinator) async throws -> [String:Any] {
        try requireStorage()
        guard !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, goal.utf8.count <= 4096,
              Set(["cost","minutes","workers","approval","context"]).isSubset(of:Set(boundaries.keys)),
              Set(boundaries.keys).isSubset(of:["cost","minutes","workers","approval","context","agent","node","model","tools","contextPolicy"]),
              boundaries["cost"] == "0", boundaries["workers"] == "1", boundaries["approval"] == "ask",
              let minutes = Int(boundaries["minutes"] ?? ""), (1...5).contains(minutes),
              let context = boundaries["context"], !context.isEmpty, context.count <= 64,
              context.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }) else { throw Failure.invalid }
        guard state.permissionRules?[context]?.decision != "deny" else { throw Failure.forbidden }
        guard boundaries["agent"] == nil || boundaries["agent"] == "opencode",
              boundaries["model"] == nil || boundaries["model"] == "codex/gpt-6-luna",
              ["read-only","workspace-edit"].contains(boundaries["tools"] ?? "workspace-edit"),
              ["workspace","none"].contains(boundaries["contextPolicy"] ?? "workspace") else { throw Failure.invalid }
        let policy = state.contextPolicies?[context]
        if let policy, let requested = boundaries["contextPolicy"], requested != policy.policy { throw Failure.conflict }
        if (boundaries["contextPolicy"] ?? policy?.policy) == "none",
           boundaries["tools"] == "workspace-edit" { throw Failure.invalid }
        let op = "agent.opencode." + context
        let snapshot = await nodes.view()
        let candidates=snapshot.nodes.values.filter {
            $0.capabilities.contains(op) && (boundaries["node"] == nil || boundaries["node"] == $0.id)
        }.map(\.id).sorted()
        guard let selected=NodeScheduler.select(snapshot:snapshot,operation:op,
                    requirements:NodeRequirements(eligibleNodes:candidates)),
              let node=snapshot.nodes[selected] else { throw Failure.unavailable }
        pruneUnusedPlans()
        guard state.plans.count < 1000 else { throw Failure.conflict }
        let plan = Plan(id: UUID().uuidString, goal: goal, boundaries: boundaries, node: node.id, operation: op,
                        expires: Date().addingTimeInterval(300), policyRevision:policy?.revision ?? 0)
        state.plans[plan.id] = plan
        try save()
        return ["id": plan.id, "summary": "OpenCode on \(node.id), MIATA Codex, one worker, approval required. Quota unknown.",
                "steps": steps(plan), "goal":plan.goal, "boundaries":plan.boundaries,
                "expiresAt": ISO8601DateFormatter().string(from: plan.expires)]
    }
    func proposeTransfer(fields: [String:String], boundaries: [String:String], nodes: NodeCoordinator) async throws -> [String:Any] {
        try requireStorage()
        let keys = Set(["source","sourcePath","destination","destinationPath","mode"])
        guard Set(fields.keys) == keys, Set(boundaries.keys) == Set(["cost","minutes","workers","approval","context"]),
              boundaries["cost"] == "0", boundaries["workers"] == "1", boundaries["approval"] == "ask",
              boundaries["context"] == "storage-transfer", let minutes = Int(boundaries["minutes"] ?? ""),
              (1...5).contains(minutes), let mode = fields["mode"], ["copy","move"].contains(mode),
              let src = fields["source"], let dst = fields["destination"],
              ["sourcePath","destinationPath"].allSatisfy({ key in
                  guard let path = fields[key], !path.isEmpty, path.utf8.count <= 1024,
                        !path.hasPrefix("/"), !path.contains(":"), !path.utf8.contains(92), !path.utf8.contains(0) else { return false }
                  return path.split(separator:"/").allSatisfy { !$0.hasPrefix(".") }
              }) else { throw Failure.invalid }
        let snapshot = await nodes.view()
        for node in snapshot.nodes.values where node.capabilities.contains("storage.transfer") {
            let prefix = node.id + "."
            guard src.hasPrefix(prefix), dst.hasPrefix(prefix) else { continue }
            let source = String(src.dropFirst(prefix.count)), destination = String(dst.dropFirst(prefix.count))
            guard node.capabilities.contains("storage.read." + source),
                  node.capabilities.contains("storage.write." + destination),
                  mode != "move" || node.capabilities.contains("storage.delete." + source),
                  Date().timeIntervalSince(node.updatedAt) < 120 else { continue }
            pruneUnusedPlans()
            guard state.plans.count < 1000 else { throw Failure.conflict }
            let parameters = ["source":source,"sourcePath":fields["sourcePath"]!,
                              "destination":destination,"destinationPath":fields["destinationPath"]!,"mode":mode]
            let goal = mode.capitalized + " " + src + "/" + fields["sourcePath"]! + " to " + dst + "/" + fields["destinationPath"]!
            let plan = Plan(id:UUID().uuidString,goal:goal,boundaries:boundaries,node:node.id,operation:"storage.transfer",
                            expires:Date().addingTimeInterval(300),transfer:parameters)
            state.plans[plan.id] = plan
            try save()
            return ["id":plan.id,"goal":goal,"boundaries":boundaries,"steps":steps(plan),
                    "summary":"Local " + mode + ", no overwrite, SHA-256 verification, approval required.",
                    "expiresAt":ISO8601DateFormatter().string(from:plan.expires)]
        }
        throw Failure.unavailable
    }

    func launch(planId: String, boundaries: [String:String], key: String) throws -> [String:Any] {
        try requireStorage()
        guard let uuid = UUID(uuidString: key), let plan = state.plans[planId], plan.boundaries == boundaries else { throw Failure.invalid }
        let normalized = uuid.uuidString
        if let prior = state.runs.values.first(where: { $0.key == normalized }) {
            guard prior.plan.id == planId else { throw Failure.conflict }
            return ["id":prior.id,"status":prior.status]
        }
        // A reviewed preview may launch one run. Retries must reuse its key.
        guard !state.runs.values.contains(where:{$0.plan.id==planId}) else {throw Failure.conflict}
        guard plan.expires > Date(), (plan.policyRevision == nil || plan.policyRevision == (state.contextPolicies?[plan.boundaries["context"] ?? ""]?.revision ?? 0)), state.runs.count < 1000 else { throw Failure.conflict }
        guard state.permissionRules?[plan.boundaries["context"] ?? ""]?.decision != "deny" else { throw Failure.forbidden }
        var run = Run(id: UUID().uuidString, plan: plan, key: normalized, status: "pending_approval",
                      approvalExpires: Date().addingTimeInterval(300), events: [])
        event(&run, "pending_approval", "Awaiting approval for the proposed operation")
        state.runs[run.id] = run
        try save()
        return ["id":run.id,"status":run.status]
    }
    private func parameters(for plan: Plan) -> [String:String] {
        if let stop=plan.cloudStop { return stop }
        var parameters = plan.transfer ?? ["goal":plan.goal]
        if plan.transfer == nil {
            parameters["tools"] = plan.boundaries["tools"] ?? ((plan.boundaries["contextPolicy"] ?? state.contextPolicies?[plan.boundaries["context"] ?? ""]?.policy) == "none" ? "read-only" : "workspace-edit")
            parameters["contextPolicy"] = plan.boundaries["contextPolicy"] ?? state.contextPolicies?[plan.boundaries["context"] ?? ""]?.policy ?? "workspace"
        }
        parameters["minutes"] = plan.boundaries["minutes"] ?? "1"
        return parameters
    }

    private func binding(for run: Run, parameters: [String:String]) -> [String:String] {
        var bound = parameters
        bound["_run"] = run.id
        bound["_plan"] = run.plan.id
        return bound
    }

    private func permitted(_ run: Run) -> Bool {
        let context = run.plan.boundaries["context"] ?? ""
        return storageHealthy && state.permissionRules?[context]?.decision != "deny" &&
            (run.plan.policyRevision == nil || run.plan.policyRevision == (state.contextPolicies?[context]?.revision ?? 0))
    }

    func decide(id: String, allow: Bool, nodes: NodeCoordinator) async throws {
        try requireStorage()
        guard var run = state.runs[id], run.status == "pending_approval" else { throw Failure.conflict }
        guard run.approvalExpires > Date() else {
            event(&run, "expired", "Approval expired"); state.runs[id] = run; try save(); throw Failure.conflict
        }
        if allow && !permitted(run) { throw Failure.forbidden }
        guard let broker else { throw Failure.unavailable }
        let bound = binding(for: run, parameters: parameters(for: run.plan))
        event(&run, "approval_recording", "Recording permission decision")
        state.runs[id] = run
        try save()
        do {
            let request = try await broker.request(node: run.plan.node, operation: run.plan.operation,
                parameters: bound, lifetime: min(300, run.approvalExpires.timeIntervalSinceNow))
            guard var current = state.runs[id], current.status == "approval_recording" else {
                try? await broker.revoke(id: request.id)
                throw Failure.conflict
            }
            current.permissionID = request.id
            current.permissionFingerprint = request.fingerprint
            state.runs[id] = current
            try save()
            _ = try await broker.decide(id: request.id, fingerprint: request.fingerprint, allow: allow)
            guard var decided = state.runs[id], decided.status == "approval_recording" else {
                try? await broker.revoke(id: request.id)
                throw Failure.conflict
            }
            if allow && !permitted(decided) {
                try? await broker.revoke(id: request.id)
                event(&decided, "failed", "Workspace permission changed")
                state.runs[id] = decided; try save(); throw Failure.forbidden
            }
            event(&decided, allow ? "dispatching" : "denied", allow ? "Approval granted for this run" : "Approval denied")
            state.runs[id] = decided
            try save()
        } catch {
            if var current = state.runs[id], current.status == "approval_recording" {
                if let permissionID = current.permissionID { try? await broker.revoke(id: permissionID) }
                event(&current, "failed", "Permission decision could not be recorded")
                state.runs[id] = current; try save()
            }
            throw error
        }
        if allow { try await dispatch(id: id, nodes: nodes) }
    }

    private func dispatch(id: String, nodes: NodeCoordinator) async throws {
        try requireStorage()
        guard !dispatchingIDs.contains(id), let run = state.runs[id], run.status == "dispatching" else { return }
        dispatchingIDs.insert(id)
        defer { dispatchingIDs.remove(id) }
        do {
            guard permitted(run), let broker, let permissionID = run.permissionID else { throw Failure.forbidden }
            let parameters = parameters(for: run.plan)
            let snapshot = await nodes.view()
            if let existing = snapshot.jobs[id] {
                guard existing.node == run.plan.node, existing.operation == run.plan.operation,
                      existing.parameters == parameters else { throw Failure.conflict }
                if var current = state.runs[id], current.status == "dispatching" {
                    event(&current, existing.state, "Recovered dispatched job")
                    state.runs[id] = current; try save()
                }
                return
            }
            guard permitted(run), state.runs[id]?.status == "dispatching" else { throw Failure.forbidden }
            // Never replace the node bound to this approval, even if another is now available.
            if run.plan.transfer == nil {
                guard NodeScheduler.select(snapshot:snapshot,operation:run.plan.operation,
                          requirements:NodeRequirements(eligibleNodes:[run.plan.node])) == run.plan.node else {
                    throw Failure.unavailable
                }
            }
            try await broker.consume(id: permissionID, node: run.plan.node, operation: run.plan.operation,
                                     parameters: binding(for: run, parameters: parameters))
            guard permitted(run), state.runs[id]?.status == "dispatching" else { throw Failure.forbidden }
            let job:NodeJob
            if run.plan.transfer == nil {
                job=try await nodes.submit(node:run.plan.node,operation:run.plan.operation,id:id,parameters:parameters,
                    schedulingRequirements:NodeRequirements(eligibleNodes:[run.plan.node]))
            } else {
                job=try await nodes.submit(node:run.plan.node,operation:run.plan.operation,id:id,parameters:parameters)
            }
            guard var current = state.runs[id], current.status == "dispatching" else { return }
            event(&current, job.state, "Dispatched to \(job.node)")
            state.runs[id] = current; try save()
        } catch {
            if var current = state.runs[id], current.status == "dispatching" {
                event(&current, "failed", "Dispatch failed; a new approval may be required")
                state.runs[id] = current; try save()
            }
            throw Failure.unavailable
        }
    }

    func sync(_ nodes: NodeCoordinator) async throws {
        try requireStorage()
        let snapshot = await nodes.view()
        var changed = false
        for id in Array(state.runs.keys) {
            guard var run = state.runs[id] else { continue }
            if run.status == "pending_approval", run.approvalExpires <= Date() {
                event(&run, "expired", "Approval expired"); changed = true
            }
            if run.status == "dispatching", let job = snapshot.jobs[id] {
                event(&run, job.state, "Recovered dispatched job"); changed = true
            }
            if let job = snapshot.jobs[id], ["queued","running","cancellation_requested","succeeded","failed","cancelled","degraded"].contains(job.state) {
                for progress in (job.progressEvents ?? []) where progress.sequence > (run.lastProgress ?? 0) {
                    let previous=run.lastProgress ?? 0
                    if progress.sequence > previous + 1 {
                        event(&run,job.state,"Worker progress history incomplete: "+String(progress.sequence-previous-1)+" earlier messages no longer retained")
                        changed=true
                    }
                    event(&run, job.state, String(progress.text.prefix(8192)))
                    run.lastProgress = progress.sequence
                    changed = true
                }
                if run.status != job.state { event(&run, job.state, "Worker state: " + job.state); changed = true }
                if let output = job.output.map({String($0.prefix(8192))}), output != run.lastOutput {
                    run.lastOutput = output
                    event(&run, job.state, "Worker output updated"); changed = true
                }
            }
            state.runs[id] = run
        }
        if changed { try save() }
    }
    func recover(_ nodes: NodeCoordinator) async {
        guard storageHealthy else {return}
        for id in Array(state.runs.keys) {
            if var run = state.runs[id], run.status == "approval_recording" {
                if let permissionID = run.permissionID { try? await broker?.revoke(id: permissionID) }
                run.permissionID = nil
                run.permissionFingerprint = nil
                event(&run, "pending_approval", "Interrupted approval must be repeated")
                state.runs[id] = run
                try? save()
            }
        }
        for id in state.runs.keys.filter({ state.runs[$0]?.status == "dispatching" }) {
            try? await dispatch(id: id, nodes: nodes)
        }
    }
    func cancel(id: String, nodes: NodeCoordinator) async throws {
        try requireStorage()
        guard var run = state.runs[id] else { throw Failure.missing }
        if run.status == "pending_approval" {
            event(&run, "cancelled", "Cancelled before dispatch"); state.runs[id] = run; try save(); return
        }
        guard ["queued","running"].contains(run.status) else { throw Failure.conflict }
        _ = try await nodes.cancel(id)
        try await sync(nodes)
    }
    private func item(_ id: String, _ title: String, _ subtitle: String, _ status: String? = nil,
                      destination: String? = nil, actions: [[String:String]] = [], text: String? = nil) -> [String:Any] {
        var value: [String:Any] = ["id":id,"title":title,"subtitle":subtitle,"actions":actions]
        value["status"] = status; value["destination"] = destination; value["text"] = text
        return value
    }
    private func action(_ id: String, _ title: String, _ scope: String, _ confirmation: String) -> [String:String] {
        ["id":id,"title":title,"scope":scope,"confirmation":confirmation]
    }
    private func section(_ id: String, _ title: String, _ items: [[String:Any]]) -> [String:Any] {
        ["id":id,"title":title,"items":items]
    }
    private func hunterKey(node: String, id: String) -> String {
        SHA256.hash(data: Data((node + "\0" + id).utf8)).map { String(format:"%02x", $0) }.joined()
    }
    private func hunterEntries(_ snapshot: NodeSnapshot) -> [(String, [String:Any])] {
        var result: [(String, [String:Any])] = []
        for node in snapshot.nodes.keys.sorted() {
            guard let job = snapshot.jobs.values.filter({ $0.node == node && $0.operation == "hunter.list" && $0.state == "succeeded" })
                .sorted(by: { $0.createdAt > $1.createdAt }).first,
                let output = job.output, let data = output.data(using: .utf8),
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
                let entries = obj["entries"] as? [[String:Any]] else { continue }
            for entry in entries {
                if let id = entry["id"] as? String { result.append((hunterKey(node:node,id:id),entry)) }
            }
        }
        return result
    }
    func hunterRefresh(node: String, nodes: NodeCoordinator) async throws -> String {
        try requireStorage()
        return try await nodes.submit(node: node, operation: "hunter.list").id
    }
    func hunterReview(id: String, decision: String, nodes: NodeCoordinator) async throws {
        try requireStorage()
        let snapshot = await nodes.view()
        guard ["saved","dismissed"].contains(decision), hunterEntries(snapshot).contains(where: { $0.0 == id }) else {
            throw Failure.missing
        }
        var reviews = state.hunterReviews ?? [:]
        reviews[id] = decision
        state.hunterReviews = reviews
        try save()
    }

    private func cloudSources(_ snapshot: NodeSnapshot) -> [(String,String,String,String)] {
        var sources: [(String,String,String,String)] = []
        for node in snapshot.nodes.values.sorted(by: { $0.id < $1.id }) {
            for (provider, operation) in [("codespaces","cloud.github.inventory"),("colab","cloud.inventory"),("kaggle","cloud.inventory")]
                where node.capabilities.contains(operation) {
                sources.append(("cloud." + node.id + "." + provider, node.id, provider, operation))
            }
        }
        return sources
    }

    func cloudRefresh(id: String, nodes: NodeCoordinator) async throws -> String {
        try requireStorage()
        let snapshot = await nodes.view()
        guard let source = cloudSources(snapshot).first(where: { $0.0 == id }) else { throw Failure.missing }
        if let existing = snapshot.jobs.values.first(where: {
            $0.node == source.1 && $0.operation == source.3 && ["queued","running"].contains($0.state)
        }) { return existing.id }
        return try await nodes.submit(node: source.1, operation: source.3).id
    }

    /// Only inventory job metadata, scoped to a registered cloud source.
    func cloudStopPlan(sourceID:String,name:String,nodes:NodeCoordinator) async throws -> [String:Any] {
        try requireStorage()
        let snapshot=await nodes.view()
        guard let source=cloudSources(snapshot).first(where:{$0.0==sourceID && $0.2=="codespaces"}),
              NodeScheduler.select(snapshot:snapshot,operation:"cloud.github.stop",
                 requirements:NodeRequirements(eligibleNodes:[source.1]))==source.1,
              let inventoryJob=snapshot.jobs.values.filter({$0.node==source.1 && $0.operation==source.3})
                  .max(by:{$0.createdAt<$1.createdAt}),
              inventoryJob.state=="succeeded", (0..<300).contains(Date().timeIntervalSince(inventoryJob.createdAt)),
              let inventory=CodespaceInventory.parse(inventoryJob.output),
              let space=inventory.spaces.first(where:{$0.name==name}),
              let repo=space.repository,space.state?.lowercased()=="available" else {throw Failure.unavailable}
        pruneUnusedPlans()
        guard state.plans.count<1000 else {throw Failure.conflict}
        let limits=["cost":"0","minutes":"1","workers":"1","approval":"ask","context":"cloud-stop"]
        let plan=Plan(id:UUID().uuidString,goal:"Stop Codespace "+space.name+" ("+repo+")",boundaries:limits,
                      node:source.1,operation:"cloud.github.stop",expires:Date().addingTimeInterval(120),
                      cloudStop:["name":space.name,"repository":repo])
        state.plans[plan.id]=plan
        try save()
        return ["id":plan.id,"goal":plan.goal,"boundaries":limits,"steps":steps(plan),
                "summary":"Stop this existing Codespace. Running processes may be interrupted. No new compute.",
                "expiresAt":ISO8601DateFormatter().string(from:plan.expires)]
    }

    func isCloudStopPlan(_ id:String)->Bool {state.plans[id]?.cloudStop != nil}
    func isCloudStopRun(_ id:String)->Bool {state.runs[id]?.plan.cloudStop != nil}

    func cloudJob(sourceID:String,jobID:String,nodes:NodeCoordinator) async throws -> [String:String] {
        guard UUID(uuidString:jobID) != nil else { throw Failure.invalid }
        let snapshot=await nodes.view()
        guard let source=cloudSources(snapshot).first(where:{$0.0==sourceID}),
              let job=snapshot.jobs[jobID],job.node==source.1,job.operation==source.3 else { throw Failure.missing }
        var result=["jobId":job.id,"sourceId":sourceID,"status":job.state]
        if job.state=="succeeded",let output=job.output,output.utf8.count<=1048576,
           let data=output.data(using:.utf8),
           let json=try? JSONSerialization.jsonObject(with:data) as? [String:Any],
           let entry=json[source.2] as? [String:Any],let state=entry["state"] as? String {
            result["inventoryState"]=String(state.prefix(128))
        }
        return result
    }

    func readStorage(source: String, fields: [String:String], nodes: NodeCoordinator) async throws -> String {
        try requireStorage()
        guard Set(fields.keys) == Set(["path"]), let path = fields["path"], !path.isEmpty,
              path.utf8.count <= 1024, !path.hasPrefix("/"), !path.contains(":"),
              !path.utf8.contains(92), !path.utf8.contains(0),
              path.split(separator: "/").allSatisfy({ !$0.hasPrefix(".") }) else { throw Failure.invalid }
        let snapshot = await nodes.view()
        for node in snapshot.nodes.values {
            for op in node.capabilities where op.hasPrefix("storage.read.") {
                let name = String(op.dropFirst("storage.read.".count))
                if node.id + "." + name == source {
                    return try await nodes.submit(node:node.id,operation:op,parameters:["path":path]).id
                }
            }
        }
        throw Failure.missing
    }

    func storageJob(_ id: String, nodes: NodeCoordinator) async throws -> [String:Any] {
        let snapshot = await nodes.view()
        guard let job = snapshot.jobs[id], job.operation.hasPrefix("storage.read.") else { throw Failure.missing }
        let artifacts = snapshot.artifacts?[id] ?? []
        return ["id":id,"status":job.state,"artifacts":artifacts.map {
            ["name":$0.name,"bytes":$0.bytes,"sha256":$0.sha256] as [String:Any]
        }]
    }

    func storageArtifact(_ id: String, name: String, nodes: NodeCoordinator) async throws -> Data {
        let snapshot = await nodes.view()
        guard let job = snapshot.jobs[id], job.operation.hasPrefix("storage.read."),
              job.state == "succeeded", name == "download.bin" else { throw Failure.missing }
        return try await nodes.retrieve(job:id,name:name)
    }

    func browse(source: String, fields: [String:String], nodes: NodeCoordinator) async throws -> String {
        try requireStorage()
        let path = fields["path"] ?? ""
        let cursor = fields["cursor"] ?? "0"
        guard Set(fields.keys).isSubset(of: ["path","cursor"]), path.utf8.count <= 1024,
              !path.hasPrefix("/"), !path.utf8.contains(92), !path.utf8.contains(0), !path.contains(":"),
              !path.split(separator: "/").contains(".."),
              let offset = Int(cursor), (0...100000).contains(offset) else { throw Failure.invalid }
        let snapshot = await nodes.view()
        for node in snapshot.nodes.values {
            for operation in node.capabilities where operation.hasPrefix("storage.list.") {
                let name = String(operation.dropFirst("storage.list.".count))
                if node.id + "." + name == source {
                    let job = try await nodes.submit(node: node.id, operation: operation, parameters: ["path":path,"cursor":cursor])
                    return job.id
                }
            }
        }
        throw Failure.missing
    }

    private func workspace(_ id: String, snapshot: NodeSnapshot) throws -> String {
        guard let node = snapshot.nodes.values.sorted(by: { $0.id < $1.id }).first(where: {
            $0.capabilities.contains("agent.opencode." + id)
        }) else { throw Failure.missing }
        return node.id
    }

    func inspectWorkspace(id: String, fields: [String:String], nodes: NodeCoordinator) async throws -> String {
        try requireStorage()
        guard Set(fields.keys).isSubset(of:["view","path","revision","decision"]),
              let view = fields["view"], ["files","changes","review"].contains(view) else { throw Failure.invalid }
        if view == "review" {
            guard let rev = fields["revision"], rev.count == 64, rev.allSatisfy({ $0.isHexDigit }),
                  ["approve","request-edits"].contains(fields["decision"] ?? "") else { throw Failure.invalid }
        }
        if let path = fields["path"] {
            guard path.utf8.count <= 1024, !path.hasPrefix("/"), !path.contains(":"),
                  !path.utf8.contains(92), !path.utf8.contains(0),
                  path.split(separator:"/").allSatisfy({ !$0.hasPrefix(".") }) else { throw Failure.invalid }
        }
        let snapshot = await nodes.view()
        let node = try workspace(id,snapshot:snapshot)
        guard snapshot.nodes[node]?.capabilities.contains("workspace.inspect." + id) == true else { throw Failure.unavailable }
        return try await nodes.submit(node:node,operation:"workspace.inspect." + id,parameters:fields).id
    }

    func workspaceJob(_ id: String, nodes: NodeCoordinator) async throws -> [String:Any] {
        let snapshot = await nodes.view()
        guard let job = snapshot.jobs[id], job.operation.hasPrefix("workspace.inspect."),
              let view = job.parameters?["view"] else { throw Failure.missing }
        var result: [String:Any] = ["id":id,"workspace":String(job.operation.dropFirst("workspace.inspect.".count)),
                                    "view":view,"status":job.state]
        if job.state == "succeeded", let data = job.output?.data(using:.utf8),
           let output = try? JSONSerialization.jsonObject(with:data) as? [String:Any] { result["result"] = output }
        return result
    }

    func workspaceJobScope(_ id: String, nodes: NodeCoordinator) async throws -> String {
        let snapshot = await nodes.view()
        guard let job = snapshot.jobs[id], job.operation.hasPrefix("workspace.inspect."),
              let view = job.parameters?["view"] else { throw Failure.missing }
        return view == "files" ? "work-files:read" : "work-changes:read"
    }

    func contextSet(id: String, fields: [String:String], nodes: NodeCoordinator) async throws -> [String:Any] {
        try requireStorage()
        let snapshot = await nodes.view()
        _ = try workspace(id,snapshot:snapshot)
        guard let policy = fields["policy"], ["workspace","none"].contains(policy),
              let revision = Int(fields["revision"] ?? ""), revision == (state.contextPolicies?[id]?.revision ?? 0) else { throw Failure.conflict }
        var policies = state.contextPolicies ?? [:]
        policies[id] = ContextPolicy(policy:policy,revision:revision+1)
        state.contextPolicies = policies
        try save()
        return ["id":id,"revision":revision+1,"policy":policy]
    }

    func resource(_ name: String, id: String?, nodes: NodeCoordinator, modelIDs: [String] = [], modelHealth: [String:String] = [:], modelUsage: [String:ProviderObservation] = [:]) async throws -> [String:Any] {
        try await sync(nodes)
        let snapshot = await nodes.view()
        let states = await nodes.nodeStates()
        var sections: [[String:Any]] = []
        var actions: [[String:String]] = []
        var values: [[String:String]] = []
        var title = name
        func value(_ label: String, _ value: String) { values.append(["label":label,"value":value]) }
        switch name {
        case "runs", "approvals":
            let runs = state.runs.values.filter { name == "runs" || $0.status == "pending_approval" }
                .sorted { $0.id < $1.id }.filter { id == nil || $0.id == id }
            if id != nil && runs.isEmpty { throw Failure.missing }
            let items = runs.map { run -> [String:Any] in
                var actions: [[String:String]] = []
                if run.status == "pending_approval" {
                    actions = [action("approve","Allow once","approvals:decide","Allow this exact run once?"),
                               action("deny","Deny","approvals:decide","Deny this run?")]
                } else if ["queued","running"].contains(run.status) {
                    actions = [action("cancel","Cancel","runs:cancel","Cancel this run?")]
                }
                return item(run.id, run.plan.goal, run.plan.node + " · " + run.plan.operation, run.status,
                            destination: "runDetail", actions: actions, text: run.lastOutput)
            }
            title = name == "runs" ? "Runs" : "Approvals"
            sections = [section(name, title, items)]
        case "mesh", "node-paths", "workspaces", "agents":
            var items: [[String:Any]] = []
            var codespaceSection:[String:Any]?
            for node in snapshot.nodes.values.sorted(by: { $0.id < $1.id }) {
                if name == "mesh" || name == "node-paths" {
                    if id == nil || id == node.id {
                        let path = node.connection ?? "Unknown path"
                        let latency = node.latencyMs.map { String(format:"%.0f ms", $0) } ?? "Latency unknown"
                        let detail = name == "node-paths" ? path + " - " + latency : node.cpu + " - " + node.gpu
                        items.append(item(node.id,node.id,detail,states[node.id], destination:"nodePaths"))
                        if id == node.id {
                            value("Connection",path); value("Latency",latency)
                            value("Last seen",ISO8601DateFormatter().string(from:node.updatedAt))
                            let assigned=snapshot.jobs.values.filter{$0.node==node.id}
                            value("Maintenance",node.draining==true ? "Draining" : "Normal")
                            value("Queued jobs",String(assigned.filter{$0.state=="queued"}.count))
                            value("Active jobs",String(assigned.filter{["running","cancellation_requested"].contains($0.state)}.count))
                            value("Uncertain jobs",String(assigned.filter{$0.state=="degraded"}.count))
                            value("Memory",String(node.memoryBytes))
                            value("Available memory",node.availableMemoryBytes.map(String.init) ?? "Unknown")
                            value("Storage",String(node.storageBytes))
                            value("Free storage",node.freeStorageBytes.map(String.init) ?? "Unknown")
                            value("CPU utilization",node.cpuPercent.map { String(format:"%.0f%%",$0) } ?? "Unknown")
                            value("Battery",node.batteryPercent.map { String(format:"%.0f%%",$0) } ?? "Unknown")
                        }
                    }
                } else {
                    for op in node.capabilities where op.hasPrefix("agent.opencode.") {
                        let workspace = String(op.dropFirst("agent.opencode.".count))
                        if id != nil && id != workspace { continue }
                        items.append(item(workspace, name == "agents" ? "OpenCode" : workspace,
                            node.id + " · " + op, states[node.id], destination:"context"))
                    }
                }
            }
            if name == "mesh" || name == "node-paths" {
                var cloudItems: [[String:Any]] = []
                for (key,node,provider,operation) in cloudSources(snapshot) where id == nil || id == key {
                    let job = snapshot.jobs.values.filter { $0.node == node && $0.operation == operation }
                        .sorted { $0.createdAt > $1.createdAt }.first
                    var status = "unknown"
                    var reason = "Inventory not checked"
                    if states[node] == "offline" || states[node] == "degraded" { status = states[node] ?? "unknown"; reason = "Inventory node unavailable" }
                    else if let job {
                        if ["queued","running"].contains(job.state) { status = job.state; reason = "Checking inventory" }
                        else if job.state == "succeeded", let data = job.output?.data(using: .utf8),
                                let json = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
                                let entry = json[provider] as? [String:Any] {
                            status = entry["state"] as? String ?? "unknown"
                            reason = entry["reason"] as? String ?? "Inventory checked"
                        } else { status = "unavailable"; reason = "Inventory request failed" }
                    }
                    let actions = ["online","busy"].contains(states[node] ?? "") ? [action("cloud-refresh","Refresh inventory","mesh:read","Check cloud authentication and inventory?")] : []
                    cloudItems.append(item(key,provider,node + " · " + reason,status,destination:"nodePaths",actions:actions))
                    if id == key {
                        value("Inventory node",node); value("Execution","Not enabled"); value("Inventory status",status)
                        if provider=="codespaces" {
                            value("Stop capability",snapshot.nodes[node]?.capabilities.contains("cloud.github.stop")==true ? "Registered" : "Not registered")
                        }
                        if let job { value("Inventory request created",ISO8601DateFormatter().string(from:job.createdAt)) }
                        if provider=="codespaces",job?.state=="succeeded",
                           let inventory=CodespaceInventory.parse(job?.output) {
                            if let count=inventory.total { value("Reported Codespaces",String(count)) }
                            value("Inventory coverage",inventory.truncated ? "Partial" : "Returned list")
                            codespaceSection=section("codespaces","Reported Codespaces",inventory.spaces.map {
                                item($0.name,$0.name,$0.repository ?? "Repository not reported",$0.state ?? "unknown")
                            })
                        }
                    }
                }
                items.append(contentsOf: cloudItems)
            }
            if id != nil && items.isEmpty { throw Failure.missing }
            sections = [section(name, name, items)]
            if let codespaceSection { sections.append(codespaceSection) }
        case "work-files", "work-changes", "work-terminal", "context", "install-review":
            let contexts = Set(snapshot.nodes.values.flatMap { $0.capabilities.filter { $0.hasPrefix("agent.opencode.") }.map { String($0.dropFirst("agent.opencode.".count)) } })
            if let id, !contexts.contains(id) { throw Failure.missing }
            for context in contexts.sorted() where id == nil || id == context {
                let node = try workspace(context,snapshot:snapshot)
                if name == "context" {
                    let policy = state.contextPolicies?[context]
                    sections.append(section(context,"Context", [item(context,context,policy?.policy ?? "workspace",
                        "revision " + String(policy?.revision ?? 0), actions:[action("context-set","Set context policy","context:write","Change context policy?")])]))
                    if id != nil { value("Policy",policy?.policy ?? "workspace"); value("Revision",String(policy?.revision ?? 0)) }
                } else if name == "work-terminal" {
                    let runs = state.runs.values.filter { $0.plan.boundaries["context"] == context && $0.lastOutput != nil }
                    sections.append(section(context,"Run output",runs.map { item($0.id,$0.plan.goal,$0.plan.node,$0.status,text:$0.lastOutput) }))
                } else if name == "install-review" {
                    sections.append(section(context,"Installation", [item(context,"OpenCode",node,"registered",text:"Installation and removal are not supported by this worker.")]))
                } else {
                    let view = name == "work-files" ? "files" : "changes"
                    let jobs = snapshot.jobs.values.filter {
                        $0.node == node && $0.operation == "workspace.inspect." + context && $0.parameters?["view"] == view
                    }.sorted { $0.createdAt > $1.createdAt }
                    var items: [[String:Any]] = []
                    if let job = jobs.first {
                        var available: [[String:String]] = []
                        if view == "changes", job.state == "succeeded", let data = job.output?.data(using:.utf8),
                           let result = try? JSONSerialization.jsonObject(with:data) as? [String:Any], result["revision"] is String {
                            available = [action("workspace-review","Review revision","work-changes:write","Review the current patch revision?")]
                        }
                        items.append(item(context,context,node,job.state,actions:available,text:job.output))
                    } else { items.append(item(context,context,node,"not_checked")) }
                    if snapshot.nodes[node]?.capabilities.contains("workspace.inspect." + context) == true {
                        let inspect = action("workspace-inspect","Inspect " + view,name + ":read","Inspect registered workspace?")
                        if items.isEmpty { items.append(item(context,context,node,"not_checked",actions:[inspect])) }
                        else { items[0]["actions"] = (items[0]["actions"] as? [[String:String]] ?? []) + [inspect] }
                    }
                    if view == "changes", let review = snapshot.jobs.values.filter({
                        $0.node == node && $0.operation == "workspace.inspect." + context && $0.parameters?["view"] == "review" && $0.state == "succeeded"
                    }).sorted(by:{ $0.createdAt > $1.createdAt }).first {
                        items.append(item(review.id,"Revision review",context,review.state,text:review.output))
                    }
                    sections.append(section(context,view,items))
                }
            }
        case "recipes":
            title = "Recipes"
            let recipes = (state.recipes ?? [:]).values.filter { id == nil || $0.id == id }.sorted { $0.name < $1.name }
            if id != nil && recipes.isEmpty { throw Failure.missing }
            sections = [section("recipes",title,recipes.map { recipe in
                item(recipe.id,recipe.name,recipe.boundaries["context"] ?? "Unknown workspace","saved",
                     actions:[action("recipe-use","Propose run","runs:plan","Resolve this recipe?"),
                              action("recipe-delete","Delete","recipes:write","Delete this recipe?")],
                     text:recipe.goal)
            })]
            if let id, let recipe = state.recipes?[id] { value("Revision",String(recipe.revision)) }
            actions = [action("recipe-save","Create recipe","recipes:write","Save this recipe?")]
        case "automations":
            title = "Automations"
            let automations = (state.automations ?? [:]).values.filter { id == nil || $0.id == id }.sorted { $0.name < $1.name }
            if id != nil && automations.isEmpty { throw Failure.missing }
            sections = [section("automations",title,automations.map { automation in
                item(automation.id,automation.name,"Every " + String(automation.minutes) + " minutes",
                     automation.enabled ? automation.lastStatus : "disabled",
                     actions:[action("automation-disable","Disable","automations:write","Disable this schedule?"),
                              action("automation-enable","Enable","automations:write","Enable this schedule?"),
                              action("automation-run","Propose now","runs:plan","Propose this recipe now?")],
                     text:automation.lastStatus)
            })]
            if let id, let automation = state.automations?[id] { value("Revision",String(automation.revision)) }
            actions = [action("automation-save","Create automation","automations:write","Save this schedule?")]
        case "hunter":
            title = "Hunter inbox"
            let entries = hunterEntries(snapshot)
            let items = entries.filter { id == nil || $0.0 == id }.map { key, entry -> [String:Any] in
                let title = entry["title"] as? String ?? "Untitled"
                let source = entry["source"] as? String ?? "Unknown source"
                let price = entry["price"] as? String ?? "Unknown price"
                let url = entry["url"] as? String
                let status = state.hunterReviews?[key] ?? "needs_review"
                let actions = [action("hunter-save","Save","hunter:review","Save this finding?"),
                               action("hunter-dismiss","Dismiss","hunter:review","Dismiss this finding?")]
                return item(key,title,source + " - " + price,status,actions:actions,text:url)
            }
            if id != nil && items.isEmpty { throw Failure.missing }
            let sources = snapshot.nodes.values.filter { $0.capabilities.contains("hunter.list") }.map {
                item($0.id,$0.id,"Local Hunter database",states[$0.id],
                     actions:[action("hunter-refresh","Refresh","hunter:read","Read latest Hunter records?")])
            }
            sections = [section("findings","Findings",items),section("sources","Sources",sources)]
        case "storage":
            title = "Storage"
            var sources: [String] = []
            var entries: [[String:Any]] = []
            for node in snapshot.nodes.values.sorted(by: { $0.id < $1.id }) {
                for op in node.capabilities.sorted() where op.hasPrefix("storage.list.") {
                    let source = String(op.dropFirst("storage.list.".count))
                    let key = node.id + "." + source
                    sources.append(key)
                    if id == nil || id == key {
                        let jobs = snapshot.jobs.values.filter { $0.node == node.id && $0.operation == op }
                            .sorted { $0.createdAt > $1.createdAt }
                        var actions = [action("storage-browse","Browse","storage:read","Read this directory?")]
                        if node.capabilities.contains("storage.read." + source) {
                            actions.append(action("storage-read","Download file","storage:read","Read the selected file, up to 1 MiB?"))
                        }
                        let access = node.capabilities.contains("storage.write." + source) ? "Writable" : "Read-only"
                        entries.append(item(key,source,node.id + " - " + access,jobs.first?.state ?? states[node.id],
                                            actions:actions, text:jobs.first?.output))
                    }
                }
            }
            if let id, !sources.contains(id) { throw Failure.missing }
            sections = [section("storage","Registered sources",entries)]
        case "telemetry":
            title = "MIATA"
            #if canImport(UIKit)
            let device = await MainActor.run { () -> (String,String) in
                UIDevice.current.isBatteryMonitoringEnabled = true
                let level = UIDevice.current.batteryLevel
                let power = level >= 0 ? "\(Int(level * 100))%" : "Unknown"
                let charging = UIDevice.current.batteryState == .charging ? "charging" :
                    (UIDevice.current.batteryState == .full ? "full" : (UIDevice.current.batteryState == .unplugged ? "unplugged" : "unknown"))
                return (power + " · " + charging, String(describing: ProcessInfo.processInfo.thermalState))
            }
            value("Power",device.0); value("Thermal state",device.1)
            #else
            value("Power","Unknown"); value("Thermal state","Unknown")
            #endif
            value("Runtime","Running")
            value("Online nodes",String(states.values.filter { $0 == "online" || $0 == "busy" }.count))
            value("Pending approvals",String(state.runs.values.filter { $0.status == "pending_approval" }.count))
            value("Active runs",String(state.runs.values.filter { ["queued","running","dispatching"].contains($0.status) }.count))
            value("Model allowance","Unknown")
            sections = [section("health","Health",[])]
        case "permissions":
            title = "Permissions"
            let contexts = Set(snapshot.nodes.values.flatMap { $0.capabilities.filter { $0.hasPrefix("agent.opencode.") }.map { String($0.dropFirst("agent.opencode.".count)) } })
                .union((state.permissionRules ?? [:]).keys)
            let rules = contexts.sorted().filter { id == nil || $0 == id }
            if id != nil && rules.isEmpty { throw Failure.missing }
            sections = [section("permissions","Workspace execution",rules.map { context in
                let rule = state.permissionRules?[context]
                return item(context,context,"OpenCode execution",rule?.decision ?? "ask",
                    actions:[action("permission-set","Set permission","permissions:write","Change workspace execution permission?")],
                    text:"Revision " + String(rule?.revision ?? 0))
            })]
            value("Default","Ask for each run")
        case "limits":
            title = name
            value("Paid routes","Blocked in run planner"); value("Workers","1"); value("Runtime","1–5 minutes")
            value("Approval","Required before dispatch")
            sections = [section(name,name,[])]
        case "models":
            title = "Models"
            value("Routing",modelIDs.contains("miata/auto") ? "MIATA Auto available for chat and cloud" : "Automatic route unavailable")
            value("Desktop agent",modelIDs.contains("codex/gpt-6-luna") ? "Codex route configured" : "Codex route unavailable")
            value("Allowance","Provider-specific; not verified here")
            value("Gateway catalogue",String(modelIDs.count)+" routes")
            let ranked=modelIDs.sorted { a,b in
                func priority(_ model:String)->Int {
                    if model=="miata/auto" {return 0}
                    if model.hasPrefix("combo/") {return 1}
                    if model.hasPrefix("codex/") {return 2}
                    return 3
                }
                return priority(a)==priority(b) ? a<b : priority(a)<priority(b)
            }
            let models = ranked.filter { id == nil || $0.replacingOccurrences(of: "/", with: "_") == id }.prefix(100)
            if id != nil && models.isEmpty { throw Failure.missing }
            if let model = models.first, id != nil, let observation = modelUsage[model] {
                value("Last request",ISO8601DateFormatter().string(from:observation.timestamp))
                value("Last status",observation.status)
                value("Latency ms",String(observation.elapsedMs))
                value("Input tokens",observation.inputTokens.map(String.init) ?? "Unknown")
                value("Output tokens",observation.outputTokens.map(String.init) ?? "Unknown")
            }
            sections = [section("models","Configured routes (up to 100)",models.map {
                item($0.replacingOccurrences(of: "/", with: "_"), $0, "Catalogue entry · live health unknown", "unverified")
            })]
        default: throw Failure.missing
        }
        if ["runs","approvals"].contains(name),let id,let run=state.runs[id],
           let target=run.plan.cloudStop,let space=target["name"],let repo=target["repository"] {
            let outcome=CloudStopOutcome.inspect(node:run.plan.node,name:space,repository:repo,
                job:snapshot.jobs[id],snapshot:snapshot)
            value("Lifecycle action","Stop Codespace")
            value("Codespace",space)
            value("Repository",repo)
            value("Cloud source","cloud."+run.plan.node+".codespaces")
            value("Lifecycle request",outcome.request)
            value("Shutdown observation",outcome.observation)
            if let observedAt=outcome.observedAt {
                value("Observation request created",ISO8601DateFormatter().string(from:observedAt))
            }
        }
        var result: [String:Any] = ["title":title,"values":values,"sections":sections,"actions":actions]
        if name == "runs", let id, let run = state.runs[id] {
            result["goal"] = run.plan.goal
            result["boundaries"] = run.plan.boundaries
            result["status"] = run.status
            let artifacts = snapshot.artifacts?[id] ?? []
            if !artifacts.isEmpty {
                sections.append(section("artifacts","Artifacts",artifacts.map {
                    item($0.name,$0.name,String($0.bytes) + " bytes · SHA-256 " + $0.sha256,$0.kind,
                         destination:"artifact")
                }))
                result["sections"] = sections
            }
        }
        return result
    }
    func artifact(run: String, name: String, nodes: NodeCoordinator) async throws -> Data {
        guard state.runs[run] != nil else { throw Failure.missing }
        return try await nodes.retrieve(job:run,name:name)
    }
    func events(id: String, after: String?, nodes: NodeCoordinator) async throws -> [Event] {
        try await sync(nodes)
        guard let run = state.runs[id] else { throw Failure.missing }
        let index:Int
        if let after {
            guard let parsed=Int(after),String(parsed)==after else {throw Failure.invalid}
            index=parsed
        } else {index=0}
        guard index >= 0, index <= run.events.count else { throw Failure.invalid }
        return Array(run.events.dropFirst(index))
    }
    func terminal(_ id: String) -> Bool {
        guard let run = state.runs[id] else { return true }
        return ["succeeded","failed","cancelled","denied","expired","degraded"].contains(run.status)
    }
}

extension HotwireControl {
    struct PermissionRule: Codable, Equatable {
        var decision: String
        var revision: Int
        var updated: Date
    }
    // An explicit per-workspace permission and local node capability are both required.
    func miataWorkspaceAllowed(_ context:String)->Bool {
        storageHealthy && state.permissionRules?[context]?.decision != "deny" && state.contextPolicies?[context]?.policy != "none"
    }
    func permissionSet(context: String, fields: [String:String], nodes: NodeCoordinator) async throws -> [String:Any] {
        try requireStorage()
        guard let decision = fields["decision"], ["ask","deny"].contains(decision),
              let revision = Int(fields["revision"] ?? ""), !context.isEmpty, context.count <= 64,
              context.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }) else { throw Failure.invalid }
        let snapshot = await nodes.view()
        guard snapshot.nodes.values.contains(where: { $0.capabilities.contains("agent.opencode." + context) }) else { throw Failure.missing }
        var rules = state.permissionRules ?? [:]
        guard (rules[context]?.revision ?? 0) == revision else { throw Failure.conflict }
        rules[context] = PermissionRule(decision:decision,revision:revision + 1,updated:Date())
        state.permissionRules = rules
        try save()
        return ["status":decision,"revision":revision + 1]
    }
    struct Recipe: Codable, Equatable {
        var id: String
        var name: String
        var goal: String
        var boundaries: [String:String]
        var revision: Int
    }
    struct Automation: Codable, Equatable {
        var id: String
        var name: String
        var recipeId: String
        var minutes: Int
        var enabled: Bool
        var next: Date
        var lastStatus: String
        var revision: Int
        var history: [String]
    }
    private func validRecipe(goal: String, limits: [String:String]) -> Bool {
        guard !goal.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, goal.utf8.count <= 4096,
              Set(limits.keys) == Set(["cost","minutes","workers","approval","context"]),
              limits["cost"] == "0", limits["workers"] == "1", limits["approval"] == "ask",
              let minutes = Int(limits["minutes"] ?? ""), (1...5).contains(minutes),
              let context = limits["context"], !context.isEmpty, context.count <= 64 else { return false }
        return context.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }
    }
    func workflowAction(_ action: String, id: String, fields: [String:String], nodes: NodeCoordinator) async throws -> [String:Any] {
        try requireStorage()
        var recipes = state.recipes ?? [:]
        var automations = state.automations ?? [:]
        switch action {
        case "recipe-save":
            let keys = ["cost","minutes","workers","approval","context"]
            let limits = Dictionary(uniqueKeysWithValues: keys.compactMap { key in fields[key].map { (key,$0) } })
            guard let name = fields["name"], !name.isEmpty, name.utf8.count <= 100,
                  let goal = fields["goal"], validRecipe(goal:goal, limits:limits), (id.isEmpty ? recipes.count < 200 : true) else { throw Failure.invalid }
            if !id.isEmpty {
                guard let previous = recipes[id], fields["revision"] == String(previous.revision) else { throw Failure.conflict }
            }
            let key = id.isEmpty ? UUID().uuidString : id
            let revision = (recipes[key]?.revision ?? 0) + 1
            recipes[key] = Recipe(id:key,name:name,goal:goal,boundaries:limits,revision:revision)
            state.recipes = recipes; try save()
            return ["id":key,"revision":revision]
        case "recipe-delete":
            guard let recipe = recipes[id], fields["revision"] == String(recipe.revision),
                  !automations.values.contains(where: { $0.recipeId == id }) else { throw Failure.conflict }
            recipes[id] = nil; state.recipes = recipes; try save()
            return ["status":"deleted"]
        case "recipe-use":
            guard let recipe = recipes[id] else { throw Failure.missing }
            return try await propose(goal:recipe.goal, boundaries:recipe.boundaries, nodes:nodes)
        case "automation-save":
            guard let name = fields["name"], !name.isEmpty, name.utf8.count <= 100,
                  let recipe = fields["recipeId"], recipes[recipe] != nil,
                  let minutes = Int(fields["minutes"] ?? ""), (5...10080).contains(minutes),
                  let enabled = fields["enabled"], ["true","false"].contains(enabled),
                  (id.isEmpty ? automations.count < 200 : true) else { throw Failure.invalid }
            if !id.isEmpty {
                guard let old = automations[id], fields["revision"] == String(old.revision) else { throw Failure.conflict }
            }
            let key = id.isEmpty ? UUID().uuidString : id
            let old = automations[key]
            automations[key] = Automation(id:key,name:name,recipeId:recipe,minutes:minutes,enabled:enabled == "true",
                next:Date().addingTimeInterval(Double(minutes * 60)),lastStatus:"scheduled",
                revision:(old?.revision ?? 0) + 1,history:old?.history ?? [])
            state.automations = automations; try save()
            return ["id":key]
        case "automation-enable", "automation-disable":
            guard var entry = automations[id], fields["revision"] == String(entry.revision) else { throw Failure.conflict }
            entry.enabled = action == "automation-enable"
            entry.revision += 1
            entry.next = Date().addingTimeInterval(Double(entry.minutes * 60))
            entry.lastStatus = entry.enabled ? "scheduled" : "disabled"
            automations[id] = entry; state.automations = automations; try save()
            return ["status":entry.lastStatus]
        case "automation-run":
            guard let entry = automations[id], let recipe = recipes[entry.recipeId] else { throw Failure.missing }
            return try await propose(goal:recipe.goal, boundaries:recipe.boundaries, nodes:nodes)
        default: throw Failure.missing
        }
    }
    func tick(nodes: NodeCoordinator, modelAvailable: Bool) async {
        guard storageHealthy else {return}
        guard let entries = state.automations else { return }
        for entry in entries.values where entry.enabled && entry.next <= Date() {
            guard var current = state.automations?[entry.id], current.revision == entry.revision, current.next <= Date() else { continue }
            current.next = Date().addingTimeInterval(Double(current.minutes * 60))
            current.lastStatus = "evaluating"
            state.automations?[entry.id] = current
            guard (try? save()) != nil else { continue }
            var outcome = "unavailable"
            if modelAvailable, let recipe = state.recipes?[entry.recipeId] {
                do {
                    let plan = try await propose(goal:recipe.goal,boundaries:recipe.boundaries,nodes:nodes)
                    let run = try launch(planId:plan["id"] as? String ?? "",boundaries:recipe.boundaries,key:UUID().uuidString)
                    outcome = "pending approval: " + (run["id"] as? String ?? "")
                } catch {}
            }
            if var latest = state.automations?[entry.id], latest.revision == entry.revision {
                latest.lastStatus = outcome
                latest.history = Array((latest.history + [ISO8601DateFormatter().string(from:Date()) + " " + outcome]).suffix(100))
                state.automations?[entry.id] = latest; try? save()
            }
        }
    }
}

struct HotwireEventBody: AsyncBufferedSequence {
    typealias Element = UInt8
    let control: HotwireControl
    let nodes: NodeCoordinator
    let id: String
    let after: String?
    func makeAsyncIterator() -> RouterSSEBody.Iterator {
        let stream = AsyncThrowingStream<Data, Error>(bufferingPolicy:.bufferingOldest(64)) { continuation in
            let task = Task {
                do {
                    var cursor = after
                    for _ in 0..<150 {
                        try Task.checkCancellation()
                        for event in try await control.events(id: id, after: cursor, nodes: nodes) {
                            switch continuation.yield(try JSONEncoder().encode(event) + Data("\n".utf8)) {
                            case .enqueued:
                                cursor=event.id
                            case .dropped:
                                // Never skip a dropped event. Reconnect from the client's last received cursor.
                                throw HotwireControl.Failure.unavailable
                            case .terminated:
                                return
                            @unknown default:
                                throw HotwireControl.Failure.unavailable
                            }
                        }
                        if await control.terminal(id) { break }
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return RouterSSEBody(source: stream).makeAsyncIterator()
    }
}
