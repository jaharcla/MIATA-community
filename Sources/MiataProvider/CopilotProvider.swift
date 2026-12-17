import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum CopilotError: Error, Equatable {
    case invalidConfiguration, invalidResponse, authenticationRequired, unsupportedModel
    case upstream(Int)
    case entitlementUnverified, overageNotDisabled, quotaUnavailable, autoRequired
    case stage(String, Int)
    case rejected(String)
}

public struct CopilotToken: Codable {
    public let value: String
    public let expiresAt: Date
    public init(value: String, expiresAt: Date) {
        self.value = value
        self.expiresAt = expiresAt
    }
}

private final class CopilotNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public actor CopilotProvider {
    private let githubToken: String
    private let machineID: String
    private let session: URLSession
    private let accountSession: URLSession
    private var token: CopilotToken?
    private var exchange: Task<CopilotToken, Error>?
    private struct Decision {
        let model: String
        let token: String
        let expires: Date
        let vision: Bool
        let endpoints: [String]
    }
    private var decisions: [String: Decision] = [:]

    public init(githubToken: String, machineID: String, cachedToken: CopilotToken? = nil, session: URLSession? = nil) throws {
        guard !githubToken.isEmpty, !machineID.isEmpty else { throw CopilotError.invalidConfiguration }
        self.githubToken = githubToken
        self.machineID = machineID
        self.token = cachedToken
        self.session = session ?? ProviderHTTPTransport.inference
        self.accountSession = session ?? ProviderHTTPTransport.account
    }

