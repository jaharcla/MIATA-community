import Foundation
import XCTest
@testable import MiataCore

final class HotwireMCPScopeTests:XCTestCase {
    func testScopeIsolationAndRevocation() {
        let original=["runs:read","permissions:write"]
        XCTAssertEqual(HotwireMCPScope.updated(original,read:false,approve:true),original.sorted())
        let read=HotwireMCPScope.updated(original,read:true,approve:false)
        XCTAssertEqual(Set(read),Set(original+["mcp:read"]))
        let both=HotwireMCPScope.updated(read,read:true,approve:true)
        XCTAssertEqual(Set(both),Set(original+["mcp:read","mcp:approve-schema"]))
        XCTAssertEqual(HotwireMCPScope.updated(both,read:false,approve:false),original.sorted())
    }
    func testFingerprintValidation() throws {
        let hash=String(repeating:"a",count:64)
        func body(_ fingerprint:String)->Data {
            try! JSONSerialization.data(withJSONObject:["server":"fixture","tool":"read","fingerprint":fingerprint])
        }
        XCTAssertEqual(HotwireMCPScope.approval(body(hash))?.fingerprint,hash)
        XCTAssertNil(HotwireMCPScope.approval(body("abc")))
        XCTAssertNil(HotwireMCPScope.approval(body(String(repeating:"z",count:64))))
        XCTAssertNil(HotwireMCPScope.approval(Data(count:16385)))
    }
}
