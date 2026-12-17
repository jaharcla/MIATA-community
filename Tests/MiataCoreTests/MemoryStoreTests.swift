import Foundation
import XCTest
@testable import MiataCore

final class MemoryStoreTests: XCTestCase {
    func testCreateUpdateDeletePersistAcrossStoreInstances() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("memory.json")

        let store = MemoryStore(fileURL: fileURL)
        let created = try await store.write("remember this", tags: ["first"])
        let updateResult = try await store.update(id: created.id, content: "updated", tags: ["second"])
        let updated = try XCTUnwrap(updateResult)

        XCTAssertEqual(updated.id, created.id)
        XCTAssertEqual(updated.createdAt, created.createdAt)
        XCTAssertGreaterThanOrEqual(updated.updatedAt, created.updatedAt)

        let reopened = MemoryStore(fileURL: fileURL)
        let persisted = try await reopened.read(id: created.id)
        let matches = try await reopened.search("second")
        let deleted = try await reopened.delete(id: created.id)
        let deletedAgain = try await reopened.delete(id: created.id)
        let remaining = try await MemoryStore(fileURL: fileURL).read(id: created.id)
        XCTAssertEqual(persisted?.id, updated.id)
        XCTAssertEqual(persisted?.content, updated.content)
        XCTAssertEqual(persisted?.tags, updated.tags)
        XCTAssertEqual(persisted?.createdAt, updated.createdAt)
        XCTAssertEqual(persisted?.updatedAt, updated.updatedAt)
        XCTAssertEqual(matches.map(\.id), [created.id])
        XCTAssertTrue(deleted)
        XCTAssertFalse(deletedAgain)
        XCTAssertNil(remaining)
    }

    func testProjectIdentityRetrievalMatchesExactAliasesAndExcludesPersonalNotes() async throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = MemoryStore(fileURL: fileURL)
        let a = try await store.write("owner/repo", tags: ["project","StudyAI","entity-resolution"])
        let b = try await store.write("different repo", tags: ["project","StudyAI-4","entity-resolution"])
        _ = try await store.write("unrelated personal information StudyAI", tags: ["personal"])
        let result = try await store.projectContext(for: "Research my StudyAI repository")
        XCTAssertEqual(result.map(\.id), [a.id])
        let other = try await store.projectContext(for: "Research StudyAI-4")
        XCTAssertEqual(other.map(\.id), [b.id])
        let unrelated = try await store.projectContext(for: "Research weather")
        XCTAssertTrue(unrelated.isEmpty)
    }

    func testUpdateValidatesBeforeChangingStoredRecord() async throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = MemoryStore(fileURL: fileURL)
        let record = try await store.write("original")

        do {
            _ = try await store.update(id: record.id, content: " \n ")
            XCTFail("Expected invalid record")
        } catch MemoryStoreError.invalidRecord {
        }

        let unchanged = try await store.read(id: record.id)
        XCTAssertEqual(unchanged?.id, record.id)
        XCTAssertEqual(unchanged?.content, record.content)
        XCTAssertEqual(unchanged?.tags, record.tags)
    }
}
