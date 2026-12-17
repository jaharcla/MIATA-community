import Foundation

/// Explicit caller-approved candidates; telemetry is a scheduling hint, never authorization.
struct NodeRequirements: Codable, Equatable {
    var eligibleNodes: [String]
    var minimumAvailableMemoryBytes: UInt64? = nil
    var minimumFreeStorageBytes: UInt64? = nil
    var maximumCPUPercent: Double? = nil
    var requiresGPU: Bool? = nil

    var valid: Bool {
        !eligibleNodes.isEmpty && eligibleNodes.count <= 64 &&
        Set(eligibleNodes).count == eligibleNodes.count &&
        eligibleNodes.allSatisfy{!$0.isEmpty && $0.utf8.count <= 64} &&
        (maximumCPUPercent.map{$0.isFinite && (0...100).contains($0)} ?? true)
    }
}

enum NodeScheduler {
    static func eligible(_ node:NodeReport,operation:String,requirements:NodeRequirements,now:Date) -> Bool {
        let age = now.timeIntervalSince(node.updatedAt)
        guard requirements.valid, requirements.eligibleNodes.contains(node.id),
              (0..<120).contains(age), node.capabilities.contains(operation) else { return false }
        if let minimum = requirements.minimumAvailableMemoryBytes {
            guard let available = node.availableMemoryBytes, available <= node.memoryBytes, available >= minimum else { return false }
        }
        if let minimum = requirements.minimumFreeStorageBytes {
            guard let available = node.freeStorageBytes, available <= node.storageBytes, available >= minimum else { return false }
        }
        if let maximum = requirements.maximumCPUPercent {
            guard let cpu = node.cpuPercent, cpu.isFinite, (0...maximum).contains(cpu) else { return false }
        }
        if requirements.requiresGPU == true {
            let gpu = node.gpu.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
            guard !["","none","unknown","n/a","unavailable","cpu"].contains(gpu) else { return false }
        }
        return true
    }

    static func select(snapshot:NodeSnapshot,operation:String,requirements:NodeRequirements,now:Date = Date()) -> String? {
        var blocked = Set<String>()
        var queue:[String:Int] = [:]
        for job in snapshot.jobs.values {
            if ["degraded","cancellation_requested"].contains(job.state) ||
                (job.state == "running" && (job.leasedAt.map{now.timeIntervalSince($0)>600} ?? true)) {
                blocked.insert(job.node)
            }
            if ["queued","running"].contains(job.state) { queue[job.node,default:0] += 1 }
        }
        let candidates = snapshot.nodes.values.filter {
            $0.draining != true && !blocked.contains($0.id) && eligible($0,operation:operation,requirements:requirements,now:now)
        }
        return candidates.sorted { a,b in
            let qa = queue[a.id,default:0], qb = queue[b.id,default:0]
            if qa != qb { return qa < qb }
            let ma = a.availableMemoryBytes ?? 0, mb = b.availableMemoryBytes ?? 0
            if ma != mb { return ma > mb }
            let ca = a.cpuPercent.flatMap{$0.isFinite && (0...100).contains($0) ? $0 : nil} ?? 101
            let cb = b.cpuPercent.flatMap{$0.isFinite && (0...100).contains($0) ? $0 : nil} ?? 101
            if ca != cb { return ca < cb }
            return a.id < b.id
        }.first?.id
    }
}
