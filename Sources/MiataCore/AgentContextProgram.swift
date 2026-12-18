import Foundation

struct AgentProgramCall: Codable, Sendable {
    let tool:String
    let key:String
    var arguments:String?=nil
    var source:String?=nil
}
struct AgentProgramInstruction: Codable, Sendable {
    let op: String
    var key: String? = nil
    var value: String? = nil
    var source: String? = nil
    var sources: [String]? = nil
    var tool: String? = nil
    var arguments: String? = nil
    var equals: String? = nil
    var skip: Int? = nil
    var sequence: Int? = nil
    var offset: Int? = nil
    var calls:[AgentProgramCall]?=nil
}
struct AgentContextLookupMiss:Error,Sendable {
    let requested:String
}

enum AgentContextProgram {
    // Only read-oriented get may interpret a missing key as a literal workspace
    // filename. Do not apply this fallback to mutation inputs or shared variables.
    static func workspaceFile(_ source:String)->String? {
        let path=source.trimmingCharacters(in:.whitespacesAndNewlines)
        let parts=path.split(separator:"/",omittingEmptySubsequences:false)
        guard path.utf8.count<=512,!parts.isEmpty,!path.contains("\\"),!path.contains(":"),
              parts.allSatisfy({!$0.isEmpty && !$0.hasPrefix(".") && !$0.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0)})}),
              parts.first != "shared",UUID(uuidString:String(parts.first ?? ""))==nil,
              let last=parts.last,last.contains("."),!last.hasSuffix(".") else {return nil}
        return path
    }
    static func missingNotice(_ miss:AgentContextLookupMiss,run:MiataAgentRun,worker:UUID)->String {
        let keys=(run.variables ?? [:]).keys.filter{$0.hasPrefix(worker.uuidString+"/") || $0.hasPrefix("shared/")}.sorted().prefix(24)
        let visible=keys.map{key in key.hasPrefix(worker.uuidString+"/") ? String(key.dropFirst(37)):key}
        return "Context lookup returned no value for "+String(miss.requested.prefix(160))+". No value was fabricated and dependent instructions were not executed. Existing keys: "+(visible.isEmpty ? "(none)":visible.joined(separator:", "))+". Use a listed key, create it from evidence, or use workspace_read for files."
    }
    static let instructionLimit=24
    static let valueLimit=262144
    static let stateLimit=2*1024*1024
    static func key(_ name:String,worker:UUID,write:Bool=false)throws->String {
        let name=name.trimmingCharacters(in:.whitespacesAndNewlines)
        if ["ORIGINAL_GOAL","ACTIVE_GOAL","ACTIVE_GOAL_REVISION"].contains(name) {
            guard !write else {throw AgentStepFailure("immutable-goal-contract")}
            return name
        }
        let parts=name.split(separator:"/",omittingEmptySubsequences:false)
        func valid(_ part:Substring)->Bool {
            !part.isEmpty && part != "." && part != ".." && part.utf8.count<=128 && part.allSatisfy{$0.isASCII && ($0.isLetter || $0.isNumber || "-_. ".contains($0))}
        }
        guard !parts.isEmpty,parts.count<=9,name.utf8.count<=550,parts.allSatisfy(valid) else {
            throw AgentStepFailure("invalid-context-key")
        }
        if parts.count>=2 {
            if parts[0]=="shared" {return name}
            if let owner=UUID(uuidString:String(parts[0])) {
                guard !write || owner==worker else {throw AgentStepFailure("invalid-context-key")}
                return owner.uuidString+"/"+parts.dropFirst().joined(separator:"/")
            }
        }
        guard parts.count<=8,name.utf8.count<=512 else {throw AgentStepFailure("invalid-context-key")}
        return worker.uuidString+"/"+name
    }
    static func validate(_ instructions:[AgentProgramInstruction],worker:UUID,allowedTools:[String])throws {
        for (i,instruction) in instructions.enumerated() {
            let op=instruction.op
            if ["set","cas","copy","concat","tool"].contains(op) {
                guard let key=instruction.key else {throw AgentStepFailure("program-key-required")}
                _=try self.key(key,worker:worker,write:true)
            } else if ["event","search","recipes"].contains(op),let key=instruction.key {
                _=try self.key(key,worker:worker,write:true)
            }
            for source in instruction.sources ?? [] {_=try key(source,worker:worker)}
            if let source=instruction.source,op != "list" {_=try key(source,worker:worker)}
            switch op {
            case "set","cas":guard instruction.value != nil,op != "cas" || instruction.equals != nil else {throw AgentStepFailure("program-value-required")}
            case "get":guard let source=instruction.source ?? instruction.key else {throw AgentStepFailure("program-source-required")};_=try key(source,worker:worker)
            case "copy":guard instruction.source != nil else {throw AgentStepFailure("program-source-required")}
            case "concat":guard let sources=instruction.sources,!sources.isEmpty,sources.count<=16 else {throw AgentStepFailure("program-source-required")}
            case "event":guard let sequence=instruction.sequence,sequence>0 else {throw AgentStepFailure("program-event-required")}
            case "search":guard let value=instruction.value,!value.isEmpty else {throw AgentStepFailure("program-query-required")}
            case "if_equal":guard instruction.source != nil,instruction.equals != nil,let skip=instruction.skip,skip>=0,skip<=instructions.count-i-1 else {throw AgentStepFailure("program-condition-invalid")}
            case "tool":guard let name=instruction.tool,allowedTools.contains(name) else {throw AgentStepFailure("program-tool-not-approved")}
            case "batch":
                guard let calls=instruction.calls,!calls.isEmpty,calls.count<=32 else {throw AgentStepFailure("invalid-batch")}
                var keys=Set<String>()
                for call in calls {
                    guard allowedTools.contains(call.tool) else {throw AgentStepFailure("program-tool-not-approved")}
                    let destination=try key(call.key,worker:worker,write:true)
                    guard keys.insert(destination).inserted else {throw AgentStepFailure("invalid-batch-duplicate-key")}
                    if let source=call.source {_=try key(source,worker:worker)}
                }
            case "list","recipes":break
            default:throw AgentStepFailure("invalid-program-operation")
            }
        }
    }
    static func value(_ name:String,run:MiataAgentRun,worker:UUID)throws->String {
        let resolved=try key(name,worker:worker)
        if resolved=="ORIGINAL_GOAL" {return run.prompt}
        if resolved=="ACTIVE_GOAL" {return run.activeGoal}
        if resolved=="ACTIVE_GOAL_REVISION" {return String(run.control?.goalRevision ?? 1)}
        guard let value=run.variables?[resolved] else {throw AgentContextLookupMiss(requested:name)}
        return value
    }
    static func set(_ name:String,value:String,run:inout MiataAgentRun,worker:UUID)throws {
        let resolved=try key(name,worker:worker,write:true)
        var vars=run.variables ?? [:]
        guard value.utf8.count<=valueLimit,vars[resolved] != nil || vars.count<2048 else {throw AgentStepFailure("context-capacity")}
        vars[resolved]=value
        guard vars.reduce(0,{$0+$1.key.utf8.count+$1.value.utf8.count})<=stateLimit else {throw AgentStepFailure("context-capacity")}
        run.variables=vars
    }
    static func page(_ value:String,offset:Int=0,limit:Int=1600)throws->String {
        guard offset>=0,offset<=value.utf8.count else {throw AgentStepFailure("context-offset-invalid")}
        let bytes=Array(value.utf8)
        return String(decoding:bytes.dropFirst(offset).prefix(limit),as:UTF8.self)
    }
    // Hierarchy is derived from persistent canonical paths; journal events are
    // referenced by sequence rather than copied into memory. No extra model call.
    static func treeIndex(variables:[String:String],facts:[MiataAgentFact],worker:UUID,budget:Int=4000)->String {
        let own=worker.uuidString+"/"
        let keys=variables.keys.sorted { lhs,rhs in
            func rank(_ key:String)->Int {key.hasPrefix(own) ? 0 : key.hasPrefix("shared/") ? 1 : 2}
            return rank(lhs)==rank(rhs) ? lhs<rhs : rank(lhs)<rank(rhs)
        }
        var branches=Set<String>(),lines=[String](),used=0
        func append(_ line:String)->Bool {
            let count=line.utf8.count+1
            guard used+count<=budget else {return false}
            lines.append(line);used+=count;return true
        }
        // Reserve space for recent immutable evidence references.
        let variableBudget=max(0,budget*2/3)
        for key in keys {
            if used>=variableBudget {break}
            let parts=key.split(separator:"/")
            if parts.count>1 {
                for depth in 1..<parts.count {
                    let branch=parts.prefix(depth).joined(separator:"/")
                    if branches.insert(branch).inserted {
                        if !append("branch "+branch+"/") {break}
                    }
                }
            }
            if !append("var "+key+" ("+String(variables[key]?.utf8.count ?? 0)+" bytes)") {break}
        }
        // Evidence automatically organizes by worker and event kind.
        let relevant=facts.filter{$0.worker==worker && ($0.kind.contains("result") || $0.kind.contains("review") || $0.kind.contains("test") || $0.kind.contains("failure") || $0.kind=="workspace_selected" || $0.kind=="workspace_published")}.reversed()
        var evidenceBranches=Set<String>()
        for fact in relevant {
            let branch="evidence/"+fact.worker.uuidString+"/"+fact.kind
            if evidenceBranches.insert(branch).inserted && !append("branch "+branch+"/") {break}
            var reference="event "+branch+"/"+String(fact.sequence)+" (#"+String(fact.sequence)+")"
            // Label immutable read receipts by their actual path and offset. The
            // archive is historical evidence, never an assertion of current contents.
            if let receipt=(try? JSONSerialization.jsonObject(with:Data(fact.value.utf8))) as? [String:Any],
               let path=receipt["path"] as? String,receipt["text"] is String,
               let offset=receipt["offset"] as? Int {
                let safePath=String(path.unicodeScalars.filter{!CharacterSet.controlCharacters.contains($0)}.prefix(140).map(String.init).joined())
                reference += " [archived read "+safePath+" @"+String(offset)+"]"
            }
            if !append(reference) {break}
        }
        return lines.joined(separator:"\n")
    }
    static func listedKeys(_ run:MiataAgentRun,worker:UUID,scope:String?)throws->[String] {
        let keys=(run.variables ?? [:]).keys.sorted()
        guard let scope,!scope.isEmpty else {
            return ["ORIGINAL_GOAL","ACTIVE_GOAL","ACTIVE_GOAL_REVISION"]+keys
        }
        let trimmed=scope.hasSuffix("/") ? String(scope.dropLast()) : scope
        let prefix:String
        if trimmed=="shared" {prefix="shared"}
        else if let owner=UUID(uuidString:trimmed) {prefix=owner.uuidString}
        else {prefix=try key(trimmed,worker:worker)}
        return keys.filter{$0==prefix || $0.hasPrefix(prefix+"/")}
    }
    static func projection(_ run:MiataAgentRun,worker:MiataAgentWorker,treeEnabled:Bool=true)->[String:String] {
        let own=worker.id.uuidString+"/"
        let words:[String]=worker.objective.lowercased().split(whereSeparator:{!$0.isLetter && !$0.isNumber}).filter{$0.count>=3}.map{String($0)}
        var ranked:[(String,String,Int)]=[]
        for (key,value) in run.variables ?? [:] {
            let preview=String(value.prefix(1024))
            let hay=(key+" "+preview).lowercased()
            var score=0
            if key.hasPrefix(own) {score+=12}
            if key.hasPrefix("shared/") {score+=6}
            for word in words where hay.contains(word) {score+=1}
            ranked.append((key,value,score))
        }
        ranked.sort {a,b in
            if a.2==b.2 {return a.0<b.0}
            return a.2>b.2
        }
        var result:[String:String]=[:];var bytes=0
        for (key,value,_) in ranked.prefix(treeEnabled ? 24 : 32) {
            let preview=String(decoding:value.utf8.prefix(treeEnabled ? 500 : 800),as:UTF8.self)
            bytes+=key.utf8.count+preview.utf8.count
            if bytes>(treeEnabled ? 5000 : 9000) {break}
            result[key]=preview
        }
        return result
    }
}

