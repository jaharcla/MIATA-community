import SwiftUI
import MiataCore

struct ProviderAccountRecoveryView: View {
    let server: MiataServer
    @State private var accounts: [RecoveryAccount] = []
    @State private var selected = ""
    @State private var key = ""
    @State private var clientID = ""
    @State private var status = "Select an account."
    @State private var busy = false
    @State private var challenge: RecoveryChallenge?
    @State private var nextCheck = Date.distantPast
    @State private var confirmed = false
    private var account: RecoveryAccount? { accounts.first(where:{$0.id == selected}) }
    var body: some View {
        Form {
            Section("Imported accounts") {
                Picker("Account",selection:$selected) {
                    Text("Select").tag("")
                    ForEach(accounts) { entry in Text(entry.name+" / "+String(entry.id.suffix(6))).tag(entry.id) }
                }.disabled(busy || challenge != nil)
                if let account { Text(account.host).font(.caption) }
                Button("Check authentication") {
                    guard let account else { return }
                    run { status = await server.checkRecoveryAccount(id:account.id) }
                }.disabled(account == nil || busy || challenge != nil)
                Text(status).font(.footnote).textSelection(.enabled)
            }
            if let account {
                Section("Authorize this account") {
                    if account.kind == "kiro" {
                        Text("Use AWS Builder ID for the intended Kiro account. Social or organization sign-in may require a supported provider client. Paid overages must be disabled.").font(.caption)
                        Toggle("Replace this account after verification",isOn:$confirmed).disabled(busy || challenge != nil)
                        Button("Sign in with AWS Builder ID") {
                            run { challenge = try await AccountAuthorization.beginKiro(); nextCheck = Date().addingTimeInterval(challenge?.interval ?? 5); status = "Approve in the browser, then return." }
                        }.disabled(!confirmed || busy || challenge != nil)
                    } else {
                        if account.kind == "copilot" {
                            Text("Use an authorized GitHub OAuth client with device flow enabled. A general GitHub token may not grant Copilot access.").font(.caption)
                            TextField("Authorized OAuth client ID",text:$clientID).textInputAutocapitalization(.never).autocorrectionDisabled().disabled(busy || challenge != nil)
                            Button("Sign in with GitHub") {
                                run { challenge = try await AccountAuthorization.beginGitHub(client:clientID); nextCheck = Date().addingTimeInterval(challenge?.interval ?? 5); status = "Approve in the browser, then return." }
                            }.disabled(clientID.isEmpty || busy || challenge != nil)
                        }
                        SecureField("New provider token / API key",text:$key).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Verify & replace credential") {
                            let candidate = key; key = ""
                            run { try await server.replaceRecoveryKey(id:account.id,key:candidate); status = "Credential verified and saved. Existing route retained." }
                        }.disabled(key.isEmpty || busy || challenge != nil)
                    }
                }
            }
            if let challenge, let account {
                Section("Browser approval") {
                    Text(challenge.code).font(.title2.monospaced()).textSelection(.enabled)
                    Link("Open official authorization page",destination:challenge.url)
                    Button("Check approval & finish") {
                        if Date() < nextCheck { status = "Please wait before checking again."; return }
                        nextCheck = Date().addingTimeInterval(challenge.interval)
                        run {
                            if account.kind == "kiro" {
                                let credential = try await AccountAuthorization.finishKiro(challenge)
                                try await server.replaceRecoveryKiro(id:account.id,account:credential)
                            } else {
                                let token = try await AccountAuthorization.finishGitHub(challenge)
                                try await server.replaceRecoveryKey(id:account.id,key:token)
                            }
                            self.challenge = nil; confirmed = false
                            status = "Verified and saved to Keychain. Route retained."
                        }
                    }.disabled(busy)
                    Button("Cancel",role:.cancel) { self.challenge = nil; confirmed = false; status = "Cancelled. Account unchanged." }.disabled(busy)
                }
            }
        }.navigationTitle("Provider accounts")
         .task {
             do { accounts = try await server.recoveryAccounts() }
             catch { status = "Could not load accounts." }
         }
         .onChange(of:selected) { _ in key = ""; clientID = ""; confirmed = false; status = "Select Check authentication." }
    }
    @MainActor private func run(_ action: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await action() }
            catch let error as RecoveryError {
                status = error.message
                switch error {
                case .slowDown: nextCheck = max(nextCheck, Date().addingTimeInterval(10))
                case .expired, .unverified, .invalid, .rejected: challenge = nil
                case .pending: break
                }
            }
            catch { status = "Authorization or verification failed. Existing credential preserved."; challenge = nil }
        }
    }
}

