import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
public struct NativeCodespace: Codable, Equatable, Sendable, Identifiable {
    public let name:String
    public let repository:String
    public let state:String
    public var displayName:String?=nil
    public var cpuCount:Int?=nil
    public var id:String {name}
}
public struct NativeCodespaceInventory: Codable, Equatable, Sendable {
    public let state:String
    public let spaces:[NativeCodespace]
    public let total:Int
    public let truncated:Bool
}
final class CodespacesNoRedirect:NSObject,URLSessionTaskDelegate,@unchecked Sendable {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping @Sendable (URLRequest?)->Void) {
        completionHandler(nil)
    }
}
public enum NativeCodespaces {
    public enum Failure:Error {case invalidToken,invalidResponse,unauthorized,unavailable}
    struct PoolHTTPFailure:Error {let status:Int}
    private static let session:URLSession = {
        let c=URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest=20
        c.timeoutIntervalForResource=30
        c.httpShouldSetCookies=false
        c.httpCookieStorage=nil
        c.urlCredentialStorage=nil
        c.urlCache=nil
        c.httpMaximumConnectionsPerHost=2
        return URLSession(configuration:c,delegate:CodespacesNoRedirect(),delegateQueue:nil)
    }()
    public static func validToken(_ token:String)->Bool {
        !token.isEmpty && token.utf8.count<=1024 && token.utf8.allSatisfy { $0>=33 && $0<=126 }
    }
    static func parse(_ data:Data)throws->NativeCodespaceInventory {
        guard data.count<=2_097_152,let o=try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let total=o["total_count"] as? Int,let rows=o["codespaces"] as? [[String:Any]],
              rows.count<=100,total>=rows.count else {throw Failure.invalidResponse}
        var seen=Set<String>();var spaces:[NativeCodespace]=[]
        for row in rows {
            guard let name=row["name"] as? String,let repo=(row["repository"] as? [String:Any])?["full_name"] as? String,
                  let state=row["state"] as? String,validName(name),validRepository(repo),
                  !state.isEmpty,state.utf8.count<=64,state.utf8.allSatisfy({$0>=32 && $0<=126}),
                  seen.insert(name).inserted else {throw Failure.invalidResponse}
            let display=(row["display_name"] as? String).flatMap {$0.utf8.count<=128 ? $0:nil}
            spaces.append(.init(name:name,repository:repo,state:state,displayName:display,cpuCount:(row["machine"] as? [String:Any])?["cpus"] as? Int))
        }
        return .init(state:"authenticated",spaces:spaces,total:total,truncated:total>spaces.count)
    }
    static func validName(_ s:String)->Bool {
        !s.isEmpty && s.utf8.count<=160 && s.utf8.allSatisfy { ($0>=48 && $0<=57)||($0>=65 && $0<=90)||($0>=97 && $0<=122)||$0==45 }
    }
    static func validRepository(_ s:String)->Bool {
        let p=s.split(separator:"/",omittingEmptySubsequences:false)
        return p.count==2 && p.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".." && part.utf8.count<=100 && part.utf8.allSatisfy {
                ($0>=48 && $0<=57)||($0>=65 && $0<=90)||($0>=97 && $0<=122)||[45,46,95].contains($0)
            }
        }
    }
    static func single(_ data:Data,expectedName:String,expectedRepo:String)throws->NativeCodespace {
        guard data.count<=2_097_152,let row=try JSONSerialization.jsonObject(with:data) as? [String:Any] else {throw Failure.invalidResponse}
        let wrapped=try JSONSerialization.data(withJSONObject:["total_count":1,"codespaces":[row]])
        let result=try parse(wrapped)
        guard let space=result.spaces.first,space.name==expectedName,space.repository==expectedRepo else {throw Failure.invalidResponse}
        return space
    }
    static func lifecycle(token:String,name:String,repository:String,action:String?=nil) async throws -> NativeCodespace {
        guard validToken(token),validName(name),validRepository(repository),
              action==nil || action=="start" || action=="stop" else {throw Failure.invalidToken}
        let path="https://api.github.com/user/codespaces/"+name+(action.map {"/"+$0} ?? "")
        var req=URLRequest(url:URL(string:path)!)
        req.httpMethod=action==nil ? "GET":"POST"
        req.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
        req.setValue("application/vnd.github+json",forHTTPHeaderField:"Accept")
        req.setValue("2022-11-28",forHTTPHeaderField:"X-GitHub-Api-Version")
        req.setValue("MIATA",forHTTPHeaderField:"User-Agent")
        let (data,response)=try await session.data(for:req)
        guard let http=response as? HTTPURLResponse else {throw Failure.invalidResponse}
        if [401,403].contains(http.statusCode) {throw Failure.unauthorized}
        guard http.statusCode==200 else {throw Failure.unavailable}
        return try single(data,expectedName:name,expectedRepo:repository)
    }
    static func smallestMachine(_ data:Data)throws->String {
        guard data.count<=1_048_576,let o=try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let machines=o["machines"] as? [[String:Any]],machines.count<=100 else {throw Failure.invalidResponse}
        let candidates=machines.compactMap { row -> (String,Int)? in
            guard let name=row["name"] as? String,validName(name),row["operating_system"] as? String=="linux",
                  row["cpus"] as? Int==2,let storage=row["storage_in_bytes"] as? Int,storage>0 else {return nil}
            return (name,storage)
        }
        guard let smallest=candidates.sorted(by:{$0.1==$1.1 ? $0.0<$1.0:$0.1<$1.1}).first else {throw Failure.unavailable}
        return smallest.0
    }
    private static func poolRequest(token:String,path:String,body:[String:Any]?=nil) async throws -> (Data,Int) {
        guard validToken(token),let url=URL(string:"https://api.github.com/"+path),url.host=="api.github.com" else {throw Failure.invalidToken}
        var req=URLRequest(url:url)
        req.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
        req.setValue("application/vnd.github+json",forHTTPHeaderField:"Accept")
        req.setValue("2022-11-28",forHTTPHeaderField:"X-GitHub-Api-Version")
        req.setValue("MIATA",forHTTPHeaderField:"User-Agent")
        if let body {
            req.httpMethod="POST";req.setValue("application/json",forHTTPHeaderField:"Content-Type")
            req.httpBody=try JSONSerialization.data(withJSONObject:body)
        }
        let (data,response)=try await session.data(for:req)
        guard data.count<=2_097_152,let http=response as? HTTPURLResponse else {throw Failure.invalidResponse}
        return (data,http.statusCode)
    }
    static func poolMachine(token:String) async throws -> String {
        let (data,status)=try await poolRequest(token:token,path:"repos/"+NativeAgentEnrollment.runtimeRepository+"/codespaces/machines?ref=main")
        guard status==200 else {throw PoolHTTPFailure(status:status)}
        return try smallestMachine(data)
    }
    static func createPool(token:String,machine:String,displayName:String) async throws -> NativeCodespace {
        let prefix=displayName.hasPrefix("miata-v3-") ? "miata-v3-":(displayName.hasPrefix("miata-v2-") ? "miata-v2-":"miata-")
        guard validName(machine),displayName.hasPrefix(prefix),UUID(uuidString:String(displayName.dropFirst(prefix.count))) != nil else {throw Failure.invalidResponse}
        let (data,status)=try await poolRequest(token:token,path:"repos/"+NativeAgentEnrollment.runtimeRepository+"/codespaces",
            body:["ref":"main","devcontainer_path":".devcontainer/devcontainer.json","machine":machine,
                  "idle_timeout_minutes":5,"display_name":displayName,"multi_repo_permissions_opt_out":true])
        guard [201,202].contains(status),let row=try JSONSerialization.jsonObject(with:data) as? [String:Any],
              row["display_name"] as? String==displayName else {throw Failure.unavailable}
        let wrapped=try JSONSerialization.data(withJSONObject:["total_count":1,"codespaces":[row]])
        let result=try parse(wrapped)
        guard let space=result.spaces.first,space.repository==NativeAgentEnrollment.runtimeRepository,space.displayName==displayName else {throw Failure.invalidResponse}
        return space
    }
    public static func list(token:String) async throws -> NativeCodespaceInventory {
        guard validToken(token) else {throw Failure.invalidToken}
        var req=URLRequest(url:URL(string:"https://api.github.com/user/codespaces?per_page=100")!)
        req.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
        req.setValue("application/vnd.github+json",forHTTPHeaderField:"Accept")
        req.setValue("2022-11-28",forHTTPHeaderField:"X-GitHub-Api-Version")
        req.setValue("MIATA",forHTTPHeaderField:"User-Agent")
        let (data,response)=try await session.data(for:req)
        guard let http=response as? HTTPURLResponse else {throw Failure.invalidResponse}
        if [401,403].contains(http.statusCode) {throw Failure.unauthorized}
        guard http.statusCode==200 else {throw Failure.unavailable}
        return try parse(data)
    }
}