    public func copilotToken() async throws -> CopilotToken {
        if let token, token.expiresAt.timeIntervalSinceNow > 60, !token.value.isEmpty { return token }
        if let exchange { return try await exchange.value }
        var request = URLRequest(url: URL(string: "https://api.github.com/copilot_internal/v2/token")!)
        request.setValue("token " + githubToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("GithubCopilot/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("copilot/1.0", forHTTPHeaderField: "Editor-Version")
        request.setValue("copilot/1.0", forHTTPHeaderField: "Editor-Plugin-Version")
        let session = self.accountSession
        let task = Task<CopilotToken, Error> {
            let data = try await Self.send(request, session: session)
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let value = obj["token"] as? String, !value.isEmpty,
                  let expiry = (obj["expires_at"] as? NSNumber)?.doubleValue, expiry > Date().timeIntervalSince1970 else {
                throw CopilotError.invalidResponse
            }
            return CopilotToken(value: value, expiresAt: Date(timeIntervalSince1970: expiry))
        }
        exchange = task
        do {
            let result = try await task.value
            token = result
            exchange = nil
            return result
        } catch {
            exchange = nil
            throw error
        }
    }

    public struct Entitlement {
        public let plan: String
        public let overagesDisabled: Bool
        public let quota: String
    }

    public static func parseEntitlement(_ data: Data) throws -> Entitlement {
        guard let obj = try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw CopilotError.invalidResponse }
        let plan = CopilotPortedRules.plan(obj)
        let flags = [obj["additional_usage_allowed"],obj["pay_as_you_go"]].compactMap { $0 as? Bool }
        // Only explicit remaining counts, never infer availability from total entitlement.
        let limited = obj["limited_user_quotas"] as? [String:Any] ?? [:]
        let snapshots = obj["quota_snapshots"] as? [String:Any] ?? [:]
        var amounts = [Double]()
        let creditKeys = ["chat","premium_interactions","premium_requests","credits","ai_credits"]
        // GitHub also reports overage_permitted within quota snapshots.
        // A true anywhere vetoes the request. Missing flags are not false.
        let relevant = snapshots.filter { creditKeys.contains($0.key) }
        let relevantFlags = relevant.values.compactMap { ($0 as? [String:Any])?["overage_permitted"] as? Bool }
        let allSnapshotFlags = snapshots.values.compactMap { ($0 as? [String:Any])?["overage_permitted"] as? Bool }
        let completeSnapshotEvidence = !relevant.isEmpty && relevantFlags.count == relevant.count && relevantFlags.allSatisfy { !$0 }
        let disabled = !flags.contains(true) && !allSnapshotFlags.contains(true) &&
            ((!flags.isEmpty && flags.allSatisfy { !$0 }) || completeSnapshotEvidence)
        // Credit-based accounts report the actual allowance in the premium/credits bucket.
        // Unlimited chat placeholder snapshots do not establish remaining AI credits.
        let billingKeys = ["premium_interactions","premium_requests","credits","ai_credits"]
        let hasCreditBucket = billingKeys.contains { snapshots[$0] != nil || limited[$0] != nil }
        let keys = hasCreditBucket ? billingKeys : ["chat"]
        var missing = false
        for key in keys {
            if let snap = snapshots[key] as? [String:Any] {
                if snap["unlimited"] as? Bool == true {
                    if hasCreditBucket { missing = true }
                    continue
                }
                if let n = snap["quota_remaining"] as? NSNumber { amounts.append(n.doubleValue) }
                else if let n = snap["remaining"] as? NSNumber { amounts.append(n.doubleValue) }
                else if let n = snap["percent_remaining"] as? NSNumber { amounts.append(n.doubleValue) }
                else { missing = true }
            } else if let n = limited[key] as? NSNumber { amounts.append(n.doubleValue) }
        }
        let quota = amounts.contains(where: { $0 <= 0 }) ? "exhausted_or_mixed" :
            ((missing || amounts.isEmpty) ? "unknown" : "available")
        return Entitlement(plan:plan,overagesDisabled:disabled,quota:quota)
    }

    public func entitlement() async throws -> Entitlement {
        var r = URLRequest(url:URL(string:"https://api.github.com/copilot_internal/user")!)
        r.timeoutInterval = 12
        r.setValue("token " + githubToken,forHTTPHeaderField:"Authorization")
        r.setValue("application/json",forHTTPHeaderField:"Accept")
        r.setValue("MIATA",forHTTPHeaderField:"User-Agent")
        return try Self.parseEntitlement(await Self.send(r,session:accountSession))
    }

    private static func send(_ request: URLRequest, session: URLSession) async throws -> Data {
        let stage: String
        switch request.url?.path {
        case "/copilot_internal/v2/token": stage = "token_exchange"
        case "/copilot_internal/user": stage = "entitlement"
        case "/auto": stage = "auto_selection"
        default: stage = "inference"
        }
        let data: Data, response: URLResponse
        do { (data,response) = try await session.data(for:request) }
        catch { throw CopilotError.stage(stage,0) }
        guard let http = response as? HTTPURLResponse else { throw CopilotError.stage(stage,0) }
        if http.statusCode == 401 || http.statusCode == 403 { throw CopilotError.authenticationRequired }
        if http.statusCode == 400, stage == "inference",
           let payload = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
           let detail = payload["error"] as? [String:Any],
           let code = detail["code"] as? String,
           ["model_not_supported","unsupported_parameter","invalid_request_error","invalid_request","invalid_value","context_length_exceeded"].contains(code) {
            throw CopilotError.rejected(code)
        }
        guard (200..<300).contains(http.statusCode) else { throw CopilotError.stage(stage,http.statusCode) }
        return data
    }

    private func request(path: String, token: String, stream: Bool, agent: Bool = false) -> URLRequest {
        var r = URLRequest(url: URL(string: "https://api.githubcopilot.com/" + path)!)
        r.httpMethod = "POST"
        let headers = [
            "Authorization": "Bearer " + token, "Accept": stream ? "text/event-stream" : "application/json",
            "Content-Type": "application/json", "copilot-integration-id": "copilot-developer-cli",
            "editor-version": "copilot/1.0", "user-agent": "copilot/1.0",
            "openai-intent": "conversation-agent", "x-interaction-type": "conversation-user",
            "copilot-harness-id": "copilot-sdk", "x-github-api-version": "2026-08-01",
            "x-client-machine-id": machineID, "x-initiator": agent ? "agent" : "user",
            "x-request-id": UUID().uuidString, "x-interaction-id": UUID().uuidString,
            "x-client-session-id": UUID().uuidString, "x-agent-task-id": UUID().uuidString
        ]
        for (key, value) in headers { r.setValue(value, forHTTPHeaderField: key) }
        return r
    }

    private func resolve(_ body: Data, sessionKey: String?, stream: Bool, agent: Bool) async throws -> URLRequest {
        guard var obj = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let model = obj["model"] as? String, !model.isEmpty else { throw CopilotError.invalidConfiguration }
        let account = try await entitlement()
        guard account.plan != "unknown" else { throw CopilotError.entitlementUnverified }
        guard account.overagesDisabled else { throw CopilotError.overageNotDisabled }
        guard account.quota == "available" else { throw CopilotError.quotaUnavailable }
        if CopilotPortedRules.requiresAuto(account.plan), model.lowercased() != "auto" { throw CopilotError.autoRequired }
        let access = try await copilotToken()
        let vision = Self.hasImage(obj["messages"])
        var selected = model
        var sessionToken: String?
        var endpoints = [String]()
        if model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "auto" {
            // Never share a provider session token across unrelated callers.
            let key = sessionKey ?? UUID().uuidString
            let decision: Decision
            if let cached = decisions[key], cached.expires.timeIntervalSinceNow > 300, !vision || cached.vision {
                decision = cached
            } else {
                guard let prompt = Self.latestPrompt(obj["messages"]), !prompt.isEmpty else { throw CopilotError.invalidConfiguration }
                var auto = request(path: "auto", token: access.value, stream: false, agent: agent)
                auto.timeoutInterval = 5
                var input: [String: Any] = ["prompt": prompt]
                if vision { input["has_image"] = true }
                auto.httpBody = try JSONSerialization.data(withJSONObject: input)
                let data = try await Self.send(auto, session: session)
                guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let selectedModel = result["selected_model"] as? [String: Any],
                      let id = selectedModel["id"] as? String, !id.isEmpty,
                      let st = result["session_token"] as? String, !st.isEmpty else { throw CopilotError.invalidResponse }
                let caps = selectedModel["capabilities"] as? [String: Any]
                let supports = caps?["supports"] as? [String: Any]
                let raw = result["expires_at"]
                let number = (raw as? NSNumber)?.doubleValue ?? (raw as? String).flatMap(Double.init)
                let expiry = number.map { Date(timeIntervalSince1970: $0 < 1e12 ? $0 : $0 / 1000) }
                    ?? (raw as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
                    ?? Date().addingTimeInterval(3600)
                decision = Decision(model: id, token: st, expires: expiry, vision: supports?["vision"] as? Bool ?? false,
                                    endpoints: selectedModel["supported_endpoints"] as? [String] ?? [])
                if decisions.count >= 1000 { decisions.removeAll() }
                decisions[key] = decision
            }
            selected = decision.model
            sessionToken = decision.token
            endpoints = decision.endpoints
        }
        let lower = selected.lowercased()
        obj["model"] = selected
        obj["stream"] = stream
        let path: String
        if endpoints.contains("/responses") && !endpoints.contains("/chat/completions") {
            // Only the provider's explicit endpoint declaration authorizes this format.
            guard !vision else { throw CopilotError.unsupportedModel }
            obj = try ResponsesChatTranslation.request(obj,model:selected,stream:stream)
            path = "responses"
        } else {
            guard (endpoints.isEmpty || endpoints.contains("/chat/completions")),
                  !lower.contains("claude"), !lower.contains("codex"), !lower.contains("gemini") else {
                throw CopilotError.unsupportedModel
            }
            if lower.hasPrefix("gpt-5") || lower.hasPrefix("gpt-6") {
                obj.removeValue(forKey:"temperature")
                if let max = obj.removeValue(forKey:"max_tokens"), obj["max_completion_tokens"] == nil {
                    obj["max_completion_tokens"] = max
                }
            }
            path = "chat/completions"
        }
        var r = request(path: path, token: access.value, stream: stream, agent: agent)
        if let sessionToken { r.setValue(sessionToken, forHTTPHeaderField: "Copilot-Session-Token") }
        if vision { r.setValue("true", forHTTPHeaderField: "copilot-vision-request") }
        r.httpBody = try JSONSerialization.data(withJSONObject: obj)
        return r
    }

    public func chatCompletions(_ body: Data, sessionKey: String? = nil, agent: Bool = false) async throws -> Data {
        let r = try await resolve(body, sessionKey: sessionKey, stream: false, agent: agent)
        let data = try await Self.send(r, session: session)
        if r.url?.path == "/responses" { return try Self.responsesToChat(data) }
        return data
    }

    static func responsesToChat(_ data:Data) throws -> Data {
        try ResponsesChatTranslation.completion(data)
    }

    public func streamChatCompletions(_ body: Data, sessionKey: String? = nil, agent: Bool = false) async throws -> AsyncThrowingStream<Data, Error> {
        let r = try await resolve(body, sessionKey: sessionKey, stream: true, agent: agent)
        let source = try await CopilotStream(request:r,configuration:session.configuration).start()
        if r.url?.path == "/responses" {
            let object = try JSONSerialization.jsonObject(with:r.httpBody ?? Data()) as? [String:Any]
            return ResponsesChatTranslation.stream(source,model:object?["model"] as? String ?? "auto")
        }
        return source
    }

    private static func latestPrompt(_ value: Any?) -> String? {
        guard let messages = value as? [[String: Any]] else { return nil }
        for message in messages.reversed() where message["role"] as? String == "user" {
            if let text = message["content"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
            if let parts = message["content"] as? [[String: Any]] {
                let text = parts.compactMap { part -> String? in
                    guard ["text", "input_text"].contains(part["type"] as? String ?? "") else { return nil }
                    return part["text"] as? String
                }.joined(separator: "\n")
                if !text.isEmpty { return text }
            }
        }
        return nil
    }

    private static func hasImage(_ value: Any?) -> Bool {
        if let array = value as? [Any] { return array.contains { hasImage($0) } }
        if let obj = value as? [String: Any] {
            if ["image", "image_url", "input_image"].contains(obj["type"] as? String ?? "") { return true }
            return obj.values.contains { hasImage($0) }
        }
        return false
    }
}

private final class CopilotStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let request: URLRequest
    private let configuration: URLSessionConfiguration
    private var response: CheckedContinuation<AsyncThrowingStream<Data, Error>, Error>?
    private var stream: AsyncThrowingStream<Data, Error>.Continuation?
    private var active: URLSession?
    private var task: URLSessionDataTask?

    init(request: URLRequest, configuration: URLSessionConfiguration) {
        self.request = request
        self.configuration = configuration
    }
    func start() async throws -> AsyncThrowingStream<Data, Error> {
        try await withCheckedThrowingContinuation { continuation in
            response = continuation
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            active = session
            task = session.dataTask(with: request)
            task?.resume()
        }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            self.response?.resume(throwing: status == 401 || status == 403 ? CopilotError.authenticationRequired : CopilotError.upstream(status))
            self.response = nil
            completionHandler(.cancel)
            return
        }
        let result = AsyncThrowingStream<Data, Error>(bufferingPolicy:.bufferingOldest(BoundedProviderStream.capacity)) { continuation in
            stream = continuation
            continuation.onTermination = { [weak dataTask] _ in dataTask?.cancel() }
        }
        self.response?.resume(returning: result)
        self.response = nil
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if let stream {
            do { try BoundedProviderStream.yield(data,to:stream) }
            catch { stream.finish(throwing:error); dataTask.cancel() }
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let response {
            response.resume(throwing: error ?? CopilotError.invalidResponse)
            self.response = nil
        } else if let error { stream?.finish(throwing: error) }
        else { stream?.finish() }
        stream = nil
        session.finishTasksAndInvalidate()
        active = nil
        self.task = nil
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

