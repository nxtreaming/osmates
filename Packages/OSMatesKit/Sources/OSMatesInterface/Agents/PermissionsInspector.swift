import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Who the selected row's agent is, by its signature, and what it says it is (ADR-0077 point 2); the Access Limit that
// bounds every session of it, read only (ADR-0143, ADR-0155 point 17). A paired Mac's agent has only its identity.
struct PermissionsInspector: View {
    let client: AgentClient?
    let known: KnownClient?

    var body: some View {
        if let client {
            Form {
                Section {
                    HStack(spacing: 12) {
                        ClientIcon(executable: client.executable)
                        Text(verbatim: AgentWords.name(client))
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
                Section {
                    if let signer = client.signer {
                        row(Text("Signed By", bundle: .module), signer)
                    }
                    if let organization = client.organization {
                        row(Text("Organization", bundle: .module), organization)
                    }
                    row(Text("Signature", bundle: .module), AgentWords.kind(client.kind))
                    if let program = client.executable {
                        row(Text("Program", bundle: .module), AgentWords.macPath(program))
                    }
                    if let reported = client.reportedName {
                        row(Text("Reports Itself As", bundle: .module), GuestText.quoted(reported))
                    }
                }
                if let known, client.kind != .guest, client.kind != .unidentified {
                    Section {
                        row(Text("Access Limit", bundle: .module), (known.profile ?? .full).title)
                            .accessibilityIdentifier("agents.permissions.limit")
                    } footer: {
                        Text(
                            "Every session of this agent stays within it, whatever it is allowed on a machine. Only OSMates’ command line changes it. The Tools choice in Settings > Agents is another thing: it only sets what the app’s own configuration offers.",
                            bundle: .module)
                    }
                }
                if let known {
                    Section {
                        row(Text("First Seen", bundle: .module), Formats.precise(known.firstSeen))
                        row(Text("Last Seen", bundle: .module), Formats.precise(known.lastSeen))
                    }
                }
            }
            .formStyle(.grouped)
            .accessibilityIdentifier("agents.permissions.inspector")
        } else {
            ContentUnavailableView(
                String(localized: "No Agent Selected", bundle: .module), systemImage: "person.badge.key")
        }
    }

    private func row(_ label: Text, _ value: String) -> some View {
        ReadableRow(label) {
            Text(verbatim: value)
                .textSelection(.enabled)
        }
    }
}
