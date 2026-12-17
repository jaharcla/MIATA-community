import Foundation
import XCTest
@testable import MiataCore

final class NodeSchedulerTests: XCTestCase {
    private func report(_ id:String, memory:UInt64? = 4096, gpu:String = "GPU", cpu:Double? = 20,
                        age:TimeInterval = 0, capabilities:[String] = ["read"]) -> NodeReport {
        NodeReport(id:id,capabilities:capabilities,cpu:"CPU",gpu:gpu,memoryBytes:8192,storageBytes:8192,
                   updatedAt:Date().addingTimeInterval(-age),availableMemoryBytes:memory,freeStorageBytes:4096,cpuPercent:cpu)
    }

    func testEligibilityAndExplicitScope() {
        let reports = [report("good"),report("outside"),report("stale",age:121),report("unknown",memory:nil),
                       report("noGPU",gpu:"none"),report("busyCPU",cpu:90),report("wrong",capabilities:["write"])]
        let snapshot = NodeSnapshot(nodes:Dictionary(uniqueKeysWithValues:reports.map{($0.id,$0)}))
        let req = NodeRequirements(eligibleNodes:reports.filter{$0.id != "outside"}.map{$0.id},
                                   minimumAvailableMemoryBytes:2048,maximumCPUPercent:50,requiresGPU:true)
        XCTAssertEqual(NodeScheduler.select(snapshot:snapshot,operation:"read",requirements:req),"good")
        let denied = NodeRequirements(eligibleNodes:["stale","wrong","unknown"],minimumAvailableMemoryBytes:2048)
        XCTAssertNil(NodeScheduler.select(snapshot:snapshot,operation:"read",requirements:denied))
        XCTAssertFalse(NodeRequirements(eligibleNodes:[],maximumCPUPercent:50).valid)
        XCTAssertFalse(NodeRequirements(eligibleNodes:["good"],maximumCPUPercent:101).valid)
    }

    func testQueuePressureAndUncertainJobs() {
        let reports = [report("a",memory:7000),report("b",memory:3000)]
        let nodes = Dictionary(uniqueKeysWithValues:reports.map{($0.id,$0)})
        let req = NodeRequirements(eligibleNodes:["a","b"])
        XCTAssertEqual(NodeScheduler.select(snapshot:NodeSnapshot(nodes:nodes),operation:"read",requirements:req),"a")
        var job = NodeJob(id:"fixture",node:"a",operation:"read",state:"queued",createdAt:Date())
        XCTAssertEqual(NodeScheduler.select(snapshot:NodeSnapshot(nodes:nodes,jobs:[job.id:job]),operation:"read",requirements:req),"b")
        job.state = "running"
        job.leasedAt = Date().addingTimeInterval(-700)
        XCTAssertNil(NodeScheduler.select(snapshot:NodeSnapshot(nodes:nodes,jobs:[job.id:job]),operation:"read",requirements:NodeRequirements(eligibleNodes:["a"])))
        job.state = "cancellation_requested"
        XCTAssertEqual(NodeScheduler.select(snapshot:NodeSnapshot(nodes:nodes,jobs:[job.id:job]),operation:"read",requirements:req),"b")
    }

    func testDurableAssignmentAndClaimRechecks() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let file = dir.appendingPathComponent("ledger.json")
        let coordinator = NodeCoordinator(store:KeychainCredentialStore(service:"fixture"),file:file)
        try await coordinator.heartbeat(report("a",memory:7000))
        try await coordinator.heartbeat(report("b",memory:3000))
        let req = NodeRequirements(eligibleNodes:["a","b"],minimumAvailableMemoryBytes:2048)
        let id = UUID().uuidString
        let first = try await coordinator.schedule(operation:"read",requirements:req,id:id)
        XCTAssertEqual(first.node,"a")
        let second = try await coordinator.schedule(operation:"read",requirements:req,id:UUID().uuidString)
        XCTAssertEqual(second.node,"b")
        let repeatJob = try await coordinator.schedule(operation:"read",requirements:req,id:id)
        XCTAssertEqual(repeatJob,first)
        do {
            _ = try await coordinator.schedule(operation:"read",requirements:NodeRequirements(eligibleNodes:["b"]),id:id)
            XCTFail("Conflicting idempotency key accepted")
        } catch NodeCoordinator.Failure.invalid {}
        try await coordinator.heartbeat(report("a",memory:1024))
        let blocked = try await coordinator.claim("a")
        XCTAssertNil(blocked)
        let restored = NodeCoordinator(store:KeychainCredentialStore(service:"fixture"),file:file)
        let snapshot = await restored.view()
        XCTAssertEqual(snapshot.jobs[id]?.schedulingRequirements,req)
        XCTAssertEqual(snapshot.jobs[id]?.node,"a")
        XCTAssertEqual(snapshot.jobs[id]?.state,"queued")
        try await restored.heartbeat(report("a",memory:7000))
        let claim = try await restored.claim("a")
        XCTAssertEqual(claim?.id,id)
        XCTAssertEqual(claim?.node,"a")
    }
}
