import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Remote: Local (ADR-0150), This Network and the paired Macs (ADR-0151).
struct RemoteSettingsView: View {
    @Environment(RemoteSettingsModel.self) private var model
    @Environment(PairingModel.self) private var pairing
    @Environment(LibraryModel.self) private var library
    @State private var isMakingToken = false
    @State private var revoking: RemoteToken?
    @State private var isPairing = false
    @State private var unpairing: DeviceReference?
    @State private var isMakingKey = false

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
            Section {
                Toggle(isOn: Binding(get: { model.isNetworkOn }, set: { on in Task { await model.setNetwork(on) } })) {
                    Text("Let your other Macs connect")
                    Text(
                        "Macs you pair with this one see its machines and answer its questions, on the same network or through your own VPN. Your machines can't reach it."
                    )
                }
                .accessibilityIdentifier("settings.remote.network")
                if model.isNetworkOn {
                    LabeledContent("Status") {
                        Text(networkState)
                            .accessibilityIdentifier("settings.remote.networkState")
                    }
                }
                if let fingerprint = model.fingerprint {
                    LabeledContent("This Mac's Key") {
                        Text(fingerprint.short)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                            .accessibilityIdentifier("settings.remote.fingerprint")
                    }
                }
                // Also from a dial with This Network off: the keychain asks again after a rebuild (FX-128).
                if let problem = model.keyProblem {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(keyAdvice(problem), systemImage: "key")
                            .accessibilityIdentifier("settings.remote.keyProblem")
                        HStack {
                            Spacer()
                            if model.isAskingForKey {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            if model.offersNewKey {
                                Button("New Device Key…") { isMakingKey = true }
                                    .accessibilityIdentifier("settings.remote.newKey")
                            }
                            if model.offersAllow {
                                Button("Allow…") { Task { await model.allowKey() } }
                                    .accessibilityIdentifier("settings.remote.allowKey")
                            }
                        }
                        .disabled(model.isAskingForKey)
                    }
                }
                HStack {
                    Spacer()
                    Button("Pair a Mac…") {
                        isPairing = true
                        Task { await pairing.openWindow() }
                    }
                    .disabled(!model.isNetworkOn)
                    .accessibilityIdentifier("settings.remote.pair")
                }
            } header: {
                Text("This Network")
            } footer: {
                Text(
                    "On the other Mac, choose File > Connect to Mac… and type the code it shows here. macOS asks once whether OSMates may use the local network."
                )
                .foregroundStyle(.secondary)
            }
            Section("Paired Macs") {
                if model.devices.paired.isEmpty, model.devices.reached.isEmpty {
                    Text("No Mac is paired yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.devices.paired) { mac in
                    PairedRow(
                        name: mac.name, detail: String(localized: "Connects to this Mac"), fingerprint: mac.fingerprint
                    ) {
                        unpairing = mac.reference
                    }
                    .accessibilityIdentifier("settings.remote.paired.\(mac.id)")
                }
                ForEach(model.devices.reached) { mac in
                    PairedRow(
                        name: mac.name, detail: String(localized: "This Mac connects to it at \(mac.address)"),
                        fingerprint: mac.fingerprint
                    ) {
                        unpairing = DeviceReference(id: mac.id, name: mac.name, fingerprint: mac.fingerprint)
                    }
                    .accessibilityIdentifier("settings.remote.reached.\(mac.id)")
                }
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
        .sheet(
            isPresented: $isPairing,
            onDismiss: {
                Task {
                    await pairing.closeWindow()
                    await model.reload()
                }
            }
        ) {
            PairingSheet()
                .environment(pairing)
        }
        .confirmationDialog(
            unpairing.map { String(localized: "Unpair “\($0.name)”?") } ?? "",
            isPresented: Binding(get: { unpairing != nil }, set: { if !$0 { unpairing = nil } })
        ) {
            Button("Unpair", role: .destructive) {
                if let mac = unpairing {
                    Task { await model.unpair(mac.id) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "If it connects to this Mac, its connections and its agents' sessions here end now, with their hold on machines and what you allowed them. Pair again to connect."
            )
        }
        .confirmationDialog("Make a new key for this Mac?", isPresented: $isMakingKey) {
            Button("New Device Key", role: .destructive) {
                Task { await model.newKey() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Every paired Mac must pair with this one again, since each knows this Mac by its current key. Their agents' sessions here end now, with their hold on machines."
            )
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
        case .network: String(localized: "This Network couldn't change.")
        case .unpair: String(localized: "The Mac couldn't be unpaired.")
        case .allowKey: String(localized: "The device key couldn't be read.")
        case .newKey: String(localized: "The new device key couldn't be made.")
        }
    }

    private func keyAdvice(_ problem: DeviceKeyProblem) -> String {
        switch problem {
        case .needsPermission:
            String(
                localized:
                    "After an update, the keychain asks before OSMates uses this Mac's key. Choose Allow…, then Always Allow in the keychain's dialog: your paired Macs stay paired."
            )
        case .denied:
            String(
                localized:
                    "The keychain was told not to give this Mac's key to OSMates. Choose Allow… to be asked again, or make a new key, which every paired Mac pairs with again."
            )
        case .missing:
            String(
                localized:
                    "This Mac's key is gone from the login keychain. A new key works once every paired Mac pairs again."
            )
        case .unreadable:
            String(
                localized:
                    "The login keychain doesn't read this Mac's key. A new key works once every paired Mac pairs again."
            )
        }
    }

    private var networkState: String {
        if model.isNetworkListening {
            // A port is not a quantity: an integer here would take the locale's grouping, as 7.331.
            return String(localized: "Listening on port \(String(DeviceProtocol.port))")
        }
        if model.keyProblem != nil {
            return String(localized: "Waiting for this Mac's key")
        }
        if let problem = model.networkProblem {
            return String(localized: "Can't listen: \(problem)")
        }
        return String(localized: "Starting")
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

private struct PairedRow: View {
    let name: String
    let detail: String
    let fingerprint: DeviceFingerprint
    let unpair: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(name)
                Text("\(detail) · key \(fingerprint.short)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Unpair…", action: unpair)
        }
        .accessibilityElement(children: .contain)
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
