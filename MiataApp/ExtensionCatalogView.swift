import SwiftUI
import MiataCore

struct ExtensionCatalogView: View {
    @EnvironmentObject var appState: AppState
    @State private var query=""
    @State private var results:[ExtensionCatalog.Item]=[]
    @State private var servers:[String:Bool]=[:]
    @State private var skills:[ExtensionCatalog.Skill]=[]
    @State private var status="Search by name or capability."
    @State private var busy=false
    @State private var selected:ExtensionCatalog.Item?
    @State private var preview:ExtensionCatalog.Skill?
    @State private var selection:String?
    @State private var bearer=""
    @State private var auth="optional"
    @State private var activateConfirm=false
    var body:some View {
        List {
            Section("Discover") {
                TextField("Search MCPs and skills",text:$query).onSubmit(search)
                Button("Search catalogues",action:search).disabled(busy || query.trimmingCharacters(in:.whitespaces).count<2)
                if busy {ProgressView()}
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            if !results.isEmpty {
                Section("Results") {
                    ForEach(results) { item in
                        VStack(alignment:.leading,spacing:6) {
                            Text(item.name).font(.headline)
                            Text(item.kind+" · "+item.source+(item.version.map{" · "+$0} ?? "")).font(.caption)
                            if !item.description.isEmpty {Text(item.description).font(.caption).lineLimit(4)}
                            if let endpoint=item.endpoint {Text(endpoint).font(.caption2).textSelection(.enabled)}
                            if item.kind=="Skill" {
                                Button("Inspect skill"){inspect(item)}.disabled(busy || skills.contains{$0.id==String(item.id.dropFirst(6))})
                            } else if item.endpoint != nil {
                                Button(servers[item.name] == nil ? "Add for review" : "Already configured"){selected=item}.disabled(busy || servers[item.name] != nil)
                            } else {
                                Text("Requires a node or unsupported configuration").font(.caption).foregroundStyle(.secondary)
                            }
                            if let raw=item.url,let url=URL(string:raw),url.scheme=="https" {Link("View source",destination:url).font(.caption)}
                        }
                    }
                }
            }
            Section("Installed MCPs") {
                ForEach(servers.keys.sorted(),id:\.self) { name in
                    HStack {
                        Text(name).font(.caption)
                        Spacer()
                        if servers[name]==true {Text("Enabled").font(.caption).foregroundStyle(.secondary)}
                        else {Button("Configure"){selection=name;auth="optional";bearer=""}.font(.caption)}
                    }
                }
            }
            Section("Installed skills") {
                Text("icm-architect · built in").font(.caption)
                ForEach(skills,id:\.id) { skill in
                    VStack(alignment:.leading) {
                        Text(skill.id)
                        Text(String(skill.revision.prefix(12))+" · "+String(skill.files.count)+" files").font(.caption)
                        Button("Remove",role:.destructive){remove(skill.id)}.disabled(busy)
                    }
                }
            }
            Section("More catalogues") {
                ForEach(Array(ExtensionCatalog.directories.enumerated()),id:\.offset) { record in
                    let entry=record.element
                    if let url=URL(string:entry.1) {Link(entry.0,destination:url)}
                }
                Text("External directories open in your browser. Executable plugin bundles and node-hosted packages are not installed by this version.").font(.caption)
            }
        }
        .navigationTitle("Extensions")
        .task {await refresh()}
        .sheet(item:$selected) { item in
            NavigationView {Form {
                Section("Review remote server") {
                    Text(item.name)
                    Text(item.endpoint ?? "No endpoint").textSelection(.enabled)
                    Text("Adds a quarantined server; no request or tool execution occurs until activation. Confirm the publisher and endpoint independently.").font(.caption)
                }
                Button("Add to MIATA"){installRemote(item)}.disabled(busy)
            }.navigationTitle("Install MCP").toolbar {ToolbarItem(placement:.cancellationAction){Button("Cancel"){selected=nil}}}}
        }
        .sheet(item:$preview) { skill in
            NavigationView {Form {
                Section("Pinned snapshot") {
                    Text(skill.id)
                    Text(skill.origin).font(.caption)
                    Text(skill.revision).font(.caption).textSelection(.enabled)
                    Text(skill.digest).font(.caption2).textSelection(.enabled)
                    Text("Review instructions and supporting files. Imported content is untrusted; scripts are never automatically run.").font(.caption)
                }
                ForEach(skill.files.keys.sorted(),id:\.self){path in
                    Section(path){Text(skill.files[path] ?? "").font(.caption).textSelection(.enabled)}
                }
                Button("Approve and install"){installSkill(skill)}.disabled(busy)
            }.navigationTitle("Inspect skill").toolbar{ToolbarItem(placement:.cancellationAction){Button("Cancel"){preview=nil}}}}
        }
        .sheet(isPresented:Binding(get:{selection != nil},set:{if !$0 {selection=nil;bearer=""}})) {
            NavigationView {Form {
                Section("Activate server") {
                    Text(selection ?? "")
                    Picker("Authentication",selection:$auth) {
                        Text("None / optional token").tag("optional")
                        Text("Bearer token").tag("bearer")
                        Text("OAuth").tag("oauth")
                    }
                    if auth != "oauth" {SecureField("Access token",text:$bearer).textInputAutocapitalization(.never).autocorrectionDisabled()}
                    Text("Activating allows MIATA to contact the remote host. If Allow All Tools is enabled, its newly discovered tools may be made available to agents. Review the publisher and permissions.").font(.caption)
                    Button("Activate"){activateConfirm=true}.disabled(busy || (auth=="bearer" && bearer.isEmpty))
                }
            }.navigationTitle("Configure MCP").toolbar{ToolbarItem(placement:.cancellationAction){Button("Cancel"){selection=nil;bearer=""}}}
            .alert("Allow this MCP server?",isPresented:$activateConfirm){
                Button("Activate",role:.destructive){activate()}
                Button("Cancel",role:.cancel){}
            } message:{Text("This is an external service. Existing MIATA tool access policies apply.")}
            }
        }
    }
    private func search(){
        guard !busy else{return}
        busy=true;status="Searching live registries..."
        let q=query
        Task {
            let response=await ExtensionCatalog.search(q)
            results=response.items
            status="Found "+String(results.count)+" results"+(response.unavailable.isEmpty ? "" : " · Unavailable: "+response.unavailable.joined(separator:", "))
            busy=false
        }
    }
    private func refresh() async {
        do {servers=try await appState.catalogServerList();skills=await appState.catalogSkillList()}
        catch {status="Could not load installed extensions."}
    }
    private func inspect(_ item:ExtensionCatalog.Item){
        busy=true
        Task {
            do {preview=try await ExtensionCatalog.fetchSkill(item);status="Snapshot resolved."}
            catch {status="Skill import unavailable: "+String(describing:error)}
            busy=false
        }
    }
    private func installRemote(_ item:ExtensionCatalog.Item){
        busy=true
        Task {
            do {try await appState.catalogAddRemote(item);selected=nil;status="Added for review.";await refresh()}
            catch {status="MCP not added: "+String(describing:error);selected=nil}
            busy=false
        }
    }
    private func activate(){
        guard let name=selection else{return}
        let token=bearer,mode=auth
        bearer="";selection=nil;busy=true
        Task {
            do {
                let count=try await appState.catalogEnableRemote(name,token:token,auth:mode)
                status=mode=="oauth" ? "Complete OAuth in Direct MCP settings." : "Enabled · "+String(count)+" approved tools discovered."
                if mode=="oauth" {appState.directMCPName=name;appState.startMCPAuthorization()}
            } catch {status="Activation or discovery failed. Check installed status and credential."}
            await refresh();busy=false
        }
    }
    private func installSkill(_ skill:ExtensionCatalog.Skill){
        busy=true
        Task {
            do {try await appState.catalogAddSkill(skill);status="Installed pinned skill.";preview=nil;await refresh()}
            catch {status="Skill installation failed: "+String(describing:error);preview=nil}
            busy=false
        }
    }
    private func remove(_ id:String){
        busy=true
        Task {
            do {try await appState.catalogDeleteSkill(id);status="Removed skill.";await refresh()}
            catch {status="Could not remove skill."}
            busy=false
        }
    }
}

