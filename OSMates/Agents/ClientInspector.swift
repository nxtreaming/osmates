import OSMatesDomain
import SwiftUI

// Who the selected client is, by its signature, and what it says it is (ADR-0077 point 2).
struct ClientInspector: View {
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
                        LabeledContent("Organization", value: organization)
                    }
                    if let signer = known.client.signer {
                        LabeledContent("Signed By", value: signer)
                    }
                    LabeledContent("Signature", value: AgentText.kind(known.client.kind))
                    if let program = known.client.executable {
                        LabeledContent("Program") {
                            Text(AgentText.macPath(program))
                                .textSelection(.enabled)
                        }
                    }
                    if let reported = known.client.reportedName {
                        LabeledContent("Reports Itself As", value: GuestText.quoted(reported))
                    }
                }
                Section {
                    LabeledContent("First Seen", value: known.firstSeen.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent("Last Seen", value: known.lastSeen.formatted(date: .abbreviated, time: .shortened))
                }
            }
            .formStyle(.grouped)
            .accessibilityIdentifier("agents.permissions.inspector")
        } else {
            ContentUnavailableView("No Agent Selected", systemImage: "person.badge.key")
        }
    }
}
