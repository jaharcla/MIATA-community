import XCTest
@testable import MiataCore
final class NativeCodespacesTests:XCTestCase {
    func testInventory() throws {
        let data=Data(#"{"total_count":2,"codespaces":[{"name":"test-space","repository":{"full_name":"owner/repo"},"state":"Shutdown"}]}"#.utf8)
        let result=try NativeCodespaces.parse(data)
        XCTAssertEqual(result.spaces.first?.name,"test-space")
        XCTAssertTrue(result.truncated)
    }
    func testLease() throws {
        let now=Date(timeIntervalSince1970:100)
        var lease=try NativeCodespaceLease.make(id:UUID().uuidString,name:"space",repository:"a/b",minutes:5,now:now)
        XCTAssertFalse(lease.shouldStop(now:now.addingTimeInterval(500)))
        lease.startAccepted=true
        try lease.observe(.init(name:"space",repository:"a/b",state:"Available"),now:now)
        XCTAssertEqual(lease.state,"workspace-available")
        XCTAssertFalse(lease.shouldStop(now:now.addingTimeInterval(299)))
        XCTAssertTrue(lease.shouldStop(now:now.addingTimeInterval(300)))
        XCTAssertThrowsError(try lease.observe(.init(name:"space",repository:"a/other",state:"Available")))
        lease.stopAttempted=true
        XCTAssertFalse(lease.shouldStop(now:now.addingTimeInterval(500)))
        try lease.observe(.init(name:"space",repository:"a/b",state:"Shutdown"),now:now)
        XCTAssertTrue(lease.terminal)
        XCTAssertThrowsError(try NativeCodespaceLease.make(id:UUID().uuidString,name:"space",repository:"a/b",minutes:31))
    }
    func testExpiredLeaseRetriesExactStopWithCooldown() throws {
        let now=Date(timeIntervalSince1970:100)
        var lease=try NativeCodespaceLease.make(id:UUID().uuidString,name:"space",repository:"a/b",minutes:5,now:now)
        lease.startAccepted=true
        try lease.observe(.init(name:"space",repository:"a/b",state:"Provisioning"),now:now)
        XCTAssertFalse(lease.shouldRetryStop(now:now))
        lease.stopAttempted=true
        XCTAssertTrue(lease.shouldRetryStop(now:now))
        lease.lastStopRequestAt=now
        XCTAssertFalse(lease.shouldRetryStop(now:now.addingTimeInterval(59)))
        XCTAssertTrue(lease.shouldRetryStop(now:now.addingTimeInterval(60)))
        try lease.observe(.init(name:"space",repository:"a/b",state:"Shutdown"),now:now)
        XCTAssertFalse(lease.shouldRetryStop(now:now.addingTimeInterval(120)))
    }
    func testWorkBudgetBeginsOnReadyClaimAndNeverExtendsHardCap() throws {
        let t=Date(timeIntervalSince1970:100)
        var lease=try NativeCodespaceLease.make(id:UUID().uuidString,name:"space",repository:"a/b",minutes:20,now:t,workMinutes:5)
        lease.startAccepted=true
        try lease.observe(.init(name:"space",repository:"a/b",state:"Provisioning"),now:t)
        XCTAssertFalse(lease.beginExecution(now:t.addingTimeInterval(600)))
        XCTAssertNil(lease.executionStartedAt)
        try lease.observe(.init(name:"space",repository:"a/b",state:"Available"),now:t.addingTimeInterval(840))
        XCTAssertTrue(lease.beginExecution(now:t.addingTimeInterval(840)))
        XCTAssertEqual(lease.effectiveDeadline,t.addingTimeInterval(1140))
        XCTAssertTrue(lease.beginExecution(now:t.addingTimeInterval(900)))
        XCTAssertEqual(lease.effectiveDeadline,t.addingTimeInterval(1140))
        XCTAssertTrue(lease.shouldStop(now:t.addingTimeInterval(1140)))
        var late=try NativeCodespaceLease.make(id:UUID().uuidString,name:"space",repository:"a/b",minutes:20,now:t,workMinutes:5)
        late.startAccepted=true
        try late.observe(.init(name:"space",repository:"a/b",state:"Available"),now:t.addingTimeInterval(1100))
        XCTAssertTrue(late.beginExecution(now:t.addingTimeInterval(1100)))
        XCTAssertEqual(late.effectiveDeadline,late.expiresAt)
        XCTAssertThrowsError(try NativeCodespaceLease.make(id:UUID().uuidString,name:"space",repository:"a/b",minutes:5,now:t,workMinutes:6))
    }
    func testExactResponse() throws {
        let data=Data(#"{"name":"test-space","repository":{"full_name":"owner/repo"},"state":"Available"}"#.utf8)
        XCTAssertEqual(try NativeCodespaces.single(data,expectedName:"test-space",expectedRepo:"owner/repo").state,"Available")
        XCTAssertThrowsError(try NativeCodespaces.single(data,expectedName:"test-space",expectedRepo:"other/repo"))
    }
    func testMalformed() {
        for raw in [
            #"{"total_count":1,"codespaces":[{"name":"../x","repository":{"full_name":"a/b"},"state":"Available"}]}"#,
            #"{"total_count":0,"codespaces":[{"name":"safe","repository":{"full_name":"a/b"},"state":"Available"}]}"#,
            #"{"total_count":1,"codespaces":[{"name":"safe","repository":{"full_name":"a/.."},"state":"Available"}]}"#
        ] {XCTAssertThrowsError(try NativeCodespaces.parse(Data(raw.utf8)))}
        XCTAssertFalse(NativeCodespaces.validToken("a\nb"))
    }
}
