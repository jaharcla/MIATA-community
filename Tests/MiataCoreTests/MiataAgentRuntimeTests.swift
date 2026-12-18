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
    func testNodeCapabilityDispatchPersistsRunScopedDestination() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Inspect registered node",route:"miata/auto",tools:["agent_node_call"])
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {
                return .init(kind:"tool",message:"Call matching node",tool:"agent_node_call",
                             arguments:#"{"node":"msi-raider","operation":"system.info","parameters":{}}"#)
            }
            XCTAssertEqual(r.control?.operations.first?.destination,"msi-raider")
            XCTAssertEqual(r.control?.operations.first?.goalRevision,r.control?.goalRevision)
            XCTAssertEqual(r.control?.operations.first?.worker,w.id)
            return .init(kind:"complete",message:"Node result received")
        },call:{r,w,name,args in
            let operation=try XCTUnwrap(r.control?.operations.first(where:{$0.worker==w.id && $0.tool==name}))
            XCTAssertEqual(operation.destination,"msi-raider")
            XCTAssertTrue(args.contains("system.info"))
            return #"{"id":"fixture","state":"succeeded"}"#
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        let restored=try await MiataAgentRuntime(directory:dir).snapshot(run.id)
        XCTAssertEqual(restored.control?.operations.first?.destination,"msi-raider")
        XCTAssertEqual(restored.control?.operations.first?.goalRevision,restored.control?.goalRevision)
    }
    func testUnavailableWorkspaceSelectionDoesNotSpendWorkerRecoveryBudget() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Find matching project",route:"miata/auto",tools:["safe"],workspaceRoutes:[])
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {return .init(kind:"switch_workspace",message:"Select missing context",key:"not-enrolled")}
            if w.steps==2 {
                XCTAssertEqual(w.attempts,0)
                XCTAssertTrue(r.journal?.contains(where:{$0.kind=="workspace_selection_unavailable"}) == true)
                return .init(kind:"tool",message:"Discover alternate route",tool:"safe",arguments:"{}")
            }
            return .init(kind:"complete",message:"Alternate route discovery done")
        },call:{_,_,name,_ in XCTAssertEqual(name,"safe");return "actual inventory"})
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.workers[0].attempts,0)
        XCTAssertNil(done.workspace)
    }
    func testConversationFollowupPersistsPriorResultWithoutInheritingToolGrants() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let first=try await rt.create(prompt:"Explain project",route:"miata/auto",tools:["old_tool"])
        try await rt.launch(first.id,decide:{_,_ in .init(kind:"complete",message:"Project is MIATA")},call:{_,_,_,_ in ""})
        let done=try await wait(rt,first.id)
        XCTAssertEqual(done.status,"complete")
        let second=try await rt.create(prompt:"What would you change?",route:"miata/auto",tools:["new_tool"],conversationParent:first.id)
        XCTAssertEqual(second.prompt,"What would you change?")
        XCTAssertEqual(second.workers[0].objective,second.prompt)
        XCTAssertEqual(second.tools,["new_tool"])
        XCTAssertEqual(second.conversationParent,first.id)
        XCTAssertEqual(second.conversationHistory?.first?.result,"Project is MIATA")
        XCTAssertEqual(second.conversationHistory?.first?.goal,"Explain project")
        let restored=try await MiataAgentRuntime(directory:dir).snapshot(second.id)
        XCTAssertEqual(restored.conversationHistory,second.conversationHistory)
        XCTAssertEqual(restored.conversationParent,first.id)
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
        XCTAssertEqual(done.callBudget,MiataAgentRuntime.callLimit)
        XCTAssertEqual(MiataAgentRuntime.executionSlots(.nominal),8)
        XCTAssertEqual(MiataAgentRuntime.executionSlots(.critical),1)
    }
    func testV3ProgramCannotBypassWorkspaceOrToolApproval() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Fixture",route:"miata/auto",tools:["workspace_write"],budget:AgentExecutionBudget())
        try await rt.launch(run.id,decide:{_,_ in .init(kind:"program",message:"Forbidden",program:[.init(op:"tool",key:"result",tool:"workspace_write",arguments:#"{"path":"source.py","text":"fixture"}"#)])},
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
                .init(op:"tool",key:"edit",tool:"workspace_write",arguments:#"{"path":"source.py","text":"fixture"}"#),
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
    func testMeshAuditReceiptRequiredAndRoutedSeparately() async throws {
        for accepted in [true,false] {
            let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
            let rt=MiataAgentRuntime(directory:dir)
            let binding=MiataAgentWorkspaceBinding(node:"codespace-fixture",context:"fixture",relayNode:"msi",auditNode:"msi")
            XCTAssertTrue(binding.validRoute)
            XCTAssertFalse(MiataAgentWorkspaceBinding(node:"codespace-fixture",context:"fixture",relayNode:"msi").validRoute)
            let run=try await rt.create(prompt:"Edit and verify on both nodes",route:"miata/auto",tools:["workspace_write","workspace_test"],verify:true,workspace:binding)
            let digest=String(repeating:"a",count:64),commit=String(repeating:"b",count:40)
            try await rt.launch(run.id,decide:{_,w in
                if w.steps==1 {return .init(kind:"program",message:"Edit and test",program:[
                    .init(op:"tool",key:"edit",tool:"workspace_write",arguments:#"{"path":"source.py","text":"fixture"}"#),
                    .init(op:"tool",key:"test",tool:"workspace_test",arguments:"{}")
                ])}
                return .init(kind:"complete",message:"Tested")
            },call:{r,w,name,_ in
                let operation=try XCTUnwrap(r.control?.operations.last(where:{$0.worker==w.id && $0.tool==name}))
                XCTAssertEqual(operation.destination,name=="workspace_audit" ? "msi":"codespace-fixture")
                let data:[String:Any]
                switch name {
                case "workspace_test":data=["passed":true,"testCount":9,"digest":digest]
                case "workspace_publish":data=["commit":commit,"digest":digest]
                case "workspace_audit":data=["verified":accepted,"commit":commit,"digest":digest,"executionNode":"msi"]
                default:data=[:]
                }
                return String(decoding:try JSONSerialization.data(withJSONObject:data),as:UTF8.self)
            },verify:{_,_ in .init(kind:"accept",message:"Reviewed")})
            let done=try await wait(rt,run.id)
            XCTAssertEqual(done.status,accepted ? "complete":"blocked")
            XCTAssertEqual(done.control?.operations.filter{$0.tool=="workspace_audit"}.count,1)
            XCTAssertEqual(done.workspaceCommits?[done.workers[0].id.uuidString],accepted ? commit:nil)
            if accepted {XCTAssertTrue((done.journal ?? []).contains{$0.kind=="workspace_independent_audit"})}
        }
    }
    func testICMPreflightViolationRepairsWithoutUncertainMutation() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Repair the preflight failure",route:"miata/auto",
            tools:["workspace_icm","workspace_replace","workspace_test"],workspace:.init(node:"fixture",context:"fixture"),icmRequired:true)
        let digest=String(repeating:"a",count:64)
        try await rt.launch(run.id,decide:{r,w in
            if w.icmStage=="initial" {
                if w.mode=="repair" {
                    XCTAssertTrue(w.lastFailure?.contains("icm-architect-context-only")==true)
                    XCTAssertTrue(r.control?.operations.isEmpty==true)
                    XCTAssertNil(r.control?.blocker)
                    return .init(kind:"complete",message:"Context initialized")
                }
                return .init(kind:"tool",message:"Premature edit",tool:"workspace_replace",arguments:#"{"path":"source.mjs","old":"x","new":"y"}"#)
            }
            if w.icmStage=="final" {return .init(kind:"complete",message:"Context maintained")}
            if r.workspaceTests?[w.id.uuidString] != digest {
                return .init(kind:"tool",message:"Verify",tool:"workspace_test",arguments:"{}")
            }
            return .init(kind:"complete",message:"Verified")
        },call:{_,w,name,_ in
            switch name {
            case "workspace_icm":return #"{"passed":true}"#
            case "workspace_test":XCTAssertTrue(["implementation","maintained"].contains(w.icmStage ?? ""));return "{\"passed\":true,\"testCount\":1,\"digest\":\""+digest+"\"}"
            case "workspace_publish":return "{\"commit\":\""+String(repeating:"b",count:40)+"\",\"digest\":\""+digest+"\"}"
            default:XCTFail("Rejected source edit reached executor");throw AgentStepFailure("unexpected-dispatch")
            }
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertTrue(done.control?.quiescent==true)
        XCTAssertFalse(done.control?.operations.contains(where:{$0.tool=="workspace_replace"}) ?? true)
        XCTAssertTrue((done.journal ?? []).contains{$0.kind=="failure" && $0.value.contains("icm-architect-context-only")})
    }
    func testReadOnlyWorkspaceFailureDoesNotBlockRecovery() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Read context",route:"miata/auto",tools:["workspace_read"],workspace:.init(node:"fixture",context:"fixture"))
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {return .init(kind:"tool",message:"Missing file",tool:"workspace_read",arguments:#"{"path":"missing.md"}"#)}
            if !(r.control?.operations.contains(where:{$0.tool=="workspace_read" && $0.state == .succeeded}) ?? false) {return .init(kind:"tool",message:"Known file",tool:"workspace_read",arguments:#"{"path":"AGENTS.md"}"#)}
            return .init(kind:"complete",message:"Read complete")
        },call:{_,_,_,args in
            if args.contains("missing.md") {throw AgentStepFailure("missing-path")}
            return #"{"text":"context"}"#
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.control?.operations.map{$0.state},[.failed,.succeeded])
        XCTAssertNil(done.control?.blocker)
    }
    func testMissingContextIsObservationAndFileGetUsesApprovedRead() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Inspect source",route:"miata/auto",tools:["workspace_read","workspace_write"],workspace:.init(node:"fixture",context:"fixture"))
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {
                return .init(kind:"program",message:"Inspect a file",program:[.init(op:"get",source:"AGENTS.md")])
            }
            if w.steps==2 {
                return .init(kind:"program",message:"Read an absent variable",program:[
                    .init(op:"get",source:"missing_plan"),
                    .init(op:"tool",key:"unexpected",tool:"workspace_write",arguments:#"{"path":"source.mjs","text":"must not be written"}"#)])
            }
            XCTAssertTrue(w.contextLookupNotice?.contains("missing_plan")==true)
            XCTAssertEqual(w.attempts,0)
            XCTAssertEqual(r.control?.recoveryCount,0)
            return .init(kind:"complete",message:"Read only")
        },call:{_,_,name,args in
            XCTAssertEqual(name,"workspace_read")
            let obj=try XCTUnwrap(try JSONSerialization.jsonObject(with:Data(args.utf8)) as? [String:Any])
            XCTAssertEqual(obj["path"] as? String,"AGENTS.md")
            return #"{"path":"AGENTS.md","offset":0,"text":"Instructions","nextOffset":null}"#
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.control?.operations.filter{$0.tool=="workspace_read"}.count,1)
        XCTAssertEqual(done.control?.operations.filter{$0.tool=="workspace_write"}.count,0)
        XCTAssertTrue(done.journal?.contains(where:{$0.kind=="context_lookup"})==true)
        XCTAssertFalse(done.journal?.contains(where:{$0.kind=="failure"})==true)
    }
    func testMissingTypedMutationReferenceNeverDispatches() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Inspect reference safety",route:"miata/auto",tools:["workspace_write"],workspace:.init(node:"fixture",context:"fixture"))
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {
                return .init(kind:"program",message:"Missing input",program:[
                    .init(op:"tool",key:"result",tool:"workspace_write",arguments:#"{"path":"source.mjs","text":{"source":"missing_code"}}"#)])
            }
            XCTAssertTrue(w.contextLookupNotice?.contains("missing_code")==true)
            XCTAssertEqual(w.attempts,0)
            return .init(kind:"complete",message:"No write needed")
        },call:{_,_,_,_ in XCTFail("Unresolved mutation dispatched");return "{}"})
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.control?.operations.count,0)
        XCTAssertEqual(done.control?.recoveryCount,0)
        XCTAssertEqual(done.status,"complete")
    }
    func testWorkspaceProgramResolvesTypedSourceAndRejectsTestMutation() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let binding=MiataAgentWorkspaceBinding(node:"fixture",context:"fixture")
        let run=try await rt.create(prompt:"Edit source",route:"miata/auto",tools:["workspace_write","workspace_test"],workspace:binding)
        try await rt.launch(run.id,decide:{r,w in
            if r.control?.operations.contains(where:{$0.tool=="workspace_write" && $0.state == .succeeded})==true {
                if r.workspaceTests?[w.id.uuidString]==nil {return .init(kind:"tool",message:"Test",tool:"workspace_test",arguments:"{}")}
                return .init(kind:"complete",message:"Edited and tested")
            }
            let source=AgentProgramInstruction(op:"set",key:"tilde_impl",value:"let x = 2;\n")
            let write=AgentProgramInstruction(op:"tool",key:"write_result",tool:"workspace_write",arguments:#"{"path":"provider-parser.mjs","text":{"source":"tilde_impl"}}"#)
            if w.lastFailure?.contains("immutable-acceptance-tests")==true {
                return .init(kind:"program",message:"Corrected program",program:[source,write])
            }
            let forbidden=AgentProgramInstruction(op:"tool",key:"test",tool:"workspace_write",arguments:#"{"path":"test/provider-parser.test.mjs","text":"bad"}"#)
            return .init(kind:"program",message:"Program with forbidden destination",program:[source,write,forbidden])
        },call:{_,_,name,args in
            if name=="workspace_test" {return #"{"passed":true,"testCount":1,"digest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}"#}
            if name=="workspace_publish" {return #"{"commit":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","digest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}"#}
            XCTAssertEqual(name,"workspace_write")
            let obj=try XCTUnwrap(try JSONSerialization.jsonObject(with:Data(args.utf8)) as? [String:Any])
            XCTAssertEqual(obj["path"] as? String,"provider-parser.mjs")
            XCTAssertEqual(obj["text"] as? String,"let x = 2;\n")
            return #"{"written":"provider-parser.mjs","digest":"fixture"}"#
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.control?.operations.filter{$0.tool=="workspace_write"}.count,1)
        XCTAssertNil(done.control?.blocker)
        XCTAssertTrue(done.journal?.contains(where:{$0.kind=="failure" && $0.value.contains("immutable-acceptance-tests")})==true)
    }
    func testMutationPreflightRejectsUnresolvedReferencesAndBadPaths() throws {
        let binding=MiataAgentWorkspaceBinding(node:"fixture",context:"infiniteboard-benchmark")
        XCTAssertThrowsError(try AgentWorkspaceArguments.validate(#"{"path":"provider-parser.mjs","text":{"source":"missing"}}"#,tool:"workspace_write",workspace:binding))
        XCTAssertThrowsError(try AgentWorkspaceArguments.validate(#"{"path":"test/a.mjs","text":"bad"}"#,tool:"workspace_write",workspace:binding))
        XCTAssertThrowsError(try AgentWorkspaceArguments.validate(#"{"path":"provider-parser.mjs","old":"x","new":"y","count":true}"#,tool:"workspace_replace",workspace:binding))
        XCTAssertNoThrow(try AgentWorkspaceArguments.validate(#"{"path":"provider-parser.mjs","old":"x","new":"y"}"#,tool:"workspace_replace",workspace:binding))
    }
    func testDuplicateWorkspaceReadUsesReceiptAndChangesStrategy() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Inspect the source",route:"miata/auto",tools:["workspace_read"],workspace:.init(node:"fixture",context:"fixture"))
        try await rt.launch(run.id,decide:{r,w in
            if w.lastFailure?.contains("read-repeated-without-change")==true {
                return .init(kind:"complete",message:"Read evidence retained; change strategy")
            }
            let hits=w.readCacheHits?.values.reduce(0,+) ?? 0
            let args=hits==0 && w.steps==1 ? #"{"path":"module.swift"}"# : #"{"path":"module.swift","offset":0}"#
            return .init(kind:"tool",message:"Read file",tool:"workspace_read",arguments:args)
        },call:{_,_,name,_ in
            XCTAssertEqual(name,"workspace_read")
            return #"{"path":"module.swift","offset":0,"text":"let x = 1","nextOffset":null}"#
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.control?.operations.filter{$0.tool=="workspace_read"}.count,1)
        XCTAssertEqual(done.journal?.filter{$0.kind=="workspace_cache_hit"}.count,1)
        XCTAssertNil(done.control?.blocker)
    }
    func testWorkspaceReadReceiptInvalidatedByMutationAndWorkspaceSwitch() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let binding=MiataAgentWorkspaceBinding(node:"fixture",context:"fixture")
        var run=try await rt.create(prompt:"Read source",route:"miata/auto",tools:["workspace_read"],workspace:binding)
        let worker=run.workers[0].id
        let digest=AgentExecutionControl.hash(#"{"offset":0,"path":"source.mjs"}"#)
        var read=AgentOperation(id:UUID(),worker:worker,tool:"workspace_read",argumentDigest:digest,goalRevision:1,destination:binding.destination(for:"workspace_read"),startedAt:Date(),replaySafe:true)
        read.workspaceContext=binding.context;read.state = .succeeded;read.applied=true
        read.resultDigest=AgentExecutionControl.hash("receipt")
        run.control?.operations=[read]
        XCTAssertEqual(MiataAgentRuntime.cachedWorkspaceRead(run:run,worker:worker,digest:digest)?.id,read.id)
        var edit=AgentOperation(id:UUID(),worker:worker,tool:"workspace_replace",argumentDigest:"edit",goalRevision:1,destination:binding.destination(for:"workspace_replace"),startedAt:Date(),replaySafe:false)
        edit.workspaceContext=binding.context;edit.state = .succeeded;edit.applied=true
        run.control?.operations.append(edit)
        XCTAssertNil(MiataAgentRuntime.cachedWorkspaceRead(run:run,worker:worker,digest:digest))
        run.control?.operations=[read]
        run.workspaceHistory=[.init(binding:binding,operationEnd:1,tests:[:],commits:[:])]
        XCTAssertNil(MiataAgentRuntime.cachedWorkspaceRead(run:run,worker:worker,digest:digest))
    }
    func testDecisionEvidenceIncludesRecentUnrelatedToolResult() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        var run=try await rt.create(prompt:"Fix parser",route:"miata/auto",tools:[])
        let worker=run.workers[0]
        run.journal=(1...20).map{.init(sequence:$0,worker:worker.id,kind:"progress",value:"fix parser")}
        run.journal?.append(.init(sequence:21,worker:worker.id,kind:"tool_result",value:"{\"text\":\"const n = 42\",\"nextOffset\":null}"))
        let evidence=MiataAgentRuntime.decisionEvidence(worker,run:run)
        XCTAssertTrue(evidence.contains{$0.sequence==21})
        XCTAssertEqual(evidence.map(\.sequence),evidence.map(\.sequence).sorted())
    }
    func testInternalControllerToolDispatchContract() {
        XCTAssertEqual(MiataAgentRuntime.internalWorkspaceTools,Set(["workspace_publish","workspace_sync","workspace_audit","workspace_bootstrap"]))
        XCTAssertFalse(MiataAgentRuntime.internalWorkspaceTools.contains("workspace_write"))
    }
    func testControllerBootstrapsEnrolledContextWithoutModelSetup() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let route=AgentWorkspaceRouting.enrolledRelays[0]
        let digest=String(repeating:"a",count:64),commit=String(repeating:"b",count:40)
        let run=try await rt.create(prompt:"Implement task",route:"miata/auto",tools:["workspace_icm","workspace_test"],workspace:route,icmRequired:true)
        try await rt.launch(run.id,decide:{r,w in
            XCTAssertNotEqual(w.icmStage,"initial")
            XCTAssertTrue(r.control?.operations.contains(where:{$0.tool=="workspace_bootstrap" && $0.state == .succeeded && $0.applied})==true)
            if w.icmStage=="final" {return .init(kind:"complete",message:"Context maintained")}
            if w.icmStage=="maintained" && r.workspaceTests?[w.id.uuidString]==nil {return .init(kind:"tool",message:"Verify",tool:"workspace_test",arguments:"{}")}
            return .init(kind:"complete",message:"Verified")
        },call:{_,w,name,_ in
            switch name {
            case "workspace_bootstrap":
                XCTAssertEqual(w.icmStage,"initial");return #"{"passed":true,"changed":true}"#
            case "workspace_icm":return #"{"passed":true}"#
            case "workspace_test":return String(decoding:try JSONSerialization.data(withJSONObject:["passed":true,"testCount":9,"digest":digest]),as:UTF8.self)
            case "workspace_publish":return String(decoding:try JSONSerialization.data(withJSONObject:["commit":commit,"digest":digest]),as:UTF8.self)
            case "workspace_audit":return String(decoding:try JSONSerialization.data(withJSONObject:["verified":true,"commit":commit,"digest":digest,"executionNode":"msi-raider"]),as:UTF8.self)
            default:throw AgentStepFailure("unexpected-dispatch")
            }
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.workspaceCommits?.values.first,commit)
    }
    func testRecoverableErrorsSeparatedByConfirmedProgressDoNotAccumulate() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Read repeatedly",route:"miata/auto",tools:["workspace_read"],workspace:.init(node:"fixture",context:"fixture"))
        try await rt.launch(run.id,decide:{r,w in
            let succeeded=r.control?.operations.filter{$0.state == .succeeded}.count ?? 0
            if succeeded>=4 {return .init(kind:"complete",message:"Recovered four times")}
            let path=w.attempts==0 ? "missing-\(succeeded).md":"known-\(succeeded).md"
            return .init(kind:"tool",message:"Read",tool:"workspace_read",arguments:"{\"path\":\""+path+"\"}")
        },call:{_,_,_,args in
            if args.contains("missing-"){throw AgentStepFailure("missing-path")}
            return #"{"text":"context"}"#
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.control?.recoveryCount,4)
        XCTAssertNil(done.control?.blocker)
    }
    func testAutomaticWorkspaceSwitchArchivesEvidenceAndRetainsGoal() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let first=MiataAgentWorkspaceBinding(node:"node-a",context:"alpha")
        let second=MiataAgentWorkspaceBinding(node:"node-b",context:"beta")
        let digestA=String(repeating:"a",count:64),digestB=String(repeating:"b",count:64)
        let commitA=String(repeating:"c",count:40),commitB=String(repeating:"d",count:40)
        let launchID=UUID()
        let run=try await rt.create(prompt:"Change alpha and beta",route:"miata/auto",tools:["workspace_icm","workspace_replace","workspace_test"],workspaceRoutes:[first,second],requestID:launchID)
        XCTAssertEqual(run.id,launchID);XCTAssertNil(run.workspace)
        try await rt.launch(run.id,decide:{r,w in
            guard let binding=r.workspace else {return .init(kind:"switch_workspace",message:"Start alpha",key:"alpha")}
            let isA=binding==first
            let digest=isA ? digestA:digestB
            if w.icmStage=="initial" || w.icmStage=="final" {return .init(kind:"complete",message:"ICM context ready")}
            if r.workspaceDirty?[w.id.uuidString] != true {
                return .init(kind:"tool",message:"Edit",tool:"workspace_replace",arguments:#"{"path":"source.mjs","old":"x","new":"y"}"#)
            }
            if isA && w.icmStage=="implementation" && !(r.journal ?? []).contains(where:{$0.kind=="failure" && $0.value.contains("workspace-switch-deferred")}) {
                return .init(kind:"switch_workspace",message:"Premature switch must be rejected",key:"beta")
            }
            if w.icmStage != "maintained" {return .init(kind:"complete",message:"Ready for final context check")}
            if r.workspaceTests?[w.id.uuidString] != digest {
                return .init(kind:"tool",message:"Test current workspace",tool:"workspace_test",arguments:"{}")
            }
            if isA {return .init(kind:"switch_workspace",message:"Alpha committed, switch beta",key:"beta")}
            return .init(kind:"complete",message:"Both projects complete")
        },call:{r,_,name,args in
            switch name {
            case "agent_workspace_route_check":
                let route=try JSONDecoder().decode(MiataAgentWorkspaceBinding.self,from:Data(args.utf8))
                XCTAssertTrue([first,second].contains(route));return #"{"eligible":true}"#
            case "workspace_icm":return #"{"passed":true}"#
            case "workspace_replace":return #"{"changed":true}"#
            case "workspace_test":
                let digest=r.workspace==first ? digestA:digestB
                return String(decoding:try JSONSerialization.data(withJSONObject:["passed":true,"digest":digest,"testCount":1]),as:UTF8.self)
            case "workspace_publish":
                let isA=r.workspace==first
                return String(decoding:try JSONSerialization.data(withJSONObject:["digest":isA ? digestA:digestB,"commit":isA ? commitA:commitB]),as:UTF8.self)
            default:throw AgentStepFailure("unexpected-dispatch")
            }
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.id,launchID)
        XCTAssertEqual(done.prompt,"Change alpha and beta")
        XCTAssertEqual(done.workspace,second)
        XCTAssertEqual(done.workspaceHistory?.count,1)
        XCTAssertEqual(done.workspaceHistory?.first?.binding,first)
        XCTAssertEqual(done.workspaceHistory?.first?.commits.values.first,commitA)
        XCTAssertEqual(done.workspaceCommits?.values.first,commitB)
        XCTAssertTrue(done.control?.operations.contains(where:{$0.workspaceContext=="alpha" && $0.tool=="workspace_publish"})==true)
        XCTAssertTrue(done.control?.operations.contains(where:{$0.workspaceContext=="beta" && $0.tool=="workspace_publish"})==true)
        XCTAssertNil(done.control?.blocker)
        do {
            _=try await rt.create(prompt:"Duplicate",route:"miata/auto",tools:[],requestID:launchID)
            XCTFail("Duplicate launch ID must not start another run")
        } catch {}
    }
    func testAutomaticWorkspaceRoutingUsesEnrolledRelayAndRejectsUnavailable() throws {
        let now=Date()
        let msi=NodeReport(id:"msi-raider",capabilities:["agent.miata.infiniteboard-benchmark","agent.miata.infiniteboard-benchmark-audit"],cpu:"fixture",gpu:"",memoryBytes:1,storageBytes:1,updatedAt:now)
        let snapshot=NodeSnapshot(nodes:[msi.id:msi])
        let routes=AgentWorkspaceRouting.candidates(snapshot,now:now)
        XCTAssertEqual(routes,AgentWorkspaceRouting.enrolledRelays)
        XCTAssertEqual(AgentWorkspaceRouting.initial(goal:"Fix InfiniteBoard parser",candidates:routes),routes.first)
        XCTAssertNil(AgentWorkspaceRouting.initial(goal:"Summarize my notes",candidates:routes))
        XCTAssertTrue(AgentWorkspaceRouting.candidates(snapshot,now:now.addingTimeInterval(180)).isEmpty)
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
    func testContinuousRunDefaultsAndExplicitStop() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let runtime=MiataAgentRuntime(directory:dir)
        let run=try await runtime.create(prompt:"Continuous recovery",route:"miata/auto",tools:[])
        XCTAssertEqual(run.control?.continuous,true)
        try await runtime.launch(run.id,decide:{_,_ in
            .init(kind:"problem",message:"Retry with another strategy")
        },call:{_,_,_,_ in ""})
        try await Task.sleep(nanoseconds:100_000_000)
        try await runtime.cancel(run.id)
        let stopped=try await runtime.snapshot(run.id)
        XCTAssertEqual(stopped.status,"cancelled")
        try await Task.sleep(nanoseconds:200_000_000)
        let later=try await runtime.snapshot(run.id)
        XCTAssertEqual(later.status,"cancelled")
        XCTAssertEqual(later.calls,stopped.calls)
    }
    func testToolAndRetryLimit() async throws {
        let dir = fixture(); defer { try? FileManager.default.removeItem(at:dir) }
        let runtime = MiataAgentRuntime(directory:dir)
        let run = try await runtime.create(prompt:"Goal",route:"miata/auto",tools:["mmcp_sha256"],budget:AgentExecutionBudget())
        try await runtime.launch(run.id,decide:{ _,_ in
            .init(kind:"tool",message:"Call",tool:"mmcp_sha256",arguments:"{}")
        },call:{ _,_,_,_ in throw MiataAgentRuntime.Failure.invalid })
        let done = try await wait(runtime,run.id)
        XCTAssertEqual(done.status,"blocked")
        XCTAssertLessThanOrEqual(done.calls,MiataAgentRuntime.retryLimit)
        XCTAssertGreaterThan(done.workers[0].attempts,0)
    }
    func testSuccessfulMutationResetsWorkerAttempts() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Recover and succeed",route:"miata/auto",tools:["agent_mcp_call"])
        try await rt.launch(run.id,decide:{_,w in
            if w.steps==1 {
                return .init(kind:"tool",message:"Bad call",tool:"agent_mcp_call",
                             arguments:#"{"server":"colab","tool":"execute_code","arguments":{}}"#)
            }
            if w.steps==2 {
                return .init(kind:"tool",message:"Good call",tool:"agent_mcp_call",
                             arguments:#"{"server":"colab","tool":"execute_code","arguments":{"session":"s","code":"print(1)"}}"#)
            }
            XCTAssertEqual(w.attempts,0)
            return .init(kind:"complete",message:"Recovered")
        },call:{_,w,_,_ in
            if w.steps==1 {throw AgentPreflightRejection("cloud-operation-outside-run-scope")}
            return #"{"ok":true}"#
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.workers[0].attempts,0)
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
        let run=try await rt.create(prompt:"Batch",route:"miata/auto",tools:["mmcp_sha256","mmcp_text_stats"],budget:AgentExecutionBudget())
        try await rt.launch(run.id,decide:{_,_ in .init(kind:"program",message:"Batch",program:[
            .init(op:"batch",calls:[.init(tool:"mmcp_sha256",key:"one",arguments:"{}"),.init(tool:"mmcp_text_stats",key:"two",arguments:"{}")])
        ])},call:{_,_,name,_ in
            if name=="mmcp_text_stats" {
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
        XCTAssertEqual(done.control?.operations.first(where:{$0.tool=="mmcp_text_stats"})?.state,.failed)
    }
    func testBatchRejectsUnsafeToolBeforeDispatch() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Batch safety",route:"miata/auto",tools:["mmcp_sha256","external_change"],budget:AgentExecutionBudget())
        try await rt.launch(run.id,decide:{_,_ in .init(kind:"program",message:"Unsafe batch",program:[
            .init(op:"batch",calls:[.init(tool:"mmcp_sha256",key:"one",arguments:"{}"),.init(tool:"external_change",key:"two",arguments:"{}")])
        ])},call:{_,_,_,_ in XCTFail("Unsafe batch dispatched");return ""})
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"blocked")
        XCTAssertEqual(done.control?.operations.count,0)
    }
    func testWorkspaceReadBatchUsesOrderedFencesAndStoresResults() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Read repository",route:"miata/auto",tools:["workspace_read"],workspace:.init(node:"fixture",context:"fixture"))
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {return .init(kind:"program",message:"Read files",program:[.init(op:"batch",calls:[
                .init(tool:"workspace_read",key:"a",arguments:#"{"path":"AGENTS.md"}"#),
                .init(tool:"workspace_read",key:"b",arguments:#"{"path":"CONTEXT.md"}"#)])])}
            XCTAssertNotNil(r.variables?[w.id.uuidString+"/a"])
            XCTAssertNotNil(r.variables?[w.id.uuidString+"/b"])
            return .init(kind:"complete",message:"Read")
        },call:{r,_,_,args in
            XCTAssertEqual(r.control?.inFlight,1)
            return args
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.control?.operations.count,2)
        XCTAssertEqual(done.journal?.filter{$0.kind=="batch_tool_result"}.count,2)
        XCTAssertEqual(done.journal?.filter{$0.kind=="batch_group"}.count,2)
    }
    func testUnapprovedToolNeverRuns() async throws {
        let dir = fixture(); defer { try? FileManager.default.removeItem(at:dir) }
        let runtime = MiataAgentRuntime(directory:dir)
        let run = try await runtime.create(prompt:"Goal",route:"miata/auto",tools:[],budget:AgentExecutionBudget())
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
    func testKaggleCreateReceiptReusedAcrossAliasesAndDifferentSourceRejected() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Create and read notebook",route:"miata/auto",tools:["agent_mcp_call","agent_cloud_compute"])
        let args = #"{"server":"kaggle","tool":"save_notebook","arguments":{"request":{"text":"print(1)"}}}"#
        let different = #"{"server":"kaggle","tool":"save_notebook","arguments":{"request":{"text":"print(2)"}}}"#
        let receipt = "{\"kernel_id\":123,\"version_number\":1,\"ref\":\"/code/owner/"+AgentCapabilityPolicy.ownedPrefix(run.id)+"\"}"
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {return .init(kind:"tool",message:"Create",tool:"agent_mcp_call",arguments:args)}
            if w.steps==2 {return .init(kind:"tool",message:"Reuse",tool:"agent_cloud_compute",arguments:args)}
            if w.steps==3 {return .init(kind:"tool",message:"Duplicate different source",tool:"agent_cloud_compute",arguments:different)}
            XCTAssertEqual(r.control?.operations.count,1)
            XCTAssertTrue(r.journal?.contains(where:{$0.kind=="cloud_receipt_reused"}) == true)
            XCTAssertTrue(w.lastFailure?.contains("kaggle-notebook-already-created")==true)
            return .init(kind:"complete",message:"Use original notebook status")
        },call:{_,_,name,_ in
            XCTAssertEqual(name,"agent_mcp_call")
            return receipt
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.control?.operations.count,1)
    }

    func testProgramAcknowledgesSuccessfulCloudReceiptBeforeLaterUncertainOperation() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Run sequential tools",route:"miata/auto",tools:["agent_cloud_compute"])
        try await rt.launch(run.id,decide:{_,_ in .init(kind:"program",message:"Two calls",program:[
            .init(op:"tool",key:"first",tool:"agent_cloud_compute",arguments:"{\"part\":1}"),
            .init(op:"tool",key:"second",tool:"agent_cloud_compute",arguments:"{\"part\":2}")
        ])},call:{_,_,_,args in
            if args.contains("2") {throw AgentStepFailure("upstream-tool-error")}
            return "durable first result"
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"blocked")
        XCTAssertEqual(done.control?.operations.first?.applied,true)
        XCTAssertEqual(done.control?.operations.last?.state,.uncertain)
        XCTAssertEqual(done.variables?[done.workers[0].id.uuidString+"/first"],"durable first result")
    }
    func testModelBudget() async throws {
        let dir = fixture(); defer { try? FileManager.default.removeItem(at:dir) }
        let runtime = MiataAgentRuntime(directory:dir)
        let run = try await runtime.create(prompt:"Goal",route:"miata/auto",tools:[],budget:AgentExecutionBudget(modelCalls:12))
        try await runtime.launch(run.id,decide:{ _,w in .init(kind:"progress",message:"Not done "+String(w.steps)) },call:{ _,_,_,_ in "" })
        let done = try await wait(runtime,run.id)
        XCTAssertEqual(done.status,"blocked")
        XCTAssertEqual(done.calls,12)
    }

    func testControlRepeatedProposalAndRetrievalBreakers() async throws {
        for kind in ["progress","recall"] {
            let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
            let runtime=MiataAgentRuntime(directory:dir)
            let run=try await runtime.create(prompt:"Goal",route:"miata/auto",tools:[],budget:AgentExecutionBudget())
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
        let run=try await rt.create(prompt:"Cycle",route:"miata/auto",tools:[],budget:AgentExecutionBudget())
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
            if w.steps == 1 {return .init(kind:"tool",message:"Edit",tool:"workspace_write",arguments:#"{"path":"source.py","text":"fixture"}"#)}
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
                return .init(kind:"tool",message:"Edit",tool:"workspace_write",arguments:#"{"path":"source.py","text":"fixture"}"#)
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
    func testCatalogueReadCacheReusesExactQueryAndProtectsBudget() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Find a capability",route:"miata/auto",tools:["agent_tool_search"])
        try await rt.launch(run.id,decide:{r,w in
            if w.steps<=2 {
                let args=w.steps==1 ? #"{"query":"Colab   list runtimes"}"# : #"{"query":"colab list runtimes"}"#
                return .init(kind:"tool",message:"Discover",tool:"agent_tool_search",arguments:args)
            }
            return .init(kind:"complete",message:"Found")
        },call:{_,_,_,_ in #"{"tools":[{"server":"colab","tool":"list_runtimes","mode":"read"}]}"#})
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.control?.operations.filter{$0.tool=="agent_tool_search"}.count,1)
        XCTAssertTrue(done.journal?.contains(where:{$0.kind=="catalogue_cache_hit"})==true)
        XCTAssertTrue(done.journal?.contains(where:{$0.kind=="capability_discovery"})==true)
    }
    func testUnifiedReadBatchActuallyDispatchesAndStoresResults() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Read cloud state",route:"miata/auto",tools:["agent_mcp_call"])
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {return .init(kind:"program",message:"Batch",program:[.init(op:"batch",calls:[
                .init(tool:"agent_mcp_call",key:"runtimes",arguments:#"{"server":"colab","tool":"list_runtimes","arguments":{}}"#),
                .init(tool:"agent_mcp_call",key:"dataset",arguments:#"{"server":"kaggle","tool":"get_dataset_info","arguments":{}}"#)])])}
            XCTAssertNotNil(r.variables?[w.id.uuidString+"/runtimes"])
            XCTAssertNotNil(r.variables?[w.id.uuidString+"/dataset"])
            return .init(kind:"complete",message:"Done")
        },call:{_,_,_,args in args})
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.control?.operations.count,2)
        XCTAssertTrue(done.control?.operations.allSatisfy{$0.replaySafe && $0.state == .succeeded}==true)
        XCTAssertEqual(done.journal?.filter{$0.kind=="batch_group"}.count,1)
        XCTAssertEqual(done.journal?.filter{$0.kind=="batch_tool_result"}.count,2)
    }
    func testPartialBatchPreservesSuccessWithoutUsingRetryBudget() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Read two datasets",route:"miata/auto",tools:["mmcp_sha256","mmcp_text_stats"])
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {return .init(kind:"program",message:"Batch",program:[
                .init(op:"set",key:"missing",value:"stale"),
                .init(op:"batch",calls:[.init(tool:"mmcp_sha256",key:"good",arguments:"{}"),.init(tool:"mmcp_text_stats",key:"missing",arguments:"{}")]),
                .init(op:"set",key:"should_not_run",value:"bad")])}
            XCTAssertEqual(r.variables?[w.id.uuidString+"/good"],"confirmed")
            XCTAssertNil(r.variables?[w.id.uuidString+"/missing"])
            XCTAssertNil(r.variables?[w.id.uuidString+"/should_not_run"])
            XCTAssertEqual(w.attempts,0)
            XCTAssertEqual(r.control?.recoveryCount,0)
            XCTAssertTrue(w.contextLookupNotice?.contains("missing") == true)
            return .init(kind:"complete",message:"Preserved successful lookup")
        },call:{_,_,name,_ in
            if name=="mmcp_text_stats" {throw AgentStepFailure("lookup-not-found")}
            return "confirmed"
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.journal?.filter{$0.kind=="batch_partial_observation"}.count,1)
        XCTAssertEqual(done.control?.recoveryCount,0)
    }
    func testDeniedDelegationDoesNotReportBudgetExhausted() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Inspect cloud",route:"miata/auto",tools:["mmcp_sha256"],workspaceRoutes:[.init(node:"fixture",context:"fixture")])
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {return .init(kind:"problem",message:"Select alternative",tasks:["Another worker"])}
            XCTAssertEqual(r.workers.count,1)
            if w.steps==2 {
                XCTAssertTrue(w.contextLookupNotice?.contains("Delegation was not admitted")==true)
                return .init(kind:"tool",message:"Continue",tool:"mmcp_sha256",arguments:"{}")
            }
            return .init(kind:"complete",message:"Read complete")
        },call:{_,_,_,_ in "confirmed"})
        let done=try await wait(rt,run.id)
        XCTAssertTrue(done.journal?.contains(where:{$0.kind=="delegation_deferred"})==true)
        XCTAssertFalse(done.journal?.contains(where:{$0.value.contains("agent-budget-exhausted")})==true)
        XCTAssertEqual(done.control?.operations.count,1)
    }
    func testRestoredRunRetainsVariablesGoalAndWorkspaceBinding() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Keep original goal",route:"miata/auto",tools:[],workspace:.init(node:"msi-raider",context:"miata-core"))
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {return .init(kind:"remember",message:"persisted-value",key:"checkpoint/token")}
            XCTAssertEqual(r.variables?[w.id.uuidString+"/checkpoint/token"],"persisted-value")
            return .init(kind:"complete",message:"Saved")
        },call:{_,_,_,_ in ""})
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        let restored=try await MiataAgentRuntime(directory:dir).snapshot(run.id)
        XCTAssertEqual(restored.prompt,"Keep original goal")
        XCTAssertEqual(restored.control?.goalRevision,done.control?.goalRevision)
        XCTAssertEqual(restored.workspace?.node,"msi-raider")
        XCTAssertEqual(restored.workspace?.context,"miata-core")
        XCTAssertEqual(restored.variables?[run.workers[0].id.uuidString+"/checkpoint/token"],"persisted-value")
    }
    func testMissingNodeCapabilityRejectionDoesNotBecomeUncertain() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Run remote command",route:"miata/auto",tools:["agent_node_call"])
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {
                return .init(kind:"tool",message:"Call missing capability",tool:"agent_node_call",
                             arguments:#"{"node":"acer-node","operation":"shell.exec","parameters":{"command":"echo hi"}}"#)
            }
            XCTAssertNil(r.control?.blocker)
            XCTAssertEqual(r.control?.operations.first?.state,.failed)
            XCTAssertEqual(r.control?.operations.first?.destination,"acer-node")
            XCTAssertEqual(r.control?.operations.first?.diagnostic,"node-operation-unavailable")
            return .init(kind:"complete",message:"Handled missing capability")
        },call:{_,_,_,_ in
            throw AgentPreflightRejection("node-operation-unavailable")
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.control?.operations.first?.state,.failed)
    }
    func testNonCooperativeToolTimesOutWithoutBlockingRuntime() async throws {
        let started=Date()
        do {
            _=try await MiataAgentRuntime.callWithTimeout(seconds:1) {
                let deadline=Date().addingTimeInterval(15)
                while Date()<deadline {
                    try? await Task.sleep(nanoseconds:100_000_000)
                }
                return "late-result"
            }
            XCTFail("Expected operation-wall-clock-timeout")
        } catch {
            let elapsed=Date().timeIntervalSince(started)
            XCTAssertLessThan(elapsed,4.0)
            XCTAssertEqual(AgentStepFailure.safeCode(error),"operation-wall-clock-timeout")
        }
    }
}
