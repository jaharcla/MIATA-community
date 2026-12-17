import Foundation

public struct ImportedProviderModel: Equatable {
    public let id: String
    public let name: String
}

public struct ImportedProviderMetadata: Equatable {
    public let baseURL: URL?
    public let models: [ImportedProviderModel]
}

public struct ImportedProviderAccounts: Equatable {
    public let providers: [ProviderDefinition]
    public let unsupportedOAuthProviders: [String]
}

public enum OpenCodeConfigurationImport {
    public static func providerMetadata(from data: Data, providerID: String) throws -> ImportedProviderMetadata {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let providers = root["provider"] as? [String: Any],
              let provider = providers[providerID] as? [String: Any] else {
            throw ProviderError.invalidConfiguration("OpenCode provider was not found")
        }

        let options = provider["options"] as? [String: Any]
        let baseURL = (options?["baseURL"] as? String).flatMap(URL.init(string:))
        let modelDefinitions = provider["models"] as? [String: [String: Any]] ?? [:]
        let models = modelDefinitions.keys.sorted().compactMap { id -> ImportedProviderModel? in
            guard !id.isEmpty else { return nil }
            let name = modelDefinitions[id]?["name"] as? String
            return ImportedProviderModel(id: id, name: name?.isEmpty == false ? name ?? id : id)
        }
        return ImportedProviderMetadata(baseURL: baseURL, models: models)
    }

    public static func providerAccounts(from configuration: Data, auth: Data) throws -> ImportedProviderAccounts {
        guard let root = try JSONSerialization.jsonObject(with: configuration) as? [String: Any],
              let providerRecords = root["provider"] as? [String: [String: Any]],
              let authRecords = try JSONSerialization.jsonObject(with: auth) as? [String: [String: Any]] else {
            throw ProviderError.invalidConfiguration("OpenCode configuration or auth records are invalid")
        }

        var providers: [ProviderDefinition] = []
        let oauthProviders: [String] = authRecords.compactMap { id, record in
            record["type"] as? String == "oauth" ? id : nil
        }.sorted()
        for id in providerRecords.keys.sorted() {
            guard let record = providerRecords[id],
                  let options = record["options"] as? [String: Any],
                  let rawURL = options["baseURL"] as? String,
                  let url = URL(string: rawURL),
                  let modelDefinitions = record["models"] as? [String: [String: Any]] else {
                continue
            }

            let credential: String
            if let apiKey = options["apiKey"] as? String, !apiKey.isEmpty {
                credential = apiKey
            } else if let authRecord = authRecords[id], authRecord["type"] as? String == "api",
                      let apiKey = authRecord["key"] as? String, !apiKey.isEmpty {
                credential = apiKey
            } else {
                continue
            }

            let models = modelDefinitions.keys.sorted().map { modelID in
                ProviderModel(id: modelID, name: (modelDefinitions[modelID]?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 })
            }
            guard !models.isEmpty else { continue }
            providers.append(try ProviderDefinition(id: id, name: (record["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id, baseURL: url, credential: credential, models: models))
        }
        return ImportedProviderAccounts(providers: providers, unsupportedOAuthProviders: oauthProviders)
    }
}
