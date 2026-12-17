import SwiftUI
import UIKit
import MiataCore
import UniformTypeIdentifiers
import SafariServices

struct ContentView: View {
    @EnvironmentObject var appState: AppState
    @State private var keyboardVisible=false
    @State private var archivePassphrase = ""
    @State private var showingArchivePicker = false
    @State private var resumeTarget:LocalNodeMaintenance?
    @State private var confirmCloudStop=false
    @State private var showNativeCloudReview=false
    @State private var nativeEnrollmentTarget:NativeCodespace?
    @State private var confirmHotwireMCPApproval = false
    @State private var cloudToolSelection:MiataServer.CloudToolReview?

    var body: some View {
        NavigationView {
            Form {
                Section("Services") {
                    statusRow("Server", status: appState.serverStatus)
                    Toggle("HTTP server", isOn: Binding(
                        get: { appState.serverRunning },
                        set: { appState.setServerRunning($0) }
                    ))
                    statusRow("Provider", status: appState.providerStatus)
                    statusRow("MCP", status: appState.mcpBaseURL.isEmpty ? "Native tools" : "Native + bridge")
                    statusRow("ChatGPT tunnel", status: appState.tunnelStatus)
                    statusRow("Tailscale probe", status: appState.tailscaleStatus)
                }

                Section("Control ledger") {
                    Text(appState.controlStorageStatus).font(.caption)
                    Button("Check control storage") {appState.refreshControlStorageStatus()}
                    Text("SQLite is authoritative after migration. The original JSON is retained for recovery, not automatic downgrade.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("Node maintenance") {
                    Button("Refresh node status") {appState.refreshNodeMaintenance()}
                        .disabled(appState.nodeMaintenanceBusy)
                    Text(appState.nodeMaintenanceNotice).font(.caption)
                    ForEach(appState.nodeMaintenanceRows) { row in
                        VStack(alignment:.leading,spacing:6) {
                            Text(row.id).font(.headline)
                            Text(row.draining ? "Draining" : "Normal")
                            Text(row.heartbeatFresh ? "Recent heartbeat" : "Heartbeat stale").font(.caption)
                            Text("Queued: \(row.queued) · Active: \(row.active) · Uncertain: \(row.uncertain)").font(.caption)
                            if row.draining {
                                Button("Review resume") {resumeTarget=row}
                                    .disabled(!row.canResume || appState.nodeMaintenanceBusy)
                            } else {
                                Button("Drain node") {appState.changeNodeMaintenance(id:row.id,draining:true)}
                                    .disabled(appState.nodeMaintenanceBusy)
                            }
                        }
                    }
                }
                .sheet(item:$resumeTarget) { target in
                    NavigationView {
                        Form {
                            Section("Selected node") {
                                Text(target.id).font(.headline)
                                Text("Queued: \(target.queued)")
                                Text("Active: \(target.active)")
                                Text("Uncertain: \(target.uncertain)")
                            }
                            Section {
                                Text("Verify the intended worker is running with the correct configuration. Queued jobs may start immediately. MIATA will recheck the current heartbeat and job counts.")
                                Button("Resume this node") {
                                    let id=target.id
                                    appState.changeNodeMaintenance(id:id,draining:false)
                                    resumeTarget=nil
                                }
                                .disabled(appState.nodeMaintenanceBusy)
                                Button("Cancel",role:.cancel) {resumeTarget=nil}
                            }
                        }
                        .navigationTitle("Review resume")
                    }
                }

                Section("GitHub Codespaces · native") {
                    Text("Direct GitHub API. No MSI or local CLI required. Inventory only in this build.").font(.caption)
                    Link("Create scoped GitHub token",destination:URL(string:"https://github.com/settings/tokens/new?scopes=codespace&description=MIATA")!)
                    SecureField("Codespaces token",text:$appState.codespacesToken)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Verify and connect GitHub") {appState.refreshNativeCodespaces(connect:true)}
                        .disabled(appState.codespacesToken.isEmpty || appState.nativeCodespacesBusy)
                    Button("Refresh direct inventory") {appState.refreshNativeCodespaces()}
                        .disabled(appState.nativeCodespacesBusy)
                    Text(appState.nativeCodespacesNotice).font(.caption)
                    ForEach(appState.nativeCodespaces) {space in
                        VStack(alignment:.leading) {
                            Text(space.repository).font(.headline)
                            Text(space.name).font(.caption)
                            Text(space.state).font(.caption)
                            Button("Review worker enrollment") {nativeEnrollmentTarget=space}
                                .sheet(item:$nativeEnrollmentTarget) {target in
                                    NavigationView {
                                        Form {
                                            Text(target.repository)
                                            Text(target.name)
                                            Text("Creates a dedicated worker credential for this exact Codespace. Replaces previous enrollment. Does not start compute.")
                                            Button("Enroll this worker") {
                                                appState.enrollNativeWorker(target)
                                                nativeEnrollmentTarget=nil
                                            }
                                            Button("Cancel",role:.cancel) {nativeEnrollmentTarget=nil}
                                        }.navigationTitle("Worker enrollment")
                                    }
                                }
                        }
                    }
                    Section("Reusable cloud runtime") {
                        Text("Configured runtime repository").font(.caption)
                        Text("Authorize the private runtime once. New workspaces from it can claim only the current exact managed session. Never share this token with other repositories.").font(.caption)
                        Button("Authorize reusable runtime") {appState.authorizeRuntimePool()}
                        if !appState.runtimePoolSecret.isEmpty {
                            Button("Copy runtime pool secret") {appState.copyRuntimePoolSecret()}
                        }
                        Text(appState.runtimePoolNotice).font(.caption)
                        Link("Runtime Codespaces secrets",destination:URL(string:"https://github.com/settings/codespaces")!)
                        Button("Revoke runtime authorization",role:.destructive) {appState.revokeRuntimePool()}
                    }
                    Text(appState.nativeWorkerEnrollmentNotice).font(.caption)
                    if !appState.nativeWorkerSecret.isEmpty {
                        Button("Copy worker secret") {appState.copyNativeWorkerSecret()}
                    }
                    Link("GitHub Codespaces secrets",destination:URL(string:"https://github.com/settings/codespaces")!)
                    Text(appState.nativeCloudAccessNotice).font(.caption)
                    Link("GitHub billing settings",destination:URL(string:"https://github.com/settings/billing")!)
                    Button("Review managed Codespaces access") {showNativeCloudReview=true}
                        .sheet(isPresented:$showNativeCloudReview) {
                            NavigationView {
                                Form {
                                    Text("Enable only after confirming GitHub will block paid Codespaces usage. MIATA cannot verify the account budget. Each launch requires a time-limited exact target. If MIATA loses connectivity, stopping at the deadline is not guaranteed.")
                                    Button("I verified the spending block; enable") {
                                        appState.setNativeCloudAccess(enabled:true)
                                        showNativeCloudReview=false
                                    }
                                    Button("Cancel",role:.cancel) {showNativeCloudReview=false}
                                }.navigationTitle("Native cloud access")
                            }
                        }
                    Button("Revoke native cloud access",role:.destructive) {appState.setNativeCloudAccess(enabled:false)}
                    Button("Disconnect GitHub from MIATA",role:.destructive) {appState.disconnectNativeCodespaces()}
                        .disabled(appState.nativeCodespacesBusy)
                }
                Section("HOTWIRE cloud lifecycle") {
                    Text(appState.hotwireCloudStopStatus).font(.caption)
                    Button("Enable stop-only access") { confirmCloudStop=true }
                        .confirmationDialog("Allow HOTWIRE to request Codespace stops?",isPresented:$confirmCloudStop,titleVisibility:.visible) {
                            Button("Enable stop-only access") {appState.setHotwireCloudStopAccess(enabled:true)}
                            Button("Cancel",role:.cancel) {}
                        } message: {
                            Text("Each exact Codespace requires separate review and approval. This does not authorize starting or creating compute.")
                        }
                    Button("Revoke cloud stop access",role:.destructive) {appState.setHotwireCloudStopAccess(enabled:false)}
                }

                Section("HOTWIRE MCP review") {
                    Text(appState.hotwireMCPStatus).font(.caption)
                    Button("Enable read-only review") { appState.setHotwireMCPAccess(read:true,approve:false) }
                    Button("Enable schema approval") { confirmHotwireMCPApproval=true }
                        .confirmationDialog("Allow paired HOTWIRE to approve changed tool schemas?",isPresented:$confirmHotwireMCPApproval,titleVisibility:.visible) {
                            Button("Enable exact-schema approval") { appState.setHotwireMCPAccess(read:true,approve:true) }
                            Button("Cancel",role:.cancel) {}
                        } message: {
                            Text("This does not allow adding servers or changing tool allowlists. Each changed fingerprint must be reviewed separately.")
                        }
                    Button("Revoke MCP review access",role:.destructive) { appState.setHotwireMCPAccess(read:false,approve:false) }
                }

                Section("ChatGPT Secure MCP Tunnel") {
                    TextField("Tunnel ID", text: $appState.tunnelID)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .disabled(appState.tunnelRunning)
                    SecureField(appState.hasSavedTunnelKey ? "Runtime key saved (optional replacement)" : "Tunnel runtime API key", text: $appState.tunnelRuntimeKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .disabled(appState.tunnelRunning)
                    Text("Use a dedicated tunnel or stop its previous client before connecting. Credentials stay in Keychain; this exposes MIATA native tools through your authorized tunnel.")
                        .font(.caption)
                    Button(appState.tunnelRunning ? "Stop tunnel" : "Connect tunnel") {
                        if appState.tunnelRunning { appState.stopSecureTunnel() } else { appState.startSecureTunnel() }
                    }.disabled(!appState.tunnelRunning && (appState.tunnelID.isEmpty || (appState.tunnelRuntimeKey.isEmpty && !appState.hasSavedTunnelKey)))
                }

                Section("Codex sign-in") {
                    Text(appState.codexEmail ?? appState.codexLoginStatus)
                        .font(.footnote)
                    Button(appState.isCodexSigningIn ? "Signing in…" : "Continue with ChatGPT") { appState.startCodexLogin() }
                        .disabled(appState.isCodexSigningIn)
                }

                Section("Accounts & reauthorization") {
                    NavigationLink("Manage provider accounts") {
                        ProviderAccountRecoveryView(server: appState.accountRecoveryServer)
                    }
                    Text("Repair individual accounts without importing the archive again.").font(.caption)
                }

                Section("Provider configuration") {
                    TextField("Base URL", text: $appState.providerBaseURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Model", text: $appState.providerModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("API key", text: $appState.providerAPIKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Save provider settings") {
                        appState.saveProviderSettings()
                    }
                    .disabled(!appState.canSaveProviderSettings)
                }

                Section("Router catalogue & fallback") {
                    Text("\(appState.routerModelIDs.count) available routes")
                    Button("Refresh routes") { appState.refreshRouterCatalogue() }
                    if !appState.routerModelIDs.isEmpty {
                        Text(appState.routerModelIDs.joined(separator: "\n"))
                            .font(.caption.monospaced()).textSelection(.enabled)
                            .lineLimit(12)
                    }
                    Text("Combo fields: id, name, primary, fallbacks, includedQuotaFallbacks. Unclassified fallbacks are blocked. Only mark routes with confirmed included quota.")
                        .font(.caption)
                    TextEditor(text: $appState.routerCombosText)
                        .font(.caption.monospaced()).frame(minHeight: 100)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Save routing policy") { appState.saveRouterCombos() }
                    Text(appState.routerPolicyStatus).font(.caption)
                }

                Section("MCP tool access") {
                    Text(appState.allMCPToolsStatus).font(.caption)
                    Button("Allow all tools on enabled MCP servers") {appState.setAllMCPToolsPolicy(true)}
                        .disabled(appState.allMCPToolsBusy)
                    Text("Tools may read private data, change accounts, or consume compute quota. Disabled and quarantined servers stay blocked. Changed schemas still require review.").font(.caption)
                    Button("Restore explicit tool allowlists",role:.destructive) {appState.setAllMCPToolsPolicy(false)}
                        .disabled(appState.allMCPToolsBusy)
                    Button("Refresh policy status") {appState.refreshAllMCPToolsPolicy()}
                }
                Section("Extension catalogue") {
                    NavigationLink(destination:ExtensionCatalogView().environmentObject(appState)) {
                        Label("Browse and install extensions",systemImage:"square.grid.2x2")
                    }
                }
                Section("Direct MCP servers") {
                    Picker("Server", selection: $appState.directMCPName) {
                        ForEach(DirectMCP.entries, id: \.name) { entry in
                            Text(entry.name).tag(entry.name)
                        }
                    }
                    SecureField("Server access token (if needed)", text: $appState.directMCPBearer)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Save / clear server credential") { appState.saveDirectMCP() }
                    Text(appState.directMCPStatus).font(.caption)
                    if ["colab","kaggle"].contains(appState.directMCPName) {
                        Button("Discover and review cloud tools") {
                            appState.loadCloudToolReviews(appState.directMCPName)
                        }.disabled(appState.cloudToolReviewBusy)
                        Text(appState.cloudToolReviewStatus).font(.caption)
                        ForEach(appState.cloudToolReviews.filter{$0.server==appState.directMCPName}) { item in
                            Button {
                                cloudToolSelection=item
                            } label: {
                                HStack {
                                    Text(item.name)
                                    Spacer()
                                    Text(item.approved ? "Approved" : "Review").font(.caption)
                                }
                            }.disabled(appState.cloudToolReviewBusy)
                        }
                        .sheet(item:$cloudToolSelection) { item in
                            NavigationView {
                                Form {
                                    Section("Untrusted tool schema") {
                                        Text(item.server+" / "+item.name).font(.headline)
                                        Text(item.fingerprint).font(.caption).textSelection(.enabled)
                                        Text(item.descriptor).font(.system(.caption,design:.monospaced)).textSelection(.enabled)
                                    }
                                    Section("Permission") {
                                        Text("Approval allows this exact tool to run through MIATA. Some tools can create compute, consume quota or change data. Review the full schema before approving.").font(.footnote)
                                        Button(item.approved ? "Already approved" : "Approve this exact tool") {
                                            appState.approveCloudToolReview(item)
                                            cloudToolSelection=nil
                                        }.disabled(item.approved || appState.cloudToolReviewBusy)
                                        Button("Cancel") {cloudToolSelection=nil}
                                    }
                                }.navigationTitle("Cloud tool review")
                            }
                        }
                    }
                    if DirectMCP.entries.first(where: { $0.name == appState.directMCPName })?.authentication == "oauth" {
                        TextField("OAuth client ID (optional)", text: $appState.mcpOAuthClientID)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("OAuth scopes (space separated)", text: $appState.mcpOAuthScopes)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Sign in to MCP server") { appState.startMCPAuthorization() }
                            .disabled(appState.isMCPSigningIn)
                    }
                    if appState.directMCPName == "colab" {
                        Text("Use your registered Google OAuth client for persistent Colab authorization.").font(.caption)
                        TextField("Google OAuth client ID",text:$appState.mcpOAuthClientID)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Google sign-in (offline access)") { appState.startMCPAuthorization() }
                            .disabled(appState.isMCPSigningIn || appState.mcpOAuthClientID.isEmpty)
                        SecureField("Existing offline refresh token",text:$appState.colabRefreshToken)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Client secret (only if required)",text:$appState.colabClientSecret)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Verify and save offline grant") { appState.enrollColabRefreshGrant() }
                            .disabled(appState.isMCPSigningIn || appState.mcpOAuthClientID.isEmpty || appState.colabRefreshToken.isEmpty)
                        Text("Sign-in requires an iOS OAuth client with its callback URL scheme configured for this app. An existing authorized offline grant can be imported instead. Pasted access tokens alone expire.").font(.caption)
                        Link("Google Colab API setup", destination: URL(string: "https://developers.google.com/colab/api/reference/mcp")!)
                    }
                    if appState.directMCPName == "kaggle" {
                        Text("Use OAuth when supported, or create a Kaggle API token and save it in the secure field above.").font(.caption)
                        Link("Manage Kaggle API tokens", destination: URL(string: "https://www.kaggle.com/settings")!)
                    }
                    Text("OAuth requires a compatible public client or server registration support.").font(.caption)
                }
                Section("MCP bridge") {
                    TextField("Bridge URL", text: $appState.mcpBaseURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Bridge token", text: $appState.mcpToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Server mappings (JSON)", text: $appState.mcpServerMappings)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("MCP server mappings as JSON object from local names to bridge names")
                    Button("Save MCP bridge") {
                        appState.saveMCPSettings()
                    }
                    .disabled(appState.mcpBaseURL.isEmpty || appState.mcpToken.isEmpty)
                }

                Section("OmniRoute migration") {
                    SecureField("Archive passphrase", text: $archivePassphrase)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Choose archive and inspect") {
                        showingArchivePicker = true
                    }
                    .disabled(archivePassphrase.utf16.count < 12 || appState.isImportingArchive)
                    if appState.hasSavedMigrationArchive {
                        Button("Reinspect saved encrypted archive") {
                            appState.reinspectSavedMigrationArchive(passphrase: archivePassphrase)
                            archivePassphrase = ""
                        }
                        .disabled(archivePassphrase.utf16.count < 12 || appState.isImportingArchive)
                    }
                    Button("Authorize one USB archive upload") {
                        appState.authorizeMigrationUpload()
                    }
                    Button("Refresh migration inbox") {
                        appState.refreshPendingMigrationArchive()
                    }
                    if let token = appState.migrationUploadToken {
                        Text("Temporary upload token (use once): \(token)")
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                    if let receipt = appState.migrationUploadReceipt {
                        Text("Upload receipt: \(receipt)")
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                    if let pendingArchiveName = appState.pendingArchiveName {
                        Text("Pending encrypted archive: \(pendingArchiveName)")
                            .font(.footnote)
                        Button("Inspect pending archive with passphrase") {
                            appState.consumePendingMigrationArchive(passphrase: archivePassphrase)
                            archivePassphrase = ""
                        }
                        .disabled(archivePassphrase.utf16.count < 12 || appState.isImportingArchive)
                        Button("Discard pending archive", role: .destructive) {
                            appState.cancelMigrationUpload()
                        }
                    }
                    if appState.isImportingArchive {
                        ProgressView("Decrypting archive…")
                    }
                    Text(appState.migrationStatus)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    if let identity = appState.archiveIdentity {
                        Text("Selected: \(identity.fileName) · \(identity.byteCount) bytes · SHA-256 \(identity.sha256)")
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                    Button("Run synthetic archive self-test") {
                        appState.runSyntheticArchiveSelfTest()
                    }
                    Text("Synthetic self-test: \(appState.syntheticSelfTestStatus)")
                        .font(.footnote)
                        .accessibilityIdentifier("syntheticArchiveSelfTestStatus")
                    if let summary = appState.migrationSummary {
                        Text("Exported: \(summary.exportedAt ?? "Unknown") · Provider transfer: \(summary.providerTransferAvailable ? "present; separately sealed" : "empty") · MCP clients: \(summary.clientCount), servers: \(summary.serverCount)")
                            .font(.footnote)
                            .textSelection(.enabled)
                        Text("MCP client configs are summarized only; local process definitions cannot be run as Miata’s remote bridge.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    if !appState.unsupportedReasonCounts.isEmpty {
                        Text("Import diagnostics (counts only): " + appState.unsupportedReasonCounts.keys.sorted().map { "\($0): \(appState.unsupportedReasonCounts[$0] ?? 0)" }.joined(separator: ", "))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    if !appState.pendingProviders.isEmpty {
                        Text("Validated accounts: \(appState.pendingProviders.count). Applying will add these accounts without replacing existing providers.")
                            .font(.footnote)
                        if !appState.pendingNativeProviderLabels.isEmpty {
                            Text("Native adapters: " + appState.pendingNativeProviderLabels.joined(separator: ", "))
                                .font(.footnote)
                        }
                        Button("Apply imported provider accounts") {
                            appState.applyProviderTransfer()
                        }
                        .disabled(appState.isApplyingProviderTransfer)
                    }
                }

                Section("Server") {
                    HStack {
                        Text("Address")
                        Spacer()
                        Text("localhost:20128")
                            .foregroundColor(.secondary)
                    }
                    if let token = appState.serverToken {
                        Text(token)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                            .accessibilityLabel("Server access token")
                        Button("Hide server access token", role: .destructive) {
                            appState.hideServerToken()
                        }
                    } else {
                        Button("Reveal server access token") {
                            appState.revealServerToken()
                        }
                    }
                    Text("Reveal only when pairing a trusted client. Hide it when finished; anyone with this token can access the server.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section("Logs") {
                    ForEach(appState.logs, id: \.self) { log in
                        Text(log)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.green)
                    }
                }
            }
            .safeAreaInset(edge:.bottom,spacing:0) {
                if keyboardVisible {
                    HStack {
                        Spacer()
                        Button {
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),to:nil,from:nil,for:nil)
                        } label: {Label("Done",systemImage:"keyboard.chevron.compact.down").font(.body.weight(.semibold))}
                    }.padding(.horizontal,20).padding(.vertical,9).background(.ultraThinMaterial)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for:UIResponder.keyboardWillShowNotification)) {_ in keyboardVisible=true}
            .onReceive(NotificationCenter.default.publisher(for:UIResponder.keyboardWillHideNotification)) {_ in keyboardVisible=false}
            .navigationTitle("Miata · build \(appState.buildID)")
            .fullScreenCover(item: $appState.codexBrowser, onDismiss: { if appState.isCodexSigningIn { appState.cancelCodexBrowser() } }) { browser in
                CodexSafariView(url: browser.url, onCancel: { appState.cancelCodexBrowser() })
                    .ignoresSafeArea()
            }
            .fileImporter(isPresented: $showingArchivePicker, allowedContentTypes: [UTType.json]) { result in
                switch result {
                case .success(let url):
                    appState.importMigrationArchive(at: url, passphrase: archivePassphrase)
                    archivePassphrase = ""
                case .failure:
                    appState.migrationStatus = "Import failed at file selection."
                    appState.migrationFailure = "file selection"
                }
            }
        }
    }

    private func statusRow(_ title: String, status: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(status)
                .foregroundColor(.secondary)
        }
    }
}

struct CodexBrowserPresentation: Identifiable {
    let id = UUID()
    let url: URL
}

struct CodexSafariView: UIViewControllerRepresentable {
    let url: URL
    let onCancel: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onCancel: onCancel) }
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.delegate = context.coordinator
        controller.dismissButtonStyle = .cancel
        return controller
    }
    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let onCancel: () -> Void
        init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { onCancel() }
    }
}