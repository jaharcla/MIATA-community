import XCTest
@testable import MiataCore

final class AgentRunStoreTests:XCTestCase {
    private func fixture() -> URL {FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)}
    func testAtomicReceiptAndRevisionConflict() throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let store=try AgentRunStore(directory:dir)
        let worker=MiataAgentWorker(id:UUID(),parent:nil,objective:"Fixture")
        var run=MiataAgentRun(id:UUID(),prompt:"Fixture",route:"miata/auto",tools:["mmcp_sha256"],workers:[worker])
        run.control=AgentExecutionControl();run.revision=1
        try store.commit(run,expected:nil)
        let op=AgentOperation(id:UUID(),worker:worker.id,tool:"mmcp_sha256",argumentDigest:"fixture",
            goalRevision:1,destination:"phone",startedAt:Date(),replaySafe:true)
        run.control?.operations.append(op);run.revision=2
        try store.commit(run,expected:1)
        run.control?.operations[0].state = .succeeded
        run.control?.operations[0].resultBytes=7
        run.control?.operations[0].resultDigest=AgentExecutionControl.hash("receipt")
        run.revision=3
        XCTAssertThrowsError(try store.commit(run,expected:2,receipt:(op.id,Data("invalid".utf8))))
        XCTAssertEqual(try store.load(run.id)?.revision,2)
        XCTAssertNil(try store.receipt(run:run.id,operation:op.id))
        try store.commit(run,expected:2,receipt:(op.id,Data("receipt".utf8)))
        XCTAssertEqual(try store.load(run.id)?.revision,3)
        XCTAssertEqual(try store.receipt(run:run.id,operation:op.id),Data("receipt".utf8))
        XCTAssertThrowsError(try store.commit(run,expected:2))
        let other=try AgentRunStore(directory:dir)
        XCTAssertEqual(try other.load(run.id)?.control?.operations.first?.state,.succeeded)
        XCTAssertEqual(try other.receipt(run:run.id,operation:op.id),Data("receipt".utf8))
    }
    func testGoalAmendmentPreservesOriginalAndBudget() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let first=MiataAgentRuntime(directory:dir)
        let initial=try await first.create(prompt:"Original goal",route:"miata/auto",tools:[])
        let runtime=MiataAgentRuntime(directory:dir)
        let paused=try await runtime.snapshot(initial.id)
        do {
            _=try await runtime.amend(initial.id,expectedRevision:paused.revision-1,newGoal:"Revised goal")
            XCTFail("Stale revision accepted")
        } catch {}
        let revised=try await runtime.amend(initial.id,expectedRevision:paused.revision,newGoal:"Revised goal")
        XCTAssertEqual(revised.prompt,"Original goal")
        XCTAssertEqual(revised.activeGoal,"Revised goal")
        XCTAssertEqual(revised.control?.goalRevision,2)
        XCTAssertEqual(revised.control?.deadline,initial.control?.deadline)
        XCTAssertEqual(revised.control?.modelLimit,initial.control?.modelLimit)
        XCTAssertEqual(revised.goalHistory?.first?.goal,"Original goal")
        XCTAssertEqual(revised.goalHistory?.first?.workers.first?.id,initial.workers.first?.id)
        XCTAssertEqual(revised.control?.sessionState,.paused)
        XCTAssertNotEqual(revised.workers.first?.id,initial.workers.first?.id)
        let reopened=MiataAgentRuntime(directory:dir)
        let saved=try await reopened.snapshot(initial.id)
        XCTAssertEqual(saved.activeGoal,"Revised goal")
        XCTAssertEqual(saved.control?.goalRevision,2)
    }
    func testDrainSettlesReceiptWithoutDispatchingAnotherTool() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Fixture",route:"miata/auto",tools:["mmcp_sha256"])
        try await rt.launch(run.id,decide:{_,_ in .init(kind:"tool",message:"Read",tool:"mmcp_sha256",arguments:"{}")},call:{r,_,_,_ in
            try await rt.requestDrain(r.id)
            return "receipt"
        })
        var paused=run
        for _ in 0..<300 {
            paused=try await rt.snapshot(run.id)
            if paused.status != "running" {break}
            try await Task.sleep(nanoseconds:10_000_000)
        }
        XCTAssertEqual(paused.status,"interrupted")
        XCTAssertEqual(paused.control?.sessionState,.paused)
        XCTAssertEqual(paused.calls,1)
        XCTAssertEqual(paused.control?.operations.count,1)
        XCTAssertEqual(paused.control?.operations.first?.state,.succeeded)
        XCTAssertEqual(paused.control?.quiescent,true)
        XCTAssertEqual(paused.control?.blocker,nil)
        let other=MiataAgentRuntime(directory:dir)
        let revised=try await other.amend(run.id,expectedRevision:paused.revision,newGoal:"Amended")
        XCTAssertEqual(revised.calls,1)
        XCTAssertEqual(revised.control?.operations.count,1)
        XCTAssertEqual(try AgentContextProgram.value("ORIGINAL_GOAL",run:revised,worker:revised.workers[0].id),"Fixture")
        XCTAssertEqual(try AgentContextProgram.value("ACTIVE_GOAL",run:revised,worker:revised.workers[0].id),"Amended")
        var copy=revised
        XCTAssertThrowsError(try AgentContextProgram.set("ACTIVE_GOAL",value:"Unauthorized",run:&copy,worker:revised.workers[0].id))
    }
    func testProviderFallbackReservationsPersistAndExhaust() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Provider fixture",route:"miata/auto",tools:[])
        try await rt.launch(run.id,decide:{r,w in
            try await rt.reserveProviderAttempt(r.id,worker:w.id,goalRevision:1,route:"fixture/a",requestBytes:1000)
            try await rt.reserveProviderAttempt(r.id,worker:w.id,goalRevision:1,route:"fixture/b",requestBytes:1500)
            try await rt.recordProviderUsage(r.id,worker:w.id,goalRevision:1,data:Data(#"{"usage":{"total_tokens":123}}"#.utf8))
            return .init(kind:"complete",message:"Done")
        },call:{_,_,_,_ in ""})
        var finished=run
        for _ in 0..<300 {
            finished=try await rt.snapshot(run.id)
            if finished.status != "running" {break}
            try await Task.sleep(nanoseconds:10_000_000)
        }
        XCTAssertEqual(finished.status,"complete")
        XCTAssertEqual(finished.control?.providerAttempts?.count,2)
        XCTAssertEqual(finished.control?.reservedTokenUnits,10692)
        XCTAssertEqual(finished.control?.reportedTokens,123)
        let restored=try await MiataAgentRuntime(directory:dir).snapshot(run.id)
        XCTAssertEqual(restored.control?.providerAttempts?.map{$0.route},["fixture/a","fixture/b"])
        XCTAssertEqual(restored.control?.reservedTokenUnits,finished.control?.reservedTokenUnits)
    }
    func testConfirmedWorkspaceReceiptReconcilesWithoutReplay() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Edit",route:"miata/auto",tools:["workspace_write"],
            workspace:.init(node:"fixture",context:"fixture"))
        try await rt.launch(run.id,decide:{_,_ in .init(kind:"tool",message:"Edit",tool:"workspace_write",arguments:#"{"path":"source.py","text":"fixture"}"#)},
            call:{_,_,_,_ in throw AgentStepFailure("lost-response")})
        var blocked=run
        for _ in 0..<300 {
            blocked=try await rt.snapshot(run.id)
            if blocked.status != "running" {break}
            try await Task.sleep(nanoseconds:10_000_000)
        }
        XCTAssertEqual(blocked.status,"blocked")
        let operation=try XCTUnwrap(blocked.control?.operations.first)
        XCTAssertEqual(operation.state,.uncertain)
        let reopened=MiataAgentRuntime(directory:dir)
        do {
            _=try await reopened.reconcileWorkspaceReceipt(run.id,expectedRevision:blocked.revision,operation:operation.id,output:"{}")
            XCTFail("Unverified receipt accepted")
        } catch {}
        let output=#"{"written":"source.py","digest":"fixture"}"#
        let reconciled=try await reopened.reconcileWorkspaceReceipt(run.id,expectedRevision:blocked.revision,operation:operation.id,output:output)
        XCTAssertEqual(reconciled.status,"interrupted")
        XCTAssertEqual(reconciled.control?.operations.count,1)
        XCTAssertEqual(reconciled.control?.operations[0].state,.succeeded)
        XCTAssertEqual(reconciled.control?.operations[0].applied,true)
        XCTAssertEqual(reconciled.control?.quiescent,true)
        XCTAssertEqual(reconciled.workspaceDirty?[operation.worker.uuidString],true)
        XCTAssertNil(reconciled.workspaceTests?[operation.worker.uuidString])
        XCTAssertEqual(reconciled.control?.deadline,run.control?.deadline)
        let db=try AgentRunStore(directory:dir)
        XCTAssertEqual(try db.receipt(run:run.id,operation:operation.id),Data(output.utf8))
    }
    func testExplicitBudgetExhaustionPersists() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        var budget=AgentExecutionBudget();budget.providerAttempts=1;budget.modelCalls=10
        let run=try await rt.create(prompt:"Budget",route:"miata/auto",tools:[],budget:budget)
        try await rt.launch(run.id,decide:{r,w in
            try await rt.reserveProviderAttempt(r.id,worker:w.id,goalRevision:1,route:"fixture/a",requestBytes:1000)
            try await rt.reserveProviderAttempt(r.id,worker:w.id,goalRevision:1,route:"fixture/b",requestBytes:1000)
            XCTFail("Budget bypass")
            return .init(kind:"complete",message:"Done")
        },call:{_,_,_,_ in ""})
        var blocked=run
        for _ in 0..<300 {
            blocked=try await rt.snapshot(run.id)
            if blocked.status != "running" {break}
            try await Task.sleep(nanoseconds:10_000_000)
        }
        XCTAssertEqual(blocked.status,"blocked")
        XCTAssertEqual(blocked.control?.providerAttempts?.count,1)
        XCTAssertEqual(blocked.control?.blocker,"provider-attempt-or-token-reservation-budget-exhausted")
        XCTAssertEqual(blocked.control?.providerAttemptLimit,1)
        XCTAssertEqual(blocked.workers[0].lastFailure,"Step failed: provider-attempt-or-token-reservation-budget-exhausted")
    }
    func testDatabaseRejectsBudgetResetAndIllegalTransition() throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let store=try AgentRunStore(directory:dir)
        var run=MiataAgentRun(id:UUID(),prompt:"Fixture",route:"miata/auto",tools:[],
                              workers:[MiataAgentWorker(id:UUID(),parent:nil,objective:"Fixture")])
        run.control=AgentExecutionControl();run.revision=1;run.calls=7
        try store.commit(run,expected:nil)
        run.revision=2;run.calls=0
        XCTAssertThrowsError(try store.commit(run,expected:1))
        run.calls=7;run.status="cancelled"
        try store.commit(run,expected:1)
        run.revision=3;run.status="running"
        XCTAssertThrowsError(try store.commit(run,expected:2))
        XCTAssertEqual(try store.load(run.id)?.status,"cancelled")
    }
    func testStaleJsonCannotOverrideDatabase() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let runtime=MiataAgentRuntime(directory:dir)
        let run=try await runtime.create(prompt:"Original goal",route:"miata/auto",tools:[])
        var stale=run
        stale.status="complete"
        try JSONEncoder().encode(stale).write(to:dir.appendingPathComponent(run.id.uuidString+".json"),options:.atomic)
        let reopened=MiataAgentRuntime(directory:dir)
        let restored=try await reopened.snapshot(run.id)
        XCTAssertEqual(restored.status,"interrupted")
        XCTAssertEqual(restored.prompt,"Original goal")
        XCTAssertEqual(restored.control?.deadline,run.control?.deadline)
        XCTAssertGreaterThan(restored.revision,run.revision)
    }
}
