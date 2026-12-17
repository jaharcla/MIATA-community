import SwiftUI
import AuthenticationServices
import UIKit
import CryptoKit
import Security
import MiataCore
import MiataProvider
import FlyingFox
import FlyingSocks

@main
struct MiataApp: App {
    @StateObject private var appState = AppState()
    @Environment(\.scenePhase) private var scenePhase
    
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appState)
                .preferredColorScheme(.dark)
                .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
                .onChange(of: scenePhase) { phase in
                    appState.handleScenePhase(phase)
                }
        }
    }
}

@MainActor
final class AppState: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    @Published var mcpOAuthClientID = "138671260821-p3lvsl230lp6d63cto2dtmj84f0p6avb.apps.googleusercontent.com"
    @Published var mcpOAuthScopes = ""
    @Published var colabRefreshToken = ""
    @Published var colabClientSecret = ""

    func enrollColabRefreshGrant() {
        guard !isMCPSigningIn else { return }
        let id = mcpOAuthClientID.trimmingCharacters(in:.whitespacesAndNewlines)
        let refresh = colabRefreshToken.trimmingCharacters(in:.whitespacesAndNewlines)
        let secret = colabClientSecret.isEmpty ? nil : colabClientSecret
        colabRefreshToken = ""; colabClientSecret = ""
        isMCPSigningIn = true
        directMCPStatus = "Verifying Colab offline authorization"
        Task {
            defer { isMCPSigningIn = false }
            do {
                try await server.enrollColabRefreshGrant(clientID:id,refreshToken:refresh,clientSecret:secret)
                directMCPStatus = "Colab verified; automatic refresh enabled"
            } catch {
                directMCPStatus = "Colab authorization failed; check client, grant and enabled API"
            }
        }
    }
    @Published private(set) var isMCPSigningIn = false
    private var mcpWebSession: ASWebAuthenticationSession?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }.first(where: { $0.isKeyWindow }) ?? ASPresentationAnchor()
    }

    func startMCPAuthorization() {
        guard !isMCPSigningIn else { return }
        let name = directMCPName
        let entered = mcpOAuthClientID.trimmingCharacters(in:.whitespacesAndNewlines)
        let normalized = entered.hasPrefix("http://") ? String(entered.dropFirst(7)) : (entered.hasPrefix("https://") ? String(entered.dropFirst(8)) : entered)
        let client = normalized.isEmpty ? nil : normalized
        let scopes = mcpOAuthScopes.split(separator: " ").map(String.init)
        isMCPSigningIn = true
        directMCPStatus = "Preparing OAuth"
        Task {
            defer { isMCPSigningIn = false; mcpWebSession = nil }
            do {
                let attempt = try await server.beginMCPAuthorization(server: name, clientID: client, scopes: scopes)
                let callback: URL = try await withCheckedThrowingContinuation { continuation in
                    let session = ASWebAuthenticationSession(url: attempt.authorizationURL, callbackURLScheme: attempt.callbackScheme) { url, error in
                        if let url { continuation.resume(returning: url) }
                        else { continuation.resume(throwing: error ?? URLError(.cancelled)) }
                    }
                    session.presentationContextProvider = self
                    mcpWebSession = session
                    if !session.start() { continuation.resume(throwing: URLError(.cannotConnectToHost)) }
                }
                try await server.finishMCPAuthorization(server: name, attempt: attempt, callback: callback)
                directMCPStatus = "OAuth credential saved to Keychain"
            } catch {
                directMCPStatus = "OAuth unavailable or authorization cancelled"
            }
        }
    }
    @Published var logs: [String] = []
    @Published var serverRunning = false
    @Published var serverStatus = "Starting"
    @Published var providerBaseURL = ""
    @Published var providerModel = ""
    @Published var providerAPIKey = ""
    @Published private(set) var providerStatus = "Not configured"
    @Published private(set) var tunnelStatus = "Not configured"
    @Published private(set) var tailscaleStatus = "Checking"
    @Published var tunnelID = ""
    @Published var tunnelRuntimeKey = ""
    @Published private(set) var hasSavedTunnelKey = false
    @Published private(set) var tunnelRunning = false
    private var tunnelTask: Task<Void, Never>?
    private var tunnelGeneration = UUID()
    @Published var directMCPName = "github"
    @Published var directMCPBearer = ""
    @Published var directMCPStatus = "Credentials remain on-device."
    @Published var allMCPToolsStatus="Check current policy"
    @Published var allMCPToolsBusy=false
    func refreshAllMCPToolsPolicy() {
        Task {
            do {
                let enabled=try await server.allMCPToolsEnabled()
                allMCPToolsStatus=enabled ? "All valid tools allowed" : "Explicit tool allowlist"
            } catch {allMCPToolsStatus="Policy unavailable"}
        }
    }
    func setAllMCPToolsPolicy(_ enabled:Bool) {
        guard !allMCPToolsBusy else {return}
        allMCPToolsBusy=true
        Task {
            defer {allMCPToolsBusy=false}
            do {
                try await server.setAllMCPToolsEnabled(enabled)
                allMCPToolsStatus=enabled ? "All valid tools allowed" : "Explicit tool allowlist"
            } catch {allMCPToolsStatus="Policy change failed"}
        }
    }
    @Published var cloudToolReviews:[MiataServer.CloudToolReview] = []
    @Published var cloudToolReviewBusy=false
    @Published var cloudToolReviewStatus="Discover tools before approving individual schemas."

    func loadCloudToolReviews(_ name:String) {
        guard !cloudToolReviewBusy else {return}
        cloudToolReviewBusy=true
        cloudToolReviews=[]
        cloudToolReviewStatus="Discovering tools..."
        Task {
            defer {cloudToolReviewBusy=false}
            do {
                let items=try await server.reviewCloudTools(server:name)
                guard directMCPName==name else {return}
                cloudToolReviews=items
                cloudToolReviewStatus="Reviewable tools: "+String(items.count)+". Discovery does not execute tools."
            } catch {cloudToolReviewStatus="Discovery failed. Check the saved credential and connection."}
        }
    }

    func approveCloudToolReview(_ item:MiataServer.CloudToolReview) {
        guard !cloudToolReviewBusy,directMCPName==item.server else {return}
        cloudToolReviewBusy=true
        Task {
            defer {cloudToolReviewBusy=false}
            do {
                try await server.approveCloudTool(item)
                cloudToolReviews=try await server.reviewCloudTools(server:item.server)
                cloudToolReviewStatus="Approval saved: "+item.name
            } catch {cloudToolReviewStatus="Approval or refresh failed. Recheck before retrying."}
        }
    }
    @Published var controlStorageStatus="Not checked"
    func refreshControlStorageStatus() {
        Task { controlStorageStatus=await server.localControlStorageStatus() }
    }
    @Published var nativeCloudAccessNotice="Management requires a GitHub-enforced zero-paid-usage limit."
    func setNativeCloudAccess(enabled:Bool) {
        Task {
            do {
                try await server.setNativeCloudAccess(enabled:enabled)
                nativeCloudAccessNotice=enabled ? "HOTWIRE can manage one time-limited existing Codespace." : "New native cloud operations revoked; existing lease supervision continues."
            } catch {nativeCloudAccessNotice="Change refused. Check paired HOTWIRE."}
        }
    }
    @Published private(set) var runtimePoolSecret=""
    @Published var runtimePoolNotice="Authorize the dedicated cloud runtime once."
    func authorizeRuntimePool() {
        Task {
            do {
                runtimePoolSecret=try await server.localAuthorizeRuntimePool()
                runtimePoolNotice="Ready. Store this credential in the private runtime repository's Codespaces secret."
            } catch {runtimePoolNotice="Authorization unavailable. Check active managed session."}
        }
    }
    func copyRuntimePoolSecret() {
        guard !runtimePoolSecret.isEmpty else {return}
        UIPasteboard.general.setItems([["public.utf8-plain-text":runtimePoolSecret]],options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
        runtimePoolSecret=""
        runtimePoolNotice="Copied locally for two minutes. Paste into MIATA_WORKER_TOKEN."
    }
    func revokeRuntimePool() {
        Task {
            do {
                try await server.localRevokeRuntimePool()
                runtimePoolSecret=""
                runtimePoolNotice="Runtime pool authorization revoked."
            } catch {runtimePoolNotice="Cannot revoke while a managed session is active."}
        }
    }
    @Published private(set) var nativeWorkerSecret=""
    @Published var nativeWorkerEnrollmentNotice="Choose an existing Codespace to enroll."
    func enrollNativeWorker(_ space:NativeCodespace) {
        Task {
            do {
                nativeWorkerSecret=try await server.localEnrollNativeAgent(name:space.name,repository:space.repository)
                nativeWorkerEnrollmentNotice="Enrolled "+space.name+". Add the worker secret to this repository's Codespaces secrets."
            } catch {
                nativeWorkerSecret=""
                nativeWorkerEnrollmentNotice="Enrollment refused. End any active managed session first."
            }
        }
    }
    func copyNativeWorkerSecret() {
        guard !nativeWorkerSecret.isEmpty else {return}
        UIPasteboard.general.setItems([["public.utf8-plain-text":nativeWorkerSecret]],options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
        nativeWorkerSecret=""
        nativeWorkerEnrollmentNotice="Worker secret copied locally for two minutes. Paste into GitHub Codespaces secret MIATA_WORKER_TOKEN."
    }
    @Published var codespacesToken=""
    @Published var nativeCodespaces:[NativeCodespace]=[]
    @Published var nativeCodespacesNotice="Connect GitHub directly on this phone."
    @Published var nativeCodespacesBusy=false
    func refreshNativeCodespaces(connect:Bool=false) {
        guard !nativeCodespacesBusy else {return}
        let token=codespacesToken
        codespacesToken=""
        nativeCodespacesBusy=true
        Task {
            defer {nativeCodespacesBusy=false}
            do {
                let result:NativeCodespaceInventory
                if connect {result=try await server.localConnectCodespaces(token:token)}
                else {result=try await server.localCodespacesInventory()}
                nativeCodespaces=result.spaces
                nativeCodespacesNotice="Authenticated directly from MIATA. Returned "+String(result.spaces.count)+" of "+String(result.total)+"."
            } catch {
                nativeCodespaces=[]
                nativeCodespacesNotice="GitHub inventory unavailable. Check credential and Codespaces permissions."
            }
        }
    }
    func disconnectNativeCodespaces() {
        guard !nativeCodespacesBusy else {return}
        Task {
            do {
                try await server.localDisconnectCodespaces()
                nativeCodespaces=[]
                codespacesToken=""
                nativeCodespacesNotice="Local credential removed."
            } catch {nativeCodespacesNotice="Credential removal failed."}
        }
    }
    @Published var nodeMaintenanceRows:[LocalNodeMaintenance]=[]
    @Published var nodeMaintenanceNotice="Refresh to inspect registered nodes."
    @Published var nodeMaintenanceBusy=false
    func refreshNodeMaintenance() {
        guard !nodeMaintenanceBusy else {return}
        nodeMaintenanceBusy=true
        Task {
            nodeMaintenanceRows=await server.localNodeMaintenance()
            nodeMaintenanceNotice="Snapshot updated. Verify the worker separately before resuming."
            nodeMaintenanceBusy=false
        }
    }
    func changeNodeMaintenance(id:String,draining:Bool) {
        guard !nodeMaintenanceBusy else {return}
        nodeMaintenanceBusy=true
        Task {
            do {
                try await server.localSetNodeMaintenance(id:id,draining:draining)
                nodeMaintenanceNotice=draining ? "Drain committed." : "Node may accept queued work."
            } catch {nodeMaintenanceNotice="Change refused. Refresh and verify worker readiness."}
            nodeMaintenanceRows=await server.localNodeMaintenance()
            nodeMaintenanceBusy=false
        }
    }

    @Published var hotwireCloudStopStatus="Access unchanged"
    func setHotwireCloudStopAccess(enabled:Bool) {
        Task {
            do {
                try await server.setHotwireCloudStopAccess(enabled:enabled)
                hotwireCloudStopStatus=enabled ? "Stop-only planning and approval enabled" : "Cloud stop access revoked"
            } catch {hotwireCloudStopStatus="Could not change access. Check HOTWIRE pairing."}
        }
    }

    @Published var hotwireMCPStatus = "Access unchanged"
    func setHotwireMCPAccess(read:Bool,approve:Bool) {
        Task {
            do {
                try await server.setHotwireMCPAccess(read:read,approve:approve)
                hotwireMCPStatus = !read ? "MCP access revoked" : (approve ? "Review and exact-schema approval enabled" : "Read-only review enabled")
            } catch { hotwireMCPStatus = "Could not change access. Check HOTWIRE pairing." }
        }
    }

    func saveDirectMCP() {
        let name = directMCPName
        let bearer = directMCPBearer
        directMCPBearer = ""
        Task {
            do {
                try await server.saveDirectMCPBearer(server: name, bearer: bearer)
                directMCPStatus = bearer.isEmpty ? "Credential removed" : "Credential saved to Keychain"
            } catch { directMCPStatus = "Credential could not be saved" }
        }
    }
    @Published var mcpBaseURL = ""
    @Published var mcpToken = ""
    @Published var mcpServerMappings = ""
    @Published private(set) var serverToken: String?
    @Published var migrationStatus = "Select an OmniRoute migration archive to inspect it."
    @Published var migrationFailure: String?
    var buildID = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "Unknown"
    @Published private(set) var migrationSummary: MigrationSummary?
    @Published private(set) var isImportingArchive = false
    @Published private(set) var pendingProviders: [ProviderDefinition] = []
    private var pendingNativeProviderTransfer: ProviderTransferImport?
    @Published private(set) var pendingNativeProviderLabels: [String] = []
    @Published private(set) var isApplyingProviderTransfer = false
    @Published var routerCombosText = "[]"
    @Published private(set) var routerModelIDs: [String] = []
    @Published private(set) var routerPolicyStatus = "No changes"
    @Published private(set) var hasSavedMigrationArchive = false
    private let migrationVault = MigrationArchiveVault(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MigrationVault", isDirectory: true))
    @Published private(set) var unsupportedReasonCounts: [String: Int] = [:]
    @Published private(set) var codexLoginStatus = "Not signed in"
    @Published private(set) var codexEmail: String?
    @Published private(set) var isCodexSigningIn = false
    @Published var codexBrowser: CodexBrowserPresentation?
    private var codexAuthorizationTask: Task<Void, Never>?
    private var server: MiataServer
    var accountRecoveryServer: MiataServer { server }
    private var isChangingServerState = false
    private let credentialStore = KeychainCredentialStore(service: "personal.codex.moonprobe")
    private let providerScope = "provider"
    private let appScope = "app"
    private var savedProviderAPIKey = ""
    private var pendingArchiveURL: URL?
    private var archiveUploadToken: String?
    private var migrationImportGeneration = UUID()

    enum MigrationImportFailure: Error {
        case fileAccess
        case envelope
        case outerAuthentication
        case scrypt
        case aesGCM
        case decompression
        case schema
        case innerEnvelope
        case innerAuthentication
        case innerSchema
        case providerValidation([ProviderTransferImport.UnsupportedReason: Int])
        case keychainApply
        case selfTest

        var rawValue: String {
            switch self {
            case .fileAccess: "file access"
            case .envelope: "archive envelope"
            case .outerAuthentication: "outer archive authentication; check passphrase or file integrity"
            case .scrypt: "archive key derivation"
            case .aesGCM: "archive AES-GCM authentication"
            case .decompression: "archive decompression"
            case .schema: "archive schema"
            case .innerEnvelope: "provider transfer envelope"
            case .innerAuthentication: "provider transfer authentication; check passphrase or file integrity"
            case .innerSchema: "provider transfer schema"
            case .providerValidation: "provider validation"
            case .keychainApply: "keychain apply"
            case .selfTest: "synthetic self-test"
            }
        }
    }

    struct MigrationSummary {
        let exportedAt: String?
        let providerTransferAvailable: Bool
        let clientCount: Int
        let serverCount: Int
        let importableProviderCount: Int
        let unsupportedProviderCount: Int
    }

    struct ArchiveIdentity {
        let fileName: String
        let byteCount: Int
        let sha256: String
    }

    @Published private(set) var archiveIdentity: ArchiveIdentity?
    @Published private(set) var pendingArchiveName: String?
    @Published private(set) var migrationUploadToken: String?
    @Published private(set) var migrationUploadReceipt: String?
    @Published private(set) var syntheticSelfTestStatus = "Not run"

    var canSaveProviderSettings: Bool {
        guard let url = URL(string: providerBaseURL),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host != nil else { return false }
        return !providerModel.isEmpty && !(providerAPIKey.isEmpty && savedProviderAPIKey.isEmpty)
    }

    override init() {
        server = MiataServer()
        super.init()
        hasSavedMigrationArchive = migrationVault.available
        tunnelID = (try? credentialStore.credential(for: "id", scope: "secureTunnel")) ?? ""
        hasSavedTunnelKey = ((try? credentialStore.credential(for: "runtimeKey", scope: "secureTunnel")) ?? "").isEmpty == false
        tunnelStatus = hasSavedTunnelKey && !tunnelID.isEmpty ? "Configured (stopped)" : "Not configured"
        providerBaseURL = (try? credentialStore.credential(for: "baseURL", scope: providerScope)) ?? ""
        providerModel = (try? credentialStore.credential(for: "model", scope: providerScope)) ?? ""
        savedProviderAPIKey = (try? credentialStore.credential(for: "apiKey", scope: providerScope)) ?? ""
        mcpBaseURL = (try? credentialStore.credential(for: "baseURL", scope: "mcpBridge")) ?? ""
        mcpServerMappings = (try? credentialStore.credential(for: "servers", scope: "mcpBridge")) ?? ""
        providerStatus = savedProviderAPIKey.isEmpty ? "Not configured" : "Configured"

        do {
            _ = try credentialStore.credentialOrCreateToken(for: "apiKey", scope: "server")
            mcpToken = (try? credentialStore.credential(for: "apiKey", scope: "mcpBridge")) ?? ""
        } catch {
            serverStatus = "credentialInitialization: server credential initialization failed"
            providerStatus = "Credential error"
        }
        Task {
            guard serverStatus != "Credential error" else { return }
            do {
                serverStatus = "Starting: HTTP listener"
                try await server.start()
                providerStatus = await server.providerAvailabilityStatus()
                refreshRouterCatalogue()
                if let pendingURL = await server.pendingArchive() {
                    pendingArchiveURL = pendingURL
                    pendingArchiveName = pendingURL.lastPathComponent
                }
                runSyntheticArchiveSelfTest()
                serverRunning = true
                serverStatus = "Running"
                if let saved = try? credentialStore.codexOAuthTokens() {
                    codexEmail = saved.email
                    codexLoginStatus = "Signed in"
                }
                // Build 27 saved a key only when Connect was explicitly selected.
                // Migrate that prior enabled state; explicit Stop in this build persists opt-out.
                if hasSavedTunnelKey && !tunnelID.isEmpty,
                   (try? credentialStore.credential(for: "enabled", scope: "secureTunnel")) != "false" {
                    await startSecureTunnel()
                }
                tailscaleStatus = "Checking"
                await addLog("Server started on :20128")
                if let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--miata-pair-public-key=") }) {
                    do {
                        let raw = String(argument.dropFirst("--miata-pair-public-key=".count))
                        guard let bytes = Data(base64Encoded: raw), bytes.count < 1024 else { throw CocoaError(.fileReadCorruptFile) }
                        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic, kSecAttrKeySizeInBits as String: 2048]
                        guard let pub = SecKeyCreateWithData(bytes as CFData, attrs as CFDictionary, nil), SecKeyIsAlgorithmSupported(pub, .encrypt, .rsaEncryptionOAEPSHA256) else { throw CocoaError(.fileReadCorruptFile) }
                        let token = try await server.provisionLaptopInferenceKey()
                        guard let encrypted = SecKeyCreateEncryptedData(pub, .rsaEncryptionOAEPSHA256, Data(token.utf8) as CFData, nil) as Data? else { throw CocoaError(.fileWriteUnknown) }
                        let target = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("miata-laptop-pair.enc")
                        try encrypted.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                        await addLog("Encrypted inference-only laptop pairing ready")
                    } catch { await addLog("Encrypted laptop pairing failed") }
                }
                if let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--miata-client-pair-public-key=") }) {
                    do {
                        let raw = String(argument.dropFirst("--miata-client-pair-public-key=".count))
                        guard let bytes = Data(base64Encoded: raw), bytes.count < 1024 else { throw CocoaError(.fileReadCorruptFile) }
                        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic, kSecAttrKeySizeInBits as String: 2048]
                        guard let pub = SecKeyCreateWithData(bytes as CFData, attrs as CFDictionary, nil) else { throw CocoaError(.fileReadCorruptFile) }
                        let payload = try await server.provisionClientPair()
                        guard let encrypted = SecKeyCreateEncryptedData(pub, .rsaEncryptionOAEPSHA256, payload as CFData, nil) as Data? else { throw CocoaError(.fileWriteUnknown) }
                        let target = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("miata-client-pair.enc")
                        try encrypted.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    } catch { await addLog("Client pairing failed") }
                }
                if let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--miata-node-pair-public-key=") }) {
                    do {
                        let raw = String(argument.dropFirst("--miata-node-pair-public-key=".count))
                        guard let bytes = Data(base64Encoded: raw), bytes.count < 1024 else { throw CocoaError(.fileReadCorruptFile) }
                        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic, kSecAttrKeySizeInBits as String: 2048]
                        guard let pub = SecKeyCreateWithData(bytes as CFData, attrs as CFDictionary, nil) else { throw CocoaError(.fileReadCorruptFile) }
                        let payload = try await server.provisionNode("msi-raider")
                        guard let encrypted = SecKeyCreateEncryptedData(pub, .rsaEncryptionOAEPSHA256, payload as CFData, nil) as Data? else { throw CocoaError(.fileWriteUnknown) }
                        let target = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("miata-node-pair.enc")
                        try encrypted.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    } catch { await addLog("Node pairing failed") }
                }
                if ProcessInfo.processInfo.arguments.contains("--miata-hotwire-revoke") {
                    do { try await server.revokeHotwirePair() } catch { await addLog("HOTWIRE revocation failed") }
                }
                if let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--miata-hotwire-pair-public-key=") }) {
                    do {
                        let raw = String(argument.dropFirst("--miata-hotwire-pair-public-key=".count))
                        guard let bytes = Data(base64Encoded: raw), bytes.count < 1024 else { throw CocoaError(.fileReadCorruptFile) }
                        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic, kSecAttrKeySizeInBits as String: 2048]
                        guard let pub = SecKeyCreateWithData(bytes as CFData, attrs as CFDictionary, nil) else { throw CocoaError(.fileReadCorruptFile) }
                        let scopeArgument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--miata-hotwire-scopes=") })
                        let scopes = scopeArgument.map { String($0.dropFirst("--miata-hotwire-scopes=".count)).split(separator:",").map(String.init) }
                        let payload = try await server.provisionHotwirePair(scopes:scopes)
                        guard let encrypted = SecKeyCreateEncryptedData(pub, .rsaEncryptionOAEPSHA256, payload as CFData, nil) as Data? else { throw CocoaError(.fileWriteUnknown) }
                        let target = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("miata-hotwire-pair.enc")
                        try encrypted.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    } catch { await addLog("HOTWIRE pairing failed") }
                }
                if let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--miata-hotwire-workspace-grant=") }) {
                    let scopes = String(argument.dropFirst("--miata-hotwire-workspace-grant=".count)).split(separator:",").map(String.init)
                    do { try await server.grantAndVerifyHotwireWorkspaceScopes(scopes); await addLog("HOTWIRE workspace scopes granted") }
                    catch { await addLog("HOTWIRE workspace scope grant rejected") }
                }
                if ProcessInfo.processInfo.arguments.contains("--miata-mcp-enrollment-init") {
                    do {
                        let publicKey=try ProviderEnrollment(store:credentialStore,purpose:.directMCP).createPublicKey()
                        let directory=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
                        try publicKey.write(to:directory.appendingPathComponent("miata-mcp-enrollment-public.der"),options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
                    } catch { await addLog("MCP enrollment initialization failed") }
                }
                if ProcessInfo.processInfo.arguments.contains("--miata-mcp-enrollment-import") {
                    let directory=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
                    let input=directory.appendingPathComponent("miata-mcp-enrollment.enc")
                    let receipt=directory.appendingPathComponent("miata-mcp-enrollment-result.json")
                    var stage="read"
                    var result:[String:Any]=["status":"failed"]
                    do {
                        let bytes=try Data(contentsOf:input,options:.mappedIfSafe)
                        stage="decrypt"
                        let plaintext=try ProviderEnrollment(store:credentialStore,purpose:.directMCP).open(bytes)
                        stage="decode"
                        let items=try JSONDecoder().decode([MiataServer.DirectMCPEnrollmentItem].self,from:plaintext)
                        stage="import"
                        let names=try await server.importDirectMCPEnrollment(items)
                        result=["status":"completed","imported":names.sorted(),"envelopeSHA256":SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined()]
                    } catch {
                        result["stage"]=stage
                        result["errorType"]=String(describing:type(of:error))
                        await addLog("MCP credential enrollment failed")
                    }
                    try? FileManager.default.removeItem(at:input)
                    if let data=try? JSONSerialization.data(withJSONObject:result,options:[.sortedKeys]) {
                        try? data.write(to:receipt,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
                    }
                }
                if ProcessInfo.processInfo.arguments.contains("--miata-provider-enrollment-init") {
                    do {
                        let enrollment = ProviderEnrollment(store: credentialStore)
                        let publicKey = try enrollment.createPublicKey()
                        let target = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                            .appendingPathComponent("miata-provider-enrollment-public.der")
                        try publicKey.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    } catch { await addLog("Provider enrollment initialization failed") }
                }
                if ProcessInfo.processInfo.arguments.contains("--miata-provider-enrollment-import") {
                    let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    let input = directory.appendingPathComponent("miata-provider-enrollment.enc")
                    let receipt = directory.appendingPathComponent("miata-provider-enrollment-result.json")
                    var stage = "read"
                    var result: [String: Any] = ["status":"failed"]
                    do {
                        let bytes = try Data(contentsOf: input, options: .mappedIfSafe)
                        stage = "decrypt"
                        let plaintext = try ProviderEnrollment(store: credentialStore).open(bytes)
                        stage = "decode"
                        let decoded = try ProviderTransferImport.decodePayload(plaintext)
                        stage = "import"
                        result = await server.importProviderEnrollment(decoded)
                        result["status"] = "completed"
                        result["envelopeSHA256"] = SHA256.hash(data:bytes).map { String(format:"%02x", $0) }.joined()
                    } catch {
                        result["stage"] = stage
                        result["errorType"] = String(describing: type(of:error))
                        await addLog("Provider enrollment import failed")
                    }
                    try? FileManager.default.removeItem(at: input)
                    if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) {
                        try? data.write(to: receipt, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    }
                    refreshRouterCatalogue()
                }
                if ProcessInfo.processInfo.arguments.contains("--miata-kiro-usage-smoke") {
                    Task {
                        let result = await server.runKiroUsageSmoke()
                        let target = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                            .appendingPathComponent("miata-kiro-usage-smoke.json")
                        if let data = try? JSONSerialization.data(withJSONObject: result, options:[.sortedKeys]) {
                            try? data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                        }
                    }
                }
                if ProcessInfo.processInfo.arguments.contains("--miata-opencode-free-smoke") {
                    Task {
                        let result = await server.runOpenCodeFreeSmoke()
                        let target = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                            .appendingPathComponent("miata-opencode-free-smoke.json")
                        if let data = try? JSONSerialization.data(withJSONObject: result, options:[.sortedKeys]) {
                            try? data.write(to: target, options:[.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                        }
                    }
                }
                if ProcessInfo.processInfo.arguments.contains("--miata-provider-discovery-smoke") {
                    Task { await server.runProviderDiscoverySmoke() }
                }
                if let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--miata-workspace-smoke=") }) {
                    let nonce = String(argument.dropFirst("--miata-workspace-smoke=".count))
                    Task { await server.runWorkspaceSmoke(nonce:nonce) }
                }
                if let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--miata-storage-transfer-smoke=") }) {
                    let path = String(argument.dropFirst("--miata-storage-transfer-smoke=".count))
                    Task { await server.runStorageTransferSmoke(path:path) }
                }
                if ProcessInfo.processInfo.arguments.contains("--miata-node-artifact-smoke") {
                    Task { await server.enqueueNodeSmoke(artifact: true) }
                }
                if ProcessInfo.processInfo.arguments.contains("--miata-node-smoke-job") {
                    Task { await server.enqueueNodeSmoke() }
                }
                if ProcessInfo.processInfo.arguments.contains("--miata-gateway-smoke") {
                    Task { await server.runGatewaySmoke() }
                }
                if ProcessInfo.processInfo.arguments.contains("--miata-mcp-smoke") {
                      Task { await server.runDirectMCPSmokeTest() }
                  }
                  if ProcessInfo.processInfo.arguments.contains("--miata-router-smoke") {
                    await addLog(await server.runCodexRouterSmokeTest())
                }

                let tailscaleReachable = await server.testTailscaleConnectivity()
                tailscaleStatus = tailscaleReachable ? "Reachable" : "Unreachable"
                await addLog("Tailscale: \(tailscaleReachable ? "reachable" : "unreachable")")
            } catch {
                serverRunning = false
                tailscaleStatus = "Not checked"
                serverStatus = (error as? MiataServer.StartupError)?.safeDescription ?? "startup: server could not start"
                await addLog(serverStatus)
            }
        }
    }

    @MainActor func startSecureTunnel() {
        guard !tunnelRunning else { return }
        do {
            let key = tunnelRuntimeKey.isEmpty ? (try credentialStore.credential(for: "runtimeKey", scope: "secureTunnel") ?? "") : tunnelRuntimeKey
            let client = try SecureTunnelClient(id: tunnelID, key: key)
            try credentialStore.setAtomically([(key: "id", value: tunnelID, scope: "secureTunnel"), (key: "runtimeKey", value: key, scope: "secureTunnel"), (key: "enabled", value: "true", scope: "secureTunnel")])
            tunnelRuntimeKey = ""
            hasSavedTunnelKey = true
            tunnelRunning = true
            tunnelStatus = "Authenticating"
            let generation = UUID()
            tunnelGeneration = generation
            tunnelTask = Task { [weak self] in
                guard let self else { return }
                do {
                    try await client.run(server: self.server) { [weak self] status in
                        await MainActor.run { if self?.tunnelGeneration == generation { self?.tunnelStatus = status } }
                    }
                    if self.tunnelGeneration == generation { self.tunnelStatus = "Stopped" }
                } catch let SecureTunnelClient.TunnelError.rejected(code) {
                    if self.tunnelGeneration == generation { self.tunnelStatus = "Rejected (HTTP \(code))" }
                } catch {
                    if self.tunnelGeneration == generation { self.tunnelStatus = "Tunnel connection failed" }
                }
                if self.tunnelGeneration == generation { self.tunnelRunning = false; self.tunnelTask = nil }
            }
        } catch {
            tunnelStatus = "Invalid configuration or Keychain error"
        }
    }

    @MainActor func stopSecureTunnel() {
        let savedStop: Bool
        do { try credentialStore.set("false", for: "enabled", scope: "secureTunnel"); savedStop = true }
        catch { savedStop = false }
        tunnelGeneration = UUID()
        tunnelTask?.cancel()
        tunnelTask = nil
        tunnelRunning = false
        tunnelStatus = savedStop ? "Stopped" : "Stopped; preference not saved"
    }

    func saveProviderSettings() {
        do {
            let apiKey = providerAPIKey.isEmpty ? savedProviderAPIKey : providerAPIKey
            try credentialStore.set(apiKey, for: "apiKey", scope: providerScope)
            try credentialStore.set(providerBaseURL, for: "baseURL", scope: providerScope)
            try credentialStore.set(providerModel, for: "model", scope: providerScope)
            savedProviderAPIKey = apiKey
            providerAPIKey = ""
            providerStatus = "Configured"
            Task {
                do {
                    try await server.reloadCredentials()
                    await addLog("Provider settings saved and reloaded")
                } catch {
                    providerStatus = "Save failed"
                    await addLog("Server credential reload failed")
                }
            }
        } catch {
            providerStatus = "Save failed"
            Task { await addLog("Could not save provider settings") }
        }
    }

    func handleScenePhase(_ phase: ScenePhase) {
        hideServerToken()
        if phase == .background { codexAuthorizationTask?.cancel() }
    }

    func cancelCodexBrowser() { codexAuthorizationTask?.cancel() }

    func startCodexLogin() {
        guard !isCodexSigningIn else { return }
        codexAuthorizationTask?.cancel()
        codexAuthorizationTask = Task { [weak self] in
            await self?.performCodexLogin()
        }
    }

    @MainActor
    private func performCodexLogin() async {
        isCodexSigningIn = true
        codexEmail = nil
        codexLoginStatus = "Preparing secure sign-in…"
        defer { isCodexSigningIn = false; codexAuthorizationTask = nil; codexBrowser = nil }
        var callbackServer: HTTPServer?
        var callbackTask: Task<Void, Never>?
        var callbackContinuation: AsyncStream<String>.Continuation?
        defer {
            callbackContinuation?.finish()
            callbackTask?.cancel()
            if let callbackServer { Task { await callbackServer.stop() } }
        }
        do {
            let hostID: String
            if let saved = try credentialStore.credential(for: "hostID", scope: "codexOAuth"), saved.hasPrefix("urn:uuid:"), UUID(uuidString: String(saved.dropFirst(9))) != nil {
                hostID = saved
            } else {
                hostID = "urn:uuid:" + UUID().uuidString.lowercased()
                try credentialStore.set(hostID, for: "hostID", scope: "codexOAuth")
            }
            let (callbackStream, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
            callbackContinuation = continuation
            let server = HTTPServer(address: try sockaddr_in.inet(ip4: "127.0.0.1", port: 0), logger: .disabled)
            await server.appendRoute(HTTPRoute(method: .GET, path: "/auth/callback")) { request in
                guard request.remoteAddress.map({ if case .ip4("127.0.0.1", port: _) = $0 { return true }; return false }) == true else {
                    return HTTPResponse(statusCode: .notFound)
                }
                continuation.yield(request.target.query())
                return HTTPResponse(statusCode: .ok, headers: HTTPHeaders([HTTPHeader.contentType: "text/plain; charset=utf-8"]), body: Data("You may return to MIATA.".utf8))
            }
            callbackServer = server
            callbackTask = Task { try? await server.run() }
            try await server.waitUntilListening(timeout: 5)
            guard let port = await server.listeningAddress.flatMap({ address -> UInt16? in
                if case .ip4("127.0.0.1", let port) = address { return port }
                return nil
            }), port != 0 else { throw CodexOAuthLogin.LoginError.invalidResponse(.requestCode) }
            let attempt = try CodexOAuthAuthorizationAttempt.create(hostID: hostID, callbackPort: port)
            codexLoginStatus = "Continue in your browser to approve ChatGPT plan access."
            codexBrowser = CodexBrowserPresentation(url: attempt.authorizationURL)
            let callbackURL = try await waitForCodexCallback(callbackStream: callbackStream, server: server, attempt: attempt)
            let callback = try attempt.validateCallback(callbackURL)
            let (data, response) = try await URLSession.shared.data(for: CodexOAuthLogin.tokenRequest(code: callback.code, clientID: callback.clientID, codeVerifier: attempt.codeVerifier, redirectURI: attempt.redirectURI))
            guard let http = response as? HTTPURLResponse else { throw CodexOAuthLogin.LoginError.invalidResponse(.tokenExchange) }
            guard (200..<300).contains(http.statusCode) else { throw CodexOAuthLogin.LoginError.rejected(stage: .tokenExchange, status: http.statusCode) }
            var jwksRequest = URLRequest(url: URL(string: "https://auth.openai.com/.well-known/jwks.json")!)
            jwksRequest.timeoutInterval = 15
            let (jwksData, jwksResponse) = try await URLSession.shared.data(for: jwksRequest)
            guard (jwksResponse as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true else { throw CodexOAuthLogin.LoginError.invalidResponse(.tokenValidation) }
            let tokens = try CodexOAuthLogin.tokens(from: data, clientID: callback.clientID, nonce: attempt.nonce, jwksData: jwksData)
            try CodexOAuthLogin.persist(tokens, to: credentialStore)
            try await serverActorInstallCodex(tokens)
            codexEmail = tokens.email
            codexLoginStatus = "Signed in"
        } catch is CancellationError {
            codexLoginStatus = CodexOAuthLogin.LoginError.cancelled.safeDescription
        } catch let error as CodexOAuthLogin.LoginError {
            codexLoginStatus = error.safeDescription
        } catch {
            codexLoginStatus = CodexOAuthLogin.LoginError.network(stage: .tokenExchange).safeDescription
        }

    }

    private func waitForCodexCallback(callbackStream: AsyncStream<String>, server: HTTPServer, attempt: CodexOAuthAuthorizationAttempt) async throws -> URL {
        try await withThrowingTaskGroup(of: URL.self) { group in
            group.addTask {
                for await query in callbackStream {
                    try Task.checkCancellation()
                    guard let address = await server.listeningAddress,
                          case .ip4("127.0.0.1", let port) = address,
                          let base = URL(string: "http://127.0.0.1:\(port)\(attempt.redirectURI.path)") else {
                        throw CodexOAuthLogin.LoginError.invalidState
                    }
                    return try Self.callbackURL(base, query: query)
                }
                throw CodexOAuthLogin.LoginError.cancelled
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 600_000_000_000)
                throw CodexOAuthLogin.LoginError.timedOut
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CodexOAuthLogin.LoginError.timedOut }
            return result
        }
    }

    nonisolated private static func callbackURL(_ base: URL, query: String) throws -> URL {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw CodexOAuthLogin.LoginError.invalidState }
        components.percentEncodedQuery = query
        guard let callback = components.url else { throw CodexOAuthLogin.LoginError.invalidState }
        return callback
    }

    private func serverActorInstallCodex(_ tokens: CodexOAuthTokens) async throws {
        try await server.installCodexOAuth(tokens)
    }

    func revealServerToken() {
        do {
            serverToken = try credentialStore.credentialOrCreateToken(for: "apiKey", scope: "server")
        } catch {
            serverToken = nil
        }
    }

    func hideServerToken() {
        serverToken = nil
    }

    func saveMCPSettings() {
        Task {
            do {
                let data = mcpServerMappings.data(using: .utf8) ?? Data()
                let mappings = mcpServerMappings.isEmpty
                    ? [:]
                    : try JSONDecoder().decode([String: String].self, from: data)
                try await server.configureMCPBridge(baseURL: mcpBaseURL, bearerToken: mcpToken, servers: mappings)
                mcpToken = ""
                await addLog("MCP bridge configured")
            } catch {
                await addLog("MCP bridge configuration failed")
            }
        }
    }

    func runSyntheticArchiveSelfTest() {
        syntheticSelfTestStatus = "Running"
        Task.detached { [weak self] in
            do {
                try ProviderConfigurationImport.selfTestMigrationArchive()
                await self?.setSyntheticSelfTestStatus("PASS: scrypt, AES-GCM, outer + nested decode")
            } catch let error as ProviderConfigurationImport.MigrationArchiveError {
                let stage: String
                switch error {
                case .scrypt: stage = "scrypt"
                case .aesGCM: stage = "AES-GCM"
                case .schema: stage = "nested decode"
                case .envelope: stage = "envelope"
                case .outerAuthentication: stage = "outer authentication"
                case .decompression: stage = "decompression"
                }
                await self?.setSyntheticSelfTestStatus("FAIL: synthetic \(stage)")
            } catch {
                await self?.setSyntheticSelfTestStatus("FAIL: synthetic self-test")
            }
        }
    }

    @MainActor
    private func setSyntheticSelfTestStatus(_ status: String) {
        syntheticSelfTestStatus = status
    }

    func authorizeMigrationUpload() {
        guard archiveUploadToken == nil, pendingArchiveURL == nil else {
            migrationStatus = "An archive is already pending or authorized."
            return
        }
        Task {
            do {
                let token = try await server.authorizeArchiveUpload()
                migrationUploadReceipt = nil
                archiveUploadToken = token
                migrationUploadToken = token
                migrationStatus = "Upload authorized once. Send the encrypted archive to the USB migration inbox."
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                guard archiveUploadToken == token else { return }
                await server.revokeArchiveUpload()
                archiveUploadToken = nil
                migrationUploadToken = nil
                migrationStatus = "Upload authorization expired."
            } catch {
                migrationStatus = "Could not authorize archive upload."
            }
        }
    }

    func cancelMigrationUpload() {
        archiveUploadToken = nil
        migrationUploadToken = nil
        migrationSummary = nil
        pendingProviders = []
        pendingNativeProviderTransfer = nil
        pendingNativeProviderLabels = []
        Task { await server.revokeArchiveUpload() }
        Task { await server.discardPendingArchive() }
        if let pendingArchiveURL { try? FileManager.default.removeItem(at: pendingArchiveURL) }
        migrationUploadReceipt = nil
        pendingArchiveURL = nil
        pendingArchiveName = nil
        Task { await server.discardPendingArchive() }
        archiveIdentity = nil
        migrationStatus = "Pending archive discarded."
    }

    func consumePendingMigrationArchive(passphrase: String) {
        guard let pendingArchiveURL else { return }
        importMigrationArchive(at: pendingArchiveURL, passphrase: passphrase)
    }

    func refreshPendingMigrationArchive() {
        Task {
            guard let url = await server.pendingArchive(),
                  let receipt = try? await server.pendingArchiveReceipt(),
                  let data = try? JSONSerialization.data(withJSONObject: receipt),
                  let receiptText = String(data: data, encoding: .utf8) else { return }
            await MainActor.run {
                pendingArchiveURL = url
                pendingArchiveName = url.lastPathComponent
                migrationUploadReceipt = receiptText
            }
        }
    }

    nonisolated private static func reasonCounts(for failure: MigrationImportFailure) -> [String: Int] {
        if case .providerValidation(let counts) = failure {
            return Dictionary(counts.map { ($0.key.rawValue, $0.value) }, uniquingKeysWith: +)
        }
        return [failure.rawValue: 1]
    }

    func reinspectSavedMigrationArchive(passphrase: String) {
        guard migrationVault.available else { return }
        importMigrationArchive(at: migrationVault.archiveURL, passphrase: passphrase)
    }

    func importMigrationArchive(at url: URL, passphrase: String) {
        guard !isImportingArchive else { return }
        isImportingArchive = true
        migrationStatus = "Reading archive…"
        migrationFailure = nil
        unsupportedReasonCounts = [:]
        archiveIdentity = nil
        migrationImportGeneration = UUID()
        let generation = migrationImportGeneration
        let vault = migrationVault
        Task.detached { [weak self] in
            let hasAccess = url.startAccessingSecurityScopedResource()
            defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
            do {
                var identity: ArchiveIdentity?
                let data: Data
                do {
                    data = try Data(contentsOf: url)
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().uppercased()
                    identity = ArchiveIdentity(fileName: url.lastPathComponent, byteCount: data.count, sha256: digest)
                } catch {
                    throw MigrationImportFailure.fileAccess
                }
                await MainActor.run { self?.archiveIdentity = identity }
                let archive: OmniRouteMigrationArchive
                do {
                    archive = try OmniRouteMigrationArchive.decode(data, passphrase: passphrase)
                } catch let error as ProviderConfigurationImport.MigrationArchiveError {
                    switch error {
                    case .envelope: throw MigrationImportFailure.envelope
                    case .outerAuthentication: throw MigrationImportFailure.outerAuthentication
                    case .scrypt: throw MigrationImportFailure.scrypt
                    case .aesGCM: throw MigrationImportFailure.aesGCM
                    case .decompression: throw MigrationImportFailure.decompression
                    case .schema: throw MigrationImportFailure.schema
                    }
                }
                let mcp = try JSONSerialization.jsonObject(with: archive.mcpConfigs) as? [[String: Any]] ?? []
                let serverCount = mcp.reduce(0) { count, config in
                    count + ((config["servers"] as? [String: Any])?.count ?? 0)
                }
                let providers: [ProviderDefinition]
                let transfer: ProviderTransferImport
                do {
                    let decoded = archive.providerTransfer.isEmpty
                        ? ProviderTransferImport(providers: [], unsupportedConnectionCount: 0)
                        : try ProviderTransferImport.decode(archive.providerTransfer, passphrase: passphrase)
                    transfer = await decoded.discoverMissingModels()
                    providers = transfer.providers
                } catch let error as ProviderTransferImport.StageError {
                    switch error {
                    case .envelope: throw MigrationImportFailure.innerEnvelope
                    case .authentication: throw MigrationImportFailure.innerAuthentication
                    case .schema: throw MigrationImportFailure.innerSchema
                    case .providerValidation(let counts): throw MigrationImportFailure.providerValidation(counts)
                    }
                }
                // The original envelope is still encrypted. Retain it before consuming the USB inbox.
                // A failed vault write must leave the inbox available for retry.
                let retained: Bool
                do { try vault.saveValidatedEnvelope(data); retained = true }
                catch { retained = false }
                let summary = MigrationSummary(
                    exportedAt: archive.exportedAt,
                    providerTransferAvailable: !archive.providerTransfer.isEmpty,
                    clientCount: mcp.count,
                    serverCount: serverCount,
                    importableProviderCount: providers.count,
                    unsupportedProviderCount: transfer.unsupportedConnectionCount
                )
                await MainActor.run {
                    guard self?.migrationImportGeneration == generation else { return }
                    self?.migrationSummary = summary
                    self?.hasSavedMigrationArchive = retained || vault.available
                    self?.pendingProviders = providers
                    self?.pendingNativeProviderTransfer = transfer
                    self?.pendingNativeProviderLabels = (transfer.kiroAccounts.isEmpty ? [] : ["Kiro"]) + (transfer.copilotIDs.isEmpty ? [] : ["GitHub Copilot Auto"])
                    self?.unsupportedReasonCounts = Dictionary(transfer.unsupportedReasonCounts.map { ($0.key.rawValue, $0.value) }, uniquingKeysWith: +)
                    let wasPending = self?.pendingArchiveURL == url
                    if wasPending && retained {
                        self?.pendingArchiveURL = nil
                        self?.pendingArchiveName = nil
                    }
                    let diagnostics = transfer.unsupportedProviderCounts.map { "\($0.key): \($0.value)" }.sorted().joined(separator: ", ")
                    self?.migrationStatus = "Archive validated. \(providers.count) compatible provider accounts are supported; \(transfer.unsupportedConnectionCount) account(s) are unsupported and were not imported. \(diagnostics)"
                    if wasPending && retained { Task { await self?.server.discardPendingArchive() } }
                    if !retained { self?.migrationStatus += " Encrypted archive could not be retained; keep the original file." }
                    self?.migrationFailure = nil
                    self?.isImportingArchive = false
                }
            } catch let failure as MigrationImportFailure {
                let reasonCounts = Self.reasonCounts(for: failure)
                await MainActor.run {
                    guard self?.migrationImportGeneration == generation else { return }
                    self?.unsupportedReasonCounts = reasonCounts
                    self?.migrationFailure = failure.rawValue
                    self?.migrationStatus = "Import failed at \(failure.rawValue)."
                    self?.isImportingArchive = false
                }
            } catch {
                await MainActor.run {
                    guard self?.migrationImportGeneration == generation else { return }
                    self?.migrationFailure = "archive schema"
                    self?.migrationStatus = "Import failed at archive schema."
                    self?.isImportingArchive = false
                }
            }
        }
    }

    func refreshRouterCatalogue() {
        Task {
            routerModelIDs = await server.routerModelIDs()
            if let saved = try? await server.routerCombosJSON() { routerCombosText = saved }
        }
    }

    func saveRouterCombos() {
        let input = routerCombosText
        Task {
            do {
                try await server.configureCombosJSON(input)
                routerModelIDs = await server.routerModelIDs()
                routerCombosText = try await server.routerCombosJSON()
                routerPolicyStatus = "Saved. Explicit routes only."
            } catch {
                routerPolicyStatus = "Invalid or unavailable route; existing policy preserved."
            }
        }
    }

    func applyProviderTransfer() {
        guard !isApplyingProviderTransfer, let transfer = pendingNativeProviderTransfer else {
            return
        }
        isApplyingProviderTransfer = true
        let generation = migrationImportGeneration
        Task {
            let receipt = await server.importProviderEnrollment(transfer)
            await MainActor.run {
                self.isApplyingProviderTransfer = false
                self.refreshRouterCatalogue()
                guard self.migrationImportGeneration == generation else { return }
                let loaded = receipt["loaded"] as? Int ?? 0
                let discovered = receipt["discovered"] as? Int ?? 0
                let pending = receipt["pendingDiscovery"] as? Int ?? 0
                let failures = receipt["failures"] as? [String: Int] ?? [:]
                let detail = failures.keys.sorted().map { "\($0): \(failures[$0] ?? 0)" }.joined(separator: ", ")
                self.migrationStatus = "Registered \(loaded)/\(discovered) provider accounts; \(pending) awaiting discovery. Native routing still requires live verification. " + detail
                if failures.isEmpty && loaded == discovered {
                    self.pendingProviders = []
                    self.pendingNativeProviderTransfer = nil
                    self.pendingNativeProviderLabels = []
                    self.migrationFailure = nil
                } else {
                    self.migrationFailure = MigrationImportFailure.keychainApply.rawValue
                }
            }
        }
    }

    func setServerRunning(_ shouldRun: Bool) {
        guard !isChangingServerState else { return }
        isChangingServerState = true
        Task {
            defer { isChangingServerState = false }
            if shouldRun {
                do {
                    serverStatus = "Starting: HTTP listener"
                    try await server.start()
                    serverRunning = true
                    serverStatus = "Running"
                    tailscaleStatus = "Checking"
                    Task {
                        let reachable = await server.testTailscaleConnectivity()
                        tailscaleStatus = reachable ? "Reachable" : "Unreachable"
                    }
                    await addLog("Server started on :20128")
                if let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--miata-pair-public-key=") }) {
                    do {
                        let raw = String(argument.dropFirst("--miata-pair-public-key=".count))
                        guard let bytes = Data(base64Encoded: raw), bytes.count < 1024 else { throw CocoaError(.fileReadCorruptFile) }
                        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic, kSecAttrKeySizeInBits as String: 2048]
                        guard let pub = SecKeyCreateWithData(bytes as CFData, attrs as CFDictionary, nil), SecKeyIsAlgorithmSupported(pub, .encrypt, .rsaEncryptionOAEPSHA256) else { throw CocoaError(.fileReadCorruptFile) }
                        let token = try await server.provisionLaptopInferenceKey()
                        guard let encrypted = SecKeyCreateEncryptedData(pub, .rsaEncryptionOAEPSHA256, Data(token.utf8) as CFData, nil) as Data? else { throw CocoaError(.fileWriteUnknown) }
                        let target = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("miata-laptop-pair.enc")
                        try encrypted.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                        await addLog("Encrypted inference-only laptop pairing ready")
                    } catch { await addLog("Encrypted laptop pairing failed") }
                }
                if ProcessInfo.processInfo.arguments.contains("--miata-router-smoke") {
                    await addLog(await server.runCodexRouterSmokeTest())
                }
                } catch {
                    serverRunning = false
                    tailscaleStatus = "Not checked"
                    serverStatus = (error as? MiataServer.StartupError)?.safeDescription ?? "serverStart: HTTP listener could not start"
                    await addLog(serverStatus)
                }
            } else {
                await server.stop()
                serverRunning = false
                serverStatus = "Stopped"
                await addLog("Server stopped")
            }
        }
    }


    @MainActor
    func addLog(_ message: String) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        logs.append("[\(timestamp)] \(message)")
        if logs.count > 50 {
            logs.removeFirst()
        }
    }
}

extension AppState {
    func catalogServerList() async throws -> [String:Bool] {try await server.catalogServers()}
    func catalogSkillList() async -> [ExtensionCatalog.Skill] {await server.catalogSkills()}
    func catalogAddRemote(_ item:ExtensionCatalog.Item) async throws {try await server.catalogInstallRemote(item)}
    func catalogEnableRemote(_ name:String,token:String,auth:String) async throws -> Int {
        try await server.catalogActivateRemote(name:name,bearer:token,authentication:auth)
    }
    func catalogAddSkill(_ skill:ExtensionCatalog.Skill) async throws {try await server.catalogInstallSkill(skill)}
    func catalogDeleteSkill(_ id:String) async throws {try await server.catalogRemoveSkill(id)}
}
