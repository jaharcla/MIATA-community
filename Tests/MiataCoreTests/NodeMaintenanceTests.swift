import Foundation
import XCTest
@testable import MiataCore

final class NodeMaintenanceTests:XCTestCase {
    func testDrainPreservesLeasesAndQueuedJobsAcrossRestart() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:dir)}
        let file=dir.appendingPathComponent("ledger.json")
        let nodes=NodeCoordinator(store:KeychainCredentialStore(service:"fixture"),file:file)
        let report=NodeHeartbeat(id:"fixture",capabilities:["test"],cpu:"test",gpu:"unknown",memoryBytes:0,storageBytes:0).report
        try await nodes.heartbeat(report)
        let running=try await nodes.submit(node:"fixture",operation:"test")
        _=try await nodes.claim("fixture")
        let queued=try await nodes.submit(node:"fixture",operation:"test")
        let draining=try await nodes.maintenance("fixture",draining:true)
        XCTAssertTrue(draining.draining)
        XCTAssertFalse(draining.ready)
        XCTAssertEqual(draining.active,1)
        XCTAssertEqual(draining.queued,1)
        try await nodes.heartbeat(report)
        let stillDraining=try await nodes.maintenance("fixture")
        XCTAssertTrue(stillDraining.draining)
        let states=await nodes.nodeStates()
        XCTAssertEqual(states["fixture"],"draining")
        do {
            try await nodes.localSetMaintenance("fixture",draining:false)
            XCTFail("Resume allowed with active lease")
        } catch {}
        do {
            _=try await nodes.submit(node:"fixture",operation:"test")
            XCTFail("New submission accepted during drain")
        } catch {}
        let snapshot=await nodes.view()
        XCTAssertNil(NodeScheduler.select(snapshot:snapshot,operation:"test",requirements:NodeRequirements(eligibleNodes:["fixture"])))
        try await nodes.finish(node:"fixture",id:running.id,success:true,output:"complete")
        let ready=try await nodes.maintenance("fixture")
        XCTAssertTrue(ready.ready)
        let none=try await nodes.claim("fixture")
        XCTAssertNil(none)
        let restored=NodeCoordinator(store:KeychainCredentialStore(service:"fixture"),file:file)
        let after=try await restored.maintenance("fixture")
        XCTAssertTrue(after.ready)
        XCTAssertEqual(after.queued,1)
        let rows=await restored.localMaintenanceRows()
        XCTAssertTrue(rows.first?.canResume == true)
        try await restored.localSetMaintenance("fixture",draining:false)
        let resumed=try await restored.claim("fixture")
        XCTAssertEqual(resumed?.id,queued.id)
    }
}
