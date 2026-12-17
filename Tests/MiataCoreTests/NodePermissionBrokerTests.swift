import XCTest
@testable import MiataCore

final class NodePermissionBrokerTests: XCTestCase {
    func testBoundSingleUseAndPersistence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("broker.json")
        let broker = try NodePermissionBroker(file: file)
        let request = try await broker.request(node: "msi", operation: "storage.transfer", parameters: ["path":"a"])
        do {
            _ = try await broker.decide(id: request.id, fingerprint: "wrong", allow: true)
            XCTFail("Mismatched approval")
        } catch NodePermissionBroker.Failure.conflict {}
        _ = try await broker.decide(id: request.id, fingerprint: request.fingerprint, allow: true)
        do {
            try await broker.consume(id: request.id, node: "msi", operation: "storage.transfer", parameters: ["path":"b"])
            XCTFail("Changed operation accepted")
        } catch NodePermissionBroker.Failure.forbidden {}
        let restored = try NodePermissionBroker(file: file)
        try await restored.consume(id: request.id, node: "msi", operation: "storage.transfer", parameters: ["path":"a"])
        do {
            try await restored.consume(id: request.id, node: "msi", operation: "storage.transfer", parameters: ["path":"a"])
            XCTFail("Replay accepted")
        } catch NodePermissionBroker.Failure.forbidden {}
        let audit = await restored.audit()
        XCTAssertEqual(audit.map(\.status), [.pending, .approved, .consumed])
    }

    func testExpiryRevocationAndDenial() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let broker = try NodePermissionBroker(file: file)
        let now = Date()
        let expired = try await broker.request(node: "msi", operation: "build", parameters: [:], lifetime: 1, now: now)
        do {
            _ = try await broker.decide(id: expired.id, fingerprint: expired.fingerprint, allow: true, now: now.addingTimeInterval(1))
            XCTFail("Expired approval accepted")
        } catch NodePermissionBroker.Failure.expired {}
        let revoked = try await broker.request(node: "msi", operation: "build", parameters: [:])
        _ = try await broker.decide(id: revoked.id, fingerprint: revoked.fingerprint, allow: true)
        try await broker.revoke(id: revoked.id)
        do {
            try await broker.consume(id: revoked.id, node: "msi", operation: "build", parameters: [:])
            XCTFail("Revoked approval accepted")
        } catch NodePermissionBroker.Failure.forbidden {}
        let denied = try await broker.request(node: "msi", operation: "build", parameters: [:])
        _ = try await broker.decide(id: denied.id, fingerprint: denied.fingerprint, allow: false)
        do {
            try await broker.consume(id: denied.id, node: "msi", operation: "build", parameters: [:])
            XCTFail("Denied approval accepted")
        } catch NodePermissionBroker.Failure.forbidden {}
    }

    func testCorruptStateFailsClosed() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("invalid".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertThrowsError(try NodePermissionBroker(file: file))
    }
}
