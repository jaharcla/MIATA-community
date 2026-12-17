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
enum AgentContextProgram {
    static let instructionLimit=24
    static let valueLimit=262144
    static let stateLimit=2*1024*1024
    static func key(_ name:String,worker:UUID,write:Bool=false)throws->String {
        if ["ORIGINAL_GOAL","ACTIVE_GOAL","ACTIVE_GOAL_REVISION"].contains(name) {
            guard !write else {throw AgentStepFailure("immutable-goal-contract")}
            return name
        }
        let parts=name.split(separator:"/",omittingEmptySubsequences:false)
        func valid(_ part:Substring)->Bool {
            !part.isEmpty && part.utf8.count<=64 && part.allSatisfy{$0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0))}
        }
        if parts.count==1,valid(parts[0]) {return worker.uuidString+"/"+name}
        if parts.count==2,valid(parts[1]) {
            if parts[0]=="shared" {return name}
            if let owner=UUID(uuidString:String(parts[0])),!write || owner==worker {return owner.uuidString+"/"+parts[1]}
        }
        throw AgentStepFailure("invalid-context-key")
    }
    static func value(_ name:String,run:MiataAgentRun,worker:UUID)throws->String {
        let resolved=try key(name,worker:worker)
        if resolved=="ORIGINAL_GOAL" {return run.prompt}
        if resolved=="ACTIVE_GOAL" {return run.activeGoal}
        if resolved=="ACTIVE_GOAL_REVISION" {return String(run.control?.goalRevision ?? 1)}
        guard let value=run.variables?[resolved] else {throw AgentStepFailure("context-key-not-found")}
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
    static func projection(_ run:MiataAgentRun,worker:MiataAgentWorker)->[String:String] {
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
        for (key,value,_) in ranked.prefix(32) {
            let preview=String(decoding:value.utf8.prefix(800),as:UTF8.self)
            bytes+=key.utf8.count+preview.utf8.count
            if bytes>9000 {break}
            result[key]=preview
        }
        return result
    }
}

struct AgentContextArchive {
    let directory:URL
    func write(_ fact:MiataAgentFact,run:UUID)throws {
        guard fact.value.utf8.count<=1048576,fact.sequence>0,fact.sequence<=12000 else {throw AgentStepFailure("context-archive-limit")}
        let root=directory.appendingPathComponent(run.uuidString+".context",isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let file=root.appendingPathComponent(String(fact.sequence)+".json")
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
        let file=directory.appendingPathComponent(run.uuidString+".context").appendingPathComponent(String(sequence)+".json")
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
