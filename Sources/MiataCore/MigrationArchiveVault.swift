import Foundation

/// Keeps the original encrypted migration archive for retries. Never stores the passphrase or plaintext.
public struct MigrationArchiveVault {
    public let archiveURL: URL
    public init(directory: URL) { archiveURL = directory.appendingPathComponent("validated-migration.json") }
    public var available: Bool { FileManager.default.fileExists(atPath: archiveURL.path) }
    public func saveValidatedEnvelope(_ encrypted: Data) throws {
        guard !encrypted.isEmpty, encrypted.count <= 32 * 1024 * 1024 else { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: archiveURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try encrypted.write(to: archiveURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try encrypted.write(to: archiveURL, options: .atomic)
        #endif
        var url = archiveURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        #if os(iOS)
        try url.setResourceValues(values)
        #endif
    }
}