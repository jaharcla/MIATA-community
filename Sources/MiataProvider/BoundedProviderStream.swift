import Foundation

/// Fail closed on queue overflow instead of dropping protocol bytes or allowing an unbounded queue.
public enum BoundedProviderStream {
    public static let capacity = 128
    public static let maxChunkBytes = 4 * 1024 * 1024
    public enum Failure: Error { case overflow, oversizedChunk }

    public static func yield<T>(_ item:T,to continuation:AsyncThrowingStream<T,Error>.Continuation) throws {
        if let data = item as? Data, data.count > maxChunkBytes { throw Failure.oversizedChunk }
        switch continuation.yield(item) {
        case .enqueued: return
        case .dropped: throw Failure.overflow
        case .terminated: throw CancellationError()
        @unknown default: throw Failure.overflow
        }
    }
}
