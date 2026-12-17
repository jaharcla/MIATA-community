import XCTest
@testable import MiataCore

final class HotwireControlTests: XCTestCase {
    func testRunLifecycleAndReplay() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let nodes = NodeCoordinator(store: KeychainCredentialStore(service: "test"), file: directory.appendingPathComponent("nodes.json"))
        let control = HotwireControl(file: directory.appendingPathComponent("hotwire.json"))
        try await nodes.heartbeat(NodeReport(id: "test", capabilities: ["agent.opencode.project"], cpu: "test", gpu: "unknown",
            memoryBytes: 0, storageBytes: 0, updatedAt: Date()))
        let limits = ["cost":"0","minutes":"1","workers":"1","approval":"ask","context":"project"]
        let plan = try await control.propose(goal: "Fix tests", boundaries: limits, nodes: nodes)
        XCTAssertEqual(plan["goal"] as? String, "Fix tests")
        XCTAssertEqual(plan["boundaries"] as? [String:String], limits)
        let key = UUID().uuidString
        let launch = try await control.launch(planId: plan["id"] as! String, boundaries: limits, key: key)
        let id = launch["id"] as! String
        XCTAssertEqual(launch["status"] as? String, "pending_approval")
        let before = await nodes.view()
        XCTAssertTrue(before.jobs.isEmpty)
        let retry = try await control.launch(planId: plan["id"] as! String, boundaries: limits, key: key)
        XCTAssertEqual(retry["id"] as? String, id)
        try await control.decide(id: id, allow: true, nodes: nodes)
        let job = try await nodes.claim("test")
        XCTAssertEqual(job?.id, id)
        try await nodes.progress(node: "test", id: id, output: "edit started")
        try await nodes.progress(node: "test", id: id, output: "tool completed")
        try await nodes.finish(node: "test", id: id, success: true, output: "done")
        let events = try await control.events(id: id, after: "1", nodes: nodes)
        XCTAssertEqual(events.last?.status, "succeeded")
        XCTAssertTrue(events.contains { $0.message == "edit started" })
        XCTAssertTrue(events.contains { $0.message == "tool completed" })
        let restored = HotwireControl(file: directory.appendingPathComponent("hotwire.json"))
        let history = try await restored.resource("runs", id: id, nodes: nodes)
        XCTAssertNotNil(history["sections"])
    }

    func testEventHistoryReportsRetentionGapAndDoesNotRepeatLongOutput() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:directory)}
        let nodes=NodeCoordinator(store:KeychainCredentialStore(service:"fixture"),file:directory.appendingPathComponent("nodes.json"))
        let file=directory.appendingPathComponent("hotwire.json")
        let control=HotwireControl(file:file)
        try await nodes.heartbeat(NodeReport(id:"fixture",capabilities:["agent.opencode.project"],cpu:"test",gpu:"unknown",memoryBytes:8192,storageBytes:8192,updatedAt:Date()))
        let limits=["cost":"0","minutes":"1","workers":"1","approval":"ask","context":"project"]
        let plan=try await control.propose(goal:"Fixture",boundaries:limits,nodes:nodes)
        let launched=try await control.launch(planId:try XCTUnwrap(plan["id"] as? String),boundaries:limits,key:UUID().uuidString)
        let id=try XCTUnwrap(launched["id"] as? String)
        try await control.decide(id:id,allow:true,nodes:nodes)
        _=try await nodes.claim("fixture")
        for i in 1...205 {
            try await nodes.progress(node:"fixture",id:id,output:"Fixture progress "+String(i))
        }
        try await nodes.finish(node:"fixture",id:id,success:true,output:String(repeating:"x",count:9000))
        let events=try await control.events(id:id,after:nil,nodes:nodes)
        XCTAssertEqual(events.filter{$0.message.contains("5 earlier messages no longer retained")}.count,1)
        XCTAssertTrue(events.contains{$0.message=="Fixture progress 205"})
        XCTAssertFalse(events.contains{$0.message=="Fixture progress 1"})
        XCTAssertEqual(events.filter{$0.message=="Worker output updated"}.count,1)
        let repeated=try await control.events(id:id,after:events.last?.id,nodes:nodes)
        XCTAssertTrue(repeated.isEmpty)
        let restored=HotwireControl(file:file)
        let replay=try await restored.events(id:id,after:events.last?.id,nodes:nodes)
        XCTAssertTrue(replay.isEmpty)
        do {
            _=try await restored.events(id:id,after:"invalid",nodes:nodes)
            XCTFail("Malformed cursor accepted")
        } catch HotwireControl.Failure.invalid {}
    }

    func testExpiredPreviewsPrunedWithoutLosingRunReplay() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:dir)}
        let nodes=NodeCoordinator(store:KeychainCredentialStore(service:"fixture"),file:dir.appendingPathComponent("nodes.json"))
        try await nodes.heartbeat(NodeReport(id:"fixture",capabilities:["agent.opencode.project"],cpu:"test",gpu:"unknown",memoryBytes:8192,storageBytes:8192,updatedAt:Date()))
        let file=dir.appendingPathComponent("hotwire.json")
        let limits=["cost":"0","minutes":"1","workers":"1","approval":"ask","context":"project"]
        var fixture=HotwireControl.State()
        for i in 0..<1000 {
            let id="preview-"+String(i)
            fixture.plans[id]=HotwireControl.Plan(id:id,goal:"Fixture",boundaries:limits,node:"fixture",operation:"agent.opencode.project",expires:Date().addingTimeInterval(-60))
        }
        let original=try XCTUnwrap(fixture.plans["preview-0"])
        let key=UUID().uuidString
        fixture.runs["existing"]=HotwireControl.Run(id:"existing",plan:original,key:key,status:"denied",approvalExpires:Date().addingTimeInterval(-60),events:[])
        try JSONEncoder().encode(fixture).write(to:file)
        let control=HotwireControl(file:file)
        let new=try await control.propose(goal:"New fixture",boundaries:limits,nodes:nodes)
        let saved=try HotwireSQLiteStore(url:HotwireSQLiteStore.url(for:file),legacy:file).load()
        XCTAssertEqual(saved.plans.count,2)
        XCTAssertNotNil(saved.plans[original.id])
        XCTAssertNotNil(saved.runs["existing"])
        let retry=try await control.launch(planId:original.id,boundaries:limits,key:key)
        XCTAssertEqual(retry["id"] as? String,"existing")
        let planID=try XCTUnwrap(new["id"] as? String)
        let newKey=UUID().uuidString
        let first=try await control.launch(planId:planID,boundaries:limits,key:newKey)
        let second=try await control.launch(planId:planID,boundaries:limits,key:newKey)
        XCTAssertEqual(first["id"] as? String,second["id"] as? String)
        do {
            _=try await control.launch(planId:planID,boundaries:limits,key:UUID().uuidString)
            XCTFail("Second launch of same plan accepted")
        } catch HotwireControl.Failure.conflict {}
        let restored=HotwireControl(file:file)
        let replay=try await restored.launch(planId:planID,boundaries:limits,key:newKey)
        XCTAssertEqual(first["id"] as? String,replay["id"] as? String)
    }

    func testPlannerRanksEligibleNodesAndPreservesExplicitRoute() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:directory)}
        let nodes=NodeCoordinator(store:KeychainCredentialStore(service:"fixture"),file:directory.appendingPathComponent("nodes.json"))
        let control=HotwireControl(file:directory.appendingPathComponent("hotwire.json"))
        let op="agent.opencode.project"
        for (id,memory) in [("a",UInt64(1024)),("b",UInt64(4096))] {
            try await nodes.heartbeat(NodeReport(id:id,capabilities:[op],cpu:"test",gpu:"unknown",
                memoryBytes:8192,storageBytes:8192,updatedAt:Date(),availableMemoryBytes:memory))
        }
        let limits=["cost":"0","minutes":"1","workers":"1","approval":"ask","context":"project"]
        let automatic=try await control.propose(goal:"Fixture",boundaries:limits,nodes:nodes)
        let steps=try XCTUnwrap(automatic["steps"] as? [[String:Any]])
        XCTAssertEqual(steps.first{$0["id"] as? String=="node"}?["title"] as? String,"b")
        var fixed=limits;fixed["node"]="a"
        let explicit=try await control.propose(goal:"Fixture",boundaries:fixed,nodes:nodes)
        let explicitSteps=try XCTUnwrap(explicit["steps"] as? [[String:Any]])
        XCTAssertEqual(explicitSteps.first{$0["id"] as? String=="node"}?["title"] as? String,"a")
        let planID=try XCTUnwrap(explicit["id"] as? String)
        let launched=try await control.launch(planId:planID,boundaries:fixed,key:UUID().uuidString)
        let runID=try XCTUnwrap(launched["id"] as? String)
        XCTAssertEqual(launched["status"] as? String,"pending_approval")
        let before=await nodes.view()
        XCTAssertTrue(before.jobs.isEmpty)
        try await control.decide(id:runID,allow:true,nodes:nodes)
        let after=await nodes.view()
        XCTAssertEqual(after.jobs[runID]?.node,"a")
        XCTAssertEqual(after.jobs[runID]?.schedulingRequirements?.eligibleNodes,["a"])
    }

    func testCloudJobStatusRejectsUnrelatedJobs() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:directory)}
        let nodes=NodeCoordinator(store:KeychainCredentialStore(service:"fixture"),file:directory.appendingPathComponent("nodes.json"))
        let control=HotwireControl(file:directory.appendingPathComponent("hotwire.json"))
        try await nodes.heartbeat(NodeReport(id:"fixture",capabilities:["cloud.github.inventory","agent.opencode.project"],cpu:"test",gpu:"unknown",memoryBytes:8192,storageBytes:8192,updatedAt:Date()))
        let job=try await control.cloudRefresh(id:"cloud.fixture.codespaces",nodes:nodes)
        let queued=try await control.cloudJob(sourceID:"cloud.fixture.codespaces",jobID:job,nodes:nodes)
        XCTAssertEqual(queued["status"],"queued")
        XCTAssertEqual(queued["jobId"],job)
        let unrelated=try await nodes.submit(node:"fixture",operation:"agent.opencode.project")
        do {
            _=try await control.cloudJob(sourceID:"cloud.fixture.codespaces",jobID:unrelated.id,nodes:nodes)
            XCTFail("Unrelated job exposed")
        } catch {}
        _=try await nodes.claim("fixture")
        try await nodes.finish(node:"fixture",id:job,success:true,output:#"{"codespaces":{"state":"authenticated","reason":"fixture"}}"#)
        let finished=try await control.cloudJob(sourceID:"cloud.fixture.codespaces",jobID:job,nodes:nodes)
        XCTAssertEqual(finished["status"],"succeeded")
        XCTAssertEqual(finished["inventoryState"],"authenticated")
        XCTAssertNil(finished["output"])
    }

    func testCloudStopPlanBindsExactTargetWithoutDispatch() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:directory)}
        let nodes=NodeCoordinator(store:KeychainCredentialStore(service:"fixture"),file:directory.appendingPathComponent("nodes.json"))
        let control=HotwireControl(file:directory.appendingPathComponent("hotwire.json"))
        try await nodes.heartbeat(NodeReport(id:"fixture",capabilities:["cloud.github.inventory","cloud.github.stop"],cpu:"test",gpu:"unknown",memoryBytes:8192,storageBytes:8192,updatedAt:Date()))
        let job=try await control.cloudRefresh(id:"cloud.fixture.codespaces",nodes:nodes)
        _=try await nodes.claim("fixture")
        try await nodes.finish(node:"fixture",id:job,success:true,output:#"{"codespaces":{"state":"authenticated","count":1,"spaces":[{"name":"fixture-space","state":"Available","repository":"owner/repo"}]}}"#)
        do {
            _=try await control.cloudStopPlan(sourceID:"cloud.fixture.codespaces",name:"other-space",nodes:nodes)
            XCTFail("Unlisted target accepted")
        } catch {}
        let plan=try await control.cloudStopPlan(sourceID:"cloud.fixture.codespaces",name:"fixture-space",nodes:nodes)
        let planID=try XCTUnwrap(plan["id"] as? String)
        let boundaries=try XCTUnwrap(plan["boundaries"] as? [String:String])
        let result=try await control.launch(planId:planID,boundaries:boundaries,key:UUID().uuidString)
        let runID=try XCTUnwrap(result["id"] as? String)
        XCTAssertEqual(result["status"] as? String,"pending_approval")
        let isStop=await control.isCloudStopRun(runID)
        XCTAssertTrue(isStop)
        let before=await nodes.view()
        XCTAssertNil(before.jobs[runID])
        try await control.decide(id:runID,allow:true,nodes:nodes)
        let after=await nodes.view()
        XCTAssertEqual(after.jobs[runID]?.operation,"cloud.github.stop")
        XCTAssertEqual(after.jobs[runID]?.parameters,["name":"fixture-space","repository":"owner/repo"])
    }

    func testRejectsPaidAndUnknownWorkspace() async throws {
        let nodes = NodeCoordinator(store: KeychainCredentialStore(service: "test"), file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let control = HotwireControl(file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        do {
            _ = try await control.propose(goal: "test", boundaries: ["cost":"1","minutes":"1","workers":"1","approval":"ask","context":"unknown"], nodes: nodes)
            XCTFail("Paid route accepted")
        } catch {}
        do {
            _ = try await control.propose(goal: "test", boundaries: ["cost":"0","minutes":"1","workers":"1","approval":"ask","context":"unknown"], nodes: nodes)
            XCTFail("Unknown workspace accepted")
        } catch {}
    }
    func testWorkspaceDenialBlocksExistingPlan() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let nodes = NodeCoordinator(store: KeychainCredentialStore(service: "test"), file: directory.appendingPathComponent("nodes.json"))
        let control = HotwireControl(file: directory.appendingPathComponent("hotwire.json"))
        try await nodes.heartbeat(NodeReport(id:"test", capabilities:["agent.opencode.project"], cpu:"test", gpu:"unknown", memoryBytes:0, storageBytes:0, updatedAt:Date()))
        let limits = ["cost":"0","minutes":"1","workers":"1","approval":"ask","context":"project"]
        let plan = try await control.propose(goal:"Test", boundaries:limits, nodes:nodes)
        let run = try await control.launch(planId:plan["id"] as! String, boundaries:limits, key:UUID().uuidString)
        _ = try await control.permissionSet(context:"project", fields:["decision":"deny","revision":"0"], nodes:nodes)
        do {
            try await control.decide(id:run["id"] as! String, allow:true, nodes:nodes)
            XCTFail("Denied workspace dispatched")
        } catch HotwireControl.Failure.forbidden {}
        let snapshot = await nodes.view()
        XCTAssertTrue(snapshot.jobs.isEmpty)
        do {
            _ = try await control.permissionSet(context:"project", fields:["decision":"ask","revision":"0"], nodes:nodes)
            XCTFail("Stale permission revision accepted")
        } catch HotwireControl.Failure.conflict {}
    }

    func testStorageTransferRequiresApprovalAndWritableDestination() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let nodes = NodeCoordinator(store:KeychainCredentialStore(service:"test"), file:directory.appendingPathComponent("nodes.json"))
        let control = HotwireControl(file:directory.appendingPathComponent("control.json"))
        try await nodes.heartbeat(NodeReport(id:"test",capabilities:["storage.read.a","storage.write.b","storage.transfer"],
            cpu:"test",gpu:"unknown",memoryBytes:0,storageBytes:0,updatedAt:Date()))
        let limits = ["cost":"0","minutes":"1","workers":"1","approval":"ask","context":"storage-transfer"]
        var fields = ["source":"test.a","sourcePath":"a.txt","destination":"test.b","destinationPath":"b.txt","mode":"copy"]
        let plan = try await control.proposeTransfer(fields:fields,boundaries:limits,nodes:nodes)
        let run = try await control.launch(planId:plan["id"] as! String,boundaries:limits,key:UUID().uuidString)
        let before = await nodes.view()
        XCTAssertTrue(before.jobs.isEmpty)
        try await control.decide(id:run["id"] as! String,allow:true,nodes:nodes)
        let job = try await nodes.claim("test")
        XCTAssertEqual(job?.operation,"storage.transfer")
        XCTAssertEqual(job?.parameters?["destination"],"b")
        fields["mode"] = "move"
        do {
            _ = try await control.proposeTransfer(fields:fields,boundaries:limits,nodes:nodes)
            XCTFail("Move without source deletion permission accepted")
        } catch HotwireControl.Failure.unavailable {}
    }
    func testSelectedRouteAndContextRevision() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:directory) }
        let nodes = NodeCoordinator(store:KeychainCredentialStore(service:"test"),file:directory.appendingPathComponent("nodes.json"))
        let control = HotwireControl(file:directory.appendingPathComponent("control.json"))
        try await nodes.heartbeat(NodeReport(id:"test",capabilities:["agent.opencode.project"],cpu:"test",gpu:"unknown",
            memoryBytes:0,storageBytes:0,updatedAt:Date()))
        var limits = ["cost":"0","minutes":"1","workers":"1","approval":"ask","context":"project",
                      "agent":"opencode","node":"test","model":"codex/gpt-6-luna","tools":"read-only","contextPolicy":"none"]
        let plan = try await control.propose(goal:"Inspect",boundaries:limits,nodes:nodes)
        _ = try await control.contextSet(id:"project",fields:["policy":"none","revision":"0"],nodes:nodes)
        do {
            _ = try await control.launch(planId:plan["id"] as! String,boundaries:limits,key:UUID().uuidString)
            XCTFail("Stale context revision accepted")
        } catch HotwireControl.Failure.conflict {}
        limits["node"] = "missing"
        do {
            _ = try await control.propose(goal:"Inspect",boundaries:limits,nodes:nodes)
            XCTFail("Unknown node accepted")
        } catch HotwireControl.Failure.unavailable {}
        limits["node"] = "test"; limits["tools"] = "workspace-edit"
        do {
            _ = try await control.propose(goal:"Inspect",boundaries:limits,nodes:nodes)
            XCTFail("Context-free write accepted")
        } catch HotwireControl.Failure.invalid {}
    }

}

