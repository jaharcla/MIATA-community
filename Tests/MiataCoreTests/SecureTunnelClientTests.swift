import XCTest
import Foundation
@testable import MiataCore
final class SecureTunnelClientTests: XCTestCase {
    func testEnvelopePreservesIDsAndNeverIncludesShardToken() throws {
        let command: [String: Any] = ["request_id": "request-1", "shard_token": "opaque-fixture", "channel": "main", "command_type": "jsonrpc", "jsonrpc": ["jsonrpc": "2.0", "id": 123, "method": "tools/list"]]
        let result: [String: Any] = ["jsonrpc": "2.0", "id": 123, "result": ["tools": [] as [String]]]
        let envelope = try XCTUnwrap(SecureTunnelClient.responseEnvelope(command, rpcResult: result))
        XCTAssertEqual(envelope["request_id"] as? String, "request-1")
        XCTAssertEqual(envelope["resp_type"] as? String, "jsonrpc_response")
        XCTAssertEqual((envelope["resp_json"] as? [String: Any])?["id"] as? Int, 123)
        XCTAssertNil(envelope["shard_token"])
    }
    func testNotificationAndSessionTermination() throws {
        let notification: [String: Any] = ["request_id": "n", "command_type": "jsonrpc", "jsonrpc": ["jsonrpc": "2.0", "method": "notifications/initialized"]]
        let n = try XCTUnwrap(SecureTunnelClient.responseEnvelope(notification, rpcResult: nil))
        XCTAssertEqual(n["resp_type"] as? String, "notify_ack")
        let close = try XCTUnwrap(SecureTunnelClient.responseEnvelope(["request_id": "x", "command_type": "session_termination"], rpcResult: nil))
        XCTAssertEqual(close["resp_code"] as? Int, 204)
        XCTAssertNil(SecureTunnelClient.responseEnvelope(["request_id": "z", "command_type": "unknown"], rpcResult: nil))
    }
    func testConfigAndTimeout() throws {
        XCTAssertThrowsError(try SecureTunnelClient(id: "../bad", key: "fixture"))
        XCTAssertNoThrow(try SecureTunnelClient(id: "tunnel_0123456789abcdef0123456789abcdef", key: "fixture"))
        XCTAssertEqual(SecureTunnelClient.timeoutSeconds("0s"), 0)
        XCTAssertNil(SecureTunnelClient.timeoutSeconds("bad"))
    }
}