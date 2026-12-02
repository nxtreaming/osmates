import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// How OSMates runs on this Mac: the menu bar extra, a machine's Quit, notifications macOS turned off, and the background
// service that runs the machines, whose problems are the welcome's and the library's words (ADR-0106). The app gives
// its service buttons, which the welcome and the library share.
public struct GeneralSettingsView<ServiceActions: View>: View {
    @Environment(ServiceRegistration.self) private var registration
    @Environment(LibraryModel.self) private var library
    @State private var showsDetails: Bool
    @State private var asksToUnregister = false
    let notificationsAreOff: Bool
    let serviceActions: () -> ServiceActions

    public init(
        notificationsAreOff: Bool, showsDetails: Bool = false,
        @ViewBuilder serviceActions: @escaping () -> ServiceActions
    ) {
        self.notificationsAreOff = notificationsAreOff
        _showsDetails = State(initialValue: showsDetails)
        self.serviceActions = serviceActions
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

    private var service: some View {
        Section {
            ValueRow(SettingsWords.service(registration.status)) { Text("Status", bundle: .module) }
            if let status = library.status, registration.isEnabled {
                ValueRow(status.version, identifier: "settings.service.version") {
                    Text("Version", bundle: .module)
                }
            }
            if let problem = registration.problem {
                ExplanationView(problem.explanation)
                    .accessibilityIdentifier("settings.service.problem")
            } else if let failure = registration.unregisterFailure {
                Label {
                    Text("macOS didn’t unregister it: \(failure)", bundle: .module)
                } icon: {
                    Image(systemName: "xmark.octagon.fill")
                        .symbolRenderingMode(.multicolor)
                        .accessibilityHidden(true)
                }
                .accessibilityIdentifier("settings.service.unregisterFailure")
            }
            HStack {
                Spacer()
                if registration.isEnabled {
                    Button {
                        asksToUnregister = true
                    } label: {
                        Text("Unregister…", bundle: .module)
                    }
                    .accessibilityIdentifier("settings.service.unregister")
                } else {
                    serviceActions()
                }
            }
            if let status = library.status, registration.isEnabled {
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
            Text("It runs your machines, also after you quit OSMates.", bundle: .module)
                .foregroundStyle(.primary)
        }
        .settingsItem(.backgroundService)
        .confirmationDialog(
            Text("Unregister the background service?", bundle: .module), isPresented: $asksToUnregister,
            titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                Task { await registration.unregister() }
            } label: {
                Text("Unregister", bundle: .module)
            }
        } message: {
            Text(
                "No machine can start until you register it again here. OSMates doesn’t register it by itself.",
                bundle: .module)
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
