import Foundation
import CSQLite

final class AgentRunStore {
    enum Failure:Error {case database,revisionConflict,invalidReceipt,unsupportedSchema}
    private var db:OpaquePointer?
    private static let transient=unsafeBitCast(-1,to:sqlite3_destructor_type.self)
    init(directory:URL)throws {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication],ofItemAtPath:directory.path)
        #endif
        let url=directory.appendingPathComponent("agent-state.sqlite3")
        guard sqlite3_open_v2(url.path,&db,SQLITE_OPEN_CREATE|SQLITE_OPEN_READWRITE|SQLITE_OPEN_FULLMUTEX,nil)==SQLITE_OK else {
            if let db {sqlite3_close(db)};db=nil;throw Failure.database
        }
        do {
            sqlite3_busy_timeout(db,2000)
            try exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON; PRAGMA wal_autocheckpoint=128;")
            let version=try statement("PRAGMA user_version;"){s in
                guard sqlite3_step(s)==SQLITE_ROW else {throw Failure.database}
                return sqlite3_column_int(s,0)
            }
            guard version==0 || version==1 else {throw Failure.unsupportedSchema}
            if version==0 {
                try transaction {
                    try exec("CREATE TABLE IF NOT EXISTS runs(id TEXT PRIMARY KEY,revision INTEGER NOT NULL,payload BLOB NOT NULL); CREATE TABLE IF NOT EXISTS receipts(run_id TEXT NOT NULL,op_id TEXT NOT NULL,payload BLOB NOT NULL,PRIMARY KEY(run_id,op_id),FOREIGN KEY(run_id) REFERENCES runs(id)); PRAGMA user_version=1;")
                }
            }
        } catch {if let db {sqlite3_close(db)};db=nil;throw error}
    }
    deinit {if let db {sqlite3_close(db)}}
    private func exec(_ sql:String)throws {
        guard sqlite3_exec(db,sql,nil,nil,nil)==SQLITE_OK else {throw Failure.database}
    }
    private func transaction(_ body:()throws->Void)throws {
        try exec("BEGIN IMMEDIATE;")
        do {try body();try exec("COMMIT;")}
        catch {try? exec("ROLLBACK;");throw error}
    }
    private func statement<T>(_ sql:String,_ body:(OpaquePointer?)throws->T)throws->T {
        var stmt:OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil)==SQLITE_OK else {throw Failure.database}
        defer{sqlite3_finalize(stmt)}
        return try body(stmt)
    }
    private func bind(_ stmt:OpaquePointer?,_ index:Int32,_ value:String)throws {
        guard sqlite3_bind_text(stmt,index,value,-1,Self.transient)==SQLITE_OK else {throw Failure.database}
    }
    private func bind(_ stmt:OpaquePointer?,_ index:Int32,_ value:Data)throws {
        let result=value.isEmpty ? sqlite3_bind_zeroblob(stmt,index,0):value.withUnsafeBytes{sqlite3_bind_blob(stmt,index,$0.baseAddress,Int32(value.count),Self.transient)}
        guard result==SQLITE_OK else {throw Failure.database}
    }
    private func blob(_ stmt:OpaquePointer?,_ index:Int32,limit:Int)throws->Data {
        let count=Int(sqlite3_column_bytes(stmt,index))
        guard count>=0,count<=limit else {throw Failure.database}
        if count==0 {return Data()}
        guard let bytes=sqlite3_column_blob(stmt,index) else {throw Failure.database}
        return Data(bytes:bytes,count:count)
    }
    func load(_ id:UUID)throws->MiataAgentRun? {
        try statement("SELECT revision,payload FROM runs WHERE id=?;"){s in
            try bind(s,1,id.uuidString)
            let status=sqlite3_step(s)
            if status==SQLITE_DONE {return nil}
            guard status==SQLITE_ROW else {throw Failure.database}
            let revision=sqlite3_column_int64(s,0)
            let run=try JSONDecoder().decode(MiataAgentRun.self,from:blob(s,1,limit:16*1024*1024))
            guard run.id==id,run.revision==revision else {throw Failure.database}
            return run
        }
    }
    func projectMemory(_ binding:MiataAgentWorkspaceBinding,excluding:UUID)throws->String {
        // JSON is stored as a blob; cast explicitly for SQLite JSON compatibility.
        // Limit decoded runs, and require exact enrolled logical node and context.
        try statement("SELECT payload FROM runs WHERE id!=? AND json_extract(CAST(payload AS TEXT),'$.status')='complete' AND json_extract(CAST(payload AS TEXT),'$.workspace.node')=? AND json_extract(CAST(payload AS TEXT),'$.workspace.context')=? ORDER BY rowid DESC LIMIT 12;"){s in
            try bind(s,1,excluding.uuidString);try bind(s,2,binding.node);try bind(s,3,binding.context)
            var lines:[String]=[];var bytes=0
            while sqlite3_step(s)==SQLITE_ROW {
                let run=try JSONDecoder().decode(MiataAgentRun.self,from:blob(s,0,limit:16*1024*1024))
                guard run.workspace==binding,run.control?.quiescent==true,run.control?.blocker==nil,
                      let commits=run.workspaceCommits,!commits.isEmpty,let tests=run.workspaceTests,
                      commits.keys.allSatisfy({tests[$0] != nil}) else {continue}
                let summary=AgentProjectMemory.summary(run)
                if bytes+summary.utf8.count>6000 {break}
                lines.append(summary);bytes+=summary.utf8.count
            }
            return lines.joined(separator:"\n")
        }
    }
    func receipt(run:UUID,operation:UUID)throws->Data? {
        try statement("SELECT payload FROM receipts WHERE run_id=? AND op_id=?;"){s in
            try bind(s,1,run.uuidString);try bind(s,2,operation.uuidString)
            let status=sqlite3_step(s)
            if status==SQLITE_DONE {return nil}
            guard status==SQLITE_ROW else {throw Failure.database}
            return try blob(s,0,limit:1048576)
        }
    }
    func commit(_ run:MiataAgentRun,expected:Int?,receipt:(UUID,Data)?=nil)throws {
        let data=try JSONEncoder().encode(run)
        guard data.count<=16*1024*1024 else {throw Failure.database}
        try transaction {
            let current=try load(run.id)
            guard current?.revision==expected,expected.map({run.revision==$0+1}) ?? true else {throw Failure.revisionConflict}
            if let current {
                guard current.prompt==run.prompt,current.tools==run.tools,current.route==run.route,
                      current.workspaceRoutes==run.workspaceRoutes,
                      AgentSessionState.allowsStatus(current.status,run.status),
                      run.calls>=current.calls else {throw Failure.revisionConflict}
                let workerIDs=Set(run.workers.map(\.id))
                let historicalWorkerIDs=Set((run.goalHistory ?? []).flatMap{$0.workers.map(\.id)})
                guard workerIDs.count==run.workers.count,
                      run.workers.allSatisfy({$0.objective.utf8.count<=8192}),
                      workerIDs.count<=MiataAgentRuntime.workerLimit,
                      run.control.map({control in
                          control.operations.allSatisfy({op in
                              if op.goalRevision==control.goalRevision {return workerIDs.contains(op.worker)}
                              return op.goalRevision<control.goalRevision && (workerIDs.contains(op.worker) || historicalWorkerIDs.contains(op.worker))
                          })
                      }) ?? true,
                      Set(run.control?.operations.map(\.id) ?? []).count==(run.control?.operations.count ?? 0) else {throw Failure.revisionConflict}
                if current.workspace != run.workspace {
                    guard let allowed=current.workspaceRoutes,let target=run.workspace,allowed.contains(target),
                          current.status=="running",run.status=="running",
                          let root=current.workers.first,MiataAgentRuntime.canSwitchWorkspace(current,worker:root.id),
                          run.workspaceTests==nil,run.workspaceCommits==nil,run.workspaceDirty==nil else {throw Failure.revisionConflict}
                    let previous=current.workspaceHistory ?? []
                    let updated=run.workspaceHistory ?? []
                    if let binding=current.workspace {
                        guard updated.count==previous.count+1,Array(updated.dropLast())==previous,
                              updated.last?.binding==binding,updated.last?.operationEnd==current.control?.operations.count,updated.last?.tests==(current.workspaceTests ?? [:]),
                              updated.last?.commits==(current.workspaceCommits ?? [:]) else {throw Failure.revisionConflict}
                    } else {guard previous==updated else {throw Failure.revisionConflict}}
                } else if current.workspaceHistory != run.workspaceHistory {throw Failure.revisionConflict}
                if current.status=="blocked",run.status=="interrupted" {
                    guard current.control?.blocker=="operation-reconciliation-required",run.control?.quiescent==true,
                          run.control?.blocker==nil else {throw Failure.revisionConflict}
                }
                if let previous=current.control {
                    guard let next=run.control,next.deadline==previous.deadline,next.startedAt==previous.startedAt,
                          next.modelLimit==previous.modelLimit,next.toolLimit==previous.toolLimit,
                          next.concurrencyLimit==previous.concurrencyLimit,next.depthLimit==previous.depthLimit,
                          next.operations.count>=previous.operations.count,next.recoveryCount>=previous.recoveryCount,
                          (next.providerAttempts?.count ?? 0)>=(previous.providerAttempts?.count ?? 0),
                          (next.reservedTokenUnits ?? 0)>=(previous.reservedTokenUnits ?? 0),
                          (next.reportedTokens ?? 0)>=(previous.reportedTokens ?? 0),
                          next.tokenReservationLimit==previous.tokenReservationLimit,next.providerAttemptLimit==previous.providerAttemptLimit,
                          next.goalRevision>=previous.goalRevision,next.goalRevision<=previous.goalRevision+1 else {throw Failure.revisionConflict}
                    if next.goalRevision==previous.goalRevision {
                        guard current.activeGoal==run.activeGoal else {throw Failure.revisionConflict}
                    } else {
                        guard current.status=="interrupted",run.status=="interrupted",previous.quiescent,
                              previous.blocker==nil,run.goalHistory?.last?.revision==previous.goalRevision,
                              run.goalHistory?.last?.goal==current.activeGoal else {throw Failure.revisionConflict}
                    }
                }
            }
            if let receipt {
                guard receipt.1.count<=1048576,
                      let op=run.control?.operations.first(where:{$0.id==receipt.0}),op.state == .succeeded,
                      op.resultBytes==receipt.1.count,
                      let text=String(data:receipt.1,encoding:.utf8),op.resultDigest==AgentExecutionControl.hash(text),
                      try self.receipt(run:run.id,operation:receipt.0)==nil else {throw Failure.invalidReceipt}
            }
            try statement("INSERT INTO runs(id,revision,payload) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision,payload=excluded.payload;"){s in
                try bind(s,1,run.id.uuidString)
                guard sqlite3_bind_int64(s,2,Int64(run.revision))==SQLITE_OK else {throw Failure.database}
                try bind(s,3,data)
                guard sqlite3_step(s)==SQLITE_DONE else {throw Failure.database}
            }
            if let receipt {
                try statement("INSERT INTO receipts(run_id,op_id,payload) VALUES(?,?,?);"){s in
                    try bind(s,1,run.id.uuidString);try bind(s,2,receipt.0.uuidString);try bind(s,3,receipt.1)
                    guard sqlite3_step(s)==SQLITE_DONE else {throw Failure.database}
                }
            }
        }
    }
}
