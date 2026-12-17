import XCTest
@testable import MiataCore

final class MiataAgentRuntimeTests: XCTestCase {
    private func fixture() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    private func wait(_ runtime:MiataAgentRuntime,_ id:UUID) async throws -> MiataAgentRun {
        for _ in 0..<200 {
            let run = try await runtime.snapshot(id)
            if run.status != "running" { return run }
            try await Task.sleep(nanoseconds:10_000_000)
        }
        throw MiataAgentRuntime.Failure.interrupted
    }
    func testV3ProgramPersistentVariablesAndToolResults() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Immutable goal",route:"miata/auto",tools:["safe"])
        try await rt.launch(run.id,decide:{ r,w in
            if w.steps==1 {
                return .init(kind:"program",message:"Store context and execute",program:[
                    .init(op:"copy",key:"goal_copy",source:"ORIGINAL_GOAL"),
                    .init(op:"set",key:"shared/state",value:"ready"),
                    .init(op:"cas",key:"shared/state",value:"working",equals:"ready"),
                    .init(op:"if_equal",source:"shared/state",equals:"working",skip:1),
                    .init(op:"tool",key:"actual",tool:"safe",arguments:"{}"),
                    .init(op:"concat",key:"combined",value:"|",sources:["goal_copy","actual"]),
                    .init(op:"get",source:"combined")
                ])
            }
            XCTAssertEqual(r.variables?["shared/state"],"working")
            XCTAssertEqual(r.variables?[w.id.uuidString+"/combined"],"Immutable goal|tool-result")
            XCTAssertEqual(r.programCalls,1)
            return .init(kind:"complete",message:"Verified")
        },call:{_,_,name,_ in XCTAssertEqual(name,"safe");return "tool-result"})
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        let reopened=MiataAgentRuntime(directory:dir)
        let saved=try await reopened.snapshot(run.id)
        XCTAssertEqual(saved.variables,done.variables)
        XCTAssertEqual(saved.prompt,"Immutable goal")
        let sequence=try XCTUnwrap(saved.journal?.first(where:{$0.kind=="program_tool_result"})?.sequence)
        XCTAssertEqual(try AgentContextArchive(directory:dir).read(run:run.id,sequence:sequence,through:saved.journal?.last?.sequence ?? 0).value,"tool-result")
        var copy=saved
        XCTAssertThrowsError(try AgentContextProgram.set("ORIGINAL_GOAL",value:"Changed",run:&copy,worker:done.workers[0].id))
    }
    func testV3LargeSwarmAndThermalAdmission() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Parallel fixture",route:"miata/auto",tools:[])
        try await rt.launch(run.id,decide:{ r,w in
            if w.parent != nil {return .init(kind:"complete",message:"Done "+w.objective)}
            if w.steps==1 {return .init(kind:"swarm",message:"Split",tasks:(0..<32).map{"Task "+String($0)})}
            XCTAssertEqual(r.hive.count,32)
            return .init(kind:"complete",message:"Joined")
        },call:{_,_,_,_ in XCTFail("Unexpected call");return ""})
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.workers.count,33)
        XCTAssertEqual(done.callBudget,198)
        XCTAssertEqual(MiataAgentRuntime.executionSlots(.nominal),8)
        XCTAssertEqual(MiataAgentRuntime.executionSlots(.critical),1)
    }
    func testV3ProgramCannotBypassWorkspaceOrToolApproval() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Fixture",route:"miata/auto",tools:["workspace_write"])
        try await rt.launch(run.id,decide:{_,_ in .init(kind:"program",message:"Forbidden",program:[.init(op:"tool",key:"result",tool:"workspace_write",arguments:"{}")])},
            call:{_,_,_,_ in XCTFail("Unapproved program tool executed");return ""})
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"blocked")
        XCTAssertEqual(done.programCalls,nil)
    }
    func testV3BatchPersistsIndependentResults() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Batch fixture",route:"miata/auto",tools:["mmcp_sha256"])
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {
                return .init(kind:"program",message:"Batch",program:[
                    .init(op:"batch",calls:(0..<12).map{.init(tool:"mmcp_sha256",key:"v"+String($0),arguments:"{}")})
                ])
            }
            XCTAssertEqual(r.programCalls,12)
            for i in 0..<12 {XCTAssertEqual(r.variables?[w.id.uuidString+"/v"+String(i)],"fixture")}
            return .init(kind:"complete",message:"Done")
        },call:{_,_,_,_ in "fixture"})
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.journal?.filter{$0.kind=="batch_tool_result"}.count,12)
    }
    func testV3OrderedWorkspaceToolsPreserveEvidenceGate() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Edit and test",route:"miata/auto",tools:["workspace_write","workspace_test"],verify:true,workspace:.init(node:"fixture",context:"fixture"))
        let digest=String(repeating:"a",count:64)
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {return .init(kind:"program",message:"Ordered",program:[
                .init(op:"tool",key:"edit",tool:"workspace_write",arguments:"{}"),
                .init(op:"tool",key:"test",tool:"workspace_test",arguments:"{}")
            ])}
            XCTAssertEqual(r.workspaceTests?[w.id.uuidString],digest)
            XCTAssertNotNil(r.workspaceCommits?[w.id.uuidString])
            return .init(kind:"complete",message:"Tested")
        },call:{r,w,name,_ in
            if name=="workspace_test" {
                XCTAssertEqual(r.workspaceDirty?[w.id.uuidString],true)
                return "{\"passed\":true,\"testCount\":1,\"digest\":\""+digest+"\"}"
            }
            if name=="workspace_publish" {
                return "{\"commit\":\""+String(repeating:"b",count:40)+"\",\"digest\":\""+digest+"\"}"
            }
            return "{}"
        },verify:{_,_ in .init(kind:"accept",message:"Reviewed")})
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.programCalls,2)
    }
    func testSwarmAndHive() async throws {
        let dir = fixture(); defer { try? FileManager.default.removeItem(at:dir) }
        let runtime = MiataAgentRuntime(directory:dir)
        let run = try await runtime.create(prompt:"Build A and B",route:"miata/auto",tools:[])
        try await runtime.launch(run.id,decide:{ r,w in
            if w.parent != nil { return .init(kind:"complete",message:w.objective + " result") }
            if w.steps == 1 { return .init(kind:"swarm",message:"Split",tasks:["A","B"]) }
            return .init(kind:"complete",message:"Synthesized " + String(r.hive.count))
        },call:{ _,_,_,_ in XCTFail("Unexpected tool"); return "" })
        let done = try await wait(runtime,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.workers.count,3)
        XCTAssertEqual(done.workers[0].result,"Synthesized 2")
        XCTAssertEqual(done.hive.count,3)
        let reopened = MiataAgentRuntime(directory:dir)
        let persisted = try await reopened.snapshot(run.id)
        XCTAssertEqual(persisted.revision,done.revision)
    }
    func testProblemOriginalRepairsWhileChildContinues() async throws {
        let dir = fixture(); defer { try? FileManager.default.removeItem(at:dir) }
        let runtime = MiataAgentRuntime(directory:dir)
        let run = try await runtime.create(prompt:"Goal",route:"miata/auto",tools:[])
        try await runtime.launch(run.id,decide:{ _,w in
            if w.parent != nil { return .init(kind:"complete",message:"Independent continuation") }
            if w.steps == 1 { return .init(kind:"problem",message:"Broken dependency",tasks:["Independent portion"]) }
            return .init(kind:"complete",message:w.mode == "repair" ? "Repaired" : "Wrong mode")
        },call:{ _,_,_,_ in "" })
        let done = try await wait(runtime,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.workers[0].id,run.workers[0].id)
        XCTAssertEqual(done.workers[0].mode,"repair")
        XCTAssertEqual(done.workers[0].result,"Repaired")
        XCTAssertEqual(done.workers[1].parent,run.workers[0].id)
    }
    func testToolAndRetryLimit() async throws {
        let dir = fixture(); defer { try? FileManager.default.removeItem(at:dir) }
        let runtime = MiataAgentRuntime(directory:dir)
        let run = try await runtime.create(prompt:"Goal",route:"miata/auto",tools:["mmcp_sha256"])
        try await runtime.launch(run.id,decide:{ _,_ in
            .init(kind:"tool",message:"Call",tool:"mmcp_sha256",arguments:"{}")
        },call:{ _,_,_,_ in throw MiataAgentRuntime.Failure.invalid })
        let done = try await wait(runtime,run.id)
        XCTAssertEqual(done.status,"blocked")
        XCTAssertEqual(done.calls,3)
        XCTAssertEqual(done.workers[0].attempts,3)
    }
    func testControlRestoreKeepsBudgetAndRequiresReconciliation() throws {
        var control=AgentExecutionControl(now:Date(timeIntervalSince1970:100))
        let worker=UUID()
        for (name,safe) in [("mmcp_sha256",true),("workspace_write",false)] {
            control.operations.append(AgentOperation(id:UUID(),worker:worker,tool:name,argumentDigest:"fixture",
                goalRevision:1,destination:"fixture",startedAt:Date(),replaySafe:safe))
        }
        let id=UUID()
        var completed=AgentOperation(id:id,worker:worker,tool:"workspace_publish",argumentDigest:"fixture",
            goalRevision:1,destination:"fixture",startedAt:Date(),replaySafe:false)
        completed.state = .succeeded;completed.resultDigest="known receipt"
        control.operations.append(completed)
        control.recoveryCount=7
        var restored=try JSONDecoder().decode(AgentExecutionControl.self,from:JSONEncoder().encode(control))
        restored.restore()
        XCTAssertEqual(restored.operations[0].state,.failed)
        XCTAssertEqual(restored.operations[1].state,.uncertain)
        XCTAssertEqual(restored.operations[2].state,.succeeded)
        XCTAssertEqual(restored.operations[2].resultDigest,"known receipt")
        XCTAssertEqual(restored.operations[2].id,id)
        XCTAssertEqual(restored.recoveryCount,7)
        XCTAssertEqual(restored.deadline,control.deadline)
        XCTAssertFalse(restored.quiescent)
        XCTAssertEqual(restored.blocker,"operation-reconciliation-required")
    }
    func testControlLedgerBlocksUnknownSideEffect() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Mutate",route:"miata/auto",tools:["external_change"])
        try await rt.launch(run.id,decide:{_,_ in .init(kind:"tool",message:"Apply",tool:"external_change",arguments:"{}")},
            call:{r,w,_,_ in
                let checkpoint=try await rt.snapshot(r.id)
                XCTAssertEqual(checkpoint.control?.operations.count,1)
                XCTAssertEqual(checkpoint.control?.operations.first?.state,.dispatched)
                XCTAssertEqual(checkpoint.control?.operations.first?.worker,w.id)
                throw AgentStepFailure("timeout")
            })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"blocked")
        XCTAssertEqual(done.control?.operations.count,1)
        XCTAssertEqual(done.control?.operations.first?.state,.uncertain)
        XCTAssertEqual(done.control?.blocker,"operation-reconciliation-required")
        let restored=try await MiataAgentRuntime(directory:dir).snapshot(run.id)
        XCTAssertEqual(restored.control?.operations.first?.state,.uncertain)
        XCTAssertEqual(restored.control?.deadline,done.control?.deadline)
    }
    func testControlLedgerBatchPreservesPartialResults() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Batch",route:"miata/auto",tools:["mmcp_sha256","external_change"])
        try await rt.launch(run.id,decide:{_,_ in .init(kind:"program",message:"Batch",program:[
            .init(op:"batch",calls:[.init(tool:"mmcp_sha256",key:"one",arguments:"{}"),.init(tool:"external_change",key:"two",arguments:"{}")])
        ])},call:{_,_,name,_ in
            if name=="external_change" {
                try await Task.sleep(nanoseconds:30_000_000)
                throw AgentStepFailure("timeout")
            }
            return "confirmed result"
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"blocked")
        let success=try XCTUnwrap(done.control?.operations.first(where:{$0.tool=="mmcp_sha256"}))
        XCTAssertEqual(success.state,.succeeded)
        XCTAssertEqual(success.resultDigest,AgentExecutionControl.hash("confirmed result"))
        let result=dir.appendingPathComponent(run.id.uuidString+".operations").appendingPathComponent(success.id.uuidString+".result")
        XCTAssertEqual(try String(contentsOf:result,encoding:.utf8),"confirmed result")
        XCTAssertEqual(done.control?.operations.first(where:{$0.tool=="external_change"})?.state,.uncertain)
    }
    func testUnapprovedToolNeverRuns() async throws {
        let dir = fixture(); defer { try? FileManager.default.removeItem(at:dir) }
        let runtime = MiataAgentRuntime(directory:dir)
        let run = try await runtime.create(prompt:"Goal",route:"miata/auto",tools:[])
        try await runtime.launch(run.id,decide:{ _,_ in
            .init(kind:"tool",message:"Call",tool:"unauthorized",arguments:"{}")
        },call:{ _,_,_,_ in XCTFail("Unauthorized tool executed"); return "" })
        let done = try await wait(runtime,run.id)
        XCTAssertEqual(done.status,"blocked")
    }
    func testInterruptedRunExplicitResume() async throws {
        let dir = fixture(); defer { try? FileManager.default.removeItem(at:dir) }
        let runtime = MiataAgentRuntime(directory:dir)
        let run = try await runtime.create(prompt:"Goal",route:"miata/auto",tools:[])
        let reopened = MiataAgentRuntime(directory:dir)
        let interrupted = try await reopened.snapshot(run.id)
        XCTAssertEqual(interrupted.status,"interrupted")
        try await reopened.resume(run.id,decide:{ _,_ in .init(kind:"complete",message:"Resumed") },call:{ _,_,_,_ in "" })
        let done = try await wait(reopened,run.id)
        XCTAssertEqual(done.status,"complete")
    }
    func testModelBudget() async throws {
        let dir = fixture(); defer { try? FileManager.default.removeItem(at:dir) }
        let runtime = MiataAgentRuntime(directory:dir)
        let run = try await runtime.create(prompt:"Goal",route:"miata/auto",tools:[])
        try await runtime.launch(run.id,decide:{ _,w in .init(kind:"progress",message:"Not done "+String(w.steps)) },call:{ _,_,_,_ in "" })
        let done = try await wait(runtime,run.id)
        XCTAssertEqual(done.status,"blocked")
        XCTAssertEqual(done.calls,MiataAgentRuntime.callLimit)
    }

    func testControlRepeatedProposalAndRetrievalBreakers() async throws {
        for kind in ["progress","recall"] {
            let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
            let runtime=MiataAgentRuntime(directory:dir)
            let run=try await runtime.create(prompt:"Goal",route:"miata/auto",tools:[])
            try await runtime.launch(run.id,decide:{_,_ in .init(kind:kind,message:"Same query")},call:{_,_,_,_ in XCTFail("Unexpected tool");return ""})
            let done=try await wait(runtime,run.id)
            XCTAssertEqual(done.status,"blocked")
            XCTAssertEqual(done.calls,4)
            let reopened=MiataAgentRuntime(directory:dir)
            let saved=try await reopened.snapshot(run.id)
            if kind=="progress" {
                XCTAssertEqual(saved.workers[0].repeatedProposalCount,4)
                XCTAssertEqual(saved.workers[0].lastFailure,"repeated-identical-proposal")
            } else {
                XCTAssertEqual(saved.workers[0].stagnantRetrievalCount,4)
                XCTAssertEqual(saved.workers[0].lastFailure,"context-retrieval-stalled")
            }
        }
    }

    func testDependencyGraphAndReviewer() async throws {
        let dir=fixture(); defer {try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Build pipeline",route:"miata/auto",tools:[],verify:true)
        try await rt.launch(run.id,decide:{ r,w in
            if w.parent == nil && w.steps == 1 {
                return .init(kind:"swarm",message:"Plan",plan:[.init(key:"base",objective:"Base"),.init(key:"use",objective:"Use",after:["base"])])
            }
            if w.taskKey == "use" {
                XCTAssertEqual(r.workers.first{$0.taskKey == "base"}?.verification,"reviewed")
            }
            return .init(kind:"complete",message:w.objective)
        },call:{ _,_,_,_ in "" },verify:{ _,w in .init(kind:"accept",message:"Reviewed "+w.objective) })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.evidence?.count,3)
        XCTAssertEqual(done.workers[2].dependencies?.count,1)
    }
    func testCycleFailsClosed() async throws {
        let dir=fixture(); defer {try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Cycle",route:"miata/auto",tools:[])
        try await rt.launch(run.id,decide:{ _,_ in
            .init(kind:"swarm",message:"Cycle",plan:[.init(key:"a",objective:"A",after:["b"]),.init(key:"b",objective:"B",after:["a"])])
        },call:{ _,_,_,_ in "" })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"blocked")
        XCTAssertEqual(done.workers.count,1)
    }
    func testRejectedCompletionIsRepaired() async throws {
        let dir=fixture(); defer {try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Goal",route:"miata/auto",tools:[],verify:true)
        try await rt.launch(run.id,decide:{ _,w in
            .init(kind:"complete",message:w.mode == "repair" ? "Corrected" : "Unsupported")
        },call:{ _,_,_,_ in "" },verify:{ _,w in
            .init(kind:w.result == "Corrected" ? "accept":"reject",message:"Review evidence")
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.workers[0].result,"Corrected")
        XCTAssertEqual(done.workers[0].verificationAttempts,1)
    }
    func testVariablesAndContextRetrieval() async throws {
        let dir=fixture(); defer {try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Goal",route:"miata/auto",tools:[])
        try await rt.launch(run.id,decide:{ r,w in
            if w.steps == 1 {return .init(kind:"remember",message:"Fixture database uses SQLite",key:"storage")}
            if w.steps == 2 {return .init(kind:"recall",message:"database SQLite")}
            XCTAssertEqual(r.variables?[w.id.uuidString+"/storage"],"Fixture database uses SQLite")
            XCTAssertTrue(w.notes.contains{$0.contains("Retrieved journal")})
            return .init(kind:"complete",message:"Done")
        },call:{ _,_,_,_ in "" })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertFalse(MiataAgentRuntime.retrieve("SQLite",run:done).isEmpty)
    }

    func testWorkspaceCompletionRequiresTestEvidence() async throws {
        let dir=fixture(); defer {try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Edit",route:"miata/auto",tools:["workspace_write","workspace_test"],verify:true,workspace:.init(node:"fixture",context:"fixture"))
        try await rt.launch(run.id,decide:{ _,w in
            if w.steps == 1 {return .init(kind:"tool",message:"Edit",tool:"workspace_write",arguments:"{}")}
            if w.steps == 2 {return .init(kind:"complete",message:"Premature")}
            if w.steps == 3 {
                XCTAssertTrue(w.notes.contains{$0.contains("Completion blocked")})
                return .init(kind:"tool",message:"Test",tool:"workspace_test",arguments:"{}")
            }
            return .init(kind:"complete",message:"Tested")
        },call:{ r,w,name,_ in
            XCTAssertEqual(r.workspace?.context,"fixture")
            XCTAssertEqual(w.id,run.workers[0].id)
            if name=="workspace_publish" {return "{\"commit\":\""+String(repeating:"b",count:40)+"\",\"digest\":\""+String(repeating:"a",count:64)+"\"}"}
            return name=="workspace_test" ? "{\"passed\":true,\"testCount\":1,\"digest\":\""+String(repeating:"a",count:64)+"\"}" : "{}"
        },verify:{ _,_ in .init(kind:"accept",message:"Reviewed") })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertNotNil(done.workspaceTests?[done.workers[0].id.uuidString])
    }

    func testWorkspaceDependenciesIntegrateAndRetest() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Integrate A then B",route:"miata/auto",tools:["workspace_write","workspace_test"],verify:true,workspace:.init(node:"fixture",context:"fixture"))
        let digest=String(repeating:"a",count:64)
        try await rt.launch(run.id,decide:{ r,w in
            if w.parent==nil && w.steps==1 {
                return .init(kind:"swarm",message:"Plan",plan:[.init(key:"a",objective:"A"),.init(key:"b",objective:"B",after:["a"])])
            }
            if w.taskKey=="a" && w.steps==1 {
                return .init(kind:"tool",message:"Edit",tool:"workspace_write",arguments:"{}")
            }
            if w.taskKey=="b" {
                XCTAssertNotNil(r.workspaceIntegrated?[w.id.uuidString])
            }
            if r.workspaceTests?[w.id.uuidString]==nil {
                return .init(kind:"tool",message:"Test",tool:"workspace_test",arguments:"{}")
            }
            return .init(kind:"complete",message:"Done")
        },call:{ r,w,name,args in
            if name=="workspace_sync" {
                let o=try XCTUnwrap(try JSONSerialization.jsonObject(with:Data(args.utf8)) as? [String:Any])
                let dependencies=try XCTUnwrap(o["dependencies"] as? [[String:String]])
                let commits=dependencies.compactMap{$0["commit"]}
                return String(decoding:try JSONSerialization.data(withJSONObject:["integrated":commits]),as:UTF8.self)
            }
            if name=="workspace_test" {
                return String(decoding:try JSONSerialization.data(withJSONObject:["passed":true,"testCount":1,"digest":digest]),as:UTF8.self)
            }
            if name=="workspace_publish" {
                let commit=String(repeating:w.taskKey=="a" ? "a":w.taskKey=="b" ? "b":"c",count:40)
                return String(decoding:try JSONSerialization.data(withJSONObject:["commit":commit,"digest":digest]),as:UTF8.self)
            }
            return "{}"
        },verify:{ _,_ in .init(kind:"accept",message:"Reviewed evidence") })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.workspaceCommits?.count,3)
        XCTAssertEqual(done.workspaceIntegrated?[done.workers[0].id.uuidString]?.count,2)
    }
}

