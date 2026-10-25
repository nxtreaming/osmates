import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The agents' programs OSMates has seen, by their signatures, what each may do and the questions waiting; UI-06 gives
// them a place of their own (ADR-0077 point 13).
struct AgentsSettingsView: View {
    @Environment(AgentsModel.self) private var agents

    var body: some View {
        Form {
            if agents.permissions.clients.isEmpty {
                Text("No agent has used OSMates yet. The first time one uses a machine, OSMates asks you.")
                    .foregroundStyle(.secondary)
            }
            ForEach(agents.permissions.clients, id: \.client.key) { known in
                Section {
                    let grants = agents.grants(of: known.client)
                    if grants.isEmpty {
                        Text("Nothing allowed")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(grants) { grant in
                        LabeledContent(target(of: grant)) {
                            HStack {
                                Text(summary(of: grant))
                                    .foregroundStyle(.secondary)
                                Button("Revoke") { Task { await agents.revoke(grant) } }
                            }
                        }
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(AgentText.name(known.client))
                        ClientLines(client: known.client)
                    }
                }
            }
            if !agents.permissions.questions.isEmpty {
                Section("Waiting for You") {
                    ForEach(agents.permissions.questions) { question in
                        LabeledContent(AgentText.name(question.client), value: AgentText.summary(question.subject))
                    }
                }
            }
            if let failure = agents.failure {
                Label(String(describing: failure), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 320)
        .task { await agents.load() }
    }

    private func target(of grant: PermissionGrant) -> String {
        agents.name(of: grant.target) ?? String(localized: "New machines")
    }

    private func summary(of grant: PermissionGrant) -> String {
        let scopes = grant.scopes.sorted().map(\.rawValue).joined(separator: ", ")
        let length =
            switch grant.duration {
            case .session: String(localized: "this session")
            case .day:
                grant.expiresAt.map { String(localized: "until \($0.formatted(date: .omitted, time: .shortened))") }
                    ?? ""
            case .always: String(localized: "always")
            }
        let waits = grant.needsConfirmation ? String(localized: ", asks again first") : ""
        return "\(scopes), \(length)\(waits)"
    }
}
