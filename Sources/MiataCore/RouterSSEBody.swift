import Foundation
import FlyingSocks

/// Adapts provider SSE chunks to FlyingFox's chunked HTTP body without waiting for EOF.
struct RouterSSEBody: AsyncBufferedSequence {
    typealias Element = UInt8
    let source: AsyncThrowingStream<Data, Error>
    func makeAsyncIterator() -> Iterator { Iterator(source: source.makeAsyncIterator()) }
    struct Iterator: AsyncBufferedIteratorProtocol {
        var source: AsyncThrowingStream<Data, Error>.Iterator
        var pending = Data()
        mutating func nextBuffer(suggested count: Int) async throws -> Data? {
            guard count > 0 else { return Data() }
            while pending.isEmpty {
                try Task.checkCancellation()
                guard let chunk = try await source.next() else { return nil }
                pending = chunk
            }
            let size = Swift.min(count, pending.count)
            let result = Data(pending.prefix(size))
            pending.removeFirst(size)
            return result
        }
        mutating func next() async throws -> UInt8? {
            try await nextBuffer(suggested: 1)?.first
        }
    }
}