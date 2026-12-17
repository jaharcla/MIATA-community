import XCTest
@testable import MiataCore

final class HotwireSQLiteStoreTests:XCTestCase {
    func testMigrationRetainsLegacyAndUsesNewDatabase() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:dir)}
        let file=dir.appendingPathComponent("control.json")
        var legacy=HotwireControl.State()
        let plan=HotwireControl.Plan(id:"plan",goal:"Fixture",boundaries:["context":"project"],node:"fixture",operation:"agent.opencode.project",expires:Date())
        legacy.plans[plan.id]=plan
        legacy.runs["run"]=HotwireControl.Run(id:"run",plan:plan,key:UUID().uuidString,status:"pending_approval",approvalExpires:Date(),events:[HotwireControl.Event(id:"1",runId:"run",status:"pending_approval",message:"Awaiting approval")])
        legacy.permissionRules=["project":HotwireControl.PermissionRule(decision:"deny",revision:2,updated:Date())]
        let original=try JSONEncoder().encode(legacy)
        try original.write(to:file)
        let url=HotwireSQLiteStore.url(for:file)
        let store=try HotwireSQLiteStore(url:url,legacy:file)
        XCTAssertEqual(try store.load(),legacy)
        var next=legacy
        next.runs["run"]?.status="denied"
        next.runs["run"]?.events.append(HotwireControl.Event(id:"2",runId:"run",status:"denied",message:"Denied"))
        try store.commit(previous:legacy,next:next)
        XCTAssertEqual(try Data(contentsOf:file),original)
        let restored=try HotwireSQLiteStore(url:url,legacy:file)
        XCTAssertEqual(try restored.load(),next)
    }
    func testCorruptLegacyFailsClosed() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:dir)}
        let file=dir.appendingPathComponent("control.json")
        let broken=Data("not-json".utf8)
        try broken.write(to:file)
        let control=HotwireControl(file:file)
        let status=await control.storageStatus()
        XCTAssertTrue(status.hasPrefix("Unavailable"))
        let nodes=NodeCoordinator(store:KeychainCredentialStore(service:"fixture"),file:dir.appendingPathComponent("nodes.json"))
        do {
            _=try await control.propose(goal:"Fixture",boundaries:[:],nodes:nodes)
            XCTFail("Corrupt ledger accepted")
        } catch HotwireControl.Failure.unavailable {}
        XCTAssertEqual(try Data(contentsOf:file),broken)
    }
}
