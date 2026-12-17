import Foundation
import XCTest
@testable import MiataCore

final class TunnelControlPlaneTests: XCTestCase {
    private func rpc(_ server: MiataServer, _ method: String, _ params: [String:Any] = [:]) async throws -> [String:Any] {
        let data = try JSONSerialization.data(withJSONObject:["jsonrpc":"2.0","id":1,"method":method,"params":params])
        let reply = try await server.handleNativeTunnelRPC(data)
        return try XCTUnwrap(JSONSerialization.jsonObject(with:reply) as? [String:Any])
    }
    func testControlCatalogAndProviderRead() async throws {
        let server = MiataServer(credentialStore: KeychainCredentialStore(service:UUID().uuidString))
        let tools = MiataServer.tunnelControlTools
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertTrue(Set(["miata_node_list","miata_job_list","miata_provider_catalog","miata_execute_goal","miata_goal_status","miata_goal_result","miata_goal_cancel","miata_goal_resume"]).isSubset(of:names))
        let call = try await rpc(server,"tools/call",["name":"miata_provider_catalog","arguments":[:]])
        XCTAssertEqual((call["result"] as? [String:Any])?["isError"] as? Bool,false)
    }
    func testAgentControlFailsClosedWithoutGrant() async throws {
        let server = MiataServer(credentialStore: KeychainCredentialStore(service:UUID().uuidString))
        for name in ["miata_execute_goal","miata_goal_status","miata_goal_result","miata_goal_cancel","miata_goal_resume"] {
            let reply = try await rpc(server,"tools/call",["name":name,"arguments":["goal":"fixture","id":UUID().uuidString]])
            XCTAssertEqual((reply["result"] as? [String:Any])?["isError"] as? Bool,true,name)
        }
    }
}