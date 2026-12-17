import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import CZlib
import _CryptoExtras

public struct OmniRouteMigrationArchive: Equatable {
    public let exportedAt: String?
    public let providerTransfer: Data
    public let mcpConfigs: Data

    public static func decode(_ data: Data, passphrase: String) throws -> Self {
        try ProviderConfigurationImport.decodeMigrationArchive(data, passphrase: passphrase)
    }
}

public struct ProviderConfigurationImport: Codable, Equatable {
    public let baseURL: URL
    public let apiKey: String
    public let model: String

    public init(baseURL: URL, apiKey: String, model: String) throws {
        guard let scheme = baseURL.scheme?.lowercased(), ["http", "https"].contains(scheme), baseURL.host != nil,
              !apiKey.isEmpty, !model.isEmpty else {
            throw ImportError.invalidConfiguration
        }
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
    }

    public enum ImportError: Error {
        case invalidConfiguration
        case invalidEncryptionKey
        case invalidEncryptedFile
        case invalidMigrationArchive
    }

    public enum MigrationArchiveError: Error, Equatable {
        case envelope
        case outerAuthentication
        case decompression
        case schema
        case scrypt
        case aesGCM
    }

    public static func decode(_ data: Data) throws -> Self {
        do {
            let value = try JSONDecoder().decode(Self.self, from: data)
            return try Self(baseURL: value.baseURL, apiKey: value.apiKey, model: value.model)
        } catch {
            throw ImportError.invalidConfiguration
        }
    }

    static func deriveMigrationKey(password: String, salt: Data, n: Int) throws -> Data {
        guard (16384...65536).contains(n), n & (n - 1) == 0, !salt.isEmpty else {
            throw MigrationArchiveError.scrypt
        }
        let key = try KDF.Scrypt.deriveKey(from: Data(password.precomposedStringWithCanonicalMapping.utf8),
                                           salt: salt, outputByteCount: 32, rounds: n,
                                           blockSize: 8, parallelism: 1)
        return key.withUnsafeBytes { Data($0) }
    }

