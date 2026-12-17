import Foundation

/// Build-time native MCP module contract. Implementations run inside the signed MIATA app.
protocol MMCPModule {
    static var tool: [String: Any] { get }
    static func call(_ arguments: [String: Any]) async throws -> Data
}

enum MMCPError: Error { case invalidArguments }