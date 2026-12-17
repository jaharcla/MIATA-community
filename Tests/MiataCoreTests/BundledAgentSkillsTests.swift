import XCTest
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import MiataCore

final class BundledAgentSkillsTests:XCTestCase {
    func testOriginalSkillAndReferences() throws {
        let entry=try BundledAgentSkills.contents(skill:"icm-architect",path:"SKILL.md")
        XCTAssertEqual(SHA256.hash(data:Data(entry.utf8)).map{String(format:"%02x",$0)}.joined(),BundledAgentSkills.sha256)
        XCTAssertTrue(entry.contains("Interpretable Context Methodology"))
        XCTAssertTrue(entry.contains("walk test"))
        let files=try XCTUnwrap(BundledAgentSkills.manifest()["files"] as? [String])
        XCTAssertTrue(files.contains("assets/templates/entry.md"))
        XCTAssertTrue(files.contains("scripts/links.py"))
        XCTAssertTrue(files.contains("references/core.md"))
        XCTAssertTrue(files.contains("LICENSE"))
        XCTAssertThrowsError(try BundledAgentSkills.contents(skill:"icm-architect",path:"../SKILL.md"))
    }
    func testPagedReadPreservesFullText() throws {
        var offset=0
        var text=""
        while true {
            let page=try BundledAgentSkills.read(skill:"icm-architect",path:"SKILL.md",offset:offset)
            text += try XCTUnwrap(page["text"] as? String)
            guard let next=page["nextOffset"] as? Int else {break}
            XCTAssertGreaterThan(next,offset)
            offset=next
        }
        XCTAssertEqual(text,try BundledAgentSkills.contents(skill:"icm-architect",path:"SKILL.md"))
    }
    func testArchitectContextPathBoundary() {
        XCTAssertTrue(MiataServer.icmArchitectPath("AGENTS.md"))
        XCTAssertTrue(MiataServer.icmArchitectPath("ICM/CONTEXT.md"))
        XCTAssertFalse(MiataServer.icmArchitectPath("src/main.swift"))
        XCTAssertFalse(MiataServer.icmArchitectPath("ICM/../README.md"))
    }
}
