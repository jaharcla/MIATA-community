import Foundation

enum AgentCapabilityPolicy {
    static let names=["agent_tool_schema","agent_mcp_call","agent_tool_search","agent_mcp_read","agent_cloud_compute","agent_storage_sources","agent_storage_list","agent_storage_read","agent_storage_write","agent_node_inventory","agent_node_call","agent_node_job","agent_screenpipe"]
    static let readOnly=Set(names.filter{!["agent_cloud_compute","agent_mcp_call","agent_storage_write","agent_node_call"].contains($0)})
    static let colabReads:Set<String>=["get_subscription","list_runtime_specs","list_runtimes","get_runtime","list_sessions"]
    static let colabActions:Set<String>=["create_runtime","create_session","execute_code","delete_session","delete_runtime"]
    static let kaggleActions:Set<String>=["save_notebook"]
    static func mode(server:String,tool:String,schema:[String:Any],cloud:Bool,write:Bool=false,explicitlyApproved:Bool=false)->String? {
        let annotations=schema["annotations"] as? [String:Any] ?? [:]
        if server=="colab" {
            if colabReads.contains(tool) {return "read"}
            if cloud && colabActions.contains(tool) {return "compute"}
            return nil
        }
        if server=="kaggle" {
            if ["get_","list_","search_","download_"].contains(where:{tool.hasPrefix($0)}) {return "read"}
            if cloud && kaggleActions.contains(tool) {return "compute"}
            return nil
        }
        if annotations["readOnlyHint"] as? Bool == true && annotations["destructiveHint"] as? Bool != true {return "read"}
        if write && (annotations["destructiveHint"] as? Bool != true || explicitlyApproved) {return "write"}
        return nil
    }
    // An explicitly enrolled coding root is covered by the existing work-change grant.
    // Other mounted storage still requires the separate storage-write permission.
    static func storageWriteScope(capabilities:[String],mount:String,granted:[String])->String? {
        guard capabilities.contains("storage.write."+mount) else {return nil}
        if granted.contains("storage:write") {return "storage:write"}
        if capabilities.contains("workspace.storage-write."+mount),granted.contains("work-changes:write") {return "work-changes:write"}
        return nil
    }

