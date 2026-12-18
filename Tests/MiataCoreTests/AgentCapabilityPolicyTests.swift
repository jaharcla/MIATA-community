import XCTest
@testable import MiataCore

final class AgentCapabilityPolicyTests:XCTestCase {
    func testDiscoveryDistinguishesComputeFromReadAndApproval() {
        XCTAssertEqual(AgentCapabilityPolicy.mode(server:"colab",tool:"execute_code",schema:[:],cloud:true),"compute")
        XCTAssertNil(AgentCapabilityPolicy.mode(server:"colab",tool:"execute_code",schema:[:],cloud:false))
        XCTAssertEqual(AgentCapabilityPolicy.mode(server:"kaggle",tool:"get_dataset_info",schema:[:],cloud:false),"read")
        XCTAssertNil(AgentCapabilityPolicy.mode(server:"kaggle",tool:"submit_to_competition",schema:[:],cloud:true))
        XCTAssertNil(AgentCapabilityPolicy.mode(server:"other",tool:"delete",schema:["annotations":["readOnlyHint":true,"destructiveHint":true]],cloud:true))
        XCTAssertTrue(AgentExecutionControl.replaySafe("agent_storage_read"))
        XCTAssertFalse(AgentExecutionControl.replaySafe("agent_cloud_compute"))
    }
    func testApprovedWriteAndNodeCapabilities() {
        XCTAssertEqual(AgentCapabilityPolicy.mode(server:"github",tool:"push_files",schema:[:],cloud:false,write:true),"write")
        XCTAssertNil(AgentCapabilityPolicy.mode(server:"github",tool:"push_files",schema:[:],cloud:false))
        XCTAssertNil(AgentCapabilityPolicy.mode(server:"github",tool:"delete",schema:["annotations":["destructiveHint":true]],cloud:false,write:true))
        XCTAssertEqual(AgentCapabilityPolicy.mode(server:"github",tool:"delete",schema:["annotations":["destructiveHint":true]],cloud:false,write:true,explicitlyApproved:true),"write")
        XCTAssertEqual(AgentCapabilityPolicy.nodeScope("agent.exec.general"),"work-changes:write")
        XCTAssertNil(AgentCapabilityPolicy.nodeScope("system.elevate"))
        XCTAssertFalse(AgentExecutionControl.replaySafe("agent_storage_write"))
        XCTAssertFalse(AgentExecutionControl.replaySafe("agent_node_call"))
        XCTAssertTrue(AgentExecutionControl.replaySafe("agent_node_inventory"))
    }
    func testCodingWorkspaceStorageGrant() {
        let enrolled=["storage.write.general","workspace.storage-write.general"]
        XCTAssertEqual(AgentCapabilityPolicy.storageWriteScope(capabilities:enrolled,mount:"general",granted:["work-changes:write"]),"work-changes:write")
        XCTAssertNil(AgentCapabilityPolicy.storageWriteScope(capabilities:["storage.write.general"],mount:"general",granted:["work-changes:write"]))
        XCTAssertNil(AgentCapabilityPolicy.storageWriteScope(capabilities:enrolled,mount:"general",granted:["storage:read"]))
        XCTAssertEqual(AgentCapabilityPolicy.storageWriteScope(capabilities:["storage.write.general"],mount:"general",granted:["storage:write"]),"storage:write")
        XCTAssertNil(AgentCapabilityPolicy.storageWriteScope(capabilities:["workspace.storage-write.general"],mount:"general",granted:["work-changes:write"]))
    }
    func testCloudScopeAndPrivateCPU() throws {
        let run=UUID(),operation=UUID()
        let runtime="runtimes/"+AgentCapabilityPolicy.ownedPrefix(run)
        let args=try AgentCapabilityPolicy.cloudArguments(server:"colab",tool:"create_runtime",args:["runtime":["runtimeSpec":["variant":"VARIANT_CPU","accelerator":"NONE","shape":"SHAPE_STANDARD"]]],run:run,operation:operation)
        XCTAssertEqual(args["runtimeId"] as? String,AgentCapabilityPolicy.ownedPrefix(run))
        XCTAssertThrowsError(try AgentCapabilityPolicy.cloudArguments(server:"colab",tool:"delete_runtime",args:["name":"runtimes/another"],run:run,operation:operation))
        XCTAssertThrowsError(try AgentCapabilityPolicy.cloudArguments(server:"colab",tool:"execute_code",args:["session":"runtimes/another/sessions/another","code":"print(1)"],run:run,operation:operation))
        let session=runtime+"/sessions/"+AgentCapabilityPolicy.ownedPrefix(run)
        let execute=try AgentCapabilityPolicy.cloudArguments(server:"colab",tool:"execute_code",args:["session":session,"code":"print(1)"],run:run,operation:operation)
        XCTAssertEqual(execute["executionId"] as? String,operation.uuidString.lowercased())
        let notebook=try AgentCapabilityPolicy.cloudArguments(server:"kaggle",tool:"save_notebook",args:["request":["text":"print(1)","isPrivate":false,"enableGpu":true]],run:run,operation:operation)
        let request=try XCTUnwrap(notebook["request"] as? [String:Any])
        XCTAssertEqual(request["isPrivate"] as? Bool,true)
        XCTAssertEqual(request["enableGpu"] as? Bool,false)
        XCTAssertThrowsError(try AgentCapabilityPolicy.cloudArguments(server:"kaggle",tool:"save_notebook",args:["request":["id":42,"text":"print(1)"]],run:run,operation:operation))
    }
    func testCloudMetadataDoesNotLeakConnectionToken() throws {
        let result=AgentCapabilityPolicy.sanitized(["content":[["type":"text","text":#"{"name":"runtime","connectionInfo":{"token":"SECRET_FIXTURE"}} "#]]])
        let data=try JSONSerialization.data(withJSONObject:result)
        let text=String(decoding:data,as:UTF8.self)
        XCTAssertFalse(text.contains("SECRET_FIXTURE"))
        XCTAssertTrue(text.contains("runtime"))
    }
    func testCompactDiscoveryAndPagedInputSchema() throws {
        let descriptor:[String:Any]=["server":"kaggle","tool":"save_notebook","mode":"compute","description":String(repeating:"x",count:10000),"inputSchema":["type":"object","required":["request"],"properties":["request":["type":"object","description":String(repeating:"x",count:6000)]]],"outputSchema":["description":String(repeating:"x",count:10000)]]
        let summary=AgentCapabilityPolicy.compact(descriptor)
        XCTAssertNil(summary["inputSchema"]);XCTAssertNil(summary["outputSchema"])
        XCTAssertLessThan(try JSONSerialization.data(withJSONObject:summary).count,600)
        var offset=0,assembled=""
        repeat {
            let page=try AgentCapabilityPolicy.schemaPage(descriptor,offset:offset)
            assembled+=try XCTUnwrap(page["schemaPage"] as? String)
            guard let next=page["nextOffset"] as? Int else {break}
            XCTAssertGreaterThan(next,offset);offset=next
        } while true
        XCTAssertNotNil(try JSONSerialization.jsonObject(with:Data(assembled.utf8)) as? [String:Any])
    }
    func testUnifiedCallReplayClassification() {
        XCTAssertTrue(AgentExecutionControl.batchSafe("agent_mcp_call",arguments:["server":"colab","tool":"list_runtimes","arguments":[:]]))
        XCTAssertFalse(AgentExecutionControl.batchSafe("agent_mcp_call",arguments:["server":"colab","tool":"execute_code","arguments":[:]]))
        XCTAssertFalse(AgentExecutionControl.batchSafe("agent_mcp_call",arguments:["server":"kaggle","tool":"save_notebook","arguments":[:]]))
        XCTAssertFalse(AgentExecutionControl.batchSafe("agent_mcp_call"))
    }
    func testReadFailuresAreActionableWithoutExposingUpstreamDetails() {
        let failure=AgentCapabilityPolicy.readFailure(server:"colab",tool:"list_runtimes",code:"upstream-read-unavailable")
        XCTAssertEqual(failure["isError"] as? Bool,true)
        XCTAssertEqual(failure["server"] as? String,"colab")
        XCTAssertEqual(failure["tool"] as? String,"list_runtimes")
        XCTAssertEqual(failure["error"] as? String,"upstream-read-unavailable")
        XCTAssertTrue((failure["hint"] as? String)?.contains("Do not repeat") == true)
        XCTAssertNil(failure["details"])
    }
}
