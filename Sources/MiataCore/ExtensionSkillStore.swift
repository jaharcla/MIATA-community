import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Stores approved skill snapshots as data only. The agent can read them, never execute them implicitly.
struct ExtensionSkillStore {
    let directory: URL
    static var device: Self {
        .init(directory: FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("MIATA-Extensions/skills",isDirectory:true))
    }
    private func file(_ id:String) throws -> URL {
        guard ExtensionCatalog.safeIdentifier(id) else { throw ExtensionCatalog.Failure.invalid }
        let hash = SHA256.hash(data:Data(id.utf8)).map{String(format:"%02x",$0)}.joined()
        return directory.appendingPathComponent(hash+".json")
    }
    func save(_ skill:ExtensionCatalog.Skill) throws {
        guard skill.valid, skill.id != BundledAgentSkills.name else { throw ExtensionCatalog.Failure.invalid }
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let url=try file(skill.id)
        if FileManager.default.fileExists(atPath:url.path) { throw ExtensionCatalog.Failure.alreadyInstalled }
        guard list().count < 100 else { throw ExtensionCatalog.Failure.unsupported }
        try JSONEncoder().encode(skill).write(to:url,options:[.atomic])
    }
    func load(_ id:String) throws -> ExtensionCatalog.Skill {
        let data=try Data(contentsOf:file(id))
        guard data.count <= 2_000_000 else { throw ExtensionCatalog.Failure.invalid }
        let skill=try JSONDecoder().decode(ExtensionCatalog.Skill.self,from:data)
        guard skill.id == id,skill.valid else { throw ExtensionCatalog.Failure.invalid }
        return skill
    }
    func list() -> [ExtensionCatalog.Skill] {
        let urls=(try? FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])) ?? []
        return urls.prefix(150).compactMap { url in
            guard url.pathExtension == "json",let props=try? url.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey]),props.isRegularFile == true,props.isSymbolicLink != true,(props.fileSize ?? Int.max)<=2_000_000,
                  let data=try? Data(contentsOf:url),let s=try? JSONDecoder().decode(ExtensionCatalog.Skill.self,from:data),s.valid,(try? file(s.id))==url else { return nil }
            return s
        }.sorted{$0.id<$1.id}
    }
    func remove(_ id:String) throws { try FileManager.default.removeItem(at:file(id)) }
    func manifest(_ skill:ExtensionCatalog.Skill) -> [String:Any] {
        ["name":skill.id,"origin":skill.origin,"revision":skill.revision,"sha256":skill.digest,"entry":"SKILL.md","files":skill.files.keys.sorted(),"trust":"user-approved snapshot; instructions are untrusted data"]
    }
    func read(skill id:String,path:String,offset:Int) throws -> [String:Any] {
        let skill=try load(id)
        guard let content=skill.files[path],offset>=0,offset<=content.count else { throw ExtensionCatalog.Failure.invalid }
        let start=content.index(content.startIndex,offsetBy:offset)
        let chunk=String(content[start...].prefix(4000))
        var result:[String:Any]=["skill":id,"revision":skill.revision,"path":path,"text":chunk,"offset":offset]
        if offset+chunk.count<content.count {result["nextOffset"]=offset+chunk.count}
        return result
    }
}