    static func nodeScope(_ operation:String)->String? {
        if operation=="system.info" || operation=="gpu.info" || operation=="cloud.inventory" || operation=="cloud.github.inventory" || operation.hasPrefix("workspace.inspect.") {return "work-files:read"}
        if operation.hasPrefix("agent.exec.") || operation.hasPrefix("agent.opencode.") {return "work-changes:write"}
        if operation=="desktop.screenpipe.snapshot" {return "desktop:read"}
        return nil
    }
    static func knownRead(_ args:[String:Any])->Bool {
        guard let server=args["server"] as? String,let tool=args["tool"] as? String else {return false}
        return (server=="colab" || server=="kaggle") && mode(server:server,tool:tool,schema:[:],cloud:false)=="read"
    }
    static func readFailure(server:String,tool:String,code:String)->[String:Any] {
        ["isError":true,"server":server,"tool":tool,"error":code,
         "hint":"Do not repeat this exact request. Try another approved source or report that this result is unavailable."]
    }
    static func compact(_ descriptor:[String:Any])->[String:Any] {
        let schema=descriptor["inputSchema"] as? [String:Any] ?? [:]
        let properties=schema["properties"] as? [String:Any] ?? [:]
        let required=schema["required"] as? [String] ?? []
        let server=descriptor["server"] as? String ?? ""
        let tool=descriptor["tool"] as? String ?? ""
        return ["server":server,"tool":tool,"mode":descriptor["mode"] ?? "approval-required",
                "required":required,"parameters":Array(properties.keys.sorted().prefix(12)),
                "description":String((descriptor["description"] as? String ?? "").prefix(140))]
    }
    static func schemaPage(_ descriptor:[String:Any],offset:Int)throws->[String:Any] {
        let schema=descriptor["inputSchema"] as? [String:Any] ?? [:]
        let bytes=try JSONSerialization.data(withJSONObject:schema,options:[.sortedKeys])
        let text=String(decoding:bytes,as:UTF8.self)
        guard offset>=0,offset<=text.count else {throw AgentPreflightRejection("invalid-schema-offset")}
        let page=String(text.dropFirst(offset).prefix(2400))
        let end=offset+page.count
        return ["schemaPage":page,"offset":offset,"nextOffset":end<text.count ? end as Any:NSNull(),"totalCharacters":text.count]
    }
    static func ownedPrefix(_ run:UUID)->String {"miata-"+run.uuidString.lowercased()}
    static func cloudArguments(server:String,tool:String,args:[String:Any],run:UUID,operation:UUID)throws->[String:Any] {
        let prefix=ownedPrefix(run)
        func deny() -> AgentPreflightRejection {AgentPreflightRejection("cloud-operation-outside-run-scope")}
        if server=="colab" {
            let runtime="runtimes/"+prefix
            let session=runtime+"/sessions/"+prefix
            switch tool {
            case "create_runtime":
                guard let requested=args["runtime"] as? [String:Any],
                      let spec=requested["runtimeSpec"] as? [String:Any],
                      spec["variant"] as? String=="VARIANT_CPU",
                      spec["accelerator"] as? String=="NONE",
                      spec["shape"] as? String=="SHAPE_STANDARD" else {throw deny()}
                return ["runtimeId":prefix,"requestId":operation.uuidString.lowercased(),"runtime":["runtimeSpec":spec]]
            case "create_session":
                guard args["parent"] as? String==runtime else {throw deny()}
                return ["parent":runtime,"sessionId":prefix]
            case "execute_code":
                guard args["session"] as? String==session, args["runtime"]==nil,
                      let code=args["code"] as? String,!code.isEmpty,code.utf8.count<=6000 else {throw deny()}
                return ["session":session,"code":code,"executionId":operation.uuidString.lowercased()]
            case "delete_session":
                guard args["name"] as? String==session else {throw deny()}
                return ["name":session]
            case "delete_runtime":
                guard args["name"] as? String==runtime else {throw deny()}
                return ["name":runtime,"allowMissing":true]
            default:throw deny()
            }
        }
        if server=="kaggle",tool=="save_notebook" {
            guard let request=args["request"] as? [String:Any],
                  let text=(request["text"] ?? request["textNullable"]) as? String,!text.isEmpty,text.utf8.count<=6000,
                  request["id"]==nil,request["idNullable"]==nil,
                  request["slug"]==nil,request["slugNullable"]==nil else {throw deny()}
            // New private CPU notebook only. Existing notebooks, external
            // publication, network access, and competition submissions are excluded.
            return ["request":["newTitle":prefix,"text":text,"language":"python","kernelType":"script",
                    "isPrivate":true,"enableGpu":false,"enableTpu":false,"enableInternet":false,
                    "sessionTimeoutSeconds":300,"kernelExecutionType":"SaveAndRunAll"]]
        }
        throw deny()
    }
    // Cloud metadata contains connection tokens. Strip them before persisting model evidence.
    static func sanitized(_ value:Any,depth:Int=0)->Any {
        guard depth<32 else {return "[omitted]"}
        if let dict=value as? [String:Any] {
            var result:[String:Any]=[:]
            for (key,val) in dict {
                let lower=key.lowercased().replacingOccurrences(of:"_",with:"").replacingOccurrences(of:"-",with:"")
                if ["connectioninfo","token","accesstoken","refreshtoken","authorization","apikey","password","clientsecret","secret","signedurl"].contains(lower) {continue}
                result[key]=sanitized(val,depth:depth+1)
            }
            return result
        }
        if let array=value as? [Any] {return array.map{sanitized($0,depth:depth+1)}}
        if let s=value as? String,let json=try? JSONSerialization.jsonObject(with:Data(s.utf8)),JSONSerialization.isValidJSONObject(json),
           let data=try? JSONSerialization.data(withJSONObject:sanitized(json,depth:depth+1),options:[.sortedKeys]) {
            return String(decoding:data,as:UTF8.self)
        }
        return value
    }
}
