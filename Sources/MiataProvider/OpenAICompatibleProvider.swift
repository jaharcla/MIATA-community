import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct OpenAIProviderConfiguration {
    public let baseURL: URL
    public let apiKey: String
    public let model: String
    public let authentication: ProviderAuthentication

    public init(baseURL: URL, apiKey: String, model: String, authentication: ProviderAuthentication = .bearer) throws {
        guard let scheme = baseURL.scheme?.lowercased(), ["http", "https"].contains(scheme), baseURL.host != nil else {
            throw ProviderError.invalidConfiguration("MIATA_PROVIDER_BASE_URL must be an HTTP(S) URL")
        }
        guard !apiKey.isEmpty, !model.isEmpty else {
            throw ProviderError.invalidConfiguration("MIATA_PROVIDER_API_KEY and MIATA_PROVIDER_MODEL are required")
        }
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.authentication = authentication
    }

    public static func environment(_ environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Self {
        guard let rawURL = environment["MIATA_PROVIDER_BASE_URL"],
              let url = URL(string: rawURL),
              let apiKey = environment["MIATA_PROVIDER_API_KEY"],
              let model = environment["MIATA_PROVIDER_MODEL"] else {
            throw ProviderError.invalidConfiguration("Set MIATA_PROVIDER_BASE_URL, MIATA_PROVIDER_API_KEY, and MIATA_PROVIDER_MODEL")
        }
        return try Self(baseURL: url, apiKey: apiKey, model: model)
    }
}

public enum ProviderError: Error, LocalizedError {
    case invalidConfiguration(String)
    case invalidResponse
    case upstream(status: Int, body: String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message): message
        case .invalidResponse: "The provider returned an invalid HTTP response"
        case .upstream(let status, let body): "Provider returned HTTP \(status): \(body)"
        }
    }
}

public struct OpenAICompatibleProvider {
    private let configuration: OpenAIProviderConfiguration
    private let session: URLSession

    public init(configuration: OpenAIProviderConfiguration, session: URLSession = ProviderHTTPTransport.inference) {
        self.configuration = configuration
        self.session = session
    }

    public func models() async throws -> Data {
        try await send(path: ["v1", "models"], method: "GET")
    }

    public func chatCompletions(_ requestBody: Data) async throws -> Data {
        guard var payload = try JSONSerialization.jsonObject(with: requestBody) as? [String: Any] else {
            throw ProviderError.invalidConfiguration("Chat request must be a JSON object")
        }
        payload["model"] = configuration.model
        return try await send(path: ["v1", "chat", "completions"], method: "POST", body: JSONSerialization.data(withJSONObject: payload))
    }

    public func streamChatCompletions(_ requestBody: Data) async throws -> AsyncThrowingStream<Data, Error> {
        guard var payload = try JSONSerialization.jsonObject(with: requestBody) as? [String: Any] else {
            throw ProviderError.invalidConfiguration("Chat request must be a JSON object")
        }
        payload["model"] = configuration.model
        payload["stream"] = true
        let url = endpointURL(["v1", "chat", "completions"])
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(configuration.authentication.value(for: configuration.apiKey), forHTTPHeaderField: configuration.authentication.header)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("MIATA-provider/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return try await StreamingRequest(session: session, request: request).start()
    }

    private func send(path: [String], method: String, body: Data? = nil) async throws -> Data {
        let url = endpointURL(path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(configuration.authentication.value(for: configuration.apiKey), forHTTPHeaderField: configuration.authentication.header)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("MIATA-provider/1.0", forHTTPHeaderField: "User-Agent")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw ProviderError.invalidResponse }
        guard (200..<300).contains(response.statusCode) else {
            throw ProviderError.upstream(status: response.statusCode, body: String(decoding: data, as: UTF8.self))
        }
        return data
    }

    private func endpointURL(_ path: [String]) -> URL {
        let base = configuration.baseURL
        let reviewedNonV1 = (base.host == "generativelanguage.googleapis.com" && base.path == "/v1beta/openai") ||
            (base.host == "api.kilo.ai" && base.path == "/api/gateway")
        let endpoint = (base.pathComponents.last == "v1" || reviewedNonV1) && path.first == "v1" ? Array(path.dropFirst()) : path
        return endpoint.reduce(configuration.baseURL) { $0.appendingPathComponent($1) }
    }
}

private final class StreamingRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let configuration: URLSessionConfiguration
    private let request: URLRequest
    private var responseContinuation: CheckedContinuation<AsyncThrowingStream<Data, Error>, Error>?
    private var streamContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var failureBody = Data()
    private var responseStatus: Int?

    init(session: URLSession, request: URLRequest) {
        self.configuration = session.configuration
        self.request = request
        super.init()
    }

    func start() async throws -> AsyncThrowingStream<Data, Error> {
        try await withCheckedThrowingContinuation { continuation in
            responseContinuation = continuation
            let streamingSession = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            streamingSession.dataTask(with: request).resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse else {
            responseContinuation?.resume(throwing: ProviderError.invalidResponse)
            responseContinuation = nil
            completionHandler(.cancel)
            return
        }
        responseStatus = response.statusCode
        guard (200..<300).contains(response.statusCode) else {
            completionHandler(.allow)
            return
        }
        let stream = AsyncThrowingStream<Data, Error>(bufferingPolicy:.bufferingOldest(BoundedProviderStream.capacity)) {
            streamContinuation = $0
            $0.onTermination = { [weak dataTask] _ in dataTask?.cancel() }
        }
        responseContinuation?.resume(returning: stream)
        responseContinuation = nil
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if (responseStatus ?? 0) < 200 || (responseStatus ?? 0) >= 300 {
            failureBody.append(data.prefix(max(0,8192-failureBody.count)))
        } else {
            if let continuation = streamContinuation {
                do { try BoundedProviderStream.yield(data,to:continuation) }
                catch { continuation.finish(throwing:error); dataTask.cancel() }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            if let responseContinuation {
                responseContinuation.resume(throwing: error)
                self.responseContinuation = nil
            } else {
                streamContinuation?.finish(throwing: error)
            }
        } else if let responseContinuation {
            responseContinuation.resume(throwing: ProviderError.upstream(status: responseStatus ?? 0, body: String(decoding: failureBody, as: UTF8.self)))
            self.responseContinuation = nil
        } else {
            streamContinuation?.finish()
        }
        session.finishTasksAndInvalidate()
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest,completionHandler:@escaping (URLRequest?)->Void) {
        completionHandler(nil)
    }

}
