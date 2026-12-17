import XCTest
@testable import MiataCore

final class AgentContextTreeTests: XCTestCase {
    func testHierarchicalKeysAndLegacyCompatibility() throws {
        let worker=UUID(), other=UUID()
        XCTAssertEqual(try AgentContextProgram.key("plan",worker:worker),worker.uuidString+"/plan")
        XCTAssertEqual(try AgentContextProgram.key("task/plan/current",worker:worker,write:true),worker.uuidString+"/task/plan/current")
        XCTAssertEqual(try AgentContextProgram.key("shared/project/decision",worker:worker), "shared/project/decision")
        XCTAssertEqual(try AgentContextProgram.key(other.uuidString+"/task/evidence",worker:worker),other.uuidString+"/task/evidence")
        XCTAssertThrowsError(try AgentContextProgram.key(other.uuidString+"/task/evidence",worker:worker,write:true))
        XCTAssertThrowsError(try AgentContextProgram.key("task/../secret",worker:worker))
        XCTAssertThrowsError(try AgentContextProgram.key("task//secret",worker:worker))
        XCTAssertThrowsError(try AgentContextProgram.key("ACTIVE_GOAL",worker:worker,write:true))
    }
    func testTreeIncludesAutomaticEvidenceReferencesAndBudget() {
        let worker=UUID()
        let vars=[worker.uuidString+"/task/plan":"private full value","shared/project/decision":"keep"]
        let facts=[MiataAgentFact(sequence:7,worker:worker,kind:"tool_result",value:"large raw result")]
        let tree=AgentContextProgram.treeIndex(variables:vars,facts:facts,worker:worker)
        XCTAssertTrue(tree.contains("branch "+worker.uuidString+"/task/"))
        XCTAssertTrue(tree.contains("var shared/project/decision"))
        XCTAssertTrue(tree.contains("event evidence/"+worker.uuidString+"/tool_result/7 (#7)"))
        XCTAssertFalse(tree.contains("private full value"))
        XCTAssertFalse(tree.contains("large raw result"))
        XCTAssertLessThanOrEqual(AgentContextProgram.treeIndex(variables:vars,facts:facts,worker:worker,budget:200).utf8.count,200)
    }
    func testTreeNamesHistoricalReadWithoutCopyingPayload() {
        let worker=UUID()
        let fact=MiataAgentFact(sequence:8,worker:worker,kind:"tool_result",value:#"{"path":"source.mjs","offset":0,"text":"private source","nextOffset":null}"#)
        let tree=AgentContextProgram.treeIndex(variables:[:],facts:[fact],worker:worker)
        XCTAssertTrue(tree.contains("archived read source.mjs @0"))
        XCTAssertFalse(tree.contains("private source"))
    }
    func testVariablesPersistAndSubtreeListsAfterReopen() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let worker=MiataAgentWorker(id:UUID(),parent:nil,objective:"Fixture")
        var run=MiataAgentRun(id:UUID(),prompt:"Fixture",route:"miata/auto",tools:[],workers:[worker])
        run.control=AgentExecutionControl();run.revision=1
        try AgentContextProgram.set("task/plan/current",value:"Plan A",run:&run,worker:worker.id)
        try AgentContextProgram.set("task/evidence/result",value:"Verified",run:&run,worker:worker.id)
        try AgentContextProgram.set("shared/project/decision",value:"Keep",run:&run,worker:worker.id)
        let store=try AgentRunStore(directory:dir)
        try store.commit(run,expected:nil)
        let reopened=try AgentRunStore(directory:dir)
        let saved=try XCTUnwrap(reopened.load(run.id))
        XCTAssertEqual(try AgentContextProgram.value("task/plan/current",run:saved,worker:worker.id),"Plan A")
        XCTAssertEqual(try AgentContextProgram.listedKeys(saved,worker:worker.id,scope:"task/plan"),[worker.id.uuidString+"/task/plan/current"])
        XCTAssertEqual(try AgentContextProgram.listedKeys(saved,worker:worker.id,scope:"shared"),["shared/project/decision"])
        XCTAssertEqual(try AgentContextProgram.value("shared/project/decision",run:saved,worker:worker.id),"Keep")
    }
    func testCrossRunMemoryUsesVerifiedProjectScopeAndSurvivesReopen() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let worker=MiataAgentWorker(id:UUID(),parent:nil,objective:"Fixture")
        let route=MiataAgentWorkspaceBinding(node:"fixture",context:"alpha")
        var run=MiataAgentRun(id:UUID(),prompt:"Fixture",route:"miata/auto",tools:[],workers:[worker])
        run.control=AgentExecutionControl();run.revision=1;run.status="complete";run.workspace=route
        run.workspaceTests=[worker.id.uuidString:String(repeating:"a",count:64)]
        run.workspaceCommits=[worker.id.uuidString:String(repeating:"b",count:40)]
        try AgentContextProgram.set("shared/project/alpha/design",value:"Keep parser behavior",run:&run,worker:worker.id)
        try AgentContextProgram.set("shared/project/beta/design",value:"Other project",run:&run,worker:worker.id)
        let store=try AgentRunStore(directory:dir)
        try store.commit(run,expected:nil)
        var blocked=run
        blocked=MiataAgentRun(id:UUID(),prompt:"Blocked",route:"miata/auto",tools:[],workers:[worker])
        blocked.workspace=route;blocked.status="blocked";blocked.revision=1;blocked.control=AgentExecutionControl()
        try store.commit(blocked,expected:nil)
        let reopened=try AgentRunStore(directory:dir)
        let memory=try reopened.projectMemory(route,excluding:UUID())
        XCTAssertTrue(memory.contains(run.id.uuidString))
        XCTAssertTrue(memory.contains("Keep parser behavior"))
        XCTAssertFalse(memory.contains("Other project"))
        XCTAssertFalse(memory.contains(blocked.id.uuidString))
        XCTAssertEqual(try reopened.projectMemory(.init(node:"fixture",context:"beta"),excluding:UUID()),"")
        XCTAssertEqual(try reopened.projectMemory(route,excluding:run.id),"")
    }
    func testFilenameKeysAndProgramPrevalidation() throws {
        let worker=UUID()
        XCTAssertEqual(try AgentContextProgram.key("code/provider-parser.mjs",worker:worker),worker.uuidString+"/code/provider-parser.mjs")
        XCTAssertEqual(try AgentContextProgram.key("  files/source file.swift  ",worker:worker),worker.uuidString+"/files/source file.swift")
        XCTAssertThrowsError(try AgentContextProgram.key("task/../source",worker:worker))
        XCTAssertThrowsError(try AgentContextProgram.key(" ACTIVE_GOAL ",worker:worker,write:true))
        let bad=[AgentProgramInstruction(op:"tool",key:"results/edit",tool:"workspace_replace",arguments:"{}"),AgentProgramInstruction(op:"set",key:"ACTIVE_GOAL",value:"bad")]
        XCTAssertThrowsError(try AgentContextProgram.validate(bad,worker:worker,allowedTools:["workspace_replace"]))
        let good=[AgentProgramInstruction(op:"tool",key:"results/source.mjs",tool:"workspace_read",arguments:#"{"path":"source.mjs"}"#)]
        XCTAssertNoThrow(try AgentContextProgram.validate(good,worker:worker,allowedTools:["workspace_read"]))
    }
    func testWorkspaceFileFallbackCannotEscapeOrResolveSharedKeys() {
        XCTAssertEqual(AgentContextProgram.workspaceFile("AGENTS.md"),"AGENTS.md")
        XCTAssertEqual(AgentContextProgram.workspaceFile("test/runtime.test.mjs"),"test/runtime.test.mjs")
        for value in ["shared/source.md","../source.md","/source.md","a/../source.md","a\\source.md","missing_plan",UUID().uuidString+"/source.md"] {
            XCTAssertNil(AgentContextProgram.workspaceFile(value))
        }
    }
}
