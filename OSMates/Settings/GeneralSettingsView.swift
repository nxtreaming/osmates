import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The background service that runs the machines: what the app's window showed before the library. Its problems are
// the welcome's and the library's words (ADR-0106).
struct GeneralSettingsView: View {
    @Environment(ServiceRegistration.self) private var registration
    @Environment(LibraryModel.self) private var library

    var body: some View {
        Form {
            Section("Background Service") {
                LabeledContent("osmatesd", readable: state)
                if let status = library.status, registration.isEnabled {
                    LabeledContent("Version", readable: status.version)
                    LabeledContent("Process", readable: String(status.processIdentifier))
                    LabeledContent(
                        "Running Networks",
                        readable: status.runningNetworks.isEmpty
                            ? String(localized: "None")
                            : status.runningNetworks.map(\.listed).formatted(.list(type: .and)))
                }
                HStack {
                    Spacer()
                    if registration.isEnabled {
                        Button("Unregister") { Task { await registration.unregister() } }
                    } else {
                        ServiceRegistrationButtons()
                    }
                }
                if let problem = registration.problem {
                    Label(problem.explanation.description, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(registration.isEnabled ? Color.primary : Color.red)
                } else if let failure = registration.unregisterFailure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
            }
            MenuBarSettingsSection()
            QuitSettingsSection()
            BackupsSettingsSection()
            SSHSettingsSection()
            CommandLineSettingsSection()
        }
        .formStyle(.grouped)
        .onAppear { registration.refresh() }
    }

    private var state: String {
        switch registration.status {
        case .enabled: String(localized: "Running")
        case .requiresApproval: String(localized: "Waiting for approval in Login Items")
        case .notRegistered: String(localized: "Not registered")
        }
    }
}

// The menu bar extra, off until the person turns it on here (ADR-0111).
private struct MenuBarSettingsSection: View {
    @AppStorage(MenuBarPreference.key) private var showsMenuBarExtra = false

    var body: some View {
        Section("Menu Bar") {
            Toggle(isOn: $showsMenuBarExtra) {
                Text("Show OSMates in the menu bar")
                Text(
                    "Lists the machines that run, with quick actions. While it shows, closing the library keeps OSMates open."
                )
                .foregroundStyle(.primary)
            }
            .accessibilityIdentifier("settings.menuBarExtra")
        }
    }
}

// What a machine's Quit does; each worker reads it from the app's defaults at the quit (ADR-0091).
private struct QuitSettingsSection: View {
    @AppStorage(QuitPreference.key) private var quitChoice = QuitChoice.ask

    var body: some View {
        Section("Machines") {
            Picker("When you quit a machine", selection: $quitChoice) {
                ForEach(QuitChoice.allCases, id: \.self) { choice in
                    Text(title(of: choice)).tag(choice)
                }
            }
            .accessibilityIdentifier("settings.quitChoice")
            Text(
                "Quitting OSMates from its library stops no machine. Quitting a machine, with ⌘Q in its window or from its Dock icon, does what you choose here. Logging out or restarting the Mac never asks: it suspends machines that can be suspended, unless you choose Shut Down."
            )
            .font(.callout)
        }
    }

    private func title(of choice: QuitChoice) -> String {
        switch choice {
        case .ask: String(localized: "Ask")
        case .suspend: String(localized: "Suspend")
        case .shutDown: String(localized: "Shut Down")
        }
    }
}

// osmatesd's setting for every machine bundle, which the command line changes too (ADR-0124).
private struct BackupsSettingsSection: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        Section("Backups") {
            Toggle(
                isOn: Binding(
                    get: { library.backsUpMachines }, set: { on in Task { await library.setBacksUpMachines(on) } })
            ) {
                Text("Back up machines with Time Machine")
                Text(
                    "Off: machine bundles stay out of Time Machine. Their disks are large and change while machines run. Snapshots stay on this Mac and do not replace a backup. On includes every machine."
                )
                .foregroundStyle(.primary)
            }
            .disabled(library.status == nil)
            .accessibilityIdentifier("settings.backUpMachines")
            if let failure = library.backupsFailure {
                Label(Explanation(failure).description, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        }
        .task { await library.refreshStatus() }
    }
}

// The Include in ~/.ssh/config that lets ssh, scp and editors reach machines by name (ADR-0056).
private struct SSHSettingsSection: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        Section("SSH") {
            Toggle(
                isOn: Binding(
                    get: { library.isSSHConfigured }, set: { on in Task { await library.setSSHConfigured(on) } })
            ) {
                Text("ssh by Name")
                if library.sshMakesConfigFile {
                    Text(
                        "Lets ssh, scp and editors reach machines by name: makes ~/.ssh/config with two lines. Turning this off removes the file."
                    )
                    .foregroundStyle(.primary)
                } else {
                    Text(
                        "Lets ssh, scp and editors reach machines by name: adds two lines at the top of ~/.ssh/config, after copying it to \(library.sshBackup). Turning this off removes exactly those lines."
                    )
                    .foregroundStyle(.primary)
                }
            }
            .disabled(isUnreadable || library.sshIncludeStatus == .installedByHand)
            .accessibilityIdentifier("settings.ssh")
            if library.sshIncludeStatus == .installedByHand {
                Text("You added the Include to ~/.ssh/config yourself, so remove it there to turn this off.")
                    .font(.callout)
            }
            if !qualifiedOnly.isEmpty {
                LabeledContent("Reached with .osmates") {
                    VStack(alignment: .trailing) {
                        ForEach(qualifiedOnly, id: \.name) { machine in
                            Text(verbatim: "\(machine.name).osmates")
                                .foregroundStyle(.primary)
                                .help(machine.reason)
                        }
                    }
                }
                Text("Your ssh configuration or this Mac already uses these machines' names.")
                    .font(.callout)
            }
            if case .unreadable(let reason) = library.sshIncludeStatus {
                Label(reason, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            } else if let failure = library.sshSettingsFailure {
                Label(Explanation(failure).description, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        }
        .task { await library.refreshSSH() }
    }

    private var isUnreadable: Bool {
        if case .unreadable = library.sshIncludeStatus { true } else { false }
    }

    private var qualifiedOnly: [(name: String, reason: String)] {
        library.sshQualifiedOnly.compactMap { names in
            switch names.withheld {
            case .pattern(let pattern)?:
                (names.machine, String(localized: "Your ssh configuration has \(pattern)."))
            case .reserved?:
                (names.machine, String(localized: "It is this Mac's name, or localhost."))
            case .madeByAgent?:
                (names.machine, String(localized: "An agent made it."))
            case nil:
                nil
            }
        }
    }
}

// osmates by name in Terminal, through a link and the PATH lines (ADR-0127 point 4).
private struct CommandLineSettingsSection: View {
    @Environment(CommandLineModel.self) private var model

