import Foundation
import CSQLite

/// Actor-confined control ledger. Legacy JSON is preserved, never replayed after migration.
final class HotwireSQLiteStore {
    enum Failure: Error { case database, invalidLegacy, invalidRecord, unsupportedSchema }
    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1,to:sqlite3_destructor_type.self)
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(url:URL,legacy:URL) throws {
        encoder.outputFormatting = [.sortedKeys]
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
            try migrate(legacy)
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
        do { try body(); try exec("COMMIT;") }
        catch { try? exec("ROLLBACK;"); throw error }
    }

    private func version() throws -> Int32 {
        var s:OpaquePointer?
        guard sqlite3_prepare_v2(db,"PRAGMA user_version;",-1,&s,nil) == SQLITE_OK else { throw Failure.database }
        defer { sqlite3_finalize(s) }
        guard sqlite3_step(s) == SQLITE_ROW else { throw Failure.database }
        return sqlite3_column_int(s,0)
    }

    private enum Kind:String { case plans, runs, settings }

    private func upsert<T:Encodable>(_ value:T,key:String,kind:Kind) throws {
        let data = try encoder.encode(value)
        guard !key.isEmpty, key.utf8.count <= 256, !key.utf8.contains(0),
              data.count <= 32*1024*1024 else { throw Failure.invalidRecord }
        var s:OpaquePointer?
        let sql = "INSERT INTO "+kind.rawValue+"(id,payload) VALUES (?,?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload WHERE payload!=excluded.payload;"
        guard sqlite3_prepare_v2(db,sql,-1,&s,nil) == SQLITE_OK else { throw Failure.database }
        defer { sqlite3_finalize(s) }
        guard sqlite3_bind_text(s,1,key,-1,Self.transient) == SQLITE_OK,
              data.withUnsafeBytes({sqlite3_bind_blob(s,2,$0.baseAddress,Int32(data.count),Self.transient)}) == SQLITE_OK,
              sqlite3_step(s) == SQLITE_DONE else { throw Failure.database }
    }

    private func delete(key:String,kind:Kind) throws {
        var s:OpaquePointer?
        guard sqlite3_prepare_v2(db,"DELETE FROM "+kind.rawValue+" WHERE id=?;",-1,&s,nil) == SQLITE_OK else { throw Failure.database }
        defer { sqlite3_finalize(s) }
        guard sqlite3_bind_text(s,1,key,-1,Self.transient) == SQLITE_OK,
              sqlite3_step(s) == SQLITE_DONE else { throw Failure.database }
    }

    private func rows<T:Decodable>(_ kind:Kind,as type:T.Type) throws -> [String:T] {
        var s:OpaquePointer?
        guard sqlite3_prepare_v2(db,"SELECT id,payload FROM "+kind.rawValue+";",-1,&s,nil) == SQLITE_OK else { throw Failure.database }
        defer { sqlite3_finalize(s) }
        var out:[String:T] = [:]
        while true {
            let status = sqlite3_step(s)
            if status == SQLITE_DONE { return out }
            guard status == SQLITE_ROW, let raw = sqlite3_column_text(s,0), let bytes = sqlite3_column_blob(s,1),
                  out.count < 10000 else { throw Failure.database }
            let key = String(cString:raw)
            let count = Int(sqlite3_column_bytes(s,1))
            guard count > 0, count <= 32*1024*1024 else { throw Failure.invalidRecord }
            out[key] = try decoder.decode(T.self,from:Data(bytes:bytes,count:count))
        }
    }

    static func url(for legacy:URL)->URL {legacy.appendingPathExtension("sqlite3")}

    private func metadata(_ state:HotwireControl.State)->HotwireControl.State {
        var copy=state
        copy.plans=[:];copy.runs=[:]
        return copy
    }

    private func validate(_ state:HotwireControl.State) throws {
        guard state.plans.count<=1000,state.runs.count<=1000,
              state.plans.allSatisfy({$0.key==$0.value.id}),
              state.runs.allSatisfy({$0.key==$0.value.id}),
              state.runs.values.allSatisfy({run in
                  run.events.enumerated().allSatisfy{$0.element.runId==run.id && $0.element.id==String($0.offset+1)}
              }) else {throw Failure.invalidRecord}
    }

    private func migrate(_ legacy:URL) throws {
        let v=try version()
        guard v==0 || v==1 else {throw Failure.unsupportedSchema}
        if v==1 {return}
        let old:HotwireControl.State
        if FileManager.default.fileExists(atPath:legacy.path) {
            let attrs=try FileManager.default.attributesOfItem(atPath:legacy.path)
            guard let size=attrs[.size] as? NSNumber,size.intValue<=128*1024*1024,
                  let decoded=try? decoder.decode(HotwireControl.State.self,from:Data(contentsOf:legacy)) else {
                throw Failure.invalidLegacy
            }
            old=decoded
        } else {old=HotwireControl.State()}
        try validate(old)
        try transaction {
            for kind in [Kind.plans,.runs,.settings] {
                try exec("CREATE TABLE "+kind.rawValue+" (id TEXT PRIMARY KEY,payload BLOB NOT NULL);")
            }
            for (key,value) in old.plans {try upsert(value,key:key,kind:.plans)}
            for (key,value) in old.runs {try upsert(value,key:key,kind:.runs)}
            try upsert(metadata(old),key:"state",kind:.settings)
            try exec("PRAGMA user_version=1;")
        }
    }

    func load() throws -> HotwireControl.State {
        let settings=try rows(.settings,as:HotwireControl.State.self)
        guard settings.count==1,var result=settings["state"],result.plans.isEmpty,result.runs.isEmpty else {throw Failure.invalidRecord}
        result.plans=try rows(.plans,as:HotwireControl.Plan.self)
        result.runs=try rows(.runs,as:HotwireControl.Run.self)
        try validate(result)
        return result
    }

    func commit(previous:HotwireControl.State,next:HotwireControl.State) throws {
        try transaction {
            try sync(previous.plans,next.plans,kind:.plans)
            try sync(previous.runs,next.runs,kind:.runs)
            if metadata(previous) != metadata(next) {try upsert(metadata(next),key:"state",kind:.settings)}
        }
    }

    private func sync<T:Codable & Equatable>(_ old:[String:T],_ new:[String:T],kind:Kind) throws {
        for key in old.keys where new[key]==nil {try delete(key:key,kind:kind)}
        for (key,value) in new where old[key] != value {try upsert(value,key:key,kind:kind)}
    }
}
