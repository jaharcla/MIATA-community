import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

struct NodeReport: Codable, Equatable {
    var id: String
    var capabilities: [String]
    var cpu: String
    var gpu: String
    var memoryBytes: UInt64
    var storageBytes: UInt64
    var updatedAt: Date
    var connection: String? = nil
    var latencyMs: Double? = nil
    var availableMemoryBytes: UInt64? = nil
    var freeStorageBytes: UInt64? = nil
    var cpuPercent: Double? = nil
    var batteryPercent: Double? = nil
    var draining: Bool? = nil
}

struct NodeHeartbeat: Codable {
    var id: String
    var capabilities: [String]
    var cpu: String
    var gpu: String
    var memoryBytes: UInt64
    var storageBytes: UInt64
    var connection: String? = nil
    var latencyMs: Double? = nil
    var availableMemoryBytes: UInt64? = nil
    var freeStorageBytes: UInt64? = nil
    var cpuPercent: Double? = nil
    var batteryPercent: Double? = nil

    var report: NodeReport {
        NodeReport(id: id, capabilities: capabilities, cpu: cpu, gpu: gpu,
                   memoryBytes: memoryBytes, storageBytes: storageBytes, updatedAt: Date(), connection: connection,
                   latencyMs: latencyMs, availableMemoryBytes: availableMemoryBytes, freeStorageBytes: freeStorageBytes,
                   cpuPercent: cpuPercent, batteryPercent: batteryPercent)
    }
}

struct NodeProgress: Codable, Equatable {
    var sequence: Int
    var text: String
}

struct NodeJob: Codable, Equatable {
    var id: String
    var node: String
    var operation: String
    var state: String
    var createdAt: Date
    var leasedAt: Date?
    var output: String?
    var parameters: [String:String]? = nil
    var progressEvents: [NodeProgress]? = nil
    var schedulingRequirements: NodeRequirements? = nil
    var finishedAt: Date? = nil
}

struct NodeSnapshot: Codable {
    var nodes: [String: NodeReport] = [:]
    var jobs: [String: NodeJob] = [:]
    var artifacts: [String: [NodeArtifact]]? = nil
}

struct NodeArtifact: Codable, Equatable {
    var name: String
    var kind: String
    var bytes: Int
    var sha256: String
}

