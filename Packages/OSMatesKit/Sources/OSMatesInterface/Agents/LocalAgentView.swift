import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// The person's own agent over ACP: its messages, plans, tool calls and proposed changes, its questions as a sheet, and
// Stop for the running turn (ADR-0200). Nothing starts until the person clicks Start.
public struct LocalAgentView: View {
    public static let idealSize = CGSize(width: 560, height: 720)
    public static let minimumSize = CGSize(width: 420, height: 420)

    @Bindable private var model: LocalAgentModel
    @State private var choosesFolder = false
    @State private var choosesProgram = false
    @FocusState private var promptFocused: Bool

    public init(model: LocalAgentModel) {
        self.model = model
    }

    private var agent: String {
        LocalAgentWords.agentName(model)
    }

    public var body: some View {
        VStack(spacing: 0) {
            switch model.phase {
            case .idle:
                setup
            case .starting:
                ProgressView(String(localized: "Starting “\(agent)”…", bundle: .module))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready, .ended:
                transcript
                Divider()
                footer
            }
        }
        .frame(
            minWidth: Self.minimumSize.width, idealWidth: Self.idealSize.width, maxWidth: .infinity,
            minHeight: Self.minimumSize.height, idealHeight: Self.idealSize.height, maxHeight: .infinity
        )
        .toolbar { toolbar }
        .navigationTitle(LocalAgentWords.windowTitle(machine: model.machine?.name))
        .navigationSubtitle(model.title.map(LocalAgentWords.agentText) ?? "")
        .sheet(item: permissionBinding) { permission in
            LocalAgentPermissionView(permission: permission, agent: agent) { option in
                Task { await model.answer(permission, with: option) }
            }
        }
        .fileImporter(isPresented: $choosesProgram, allowedContentTypes: [.item]) { result in
            if case .success(let url) = result {
                model.choose(executable: url.path(percentEncoded: false))
            }
        }
        .task { await model.findPrograms() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent.window")
    }

    private var permissionBinding: Binding<LocalAgentPermission?> {
        Binding(get: { model.permission }, set: { _ in })
    }

    // MARK: - Before the start

    @ViewBuilder private var setup: some View {
        if model.programs.isEmpty {
            ContentUnavailableView {
                Label(
                    String(localized: "No Agent Found", bundle: .module),
                    systemImage: "person.crop.circle.badge.questionmark")
            } description: {
                Text(
                    "Install an agent that speaks the Agent Client Protocol, such as Claude Code’s ACP adapter or Codex’s, then look again.",
                    bundle: .module)
            } actions: {
                ButtonRow(alignment: .center) {
                    Button(String(localized: "Look Again", bundle: .module)) { Task { await model.findPrograms() } }
                    Button(String(localized: "Choose Program…", bundle: .module)) { choosesProgram = true }
                }
            }
        } else {
            Form {
                Section {
                    Picker(String(localized: "Agent", bundle: .module), selection: $model.program) {
                        ForEach(model.programs) { program in
                            Text(verbatim: program.name).tag(Optional(program))
                        }
                    }
                    .accessibilityIdentifier("agent.program")
                    if let program = model.program {
                        LabeledContent(String(localized: "Program", bundle: .module)) {
                            Text(verbatim: ([program.executable] + program.arguments).joined(separator: " "))
                                .font(.body.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    Button(String(localized: "Choose Program…", bundle: .module)) { choosesProgram = true }
                } footer: {
                    Text(
                        "The agent runs as you, signed in its own way. OSMates gives it no key or password.",
                        bundle: .module
                    )
                    .foregroundStyle(.primary)
                }
                Section {
                    Picker(String(localized: "Tools", bundle: .module), selection: $model.profile) {
                        ForEach(AgentProfile.ordered, id: \.self) { profile in
                            Text(verbatim: profile.title).tag(profile)
                        }
                    }
                    .accessibilityIdentifier("agent.profile")
                } footer: {
                    Text(verbatim: model.profile.detail)
                        .foregroundStyle(.primary)
                }
                Section {
                    LabeledContent(String(localized: "Folder", bundle: .module)) {
                        Text(verbatim: model.folder)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                    Button(String(localized: "Choose Folder…", bundle: .module)) { choosesFolder = true }
                } footer: {
                    Text("The agent works in this folder on your Mac.", bundle: .module)
                        .foregroundStyle(.primary)
                }
                if let failure = model.failure {
                    Section {
                        failureLabel(failure)
                    }
                }
            }
            .formStyle(.grouped)
            // On the form, as one view takes one file importer.
            .fileImporter(isPresented: $choosesFolder, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result {
                    model.folder = url.path(percentEncoded: false)
                }
            }
            Divider()
            ButtonRow(alignment: .trailing) {
                Button(String(localized: "Start", bundle: .module)) { Task { await model.start() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canStart)
                    .accessibilityIdentifier("agent.start")
            }
            .padding()
        }
    }

    // MARK: - The conversation

    private var transcript: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if model.entries.isEmpty {
                        ContentUnavailableView {
                            Label(
                                String(localized: "Ask “\(agent)”", bundle: .module),
                                systemImage: "bubble.left.and.text.bubble.right")
                        } description: {
                            if let machine = model.machine {
                                Text("Your first request names “\(machine.name)” to the agent.", bundle: .module)
                            } else {
                                Text("It drives your machines with the permissions you give it.", bundle: .module)
                            }
                        }
                    }
                    ForEach(model.entries) { entry in
                        LocalAgentEntryView(entry: entry, agent: agent)
                            .id(entry.id)
                    }
                }
                .padding()
            }
            .onChange(of: model.entries.last) {
                if let last = model.entries.last {
                    reader.scrollTo(last.id, anchor: .bottom)
                }
            }
        }
        .accessibilityIdentifier("agent.transcript")
    }

    @ViewBuilder private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if case .ended(let exit) = model.phase {
                Label(LocalAgentWords.quit(agent: agent, exit: exit), systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                if !exit.errors.isEmpty {
                    GroupBox {
                        ScrollView {
                            Text(verbatim: LocalAgentWords.agentText(exit.errors))
                                .font(.body.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 120)
                    }
                    .accessibilityLabel(Text("What the agent wrote before it quit", bundle: .module))
                }
                ButtonRow(alignment: .trailing) {
                    Button(String(localized: "Start Again", bundle: .module)) { Task { await model.start() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.canStart)
                }
            } else {
                if let failure = model.failure {
                    failureLabel(failure)
                }
                HStack(alignment: .bottom) {
                    TextField(
                        String(localized: "Ask “\(agent)”", bundle: .module), text: $model.draft, axis: .vertical
                    )
                    .lineLimit(1...8)
                    .textFieldStyle(.roundedBorder)
                    .focused($promptFocused)
                    .onSubmit { Task { await model.send() } }
                    .accessibilityIdentifier("agent.prompt")
                    if model.isWorking {
                        Button(String(localized: "Stop", bundle: .module)) { Task { await model.stop() } }
                            .keyboardShortcut(".", modifiers: .command)
                            .help(String(localized: "Stop the agent’s work on this request", bundle: .module))
                            .accessibilityIdentifier("agent.stop")
                    } else {
                        Button(String(localized: "Send", bundle: .module)) { Task { await model.send() } }
                            .keyboardShortcut(.return, modifiers: .command)
                            .disabled(!model.canSend)
                            .accessibilityIdentifier("agent.send")
                    }
                }
            }
        }
        .padding()
        .onAppear { promptFocused = true }
    }

    private func failureLabel(_ failure: LocalAgentFailure) -> some View {
        let words = LocalAgentWords.failure(failure, agent: agent)
        return Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: words.problem)
                    .fixedSize(horizontal: false, vertical: true)
                if let suggestion = words.suggestion {
                    Text(verbatim: suggestion)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("agent.failure")
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            if model.isConnected {
                Menu {
                    Button(String(localized: "New Conversation", bundle: .module)) {
                        Task { await model.newSession() }
                    }
                    .disabled(model.isWorking)
                    if model.canReopen {
                        Section(String(localized: "Earlier Conversations", bundle: .module)) {
                            if model.sessions.isEmpty {
                                Text("None in This Folder", bundle: .module)
                            }
                            ForEach(model.sessions) { session in
                                Button(sessionTitle(session)) { Task { await model.reopen(session) } }
                            }
                        }
                    }
                } label: {
                    Label(String(localized: "Conversations", bundle: .module), systemImage: "text.bubble")
                }
                .menuIndicator(.visible)
                .help(String(localized: "Start a new conversation or open an earlier one", bundle: .module))
                .accessibilityIdentifier("agent.conversations")
                Button {
                    Task { await model.end() }
                } label: {
                    Label(String(localized: "Quit Agent", bundle: .module), systemImage: "power")
                }
                .help(String(localized: "End the agent’s process", bundle: .module))
                .accessibilityIdentifier("agent.quit")
            }
        }
    }

    private func sessionTitle(_ session: LocalAgentSessionSummary) -> String {
        let title = session.title.map(LocalAgentWords.agentText) ?? String(localized: "Untitled", bundle: .module)
        guard let updated = session.updated else { return title }
        return String(
            localized: "\(title), \(updated.formatted(date: .abbreviated, time: .shortened))", bundle: .module)
    }
}

// One entry of the conversation.
struct LocalAgentEntryView: View {
    let entry: LocalAgentModel.Entry
    let agent: String

    var body: some View {
        switch entry.content {
        case .person(let text):
            VStack(alignment: .leading, spacing: 4) {
                Text("You", bundle: .module)
                    .font(.headline)
                Text(verbatim: LocalAgentWords.agentText(text))
                    .textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
        case .agent(let text, _):
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: agent)
                    .font(.headline)
                Text(LocalAgentWords.message(text))
                    .textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
        case .thought(let text, _):
            DisclosureGroup {
                Text(LocalAgentWords.message(text))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label(String(localized: "Thinking", bundle: .module), systemImage: "brain")
            }
        case .toolCall(let call):
            LocalAgentToolCallView(call: call)
        case .plan(let plan):
            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(plan.enumerated()), id: \.offset) { _, step in
                        Label {
                            Text(verbatim: LocalAgentWords.agentText(step.content))
                        } icon: {
                            Image(systemName: LocalAgentWords.planSymbol(step.status))
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(verbatim: LocalAgentWords.agentText(step.content)))
                        .accessibilityValue(
                            Text(
                                verbatim:
                                    "\(LocalAgentWords.planStatus(step.status)), \(LocalAgentWords.priority(step.priority))"
                            ))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Text("Plan", bundle: .module)
            }
        case .stopped(let reason):
            Label(LocalAgentWords.stopReason(reason), systemImage: "stop.circle")
        case .failure(let failure):
            let words = LocalAgentWords.failure(failure, agent: agent)
            Label {
                Text(verbatim: [words.problem, words.suggestion].compactMap { $0 }.joined(separator: " "))
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
            }
        }
    }
}

// A tool call with its status, and what it changed or said under a disclosure.
struct LocalAgentToolCallView: View {
    let call: LocalAgentToolCall
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            LocalAgentCallDetails(
                content: call.content, locations: call.locations, input: call.input)
        } label: {
            HStack {
                Label {
                    Text(verbatim: LocalAgentWords.agentText(call.title))
                } icon: {
                    Image(systemName: LocalAgentWords.kindSymbol(call.kind))
                }
                Spacer()
                Label {
                    Text(verbatim: LocalAgentWords.status(call.status))
                } icon: {
                    Image(systemName: LocalAgentWords.statusSymbol(call.status))
                        .symbolRenderingMode(call.status == .failed ? .multicolor : .monochrome)
                }
            }
            .accessibilityElement(children: .combine)
        }
        .onAppear {
            isExpanded = call.content.contains { if case .diff = $0 { true } else { false } }
        }
    }
}

