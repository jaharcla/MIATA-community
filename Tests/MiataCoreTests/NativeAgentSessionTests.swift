import XCTest
@testable import MiataCore
final class NativeAgentSessionTests:XCTestCase {
    func testPoolProvisionCorrelationAndMachineLimit() throws {
        let data=Data(#"{"machines":[{"name":"large","operating_system":"linux","cpus":4,"storage_in_bytes":8},{"name":"small","operating_system":"linux","cpus":2,"storage_in_bytes":16},{"name":"smaller","operating_system":"linux","cpus":2,"storage_in_bytes":8}]}"#.utf8)
        XCTAssertEqual(try NativeCodespaces.smallestMachine(data),"smaller")
        let p=try NativePoolProvision.make(id:UUID().uuidString,goal:"fixture",minutes:5)
        let other=NativeCodespace(name:"other",repository:"untrusted/repo",state:"Available",displayName:p.displayName)
        let match=NativeCodespace(name:"runtime",repository:NativeAgentEnrollment.runtimeRepository,state:"Available",displayName:p.displayName)
        XCTAssertNil(try p.matching(.init(state:"authenticated",spaces:[other],total:1,truncated:false)))
        XCTAssertEqual(try p.matching(.init(state:"authenticated",spaces:[other,match],total:2,truncated:false)),match)
        XCTAssertEqual(try p.lease(match).expiresAt,p.expiresAt)
        XCTAssertThrowsError(try p.lease(other))
    }
    func testRuntimePoolIsRepositoryBound() {
        let pool=NativeAgentEnrollment(name:"*",repository:NativeAgentEnrollment.runtimeRepository,token:"fixture")
        XCTAssertTrue(pool.matches(name:"new-runtime-one",repository:NativeAgentEnrollment.runtimeRepository))
        XCTAssertTrue(pool.matches(name:"new-runtime-two",repository:NativeAgentEnrollment.runtimeRepository))
        XCTAssertFalse(pool.matches(name:"new-runtime-one",repository:"other/repo"))
        XCTAssertFalse(pool.matches(name:"../invalid",repository:NativeAgentEnrollment.runtimeRepository))
        let invalid=NativeAgentEnrollment(name:"*",repository:"other/repo",token:"fixture")
        XCTAssertFalse(invalid.matches(name:"anything",repository:"other/repo"))
    }
    func testClaimReportAndNoReplay() {
        let worker=UUID().uuidString
        var s=NativeAgentSession(leaseID:UUID().uuidString,goal:"Create fixture")
        XCTAssertTrue(s.claim(worker:worker))
        XCTAssertFalse(s.claim(worker:worker))
        XCTAssertFalse(s.claim(worker:UUID().uuidString))
        XCTAssertFalse(s.report(worker:UUID().uuidString,phase:"running",events:1,exit:nil))
        XCTAssertTrue(s.report(worker:worker,phase:"installing",events:0,exit:nil))
        XCTAssertTrue(s.report(worker:worker,phase:"running",events:3,exit:nil))
        XCTAssertFalse(s.report(worker:worker,phase:"running",events:2,exit:nil))
        XCTAssertTrue(s.report(worker:worker,phase:"succeeded",events:4,exit:0))
        XCTAssertNil(s.inferenceKey)
        XCTAssertFalse(s.claim(worker:worker))
    }
    func testAuthenticatedWaitingPollDoesNotClaimOrAuthorizeInference() throws {
        let worker=UUID().uuidString
        let now=Date(timeIntervalSince1970:100)
        var s=NativeAgentSession(leaseID:UUID().uuidString,goal:"fixture")
        XCTAssertFalse(s.observeWaitingPoll(worker:"invalid",now:now))
        XCTAssertTrue(s.observeWaitingPoll(worker:worker,now:now))
        XCTAssertEqual(s.phase,"waiting-worker")
        XCTAssertNil(s.workerID)
        XCTAssertNil(s.inferenceKey)
        XCTAssertEqual(s.presentation(now:now)["phase"] as? String,"worker-connected-waiting")
        XCTAssertEqual(s.presentation(now:now.addingTimeInterval(46))["phase"] as? String,"worker-unreachable")
        let restored=try JSONDecoder().decode(NativeAgentSession.self,from:JSONEncoder().encode(s))
        XCTAssertEqual(restored.waitingWorkerPoll,now)
        XCTAssertTrue(s.claim(worker:worker,now:now))
        XCTAssertFalse(s.observeWaitingPoll(worker:worker,now:now))
    }
    func testExecutorClaimNeverIssuesInferenceKey() throws {
        let worker=UUID().uuidString
        var session=NativeAgentSession(leaseID:UUID().uuidString,goal:"fixture")
        XCTAssertTrue(session.claimExecutor(worker:worker))
        XCTAssertEqual(session.executorProtocol,1)
        XCTAssertEqual(session.phase,"running")
        XCTAssertNil(session.inferenceKey)
        XCTAssertFalse(session.claimExecutor(worker:UUID().uuidString))
        XCTAssertFalse(session.claim(worker:worker))
        let restored=try JSONDecoder().decode(NativeAgentSession.self,from:JSONEncoder().encode(session))
        XCTAssertEqual(restored,session)
    }
    func testStaleAndGoal() {
        var s=NativeAgentSession(leaseID:UUID().uuidString,goal:"x")
        let now=Date()
        XCTAssertTrue(s.claim(worker:UUID().uuidString,now:now))
        XCTAssertEqual(s.presentation(now:now.addingTimeInterval(46))["phase"] as? String,"worker-unreachable")
        XCTAssertFalse(NativeAgentSession.validGoal(" "))
        XCTAssertFalse(NativeAgentSession.validGoal(String(repeating:"a",count:2049)))
        XCTAssertTrue(NativeAgentSession.equalSecret("abc","abc"))
        XCTAssertFalse(NativeAgentSession.equalSecret("abc","abd"))
    }
}
