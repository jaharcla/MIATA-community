import Foundation

struct CodespaceInventory {
    struct Space: Decodable {
        let name:String
        let state:String?
        let repository:String?
    }
    struct Payload: Decodable {
        let state:String
        let count:Int?
        let spaces:[Space]?
    }
    let spaces:[Space]
    let total:Int?
    let truncated:Bool

    static func parse(_ output:String?) -> CodespaceInventory? {
        guard let output,output.utf8.count<=1048576,
              let envelope=try? JSONDecoder().decode([String:Payload].self,from:Data(output.utf8)),
              let result=envelope["codespaces"],result.state=="authenticated",
              let spaces=result.spaces else {return nil}
        func valid(_ value:String,_ max:Int,slash:Bool=false)->Bool {
            !value.isEmpty && value.utf8.count<=max && value.utf8.allSatisfy{
                (48...57).contains($0)||(65...90).contains($0)||(97...122).contains($0)||[45,46,95].contains($0)||(slash && $0==47)
            }
        }
        var seen=Set<String>()
        let verified=spaces.prefix(100).compactMap { space -> Space? in
            guard valid(space.name,160),space.name != ".",space.name != "..",seen.insert(space.name).inserted else {return nil}
            let repo=space.repository.flatMap{ value in
                valid(value,250,slash:true) && value.split(separator:"/",omittingEmptySubsequences:false).count==2 ? value:nil
            }
            let state=space.state.flatMap{valid($0,64) ? $0:nil}
            return Space(name:space.name,state:state,repository:repo)
        }
        let total=result.count.flatMap{$0>=spaces.count ? $0:nil}
        return CodespaceInventory(spaces:verified.sorted{$0.name<$1.name},total:total,
             truncated:verified.count != spaces.count || (total ?? spaces.count)>verified.count)
    }
}
