import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct KiroFrameDecoder {
    private var buffer = Data()

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffffffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xedb88320 : 0) }
        }
        return crc ^ 0xffffffff
    }

    private func number(_ data: Data, _ offset: Int) -> Int {
        data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
    }

    private func headers(_ data: Data) throws -> [String: String] {
        let bytes = Array(data)
        var index = 0
        var result = [String: String]()
        while index < bytes.count {
            let length = Int(bytes[index]); index += 1
            guard length > 0, index + length < bytes.count else { throw ProviderError.invalidResponse }
            let name = String(decoding: bytes[index..<(index + length)], as: UTF8.self)
            index += length
            let type = bytes[index]; index += 1
            var size: Int
            switch type {
            case 0, 1: size = 0
            case 2: size = 1
            case 3: size = 2
            case 4: size = 4
            case 5, 8: size = 8
            case 9: size = 16
            case 6, 7:
                guard index + 2 <= bytes.count else { throw ProviderError.invalidResponse }
                size = Int(bytes[index]) << 8 | Int(bytes[index + 1]); index += 2
            default: throw ProviderError.invalidResponse
            }
            guard index + size <= bytes.count else { throw ProviderError.invalidResponse }
            if type == 7 { result[name] = String(decoding: bytes[index..<(index + size)], as: UTF8.self) }
            index += size
        }
        return result
    }

    mutating func append(_ bytes: Data) throws -> [(String, [String: Any])] {
        buffer.append(bytes)
        var frames = [(String, [String: Any])]()
        while buffer.count >= 12 {
            let length = number(buffer, 0), headerLength = number(buffer, 4)
            guard length >= 16, length <= 4_194_304, headerLength <= length - 16,
                  UInt32(number(buffer, 8)) == Self.crc32(Data(buffer.prefix(8))) else { throw ProviderError.invalidResponse }
            guard buffer.count >= length else { break }
            let frame = Data(buffer.prefix(length))
            guard UInt32(number(frame, length - 4)) == Self.crc32(Data(frame.prefix(length - 4))) else {
                throw ProviderError.invalidResponse
            }
            let metadata = try headers(Data(frame[12..<(12 + headerLength)]))
            guard metadata[":message-type"] != "exception", metadata[":message-type"] != "error" else {
                throw ProviderError.invalidResponse
            }
            let payload = Data(frame[(12 + headerLength)..<(length - 4)])
            let object: [String: Any]
            if payload.isEmpty { object = [:] }
            else {
                guard let decoded = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else {
                    throw ProviderError.invalidResponse
                }
                object = decoded
            }
            frames.append((metadata[":event-type"] ?? "", object))
            buffer = Data(buffer.dropFirst(length))
        }
        guard buffer.count <= 4_194_304 else { throw ProviderError.invalidResponse }
        return frames
    }

    var complete: Bool { buffer.isEmpty }
}

struct KiroResponseAccumulator {
    private(set) var text = ""
    private var calls = [String: (String, Any)]()
    private var order = [String]()
    private var receivedBytes = 0

    mutating func consume(type: String, object: [String:Any]) throws -> String? {
        let known = ["assistantResponseEvent", "codeEvent", "toolUseEvent"]
        let kind = known.contains(type) ? type : (known.first { object[$0] is [String:Any] } ?? type)
        let event = object[kind] as? [String:Any] ?? object
        if kind == "assistantResponseEvent" || kind == "codeEvent" {
            let content = event["content"] as? String ?? ""
            if !content.isEmpty {
                try account(content.utf8.count)
                text += content
                return content
            }
        }
        if kind == "toolUseEvent" {
            guard let key = event["toolUseId"] as? String, !key.isEmpty else { throw ProviderError.invalidResponse }
            if calls[key] == nil {
                guard order.count < 128, key.utf8.count <= 1024 else { throw ProviderError.invalidResponse }
                order.append(key)
            }
            let name = event["name"] as? String ?? calls[key]?.0 ?? ""
            if let fragment = event["input"] as? String {
                let previous = calls[key]?.1 as? String ?? ""
                try account(fragment.utf8.count)
                calls[key] = (name, previous + fragment)
            } else {
                if let input = event["input"], JSONSerialization.isValidJSONObject(input) {
                    try account(JSONSerialization.data(withJSONObject:input).count)
                }
                calls[key] = (name, event["input"] ?? calls[key]?.1 ?? [:])
            }
        }
        return nil
    }

