import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct LegacySSEEvent: Equatable {
    let type: String
    let data: String
}

struct LegacySSEParser {
    private var buffer = Data()
    private var event = "message"
    private var lines: [String] = []

    mutating func feed(_ data: Data) throws -> [LegacySSEEvent] {
        buffer.append(data)
        guard buffer.count <= 4_194_304 else { throw DirectMCP.Failure.invalidResponse }
        var result: [LegacySSEEvent] = []
        while let end = buffer.firstIndex(of: 10) {
            var line = Data(buffer[..<end])
            buffer.removeSubrange(...end)
            if line.last == 13 { line.removeLast() }
            guard let text = String(data: line, encoding: .utf8) else { throw DirectMCP.Failure.invalidResponse }
            if text.isEmpty {
                if !lines.isEmpty { result.append(.init(type: event, data: lines.joined(separator: "\n"))) }
                event = "message"; lines = []
            } else if text.hasPrefix("event:") {
                event = String(text.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            } else if text.hasPrefix("data:") {
                var value = String(text.dropFirst(5))
                if value.first == " " { value.removeFirst() }
                lines.append(value)
            }
            guard lines.reduce(0, { $0 + $1.utf8.count }) <= 4_194_304 else {
                throw DirectMCP.Failure.invalidResponse
            }
        }
        return result
    }
}

private final class LegacySSEDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let events: AsyncThrowingStream<LegacySSEEvent, Error>
    private let continuation: AsyncThrowingStream<LegacySSEEvent, Error>.Continuation
    private var parser = LegacySSEParser()

    override init() {
        let pair = AsyncThrowingStream<LegacySSEEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(128))
        events = pair.stream
        continuation = pair.continuation
        super.init()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true else {
            continuation.finish(throwing: DirectMCP.Failure.rejected((response as? HTTPURLResponse)?.statusCode ?? 0))
            completionHandler(.cancel); return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            for event in try parser.feed(data) {
                if case .dropped = continuation.yield(event) {
                    continuation.finish(throwing: DirectMCP.Failure.invalidResponse)
                    dataTask.cancel(); return
                }
            }
        } catch { continuation.finish(throwing: error); dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { continuation.finish(throwing: error) }
        else { continuation.finish(throwing: DirectMCP.Failure.invalidResponse) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum LegacyMCPTransport {
    static func endpoint(_ value: String, relativeTo base: URL) throws -> URL {
        guard let url = URL(string: value, relativeTo: base)?.absoluteURL,
              url.scheme?.lowercased() == "https", url.host?.lowercased() == base.host?.lowercased(),
              (url.port ?? 443) == (base.port ?? 443), url.user == nil, url.password == nil,
              url.fragment == nil else { throw DirectMCP.Failure.invalidResponse }
        return url
    }

    static func execute(endpoint base: URL, method: String, params: [String: Any], bearer: String?) async throws -> [String: Any] {
        let delegate = LegacySSEDelegate()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 75
        let receive = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let post = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { receive.invalidateAndCancel(); post.invalidateAndCancel() }
        var request = URLRequest(url: base)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let bearer, !bearer.isEmpty { request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
        let task = receive.dataTask(with: request)
        task.resume()
        var iterator = delegate.events.makeAsyncIterator()
        var target: URL?
        while let event = try await iterator.next() {
            if event.type == "endpoint" { target = try endpoint(event.data, relativeTo: base); break }
        }
        guard let target else { throw DirectMCP.Failure.invalidResponse }
        func send(_ method: String, _ params: [String: Any], notification: Bool = false) async throws -> String {
            let id = UUID().uuidString
            var rpc: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
            if !notification { rpc["id"] = id }
            var request = URLRequest(url: target)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let bearer, !bearer.isEmpty { request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
            request.httpBody = try JSONSerialization.data(withJSONObject: rpc)
            let (_, response) = try await post.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw DirectMCP.Failure.invalidResponse }
            guard (200..<300).contains(response.statusCode) else { throw DirectMCP.Failure.rejected(response.statusCode) }
            return id
        }
        func nextResponse(_ id: String) async throws -> [String: Any] {
            while let event = try await iterator.next() {
                try Task.checkCancellation()
                guard event.type == "message",
                      let object = try? JSONSerialization.jsonObject(with: Data(event.data.utf8)) as? [String: Any],
                      object["id"] as? String == id else { continue }
                return try DirectMCP.decode(Data(event.data.utf8), contentType: "application/json", id: id)
            }
            throw DirectMCP.Failure.invalidResponse
        }
        let initID = try await send("initialize", ["protocolVersion": "2024-11-05", "capabilities": [:] as [String: Any],
                                                    "clientInfo": ["name": "miata-native", "version": "1.0"]])
        let initialized = try await nextResponse(initID)
        guard initialized["protocolVersion"] as? String == "2024-11-05" else { throw DirectMCP.Failure.unsupportedVersion }
        _ = try await send("notifications/initialized", [:], notification: true)
        let id = try await send(method, params)
        return try await nextResponse(id)
    }
}
