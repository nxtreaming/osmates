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
                LabeledContent("osmatesd", value: state)
                if let status = library.status, registration.isEnabled {
                    LabeledContent("Version", value: status.version)
                    LabeledContent("Process", value: String(status.processIdentifier))
                    LabeledContent(
                        "Shared Networks",
                        value: status.sharedNetworks.isEmpty
                            ? String(localized: "None")
                            : status.sharedNetworks.map(\.name).formatted(.list(type: .and)))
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
                        .foregroundStyle(registration.isEnabled ? Color.secondary : Color.red)
                } else if let failure = registration.unregisterFailure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
            }
            MenuBarSettingsSection()
            QuitSettingsSection()
            BackupsSettingsSection()
            SSHSettingsSection()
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
            .foregroundStyle(.secondary)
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
                } else {
                    Text(
                        "Lets ssh, scp and editors reach machines by name: adds two lines at the top of ~/.ssh/config, after copying it to \(library.sshBackup). Turning this off removes exactly those lines."
                    )
                }
            }
            .disabled(isUnreadable || library.sshIncludeStatus == .installedByHand)
            .accessibilityIdentifier("settings.ssh")
            if library.sshIncludeStatus == .installedByHand {
                Text("You added the Include to ~/.ssh/config yourself, so remove it there to turn this off.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if !qualifiedOnly.isEmpty {
                LabeledContent("Reached with .osmates") {
                    VStack(alignment: .trailing) {
                        ForEach(qualifiedOnly, id: \.name) { machine in
                            Text(verbatim: "\(machine.name).osmates")
                                .help(machine.reason)
                        }
                    }
                }
                Text("Your ssh configuration or this Mac already uses these machines' names.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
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
