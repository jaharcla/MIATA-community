import XCTest
@testable import MiataCore

final class ExtensionCatalogTests:XCTestCase {
    func testRegistryParsesPublicRemotesButNotUnsafeOrLocalPackages() throws {
        let data=Data("""
        {"servers":[{"server":{"name":"org.example/mcp","description":"example","version":"1.0","remotes":[{"type":"streamable-http","url":"https://mcp.example.org/mcp"}]}},{"server":{"name":"org.example/private","remotes":[{"type":"streamable-http","url":"https://localhost/mcp"}]}},{"server":{"name":"org.example/local","packages":[{"registryType":"npm","identifier":"x"}]}},{"server":{"name":"org.example/header","remotes":[{"type":"streamable-http","url":"https://mcp.example.org/other","headers":[{"name":"X-Api-Key"}]}]}}]}
        """.utf8)
        let items=try ExtensionCatalog.parseRegistry(data)
        XCTAssertEqual(items.count,4)
        XCTAssertEqual(items[0].endpoint,"https://mcp.example.org/mcp")
        XCTAssertNil(items[1].endpoint)
        XCTAssertNil(items[2].endpoint)
        XCTAssertNil(items[3].endpoint)
    }
    func testPublicSkillSearchShape() throws {
        let data=Data("""
        {"skills":[{"id":"owner/repo/my-skill","name":"My Skill","source":"owner/repo"},{"id":"../evil","name":"bad"}]}
        """.utf8)
        let results=try ExtensionCatalog.parseSkills(data)
        XCTAssertEqual(results.count,1)
        XCTAssertEqual(results.first?.id,"skill:owner/repo/my-skill")
    }
    func testPinnedSkillPersistenceAndPaging() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        defer {try? FileManager.default.removeItem(at:dir)}
        let store=ExtensionSkillStore(directory:dir)
        let skill=ExtensionCatalog.Skill(id:"owner/repo/skill",revision:String(repeating:"a",count:40),origin:"https://github.com/owner/repo",files:["SKILL.md":String(repeating:"a",count:5001),"scripts/test.sh":"echo hello"])
        try store.save(skill)
        XCTAssertEqual(store.list(),[skill])
        XCTAssertEqual(try store.load(skill.id),skill)
        XCTAssertThrowsError(try store.save(skill))
        XCTAssertEqual(try store.read(skill:skill.id,path:"SKILL.md",offset:0)["nextOffset"] as? Int,4000)
        XCTAssertThrowsError(try store.read(skill:skill.id,path:"../SKILL.md",offset:0))
        XCTAssertEqual(try store.read(skill:skill.id,path:"scripts/test.sh",offset:0)["text"] as? String,"echo hello")
        try store.remove(skill.id)
        XCTAssertEqual(store.list(),[])
    }
    func testUnsafeSkillPathsRejected() {
        let skill=ExtensionCatalog.Skill(id:"owner/repo/skill",revision:String(repeating:"a",count:40),origin:"https://github.com/owner/repo",files:["SKILL.md":"content","../escape":"bad"])
        XCTAssertFalse(skill.valid)
        XCTAssertFalse(ExtensionCatalog.safeIdentifier("owner//repo"))
    }
}
