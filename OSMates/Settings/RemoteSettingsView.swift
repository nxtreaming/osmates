import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Remote, its part on this Mac: MCP over HTTP on loopback, the tokens its clients use and their sessions (ADR-0150).
struct RemoteSettingsView: View {
    @Environment(RemoteSettingsModel.self) private var model
    @Environment(LibraryModel.self) private var library
    @State private var isMakingToken = false
    @State private var revoking: RemoteToken?

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { model.isLocalOn }, set: { on in Task { await model.setLocal(on) } })) {
                    Text("Serve MCP over HTTP on this Mac")
                    Text(
                        "MCP clients on this Mac connect with a token you make. Nothing listens on another address, so your machines and other computers can't reach it."
                    )
                }
                .accessibilityIdentifier("settings.remote.local")
                LabeledContent("URL") {
                    HStack {
                        Text(model.url)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("settings.remote.url")
                        Button("Copy") { copy(model.url) }
                            .accessibilityIdentifier("settings.remote.copyURL")
                    }
                }
                .disabled(!model.isLocalOn)
                if model.isHelperMissing {
                    Label("osmates-remoted isn't running yet.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.remote.helperMissing")
                }
                if model.isLocalOn, !keepsMacAwake {
                    Text("No running machine keeps your Mac awake, so it can sleep while no client sends requests.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.remote.mayStopForSleep")
                }
            } header: {
                Text("On This Mac")
            } footer: {
                Text(
                    "A client sends its token as “Authorization: Bearer” and the token. Each client asks you before it uses a machine."
                )
                .foregroundStyle(.secondary)
            }
            Section("Tokens") {
                if model.tokens.isEmpty {
                    Text("No token yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.tokens) { token in
                    TokenRow(token: token, sessions: model.connections(of: token).count) {
                        revoking = token
                    }
                }
                HStack {
                    Spacer()
                    Button("New Token…") { isMakingToken = true }
                        .accessibilityIdentifier("settings.remote.newToken")
                }
            }
            if let problem = model.problem {
                Section {
                    Label(Explanation(problem).description, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                    Button("Try Again") { Task { await model.reload() } }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $isMakingToken, onDismiss: model.forgetCreated) {
            NewTokenSheet()
                .environment(model)
        }
        .confirmationDialog(
            revoking.map { String(localized: "Revoke the token “\($0.name)”?") } ?? "",
            isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } })
        ) {
            Button("Revoke", role: .destructive) {
                if let token = revoking {
                    Task { await model.revoke(token) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Its clients' sessions end now, with their hold on machines. A client needs a new token to connect again."
            )
        }
        .alert(
            isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }),
            error: model.failure.map { RecoverableFailure(title: title(of: $0), error: $0.error, performing: []) }
        ) { _ in
            Button("OK", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: { failure in
            Text(failure.recoverySuggestion ?? "")
        }
        .task { await model.follow() }
    }

    // A machine set to keep the Mac awake runs (ADR-0150 point 10).
    private var keepsMacAwake: Bool {
        library.items.contains { item in
            guard case .running = item.state else { return false }
            return item.configuration?.keepsMacAwake == true
        }
    }

    private func title(of failure: RemoteSettingsModel.Failure) -> String {
        switch failure.action {
        case .local: String(localized: "MCP over HTTP couldn't change.")
        case .create: String(localized: "The token couldn't be made.")
        case .revoke: String(localized: "The token couldn't be revoked.")
        }
    }
}

private struct TokenRow: View {
    let token: RemoteToken
    let sessions: Int
    let revoke: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(token.name)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Revoke…", action: revoke)
                .accessibilityIdentifier("settings.remote.revoke.\(token.id)")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.remote.token.\(token.id)")
    }

    private var detail: String {
        var parts = [AgentText.profile(token.profile)]
        if let expires = token.expiresAt {
            parts.append(String(localized: "expires \(expires.formatted(date: .abbreviated, time: .shortened))"))
        }
        if sessions > 0 {
            parts.append(String(localized: "\(sessions) sessions now"))
        } else if let used = token.lastUsedAt {
            parts.append(String(localized: "last used \(used.formatted(.relative(presentation: .named)))"))
        }
        return parts.joined(separator: " · ")
    }
}

// The name, the profile and how long it lasts; once made, its secret this once with Copy.
private struct NewTokenSheet: View {
    @Environment(RemoteSettingsModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var profile = AgentProfile.operator
    @State private var expires = false
    @State private var days = 30
    @State private var isMaking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let created = model.created {
                made(created)
            } else {
                form
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var form: some View {
        Form {
            TextField("Name", text: $name, prompt: Text("The client it is for"))
                .accessibilityIdentifier("settings.remote.tokenName")
            Picker("Tools", selection: $profile) {
                ForEach(AgentProfile.allCases, id: \.self) { profile in
                    Text(AgentText.profile(profile)).tag(profile)
                }
            }
            .accessibilityIdentifier("settings.remote.tokenProfile")
            Toggle("Expires", isOn: $expires)
            if expires {
                Stepper(value: $days, in: RemoteToken.days) {
                    Text("After \(days) days")
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Make Token") {
                    isMaking = true
                    Task {
                        await model.createToken(named: name, profile: profile, days: expires ? days : nil)
                        isMaking = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || isMaking)
                .accessibilityIdentifier("settings.remote.makeToken")
            }
        }
        .formStyle(.columns)
    }

    private func made(_ created: RemoteTokenCreated) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Token “\(created.token.name)”")
                .font(.headline)
            Text("Copy it now: OSMates keeps only a hash of it and can't show it again.")
                .foregroundStyle(.secondary)
            Text(created.secret)
                .font(.body.monospaced())
                .textSelection(.enabled)
                .accessibilityIdentifier("settings.remote.secret")
            HStack {
                Button("Copy Token") { copy(created.secret) }
                Button("Copy Header") { copy(RemoteSettingsModel.header(for: created.secret)) }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("settings.remote.done")
            }
        }
    }
}

@MainActor
private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
