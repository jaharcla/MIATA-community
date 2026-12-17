import XCTest
@testable import MiataCore

final class DirectMCPTests: XCTestCase {
    func testJSONAndSSECorrelation() throws {
        let json = #"{"jsonrpc":"2.0","id":"expected","result":{"tools":[]}}"#
        XCTAssertNotNil(try DirectMCP.decode(Data(json.utf8), contentType:"application/json", id:"expected")["tools"])
        let sse = "event: message\ndata: " + json + "\n\n"
        XCTAssertNotNil(try DirectMCP.decode(Data(sse.utf8), contentType:"text/event-stream", id:"expected")["tools"])
        XCTAssertThrowsError(try DirectMCP.decode(Data(json.utf8), contentType:"application/json", id:"different"))
    }
    func testRegistryUsesHTTPSAndUniqueNames() {
        XCTAssertEqual(DirectMCP.entries.count, 11)
        XCTAssertEqual(Set(DirectMCP.entries.map(\.name)).count, 11)
        XCTAssertTrue(DirectMCP.entries.allSatisfy { URL(string:$0.endpoint)?.scheme == "https" })
    }
    func testCloudComputeRegistryRequiresAuthentication() {
        let entries = MCPGateway.defaults()
        for (name, endpoint) in [("colab", "https://colaboratory.googleapis.com/mcp"), ("kaggle", "https://www.kaggle.com/mcp")] {
            let entry = entries.first { $0.name == name }
            XCTAssertEqual(entry?.endpoint, endpoint)
            XCTAssertNotEqual(entry?.authentication, "optional")
            XCTAssertTrue(entry?.allowedTools.isEmpty == true)
            XCTAssertTrue(entry?.valid == true)
        }
    }
    func testAuthenticationFailsClosedBeforeNetwork() async {
        do {
            _ = try await DirectMCP.execute(server:"github",method:"tools/list",params:[:])
            XCTFail("Missing credential was accepted")
        } catch DirectMCP.Failure.authenticationRequired {} catch { XCTFail("Unexpected error") }
    }
    func testUnknownServerFailsClosed() async {
        do {
            _ = try await DirectMCP.execute(server:"unknown",method:"tools/list",params:[:])
            XCTFail("Unknown endpoint was accepted")
        } catch DirectMCP.Failure.unknownServer {} catch { XCTFail("Unexpected error") }
    }
    func testRPCErrorAndNonmatchingResponse() {
        let payload = #"{"jsonrpc":"2.0","id":"expected","error":{"code":-32602,"message":"invalid"}}"#
        XCTAssertThrowsError(try DirectMCP.decode(Data(payload.utf8),contentType:"application/json",id:"expected"))
        XCTAssertThrowsError(try DirectMCP.decode(Data("invalid".utf8),contentType:"application/json",id:"expected"))
    }
}