    var body: some View {
        Section("Command Line") {
            switch model.shape {
            case .homebrew(let link):
                LabeledContent("osmates", readable: link.path)
                Text("From Homebrew. brew uninstall --cask osmates removes it with OSMates.")
                    .font(.callout)
            case .byHand(let link):
                LabeledContent("osmates", readable: link.path)
                Text("You made this link. Remove it with sudo rm \(link.path).")
                    .font(.callout)
                    .textSelection(.enabled)
            case .switches:
                linkSwitch
            }
            if model.showsPathSwitch {
                pathSwitch
            } else if let shell = model.unsupportedShell, case .switches = model.shape {
                Text(
                    "Your login shell, \(shell), is not one OSMates edits. Add \(model.folder) to its PATH yourself."
                )
                .font(.callout)
                .textSelection(.enabled)
            }
            if let unreadable = model.shell.unreadable {
                Label(unreadable, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
            if let hand = model.handLines {
                handLines(hand)
            } else if let failure = model.failure {
                Label(failure.description, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        }
        .task { await model.refresh() }
    }

    private var linkSwitch: some View {
        Group {
            Toggle(isOn: Binding(get: { model.isLinked }, set: { on in Task { await model.setLinked(on) } })) {
                Text("osmates in Terminal")
                Text(linkWords)
                    .foregroundStyle(.primary)
            }
            .disabled(!model.canChangeLink)
            .accessibilityIdentifier("settings.commandLine")
            if model.asksForThePath {
                Text("Turn on Add \(model.folder) to the PATH too, unless your shell already looks there.")
                    .font(.callout)
            }
        }
    }

    private var pathSwitch: some View {
        Toggle(isOn: Binding(get: { model.isPathOn }, set: { on in Task { await model.setPathOn(on) } })) {
            Text("Add \(model.folder) to the PATH")
            Text(pathWords)
                .foregroundStyle(.primary)
        }
        .disabled(!model.canChangePath)
        .accessibilityIdentifier("settings.commandLinePath")
    }

    private func handLines(_ hand: CommandLineSetup.ReadOnlyFile) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                "\(hand.file) can't be changed, so add these lines to it yourself:",
                systemImage: "exclamationmark.triangle"
            )
            .foregroundStyle(.red)
            Text(verbatim: hand.lines)
                .font(.callout.monospaced())
                .textSelection(.enabled)
            HStack {
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(hand.lines + "\n", forType: .string)
                }
                .accessibilityIdentifier("settings.commandLine.copy")
            }
        }
    }

    private var linkWords: String {
        let link = model.personalLink
        switch model.linkNote {
        case .off:
            return String(localized: "Links \(link) to this copy of OSMates. Updates keep the link working.")
        case .on:
            return String(localized: "\(link) runs this copy. If you move OSMates, open it once and it fixes the link.")
        case .anotherCopy(let app, let version):
            return String(
                localized: "\(link) runs OSMates \(version) at \(app). Turn this on to use this copy.")
        case .goneCopy(let app):
            return String(
                localized:
                    "\(link) is for an OSMates that is no longer at \(app). Turn this on to use this copy.")
        case .notOurs:
            return String(localized: "\(link) is not a link OSMates made, so OSMates leaves it alone.")
        case .readOnly:
            return String(
                localized:
                    "OSMates is open from a disk image or a temporary copy, so it can't link osmates. Move OSMates to the Applications folder and open it from there."
            )
        case .serviceElsewhere(let version, let app):
            return String(
                localized: "OSMates \(version) at \(app) runs the service. Turn this on in that copy.")
        }
    }

    private var pathWords: String {
        let words =
            switch model.shell.kind {
            case .appends(let file, let backup):
                String(
                    localized:
                        "Adds two lines to the end of \(file), after copying it to \(backup). Turn this off to remove exactly those lines."
                )
            case .makes(let file):
                String(localized: "Makes \(file) with two lines. Turning this off removes the file.")
            case .ownFile(let file):
                String(localized: "Makes \(file).")
            case .unsupported:
                ""
            }
        let others = model.state.otherCommands
        guard !others.isEmpty else { return words }
        let names = others.formatted(.list(type: .and))
        return words + " " + String(localized: "\(model.folder) also holds \(names).")
    }
}