actor NodeCoordinator {
    enum Failure: Error { case invalid, unauthorized, busy, unavailable, missing }
    private let store: KeychainCredentialStore
    private let file: URL
    private let database: NodeSQLiteStore?
    private var snapshot: NodeSnapshot
    private var changeWaiters:[UUID:AsyncStream<Void>.Continuation]=[:]

    init(store: KeychainCredentialStore, file: URL? = nil) {
        self.store = store
        let resolved = file ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("miata-node-ledger.json")
        self.file = resolved
        let dbURL = file.map { $0.appendingPathExtension("sqlite3") } ??
            FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("MIATA",isDirectory:true).appendingPathComponent("nodes.sqlite3")
        do {
            let db = try NodeSQLiteStore(url:dbURL,legacy:resolved)
            snapshot = try db.load()
            database = db
        } catch {
            // Fail closed on storage failure: legacy is readable, but jobs cannot mutate.
            snapshot = (try? JSONDecoder().decode(NodeSnapshot.self,from:Data(contentsOf:resolved))) ?? NodeSnapshot()
            database = nil
        }
    }

    func storageStatus() -> String { database == nil ? "read_only_degraded" : "sqlite_wal" }

    private func persist(_ next: NodeSnapshot) throws {
        guard let database else { throw Failure.unavailable }
        try database.commit(previous:snapshot,next:next)
        let changed = snapshot.jobs != next.jobs || snapshot.nodes != next.nodes
        snapshot = next
        if changed {for waiter in changeWaiters.values {waiter.yield(())}}
    }
    /// Register before suspending so a durable submission cannot be lost between
    /// the initial claim and the notification. Timeouts refresh authorization.
    private func waitForChange(seconds:Double) async {
        guard changeWaiters.count<128,seconds>0,!Task.isCancelled else {return}
        let id=UUID()
        let (stream,continuation)=AsyncStream<Void>.makeStream(bufferingPolicy:.bufferingNewest(1))
        changeWaiters[id]=continuation
        let timer=Task {
            do {try await Task.sleep(nanoseconds:UInt64(min(15,seconds)*1_000_000_000))}
            catch {return}
            continuation.finish()
        }
        defer {timer.cancel();continuation.finish();changeWaiters.removeValue(forKey:id)}
        for await _ in stream {break}
    }
    func claimWaiting(_ node:String,seconds:Double,token:String?=nil) async throws ->NodeJob? {
        if let token {try authenticate(node,token:token)}
        if let job=try claim(node) {return job}
        let deadline=Date().addingTimeInterval(min(10,max(0,seconds)))
        while Date()<deadline,!Task.isCancelled {
            if changeWaiters.count>=128 {return nil}
            await waitForChange(seconds:deadline.timeIntervalSinceNow)
            try Task.checkCancellation()
            if let token {try authenticate(node,token:token)}
            if let job=try claim(node) {return job}
        }
        return nil
    }
    func waitForJob(_ id:String,previous:NodeJob,seconds:Double) async throws {
        guard snapshot.jobs[id]==previous else {return}
        await waitForChange(seconds:seconds)
        try Task.checkCancellation()
    }

    func enroll(_ id: String) throws -> String {
        guard !id.isEmpty, id.utf8.count <= 64,
              id.allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) }) else { throw Failure.invalid }
        guard database != nil else { throw Failure.unavailable }
        let token = try store.credentialOrCreateToken(for: id, scope: "nodeExecution")
        return token
    }

    func authenticate(_ id: String, token: String) throws {
        guard let expected = try store.credential(for: id, scope: "nodeExecution") else { throw Failure.unauthorized }
        let a = Array(expected.utf8), b = Array(token.utf8)
        guard a.count == b.count else { throw Failure.unauthorized }
        var diff: UInt8 = 0
        for i in a.indices { diff |= a[i] ^ b[i] }
        guard diff == 0 else { throw Failure.unauthorized }
    }

    func heartbeat(_ report: NodeReport) throws {
        guard report.capabilities.count <= 100, report.capabilities.allSatisfy({ $0.utf8.count <= 100 }),
              report.cpu.utf8.count <= 256, report.gpu.utf8.count <= 256 else { throw Failure.invalid }
        var next = snapshot
        var report = report
        report.updatedAt = Date()
        report.draining = snapshot.nodes[report.id]?.draining
        next.nodes[report.id] = report
        try persist(next)
    }

    func submit(node: String, operation: String, id: String? = nil, parameters: [String:String]? = nil, schedulingRequirements:NodeRequirements? = nil) throws -> NodeJob {
        if let id, let existing = snapshot.jobs[id] {
            guard existing.node == node, existing.operation == operation, existing.parameters == parameters, existing.schedulingRequirements == schedulingRequirements else { throw Failure.invalid }
            return existing
        }
        if let id, UUID(uuidString: id) == nil { throw Failure.invalid }
        if let parameters, parameters.count > 8 || parameters.values.contains(where: { $0.utf8.count > 4096 }) { throw Failure.invalid }
        guard let report = snapshot.nodes[node], report.draining != true, Date().timeIntervalSince(report.updatedAt) < 120,
              report.capabilities.contains(operation) else { throw Failure.unavailable }
        guard snapshot.jobs.count < 1000 else { throw Failure.busy }
        if let schedulingRequirements {
            guard schedulingRequirements.eligibleNodes == [node],
                  NodeScheduler.select(snapshot:snapshot,operation:operation,requirements:schedulingRequirements)==node else {
                throw Failure.unavailable
            }
        }
        let job = NodeJob(id: id ?? UUID().uuidString, node: node, operation: operation, state: "queued", createdAt: Date(), parameters: parameters,schedulingRequirements:schedulingRequirements)
        var next = snapshot
        next.jobs[job.id] = job
        try persist(next)
        return job
    }

    /// Select and persist in the same actor turn. Never move a job after assignment.
    func schedule(operation:String,requirements:NodeRequirements,id:String) throws -> NodeJob {
        guard requirements.valid, UUID(uuidString:id) != nil, !operation.isEmpty,
              operation.utf8.count <= 100 else { throw Failure.invalid }
        if let existing = snapshot.jobs[id] {
            guard existing.operation == operation, existing.schedulingRequirements == requirements else { throw Failure.invalid }
            return existing
        }
        guard snapshot.jobs.count < 1000 else { throw Failure.busy }
        guard let node = NodeScheduler.select(snapshot:snapshot,operation:operation,requirements:requirements) else { throw Failure.unavailable }
        let job = NodeJob(id:id,node:node,operation:operation,state:"queued",createdAt:Date(),schedulingRequirements:requirements)
        var next = snapshot
        next.jobs[id] = job
        try persist(next)
        return job
    }

    func claim(_ node: String) throws -> NodeJob? {
        var next = snapshot
        var changed = false
        var active = false
        for (id, job) in next.jobs where job.node == node && ["running","cancellation_requested"].contains(job.state) {
            if job.state == "cancellation_requested" {
                // No new work until the node acknowledges cancellation.
                active = true
            } else if let lease = job.leasedAt, Date().timeIntervalSince(lease) > 600 {
                next.jobs[id]?.state = "degraded"
                changed = true
                active = true
            } else { active = true }
        }
        // A lost lease is not proof the old process stopped. Require explicit reconciliation.
        if next.jobs.values.contains(where:{$0.node == node && $0.state == "degraded"}) { active = true }
        if active || next.nodes[node]?.draining == true {
            if changed { try persist(next) }
            return nil
        }
        let job = next.jobs.values.filter { job in
            guard job.node == node, job.state == "queued" else { return false }
            if let requirements = job.schedulingRequirements {
                guard let report = next.nodes[node] else { return false }
                return NodeScheduler.eligible(report,operation:job.operation,requirements:requirements,now:Date())
            }
            return true
        }.sorted { a,b in
            a.createdAt == b.createdAt ? a.id < b.id : a.createdAt < b.createdAt
        }.first
        if let job {
            next.jobs[job.id]?.state = "running"
            next.jobs[job.id]?.leasedAt = Date()
            changed = true
        }
        if changed { try persist(next) }
        return job.flatMap { next.jobs[$0.id] }
    }

    func progress(node: String, id: String, output: String) throws {
        guard output.utf8.count <= 8192, let job = snapshot.jobs[id], job.node == node,
              job.state == "running" else { throw Failure.invalid }
        var next = snapshot
        next.jobs[id]?.output = output
        next.jobs[id]?.leasedAt = Date()
        var events = job.progressEvents ?? []
        if events.last?.text != output {
            events.append(NodeProgress(sequence:(events.last?.sequence ?? 0) + 1,text:output))
            next.jobs[id]?.progressEvents = Array(events.suffix(200))
        }
        try persist(next)
    }

    func finish(node: String, id: String, success: Bool, output: String) throws {
        guard output.utf8.count <= 262144, let job = snapshot.jobs[id], job.node == node,
              ["running", "cancellation_requested"].contains(job.state) else { throw Failure.invalid }
        var next = snapshot
        next.jobs[id]?.state = job.state == "cancellation_requested" ? "cancelled" : (success ? "succeeded" : "failed")
        next.jobs[id]?.output = output
        next.jobs[id]?.finishedAt = Date()
        try persist(next)
    }

    func state(node: String, id: String) throws -> String {
        guard let job = snapshot.jobs[id], job.node == node else { throw Failure.missing }
        return job.state
    }

    private func artifactURL(job: String, name: String) throws -> URL {
        guard let uuid = UUID(uuidString: job), !name.isEmpty, name.utf8.count <= 128,
              name != ".", name != "..",
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }) else { throw Failure.invalid }
        return file.deletingLastPathComponent().appendingPathComponent("miata-node-artifacts", isDirectory: true)
            .appendingPathComponent(uuid.uuidString, isDirectory: true).appendingPathComponent(name)
    }

    func artifact(node: String, job: String, name: String, kind: String, data: Data) throws -> NodeArtifact {
        guard let record = snapshot.jobs[job], record.node == node, record.state == "running",
              ["artifact", "checkpoint", "log"].contains(kind), data.count <= 1_048_576,
              (snapshot.artifacts?[job] ?? []).count < 32,
              !(snapshot.artifacts?[job] ?? []).contains(where: { $0.name == name }) else { throw Failure.invalid }
        let url = try artifactURL(job: job, name: name)
        guard database != nil else { throw Failure.unavailable }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        let item = NodeArtifact(name: name, kind: kind, bytes: data.count,
                                sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        var next = snapshot
        var artifacts = next.artifacts ?? [:]
        artifacts[job, default: []].append(item)
        next.artifacts = artifacts
        try persist(next)
        return item
    }

    func retrieve(job: String, name: String) throws -> Data {
        guard let item = (snapshot.artifacts?[job] ?? []).first(where:{$0.name == name}) else { throw Failure.missing }
        let url = try artifactURL(job:job,name:name)
        let attrs = try FileManager.default.attributesOfItem(atPath:url.path)
        guard let size = attrs[.size] as? NSNumber, size.intValue == item.bytes,
              item.bytes <= 1_048_576 else { throw Failure.invalid }
        let data = try Data(contentsOf:url)
        guard data.count == item.bytes, SHA256.hash(data:data).map({String(format:"%02x",$0)}).joined() == item.sha256 else {
            throw Failure.invalid
        }
        return data
    }

    func nodeStates() -> [String: String] {
        Dictionary(uniqueKeysWithValues: snapshot.nodes.map { id, report in
            let age = Date().timeIntervalSince(report.updatedAt)
            let jobs = snapshot.jobs.values.filter { $0.node == id }
            let state = age > 120 ? "offline" :
                (jobs.contains(where: { $0.state == "degraded" }) ? "degraded" :
                    (report.draining == true ? "draining" : (jobs.contains(where: { ["running", "cancellation_requested"].contains($0.state) }) ? "busy" : "online")))
            return (id, state)
        })
    }

    func cancel(_ id: String) throws -> NodeJob {
        guard let job = snapshot.jobs[id], ["queued", "running"].contains(job.state) else { throw Failure.missing }
        var next = snapshot
        next.jobs[id]?.state = job.state == "queued" ? "cancelled" : "cancellation_requested"
        try persist(next)
        return next.jobs[id]!
    }

    // Administrator must establish that the old worker has actually stopped.
    func reconcile(_ id:String,confirmedStopped:Bool) throws -> NodeJob {
        guard confirmedStopped, let job = snapshot.jobs[id],
              ["degraded","cancellation_requested"].contains(job.state) else { throw Failure.invalid }
        var next = snapshot
        next.jobs[id]?.state = "cancelled"
        try persist(next)
        return next.jobs[id]!
    }

    struct Maintenance:Codable {
        let draining:Bool
        let queued:Int
        let active:Int
        let uncertain:Int
        var ready:Bool {draining && active==0 && uncertain==0}
    }

    // This runs in the same actor as claim and persist: after the drain
    // commit no new lease can be issued, even to an older worker.
    func maintenance(_ node:String,draining:Bool?=nil) throws -> Maintenance {
        guard var report=snapshot.nodes[node] else {throw Failure.missing}
        if let draining,report.draining != draining {
            report.draining=draining
            var next=snapshot
            next.nodes[node]=report
            try persist(next)
        }
        let jobs=snapshot.jobs.values.filter{$0.node==node}
        return Maintenance(draining:report.draining==true,
            queued:jobs.filter{$0.state=="queued"}.count,
            active:jobs.filter{["running","cancellation_requested"].contains($0.state)}.count,
            uncertain:jobs.filter{$0.state=="degraded"}.count)
    }

    func localMaintenanceRows() -> [LocalNodeMaintenance] {
        snapshot.nodes.values.sorted{$0.id<$1.id}.compactMap { report in
            guard let m=try? maintenance(report.id) else {return nil}
            let fresh=(0..<120).contains(Date().timeIntervalSince(report.updatedAt))
            return LocalNodeMaintenance(id:report.id,draining:m.draining,queued:m.queued,
                active:m.active,uncertain:m.uncertain,heartbeatFresh:fresh)
        }
    }

    func localSetMaintenance(_ node:String,draining:Bool) throws {
        if !draining {
            guard let row=localMaintenanceRows().first(where:{$0.id==node}),row.canResume else {throw Failure.unavailable}
        }
        _=try maintenance(node,draining:draining)
    }

    func view() -> NodeSnapshot { snapshot }
}
