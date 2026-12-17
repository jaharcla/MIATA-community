import Foundation
import CoreFoundation

enum AgentWorkspaceArguments {
    static let mutations:Set<String>=["workspace_write","workspace_replace"]
    private static let textFields:Set<String>=["text","old","new"]
    static func resolve(_ args:String,tool:String,run:MiataAgentRun,worker:UUID)throws->String {
        guard mutations.contains(tool) else {return args}
        guard var obj=(try? JSONSerialization.jsonObject(with:Data(args.utf8))) as? [String:Any] else {throw AgentPreflightRejection("invalid-workspace-arguments")}
        for field in textFields {
            if let ref=obj[field] as? [String:Any] {
                guard ref.count==1,let key=ref["source"] as? String else {throw AgentPreflightRejection("invalid-text-reference")}
                do {obj[field]=try AgentContextProgram.value(key,run:run,worker:worker)}
                catch let miss as AgentContextLookupMiss {throw miss}
                catch {throw AgentPreflightRejection("invalid-text-reference")}
            }
        }
        let resolved=String(decoding:try JSONSerialization.data(withJSONObject:obj,options:[.sortedKeys,.withoutEscapingSlashes]),as:UTF8.self)
        try validate(resolved,tool:tool,workspace:run.workspace)
        return resolved
    }
    static func validate(_ args:String,tool:String,workspace:MiataAgentWorkspaceBinding?,allowReferences:Bool=false)throws {
        guard mutations.contains(tool) else {return}
        guard let obj=(try? JSONSerialization.jsonObject(with:Data(args.utf8))) as? [String:Any],
              let path=obj["path"] as? String,!path.isEmpty,path.utf8.count<=512,!path.contains("\\"),!path.hasPrefix("/"),
              !path.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0)}) else {throw AgentPreflightRejection("invalid-workspace-path")}
        let parts=path.split(separator:"/",omittingEmptySubsequences:false)
        guard parts.allSatisfy({!$0.isEmpty && !$0.hasPrefix(".")}) else {throw AgentPreflightRejection("invalid-workspace-path")}
        let filename=String(parts.last ?? "")
        let lower=filename.lowercased()
        guard !parts.contains(where:{["test","tests","__tests__"].contains($0.lowercased())}),
              !lower.hasPrefix("test_"),!lower.contains("_test."),!lower.contains(".test."),!lower.contains(".spec.") else {
            throw AgentPreflightRejection("immutable-acceptance-tests: do not write test files; run workspace_test")
        }
        if workspace?.context=="infiniteboard-benchmark" {
            guard path=="provider-parser.mjs" || MiataServer.icmArchitectPath(path) else {throw AgentPreflightRejection("workspace-path-not-enrolled-for-edit")}
        }
        let fields=tool=="workspace_write" ? ["text"]:["old","new"]
        let permitted=Set(["path"]+fields+(tool=="workspace_replace" ? ["count"]:[]))
        guard Set(obj.keys).isSubset(of:permitted) else {throw AgentPreflightRejection("unexpected-workspace-argument")}
        var bytes=0
        for field in fields {
            if let value=obj[field] as? String {
                if field=="old",value.isEmpty {throw AgentPreflightRejection("empty-replacement-anchor")}
                bytes+=value.utf8.count
            } else if allowReferences,let ref=obj[field] as? [String:Any],ref.count==1,ref["source"] is String {
                continue
            } else {throw AgentPreflightRejection("invalid-workspace-text: "+field+" must be a string or a resolvable program variable")}
        }
        if let count=obj["count"] {
            guard let n=count as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID(),n.doubleValue==Double(n.intValue),1...20 ~= n.intValue else {throw AgentPreflightRejection("invalid-replacement-count")}
        }
        guard bytes<=4096 else {throw AgentPreflightRejection("workspace-edit-too-large: use smaller exact replacements")}
        if !allowReferences,args.utf8.count>4096 {throw AgentPreflightRejection("workspace-arguments-too-large: use smaller exact replacements")}
    }
}
