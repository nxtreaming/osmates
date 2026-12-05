import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// How OSMates runs on this Mac: the menu bar extra, a machine's Quit, notifications macOS turned off, and the background
// service that runs the machines, in the library's words and with its buttons (ADR-0232).
public struct GeneralSettingsView: View {
    @Environment(ServiceRegistration.self) private var registration
    @Environment(LibraryModel.self) private var library
    @State private var showsDetails: Bool
    @State private var asksToTurnOff = false
    let notificationsAreOff: Bool

    public init(notificationsAreOff: Bool, showsDetails: Bool = false) {
        self.notificationsAreOff = notificationsAreOff
        _showsDetails = State(initialValue: showsDetails)
    }

    public var body: some View {
        Form {
            MenuBarSection()
            QuitSection()
            if notificationsAreOff {
                Section {
                    Label {
                        Text(
                            "Notifications are off for OSMates. Turn them on in System Settings > Notifications.",
                            bundle: .module)
                    } icon: {
                        Image(systemName: "bell.slash")
                    }
                    .accessibilityIdentifier("settings.notificationsOff")
                } header: {
                    Text("Notifications", bundle: .module)
                }
            }
            service
        }
        .formStyle(.grouped)
        .onAppear { registration.refresh() }
    }

    private var state: BackgroundServiceState {
        registration.state(connectionProblem: library.connectionProblem)
    }

    private var service: some View {
        Section {
            ValueRow(BackgroundServiceWords.status(state), identifier: "settings.service.status") {
                Text("Status", bundle: .module)
            }
            if let status = library.status, state == .running {
                ValueRow(status.version, identifier: "settings.service.version") {
                    Text("Version", bundle: .module)
                }
            }
            if state != .running {
                BackgroundServiceExplanation(state)
            }
            // A refused Turn Off leaves it on, answering or not.
            if registration.isEnabled, let failure = registration.unregisterFailure {
                Label {
                    Text(verbatim: BackgroundServiceWords.turnOffFailure(failure))
                } icon: {
                    Image(systemName: "xmark.octagon.fill")
                        .symbolRenderingMode(.multicolor)
                        .accessibilityHidden(true)
                }
                .accessibilityIdentifier("settings.service.turnOffFailure")
            }
            ButtonRow(alignment: .trailing) {
                if registration.isEnabled {
                    Button(BackgroundServiceWords.turnOff) { asksToTurnOff = true }
                        .accessibilityIdentifier("settings.service.turnOff")
                }
                BackgroundServiceButtons(state)
            }
            if let status = library.status, state == .running {
                DisclosureGroup(isExpanded: $showsDetails) {
                    ValueRow(String(status.processIdentifier), identifier: "settings.service.process") {
                        Text("Process ID", bundle: .module)
                    }
                    ValueRow(SettingsWords.networks(status.runningNetworks), identifier: "settings.service.networks") {
                        Text("Running Networks", bundle: .module)
                    }
                } label: {
                    Text("Details", bundle: .module)
                }
                .accessibilityIdentifier("settings.service.details")
            }
        } header: {
            Text(SettingsItem.backgroundService.title)
        } footer: {
            Text(verbatim: BackgroundServiceWords.purpose)
                .foregroundStyle(.primary)
        }
        .settingsItem(.backgroundService)
        .confirmationDialog(
            Text(verbatim: BackgroundServiceWords.turnOffQuestion), isPresented: $asksToTurnOff,
            titleVisibility: .visible
        ) {
            Button(BackgroundServiceWords.turnOffConfirmation, role: .destructive) {
                Task { await registration.unregister() }
            }
        } message: {
            Text(verbatim: BackgroundServiceWords.turnOffMessage)
        }
    }
}

// The menu bar extra, off until the person turns it on here (ADR-0111).
private struct MenuBarSection: View {
    @AppStorage(MenuBarPreference.key) private var showsMenuBarExtra = false

    var body: some View {
        Section {
            Toggle(isOn: $showsMenuBarExtra) {
                Text(SettingsItem.menuBarExtra.title)
                Text(
                    "Lists the machines that run, with quick actions. While it shows, closing the library keeps OSMates open.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
            }
            .accessibilityIdentifier("settings.menuBarExtra")
            .settingsItem(.menuBarExtra)
        } header: {
            Text("Menu Bar", bundle: .module)
        }
    }
}

// What a machine's Quit does; each worker reads it from the app's defaults at the quit (ADR-0091).
private struct QuitSection: View {
    @AppStorage(QuitPreference.key) private var quitChoice = QuitChoice.ask

    var body: some View {
        Section {
            Picker(selection: $quitChoice) {
                ForEach(QuitChoice.allCases, id: \.self) { choice in
                    Text(SettingsWords.quit(choice)).tag(choice)
                }
            } label: {
                Text(SettingsItem.quitChoice.title)
            }
            .accessibilityIdentifier("settings.quitChoice")
            .settingsItem(.quitChoice)
        } header: {
            Text("Machines", bundle: .module)
        } footer: {
            Text(
                "Quitting OSMates from its library stops no machine. Quitting a machine, with ⌘Q in its window or from its Dock icon, does what you choose here. Logging out or restarting the Mac never asks: it suspends machines that can be suspended, unless you choose Shut Down.",
                bundle: .module
            )
            .foregroundStyle(.primary)
        }
    }
}
