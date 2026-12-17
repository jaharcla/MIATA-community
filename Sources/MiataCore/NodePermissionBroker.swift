import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

actor NodePermissionBroker {
    enum Failure: Error { case invalid, missing, conflict, expired, forbidden, corrupt }
    enum Status: String, Codable { case pending, approved, denied, expired, revoked, consumed }

    struct Request: Codable, Equatable {
        let id: UUID
        let node: String
        let operation: String
        let fingerprint: String
        let createdAt: Date
        let expiresAt: Date
        var status: Status
    }

    struct Audit: Codable {
        let request: UUID
        let fingerprint: String
        let status: Status
        let at: Date
    }

    private struct State: Codable {
        var requests: [UUID: Request] = [:]
        var audit: [Audit] = []
    }

    private struct Binding: Codable {
        let node: String
        let operation: String
        let parameters: [String: String]
    }

    private let file: URL
    private var state: State

    init(file: URL) throws {
        self.file = file
        if FileManager.default.fileExists(atPath: file.path) {
            state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
            guard state.requests.allSatisfy({ $0.key == $0.value.id }) else { throw Failure.corrupt }
        } else {
            state = State()
        }
    }

    private func fingerprint(node: String, operation: String, parameters: [String: String]) throws -> String {
        func valid(_ value: String, limit: Int) -> Bool {
            !value.isEmpty && value.utf8.count <= limit &&
                value.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)) }
        }
        guard valid(node, limit: 64), valid(operation, limit: 128), parameters.count <= 16,
              parameters.allSatisfy({ valid($0.key, limit: 64) && $0.value.utf8.count <= 4096 }) else { throw Failure.invalid }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(Binding(node: node, operation: operation, parameters: parameters))
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private func persist(_ next: State) throws {
        try JSONEncoder().encode(next).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        state = next
    }

    private func transition(_ request: Request, to status: Status, now: Date) throws -> Request {
        var next = state
        var updated = request
        updated.status = status
        next.requests[request.id] = updated
        next.audit.append(Audit(request: request.id, fingerprint: request.fingerprint, status: status, at: now))
        try persist(next)
        return updated
    }

    func request(node: String, operation: String, parameters: [String: String], lifetime: TimeInterval = 300,
                 now: Date = Date()) throws -> Request {
        guard lifetime.isFinite, lifetime > 0, lifetime <= 300, state.requests.count < 10000 else { throw Failure.invalid }
        let digest = try fingerprint(node: node, operation: operation, parameters: parameters)
        let request = Request(id: UUID(), node: node, operation: operation, fingerprint: digest,
                              createdAt: now, expiresAt: now.addingTimeInterval(lifetime), status: .pending)
        return try transition(request, to: .pending, now: now)
    }

    func decide(id: UUID, fingerprint: String, allow: Bool, now: Date = Date()) throws -> Request {
        guard let request = state.requests[id] else { throw Failure.missing }
        guard request.fingerprint == fingerprint, request.status == .pending else { throw Failure.conflict }
        guard now < request.expiresAt else {
            _ = try transition(request, to: .expired, now: now)
            throw Failure.expired
        }
        return try transition(request, to: allow ? .approved : .denied, now: now)
    }

    func consume(id: UUID, node: String, operation: String, parameters: [String: String],
                 now: Date = Date()) throws {
        guard let request = state.requests[id] else { throw Failure.missing }
        guard request.fingerprint == (try fingerprint(node: node, operation: operation, parameters: parameters)) else {
            throw Failure.forbidden
        }
        guard request.status == .approved else { throw Failure.forbidden }
        guard now < request.expiresAt else {
            _ = try transition(request, to: .expired, now: now)
            throw Failure.expired
        }
        _ = try transition(request, to: .consumed, now: now)
    }

    func revoke(id: UUID, now: Date = Date()) throws {
        guard let request = state.requests[id] else { throw Failure.missing }
        guard request.status == .pending || request.status == .approved else { throw Failure.conflict }
        _ = try transition(request, to: .revoked, now: now)
    }

    func requests() -> [Request] {
        state.requests.values.sorted { $0.createdAt < $1.createdAt }
    }

    func audit() -> [Audit] { state.audit }
}