// What a call carries: the paths it touches, its input and its content, all read-only.
struct LocalAgentCallDetails: View {
    let content: [LocalAgentToolCall.Content]
    let locations: [LocalAgentToolCall.Location]
    let input: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(locations.enumerated()), id: \.offset) { _, location in
                Text(verbatim: path(location))
                    .font(.body.monospaced())
                    .textSelection(.enabled)
            }
            if let input, !input.isEmpty {
                GroupBox {
                    Text(verbatim: LocalAgentWords.agentText(input))
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text("Input", bundle: .module)
                }
            }
            ForEach(Array(content.enumerated()), id: \.offset) { _, item in
                switch item {
                case .text(let text):
                    Text(LocalAgentWords.message(text))
                        .textSelection(.enabled)
                case .diff(let diff):
                    LocalAgentDiffView(diff: diff)
                case .terminal:
                    Text("The command’s output shows in the agent’s own terminal.", bundle: .module)
                case .link(let name, let uri):
                    Text(verbatim: "\(LocalAgentWords.agentText(name)) (\(LocalAgentWords.agentText(uri)))")
                        .textSelection(.enabled)
                case .other:
                    Text("Content the panel doesn’t show.", bundle: .module)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func path(_ location: LocalAgentToolCall.Location) -> String {
        let path = LocalAgentWords.agentText(location.path)
        guard let line = location.line else { return path }
        return "\(path):\(line)"
    }
}

// A proposed change as lines with a mark each: no color tells what changed.
struct LocalAgentDiffView: View {
    let diff: LocalAgentDiff

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(diff.lines.enumerated()), id: \.offset) { _, line in
                    row(line)
                }
                if diff.isCut {
                    Text("Only the first \(LocalAgentDiff.maximumLines) lines are shown.", bundle: .module)
                        .padding(.top, 4)
                }
            }
            .font(.body.monospaced())
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(
                verbatim: diff.oldText == nil
                    ? String(localized: "New file \(LocalAgentWords.agentText(diff.path))", bundle: .module)
                    : LocalAgentWords.agentText(diff.path))
        }
    }

    @ViewBuilder private func row(_ line: LocalAgentDiff.Line) -> some View {
        switch line.kind {
        case .unchanged:
            Text(verbatim: "  " + LocalAgentWords.agentText(line.text))
        case .removed:
            Text(verbatim: "- " + LocalAgentWords.agentText(line.text))
                .accessibilityLabel(Text("Removed: \(LocalAgentWords.agentText(line.text))", bundle: .module))
        case .added:
            Text(verbatim: "+ " + LocalAgentWords.agentText(line.text))
                .accessibilityLabel(Text("Added: \(LocalAgentWords.agentText(line.text))", bundle: .module))
        case .skipped(let count):
            Text("\(count) unchanged lines", bundle: .module)
                .padding(.vertical, 2)
        }
    }
}

