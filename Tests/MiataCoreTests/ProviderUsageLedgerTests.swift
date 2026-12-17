import XCTest
@testable import MiataCore
import MiataProvider

final class ProviderUsageLedgerTests: XCTestCase {
    func testMetadataAndClassification() {
        XCTAssertEqual(ProviderUsageLedger.model(Data(#"{"model":"codex/test","messages":[]}"#.utf8)),"codex/test")
        XCTAssertEqual(ProviderUsageLedger.model(Data(#"{"model":"secret value"}"#.utf8)),"unknown")
        XCTAssertEqual(ProviderUsageLedger.category(ProviderError.upstream(status:429,body:"private")),"rate_limited")
        let usage = ProviderUsageLedger.usage(["response":["usage":["input_tokens":12,"output_tokens":3]]])
        XCTAssertEqual(usage.0,12)
        XCTAssertEqual(usage.1,3)
        XCTAssertNil(ProviderUsageLedger.usage([:]).0)
    }

    func testLegacyMigrationIdempotentAndBounded() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let file = dir.appendingPathComponent("usage.json")
        let old = ProviderObservation(model:"old/model",status:"succeeded",timestamp:Date(),elapsedMs:10,inputTokens:1,outputTokens:2)
        let bytes = try JSONEncoder().encode([old])
        try bytes.write(to:file)
        do {
            let ledger = ProviderUsageLedger(file:file)
            let status = await ledger.storageStatus()
            XCTAssertEqual(status,"sqlite_wal")
            let initial = await ledger.recent()
            XCTAssertEqual(initial.count,1)
            for i in 0..<305 { await ledger.record(model:"fixture/"+String(i),status:"succeeded",start:Date()) }
        }
        let restored = ProviderUsageLedger(file:file)
        let records = await restored.recent()
        XCTAssertEqual(records.count,300)
        XCTAssertEqual(records.first?.model,"fixture/5")
        XCTAssertEqual(records.last?.model,"fixture/304")
        XCTAssertEqual(try Data(contentsOf:file),bytes)
    }

    func testCorruptLegacyIsNotOverwritten() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let file = dir.appendingPathComponent("usage.json")
        let corrupt = Data("not valid JSON".utf8)
        try corrupt.write(to:file)
        let ledger = ProviderUsageLedger(file:file)
        let status = await ledger.storageStatus()
        XCTAssertEqual(status,"memory_only")
        await ledger.record(model:"fixture",status:"succeeded",start:Date())
        XCTAssertEqual(try Data(contentsOf:file),corrupt)
    }

    func testFragmentedStreamAndPersistence() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at:file)
            for suffix in [".sqlite3",".sqlite3-wal",".sqlite3-shm"] {
                try? FileManager.default.removeItem(atPath:file.path+suffix)
            }
        }
        let ledger = ProviderUsageLedger(file:file)
        let stream = AsyncThrowingStream<Data,Error> { c in
            c.yield(Data("data: {\"type\":\"response.".utf8))
            c.yield(Data("completed\",\"response\":{\"usage\":{\"input_tokens\":4,\"output_tokens\":2}}}\n\n".utf8))
            c.finish()
        }
        for try await _ in ledger.observe(stream,model:"codex/test",start:Date()) {}
        let restored = ProviderUsageLedger(file:file)
        let entries = await restored.recent()
        XCTAssertEqual(entries.first?.status,"succeeded")
        XCTAssertEqual(entries.first?.inputTokens,4)
        XCTAssertEqual(entries.first?.outputTokens,2)
    }
}
