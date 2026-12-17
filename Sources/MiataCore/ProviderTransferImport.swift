import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import MiataProvider
import _CryptoExtras

public struct ProviderTransferImport: Equatable {
    public let providers: [ProviderDefinition]
    public let kiroAccounts: [String: KiroCredential]
    public let copilotIDs: Set<String>
    public let pendingDiscovery: [DiscoveryAccount]
    public let unsupportedProviderCounts: [String: Int]
    public let unsupportedConnectionCount: Int
    public let unsupportedReasonCounts: [UnsupportedReason: Int]

    public enum UnsupportedReason: String, CaseIterable, Equatable, Hashable {
        case invalidIdentity
        case missingNode
        case unsupportedAPIType
        case unsupportedAuthentication
        case missingCredential
        case missingModel
        case invalidBaseURL
        case unsupportedHeaders
        case invalidProvider
        case duplicateProviderIdentity
        case unsupportedProviderType
        case unsupportedAccountType
        case operatorDisabled
        case freeModelUnverified
        case customEndpointRequiresReview
    }

    public struct DiscoveryAccount: Equatable, Codable {
        public let id: String
        public let providerID: String
        public let sourceProviderID: String
        public let name: String
        public let baseURL: URL
        public let credential: String
        public let freeOnly: Bool
        public let modelHint: String?
    }

    public init(providers: [ProviderDefinition], unsupportedConnectionCount: Int, kiroAccounts: [String: KiroCredential] = [:], copilotIDs: Set<String> = [],
                unsupportedReasonCounts: [UnsupportedReason: Int] = [:], pendingDiscovery: [DiscoveryAccount] = [], unsupportedProviderCounts: [String: Int] = [:]) {
        self.providers = providers
        self.kiroAccounts = kiroAccounts
        self.copilotIDs = copilotIDs
        self.pendingDiscovery = pendingDiscovery
        self.unsupportedProviderCounts = unsupportedProviderCounts
        self.unsupportedConnectionCount = unsupportedConnectionCount
        self.unsupportedReasonCounts = unsupportedReasonCounts
    }

