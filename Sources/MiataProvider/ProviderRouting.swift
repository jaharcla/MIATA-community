import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum ProviderAuthentication: Equatable {
    case bearer
    case apiKey(header: String)

    public var header: String {
        switch self {
        case .bearer: "Authorization"
        case .apiKey(let header): header
        }
    }

    public func value(for credential: String) -> String {
        switch self {
        case .bearer: "Bearer \(credential)"
        case .apiKey: credential
        }
    }
}

public struct ProviderDefinition: Equatable {
    public let id: String
    public let name: String
    public let baseURL: URL
    public let credential: String
    public let authentication: ProviderAuthentication
    public let models: [ProviderModel]

    public init(id: String, name: String, baseURL: URL, credential: String, authentication: ProviderAuthentication = .bearer, models: [ProviderModel]) throws {
        guard !id.isEmpty, !name.isEmpty, !credential.isEmpty, !models.isEmpty else {
            throw ProviderError.invalidConfiguration("Provider id, name, credential, and models are required")
        }
        guard let scheme = baseURL.scheme?.lowercased(), ["http", "https"].contains(scheme), baseURL.host != nil else {
            throw ProviderError.invalidConfiguration("Provider base URL must be an HTTP(S) URL")
        }
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.credential = credential
        self.authentication = authentication
        self.models = models
    }
}

public struct ProviderModel: Equatable, Codable {
    public let id: String
    public let name: String

    public init(id: String, name: String? = nil) {
        self.id = id
        self.name = name ?? id
    }
}

public struct ModelCombo: Equatable, Codable {
    public let id: String
    public let name: String
    public let primary: String
    public let fallbacks: [String]
    public let includedQuotaFallbacks: [String]?

    public init(id: String, name: String, primary: String, fallbacks: [String] = [], includedQuotaFallbacks: [String]? = nil) throws {
        guard !id.isEmpty, !name.isEmpty, !primary.isEmpty, !fallbacks.contains(primary), Set(fallbacks).count == fallbacks.count,
              Set(includedQuotaFallbacks ?? []).isSubset(of: Set(fallbacks)) else {
            throw ProviderError.invalidConfiguration("Combo requires a unique primary and fallback model list")
        }
        self.id = id
        self.name = name
        self.primary = primary
        self.fallbacks = fallbacks
        self.includedQuotaFallbacks = includedQuotaFallbacks
    }

    var permittedCandidates: [String] {
        let approved = Set(includedQuotaFallbacks ?? [])
        return [primary] + fallbacks.filter { approved.contains($0) && $0 != primary }
    }
}

public struct ProviderCatalogue: Equatable {
    public let models: [ProviderModel]
    public let combos: [ModelCombo]

    public init(providers: [ProviderDefinition], combos: [ModelCombo] = []) throws {
        guard Set(providers.map(\.id)).count == providers.count,
              Set(combos.map(\.id)).count == combos.count else {
            throw ProviderError.invalidConfiguration("Provider and combo ids must be unique")
        }
        let available = Set(providers.flatMap { provider in provider.models.map { "\(provider.id)/\($0.id)" } })
        for combo in combos where !([combo.primary] + combo.fallbacks).allSatisfy(available.contains) ||
            !Set(combo.includedQuotaFallbacks ?? []).isSubset(of: Set(combo.fallbacks)) ||
            combo.fallbacks.contains(combo.primary) || Set(combo.fallbacks).count != combo.fallbacks.count {
            throw ProviderError.invalidConfiguration("Combo references an unknown provider model")
        }
        self.models = providers.flatMap { provider in
            provider.models.map { ProviderModel(id: "\(provider.id)/\($0.id)", name: "\(provider.name) / \($0.name)") }
        } + combos.map { ProviderModel(id: "combo/\($0.id)", name: $0.name) }
        self.combos = combos
    }

    public func openAIResponse() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["object": "list", "data": models.map { ["id": $0.id, "object": "model", "created": 0, "owned_by": "miata", "name": $0.name] as [String: Any] }])
    }
}

public struct ProviderRouter {
    private enum Adapter {
        case compatible(OpenAICompatibleProvider)
        case codex(CodexResponsesProvider)
        case kiro(KiroProvider)
        case managedKiro(ManagedKiroProvider)
        case copilot(CopilotProvider)

