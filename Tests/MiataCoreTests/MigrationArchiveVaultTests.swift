import Foundation
import XCTest
@testable import MiataCore
final class MigrationArchiveVaultTests: XCTestCase {
    func testRetainsOnlySuppliedEncryptedEnvelopeAndCanReopen() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = MigrationArchiveVault(directory: dir)
        XCTAssertFalse(vault.available)
        let fixture = Data("encrypted-fixture".utf8)
        try vault.saveValidatedEnvelope(fixture)
        XCTAssertTrue(MigrationArchiveVault(directory: dir).available)
        XCTAssertEqual(try Data(contentsOf: vault.archiveURL), fixture)
        XCTAssertThrowsError(try vault.saveValidatedEnvelope(Data()))
        XCTAssertEqual(try Data(contentsOf: vault.archiveURL), fixture)
    }
}