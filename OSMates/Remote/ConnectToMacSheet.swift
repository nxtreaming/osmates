import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A typed name or address reaches a Mac over the person's VPN (ADR-0151 points 4 and 5).
struct ConnectToMacSheet: View {
    @Environment(PairingModel.self) private var pairing
    @Environment(NearbyMacsModel.self) private var nearby
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var chosen: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connect to Mac")
                .font(.headline)
            if let joining = pairing.joining {
                progress(joining)
            } else {
                choose
            }
            HStack {
                Spacer()
                Button(isDone ? "Done" : "Cancel", role: isDone ? nil : .cancel) {
                    pairing.leave()
                    dismiss()
                }
                .keyboardShortcut(isDone ? .defaultAction : .cancelAction)
                .accessibilityIdentifier("connect.close")
            }
        }
        .padding(20)
        .frame(width: 460)
        .task { await nearby.follow() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("connect.sheet")
    }

    private var isDone: Bool {
        switch pairing.joining {
        case .kept?, .failed?: true
        default: false
        }
    }

    private var choose: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose the Mac to pair with. It needs Pair a Mac… open in Settings > Remote.")
                .foregroundStyle(.secondary)
            List(nearby.names, id: \.self, selection: $chosen) { name in
                Text(name)
            }
            .frame(height: 140)
            .accessibilityIdentifier("connect.list")
            TextField(
                "Or a name or address", text: $address, prompt: Text("studio.local, 100.64.0.2 or [fd7a::2]:7331")
            )
            .accessibilityIdentifier("connect.address")
            HStack {
                Spacer()
                Button("Connect") {
                    let target = address.isEmpty ? chosen.map { "bonjour:\($0)" } : address
                    if let target {
                        Task { await pairing.join(target) }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(address.isEmpty && chosen == nil)
                .accessibilityIdentifier("connect.connect")
            }
        }
    }

    @ViewBuilder private func progress(_ joining: PairingModel.Joining) -> some View {
        switch joining {
        case .connecting:
            ProgressView("Connecting…")
        case .code(let code, let host, let fingerprint):
            VStack(alignment: .leading, spacing: 10) {
                Text("Type this code on “\(host)”:")
                Text(code)
                    .font(.largeTitle.monospacedDigit())
                    .textSelection(.enabled)
                    .accessibilityIdentifier("connect.code")
                Text("Its key is \(fingerprint.short).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .confirm(let host, let name):
            VStack(alignment: .leading, spacing: 10) {
                Text("Did “\(host)” say it paired with “\(name)”?")
                Text("Keep the pairing only if it did: then this Mac reaches its machines.")
                    .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("It Didn't") { Task { await pairing.confirm(false) } }
                        .accessibilityIdentifier("connect.decline")
                    Button("It Did") { Task { await pairing.confirm(true) } }
                        .accessibilityIdentifier("connect.keep")
                }
            }
        case .kept(let mac):
            Label("Paired with “\(mac.name)”. Its machines show under Remote Macs.", systemImage: "checkmark.circle")
                .accessibilityIdentifier("connect.kept")
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle")
                .accessibilityIdentifier("connect.failed")
        }
    }
}
