import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Inference-only application credentials. Persist only token digests, never bearer values.
struct ApplicationInferenceTokens: Codable {
    struct Record: Codable, Equatable {
        let id: UUID
        let application: String
        let digest: Data
        let expiresAt: Date
    }
    struct Issued {
        let id: UUID
        let token: String
        let expiresAt: Date
    }
    enum Failure: Error { case invalid, capacity, unknown }
    private(set) var records: [Record] = []
    static let prefix = "miata_app_"
    static let maximumLifetime: TimeInterval = 86400 * 30
    static let maximumRecords = 256

    mutating func issue(application: String, lifetime: TimeInterval, now: Date = Date()) throws -> Issued {
        guard !application.isEmpty, application.utf8.count <= 128,
              application.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              lifetime.isFinite, lifetime > 0, lifetime <= Self.maximumLifetime else { throw Failure.invalid }
        records.removeAll { $0.expiresAt <= now }
        guard records.count < Self.maximumRecords else { throw Failure.capacity }
        var rng = SystemRandomNumberGenerator()
        let random = Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &rng) })
        let token = Self.prefix + random.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let id = UUID()
        let expiry = now.addingTimeInterval(lifetime)
        records.append(Record(id: id, application: application, digest: Self.digest(token), expiresAt: expiry))
        return Issued(id: id, token: token, expiresAt: expiry)
    }

    func authenticate(_ token: String, now: Date = Date()) -> Record? {
        guard token.hasPrefix(Self.prefix), token.utf8.count == Self.prefix.utf8.count + 43 else { return nil } // gitleaks:allow
        let supplied = Self.digest(token)
        return records.first { record in
            record.expiresAt > now && Self.equal(record.digest, supplied)
        }
    }

    mutating func revoke(id: UUID) throws {
        guard let index = records.firstIndex(where: { $0.id == id }) else { throw Failure.unknown }
        records.remove(at: index)
    }

    private static func digest(_ token: String) -> Data {
        Data(SHA256.hash(data: Data(token.utf8)))
    }

    private static func equal(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for (left, right) in zip(a, b) { difference |= left ^ right }
        return difference == 0
    }
}