    public static func decode(_ data: Data, passphrase: String) throws -> Self {
        guard data.count <= 24 * 1024 * 1024, passphrase.utf16.count >= 12, passphrase.utf16.count <= 1024 else {
            throw StageError.envelope
        }
        let bundle: Bundle
        do {
            bundle = try JSONDecoder().decode(Bundle.self, from: data)
        } catch {
            throw StageError.envelope
        }
        guard bundle.format == "omniroute-provider-transfer", bundle.version == 1,
              bundle.sealed.alg == "aes-256-gcm", bundle.sealed.kdf == "scrypt",
              (16384...65536).contains(bundle.sealed.n), bundle.sealed.n & (bundle.sealed.n - 1) == 0,
              bundle.sealed.r == 8, bundle.sealed.p == 1 else {
            throw StageError.envelope
        }
        let saltValue = strictBase64(bundle.sealed.salt)
        let ivValue = strictBase64(bundle.sealed.iv)
        let tagValue = strictBase64(bundle.sealed.tag)
        let ciphertextValue = strictBase64(bundle.sealed.data)
        guard let salt = saltValue, salt.count == 16,
              let iv = ivValue, iv.count == 12,
              let tag = tagValue, tag.count == 16,
              let ciphertext = ciphertextValue, (1...20 * 1024 * 1024).contains(ciphertext.count) else {
            throw StageError.envelope
        }
        let plaintext: Data
        do {
            let key = try ProviderConfigurationImport.deriveMigrationKey(password: passphrase, salt: salt,
                                                                          n: bundle.sealed.n)
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: ciphertext, tag: tag)
            plaintext = try AES.GCM.open(box, using: SymmetricKey(data: Data(key)),
                                         authenticating: Data("omniroute-provider-transfer:v1".utf8))
        } catch {
            throw StageError.authentication
        }
        return try decodePayload(plaintext)
    }

    public static func decodePayload(_ plaintext: Data) throws -> Self {
        guard plaintext.count <= 20 * 1024 * 1024,
              let payload = try? JSONSerialization.jsonObject(with: plaintext) as? [String: Any],
              let connections = payload["providerConnections"] as? [[String: Any]], connections.count <= 1000,
              let nodes = payload["providerNodes"] as? [[String: Any]], nodes.count <= 1000 else {
            throw StageError.schema
        }
        var nodeMap: [String: [String: Any]] = [:]
        for node in nodes {
            guard let id = node["sourceId"] as? String, !id.isEmpty else { continue }
            nodeMap[id] = node
        }
        var providers: [ProviderDefinition] = []
        var kiroAccounts: [String: KiroCredential] = [:]
        var copilotIDs: Set<String> = []
        var reasonCounts: [UnsupportedReason: Int] = [:]
        var providerIDs = Set<String>()
        var pendingDiscovery: [DiscoveryAccount] = []
        var unsupportedProviderCounts: [String: Int] = [:]
        for connection in connections {
            func unsupported(_ reason: UnsupportedReason) {
                reasonCounts[reason, default: 0] += 1
                let provider = (connection["provider"] as? String).flatMap { Self.validIdentifier($0) ? $0 : nil } ?? "unknown"
                unsupportedProviderCounts[provider + ": " + reason.rawValue, default: 0] += 1
            }
            guard let sourceID = connection["sourceId"] as? String, Self.validIdentifier(sourceID) else {
                unsupported(.invalidIdentity)
                continue
            }
            guard let nodeID = connection["provider"] as? String else {
                unsupported(.invalidIdentity)
                continue
            }
            let metadata = connection["providerSpecificData"] as? [String: Any] ?? [:]
            if connection["isActive"] as? Bool == false || (metadata["operatorDisabledAt"].map { !($0 is NSNull) } ?? false) {
                unsupported(.operatorDisabled)
                continue
            }
            let freeOnly = metadata["importFreeModelsOnly"] as? Bool == true
            if nodeID == "github" {
                let id = "imported-\(sourceID)"
                guard connection["authType"] as? String == "oauth",
                      let token = connection["accessToken"] as? String, !token.isEmpty,
                      providerIDs.insert(id).inserted,
                      let url = URL(string: "https://api.githubcopilot.com"),
                      let definition = try? ProviderDefinition(id: id, name: (connection["name"] as? String) ?? "GitHub Copilot",
                          baseURL: url, credential: token, models: [ProviderModel(id: "auto")]) else {
                    unsupported(.unsupportedAuthentication)
                    continue
                }
                providers.append(definition)
                copilotIDs.insert(id)
                continue
            }
            if nodeID == "kiro" {
                guard connection["authType"] as? String == "oauth",
                      let account = Self.kiroCredential(connection: connection, metadata: metadata),
                      let model = ((connection["defaultModel"] as? String) ?? (metadata["connectionTestModel"] as? String)).flatMap({ Self.validModelID($0) ? $0 : nil }) else {
                    unsupported(.unsupportedAuthentication)
                    continue
                }
                let id = "imported-\(sourceID)"
                guard providerIDs.insert(id).inserted,
                      let url = URL(string: "https://codewhisperer.us-east-1.amazonaws.com"),
                      let definition = try? ProviderDefinition(id: id, name: (connection["name"] as? String) ?? "Kiro",
                          baseURL: url, credential: account.accessToken, models: [ProviderModel(id: model)]) else {
                    unsupported(.invalidProvider)
                    continue
                }
                providers.append(definition)
                kiroAccounts[id] = account
                continue
            }
            if nodeID == "codex" {
                unsupported(.unsupportedProviderType)
                continue
            }
            let node: [String: Any]
            if let customNode = nodeMap[nodeID], nodeID.hasPrefix("openai-compatible-"), customNode["type"] as? String == "openai-compatible" {
                node = customNode
            } else if nodeID == "cloudflare-ai" {
                guard let account = metadata["accountId"] as? String,
                      let url = Self.cloudflareBaseURL(accountID: account) else {
                    unsupported(.invalidBaseURL)
                    continue
                }
                node = ["baseUrl": url.absoluteString, "name": "Cloudflare Workers AI", "apiType": "chat"]
            } else if let url = Self.builtInBearerBaseURLs[nodeID] {
                node = ["baseUrl": url, "name": nodeID, "apiType": "chat"]
            } else {
                unsupported(nodeMap[nodeID] == nil ? .missingNode : .unsupportedProviderType)
                continue
            }
            if let apiType = node["apiType"] as? String, !["chat", "openai"].contains(apiType.lowercased()) {
                unsupported(.unsupportedAPIType)
                continue
            }
            guard connection["authType"] as? String == "apikey" else {
                unsupported(.unsupportedAuthentication)
                continue
            }
            if (connection["providerType"] as? String).map({ $0 != "apikey" }) == true ||
               (connection["type"] as? String).map({ $0 != "apikey" }) == true {
                unsupported(.unsupportedAccountType)
                continue
            }
            guard let apiKey = connection["apiKey"] as? String, !apiKey.isEmpty else {
                unsupported(.missingCredential)
                continue
            }
            let defaultModel = (connection["defaultModel"] as? String).flatMap { Self.validModelID($0) ? $0 : nil }
            let hint = defaultModel ?? (metadata["connectionTestModel"] as? String).flatMap { Self.validModelID($0) ? $0 : nil }
            let model = defaultModel.flatMap {
                if freeOnly && !Self.isExplicitFreeModel($0, provider: nodeID) { return nil as String? }
                if nodeID.hasPrefix("opencode-") { return nil as String? }
                return $0
            }
            guard let rawURL = node["baseUrl"] as? String, let baseURL = URL(string: rawURL),
                  let scheme = baseURL.scheme?.lowercased(), ["http", "https"].contains(scheme), baseURL.host != nil else {
                unsupported(.invalidBaseURL)
                continue
            }
            guard Self.supportedHeaders(node["customHeaders"] as? [String: String] ?? [:], apiKey: apiKey) else {
                unsupported(.unsupportedHeaders)
                continue
            }
            let name = (connection["name"] as? String) ?? (connection["displayName"] as? String) ?? (node["name"] as? String) ?? "Imported provider"
            let providerID = "imported-\(sourceID)"
            guard providerIDs.insert(providerID).inserted else {
                unsupported(.duplicateProviderIdentity)
                continue
            }
            guard let model else {
                // Only allow catalogue discovery for reviewed HTTPS endpoints; never choose a paid default.
                guard let catalogProvider = Self.catalogueProvider(nodeID: nodeID, baseURL: baseURL) else {
                    providerIDs.remove(providerID)
                    unsupported(.customEndpointRequiresReview)
                    continue
                }
                pendingDiscovery.append(DiscoveryAccount(id: providerID, providerID: catalogProvider, sourceProviderID: nodeID, name: name, baseURL: baseURL, credential: apiKey, freeOnly: freeOnly, modelHint: hint))
                unsupported(freeOnly ? .freeModelUnverified : .missingModel)
                continue
            }
            guard let provider = try? ProviderDefinition(id: providerID, name: name, baseURL: baseURL,
                                                         credential: apiKey, authentication: .bearer,
                                                         models: [ProviderModel(id: model)]) else {
                providerIDs.remove(providerID)
                unsupported(.invalidProvider)
                continue
            }
            providers.append(provider)
        }
        let result = Self(providers: providers, unsupportedConnectionCount: connections.count - providers.count, kiroAccounts: kiroAccounts, copilotIDs: copilotIDs,
                          unsupportedReasonCounts: reasonCounts, pendingDiscovery: pendingDiscovery, unsupportedProviderCounts: unsupportedProviderCounts)
        return result
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    // Read-only catalogue discovery. No inference, model selection, or quota spending.
    public func discoverMissingModels() async -> Self {
        guard !pendingDiscovery.isEmpty else { return self }
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var resolved = providers
        var remaining = pendingDiscovery
        var reasons = unsupportedReasonCounts
        var details = unsupportedProviderCounts
        for account in pendingDiscovery.prefix(32) {
            if Task.isCancelled { break }
            guard let catalogueURL = Self.catalogueURL(provider: account.providerID, baseURL: account.baseURL) else { continue }
            var request = URLRequest(url: catalogueURL)
            request.timeoutInterval = 6
            request.setValue("Bearer \(account.credential)", forHTTPHeaderField: "Authorization")
            request.setValue("MIATA-provider-diagnostic", forHTTPHeaderField: "User-Agent")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            do {
                let (data, raw) = try await session.data(for: request)
                guard let http = raw as? HTTPURLResponse, http.statusCode == 200, data.count <= 2_097_152,
                      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rows = json["data"] as? [[String: Any]] else { continue }
                var seen = Set<String>()
                let models = rows.prefix(512).compactMap { row -> ProviderModel? in
                    guard let id = row["id"] as? String, !id.isEmpty, id.utf8.count <= 512,
                          !id.contains(where: { $0.isWhitespace || $0.isNewline }), seen.insert(id).inserted else { return nil }
                    if let type = row["type"] as? String, type != "chat" { return nil }
                    guard !account.freeOnly || Self.isExplicitFreeModel(id, provider: account.providerID) else { return nil }
                    if account.providerID.hasPrefix("opencode-") {
                        guard Self.openCodeChatModel(id, provider: account.providerID),
                              row["recommended_api"] as? String == "chat-completions",
                              Self.zeroOpenCodePrice(row) else { return nil }
                    }
                    return ProviderModel(id: id)
                }
                guard !models.isEmpty, let definition = try? ProviderDefinition(id: account.id, name: account.name, baseURL: account.baseURL, credential: account.credential, models: models) else { continue }
                resolved.append(definition)
                remaining.removeAll { $0.id == account.id }
                let reason: UnsupportedReason = account.freeOnly ? .freeModelUnverified : .missingModel
                reasons[reason, default: 0] -= 1
                details[account.sourceProviderID + ": " + reason.rawValue, default: 0] -= 1
            } catch { continue }
        }
        return Self(providers: resolved, unsupportedConnectionCount: unsupportedConnectionCount - (resolved.count - providers.count), kiroAccounts: kiroAccounts, copilotIDs: copilotIDs, unsupportedReasonCounts: reasons.filter { $0.value > 0 }, pendingDiscovery: remaining, unsupportedProviderCounts: details.filter { $0.value > 0 })
    }

    // Explicit OpenAI-chat bearer endpoints verified against OmniRoute provider registry.
    // No endpoint inference from an account ID or credential; OAuth remains adapter-specific.
    private static let builtInBearerBaseURLs: [String: String] = [
        "opencode-zen": "https://opencode.ai/zen/v1",
        "opencode-go": "https://opencode.ai/zen/go/v1",
        "groq": "https://api.groq.com/openai/v1",
        "cerebras": "https://api.cerebras.ai/v1",
        "openrouter": "https://openrouter.ai/api/v1",
        "mistral": "https://api.mistral.ai/v1",
        "together": "https://api.together.xyz/v1",
        "agnes": "https://apihub.agnes-ai.com/v1",
        "aion": "https://api.aionlabs.ai/v1",
        "anyapi": "https://api.anyapi.ai/v1",
        "freeaiapikey": "https://api.freeaiapikey.com/v1",
        "freemodel-dev": "https://api.freemodel.dev/v1",
        "nvidia": "https://integrate.api.nvidia.com/v1",
        "vercel-ai-gateway": "https://ai-gateway.vercel.sh/v1",
        "cohere": "https://api.cohere.com/compatibility/v1",
        "gemini": "https://generativelanguage.googleapis.com/v1beta/openai",
        "kilo-gateway": "https://api.kilo.ai/api/gateway"
    ]

    static func kiroCredential(connection: [String: Any], metadata: [String: Any]) -> KiroCredential? {
        guard let access = connection["accessToken"] as? String, !access.isEmpty,
              let refresh = connection["refreshToken"] as? String, !refresh.isEmpty,
              let method = metadata["authMethod"] as? String else { return nil }
        let kind: KiroCredential.Method
        switch method {
        case "builder-id", "idc": kind = .awsOIDC
        case "social": kind = .social
        case "imported": kind = .imported
        case "external_idp": kind = .externalIdP
        default: return nil
        }
        let raw = connection["expiresAt"]
        let expiry: Date?
        if let number = raw as? NSNumber {
            let seconds = number.doubleValue
            expiry = Date(timeIntervalSince1970: seconds > 1e12 ? seconds / 1000 : seconds)
        } else if let string = raw as? String {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            expiry = ISO8601DateFormatter().date(from: string) ?? fractional.date(from: string) ?? Double(string).map { Date(timeIntervalSince1970: $0 > 1e12 ? $0 / 1000 : $0) }
        } else { expiry = nil }
        guard let expiry, expiry.timeIntervalSince1970.isFinite else { return nil }
        let result = KiroCredential(method: kind, accessToken: access, refreshToken: refresh, expiresAt: expiry,
            region: metadata["region"] as? String, clientID: metadata["clientId"] as? String,
            clientSecret: metadata["clientSecret"] as? String,
            profileARN: KiroCredential.importProfile(stored: metadata["profileArn"] as? String, authMethod: method, loginProvider: metadata["provider"] as? String),
            tokenEndpoint: metadata["tokenEndpoint"] as? String, scopes: metadata["scopes"] as? [String])
        guard (try? KiroCredentialLifecycle.refreshRequest(for: result)) != nil else { return nil }
        return result
    }

    static func zeroOpenCodePrice(_ row: [String: Any]) -> Bool {
        guard let cost = row["cost"] as? [String: Any], let text = cost["text"] as? [String: Any],
              let input = text["input"] as? [String: Any], let output = text["output"] as? [String: Any],
              let i = input["price"] as? NSNumber, let o = output["price"] as? NSNumber else { return false }
        return i.doubleValue == 0 && o.doubleValue == 0
    }

    static func openCodeChatModel(_ id: String, provider: String) -> Bool {
        let zen: Set<String> = ["big-pickle", "gpt-5.4", "gpt-5.4-mini", "gpt-5.4-nano", "gpt-5.1"]
        let go: Set<String> = ["glm-5.2", "glm-5.1", "glm-5", "kimi-k2.6", "kimi-k2.5", "kimi-k3.1-pro", "mimo-v2.5", "mimo-v2.5-pro"]
        return provider == "opencode-zen" ? zen.contains(id) : provider == "opencode-go" && go.contains(id)
    }

    static func validModelID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 512 && !id.contains(where: { $0.isWhitespace || $0.isNewline })
    }

    // Conservative: a free-only account must never silently acquire an ordinary paid model.
    // Provider-specific zero-price/quota adapters can extend this rule with verified evidence.
    static func isExplicitFreeModel(_ id: String, provider: String) -> Bool {
        if provider == "openrouter" { return id.hasSuffix(":free") || id == "openrouter/free" }
        if provider == "kilo-gateway" { return id.hasSuffix(":free") || id == "kilo-auto/free" }
        return false
    }

    static func cloudflareBaseURL(accountID: String) -> URL? {
        guard accountID.range(of: "^[0-9a-fA-F]{32}$", options: .regularExpression) != nil else { return nil }
        return URL(string: "https://api.cloudflare.com/client/v4/accounts/\(accountID)/ai/v1")
    }

    static func catalogueURL(provider: String, baseURL: URL) -> URL? {
        if provider == "cloudflare-ai" {
            let components = baseURL.pathComponents
            guard components.count == 7, components[1...3].elementsEqual(["client", "v4", "accounts"]),
                  cloudflareBaseURL(accountID: components[4]) == baseURL else { return nil }
            var url = URLComponents(url: baseURL.deletingLastPathComponent().appendingPathComponent("models").appendingPathComponent("search"), resolvingAgainstBaseURL: false)
            url?.queryItems = [URLQueryItem(name: "task", value: "Text Generation"), URLQueryItem(name: "format", value: "openrouter"), URLQueryItem(name: "per_page", value: "100")]
            return url?.url
        }
        if provider == "opencode-go", baseURL.absoluteString == builtInBearerBaseURLs[provider] {
            return URL(string: "https://opencode.ai/zen/v1/models")
        }
        guard builtInBearerBaseURLs[provider] == baseURL.absoluteString else { return nil }
        return baseURL.appendingPathComponent("models")
    }

    static func catalogueProvider(nodeID: String, baseURL: URL) -> String? {
        if catalogueURL(provider: nodeID, baseURL: baseURL) != nil { return nodeID }
        if nodeID.hasPrefix("openai-compatible-"), baseURL.absoluteString == builtInBearerBaseURLs["openrouter"] { return "openrouter" }
        return nil
    }

    private static func strictBase64(_ value: String) -> Data? {
        guard let data = Data(base64Encoded: value), data.base64EncodedString() == value else { return nil }
        return data
    }

    private static func supportedHeaders(_ headers: [String: String], apiKey: String) -> Bool {
        headers.allSatisfy { key, value in
            key.caseInsensitiveCompare("Authorization") == .orderedSame &&
                (value == "Bearer ${apiKey}" || value == "Bearer \(apiKey)")
        }
    }

    private static func validIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 200 && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0)
        }
    }

    public enum ImportError: Error {
        case invalidTransfer
        case unsupportedTransfer
    }

    public enum StageError: Error, Equatable {
        case envelope
        case authentication
        case schema
        case providerValidation([UnsupportedReason: Int])
    }

    private struct Bundle: Decodable {
        let format: String
        let version: Int
        let sealed: Sealed
    }

    private struct Sealed: Decodable {
        let alg: String
        let kdf: String
        let n: Int
        let r: Int
        let p: Int
        let salt: String
        let iv: String
        let tag: String
        let data: String
    }
}
