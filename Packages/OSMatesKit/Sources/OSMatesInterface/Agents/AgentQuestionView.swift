import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// One question in OSMates' own words: nothing a model wrote shows but paths, escaped. Don't Allow takes Escape and
// nothing takes Return, so a habit never allows; closing the window answers nothing (ADR-0077 point 7, ADR-0155
// point 11). The window is sized for the nine scopes and three folders, and scrolls beyond them.
public struct AgentQuestionView: View {
    public static let idealSize = CGSize(width: 520, height: 760)
    public static let minimumSize = CGSize(width: 460, height: 360)

    private let waiting: WaitingQuestion
    private let others: Int
    // Why Don't Allow from the question's notification was not taken, until this window answers.
    private let refusal: Explanation?
    private let answer: @MainActor (ApprovalAnswer) async throws -> Void
    @State private var choices: ApprovalChoices
    @State private var isAnswering = false
    @State private var failure: Explanation?

    public init(
        _ waiting: WaitingQuestion, others: Int, refusal: Explanation? = nil,
        answer: @escaping @MainActor (ApprovalAnswer) async throws -> Void
    ) {
        self.waiting = waiting
        self.others = others
        self.refusal = refusal
        self.answer = answer
        _choices = State(initialValue: ApprovalChoices(for: waiting.question))
    }

    public static func title(of waiting: WaitingQuestion) -> String {
        AgentWords.question(waiting.question.subject, client: waiting.question.client)
    }

