import Foundation
import CSQLite

/// A small actor-confined SQLite journal for operational metrics, not credentials.
final class UsageSQLiteStore {
    enum Failure: Error { case database, invalidLegacy, unsupportedSchema }
    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1,to:sqlite3_destructor_type.self)
    static let retention = 300

    init(url:URL, legacy:URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication],ofItemAtPath:directory.path)
        #endif
        guard sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            db = nil
            throw Failure.database
        }
        do {
            sqlite3_busy_timeout(db,2000)
            try exec("PRAGMA journal_mode=WAL;")
            try exec("PRAGMA synchronous=FULL;")
            try exec("PRAGMA wal_autocheckpoint=128;")
            try migrate(legacy:legacy)
        } catch {
            if let db { sqlite3_close(db) }
            db = nil
            throw error
        }
    }

    deinit { if let db { sqlite3_close(db) } }

    private func exec(_ sql:String) throws {
        guard sqlite3_exec(db,sql,nil,nil,nil) == SQLITE_OK else { throw Failure.database }
    }

    private func transaction(_ body:() throws -> Void) throws {
        try exec("BEGIN IMMEDIATE;")
        do {
            try body()
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    private func version() throws -> Int32 {
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(db,"PRAGMA user_version;",-1,&statement,nil) == SQLITE_OK else { throw Failure.database }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw Failure.database }
        return sqlite3_column_int(statement,0)
    }

    private func migrate(legacy:URL) throws {
        let v = try version()
        guard v == 0 || v == 1 else { throw Failure.unsupportedSchema }
        if v == 1 { return }
        let old:[ProviderObservation]
        if FileManager.default.fileExists(atPath:legacy.path) {
            let attrs = try FileManager.default.attributesOfItem(atPath:legacy.path)
            guard let size = attrs[.size] as? NSNumber, size.intValue <= 4*1024*1024,
                  let values = try? JSONDecoder().decode([ProviderObservation].self,from:Data(contentsOf:legacy)) else {
                throw Failure.invalidLegacy
            }
            old = Array(values.suffix(Self.retention))
        } else { old = [] }
        try transaction {
            try exec("CREATE TABLE IF NOT EXISTS usage (id INTEGER PRIMARY KEY, payload BLOB NOT NULL);")
            for entry in old { try insert(entry) }
            try trim()
            try exec("PRAGMA user_version=1;")
        }
    }

    private func insert(_ value:ProviderObservation) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= 65536 else { throw Failure.database }
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(db,"INSERT INTO usage(payload) VALUES (?);",-1,&statement,nil) == SQLITE_OK else { throw Failure.database }
        defer { sqlite3_finalize(statement) }
        let bound = data.withUnsafeBytes { sqlite3_bind_blob(statement,1,$0.baseAddress,Int32(data.count),Self.transient) }
        guard bound == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else { throw Failure.database }
    }

    private func trim() throws {
        try exec("DELETE FROM usage WHERE id < (SELECT COALESCE(MAX(id),0)-299 FROM usage);")
    }

    func append(_ values:[ProviderObservation]) throws {
        guard !values.isEmpty else { return }
        try transaction {
            for value in values.suffix(Self.retention) { try insert(value) }
            try trim()
        }
    }

    func load() throws -> [ProviderObservation] {
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(db,"SELECT payload FROM usage ORDER BY id DESC LIMIT 300;",-1,&statement,nil) == SQLITE_OK else { throw Failure.database }
        defer { sqlite3_finalize(statement) }
        var result:[ProviderObservation] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW, let bytes = sqlite3_column_blob(statement,0) else { throw Failure.database }
            let count = Int(sqlite3_column_bytes(statement,0))
            guard count > 0, count <= 65536 else { throw Failure.database }
            result.append(try JSONDecoder().decode(ProviderObservation.self,from:Data(bytes:bytes,count:count)))
        }
        return Array(result.reversed())
    }
}