// The agent's question before one of its own tool calls, in OSMates' words: what it is and what it touches, the
// agent's title as its own, and its choices by their kind. Escape refuses; nothing takes Return.
struct LocalAgentPermissionView: View {
    let permission: LocalAgentPermission
    let agent: String
    let answer: (LocalAgentPermission.Option?) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Text(verbatim: LocalAgentWords.question(agent: agent, kind: permission.toolCall.kind))
                        .font(.headline)
                    if let title = permission.toolCall.title, !title.isEmpty {
                        LabeledContent(String(localized: "The agent says", bundle: .module)) {
                            Text(verbatim: LocalAgentWords.agentText(title))
                                .textSelection(.enabled)
                        }
                    }
                }
                Section {
                    LocalAgentCallDetails(
                        content: permission.toolCall.content ?? [], locations: permission.toolCall.locations ?? [],
                        input: permission.toolCall.input)
                }
                Section {
                    ForEach(permission.options) { option in
                        LabeledContent(LocalAgentWords.option(option.kind)) {
                            Text(verbatim: LocalAgentWords.agentText(option.name))
                        }
                    }
                } header: {
                    Text("Choices", bundle: .module)
                } footer: {
                    Text("The agent keeps what Always and Never mean, and for how long.", bundle: .module)
                        .foregroundStyle(.primary)
                }
            }
            .formStyle(.grouped)
            Divider()
            ButtonRow(alignment: .trailing) {
                ForEach(permission.options) { option in
                    if option.kind.allows {
                        Button(LocalAgentWords.option(option.kind)) { answer(option) }
                            .accessibilityIdentifier("agent.question.\(option.kind.rawValue)")
                    } else if option.id == permission.refusal?.id {
                        Button(LocalAgentWords.option(option.kind), role: .cancel) { answer(option) }
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("agent.question.\(option.kind.rawValue)")
                    } else {
                        Button(LocalAgentWords.option(option.kind)) { answer(option) }
                            .accessibilityIdentifier("agent.question.\(option.kind.rawValue)")
                    }
                }
                if permission.refusal == nil {
                    Button(String(localized: "Cancel", bundle: .module), role: .cancel) { answer(nil) }
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding()
        }
        .frame(minWidth: 420, idealWidth: 480, minHeight: 320, idealHeight: 460)
        .presentationSizing(.fitted)
        .onExitCommand { answer(permission.refusal) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent.question")
    }
}