        func chatCompletions(_ body: Data) async throws -> Data {
            switch self {
            case .compatible(let provider): try await provider.chatCompletions(body)
            case .codex(let provider): try await provider.chatCompletions(body)
            case .kiro(let provider): try await provider.chatCompletions(body)
            case .managedKiro(let provider): try await provider.chatCompletions(body)
            case .copilot(let provider): try await provider.chatCompletions(body)
            }
        }

        func streamChatCompletions(_ body: Data) async throws -> AsyncThrowingStream<Data, Error> {
            switch self {
            case .compatible(let provider): return try await provider.streamChatCompletions(body)
            case .codex(let provider):
                let source = try await provider.streamChatCompletions(body)
                return ProviderRouter.frameCodexSSE(source)
            case .kiro(let provider): return ProviderRouter.frameCodexSSE(try provider.streamChatCompletions(body))
            case .managedKiro(let provider): return ProviderRouter.frameCodexSSE(try await provider.streamChatCompletions(body))
            case .copilot(let provider): return try await provider.streamChatCompletions(body)
            }
        }
    }

    static func frameCodexSSE(_ source: AsyncThrowingStream<Data, Error>) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream(bufferingPolicy:.bufferingOldest(BoundedProviderStream.capacity)) { continuation in
            let task = Task {
                do {
                    for try await json in source {
                        try Task.checkCancellation()
                        var event = Data("data: ".utf8)
                        event.append(json)
                        event.append(Data("\n\n".utf8))
                        try BoundedProviderStream.yield(event,to:continuation)
                    }
                    try Task.checkCancellation()
                    try BoundedProviderStream.yield(Data("data: [DONE]\n\n".utf8),to:continuation)
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private let cooldowns = ProviderCooldowns()
    private let providers: [String: Adapter]
    private let catalogue: ProviderCatalogue
    public static let automaticModel="miata/auto"
    private let autoKinds:[String:AutoRoutePolicy.Kind]
    private let autoKiroLifecycles:[String:KiroCredentialLifecycle]
    private let autoKiroAllowed:((KiroCredentialLifecycle) async -> Bool)?
    public var automaticRoutes:[String] {autoKinds.keys.sorted()}


    public init(definitions: [ProviderDefinition], combos: [ModelCombo] = [], session: URLSession = ProviderHTTPTransport.inference, kiroLifecycles: [String: KiroCredentialLifecycle] = [:], copilotProviders: [String: CopilotProvider] = [:], autoKiroAllowed:((KiroCredentialLifecycle) async -> Bool)? = nil) throws {
        self.catalogue = try ProviderCatalogue(providers: definitions, combos: combos)
        var providers: [String: Adapter] = [:]
        for definition in definitions {
            for model in definition.models {
                if let copilot = copilotProviders[definition.id] {
                    providers["\(definition.id)/\(model.id)"] = .copilot(copilot)
                } else if definition.id == "codex" {
                    providers["\(definition.id)/\(model.id)"] = .codex(try CodexResponsesProvider(accessToken: definition.credential, session: session))
                } else if let kiroLifecycle = kiroLifecycles[definition.id] {
                    providers["\(definition.id)/\(model.id)"] = .managedKiro(ManagedKiroProvider(lifecycle: kiroLifecycle, session: session))
                } else if definition.id == "kiro" {
                    providers["\(definition.id)/\(model.id)"] = .kiro(try KiroProvider(accessToken: definition.credential, session: session))
                } else {
                    let freeOpenCode = definition.baseURL.absoluteString == "https://opencode.ai/zen/v1" && model.id == "big-pickle"
                    let effectiveURL = freeOpenCode ? URL(string: "https://opencode.ai/inference/v1")! : definition.baseURL
                    let baseURL = effectiveURL.path.hasSuffix("/v1")
                        ? effectiveURL.deletingLastPathComponent()
                        : effectiveURL
                    let config = try OpenAIProviderConfiguration(baseURL: baseURL, apiKey: freeOpenCode ? "public" : definition.credential, model: model.id, authentication: definition.authentication)
                    providers["\(definition.id)/\(model.id)"] = .compatible(OpenAICompatibleProvider(configuration: config, session: session))
                }
            }
        }
        var kinds:[String:AutoRoutePolicy.Kind]=[:]
        var managed:[String:KiroCredentialLifecycle]=[:]
        for definition in definitions {
            for model in definition.models {
                let route=definition.id+"/"+model.id
                if copilotProviders[definition.id] != nil && model.id=="auto" {
                    kinds[route] = .copilot
                } else if let lifecycle=kiroLifecycles[definition.id],autoKiroAllowed != nil,model.id=="glm-5" {
                    kinds[route] = .kiro
                    managed[route]=lifecycle
                }
            }
        }
        self.autoKinds=kinds
        self.autoKiroLifecycles=managed
        self.autoKiroAllowed=autoKiroAllowed
        self.providers = providers
    }

    public func responses(_ body: Data) async throws -> AsyncThrowingStream<Data, Error> {
        guard var payload = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let requested = payload["model"] as? String,
              case .codex(let provider)? = providers[requested] else {
            throw ProviderError.invalidConfiguration("Responses requires an explicit Codex model")
        }
        payload["model"] = String(requested.dropFirst("codex/".count))
        let streaming = payload["stream"] as? Bool == true
        let source = try await provider.responses(JSONSerialization.data(withJSONObject: payload))
        return AsyncThrowingStream(bufferingPolicy:.bufferingOldest(BoundedProviderStream.capacity)) { continuation in
            let task = Task {
                do {
                    var completed = false
                    for try await event in source {
                        try Task.checkCancellation()
                        let type = event["type"] as? String ?? ""
                        if ["response.failed", "response.incomplete", "error"].contains(type) {
                            if streaming {
                                let data = try JSONSerialization.data(withJSONObject: event)
                                try BoundedProviderStream.yield(Data("data: ".utf8)+data+Data("\n\n".utf8),to:continuation)
                            } else { throw ProviderError.invalidResponse }
                            completed = true
                            break
                        }
                        if streaming {
                            let data = try JSONSerialization.data(withJSONObject: event)
                            try BoundedProviderStream.yield(Data("data: ".utf8)+data+Data("\n\n".utf8),to:continuation)
                        }
                        if type == "response.completed" {
                            if !streaming {
                                guard let response = event["response"] as? [String: Any] else { throw ProviderError.invalidResponse }
                                try BoundedProviderStream.yield(try JSONSerialization.data(withJSONObject:response),to:continuation)
                            }
                            completed = true
                            break
                        }
                    }
                    guard completed else { throw ProviderError.invalidResponse }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func models() throws -> Data {
        let data=try catalogue.openAIResponse()
        guard !autoKinds.isEmpty,var object=try JSONSerialization.jsonObject(with:data) as? [String:Any],
              var rows=object["data"] as? [[String:Any]] else {return data}
        rows.append(["id":Self.automaticModel,"object":"model","created":0,"owned_by":"miata","name":"MIATA Auto"])
        object["data"]=rows
        return try JSONSerialization.data(withJSONObject:object)
    }

    public var modelIDs: [String] { catalogue.models.map(\.id) + (autoKinds.isEmpty ? []:[Self.automaticModel]) }
    public var combos: [ModelCombo] { catalogue.combos }

    // Never retry a cancelled or ambiguous request, nor a malformed client request.
    // An explicit combo is required before another provider can be selected.
    static func mayFallback(_ error: Error) -> Bool {
        guard !Task.isCancelled else { return false }
        return UpstreamFailure.classify(error).mayFallback
    }

    public enum AgentRole { case development, review, lightweight }
    public func chatCompletions(_ requestBody: Data, agentRole:AgentRole? = nil,
                                beforeAttempt:(@Sendable (String,Int) async throws -> Void)?=nil) async throws -> Data {
        guard var payload = try JSONSerialization.jsonObject(with: requestBody) as? [String: Any],
              let requested = payload["model"] as? String else {
            throw ProviderError.invalidConfiguration("Chat request must contain a model")
        }
        let candidates: [String]
        if requested==Self.automaticModel {
            candidates=AutoRoutePolicy.rank(autoKinds,payload:payload,preference:agentRole.flatMap { role in role == .lightweight ? nil : (role == .development ? .kiro : .copilot) })
        } else if let combo = catalogue.combos.first(where: { "combo/\($0.id)" == requested }) {
            candidates = combo.permittedCandidates
        } else {
            candidates = [requested]
        }
        var lastError: Error?
        for candidate in candidates {
            try Task.checkCancellation()
            let permit: ProviderCooldowns.Permit
            switch await cooldowns.admit(candidate) {
            case .allowed(let value): permit = value
            case .blocked(let seconds):
                lastError = ProviderCoolingDown(retryAfter:seconds)
                continue
            }
            if requested==Self.automaticModel,let lifecycle=autoKiroLifecycles[candidate] {
                guard let check=autoKiroAllowed,await check(lifecycle) else {
                    lastError=ProviderError.invalidConfiguration("Automatic route quota not confirmed")
                    continue
                }
            }
            guard let provider = providers[candidate] else {
                throw ProviderError.invalidConfiguration("Unknown model: \(candidate)")
            }
            payload["model"] = candidate.split(separator: "/", maxSplits: 1).last.map(String.init) ?? candidate
            let data=try JSONSerialization.data(withJSONObject:payload)
            try await beforeAttempt?(candidate,data.count)
            try Task.checkCancellation()
            do {
                let result = try await provider.chatCompletions(data)
                await cooldowns.succeeded(candidate,permit:permit)
                return result
            } catch {
                await cooldowns.failed(candidate,error:error)
                guard Self.mayFallback(error) || (requested==Self.automaticModel && AutoRoutePolicy.preflightRejected(error)) else { throw error }
                lastError = error
            }
        }
        throw lastError ?? ProviderError.invalidConfiguration("Combo has no available models")
    }

    public func streamChatCompletions(_ requestBody: Data) async throws -> AsyncThrowingStream<Data, Error> {
        guard var payload = try JSONSerialization.jsonObject(with: requestBody) as? [String: Any],
              let requested = payload["model"] as? String else {
            throw ProviderError.invalidConfiguration("Chat request must contain a model")
        }
        let candidates: [String]
        if requested==Self.automaticModel {
            candidates=AutoRoutePolicy.rank(autoKinds,payload:payload)
        } else if let combo = catalogue.combos.first(where: { "combo/\($0.id)" == requested }) {
            candidates = combo.permittedCandidates
        } else {
            candidates = [requested]
        }
        var lastError: Error?
        for candidate in candidates {
            try Task.checkCancellation()
            let permit: ProviderCooldowns.Permit
            switch await cooldowns.admit(candidate) {
            case .allowed(let value): permit = value
            case .blocked(let seconds):
                lastError = ProviderCoolingDown(retryAfter:seconds)
                continue
            }
            if requested==Self.automaticModel,let lifecycle=autoKiroLifecycles[candidate] {
                guard let check=autoKiroAllowed,await check(lifecycle) else {
                    lastError=ProviderError.invalidConfiguration("Automatic route quota not confirmed")
                    continue
                }
            }
            guard let provider = providers[candidate] else {
                throw ProviderError.invalidConfiguration("Unknown model: \(candidate)")
            }
            payload["model"] = candidate.split(separator: "/", maxSplits: 1).last.map(String.init) ?? candidate
            do {
                let stream = try await provider.streamChatCompletions(JSONSerialization.data(withJSONObject: payload))
                var iterator = stream.makeAsyncIterator()
                guard let firstChunk = try await iterator.next() else {
                    throw ProviderError.invalidResponse
                }
                await cooldowns.succeeded(candidate,permit:permit)
                return AsyncThrowingStream(bufferingPolicy:.bufferingOldest(BoundedProviderStream.capacity)) { continuation in
                    let task = Task {
                        do {
                            try BoundedProviderStream.yield(firstChunk,to:continuation)
                            while let chunk = try await iterator.next() { try BoundedProviderStream.yield(chunk,to:continuation) }
                            continuation.finish()
                        } catch {
                            continuation.finish(throwing: error)
                        }
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            } catch {
                await cooldowns.failed(candidate,error:error)
                guard Self.mayFallback(error) || (requested==Self.automaticModel && AutoRoutePolicy.preflightRejected(error)) else { throw error }
                lastError = error
            }
        }
        throw lastError ?? ProviderError.invalidConfiguration("Combo has no available models")
    }
}

private struct ManagedKiroProvider {
    let lifecycle: KiroCredentialLifecycle
    let session: URLSession

    private func provider() async throws -> KiroProvider {
        let credential = try await lifecycle.current()
        return try KiroProvider(accessToken: credential.accessToken, profileARN: credential.profileARN,
                                region: KiroCredential.runtimeRegion(profileARN: credential.profileARN), externalIdP: credential.method == .externalIdP,
                                session: session)
    }

    func chatCompletions(_ body: Data) async throws -> Data {
        try await provider().chatCompletions(body)
    }

    func streamChatCompletions(_ body: Data) async throws -> AsyncThrowingStream<Data, Error> {
        try await provider().streamChatCompletions(body)
    }
}
