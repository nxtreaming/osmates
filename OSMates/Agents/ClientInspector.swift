import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Who the selected client is, by its signature, and what it says it is (ADR-0077 point 2), and the profile that bounds
// every session of it (ADR-0143).
struct ClientInspector: View {
    @Environment(PermissionsModel.self) private var model
    let client: KnownClient?

    var body: some View {
        if let known = client {
            Form {
                Section {
                    HStack(spacing: 12) {
                        ClientIcon(executable: known.client.executable)
                        Text(AgentText.name(known.client))
                            .font(.headline)
                    }
                }
                Section {
                    if let organization = known.client.organization {
                        LabeledContent("Organization", readable: organization)
                    }
                    if let signer = known.client.signer {
                        LabeledContent("Signed By", readable: signer)
                    }
                    LabeledContent("Signature", readable: AgentText.kind(known.client.kind))
                    if let program = known.client.executable {
                        LabeledContent("Program") {
                            Text(AgentText.macPath(program))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                        }
                    }
                    if let reported = known.client.reportedName {
                        LabeledContent("Reports Itself As", readable: GuestText.quoted(reported))
                    }
                }
                if known.client.kind != .guest, known.client.kind != .unidentified {
                    Section {
                        Picker("Profile", selection: profile(of: known.client.key)) {
                            ForEach(AgentProfile.allCases, id: \.self) { profile in
                                Text(AgentText.profile(profile)).tag(profile)
                            }
                        }
                        .accessibilityIdentifier("agents.permissions.profile")
                    } footer: {
                        Text(
                            "The profile bounds every session of this agent, whatever it is allowed. Without one it has Full."
                        )
                        .foregroundStyle(.primary)
                    }
                }
                Section {
                    LabeledContent(
                        "First Seen", readable: known.firstSeen.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent(
                        "Last Seen", readable: known.lastSeen.formatted(date: .abbreviated, time: .shortened))
                }
            }
            .formStyle(.grouped)
            .accessibilityIdentifier("agents.permissions.inspector")
        } else {
            ContentUnavailableView("No Agent Selected", systemImage: "person.badge.key")
        }
    }

    private func profile(of key: String) -> Binding<AgentProfile> {
        Binding(
            get: { model.profile(of: key) ?? .full },
            set: { profile in Task { await model.setProfile(profile, of: key) } })
    }
}
