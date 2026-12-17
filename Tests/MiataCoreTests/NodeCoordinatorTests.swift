import XCTest
@testable import MiataCore

final class NodeCoordinatorTests: XCTestCase {
    func testEventDrivenClaimAndCompletionWake() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let coordinator=NodeCoordinator(store:KeychainCredentialStore(service:"test"),file:dir.appendingPathComponent("ledger.json"))
        try await coordinator.heartbeat(NodeHeartbeat(id:"msi",capabilities:["test"],cpu:"",gpu:"",memoryBytes:0,storageBytes:0).report)
        let waiting=Task {try await coordinator.claimWaiting("msi",seconds:5)}
        try await Task.sleep(nanoseconds:30_000_000)
        let start=Date()
        let job=try await coordinator.submit(node:"msi",operation:"test")
        let claimed=try await waiting.value
        XCTAssertEqual(claimed?.id,job.id)
        XCTAssertLessThan(Date().timeIntervalSince(start),1)
        let previous=try XCTUnwrap(claimed)
        let completion=Task {try await coordinator.waitForJob(job.id,previous:previous,seconds:5)}
        try await Task.sleep(nanoseconds:30_000_000)
        let finished=Date()
        try await coordinator.finish(node:"msi",id:job.id,success:true,output:"ok")
        try await completion.value
        XCTAssertLessThan(Date().timeIntervalSince(finished),1)
    }
    func testArtifactIsolationAndRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = NodeCoordinator(store: KeychainCredentialStore(service: "test"),
                                          file: directory.appendingPathComponent("ledger.json"))
        try await coordinator.heartbeat(NodeHeartbeat(id: "msi", capabilities: ["test"], cpu: "", gpu: "",
                                                       memoryBytes: 0, storageBytes: 0).report)
        let job = try await coordinator.submit(node: "msi", operation: "test")
        _ = try await coordinator.claim("msi")
        do {
            _ = try await coordinator.artifact(node: "other", job: job.id, name: "data", kind: "artifact", data: Data())
            XCTFail("Cross-node artifact accepted")
        } catch {}
        do {
            _ = try await coordinator.artifact(node: "msi", job: job.id, name: "../escape", kind: "artifact", data: Data())
            XCTFail("Unsafe artifact name accepted")
        } catch {}
        _ = try await coordinator.artifact(node: "msi", job: job.id, name: "checkpoint.bin", kind: "checkpoint", data: Data([1, 2]))
        let data = try await coordinator.retrieve(job: job.id, name: "checkpoint.bin")
        XCTAssertEqual(data, Data([1, 2]))
        let restored = NodeCoordinator(store:KeychainCredentialStore(service:"test"),file:directory.appendingPathComponent("ledger.json"))
        let recovered = try await restored.retrieve(job:job.id,name:"checkpoint.bin")
        XCTAssertEqual(recovered,data)
        let url = directory.appendingPathComponent("miata-node-artifacts").appendingPathComponent(job.id).appendingPathComponent("checkpoint.bin")
        try Data([3,4]).write(to:url)
        do {
            _ = try await restored.retrieve(job:job.id,name:"checkpoint.bin")
            XCTFail("Corrupt artifact accepted")
        } catch NodeCoordinator.Failure.invalid {}
    }

    func testIdlePollDoesNotRewriteAndProgressRenewsLease() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let file = dir.appendingPathComponent("ledger.json")
        let coordinator = NodeCoordinator(store:KeychainCredentialStore(service:"test"),file:file)
        try await coordinator.heartbeat(NodeHeartbeat(id:"test",capabilities:["read"],cpu:"",gpu:"",memoryBytes:0,storageBytes:0).report)
        let wal = file.path+".sqlite3-wal"
        let before = try Data(contentsOf:URL(fileURLWithPath:wal))
        let empty = try await coordinator.claim("test")
        XCTAssertNil(empty)
        XCTAssertEqual(try Data(contentsOf:URL(fileURLWithPath:wal)),before)
        let job = try await coordinator.submit(node:"test",operation:"read")
        let claimed = try await coordinator.claim("test")
        try await Task.sleep(nanoseconds:10_000_000)
        try await coordinator.progress(node:"test",id:job.id,output:"progress")
        let restored = NodeCoordinator(store:KeychainCredentialStore(service:"test"),file:file)
        let snapshot = await restored.view()
        let renewed = try XCTUnwrap(snapshot.jobs[job.id]?.leasedAt)
        XCTAssertGreaterThan(renewed,try XCTUnwrap(claimed?.leasedAt))
    }

    func testLegacyMigrationAndCancellationBlocksNewClaim() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let file = dir.appendingPathComponent("ledger.json")
        let report = NodeHeartbeat(id:"node",capabilities:["read"],cpu:"",gpu:"",memoryBytes:0,storageBytes:0).report
        let job = NodeJob(id:UUID().uuidString,node:"node",operation:"read",state:"running",createdAt:Date(),leasedAt:Date())
        let pending = NodeJob(id:UUID().uuidString,node:"node",operation:"read",state:"queued",createdAt:Date())
        let original = try JSONEncoder().encode(NodeSnapshot(nodes:["node":report],jobs:[job.id:job,pending.id:pending]))
        try original.write(to:file)
        let coordinator = NodeCoordinator(store:KeychainCredentialStore(service:"test"),file:file)
        let storage = await coordinator.storageStatus()
        XCTAssertEqual(storage,"sqlite_wal")
        _ = try await coordinator.cancel(job.id)
        let blocked = try await coordinator.claim("node")
        XCTAssertNil(blocked)
        try await coordinator.finish(node:"node",id:job.id,success:false,output:"stopped")
        let claimed = try await coordinator.claim("node")
        XCTAssertEqual(claimed?.id,pending.id)
        let restored = NodeCoordinator(store:KeychainCredentialStore(service:"test"),file:file)
        let state = try await restored.state(node:"node",id:job.id)
        XCTAssertEqual(state,"cancelled")
        XCTAssertEqual(try Data(contentsOf:file),original)
    }

    func testExpiredLeaseRequiresExplicitReconciliation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let file = dir.appendingPathComponent("ledger.json")
        let report = NodeHeartbeat(id:"node",capabilities:["read"],cpu:"",gpu:"",memoryBytes:0,storageBytes:0).report
        let job = NodeJob(id:UUID().uuidString,node:"node",operation:"read",state:"running",createdAt:Date(),leasedAt:Date().addingTimeInterval(-1000))
        let queued = NodeJob(id:UUID().uuidString,node:"node",operation:"read",state:"queued",createdAt:Date())
        try JSONEncoder().encode(NodeSnapshot(nodes:["node":report],jobs:[job.id:job,queued.id:queued])).write(to:file)
        let coordinator = NodeCoordinator(store:KeychainCredentialStore(service:"test"),file:file)
        let blocked = try await coordinator.claim("node")
        XCTAssertNil(blocked)
        let state = try await coordinator.state(node:"node",id:job.id)
        XCTAssertEqual(state,"degraded")
        do { _ = try await coordinator.reconcile(job.id,confirmedStopped:false); XCTFail("Unconfirmed reconciliation") }
        catch NodeCoordinator.Failure.invalid {}
        _ = try await coordinator.reconcile(job.id,confirmedStopped:true)
        let claimed = try await coordinator.claim("node")
        XCTAssertEqual(claimed?.id,queued.id)
    }

    func testCorruptLegacyFailsClosed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let file = dir.appendingPathComponent("ledger.json")
        let invalid = Data("corrupt".utf8)
        try invalid.write(to:file)
        let coordinator = NodeCoordinator(store:KeychainCredentialStore(service:"test"),file:file)
        let status = await coordinator.storageStatus()
        XCTAssertEqual(status,"read_only_degraded")
        do {
            try await coordinator.heartbeat(NodeHeartbeat(id:"node",capabilities:["read"],cpu:"",gpu:"",memoryBytes:0,storageBytes:0).report)
            XCTFail("Corrupt ledger allowed mutation")
        } catch NodeCoordinator.Failure.unavailable {}
        XCTAssertEqual(try Data(contentsOf:file),invalid)
    }

    func testJobLifecycleAndNodeIsolation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let file = dir.appendingPathComponent("ledger.json")
        let coordinator = NodeCoordinator(store: KeychainCredentialStore(service: "test"), file: file)
        let report = NodeHeartbeat(id: "msi", capabilities: ["system.info"], cpu: "test",
                                   gpu: "test", memoryBytes: 10, storageBytes: 20)
        try await coordinator.heartbeat(report.report)
        let job = try await coordinator.submit(node: "msi", operation: "system.info")
        let claimed = try await coordinator.claim("msi")
        XCTAssertEqual(claimed?.id, job.id)
        let second = try await coordinator.claim("msi")
        XCTAssertNil(second)
        do {
            try await coordinator.finish(node: "other", id: job.id, success: true, output: "")
            XCTFail("Cross-node completion accepted")
        } catch {}
        _ = try await coordinator.cancel(job.id)
        let state = try await coordinator.state(node: "msi", id: job.id)
        XCTAssertEqual(state, "cancellation_requested")
        try await coordinator.finish(node: "msi", id: job.id, success: false, output: "")
        let finished = try await coordinator.state(node: "msi", id: job.id)
        XCTAssertEqual(finished, "cancelled")
        let restored = NodeCoordinator(store: KeychainCredentialStore(service: "test"), file: file)
        let restoredState = try await restored.state(node: "msi", id: job.id)
        XCTAssertEqual(restoredState, "cancelled")
    }
}
