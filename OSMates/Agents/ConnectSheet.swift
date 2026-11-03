import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Only OSMates' entry of each file shows, as the rest can hold secrets (ADR-0107 point 2).
struct ConnectSheet: View {
    @Environment(AgentAppsModel.self) private var model

    var body: some View {
        if let sheet = model.sheet {
            VStack(alignment: .leading, spacing: 14) {
                Text(title(sheet))
                    .font(.headline)
                    .accessibilityIdentifier("agents.connect.title")
                if sheet.action != .disconnect {
                    Picker(
                        "Tools",
                        selection: Binding(
                            get: { sheet.profile }, set: { profile in Task { await model.choose(profile) } })
                    ) {
                        ForEach([AgentProfile.full, .operator, .readOnly], id: \.self) { profile in
                            Text(AgentText.profile(profile)).tag(profile)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(sheet.phase == .applying)
                    .accessibilityIdentifier("agents.connect.tools")
                    Text(AgentText.profileDetail(sheet.profile))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        details(sheet)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 160, maxHeight: 360)
                if let failure = sheet.failure {
                    Label(Explanation(failure).description, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("agents.connect.failure")
                }
                HStack {
                    if sheet.phase != .ready {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Spacer()
                    Button("Cancel", role: .cancel) { model.cancel() }
                        .keyboardShortcut(.cancelAction)
                    applyButton(sheet)
                }
            }
            .padding(20)
            .frame(width: 560)
        }
    }

    @ViewBuilder
    private func applyButton(_ sheet: AgentAppsModel.Sheet) -> some View {
        switch sheet.action {
        case .connect:
            Button("Connect") { Task { await model.apply() } }
                .keyboardShortcut(.defaultAction)
                .disabled(!sheet.canApply || !model.canRegister)
                .accessibilityIdentifier("agents.connect.apply")
        case .change:
            Button("Save") { Task { await model.apply() } }
                .keyboardShortcut(.defaultAction)
                .disabled(!sheet.canApply || !model.canRegister)
                .accessibilityIdentifier("agents.connect.apply")
        case .disconnect:
            Button("Disconnect", role: .destructive) { Task { await model.apply() } }
                .disabled(!sheet.canApply)
                .accessibilityIdentifier("agents.connect.apply")
        }
    }

    private func title(_ sheet: AgentAppsModel.Sheet) -> String {
        switch sheet.action {
        case .connect: String(localized: "Connect \(sheet.app.name) to OSMates")
        case .change: String(localized: "Change \(sheet.app.name)’s Tools")
        case .disconnect: String(localized: "Disconnect \(sheet.app.name) from OSMates")
        }
    }

    @ViewBuilder
    private func details(_ sheet: AgentAppsModel.Sheet) -> some View {
        if sheet.replanned {
            Label(
                "A file changed meanwhile, so nothing was written to it. This is the change now.",
                systemImage: "arrow.clockwise"
            )
            .foregroundStyle(.secondary)
        }
        if let plan = sheet.plan {
            if let missing = plan.missing {
                Text(
                    "\(missing) was not found in the folders its installers use. Connect \(sheet.app.name) from Terminal, where your PATH finds it:"
                )
                .fixedSize(horizontal: false, vertical: true)
                TerminalCommand(command: sheet.terminalCommand)
            } else if plan.isEmpty {
                Text(
                    sheet.action == .disconnect
                        ? "\(sheet.app.name) has no entry for OSMates." : "\(sheet.app.name) already uses these tools."
                )
                .foregroundStyle(.secondary)
            }
            ForEach(plan.changes, id: \.self) { change in
                FileChange(change: change)
            }
            ForEach(plan.removedFolders, id: \.self) { folder in
                Text("Deletes \(folder), \(sheet.app.name)’s copy of OSMates’ tools.")
                    .font(.callout)
            }
            if !plan.commands.isEmpty {
                Text("Then OSMates runs:")
                    .font(.callout)
                ForEach(plan.commands, id: \.self) { command in
                    Text(command.map(ShellWord.quoted).joined(separator: " "))
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !sheet.app.locatedBy.isEmpty, plan.missing == nil, sheet.action != .disconnect {
                Text(
                    "If you set \(sheet.app.locatedBy.formatted(.list(type: .or))) for \(sheet.app.name), it reads its settings from another file. Connect it from Terminal instead:"
                )
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                TerminalCommand(command: sheet.terminalCommand)
            }
            if !plan.isEmpty, plan.missing == nil {
                Text(AgentText.nextStep(sheet.app.nextStep, app: sheet.app.name))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// A file's path, the change to OSMates' entry and where the file is copied first.
private struct FileChange: View {
    let change: AgentAppPlan.Change

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(change.file)
                .font(.callout.bold())
                .textSelection(.enabled)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(change.lines.enumerated()), id: \.offset) { _, line in
                    switch line.kind {
                    case .unchanged:
                        Text(" " + line.text)
                            .foregroundStyle(.secondary)
                    case .removed:
                        Text("-" + line.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.red.opacity(0.15))
                            .accessibilityLabel(Text("Removed: \(line.text)"))
                    case .added:
                        Text("+" + line.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.green.opacity(0.15))
                            .accessibilityLabel(Text("Added: \(line.text)"))
                    }
                }
            }
            .font(.callout.monospaced())
            .textSelection(.enabled)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
            if let backup = change.backup {
                Text("The file is copied to \(backup) first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// A command for Terminal, which Copy puts on the pasteboard.
struct TerminalCommand: View {
    let command: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(command)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("agents.connect.terminal")
            Spacer()
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }
            .accessibilityIdentifier("agents.connect.copy")
        }
    }
}

// A word of a command as a shell reads it.
enum ShellWord {
    static func quoted(_ text: String) -> String {
        let plain = text.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_./@:=".unicodeScalars.contains($0))
        }
        return plain && !text.isEmpty ? text : SSHConfiguration.shellQuoted(text)
    }
}