    public static func selfTestMigrationArchive() throws {
        let salt = Data([0x10,0x11,0x12,0x13,0x14,0x15,0x16,0x17,0x18,0x19,0x1a,0x1b,0x1c,0x1d,0x1e,0x1f])
        let passphrase = "MIATA synthetic KAT passphrase"
        let key: [UInt8]
        do {
            key = Array(try deriveMigrationKey(password: passphrase, salt: salt, n: 32768))
        } catch {
            throw MigrationArchiveError.scrypt
        }
        guard Data(key) == Data([0x94,0x36,0xc6,0x48,0x80,0xf6,0x01,0x4b,0xc8,0xf1,0x57,0xe6,0xc1,0xbc,0xfb,0x41,0x22,0x78,0x0a,0xd6,0x1f,0x04,0x04,0xe0,0x2b,0xb3,0xab,0xc6,0x6a,0xb1,0x89,0x26]) else { throw MigrationArchiveError.scrypt }
        let iv = Data([0x20,0x21,0x22,0x23,0x24,0x25,0x26,0x27,0x28,0x29,0x2a,0x2b])
        guard let ciphertext = Data(base64Encoded: "d/Fe3ZL9kmqsohl9Jokl4imdUx8wnmPlWC0GHzR3l74epJ6cASSkNHy6bJ4lUsd5rT+FPzK7C1EvXUTsQDiikVc5zlAOaCBD1T3IxZDWLVXTJ40V1rioJb6Qg4VPjMsbDeE5zWW6vmcUJJRthTGviEDoxUQH6o4YK1ugwL27fkOLuo5cogOOjosJGwHcN6OuZcw/YO7MAG3O1xbpYxA8tJ6ESi+xKXUBMqL0Tp7Ejj5gMQEZEKVC7o40TkBnAXyeAZkO8ZsvLXkgMFig7PRvu/Nl+Llc6sty8po6Kcru+1zNW8SzX2gY2ZiH6sHEa1di8MLa0HmgIBpdyiY0elXT7TsaR3079pRgcsOy3ni0gKe/09Ng6ajR1l5C1rE+dgHvn23U02rRvNbX2Lk45WnjnMaXwJe9jizlMm7t5K4YX44qoEU9HdaOvl3MmWhZGXaeMpUQBC47amrEcnAYaMIkk0/8WibrG3KDwxSuXmabAfEFiXSfuL3CvPhg0uDAYIYESxcvpFc7uGz/esKoDQpovAEvYacYVChdsdqAL1xpS9Zv6q9HHoU0Bq+Sxwz3LKLoYy9hzYIbestvQnDmduGS2qI7Ro7AfCNh9AYjmaBZrYl2mtHSev3gG6EVg2A7QSHuN4ogUyPWjiZGY0W+qyxcNKzEV8mu+vr2wYRZS4I/NHSTg2XTBKlcq4/nOmuv6TQdZYUiAVqTQ3jFvhmB/QX2wi+DdaaZksAtgl59MwQv6xEZ9YQMjjRC0k6jDti7y+wjgTdON/QWLLdtfeZih9okbrF3yfCrbPE0qNKbKo92ccqkQsoObm5NMu2K4HA+YbqgY/KGmEhE4+BoBiz4hX/eBWTXFEq0YsRjtmkepS9EOP12c/cPH4jqWCH7eyplWxwU5t/DyixSsmMGVZYk60ln7iM4727OCPMeJWHU/WaNkPtpziHeScUnOS8VwbdTFcC0CM4sPtuoahOXdHFH6eolhzBEwNUeyCy5gGWK2JJnOIVKGcjx6fzd/iXCfB8="), let tag = Data(base64Encoded: "tGXpSab9AHBZ7RqYqQAyPQ==") else { throw MigrationArchiveError.aesGCM }
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: ciphertext, tag: tag)
        do {
            _ = try AES.GCM.open(box, using: SymmetricKey(data: Data(key)), authenticating: Data("omniroute-msi-migration:v1".utf8))
        } catch {
            throw MigrationArchiveError.aesGCM
        }
        let archive = try JSONSerialization.data(withJSONObject: ["format":"omniroute-msi-migration", "version":1, "alg":"aes-256-gcm", "kdf":"scrypt", "n":32768, "r":8, "p":1, "compression":"gzip", "salt":salt.base64EncodedString(), "iv":iv.base64EncodedString(), "tag":tag.base64EncodedString(), "data":ciphertext.base64EncodedString()])
        let decoded = try decodeMigrationArchive(archive, passphrase: passphrase)
        guard decoded.exportedAt == "synthetic-kat", decoded.mcpConfigs == Data("[]".utf8) else { throw MigrationArchiveError.schema }
        let transfer = try ProviderTransferImport.decode(decoded.providerTransfer, passphrase: passphrase)
        guard transfer.providers.map(\.id) == ["imported-kat-account"], transfer.providers.first?.credential == "synthetic-fixture-key" else { throw MigrationArchiveError.schema }
    }

    public static func decodeMigrationArchive(_ data: Data, passphrase: String) throws -> OmniRouteMigrationArchive {
        guard data.count <= 28 * 1024 * 1024, passphrase.utf16.count >= 12, passphrase.utf16.count <= 1024 else {
            throw MigrationArchiveError.envelope
        }
        let envelope: MigrationEnvelope
        do {
            envelope = try JSONDecoder().decode(MigrationEnvelope.self, from: data)
        } catch {
            throw MigrationArchiveError.envelope
        }
        guard envelope.format == "omniroute-msi-migration", envelope.version == 1,
              envelope.alg == "aes-256-gcm", envelope.kdf == "scrypt",
              (16384...65536).contains(envelope.n), envelope.n & (envelope.n - 1) == 0,
              envelope.r == 8, envelope.p == 1, envelope.compression == "gzip" else {
            throw MigrationArchiveError.envelope
        }
        let saltValue = strictBase64(envelope.salt)
        let ivValue = strictBase64(envelope.iv)
        let tagValue = strictBase64(envelope.tag)
        let ciphertextValue = strictBase64(envelope.data)
        guard let salt = saltValue, salt.count == 16,
              let iv = ivValue, iv.count == 12,
              let tag = tagValue, tag.count == 16,
              let ciphertext = ciphertextValue, (1...20 * 1024 * 1024).contains(ciphertext.count) else {
            throw MigrationArchiveError.envelope
        }
        let keyBytes: [UInt8]
        do {
            keyBytes = Array(try deriveMigrationKey(password: passphrase, salt: salt, n: envelope.n))
        } catch {
            throw MigrationArchiveError.scrypt
        }
        let compressed: Data
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: ciphertext, tag: tag)
            compressed = try AES.GCM.open(box, using: SymmetricKey(data: Data(keyBytes)),
                                          authenticating: Data("omniroute-msi-migration:v1".utf8))
        } catch {
            throw MigrationArchiveError.aesGCM
        }
        let payloadData: Data
        do {
            payloadData = try gunzip(compressed, maximumSize: 32 * 1024 * 1024)
        } catch {
            throw MigrationArchiveError.decompression
        }
        guard let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              payload["format"] as? String == "omniroute-msi-migration",
              payload["version"] as? Int == 1,
              let transfer = payload["providerTransfer"] as? [String: Any],
              let configs = payload["mcpConfigs"] as? [[String: Any]],
              configs.count <= 3,
              configs.allSatisfy({ $0["client"] is String && $0["servers"] is [String: Any] }),
              let transferData = try? JSONSerialization.data(withJSONObject: transfer, options: [.sortedKeys]),
              let configsData = try? JSONSerialization.data(withJSONObject: configs, options: [.sortedKeys]) else {
            throw MigrationArchiveError.schema
        }
        return OmniRouteMigrationArchive(exportedAt: payload["exportedAt"] as? String,
                                         providerTransfer: transferData, mcpConfigs: configsData)
    }

    private static func strictBase64(_ value: String) -> Data? {
        guard let data = Data(base64Encoded: value, options: []), data.base64EncodedString() == value else { return nil }
        return data
    }

    private static func gunzip(_ data: Data, maximumSize: Int) throws -> Data {
        var stream = z_stream()
             guard inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw MigrationArchiveError.decompression
        }
        defer { inflateEnd(&stream) }
        var output = Data()
        let chunkSize = 64 * 1024
        let status: Int32 = try data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)
            var result: Int32 = Z_OK
            repeat {
                var chunk = [UInt8](repeating: 0, count: chunkSize)
                let count = try chunk.withUnsafeMutableBufferPointer { buffer -> Int in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)
                    result = inflate(&stream, Z_NO_FLUSH)
                    guard result == Z_OK || result == Z_STREAM_END else { throw MigrationArchiveError.decompression }
                    return buffer.count - Int(stream.avail_out)
                }
                guard output.count <= maximumSize - count else { throw MigrationArchiveError.decompression }
                output.append(contentsOf: chunk.prefix(count))
            } while result != Z_STREAM_END
            return result
        }
        guard status == Z_STREAM_END, stream.avail_in == 0 else { throw MigrationArchiveError.decompression }
        return output
    }

    private struct MigrationEnvelope: Decodable {
        let format: String
        let version: Int
        let alg: String
        let kdf: String
        let n: Int
        let r: Int
        let p: Int
        let compression: String
        let salt: String
        let iv: String
        let tag: String
        let data: String
    }


    public func encryptedTransferFile(key: Data, directory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        guard key.count == 32 else { throw ImportError.invalidEncryptionKey }
        let sealed = try AES.GCM.seal(JSONEncoder().encode(self), using: SymmetricKey(data: key))
        guard let combined = sealed.combined else { throw ImportError.invalidEncryptedFile }
        let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("miata-config")
        do {
            try combined.write(to: url, options: .atomic)
            #if os(iOS) || os(tvOS) || os(watchOS)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            #endif
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw ImportError.invalidEncryptedFile
        }
    }

    public static func decryptTransferFile(at url: URL, key: Data) throws -> Self {
        guard key.count == 32 else { throw ImportError.invalidEncryptionKey }
        do {
            let box = try AES.GCM.SealedBox(combined: Data(contentsOf: url))
            return try decode(AES.GCM.open(box, using: SymmetricKey(data: key)))
        } catch let error as ImportError {
            throw error
        } catch {
            throw ImportError.invalidEncryptedFile
        }
    }
}
