import XCTest
import Foundation
@testable import MiataCore

final class NativeMCPTests: XCTestCase {
    func testNativeToolsWithoutBridge() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("memory.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let memory = MemoryStore(fileURL: file)
        let list = try await NativeMCP.handle(id: "list", method: "tools/list", params: [:], memory: memory)
        let listData = try await list.bodyData
        let listObject = try XCTUnwrap(JSONSerialization.jsonObject(with: listData) as? [String: Any])
        let result = try XCTUnwrap(listObject["result"] as? [String: Any])
        XCTAssertEqual((result["tools"] as? [[String: Any]])?.count, 7)
        let stats = try await NativeMCP.handle(id: 3, method: "tools/call", params: ["name": "mmcp_text_stats", "arguments": ["text": "hello world"]], memory: memory)
        let statsData = try await stats.bodyData
        XCTAssertTrue(String(decoding: statsData, as: UTF8.self).contains("utf8Bytes"))
        let write = try await NativeMCP.handle(id: 1, method: "tools/call", params: ["name": "miata_memory_write", "arguments": ["content": "native fixture", "tags": ["test"]]], memory: memory)
        let writeData = try await write.bodyData
        let writeObject = try XCTUnwrap(JSONSerialization.jsonObject(with: writeData) as? [String: Any])
        XCTAssertEqual((writeObject["result"] as? [String: Any])?["isError"] as? Bool, false)
        let search = try await NativeMCP.handle(id: 2, method: "tools/call", params: ["name": "miata_memory_search", "arguments": ["query": "native fixture"]], memory: memory)
        let searchData = try await search.bodyData
        XCTAssertTrue(String(decoding: searchData, as: UTF8.self).contains("native fixture"))
        let records = try await memory.read()
        XCTAssertEqual(records.count, 1)
    }
}