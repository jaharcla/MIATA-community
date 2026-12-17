import Foundation
#if canImport(Security)
import Security
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

public final class ProviderEnrollment {
    public enum Failure: Error, Equatable {
        case unavailable, invalidEnvelope, expired, missingKey, cryptographicFailure, keychainFailure
    }

    private struct Envelope: Decodable {
        let version: Int
        let wrappedKey: String
        let nonce: String
        let ciphertext: String
        let tag: String
    }

    private struct Metadata: Codable {
        let id: String
        let expiresAt: Double
    }

    private let store: KeychainCredentialStore
    private static let lock = NSLock()
    private static let account = "active"
    public enum Purpose {
        case provider, directMCP
        fileprivate var scope:String { self == .provider ? "providerEnrollment" : "directMCPEnrollment" }
        fileprivate var label:String { self == .provider ? "provider" : "direct-mcp" }
    }
    private let purpose:Purpose
    private var scope:String { purpose.scope }
    private var aad:Data { Data(("miata-" + purpose.label + "-enrollment:v1").utf8) }
    private static let lifetime: TimeInterval = 300

    public init(store: KeychainCredentialStore, purpose:Purpose = .provider) {
        self.store = store
        self.purpose = purpose
    }

    static func decodeEnvelope(_ data: Data) throws -> (wrapped: Data, nonce: Data, ciphertext: Data, tag: Data) {
        guard !data.isEmpty, data.count <= 1_400_000,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
              Set(object.keys) == Set(["version","wrappedKey","nonce","ciphertext","tag"]),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.version == 1 else { throw Failure.invalidEnvelope }
        func base64(_ value: String, max: Int) throws -> Data {
            guard value.utf8.count <= ((max + 2) / 3) * 4,
                  let decoded = Data(base64Encoded: value),
                  decoded.count <= max, decoded.base64EncodedString() == value else { throw Failure.invalidEnvelope }
            return decoded
        }
        let wrapped = try base64(envelope.wrappedKey, max: 256)
        let nonce = try base64(envelope.nonce, max: 12)
        let ciphertext = try base64(envelope.ciphertext, max: 1_048_576)
        let tag = try base64(envelope.tag, max: 16)
        guard wrapped.count == 256, nonce.count == 12, !ciphertext.isEmpty, tag.count == 16 else {
            throw Failure.invalidEnvelope
        }
        return (wrapped, nonce, ciphertext, tag)
    }

    #if canImport(Security)
    private func tag(_ id: String) -> Data {
        Data(("miata." + purpose.label + "-enrollment.v1." + id).utf8)
    }

    private func metadata() throws -> Metadata? {
        guard let value = try store.credential(for: Self.account, scope: scope) else { return nil }
        guard let data = Data(base64Encoded: value),
              let meta = try? JSONDecoder().decode(Metadata.self, from: data),
              UUID(uuidString: meta.id) != nil, meta.expiresAt.isFinite else { throw Failure.keychainFailure }
        return meta
    }

    private func deleteKey(_ id: String) throws {
        let query: [String:Any] = [kSecClass as String:kSecClassKey,
                                   kSecAttrApplicationTag as String:tag(id),
                                   kSecAttrKeyType as String:kSecAttrKeyTypeRSA]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychainFailure }
    }

    private func privateKey(_ id: String) throws -> SecKey {
        let query: [String:Any] = [kSecClass as String:kSecClassKey,
                                   kSecAttrApplicationTag as String:tag(id),
                                   kSecAttrKeyType as String:kSecAttrKeyTypeRSA,
                                   kSecReturnRef as String:true,
                                   kSecMatchLimit as String:kSecMatchLimitOne]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let result,
              CFGetTypeID(result) == SecKeyGetTypeID() else { throw Failure.missingKey }
        return (result as! SecKey)
    }
    #endif

    public func createPublicKey() throws -> Data {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        #if canImport(Security)
        let previous = try metadata()
        let id = UUID().uuidString
        let attributes: [String:Any] = [
            kSecAttrKeyType as String:kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String:2048,
            kSecPrivateKeyAttrs as String:[
                kSecAttrIsPermanent as String:true,
                kSecAttrApplicationTag as String:tag(id),
                kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            ]
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil) else { throw Failure.keychainFailure }
        do {
            guard let pub = SecKeyCopyPublicKey(key),
                  let external = SecKeyCopyExternalRepresentation(pub, nil) else { throw Failure.cryptographicFailure }
            let meta = Metadata(id: id, expiresAt: Date().addingTimeInterval(Self.lifetime).timeIntervalSince1970)
            try store.set(JSONEncoder().encode(meta).base64EncodedString(), for: Self.account, scope: scope)
            if let previous { try? deleteKey(previous.id) }
            return external as Data
        } catch {
            try? deleteKey(id)
            throw error
        }
        #else
        throw Failure.unavailable
        #endif
    }

    public func open(_ envelope: Data) throws -> Data {
        let parts = try Self.decodeEnvelope(envelope)
        Self.lock.lock()
        defer { Self.lock.unlock() }
        #if canImport(Security)
        guard let meta = try metadata() else { throw Failure.missingKey }
        guard Date().timeIntervalSince1970 < meta.expiresAt else {
            try deleteKey(meta.id)
            try store.deleteCredential(for: Self.account, scope: scope)
            throw Failure.expired
        }
        let key = try privateKey(meta.id)
        let algorithm = SecKeyAlgorithm.rsaEncryptionOAEPSHA256
        guard SecKeyIsAlgorithmSupported(key, .decrypt, algorithm),
              let unwrapped = SecKeyCreateDecryptedData(key, algorithm, parts.wrapped as CFData, nil) else {
            throw Failure.cryptographicFailure
        }
        let keyBytes = unwrapped as Data
        guard keyBytes.count == 32 else { throw Failure.cryptographicFailure }
        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: parts.nonce),
                                            ciphertext: parts.ciphertext, tag: parts.tag)
            plaintext = try AES.GCM.open(box, using: SymmetricKey(data: keyBytes), authenticating: aad)
        } catch {
            throw Failure.cryptographicFailure
        }
        try deleteKey(meta.id)
        try store.deleteCredential(for: Self.account, scope: scope)
        return plaintext
        #else
        throw Failure.unavailable
        #endif
    }
}