struct AgentContextArchive {
    let directory:URL
    func write(_ fact:MiataAgentFact,run:UUID)throws {
        guard fact.value.utf8.count<=1048576,fact.sequence>0 else {throw AgentStepFailure("context-archive-limit")}
        let root=directory.appendingPathComponent(run.uuidString+".context",isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let shard=root.appendingPathComponent(String((fact.sequence-1)/1024),isDirectory:true)
        try FileManager.default.createDirectory(at:shard,withIntermediateDirectories:true)
        let file=shard.appendingPathComponent(String(fact.sequence)+".json")
        try JSONEncoder().encode(fact).write(to:file,options:.atomic)
    }
    func search(run:UUID,query:String,before:Int?,through:Int)throws->String {
        guard !query.isEmpty,query.utf8.count<=512,through>=0 else {throw AgentStepFailure("invalid-context-query")}
        let q=query.lowercased()
        var sequence=min(through,before ?? through)
        var matches:[String]=[]
        var scanned=0,bytes=0
        while sequence>0,scanned<128,bytes<8*1024*1024,matches.count<12 {
            if let fact=try? read(run:run,sequence:sequence,through:through) {
                bytes+=fact.value.utf8.count
                if (fact.kind+" "+fact.value).lowercased().contains(q) {
                    matches.append("#"+String(sequence)+" "+fact.kind+" "+String(decoding:fact.value.utf8.prefix(180),as:UTF8.self))
                }
            }
            sequence-=1;scanned+=1
        }
        return matches.joined(separator:"\n")+"\nNext before: "+String(sequence)
    }
    func read(run:UUID,sequence:Int,through:Int)throws->MiataAgentFact {
        guard sequence>0,sequence<=through else {throw AgentStepFailure("context-event-not-found")}
        let root=directory.appendingPathComponent(run.uuidString+".context")
        let sharded=root.appendingPathComponent(String((sequence-1)/1024)).appendingPathComponent(String(sequence)+".json")
        let file=FileManager.default.fileExists(atPath:sharded.path) ? sharded:root.appendingPathComponent(String(sequence)+".json")
        let data=try Data(contentsOf:file)
        guard data.count<=2*1024*1024 else {throw AgentStepFailure("context-archive-limit")}
        let fact=try JSONDecoder().decode(MiataAgentFact.self,from:data)
        guard fact.sequence==sequence else {throw AgentStepFailure("context-event-not-found")}
        return fact
    }
}

struct AgentWorkflowRecipe:Codable,Sendable {
    let run:UUID
    let created:Date
    let workspace:Bool
    let steps:[String]
    let reviewCount:Int
    let testCount:Int
}

struct AgentRecipeStore {
    let directory:URL
    var root:URL {directory.appendingPathComponent("recipes",isDirectory:true)}
    func record(_ run:MiataAgentRun,steps:[String])throws {
        guard run.status=="complete",run.verificationRequired==true,
              run.workers.allSatisfy({$0.phase=="complete" && $0.verification=="reviewed"}),
              !steps.isEmpty else {return}
        let recipe=AgentWorkflowRecipe(run:run.id,created:Date(),workspace:run.workspace != nil,
            steps:Array(steps.prefix(256)),reviewCount:run.evidence?.count ?? 0,testCount:run.workspaceTests?.count ?? 0)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let data=try JSONEncoder().encode(recipe)
        try data.write(to:root.appendingPathComponent(run.id.uuidString+".json"),options:.atomic)
    }
    func find(_ query:String)throws->String {
        guard query.utf8.count<=256 else {throw AgentStepFailure("invalid-recipe-query")}
        guard FileManager.default.fileExists(atPath:root.path) else {return "[]"}
        let files=try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:[.contentModificationDateKey],options:[.skipsHiddenFiles])
        let sorted=files.sorted {
            let a=(try? $0.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b=(try? $1.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a>b
        }
        var found:[AgentWorkflowRecipe]=[]
        for file in sorted.prefix(128) where file.pathExtension=="json" {
            guard let data=try? Data(contentsOf:file),data.count<=65536,
                  let recipe=try? JSONDecoder().decode(AgentWorkflowRecipe.self,from:data) else {continue}
            if query.isEmpty || recipe.steps.joined(separator:" ").localizedCaseInsensitiveContains(query) {
                found.append(recipe)
                if found.count>=5 {break}
            }
        }
        return String(decoding:try JSONEncoder().encode(found),as:UTF8.self)
    }
}
