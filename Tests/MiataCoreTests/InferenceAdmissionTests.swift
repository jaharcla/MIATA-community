import Foundation
import XCTest
@testable import MiataCore

final class InferenceAdmissionTests: XCTestCase {
    func testThermalCapsAndIdempotentRelease() async throws {
        XCTAssertEqual(InferenceAdmission.limit(.nominal),8)
        XCTAssertEqual(InferenceAdmission.limit(.fair),4)
        XCTAssertEqual(InferenceAdmission.limit(.serious),2)
        XCTAssertEqual(InferenceAdmission.limit(.critical),1)
        let gate = InferenceAdmission(pressure:{ .serious })
        let first = await gate.acquire()
        let second = await gate.acquire()
        let blocked = await gate.acquire()
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertNil(blocked)
        await first?.release()
        await first?.release()
        let status = await gate.status()
        XCTAssertEqual(status.active,1)
        let third = await gate.acquire()
        XCTAssertNotNil(third)
        await second?.release()
        await third?.release()
        let final = await gate.status()
        XCTAssertEqual(final.active,0)
    }

    func testStreamingHoldsLeaseUntilUpstreamFinishes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:directory) }
        let ledger = ProviderUsageLedger(file:directory.appendingPathComponent("usage.json"))
        let gate = InferenceAdmission(pressure:{ .critical })
        let lease = await gate.acquire()
        var producer: AsyncThrowingStream<Data,Error>.Continuation?
        let source = AsyncThrowingStream<Data,Error> { producer = $0 }
        let stream = ledger.observe(source,model:"fixture",start:Date(),lease:lease)
        let blocked = await gate.acquire()
        XCTAssertNil(blocked)
        producer?.yield(Data("data: [DONE]\n\n".utf8))
        producer?.finish()
        for try await _ in stream {}
        // Observer releases after recording; allow the actor to process its completion.
        for _ in 0..<20 {
            if await gate.status().active == 0 { break }
            try await Task.sleep(nanoseconds:10_000_000)
        }
        let status = await gate.status()
        XCTAssertEqual(status.active,0)
    }
}
