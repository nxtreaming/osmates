import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// One question for the person at a time, in OSMates' own words: nothing a model wrote shows here. It has no default
// button, so that Return does not allow by habit, and Escape is Don't Allow (ADR-0077 point 7).
struct ApprovalSheet: View {
    @Environment(ApprovalModel.self) private var approvals
    let question: ApprovalRequest
    // A paired Mac's question names that Mac (ADR-0151 point 7).
    let mac: String?
    @State private var choices: ApprovalChoices
    @State private var isAnswering = false
    @State private var failure: String?

    init(question: ApprovalRequest, mac: String? = nil) {
        self.question = question
        self.mac = mac
        _choices = State(initialValue: ApprovalChoices(for: question))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                ClientIcon(executable: question.client.executable)
                VStack(alignment: .leading, spacing: 4) {
                    if let mac {
                        Text("On “\(mac)”")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("approval.mac")
                    }
                    Text(title)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("approval.title")
                    ClientLines(client: question.client, claim: question.claim)
                }
            }
            details
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
            HStack {
                if approvals.waiting > 0 {
                    Text("\(approvals.waiting) more waiting")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Don’t Allow", role: .cancel) { answer(.deny) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("approval.deny")
                Button(allowTitle, role: isDeletion ? .destructive : nil) { answer(choices.answer(to: question)) }
                    .disabled(!choices.canAllow(question))
                    .accessibilityIdentifier("approval.allow")
            }
            .disabled(isAnswering)
        }
        .padding(20)
        .frame(width: 480)
        .onChange(of: question.subject) { earlier, subject in
            choices.join(subject, after: earlier)
        }
        .interactiveDismissDisabled()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval.sheet")
    }

    private var client: String { AgentText.name(question.client) }

    private var title: String {
        switch question.subject {
        case .grant(let grant):
            grant.machineName.map { String(localized: "Allow \(client) to use “\($0)”?") }
                ?? String(localized: "Allow \(client) to create machines?")
        case .copy(let copy) where copy.direction == .toGuest:
            String(localized: "Allow \(client) to copy a file from this Mac to “\(copy.machineName)”?")
        case .copy(let copy):
            String(localized: "Allow \(client) to copy a file from “\(copy.machineName)” to this Mac?")
        case .hostFile:
            String(localized: "Allow \(client) to read a file on this Mac?")
        case .deleteMachine(_, let name, _):
            String(localized: "Allow \(client) to delete “\(name)”?")
        case .useAgain(_, let name):
            String(localized: "Allow \(client) to use “\(name)” again?")
        case .forward(let question):
            String(localized: "Allow \(client) to forward this Mac's ports to “\(question.machineName)”?")
        }
    }

    private var allowTitle: String {
        isDeletion ? String(localized: "Delete") : String(localized: "Allow")
    }

    private var isDeletion: Bool {
        if case .deleteMachine = question.subject { return true }
        return false
    }

    @ViewBuilder
    private var details: some View {
        switch question.subject {
        case .grant(let grant):
            GrantChoices(grant: grant, scopes: $choices.scopes)
            durations
        case .copy(let copy):
            CopyDetails(copy: copy)
            if let folder = copy.folder {
                Picker("Allow", selection: $choices.folder) {
                    Text("This Copy Only").tag(String?.none)
                    Text("Copies in “\(AgentText.macPath(folder))”").tag(String?.some(folder))
                }
                .pickerStyle(.radioGroup)
                if choices.folder != nil {
                    durations
                }
            }
        case .hostFile(let path, _):
            Text("It asks to install a machine from \(AgentText.macPath(path)). The machine gets what the file holds.")
                .fixedSize(horizontal: false, vertical: true)
        case .deleteMachine(_, let name, let snapshots):
            Text(
                snapshots == 0
                    ? "“\(name)” and its disk are deleted. This cannot be undone."
                    : "“\(name)”, its disk and its \(snapshots) snapshots are deleted. This cannot be undone."
            )
            .fixedSize(horizontal: false, vertical: true)
        case .useAgain(_, let name):
            Text("Its session on “\(name)” was ended. It can use “\(name)” as before once you allow it.")
                .fixedSize(horizontal: false, vertical: true)
        case .forward(let question):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(question.forwards, id: \.self) { forward in
                    Text(AgentText.forward(forward))
                }
                Text(
                    """
                    Programs on this Mac that trust localhost, such as browsers and sign-in redirects, reach what the \
                    guest serves there. Only this Mac reaches these ports.
                    """
                )
                .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var durations: some View {
        if !question.durations.isEmpty {
            Picker("Duration", selection: $choices.duration) {
                ForEach(question.durations, id: \.self) { duration in
                    Text(AgentText.duration(duration)).tag(GrantDuration?.some(duration))
                }
            }
            .fixedSize()
            .accessibilityIdentifier("approval.duration")
            if let limit = AgentText.limit(question.client.kind) {
                Text(limit)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func answer(_ answer: ApprovalAnswer) {
        isAnswering = true
        Task {
            do {
                try await approvals.answer(question.id, with: answer)
            } catch {
                failure = String(describing: error)
            }
            isAnswering = false
        }
    }

}

// The scopes a session asks for, ticked, beside the others its profile could use; the shares the guest reaches.
private struct GrantChoices: View {
    let grant: GrantQuestion
    @Binding var scopes: Set<AgentScope>

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScopeToggles(
                offered: AgentScope.allCases.filter(grant.offered.contains), administrator: grant.administrator,
                scopes: $scopes)
            ForEach(grant.shares, id: \.name) { share in
                Label(shareText(share), systemImage: "folder")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func shareText(_ share: SharedFolder) -> String {
        let machine = grant.machineName ?? ""
        let folder = AgentText.macPath(share.folder.path(percentEncoded: false))
        return share.readOnly
            ? String(
                localized:
                    "“\(machine)” shares “\(share.name)” (\(folder), read-only) with this Mac. Undo Agent Session does not restore it."
            )
            : String(
                localized:
                    "“\(machine)” shares “\(share.name)” (\(folder), read and write) with this Mac. Undo Agent Session does not restore it."
            )
    }
}

private struct CopyDetails: View {
    let copy: CopyQuestion

    var body: some View {
        Grid(alignment: .leading, verticalSpacing: 4) {
            GridRow {
                Text(copy.direction == .toGuest ? "From this Mac" : "From “\(copy.machineName)”")
                    .foregroundStyle(.secondary)
                Text(
                    copy.direction == .toGuest ? AgentText.macPath(copy.hostPath) : AgentText.guestPath(copy.guestPath)
                )
                .textSelection(.enabled)
            }
            GridRow {
                Text(copy.direction == .toGuest ? "To “\(copy.machineName)”" : "To this Mac")
                    .foregroundStyle(.secondary)
                Text(
                    copy.direction == .toGuest ? AgentText.guestPath(copy.guestPath) : AgentText.macPath(copy.hostPath)
                )
                .textSelection(.enabled)
            }
        }
    }
}

// Who asks, by the signature, then what it says it is, or that it runs the agent commands.
struct ClientLines: View {
    let client: AgentClient
    let claim: ClientClaim?

    var body: some View {
        if let signer = client.signer {
            Text(signer)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if let claim {
            Text(AgentText.claim(claim))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// The program's own icon, or its app's.
struct ClientIcon: View {
    let executable: String?

    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: Self.iconPath(executable)))
            .resizable()
            .frame(width: 48, height: 48)
            .accessibilityHidden(true)
    }

    private static func iconPath(_ executable: String?) -> String {
        guard let executable else { return "/System/Applications/Utilities/Terminal.app" }
        if let range = executable.range(of: ".app/Contents/MacOS/") {
            return String(executable[..<range.lowerBound]) + ".app"
        }
        return executable
    }
}
