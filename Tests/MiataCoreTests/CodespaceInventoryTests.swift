import Foundation
import XCTest
@testable import MiataCore

final class CodespaceInventoryTests:XCTestCase {
    func testInventoryLimitsAndSanitizes() throws {
        let output=#"{"codespaces":{"state":"authenticated","count":4,"spaces":[{"name":"space-a","repository":"org/repo","state":"Available"},{"name":"space-a","state":"Shutdown"},{"name":"../invalid","state":"Available"},{"name":"space-b","repository":"https://bad.example/path","state":"Shutdown"}]}}"#
        let result=try XCTUnwrap(CodespaceInventory.parse(output))
        XCTAssertEqual(result.spaces.map(\.name),["space-a","space-b"])
        XCTAssertEqual(result.total,4)
        XCTAssertTrue(result.truncated)
        XCTAssertNil(result.spaces.last?.repository)
        XCTAssertEqual(result.spaces.first?.state,"Available")
        XCTAssertNil(CodespaceInventory.parse(#"{"codespaces":{"state":"unavailable"}}"#))
        XCTAssertNil(CodespaceInventory.parse(String(repeating:"x",count:1048577)))
        let empty=try XCTUnwrap(CodespaceInventory.parse(#"{"codespaces":{"state":"authenticated","count":0,"spaces":[]}}"#))
        XCTAssertTrue(empty.spaces.isEmpty)
        XCTAssertFalse(empty.truncated)
    }
}
