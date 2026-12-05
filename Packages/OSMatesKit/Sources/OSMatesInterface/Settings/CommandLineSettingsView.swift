import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

public struct CommandLineSettingsView: View {
    @Environment(CommandLineModel.self) private var model
    @Environment(LibraryModel.self) private var library

    public init() {}

    public var body: some View {
        Form {
            Section {
                command
            } footer: {
                if model.asksForThePath {
                    Text(
                        "Turn on Add \(model.folder) to the PATH too, unless your shell already looks there.",
                        bundle: .module
                    )
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("settings.commandLine.asksForThePath")
                }
            }
            SSHByNameSection()
        }
        .formStyle(.grouped)
        .task { await model.refresh() }
        .task { await library.refreshSSH() }
    }

    @ViewBuilder private var command: some View {
        switch model.shape {
        case .homebrew(let link):
            ValueRow(link.path, identifier: "settings.commandLine.link") {
                Text(SettingsItem.commandLineLink.title)
                Text("From Homebrew, which removes it with OSMates:", bundle: .module)
                    .foregroundStyle(.primary)
            }
            .settingsItem(.commandLineLink)
            CommandBlock(lines: "brew uninstall --cask osmates", identifier: "settings.commandLine.homebrew")
        case .byHand(let link):
            ValueRow(link.path, identifier: "settings.commandLine.link") {
                Text(SettingsItem.commandLineLink.title)
                Text("You made this link, so remove it yourself:", bundle: .module)
                    .foregroundStyle(.primary)
            }
            .settingsItem(.commandLineLink)
            CommandBlock(lines: "sudo rm \(link.path)", identifier: "settings.commandLine.byHand")
        case .switches:
            Toggle(isOn: Binding(get: { model.isLinked }, set: { on in Task { await model.setLinked(on) } })) {
                Text(SettingsItem.commandLineLink.title)
                Text(linkWords)
                    .foregroundStyle(.primary)
            }
            .disabled(!model.canChangeLink)
            .accessibilityIdentifier("settings.commandLine")
            .settingsItem(.commandLineLink)
        }
        if model.showsPathSwitch {
            Toggle(isOn: Binding(get: { model.isPathOn }, set: { on in Task { await model.setPathOn(on) } })) {
                Text("Add \(model.folder) to the PATH", bundle: .module)
                Text(pathWords)
                    .foregroundStyle(.primary)
            }
            .disabled(!model.canChangePath)
            .accessibilityIdentifier("settings.commandLinePath")
            .settingsItem(.commandLinePath)
        } else if let shell = model.unsupportedShell, case .switches = model.shape {
            Text(
                "Your login shell, \(shell), is not one OSMates edits. Add \(model.folder) to its PATH yourself.",
                bundle: .module
            )
            .textSelection(.enabled)
            .accessibilityIdentifier("settings.commandLine.unsupportedShell")
        }
        if let unreadable = model.shell.unreadable {
            Warning(Text(verbatim: unreadable))
                .accessibilityIdentifier("settings.commandLine.unreadable")
        }
        if let hand = model.handLines {
            Warning(Text("\(hand.file) can’t be changed, so add these lines to it yourself:", bundle: .module))
                .accessibilityIdentifier("settings.commandLine.readOnly")
            CommandBlock(lines: hand.lines, identifier: "settings.commandLine.lines")
        } else if let failure = model.failure {
            ExplanationView(failure)
                .accessibilityIdentifier("settings.commandLine.failure")
        }
    }

    private var linkWords: String {
        let link = model.personalLink
        switch model.linkNote {
        case .off:
            return String(
                localized: "Links \(link) to this copy of OSMates. Updates keep the link working.", bundle: .module)
        case .on:
            return String(
                localized: "\(link) runs this copy. If you move OSMates, open it once and it fixes the link.",
                bundle: .module)
        case .anotherCopy(let app, let version):
            return String(
                localized: "\(link) runs OSMates \(version) at \(app). Turn this on to use this copy.", bundle: .module)
        case .goneCopy(let app):
            return String(
                localized: "\(link) is for an OSMates that is no longer at \(app). Turn this on to use this copy.",
                bundle: .module)
        case .notOurs:
            return String(
                localized: "\(link) is not a link OSMates made, so OSMates leaves it alone.", bundle: .module)
        case .readOnly:
            return String(
                localized:
                    "OSMates is open from a disk image or a temporary copy, so it can’t link osmates. Move OSMates to the Applications folder and open it from there.",
                bundle: .module)
        case .serviceElsewhere(let version, let app):
            return String(
                localized: "OSMates \(version) at \(app) runs the service. Turn this on in that copy.", bundle: .module)
        }
    }

