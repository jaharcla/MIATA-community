import XCTest
@testable import MiataCore

final class AgentOperationGraphTests:XCTestCase {
    private func fixture()->URL {FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)}
    private func wait(_ rt:MiataAgentRuntime,_ id:UUID) async throws->MiataAgentRun {
        for _ in 0..<500 {
            let run=try await rt.snapshot(id)
            if run.status != "running" {return run}
            try await Task.sleep(nanoseconds:10_000_000)
        }
        throw MiataAgentRuntime.Failure.interrupted
    }
    func testRejectCyclesAndUnauthorizedTool() throws {
        let w=MiataAgentWorker(id:UUID(),parent:nil,objective:"Fixture")
        let run=MiataAgentRun(id:UUID(),prompt:"Fixture",route:"miata/auto",tools:["mmcp_sha256","workspace_write"],workers:[w])
        let a=AgentGraphNodeSpec(id:"a",tool:"mmcp_sha256",key:"a",after:["b"])
        let b=AgentGraphNodeSpec(id:"b",tool:"mmcp_sha256",key:"b",after:["a"])
        XCTAssertThrowsError(try AgentOperationGraph.build(label:"cycle",specs:[a,b],worker:w.id,run:run))
        XCTAssertThrowsError(try AgentOperationGraph.build(label:"write",specs:[.init(id:"w",tool:"workspace_write",key:"w")],worker:w.id,run:run))
        XCTAssertThrowsError(try AgentOperationGraph.build(label:"bad source",specs:[
            .init(id:"a",tool:"mmcp_sha256",key:"a"),.init(id:"b",tool:"mmcp_sha256",key:"b",source:"a")
        ],worker:w.id,run:run))
    }
    func testGraphFanInAndSelectiveRetry() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Graph fixture",route:"miata/auto",tools:["mmcp_sha256"])
        try await rt.launch(run.id,decide:{r,w in
            if w.steps==1 {return .init(kind:"graph",message:"Graph",key:"fixture",graph:[
                .init(id:"a",tool:"mmcp_sha256",key:"a",arguments:#"{"text":"a"}"#),
                .init(id:"b",tool:"mmcp_sha256",key:"b",arguments:#"{"text":"b"}"#),
                .init(id:"c",tool:"mmcp_sha256",key:"c",after:["a","b"],source:"a")
            ])}
            XCTAssertEqual(r.control?.graphs?.first?.passed,true)
            return .init(kind:"complete",message:"Done")
        },call:{r,w,_,args in
            let latest=try await rt.snapshot(r.id)
            let operations=latest.control?.operations ?? []
            if args.contains(#""b""#),operations.filter({$0.graphNode=="b"}).count==1 {throw AgentStepFailure("fixture-transient")}
            if args.contains(#""a""#) {return #"{"text":"c"}"#}
            if args.contains(#""c""#) {
                XCTAssertEqual(latest.variables?[w.id.uuidString+"/b"],"result b")
                return "result c"
            }
            return "result b"
        })
        let done=try await wait(rt,run.id)
        XCTAssertEqual(done.status,"complete")
        XCTAssertEqual(done.control?.operations.count,4)
        XCTAssertEqual(done.control?.graphs?.first?.nodes.map{$0.attempts},[1,2,1])
        XCTAssertEqual(done.control?.operations.filter{$0.graphNode=="a"}.count,1)
        XCTAssertEqual(done.variables?[done.workers[0].id.uuidString+"/c"],"result c")
    }
    func testGraphDrainResumeDoesNotReplaySuccess() async throws {
        let dir=fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let rt=MiataAgentRuntime(directory:dir)
        let run=try await rt.create(prompt:"Drain fixture",route:"miata/auto",tools:["mmcp_sha256"])
        try await rt.launch(run.id,decide:{_,_ in .init(kind:"graph",message:"Graph",key:"fixture",graph:[
            .init(id:"a",tool:"mmcp_sha256",key:"a",arguments:#"{"text":"a"}"#),
            .init(id:"b",tool:"mmcp_sha256",key:"b",after:["a"],arguments:#"{"text":"b"}"#)
        ])},call:{r,_,_,_ in
            try await rt.requestDrain(r.id)
            return "first"
        })
        let paused=try await wait(rt,run.id)
        XCTAssertEqual(paused.status,"interrupted")
        XCTAssertEqual(paused.control?.graphs?.first?.nodes.map{$0.state},["succeeded","pending"])
        let reopened=MiataAgentRuntime(directory:dir)
        try await reopened.resume(run.id,decide:{_,_ in .init(kind:"complete",message:"Done")},call:{_,_,_,args in
            XCTAssertTrue(args.contains(#""b""#));return "second"
        })
        let finished=try await wait(reopened,run.id)
        XCTAssertEqual(finished.status,"complete")
        XCTAssertEqual(finished.control?.graphs?.first?.nodes.map{$0.attempts},[1,1])
        XCTAssertEqual(finished.control?.operations.count,2)
        XCTAssertEqual(finished.variables?[run.workers[0].id.uuidString+"/a"],"first")
    }
}
