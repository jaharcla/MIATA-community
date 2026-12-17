import XCTest
@testable import MiataCore

final class HotwirePermissionIntegrationTests: XCTestCase {
    func testApprovalConsumesExactOperationBeforeDispatch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("control.json")
        let nodes = NodeCoordinator(store: KeychainCredentialStore(service: "test"), file: dir.appendingPathComponent("nodes.json"))
        try await nodes.heartbeat(NodeReport(id: "msi", capabilities: ["agent.opencode.project"], cpu: "test", gpu: "test", memoryBytes: 0, storageBytes: 0, updatedAt: Date()))
        let control = HotwireControl(file: file)
        let limits = ["cost":"0","minutes":"1","workers":"1","approval":"ask","context":"project"]
        let plan = try await control.propose(goal: "Inspect", boundaries: limits, nodes: nodes)
        let run = try await control.launch(planId: plan["id"] as! String, boundaries: limits, key: UUID().uuidString)
        try await control.decide(id: run["id"] as! String, allow: true, nodes: nodes)
        let broker = try NodePermissionBroker(file: file.appendingPathExtension("permissions"))
        let audit = await broker.audit()
        XCTAssertEqual(audit.map(\.status), [.pending, .approved, .consumed])
        let snapshot = await nodes.view()
        XCTAssertEqual(snapshot.jobs[run["id"] as! String]?.parameters?["goal"], "Inspect")
    }

    func testLegacyDispatchWithoutPermissionFailsClosed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("control.json")
        let nodes = NodeCoordinator(store: KeychainCredentialStore(service: "test"), file: dir.appendingPathComponent("nodes.json"))
        try await nodes.heartbeat(NodeReport(id: "msi", capabilities: ["agent.opencode.project"], cpu: "test", gpu: "test", memoryBytes: 0, storageBytes: 0, updatedAt: Date()))
        let control = HotwireControl(file: file)
        let limits = ["cost":"0","minutes":"1","workers":"1","approval":"ask","context":"project"]
        let plan = try await control.propose(goal: "Inspect", boundaries: limits, nodes: nodes)
        let run = try await control.launch(planId: plan["id"] as! String, boundaries: limits, key: UUID().uuidString)
        let id = run["id"] as! String
        let store=try HotwireSQLiteStore(url:HotwireSQLiteStore.url(for:file),legacy:file)
        let previous=try store.load()
        var json=try JSONSerialization.jsonObject(with:JSONEncoder().encode(previous)) as! [String:Any]
        var runs = json["runs"] as! [String:[String:Any]]
        runs[id]?["status"] = "dispatching"
        json["runs"] = runs
        let changed=try JSONDecoder().decode(HotwireControl.State.self,from:JSONSerialization.data(withJSONObject:json))
        try store.commit(previous:previous,next:changed)
        let restored = HotwireControl(file: file)
        await restored.recover(nodes)
        let snapshot = await nodes.view()
        XCTAssertTrue(snapshot.jobs.isEmpty)
    }

    func testRecoveryRejectsChangedPlanBinding() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("control.json")
        let nodes = NodeCoordinator(store: KeychainCredentialStore(service: "test"), file: dir.appendingPathComponent("nodes.json"))
        try await nodes.heartbeat(NodeReport(id: "msi", capabilities: ["agent.opencode.project"], cpu: "test", gpu: "test", memoryBytes: 0, storageBytes: 0, updatedAt: Date()))
        let control = HotwireControl(file: file)
        let limits = ["cost":"0","minutes":"1","workers":"1","approval":"ask","context":"project"]
        let plan = try await control.propose(goal: "Inspect", boundaries: limits, nodes: nodes)
        let run = try await control.launch(planId: plan["id"] as! String, boundaries: limits, key: UUID().uuidString)
        let id = run["id"] as! String
        let broker = try NodePermissionBroker(file: file.appendingPathExtension("permissions"))
        let request = try await broker.request(node: "msi", operation: "agent.opencode.project", parameters: [
            "goal":"Inspect", "tools":"workspace-edit", "contextPolicy":"workspace", "minutes":"1",
            "_run":id, "_plan":plan["id"] as! String
        ])
        _ = try await broker.decide(id: request.id, fingerprint: request.fingerprint, allow: true)
        let store=try HotwireSQLiteStore(url:HotwireSQLiteStore.url(for:file),legacy:file)
        let previous=try store.load()
        var json=try JSONSerialization.jsonObject(with:JSONEncoder().encode(previous)) as! [String:Any]
        var runs = json["runs"] as! [String:[String:Any]]
        var entry = runs[id]!
        var changedPlan = entry["plan"] as! [String:Any]
        changedPlan["goal"] = "Changed"
        entry["plan"] = changedPlan
        entry["status"] = "dispatching"
        entry["permissionID"] = request.id.uuidString
        entry["permissionFingerprint"] = request.fingerprint
        runs[id] = entry
        json["runs"] = runs
        let changed=try JSONDecoder().decode(HotwireControl.State.self,from:JSONSerialization.data(withJSONObject:json))
        try store.commit(previous:previous,next:changed)
        let restored = HotwireControl(file: file)
        await restored.recover(nodes)
        let snapshot = await nodes.view()
        XCTAssertTrue(snapshot.jobs.isEmpty)
    }
}