    private var pathWords: String {
        let words =
            switch model.shell.kind {
            case .appends(let file, let backup):
                String(
                    localized:
                        "Adds two lines to the end of \(file), after copying it to \(backup). Turn this off to remove exactly those lines.",
                    bundle: .module)
            case .makes(let file):
                String(localized: "Makes \(file) with two lines. Turning this off removes the file.", bundle: .module)
            case .ownFile(let file):
                String(localized: "Makes \(file).", bundle: .module)
            case .unsupported:
                ""
            }
        let others = model.state.otherCommands
        guard !others.isEmpty else { return words }
        let names = others.formatted(.list(type: .and))
        return words + " " + String(localized: "\(model.folder) also holds \(names).", bundle: .module)
    }
}

private struct SSHByNameSection: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        Section {
            Toggle(
                isOn: Binding(
                    get: { library.isSSHConfigured }, set: { on in Task { await library.setSSHConfigured(on) } })
            ) {
                Text(SettingsItem.sshByName.title)
                Text(writes)
                    .foregroundStyle(.primary)
            }
            .disabled(isUnreadable || library.sshIncludeStatus == .installedByHand)
            .accessibilityIdentifier("settings.ssh")
            .settingsItem(.sshByName)
            if library.sshIncludeStatus == .installedByHand {
                Text(
                    "You added the Include to ~/.ssh/config yourself, so remove it there to turn this off.",
                    bundle: .module
                )
                .accessibilityIdentifier("settings.ssh.byHand")
            }
            if case .unreadable(let reason) = library.sshIncludeStatus {
                Warning(Text(verbatim: reason))
                    .accessibilityIdentifier("settings.ssh.unreadable")
            } else {
                SettingProblem(library.sshSettingsFailure)
                    .accessibilityIdentifier("settings.ssh.failure")
            }
        } header: {
            Text("SSH", bundle: .module)
        }
        if !qualifiedOnly.isEmpty {
            Section {
                ForEach(qualifiedOnly, id: \.name) { machine in
                    LabeledContent {
                        Text(verbatim: SSHHostNames.qualified(machine.hostName))
                            .font(.body.monospaced())
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    } label: {
                        Text(verbatim: machine.name)
                        Text(verbatim: machine.reason)
                            .foregroundStyle(.primary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text(verbatim: machine.name))
                    .accessibilityValue(
                        Text(verbatim: "\(SSHHostNames.qualified(machine.hostName)), \(machine.reason)")
                    )
                    .accessibilityIdentifier("settings.ssh.qualified")
                }
            } header: {
                Text(SettingsItem.sshQualifiedNames.title)
            } footer: {
                Text("Your ssh configuration or this Mac already uses these machines’ names.", bundle: .module)
                    .foregroundStyle(.primary)
            }
            .settingsItem(.sshQualifiedNames)
        }
    }

    private var writes: String {
        library.sshMakesConfigFile
            ? String(
                localized:
                    "Lets ssh, scp and editors reach machines by name: makes ~/.ssh/config with two lines. Turning this off removes the file.",
                bundle: .module)
            : String(
                localized:
                    "Lets ssh, scp and editors reach machines by name: adds two lines at the top of ~/.ssh/config, after copying it to \(library.sshBackup). Turning this off removes exactly those lines.",
                bundle: .module)
    }

    private var isUnreadable: Bool {
        if case .unreadable = library.sshIncludeStatus { true } else { false }
    }

    // Each by its name, with the host name ssh reaches it by (ADR-0235).
    private var qualifiedOnly: [(name: String, hostName: String, reason: String)] {
        library.sshQualifiedOnly.compactMap { name, names in
            switch names.withheld {
            case .pattern(let pattern)?:
                (name, names.hostName, String(localized: "Your ssh configuration has \(pattern).", bundle: .module))
            case .reserved?:
                (name, names.hostName, String(localized: "It is this Mac’s name, or localhost.", bundle: .module))
            case .madeByAgent?:
                (name, names.hostName, String(localized: "An agent made it.", bundle: .module))
            case nil:
                nil
            }
        }
    }
}

struct CommandBlock: View {
    let lines: String
    let identifier: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: lines)
                .font(.callout.monospaced())
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier(identifier)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(lines + "\n", forType: .string)
            } label: {
                Text("Copy", bundle: .module)
            }
            .help(String(localized: "Copy it, to paste it in a terminal", bundle: .module))
            .accessibilityIdentifier("\(identifier).copy")
        }
    }
}

// A problem in the normal text color, its symbol the signal (CONTRIBUTING.md, Interface conventions).
struct Warning: View {
    let text: Text

    init(_ text: Text) {
        self.text = text
    }

    var body: some View {
        Label {
            text
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .accessibilityHidden(true)
        }
    }
}
