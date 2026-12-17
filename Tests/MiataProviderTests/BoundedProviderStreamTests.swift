import Foundation
import XCTest
@testable import MiataProvider

final class BoundedProviderStreamTests: XCTestCase {
    func testOverflowIsExplicitAndPreservesQueuedBytes() async throws {
        let stream = AsyncThrowingStream<Data,Error>(bufferingPolicy:.bufferingOldest(2)) { c in
            do {
                try BoundedProviderStream.yield(Data([1]),to:c)
                try BoundedProviderStream.yield(Data([2]),to:c)
                try BoundedProviderStream.yield(Data([3]),to:c)
                XCTFail("Expected bounded queue overflow")
                c.finish()
            } catch { c.finish(throwing:error) }
        }
        var bytes = Data()
        do {
            for try await data in stream { bytes.append(data) }
            XCTFail("Overflow cannot appear as clean EOF")
        } catch BoundedProviderStream.Failure.overflow {}
        XCTAssertEqual(bytes,Data([1,2]))
    }

    func testOversizedChunkFailsBeforeEnqueue() async throws {
        let stream = AsyncThrowingStream<Data,Error>(bufferingPolicy:.bufferingOldest(2)) { c in
            do {
                try BoundedProviderStream.yield(Data(count:BoundedProviderStream.maxChunkBytes+1),to:c)
                XCTFail("Oversize chunk accepted")
                c.finish()
            } catch { c.finish(throwing:error) }
        }
        do {
            for try await _ in stream { XCTFail("Oversized payload emitted") }
            XCTFail("Expected explicit failure")
        } catch BoundedProviderStream.Failure.oversizedChunk {}
    }
}
