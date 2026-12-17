import Foundation
import XCTest
@testable import MiataCore

final class MMCPModuleTests: XCTestCase {
    func testHashKnownAnswer() async throws {
        let data = try await SHA256MMCP.call(["text": "abc"])
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(result["sha256"] as? String, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
    func testJSONStructureAndInvalidInput() async throws {
        let data = try await JSONInspectMMCP.call(["json": #"{"name":"miata","routes":[1,2]}"#])
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(result["nodes"] as? Int, 5)
        XCTAssertEqual(result["depth"] as? Int, 3)
        XCTAssertEqual(result["keys"] as? [String], ["name","routes"])
        let invalid = try await JSONInspectMMCP.call(["json":"{"])
        XCTAssertEqual((try JSONSerialization.jsonObject(with: invalid) as? [String: Any])?["valid"] as? Bool,false)
    }
    func testGitHubPublicEndpointAndProjection() throws {
        XCTAssertEqual(try GitHubRepoMMCP.endpoint(["owner":"apple","repo":"swift"]).absoluteString, "https://api.github.com/repos/apple/swift")
        XCTAssertThrowsError(try GitHubRepoMMCP.endpoint(["owner":"evil.test/","repo":"swift"]))
        XCTAssertThrowsError(try GitHubRepoMMCP.endpoint(["owner":"apple","repo":".."] ))
        let data = try GitHubRepoMMCP.summarize(Data(#"{"full_name":"apple/swift","private":false,"stargazers_count":10,"unrelated":"discard"}"#.utf8))
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        XCTAssertEqual(result["full_name"] as? String,"apple/swift")
        XCTAssertNil(result["unrelated"])
        XCTAssertThrowsError(try GitHubRepoMMCP.summarize(Data(#"{"full_name":"a/b","private":true}"#.utf8)))
    }
}