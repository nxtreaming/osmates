import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Connect to a Mac…: this Mac picks the other, which has Pair a Mac… open, shows the code to type there, and keeps the
// pairing only once the person confirms what that Mac said. A typed name or address reaches it over the person's VPN
// (ADR-0151 points 4 and 5). Its buttons only dismiss: the presenter's onDismiss ends the attempt, however it closes.
public struct ConnectToMacSheet: View {
    public static let minimumWidth: CGFloat = 380
    public static let idealWidth: CGFloat = 460

    @Environment(PairingModel.self) private var pairing
    @Environment(NearbyMacsModel.self) private var nearby
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var chosen: String?

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if let joining = pairing.joining {
                        progress(joining)
                    } else {
                        choose
                    }
                } header: {
                    Text("Connect to a Mac", bundle: .module)
                } footer: {
                    if pairing.joining == nil {
                        Text(
                            "On the Mac you pick, Pair a Mac… must be open in Settings > Remote. Type its name or address when it isn’t listed, such as one your VPN gives it.",
                            bundle: .module
                        )
                        .foregroundStyle(.primary)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            buttons
                .padding()
        }
        .frame(minWidth: Self.minimumWidth, idealWidth: Self.idealWidth)
        .presentationSizing(.fitted)
        // Done is the default once it ended; Cancel answers Escape before.
        .onExitCommand(perform: isDone ? { dismiss() } : nil)
        .task { await nearby.follow() }
        // A Mac that stops announcing itself is no longer the one Connect reaches.
        .onChange(of: nearby.names) { _, names in
            if let chosen, !names.contains(chosen) {
                self.chosen = nil
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("connect.sheet")
    }

    @ViewBuilder private var choose: some View {
        if nearby.isLocalNetworkDenied {
            Warning(
                Text(
                    "OSMates can’t use the local network, so it can’t find Macs nearby. Turn on OSMates in System Settings > Privacy & Security > Local Network.",
                    bundle: .module)
            )
            .accessibilityIdentifier("connect.localNetwork")
        } else if nearby.names.isEmpty {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Looking for Macs on this network…", bundle: .module)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("connect.looking")
        } else {
            Picker(selection: $chosen) {
                ForEach(nearby.names, id: \.self) { name in
                    Text(verbatim: name).tag(Optional(name))
                }
            } label: {
                Text("Nearby", bundle: .module)
            }
            .pickerStyle(.radioGroup)
            .accessibilityIdentifier("connect.list")
        }
        TextField(text: $address, prompt: Text(verbatim: "studio.local, 100.64.0.2 or [fd7a::2]:7331")) {
            Text("Name or Address", bundle: .module)
        }
        .onSubmit(connect)
        .accessibilityIdentifier("connect.address")
    }

    @ViewBuilder private func progress(_ joining: PairingModel.Joining) -> some View {
        switch joining {
        case .connecting:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Connecting…", bundle: .module)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("connect.connecting")
        case .code(let code, let host, let fingerprint):
            Text("Type this code on “\(host)”.", bundle: .module)
            LabeledContent {
                Text(verbatim: code)
                    .font(.largeTitle.monospacedDigit())
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("connect.code")
            } label: {
                Text("Code", bundle: .module)
            }
            LabeledContent {
                Text(verbatim: fingerprint.short)
                    .font(.body.monospaced())
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            } label: {
                Text("Its Key", bundle: .module)
                Text("“\(host)” shows this Mac’s key beside where you type the code.", bundle: .module)
                    .foregroundStyle(.primary)
            }
        case .confirm(let host, let name):
            Text("Did “\(host)” say it paired with “\(name)”?", bundle: .module)
                .accessibilityIdentifier("connect.question")
            Text("Keep the pairing only if it did: then this Mac reaches its machines.", bundle: .module)
                .foregroundStyle(.primary)
        case .kept(let mac):
            Label {
                Text(
                    "Paired with “\(mac.name)”. Its machines show under Remote Macs in the library.", bundle: .module)
            } icon: {
                Image(systemName: "checkmark.circle")
            }
            .accessibilityIdentifier("connect.kept")
        case .failed(let reason):
            Warning(Text(verbatim: reason))
                .accessibilityIdentifier("connect.failed")
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack {
            Spacer()
            switch pairing.joining {
            case .kept?, .failed?:
                Button {
                    dismiss()
                } label: {
                    Text("Done", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("connect.close")
            case .confirm?:
                cancel
                // Neither is the default: the person answers what the other Mac said.
                Button {
                    Task { await pairing.confirm(false) }
                } label: {
                    Text("It Didn’t", bundle: .module)
                }
                .accessibilityIdentifier("connect.decline")
                Button {
                    Task { await pairing.confirm(true) }
                } label: {
                    Text("It Did", bundle: .module)
                }
                .accessibilityIdentifier("connect.keep")
            case .connecting?, .code?:
                cancel
            case nil:
                cancel
                Button(action: connect) {
                    Text("Connect", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(target == nil)
                .accessibilityIdentifier("connect.connect")
            }
        }
    }

    private var isDone: Bool {
        switch pairing.joining {
        case .kept?, .failed?: true
        default: false
        }
    }

    private var cancel: some View {
        Button(role: .cancel) {
            dismiss()
        } label: {
            Text("Cancel", bundle: .module)
        }
        .keyboardShortcut(.cancelAction)
        .accessibilityIdentifier("connect.close")
    }

    // What the person typed wins over the Mac they picked.
    private var target: String? {
        let typed = address.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? chosen.map { "bonjour:\($0)" } : typed
    }

    private func connect() {
        guard let target else { return }
        Task { await pairing.join(target) }
    }
}
