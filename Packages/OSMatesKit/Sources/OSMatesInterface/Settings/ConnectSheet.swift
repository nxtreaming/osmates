import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Only OSMates' entry of each file shows, as the rest can hold secrets, and Connect writes only what it shows
// (ADR-0107 point 2). Save and Disconnect are never the default button (probe P5).
public struct ConnectSheet: View {
    public static let minimumWidth: CGFloat = 460
    public static let idealWidth: CGFloat = 560

    @Environment(AgentAppsModel.self) private var model

    public init() {}

    public var body: some View {
        if let sheet = model.sheet {
            VStack(spacing: 0) {
                Form {
                    tools(sheet)
                    if sheet.replanned {
                        Section {
                            Label {
                                Text(
                                    "A file changed meanwhile, so nothing was written to it. This is the change now.",
                                    bundle: .module)
                            } icon: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .accessibilityIdentifier("agents.connect.replanned")
                        }
                    }
                    if let plan = sheet.plan {
                        PlanSections(sheet: sheet, plan: plan)
                    }
                    if let failure = sheet.failure {
                        Section {
                            ExplanationView(Explanation(failure))
                                .accessibilityIdentifier("agents.connect.failure")
                        }
                    }
                }
                .formStyle(.grouped)
                Divider()
                buttons(sheet)
                    .padding()
            }
            .frame(minWidth: Self.minimumWidth, idealWidth: Self.idealWidth, minHeight: 240)
            .presentationSizing(.fitted)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("agents.connect.sheet")
        }
    }

    private func tools(_ sheet: AgentAppsModel.Sheet) -> some View {
        Section {
            if sheet.action == .disconnect {
                Text("Removes OSMates’ entry from \(sheet.app.name)’s settings.", bundle: .module)
            } else {
                Picker(
                    selection: Binding(get: { sheet.profile }, set: { profile in Task { await model.choose(profile) } })
                ) {
                    ForEach(AgentProfile.ordered, id: \.self) { profile in
                        Text(verbatim: profile.title).tag(profile)
                    }
                } label: {
                    Text("Tools", bundle: .module)
                }
                .pickerStyle(.segmented)
                .disabled(sheet.phase == .applying)
                .accessibilityIdentifier("agents.connect.tools")
            }
        } header: {
            Text(verbatim: AgentAppWords.title(sheet))
                .accessibilityIdentifier("agents.connect.title")
        } footer: {
            if sheet.action != .disconnect {
                Text(verbatim: sheet.profile.detail)
                    .foregroundStyle(.primary)
            }
        }
    }

    private func buttons(_ sheet: AgentAppsModel.Sheet) -> some View {
        HStack {
            if sheet.phase != .ready {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(
                        sheet.phase == .applying
                            ? Text("Writing the settings", bundle: .module)
                            : Text("Reading the settings", bundle: .module))
            }
            Spacer()
            Button(role: .cancel) {
                model.cancel()
            } label: {
                Text("Cancel", bundle: .module)
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("agents.connect.cancel")
            applyButton(sheet)
                .accessibilityIdentifier("agents.connect.apply")
        }
    }

    @ViewBuilder private func applyButton(_ sheet: AgentAppsModel.Sheet) -> some View {
        switch sheet.action {
        case .connect:
            Button {
                Task { await model.apply() }
            } label: {
                Text("Connect", bundle: .module)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!sheet.canApply || !model.canRegister)
        case .change:
            Button {
                Task { await model.apply() }
            } label: {
                Text("Save", bundle: .module)
            }
            .disabled(!sheet.canApply || !model.canRegister)
        case .disconnect:
            Button(role: .destructive) {
                Task { await model.apply() }
            } label: {
                Text("Disconnect", bundle: .module)
            }
            .disabled(!sheet.canApply)
        }
    }
}

private struct PlanSections: View {
    let sheet: AgentAppsModel.Sheet
    let plan: AgentAppPlan

    private var app: String { sheet.app.name }

    var body: some View {
        if let missing = plan.missing {
            Section {
                Text(
                    "\(missing) was not found in the folders its installers use. Connect \(app) from Terminal, where your PATH finds it.",
                    bundle: .module
                )
                .fixedSize(horizontal: false, vertical: true)
                terminalCommand
            }
        } else if plan.isEmpty {
            Section {
                sheet.action == .disconnect
                    ? Text("\(app) has no entry for OSMates.", bundle: .module)
                    : Text("\(app) already uses these tools.", bundle: .module)
            }
        }
        ForEach(plan.changes, id: \.self) { change in
            FileChangeSection(change: change)
        }
        if !plan.removedFolders.isEmpty {
            Section {
                ForEach(plan.removedFolders, id: \.self) { folder in
                    Text(verbatim: folder)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                }
            } header: {
                Text("Deletes", bundle: .module)
            } footer: {
                Text("\(app)’s copy of OSMates’ tools, which it makes again.", bundle: .module)
                    .foregroundStyle(.primary)
            }
        }
        if !plan.commands.isEmpty {
            Section {
                ForEach(plan.commands, id: \.self) { command in
                    Text(verbatim: ShellWords.command(command))
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("agents.connect.command")
                }
            } header: {
                Text("Then OSMates Runs", bundle: .module)
            }
        }
        if !sheet.app.locatedBy.isEmpty, plan.missing == nil, sheet.action != .disconnect {
            Section {
                Text(
                    "If you set \(sheet.app.locatedBy.formatted(.list(type: .or))) for \(app), it reads its settings from another file. Connect it from Terminal instead.",
                    bundle: .module
                )
                .fixedSize(horizontal: false, vertical: true)
                terminalCommand
            }
        }
        if !plan.isEmpty, plan.missing == nil {
            Section {
                Text(verbatim: AgentAppWords.nextStep(sheet.app.nextStep, app: app))
                    .accessibilityIdentifier("agents.connect.nextStep")
            }
        }
    }

    private var terminalCommand: some View {
        CopyableRow(
            label: Text("Command", bundle: .module), text: sheet.terminalCommand, identifier: "agents.connect.terminal")
    }
}

// A file's path, what leaves and what comes into OSMates' entry, as plain lines, and where the file is copied first.
private struct FileChangeSection: View {
    let change: AgentAppPlan.Change

    var body: some View {
        Section {
            lines(of: .removed, Text("Removes", bundle: .module), identifier: "agents.connect.removes")
            lines(of: .added, Text("Adds", bundle: .module), identifier: "agents.connect.adds")
        } header: {
            Text(verbatim: change.file)
                .textSelection(.enabled)
        } footer: {
            Group {
                if let backup = change.backup {
                    Text("Only OSMates’ entry changes. The file is copied to \(backup) first.", bundle: .module)
                } else {
                    Text("Only OSMates’ entry changes.", bundle: .module)
                }
            }
            .foregroundStyle(.primary)
        }
    }

    @ViewBuilder private func lines(of kind: AgentAppPlan.Line.Kind, _ title: Text, identifier: String) -> some View {
        let lines = change.lines.filter { $0.kind == kind }.map(\.text)
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                title
                Text(verbatim: lines.joined(separator: "\n"))
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(identifier)
        }
    }
}