    private mutating func account(_ bytes:Int) throws {
        guard bytes <= 8*1024*1024-receivedBytes else { throw BoundedProviderStream.Failure.oversizedChunk }
        receivedBytes += bytes
    }

    func completedTools() throws -> [[String:Any]] {
        try order.map { key in
            guard let (name,input) = calls[key], !name.isEmpty else { throw ProviderError.invalidResponse }
            let args: String
            if let raw = input as? String {
                guard let data = raw.data(using:.utf8), (try? JSONSerialization.jsonObject(with:data)) is [String:Any] else { throw ProviderError.invalidResponse }
                args = raw
            } else {
                guard JSONSerialization.isValidJSONObject(input) else { throw ProviderError.invalidResponse }
                args = String(decoding:try JSONSerialization.data(withJSONObject:input),as:UTF8.self)
            }
            return ["id":key,"type":"function","function":["name":name,"arguments":args]]
        }
    }

    var hasOutput: Bool { !text.isEmpty || !order.isEmpty }
}

final class KiroStreamingRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let configuration: URLSessionConfiguration
    private let request: URLRequest
    private let model: String
    private let id = "chatcmpl-" + UUID().uuidString
    private let created = Int(Date().timeIntervalSince1970)
    private var decoder = KiroFrameDecoder()
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var accumulated = KiroResponseAccumulator()
    private var status = 0
    private var rejection = Data()

    init(session: URLSession, request: URLRequest, model: String) {
        configuration = session.configuration
        self.request = request
        self.model = model
    }

    func start() -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream(bufferingPolicy:.bufferingOldest(BoundedProviderStream.capacity)) { continuation in
            self.continuation = continuation
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            self.session = session
            let task = session.dataTask(with: request)
            self.task = task
            continuation.onTermination = { [weak task] _ in task?.cancel() }
            task.resume()
        }
    }

    private func emit(_ delta: [String: Any], finish: String? = nil) throws {
        let chunk: [String: Any] = ["id": id, "object": "chat.completion.chunk", "created": created, "model": model,
            "choices": [["index": 0, "delta": delta, "finish_reason": finish as Any? ?? NSNull()]]]
        if let continuation {
            try BoundedProviderStream.yield(try JSONSerialization.data(withJSONObject:chunk),to:continuation)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        // Read only a bounded rejection body to classify errors without exposing provider data.
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if !(200..<300).contains(status) {
            rejection.append(data.prefix(max(0,2048-rejection.count)))
            return
        }
        do {
            for (type, object) in try decoder.append(data) {
                if let content = try accumulated.consume(type:type,object:object) {
                    try emit(["content": content])
                }
            }
        } catch {
            continuation?.finish(throwing: error)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { session.finishTasksAndInvalidate(); self.session = nil; self.task = nil }
        if let error { continuation?.finish(throwing: error); return }
        if !(200..<300).contains(status) {
            let category = KiroProvider.safeRejectionCategory(String(decoding:rejection,as:UTF8.self)) ?? "unclassified"
            continuation?.finish(throwing:ProviderError.upstream(status:status,body:"kiro:"+category))
            return
        }
        do {
            guard decoder.complete, (200..<300).contains(status) else { throw ProviderError.invalidResponse }
            guard accumulated.hasOutput else { throw ProviderError.invalidResponse }
            let tools = try accumulated.completedTools()
            for (index, tool) in tools.enumerated() {
                var delta = tool
                delta["index"] = index
                try emit(["tool_calls": [delta]])
            }
            try emit([:], finish: tools.isEmpty ? "stop" : "tool_calls")
            continuation?.finish()
        } catch { continuation?.finish(throwing: error) }
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest,completionHandler:@escaping (URLRequest?)->Void) {
        completionHandler(nil)
    }

}
