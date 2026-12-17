import Foundation

enum HotwireMCPScope {
    struct Approval: Decodable {
        let server:String
        let tool:String
        let fingerprint:String
    }
    static func updated(_ prior:[String],read:Bool,approve:Bool)->[String] {
        var result=Set(prior).subtracting(["mcp:read","mcp:approve-schema"])
        if read { result.insert("mcp:read"); if approve { result.insert("mcp:approve-schema") } }
        return result.sorted()
    }
    static func approval(_ data:Data)->Approval? {
        guard data.count<=16384,let value=try? JSONDecoder().decode(Approval.self,from:data),
              !value.server.isEmpty,value.server.utf8.count<=100,
              !value.tool.isEmpty,value.tool.utf8.count<=256,
              value.fingerprint.utf8.count==64,
              value.fingerprint.utf8.allSatisfy({(48...57).contains($0)||(97...102).contains($0)}) else { return nil }
        return value
    }
}
