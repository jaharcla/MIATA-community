import Foundation

public struct MemoryRecord: Codable, Identifiable, Sendable {
    public let id: UUID
    public let content: String
    public let tags: [String]
    public let createdAt: Date
    public let updatedAt: Date

    fileprivate init(id: UUID = UUID(), content: String, tags: [String], createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id
        self.content = content
        self.tags = tags
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public actor MemoryStore {
    private static let maximumFileSize = 8 * 1024 * 1024
    private static let maximumRecords = 500
    private static let maximumContentBytes = 16 * 1024
    private static let maximumTags = 20
    private static let maximumTagBytes = 128

    private let fileURL: URL

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
    }

    public func read() throws -> [MemoryRecord] {
        try load()
    }

    public func read(id: UUID) throws -> MemoryRecord? {
        try load().first { $0.id == id }
    }

    @discardableResult
    public func write(_ content: String, tags: [String] = []) throws -> MemoryRecord {
        try Self.validate(content, tags: tags)

        var records = try load()
        let record = MemoryRecord(content: content, tags: tags)
        records.append(record)
        if records.count > Self.maximumRecords {
            records.removeFirst(records.count - Self.maximumRecords)
        }
        try save(records)
        return record
    }

    @discardableResult
    public func update(id: UUID, content: String, tags: [String] = []) throws -> MemoryRecord? {
        try Self.validate(content, tags: tags)
        var records = try load()
        guard let index = records.firstIndex(where: { $0.id == id }) else { return nil }
        let existing = records[index]
        let record = MemoryRecord(id: existing.id, content: content, tags: tags,
                                  createdAt: existing.createdAt, updatedAt: Date())
        records[index] = record
        try save(records)
        return record
    }

    @discardableResult
    public func delete(id: UUID) throws -> Bool {
        var records = try load()
        guard let index = records.firstIndex(where: { $0.id == id }) else { return false }
        records.remove(at: index)
        try save(records)
        return true
    }

    public func search(_ query: String, limit: Int = 20) throws -> [MemoryRecord] {
        guard limit > 0, limit <= Self.maximumRecords,
              query.utf8.count <= Self.maximumContentBytes else {
            throw MemoryStoreError.invalidQuery
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        return try load().reversed().filter {
            $0.content.localizedCaseInsensitiveContains(needle) ||
            $0.tags.contains { $0.localizedCaseInsensitiveContains(needle) }
        }.prefix(limit).map { $0 }
    }

    /// Retrieve explicitly tagged project identities, not arbitrary personal notes.
    /// Alias matching is token-based to avoid substring collisions (e.g. StudyAI-4).
    func projectContext(for goal: String, limit: Int = 6) throws -> [MemoryRecord] {
        let words = Self.identityTokens(goal)
        guard !words.isEmpty, limit > 0 else { return [] }
        let generic: Set<String> = ["project", "entity-resolution", "identity", "workspace", "repo", "repository"]
        let matches = try load().filter { record in
            let tags = record.tags.map { $0.lowercased() }
            guard tags.contains("project"), tags.contains("entity-resolution") else { return false }
            return tags.filter { !generic.contains($0) }.contains { alias in
                let parts = Self.identityTokens(alias)
                guard !parts.isEmpty else { return false }
                return words.indices.contains { i in
                    i + parts.count <= words.count && Array(words[i..<(i + parts.count)]) == parts
                }
            }
        }
        return Array(matches.sorted { $0.updatedAt > $1.updatedAt }.prefix(min(limit, 6)))
    }

    private static func identityTokens(_ value: String) -> [String] {
        value.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_" }.map(String.init)
    }

    private func load() throws -> [MemoryRecord] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        guard data.count <= Self.maximumFileSize else { throw MemoryStoreError.invalidStore }
        let records = try JSONDecoder().decode([MemoryRecord].self, from: data)
        guard records.count <= Self.maximumRecords,
              records.allSatisfy({ Self.isValid($0) }),
              Set(records.map(\.id)).count == records.count else {
            throw MemoryStoreError.invalidStore
        }
        return records
    }

    private func save(_ records: [MemoryRecord]) throws {
        let data = try JSONEncoder().encode(records)
        guard data.count <= Self.maximumFileSize else { throw MemoryStoreError.invalidStore }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }

    private static func validate(_ content: String, tags: [String]) throws {
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              content.utf8.count <= maximumContentBytes,
              tags.count <= maximumTags,
              tags.allSatisfy({ !$0.isEmpty && $0.utf8.count <= maximumTagBytes }) else {
            throw MemoryStoreError.invalidRecord
        }
    }

    private static func isValid(_ record: MemoryRecord) -> Bool {
        !record.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        record.content.utf8.count <= maximumContentBytes &&
        record.tags.count <= maximumTags &&
        record.tags.allSatisfy { !$0.isEmpty && $0.utf8.count <= maximumTagBytes }
    }

    private static func defaultFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("MIATA", isDirectory: true).appendingPathComponent("memory.json")
    }
}

public enum MemoryStoreError: Error {
    case invalidRecord
    case invalidQuery
    case invalidStore
}