    private var question: ApprovalRequest { waiting.question }

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                header
                details
            }
            .formStyle(.grouped)
            Divider()
            // Under the form and above the buttons, so it shows however far the form scrolled.
            if let failure = failure ?? refusal {
                ExplanationView(failure)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .top])
                    .accessibilityIdentifier("question.failure")
            }
            HStack {
                if others > 0 {
                    Text(verbatim: AgentWords.moreWaiting(others))
                        .accessibilityIdentifier("question.waiting")
                }
                Spacer()
                Button(String(localized: "Don’t Allow", bundle: .module), role: .cancel) { send(.deny) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("question.deny")
                Button(allowTitle, role: isDeletion ? .destructive : nil) { send(choices.answer(to: question)) }
                    .disabled(!choices.canAllow(question))
                    .accessibilityIdentifier("question.allow")
            }
            .padding()
            .disabled(isAnswering)
        }
        .frame(
            minWidth: Self.minimumSize.width, idealWidth: Self.idealSize.width, maxWidth: .infinity,
            minHeight: Self.minimumSize.height, idealHeight: Self.idealSize.height, maxHeight: .infinity
        )
        // Scopes that join the question while it shows come ticked.
        .onChange(of: question.subject) { earlier, subject in
            choices.join(subject, after: earlier)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("question.window")
    }

    private var header: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                ClientIcon(executable: question.client.executable)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: Self.title(of: waiting))
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("question.title")
                    if let mac = waiting.macName {
                        Text(verbatim: AgentWords.onMac(mac))
                            .accessibilityIdentifier("question.mac")
                    }
                }
            }
            if let signer = question.client.signer {
                ReadableRow(Text("Signed By", bundle: .module)) {
                    Text(verbatim: signer)
                        .textSelection(.enabled)
                }
            }
            if let claim = question.claim {
                switch claim {
                case .reported(let name):
                    ReadableRow(Text("Reports Itself As", bundle: .module)) {
                        Text(verbatim: GuestText.quoted(name))
                    }
                case .commands:
                    Text(verbatim: AgentWords.claim(claim))
                }
            }
        }
    }

    @ViewBuilder private var details: some View {
        switch question.subject {
        case .grant(let grant):
            Section(String(localized: "What It May Do", bundle: .module)) {
                ScopeToggles(
                    offered: AgentScope.allCases.filter(grant.offered.contains), administrator: grant.administrator,
                    scopes: $choices.scopes)
            }
            if !grant.shares.isEmpty {
                Section {
                    ForEach(grant.shares, id: \.name) { share in
                        Label {
                            Text(verbatim: shareText(share))
                        } icon: {
                            Image(systemName: "folder")
                        }
                    }
                } header: {
                    Text("Shared Folders", bundle: .module)
                } footer: {
                    Text("Undo Agent Session does not restore what it changes in them.", bundle: .module)
                }
            }
            durations
        case .copy(let copy):
            Section {
                ReadableRow(Text(verbatim: copy.direction == .toGuest ? fromThisMac : from(copy.machineName))) {
                    Text(
                        verbatim: copy.direction == .toGuest
                            ? AgentWords.macPath(copy.hostPath) : AgentWords.guestPath(copy.guestPath)
                    )
                    .textSelection(.enabled)
                }
                ReadableRow(Text(verbatim: copy.direction == .toGuest ? to(copy.machineName) : toThisMac)) {
                    Text(
                        verbatim: copy.direction == .toGuest
                            ? AgentWords.guestPath(copy.guestPath) : AgentWords.macPath(copy.hostPath)
                    )
                    .textSelection(.enabled)
                }
            }
            if let folder = copy.folder {
                Section {
                    Picker(String(localized: "Allow", bundle: .module), selection: $choices.folder) {
                        Text("This Copy Only", bundle: .module).tag(String?.none)
                        Text("Copies in “\(AgentWords.macPath(folder))”", bundle: .module).tag(String?.some(folder))
                    }
                    .pickerStyle(.radioGroup)
                    .accessibilityIdentifier("question.folder")
                }
                if choices.folder != nil {
                    durations
                }
            }
        case .hostFile(let path, _):
            Section {
                Text(
                    "It asks to install a machine from \(AgentWords.macPath(path)). The machine gets what the file holds.",
                    bundle: .module)
            }
        case .deleteMachine(_, let name, let snapshots):
            Section {
                Text(
                    verbatim: snapshots == 0
                        ? String(
                            localized: "“\(name)” and its disk are deleted. This cannot be undone.", bundle: .module)
                        : String(
                            localized:
                                "“\(name)”, its disk and its \(snapshots) snapshots are deleted. This cannot be undone.",
                            bundle: .module))
            }
        case .useAgain(_, let name):
            Section {
                Text(
                    "Its session on “\(name)” was ended. It can use “\(name)” as before once you allow it.",
                    bundle: .module)
            }
        case .forward(let forward):
            Section {
                ForEach(forward.forwards, id: \.self) { port in
                    Text(verbatim: AgentWords.forward(port))
                        .textSelection(.enabled)
                }
                Label {
                    Text(
                        "Programs on this Mac that trust localhost, such as browsers and sign-in redirects, reach what the machine serves there. Only this Mac reaches these ports.",
                        bundle: .module)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                }
            }
        // The reason is the model's own words, shown escaped and named as what the agent says (ADR-0242).
        case .egress(let egress):
            Section {
                ReadableRow(Text("Destination", bundle: .module)) {
                    Text(verbatim: egress.rule.description)
                        .monospaced()
                        .textSelection(.enabled)
                }
                ReadableRow(Text("The Agent Says", bundle: .module)) {
                    Text(verbatim: egress.shownReason)
                        .textSelection(.enabled)
                }
            } footer: {
                Text(
                    "Allow adds the destination to the machine’s allowed destinations, which you can remove in its Network settings. The agent can’t add one itself.",
                    bundle: .module)
            }
        }
    }

    @ViewBuilder private var durations: some View {
        if !question.durations.isEmpty {
            Section {
                Picker(String(localized: "Duration", bundle: .module), selection: $choices.duration) {
                    ForEach(question.durations, id: \.self) { duration in
                        Text(verbatim: AgentWords.duration(duration)).tag(GrantDuration?.some(duration))
                    }
                }
                .accessibilityIdentifier("question.duration")
            } footer: {
                if let limit = AgentWords.limit(question.client.kind) {
                    Text(verbatim: limit)
                }
            }
        }
    }

    private var allowTitle: String {
        isDeletion ? String(localized: "Delete", bundle: .module) : String(localized: "Allow", bundle: .module)
    }

    private var isDeletion: Bool {
        if case .deleteMachine = question.subject { return true }
        return false
    }

    private var fromThisMac: String { String(localized: "From This Mac", bundle: .module) }
    private var toThisMac: String { String(localized: "To This Mac", bundle: .module) }

    private func from(_ machine: String) -> String {
        String(localized: "From “\(machine)”", bundle: .module)
    }

    private func to(_ machine: String) -> String {
        String(localized: "To “\(machine)”", bundle: .module)
    }

    private func shareText(_ share: SharedFolder) -> String {
        let folder = AgentWords.macPath(share.folder.path(percentEncoded: false))
        return share.readOnly
            ? String(localized: "“\(share.name)”: \(folder), read only", bundle: .module)
            : String(localized: "“\(share.name)”: \(folder), read and write", bundle: .module)
    }

    private func send(_ answer: ApprovalAnswer) {
        isAnswering = true
        failure = nil
        Task {
            do {
                try await self.answer(answer)
            } catch {
                failure = Explanation(error)
            }
            isAnswering = false
        }
    }
}
